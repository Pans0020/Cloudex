import Foundation

enum CloudexShared {
    static let groupID = "group.com.cloudex.native"

    static var inboxURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent("Inbox", isDirectory: true)
    }

    static func pendingItems(in folder: URL) -> [SharedItem] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return [] }
        return files.compactMap { file -> SharedItem? in
            guard file.pathExtension == "json",
                  let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  attributes.isRegularFile == true, attributes.isSymbolicLink == false,
                  let item = try? JSONDecoder().decode(SharedItem.self, from: Data(contentsOf: file)),
                  UUID(uuidString: item.id) != nil, file.lastPathComponent == "\(item.id).json" else { return nil }
            return item
        }.sorted { $0.createdAt < $1.createdAt }
    }

    static func imageData(for item: SharedItem, in folder: URL) -> Data? {
        guard UUID(uuidString: item.id) != nil, item.imageName == "\(item.id).jpg" else { return nil }
        let file = folder.appendingPathComponent("\(item.id).jpg")
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, (1...10 * 1024 * 1024).contains(size) else { return nil }
        return try? Data(contentsOf: file)
    }

    static func remove(_ item: SharedItem, from folder: URL) -> Bool {
        guard UUID(uuidString: item.id) != nil else { return false }
        let metadata = folder.appendingPathComponent("\(item.id).json")
        do { try FileManager.default.removeItem(at: metadata) }
        catch { return false }
        if item.imageName == "\(item.id).jpg" {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(item.id).jpg"))
        }
        return true
    }
}

struct SharedItem: Codable, Identifiable, Equatable {
    let id: String
    let text: String
    let imageName: String?
    let createdAt: Date
}

struct CurrentTaskSnapshot: Codable {
    let hostName: String
    let title: String
    let activeCount: Int
    let updatedAt: Date
    var waitingCount: Int? = nil
    var openURL: URL? = nil

    static func load() -> CurrentTaskSnapshot? {
        guard let data = UserDefaults(suiteName: CloudexShared.groupID)?.data(forKey: "currentTask") else { return nil }
        return try? JSONDecoder().decode(CurrentTaskSnapshot.self, from: data)
    }
}
