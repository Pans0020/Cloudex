import SwiftUI

enum ConversationRoute {
    case review(id: String, key: String, profileID: String?)
    case task(TaskDestination)

    var profileID: String? {
        switch self {
        case .review(_, _, let profile): profile
        case .task(let target): target.profileID
        }
    }
}

// A notification can arrive with a sheet still on screen. Do not replace
// its presenter (or its unsaved text) until that sheet closes.
private struct ProtectedEditor: ViewModifier {
    let model: AppViewModel
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { model.beginEditing(id) }
            .onDisappear { model.endEditing(id) }
    }
}

extension View {
    func protectEdits(_ model: AppViewModel) -> some View {
        modifier(ProtectedEditor(model: model))
    }
}

// The widget URL never contains a host address, credential or conversation ID.
// Delayed WidgetKit timelines can still point to a few recent conversations.
struct TaskDestination: Codable, Equatable {
    let profileID: String
    let threadID: String
    let provider: AgentProvider

    init?(profileID: String?, thread: CloudexThread?) {
        guard let profileID, !profileID.isEmpty, let thread, !thread.isSubagent, !thread.id.isEmpty,
              let provider = AgentProvider(rawValue: thread.provider ?? AgentProvider.codex.rawValue) else { return nil }
        self.profileID = profileID
        threadID = thread.id
        self.provider = provider
    }

    func resolve(on profile: String?, in projects: [CloudexProject]) -> (CloudexThread, String?)? {
        guard profileID == profile else { return nil }
        for project in projects {
            if let thread = project.threads.first(where: {
                $0.id == threadID && $0.archiveScope == nil && TaskDestination(profileID: profile, thread: $0) == self
            }) {
                return (thread, project.isNoProjectLike ? nil : project.cwd)
            }
        }
        return nil
    }
}

struct WidgetLinks {
    private struct Link: Codable {
        let url: URL
        let destination: TaskDestination
    }

    let defaults: UserDefaults
    private let key = "cloudex.widgetLinks"

    private var links: [Link] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([Link].self, from: data)) ?? []
    }

    func clear() {
        defaults.removeObject(forKey: key)
    }

    func url(for destination: TaskDestination, identifier: UUID = UUID()) -> URL? {
        var entries = links.filter { $0.destination.profileID == destination.profileID }
        if let first = entries.first, first.destination == destination { return first.url }
        guard let scheme = Bundle.main.bundleIdentifier,
              let url = URL(string: "\(scheme)://task/\(identifier.uuidString)") else { return nil }
        let link = entries.first { $0.destination == destination } ?? Link(url: url, destination: destination)
        entries.removeAll { $0.destination == destination }
        entries.insert(link, at: 0)
        guard let data = try? JSONEncoder().encode(Array(entries.prefix(8))) else { return nil }
        defaults.set(data, forKey: key)
        return link.url
    }

    func destination(for url: URL) -> TaskDestination? {
        links.first { $0.url.absoluteString == url.absoluteString }?.destination
    }
}

struct CurrentWork: Equatable {
    private(set) var waiting = 0
    private(set) var running = 0
    private(set) var preferred: CloudexThread?

    init(projects: [CloudexProject], requests: Set<String>, selected: String?) {
        for project in projects {
            for thread in project.threads where !thread.isSubagent {
                switch thread.workStatus(requests: requests) {
                case .pending:
                    if waiting == 0 { preferred = nil }
                    waiting += 1
                case .running:
                    running += 1
                    if waiting > 0 { continue }
                case nil:
                    continue
                }
                if preferred == nil || thread.id == selected ||
                    (preferred?.id != selected && (thread.updatedAt ?? 0) > (preferred?.updatedAt ?? 0)) {
                    preferred = thread
                }
            }
        }
    }
}
