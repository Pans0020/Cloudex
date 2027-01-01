import Foundation
import Combine

@MainActor
final class ComposerDraft: ObservableObject {
    private let defaults: UserDefaults
    let presenceChanged = PassthroughSubject<Void, Never>()
    private(set) var key: String?
    private(set) var unresolved: [ChatMessage] = []
    private var unassigned = false

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    // A directory reset dismisses open editors. Keep unsaved changes in memory
    // only. The same paired profile, thread, item and original must all match.
    struct EditSource: Equatable {
        enum Original: Equatable {
            case sent(turn: String, item: String, text: String, attachments: [MessageAttachment])
            case queued(provider: AgentProvider, id: String, body: QueuedMessage.Body)
        }
        let key: String?
        let original: Original

        func replacingQueueText(_ text: String) -> Self {
            guard case .queued(let provider, let id, var body) = original else { return self }
            body.message = text
            return Self(key: key, original: .queued(provider: provider, id: id, body: body))
        }
    }
    struct InterruptedEdit {
        let source: EditSource
        let text: String
        let attachments: [MessageAttachment]
        let needsComparison: Bool
        // If the receipt was lost, the next read may contain either the
        // verified version or the exact version sent from this editor.
        let possibleSavedSource: EditSource?

        func matches(_ current: EditSource) -> Bool {
            source == current || possibleSavedSource == current
        }
    }
    private var interruptedEdits: [InterruptedEdit] = []

    func rememberEdit(_ source: EditSource, text: String, attachments: [MessageAttachment] = [],
                      needsComparison: Bool = false, uncertainAttempt: String? = nil) {
        guard source.key != nil else { return }
        discardEdit(source)
        let alternate = uncertainAttempt.flatMap { $0 == text ? nil : source.replacingQueueText($0) }
        if let alternate { discardEdit(alternate) }
        if interruptedEdits.count == 4 { interruptedEdits.removeFirst() }
        interruptedEdits.append(InterruptedEdit(source: source, text: text, attachments: attachments,
                                               needsComparison: needsComparison, possibleSavedSource: alternate))
    }

    func interruptedEdit(_ source: EditSource) -> InterruptedEdit? {
        guard source.key == key else { return nil }
        return interruptedEdits.first { $0.matches(source) }
    }

    func discardEdit(_ source: EditSource) {
        interruptedEdits.removeAll { $0.matches(source) }
    }

    // The restored content already lives in this draft. Keep only the original
    // queue ID and the additions we can safely remove after an acknowledgement.
    struct QueueReview: Codable {
        let id: String
        let prefixBytes: Int?
        let addedPaths: [String]
        var received = false
    }

    @Published private(set) var queueReview: QueueReview?

    func setQueueReview(_ review: QueueReview?) {
        guard let key else { return }
        defaults.set(review.flatMap { try? JSONEncoder().encode($0) }, forKey: key + ".queueReview")
        queueReview = review
    }

    @Published var text = "" {
        didSet {
            guard let key, text != oldValue else { return }
            defaults.set(text.isEmpty ? nil : text, forKey: key)
            if queueReview != nil && text.isEmpty && defaults.object(forKey: key + ".files") == nil {
                setQueueReview(nil)
            }
            if text.isEmpty != oldValue.isEmpty { presenceChanged.send() }
        }
    }

    func saveFiles(_ files: [RemoteFileEntry]) {
        guard let key else { return }
        defaults.set(files.isEmpty ? nil : try? JSONEncoder().encode(files), forKey: key + ".files")
        if queueReview != nil && text.isEmpty && files.isEmpty { setQueueReview(nil) }
        presenceChanged.send()
    }

    func saveSteering(_ pending: String) {
        guard let key else { return }
        defaults.set(pending.isEmpty ? nil : pending, forKey: key + ".steer")
        presenceChanged.send()
    }

    // A POST can finish after navigation or an app restart. Save its contents before
    // clearing the editor and resolve by the original scope and request ID only.
    private func savedSends(at scope: String) -> [ChatMessage] {
        guard let data = defaults.data(forKey: scope + ".outgoing") else { return [] }
        return (try? JSONDecoder().decode([ChatMessage].self, from: data)) ?? []
    }

    private func store(_ messages: [ChatMessage], at scope: String) {
        if messages.isEmpty { defaults.removeObject(forKey: scope + ".outgoing") }
        else if let data = try? JSONEncoder().encode(messages) { defaults.set(data, forKey: scope + ".outgoing") }
        if key == scope { unresolved = messages }
    }

    func track(_ message: ChatMessage) {
        guard let key, !unresolved.contains(where: { $0.id == message.id }) else { return }
        var copy = message
        copy.executionStatus = "unconfirmed"
        store(unresolved + [copy], at: key)
    }

    private nonisolated static func storagePrefix(_ profile: String) -> String {
        "cloudex.composer.\(profile.utf8.count):\(profile)"
    }

