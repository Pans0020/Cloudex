// Appended to AppViewModel.swift only in the temporary --live Release build.
// Use the normal viewer, event subscriptions, row preparation and collection view.
extension AppViewModel {
    func connectToPreview() async {
        let host = ServerProfile(name: "Preview", lanURL: "http://127.0.0.1:18089",
                                 tailscaleURL: "", token: "", connectionMode: .lan)
        profilesLoaded = true
        serverProfiles = [host]
        bindProfile(host)
        selectedAgentProvider = .codex
        modelsLoaded = true
        await start()
    }
}

@MainActor
struct LiveListProbe: View {
    let parent: AppViewModel
    @State private var viewer: AppViewModel?
    private static let childID = "10000000-0000-4000-8000-000000000001"
    private static var visible: [ChatMessage] = []
    private static var match: ((ChatMessage) -> Bool)?
    private static var refresh: Double?
    private static var read: Double?
    private static var readCount = 0
    private static var finished: Double?

    // Only the child viewer can trigger these observations. Multiple notices
    // from the project and thread streams often describe the same disk write.
    static func willRefresh(_ id: String) {
        if id == childID && match != nil && refresh == nil { refresh = CACurrentMediaTime() }
    }

    static func willRead(_ id: String) {
        guard id == childID && match != nil else { return }
        if read == nil { read = CACurrentMediaTime() }
        readCount += 1
    }

    // Called when UIKit has applied the snapshot and resolved the visible row positions.
    // This measures availability to the list, not GPU presentation or human reaction time.
    static func settled(_ rows: [ChatMessage]) {
        visible = rows
        if let match, finished == nil, rows.contains(where: match) { finished = CACurrentMediaTime() }
    }

    private static func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !ready() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func measure(_ event: String, matches: @escaping (ChatMessage) -> Bool) async throws -> [String: Double] {
        try await Task.sleep(for: .milliseconds(350))
        guard !visible.contains(where: matches) else { throw URLError(.badServerResponse) }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:18089/fixture-control")!, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(["history": event])
        refresh = nil
        read = nil
        readCount = 0
        finished = nil
        match = matches
        defer { match = nil }
        let start = CACurrentMediaTime()
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        try await waitUntil { finished != nil }
        guard let refresh, let read, let finished, start <= refresh, refresh <= read, read <= finished else {
            throw URLError(.cannotParseResponse)
        }
        // Keep counting snapshot reads after the row appears so duplicate
        // requests from the two event streams are visible in the report.
        try await Task.sleep(for: .milliseconds(200))
        let key = event == "late-command" ? "lateCommand" : event
        return [
            key + "Ms": (finished - start) * 1_000,
            key + "Reads": Double(readCount),
            key + "ToNoticeMs": (refresh - start) * 1_000,
            key + "BeforeReadMs": (read - refresh) * 1_000,
            key + "ReadToListMs": (finished - read) * 1_000
        ]
    }

    private func run() async throws -> [String: Double] {
        await parent.connectToPreview()
        guard let child = parent.allThreads.first?.descendant(withID: Self.childID),
              child.isSubagent else { throw URLError(.resourceUnavailable) }
        let reader = AppViewModel(readOnlyParent: parent)
        viewer = reader
        await reader.startReadOnlyViewer(child)
        try await Self.waitUntil { Self.visible.contains { $0.text.contains("正在模拟网络中断") } }
        let complete = try await Self.measure("complete") { $0.text.contains("只下载缺失的地图切片") }
        guard let row = reader.renderedMessages.first(where: { $0.role == .processSummary }),
              let turn = row.sourceTurnID,
              await reader.loadTurnDetails(turnID: turn, expanding: row.id) else { throw URLError(.cannotDecodeContentData) }
        try await Self.waitUntil { Self.visible.contains { $0.processExpanded && $0.processDetailsLoaded } }
        let late = try await Self.measure("late-command") {
            $0.processExpanded && $0.processItems?.contains(where: { $0.itemID == "verify" }) == true
        }
        let restart = try await Self.measure("restart") { $0.text.contains("再测一次切换网络的情况") }
        return complete.merging(late) { _, value in value }.merging(restart) { _, value in value }
    }

    var body: some View {
        NavigationStack {
            if let viewer {
                ContentView(expectedThreadID: Self.childID, onClose: {})
                    .environmentObject(viewer)
            } else { ProgressView() }
        }
        .task {
            let report = URL.documentsDirectory.appendingPathComponent("rows.json")
            do {
                let values = try await run()
                try JSONEncoder().encode(values).write(to: report, options: .atomic)
            } catch {
                let failure = ["error": String(describing: error), "visible": Self.visible.map(\.role.rawValue).joined(separator: ",")]
                try? JSONEncoder().encode(failure).write(to: report, options: .atomic)
            }
        }
    }
}
