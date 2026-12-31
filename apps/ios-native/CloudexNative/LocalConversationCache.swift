import Foundation

struct CachedThreadDetail: Codable, Equatable, Sendable {
    let threadID: String
    let detail: ThreadDetail
    let savedAt: Double
    var liveMessages: [ChatMessage]? = nil
    var liveMessageTurnIDs: [String: String]? = nil
    var pendingOutgoing: ChatMessage? = nil
    var liveRunning: Bool? = nil
    var directoryScope: UUID? = nil
}

final class LocalConversationCache: Sendable {
    static let shared = LocalConversationCache()

    private let rootURL: URL
    private let queue = DispatchQueue(label: "cloudex.conversation-cache", qos: .utility)

    init(rootURL: URL? = nil) {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        self.rootURL = rootURL ?? base.appendingPathComponent("CloudexNative", isDirectory: true)
            .appendingPathComponent("ConversationCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
    }

    // A remote directory needs a matching scope from the controller before
    // loading. Local history keeps its existing, offline-readable array format.
    func loadProjects(profileID: String, scope: UUID? = nil) -> [CloudexProject]? {
        queue.sync {
            let url = projectsFileURL(profileID: profileID)
            guard let scope else { return read([CloudexProject].self, from: url) }
            guard let snapshot = read(ProjectSnapshot.self, from: url), snapshot.directoryScope == scope else { return nil }
            return snapshot.projects
        }
    }

    func saveProjects(_ projects: [CloudexProject], profileID: String, scope: UUID? = nil) {
        queue.async {
            let url = self.projectsFileURL(profileID: profileID)
            if let scope { self.write(ProjectSnapshot(projects: projects, directoryScope: scope), to: url) }
            else { self.write(projects, to: url) }
        }
    }

    private func projectsFileURL(profileID: String) -> URL {
        let safeID = profileID.replacingOccurrences(of: "/", with: "_")
        // Older project snapshots flattened subagents and lost their parent IDs.
        // Refresh that index while preserving all existing conversation caches.
        return rootURL.appendingPathComponent("projects-v2-\(safeID).json")
    }

    func loadThread(threadID: String, profileID: String, scope: UUID? = nil) -> CachedThreadDetail? {
        queue.sync {
            guard let snapshot = read(CachedThreadDetail.self, from: threadFileURL(threadID, profileID: profileID)),
                  snapshot.directoryScope == scope,
                  snapshot.threadID == threadID, snapshot.detail.thread.id == threadID else { return nil }
            return snapshot
        }
    }

    func invalidateThread(threadID: String, profileID: String) {
        queue.async {
            try? FileManager.default.removeItem(at: self.threadFileURL(threadID, profileID: profileID))
        }
    }

    // Enqueue directly in presentation order; detached Tasks would reorder writes.
    func saveThread(_ snapshot: CachedThreadDetail, profileID: String) {
        guard snapshot.threadID == snapshot.detail.thread.id else { return }
        queue.async {
            let compact = CachedThreadDetail(threadID: snapshot.threadID, detail: self.compactDetail(snapshot.detail),
                savedAt: Date().timeIntervalSince1970, liveMessages: snapshot.liveMessages,
                liveMessageTurnIDs: snapshot.liveMessageTurnIDs, pendingOutgoing: snapshot.pendingOutgoing,
                liveRunning: snapshot.liveRunning, directoryScope: snapshot.directoryScope)
            self.write(compact, to: self.threadFileURL(snapshot.threadID, profileID: profileID))
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    private func compactDetail(_ detail: ThreadDetail) -> ThreadDetail {
        let turns = detail.turns.map { turn in
            // The timeline has no expandable process row for active or unclassified turns.
            guard let status = turn.status?.lowercased(),
                  !["inprogress", "in_progress", "active", "running"].contains(status) else { return turn }
            let items = turn.items ?? []
            let finalAgentIndex = turn.finalAnswerIndex
            let visibleItems = items.enumerated().compactMap { index, item -> TurnItem? in
                // Keep the same receipts and artifacts as a compact server page, even offline.
                if item.type == "userMessage" || index == finalAgentIndex || item.attachments?.isEmpty == false
                    || item.activity == "approval" || item.status == "failed" || item.status == "declined"
                    || (item.exitCode ?? 0) != 0 { return item }
                guard item.type == "agentMessage" else { return nil }
                let text = item.renderedText
                return text.contains("](") || text.contains("]:") ? item : nil
            }
            // A full response (including an empty one) supersedes its old compact count.
            let omitted = items.count - visibleItems.count
            let missing = turn.processDetailsAreLoaded ? 0 : max(0, turn.processItemCount ?? 0)
            var compact = turn
            compact.items = visibleItems
            compact.processItemCount = min(missing, Int.max - omitted) + omitted
            compact.detailsLoaded = turn.processDetailsAreLoaded && omitted == 0
            return compact
        }
        return ThreadDetail(
            thread: detail.thread,
            turns: turns,
            hasMoreBefore: detail.hasMoreBefore,
            nextBefore: detail.nextBefore
        )
    }

    private func threadFileURL(_ threadID: String, profileID: String) -> URL {
        // Encode the pair, avoiding collisions from replacing slashes with underscores.
        let key = Data("\(profileID.utf8.count):\(profileID)\(threadID)".utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
        return rootURL.appendingPathComponent("thread-v2-\(key).json")
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url, options: [.atomic])
    }
}