    private func storageKey(_ profile: String, _ target: String) -> String {
        Self.storagePrefix(profile) + "\(target.utf8.count):\(target)"
    }

    // Only read preference keys. A thread ID can itself end in ".files" or
    // ".outgoing", so split on the encoded UTF-8 length before testing suffixes.
    static func threadIDs(profile: String, suite: String?) async -> Set<String> {
        await Task.detached(priority: .utility) { () -> Set<String> in
            let domain = suite.map { $0 as CFString } ?? kCFPreferencesCurrentApplication
            let keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] ?? []
            let prefix = storagePrefix(profile).utf8
            let thread = "thread:".utf8
            var ids = Set<String>()
            for key in keys where key.utf8.starts(with: prefix) {
                let encoded = key.utf8.dropFirst(prefix.count)
                guard let colon = encoded.firstIndex(of: UInt8(ascii: ":")),
                      let size = Int(String(decoding: encoded[..<colon], as: UTF8.self)) else { continue }
                let target = encoded[encoded.index(after: colon)...]
                guard target.starts(with: thread), size > thread.count, size <= target.count,
                      ["", ".files", ".steer"].contains(String(decoding: target.dropFirst(size), as: UTF8.self)),
                      let id = String(bytes: target.prefix(size).dropFirst(thread.count), encoding: .utf8) else { continue }
                ids.insert(id)
            }
            return ids
        }.value
    }

    // Thread creation may succeed even when its first turn fails. Keep that
    // request on the created thread without moving unrelated new-chat drafts.
    func moveSend(_ id: String, from source: String?, profile: String, thread: String) -> String? {
        guard let source else { return nil }
        let destination = storageKey(profile, "thread:" + thread)
        guard source != destination, let message = savedSends(at: source).first(where: { $0.id == id }) else { return source }
        var messages = savedSends(at: destination)
        if !messages.contains(where: { $0.id == id }) { messages.append(message) }
        store(messages, at: destination)
        finish(id, at: source)
        return destination
    }

    func finish(_ id: String, at scope: String?, rejected: Bool = false) {
        guard let scope else { return }
        var messages = key == scope ? unresolved : savedSends(at: scope)
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        if rejected { messages[index].executionStatus = "failed" }
        else { messages.remove(at: index) }
        store(messages, at: scope)
    }

    // Build 12 stored a single active draft, plus one per inactive connection.
    // Retain it until a writable conversation without a draft can claim it.
    func importLegacy(profileID: String?, active: Bool) {
        guard let profileID else { return }
        let base = "cloudex.draft." + profileID
        for (old, suffix) in [("cloudex.draft", ""), ("cloudex.pendingSteerDraft", ".steer")] {
            let previous = old + "." + profileID
            let source = active && defaults.object(forKey: old) != nil ? old : previous
            let destination = base + suffix
            if source != destination, let value = defaults.string(forKey: source) {
                defaults.set(value, forKey: destination)
                defaults.removeObject(forKey: source)
            }
            if previous != destination { defaults.removeObject(forKey: previous) }
        }
    }

    // Persist only paths and file metadata. The server revalidates them at send time.
    func activate(profileID: String?, target: String?, move: Bool, files: [RemoteFileEntry],
                  steering: String) -> (files: [RemoteFileEntry], steering: String)? {
        let next = profileID.map { profile in
            target.map { storageKey(profile, $0) } ?? "cloudex.draft." + profile
        }
        guard key != next else { return nil }
        let previous = key
        let claim = unassigned && previous == profileID.map({ "cloudex.draft." + $0 }) && target != nil && next.map { newKey in
            ["", ".files", ".steer"].allSatisfy { defaults.object(forKey: newKey + $0) == nil }
        } == true
        unassigned = target == nil && next != nil
        key = next
        unresolved = next.map { savedSends(at: $0) } ?? []
        queueReview = next.flatMap { defaults.data(forKey: $0 + ".queueReview") }
            .flatMap { try? JSONDecoder().decode(QueueReview.self, from: $0) }
        if let next, let previous, move || claim {
            defaults.set(text.isEmpty ? nil : text, forKey: next)
            saveFiles(files)
            saveSteering(steering)
            for suffix in ["", ".files", ".steer"] { defaults.removeObject(forKey: previous + suffix) }
            return nil
        }
        text = next.flatMap { defaults.string(forKey: $0) } ?? ""
        let metadata = next.flatMap { defaults.data(forKey: $0 + ".files") }
        let restored = metadata.flatMap { try? JSONDecoder().decode([RemoteFileEntry].self, from: $0) } ?? []
        if queueReview != nil && text.isEmpty && restored.isEmpty { setQueueReview(nil) }
        return (restored, next.flatMap { defaults.string(forKey: $0 + ".steer") } ?? "")
    }
}
