import Foundation
import Security

struct ServerProfileStore {
    private static let lock = NSLock()
    private static let installationKey = "cloudex.serverProfileInstallation"
    private static let legacyKeys = [
        "cloudex.serverProfiles", "cloudex.connectionHistory", "cloudex.authToken",
        "cloudex.lanServerURL", "cloudex.tailscaleServerURL", "cloudex.serverURL", "cloudex.connectionMode"
    ]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() throws -> [ServerProfile] {
        try Self.lock.withLock { try currentProfiles(query()) ?? [] }
    }

    func save(_ profiles: [ServerProfile]) throws {
        try Self.lock.withLock {
            let query = try query()
            // A locked or undecodable item must never be treated as a new installation.
            let current = try currentProfiles(query)
            if current != profiles { try write(profiles, to: query, adding: current == nil) }
        }
    }

    private enum StoreError: Error {
        case keychain(OSStatus)
        case invalidData
    }

    // The Keychain can outlive an uninstall. Only the random account belongs in defaults.
    private func query() throws -> [String: Any] {
        let account: String
        if let value = defaults.object(forKey: Self.installationKey) {
            guard let id = value as? String, UUID(uuidString: id) != nil else { throw StoreError.invalidData }
            account = id
        } else {
            account = UUID().uuidString
        }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "cloudex.serverProfiles",
            kSecAttrAccount as String: account
        ]
    }

    private func read(_ query: [String: Any]) throws -> [ServerProfile]? {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
        guard let data = item as? Data else { throw StoreError.invalidData }
        return try JSONDecoder().decode([ServerProfile].self, from: data)
    }

    private func write(_ profiles: [ServerProfile], to query: [String: Any], adding: Bool) throws {
        // Replace the entire list atomically, including an explicit empty list after deletion.
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(profiles),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        if adding { defaults.set(query[kSecAttrAccount as String], forKey: Self.installationKey) }
        let status = adding
            ? SecItemAdd(query.merging(values) { _, value in value } as CFDictionary, nil)
            : SecItemUpdate(query as CFDictionary, values as CFDictionary)
        guard status == errSecSuccess else { throw StoreError.keychain(status) }
        guard try read(query) == profiles else { throw StoreError.invalidData }
    }

    private func currentProfiles(_ query: [String: Any]) throws -> [ServerProfile]? {
        let saved = try read(query)
        let oldKeys = Self.legacyKeys.filter { defaults.object(forKey: $0) != nil }
        guard !oldKeys.isEmpty else { return saved }
        // A prior migration may have been interrupted after the Keychain write.
        let profiles = try saved ?? legacyProfiles()
        if saved == nil { try write(profiles, to: query, adding: true) }
        for key in oldKeys { defaults.removeObject(forKey: key) }
        return profiles
    }

    private func legacyProfiles() throws -> [ServerProfile] {
        if let value = defaults.object(forKey: "cloudex.serverProfiles") {
            guard let data = value as? Data else { throw StoreError.invalidData }
            // An explicit [] means the user removed the last profile.
            return try JSONDecoder().decode([ServerProfile].self, from: data)
        }
        if let value = defaults.object(forKey: "cloudex.connectionHistory") {
            guard let data = value as? Data else { throw StoreError.invalidData }
            let history = try JSONDecoder().decode([ConnectionHistoryItem].self, from: data)
            if !history.isEmpty {
                // Old history IDs contained tokens. Keep only the latest credential for each URL.
                var seen = Set<String>()
                return try history.sorted { $0.lastUsedAt > $1.lastUsedAt }.compactMap { item in
                    let url = item.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !url.isEmpty else { throw StoreError.invalidData }
                    guard seen.insert(url).inserted, !Self.isPlaceholder(url, token: item.token) else { return nil }
                    return ServerProfile(name: Self.name(for: url), lanURL: item.connectionMode == .tailscale ? "" : url,
                                         tailscaleURL: item.connectionMode == .tailscale ? url : "", token: item.token,
                                         connectionMode: item.connectionMode, lastUsedAt: item.lastUsedAt)
                }
            }
        }
        func text(_ key: String) throws -> String {
            guard let value = defaults.object(forKey: key) else { return "" }
            guard let string = value as? String else { throw StoreError.invalidData }
            return string.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let token = try text("cloudex.authToken")
        let rawMode = try text("cloudex.connectionMode")
        guard let mode = rawMode.isEmpty ? .automatic : ConnectionMode(rawValue: rawMode) else { throw StoreError.invalidData }
        var lan = try text("cloudex.lanServerURL")
        var tailscale = try text("cloudex.tailscaleServerURL")
        if lan.isEmpty && tailscale.isEmpty {
            if mode == .tailscale { tailscale = try text("cloudex.serverURL") }
            else { lan = try text("cloudex.serverURL") }
        }
        if Self.isPlaceholder(lan, token: token) { lan = "" }
        if Self.isPlaceholder(tailscale, token: token) { tailscale = "" }
        if lan.isEmpty && tailscale.isEmpty {
            guard token.isEmpty else { throw StoreError.invalidData }
            return []
        }
        return [ServerProfile(name: Self.name(for: lan.isEmpty ? tailscale : lan), lanURL: lan,
                              tailscaleURL: tailscale, token: token, connectionMode: mode)]
    }

    private static func isPlaceholder(_ url: String, token: String) -> Bool {
        token.isEmpty && url.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "http://127.0.0.1:8890"
    }

    private static func name(for url: String) -> String {
        URL(string: url)?.host ?? cloudexLocalized("Cloudex 服务器")
    }

    #if DEBUG
    static func checkMigration() throws {
        let suite = "cloudex.store-test.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else { throw StoreError.invalidData }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = Self(defaults: defaults)
        let account = UUID().uuidString
        defaults.set(account, forKey: installationKey)
        let query = try store.query()
        guard query[kSecAttrAccount as String] as? String == account else { throw StoreError.invalidData }
        defer { SecItemDelete(query as CFDictionary) }

        let url = "https://test.invalid"
        let history = ConnectionHistoryItem(serverURL: url, token: "old-test", connectionMode: .tailscale, lastUsedAt: 7)
        let encodedHistory = try JSONEncoder().encode([history])
        var profile = ServerProfile(name: "Fixture", lanURL: url, tailscaleURL: "", token: "first-test",
                                    connectionMode: .lan, lastUsedAt: 11)
        defaults.set("draft", forKey: "cloudex.draft")
        defaults.set(profile.id, forKey: "cloudex.selectedServerProfileID")
        defaults.set(encodedHistory, forKey: "cloudex.connectionHistory")
        defaults.set(history.token, forKey: "cloudex.authToken")
        defaults.set(Data("broken".utf8), forKey: "cloudex.serverProfiles")
        do {
            try store.save([])
            throw StoreError.invalidData
        } catch is DecodingError {}
        guard try store.read(query) == nil, defaults.data(forKey: "cloudex.connectionHistory") == encodedHistory
        else { throw StoreError.invalidData }

        defaults.set(try JSONEncoder().encode([profile]), forKey: "cloudex.serverProfiles")
        guard try store.load() == [profile], try store.read(query) == [profile],
              legacyKeys.allSatisfy({ defaults.object(forKey: $0) == nil }),
              defaults.string(forKey: "cloudex.draft") == "draft",
              defaults.string(forKey: "cloudex.selectedServerProfileID") == profile.id
        else { throw StoreError.invalidData }

        profile.token = "rotated-test"
        try store.save([profile])
        guard try Self(defaults: defaults).load() == [profile] else { throw StoreError.invalidData }
        try store.save([])
        defaults.set(encodedHistory, forKey: "cloudex.connectionHistory")
        guard try store.load().isEmpty, try store.read(query) == [],
              defaults.object(forKey: "cloudex.connectionHistory") == nil else { throw StoreError.invalidData }

        guard SecItemDelete(query as CFDictionary) == errSecSuccess else { throw StoreError.invalidData }
        defaults.set(encodedHistory, forKey: "cloudex.connectionHistory")
        let migrated = try store.load()
        guard migrated.count == 1, migrated[0].id != history.id, migrated[0].token == history.token,
              migrated[0].lastUsedAt == history.lastUsedAt, migrated[0].tailscaleURL == url,
              try store.load() == migrated else { throw StoreError.invalidData }
    }
    #endif
}
