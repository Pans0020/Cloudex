import Foundation
import Combine
import SwiftUI
import UIKit
import WidgetKit
import ImageIO
import CryptoKit

@MainActor
enum AttachmentImageCache {
    private static let diskQueue = DispatchQueue(label: "cloudex.thumbnail-cache", qos: .utility)
    private static let diskRoot = (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true))
        .appendingPathComponent("CloudexNative/Thumbnails", isDirectory: true)
    private static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 20 * 1024 * 1024
        return cache
    }()

    static func image(path: String, server: String) -> UIImage? {
        images.object(forKey: "\(server)|\(path)" as NSString)
    }

    static func cachedImage(path: String, server: String) async -> UIImage? {
        if let image = image(path: path, server: server) { return image }
        let url = diskFile(path: path, server: server)
        let data: Data? = await withCheckedContinuation { continuation in
            diskQueue.async { continuation.resume(returning: try? Data(contentsOf: url)) }
        }
        guard let data, !Task.isCancelled else { return nil }
        return await prepare(data, path: path, server: server, persist: false)
    }

    private static func diskFile(path: String, server: String) -> URL {
        let key = SHA256.hash(data: Data("\(server.utf8.count):\(server)\(path)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return diskRoot.appendingPathComponent(key + ".png")
    }

    static func prepare(_ data: Data, path: String, server: String, persist: Bool = true) async -> UIImage? {
        let image = await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 520,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { return nil as UIImage? }
            return UIImage(cgImage: thumbnail)
        }.value
        if let image {
            images.setObject(image, forKey: "\(server)|\(path)" as NSString,
                             cost: Int(image.size.width * image.size.height * 4))
            if persist {
                let url = diskFile(path: path, server: server)
                diskQueue.async {
                    guard let data = image.pngData() else { return }
                    let directory = url.deletingLastPathComponent()
                    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try? data.write(to: url, options: .atomic)
                    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
                    let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                        includingPropertiesForKeys: Array(keys))) ?? []
                    let entries = files.compactMap { file -> (URL, Int, Date)? in
                        guard let values = try? file.resourceValues(forKeys: keys) else { return nil }
                        return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
                    }.sorted { $0.2 < $1.2 }
                    var bytes = entries.reduce(0) { $0 + $1.1 }
                    for (file, size, _) in entries where bytes > 40 * 1024 * 1024 {
                        try? FileManager.default.removeItem(at: file)
                        bytes -= size
                    }
                }
            }
        }
        return image
    }

    #if DEBUG
    static func checkDiskRestore() async {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 60))
        let image = renderer.image { context in
            UIColor.systemBlue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 100, height: 60))
        }
        let path = "/thumbnail-regression-\(UUID()).png"
        let first = APIClient(serverURL: "https://same.invalid", token: "one", profileID: "account-a")
        let second = APIClient(serverURL: first.serverURL, token: "two", profileID: "account-b")
        let alternate = APIClient(serverURL: "https://alternate.invalid", token: first.token, profileID: "account-a")
        _ = await prepare(image.pngData()!, path: path, server: first.cacheScope)
        precondition(Self.image(path: path, server: second.cacheScope) == nil)
        await withCheckedContinuation { continuation in diskQueue.async { continuation.resume() } }
        images.removeAllObjects()
        let otherAccount = await cachedImage(path: path, server: second.cacheScope)
        let restored = await cachedImage(path: path, server: alternate.cacheScope)
        precondition(restored != nil, "The paired computer must keep its thumbnails on the alternate route")
        precondition(otherAccount == nil, "The new account loaded a previous account’s thumbnail")
        try? FileManager.default.removeItem(at: diskFile(path: path, server: first.cacheScope))
    }
    #endif
}

// A single, in-memory sample of the existing foreground health check. Only
// the status page observes its clock, so chat rows don't refresh on every tick.
@MainActor
final class SyncDiagnostics: ObservableObject {
    private struct Sample {
        let date: Date
        let health: HealthResponse?
        let elapsed: Int?
    }

    @Published private var sample: Sample?
    var checkedAt: Date? { sample?.date }
    var elapsedMs: Int? { sample?.elapsed }
    var reachability: Bool? { sample.map { $0.health?.ok == true } }
    var historySource: String? { sample?.health?.historySource }
    var compressedHistory: Bool? { sample?.health?.compressedHistory }
    var codexConnected: Bool? { sample?.health?.codexConnected }

    func record(_ health: HealthResponse?, startedAt: ContinuousClock.Instant) {
        let elapsed = startedAt.duration(to: .now).components
        let ms = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        sample = Sample(date: Date(), health: health, elapsed: health == nil ? nil : max(1, Int(ms)))
    }

    func reset() { sample = nil }
}

@MainActor
final class AppViewModel: ObservableObject {
    private let isReadOnlyViewer: Bool
    var activityPreferences: ChatDetailPreferences {
        isReadOnlyViewer || selectedThread?.isSubagent == true ? chatDetails.inspectingActivity : chatDetails
    }
    var isReadOnlyConversation: Bool { isReadOnlyViewer || selectedThread?.isSubagent == true || selectedThread?.canAcceptDirectInput == false }
    enum ConversationLoadState: Equatable {
        case idle, loading, ready, syncing, failed(String)
    }
    @Published private(set) var conversationLoadState: ConversationLoadState = .idle
    @Published private(set) var isRefreshing = false
    private var expandedProcessIDs: Set<String> = []
    @Published var chatDetails = ChatDetailPreferences.load() {
        didSet {
            guard !isReadOnlyViewer, chatDetails != oldValue else { return }
            if let data = try? JSONEncoder().encode(chatDetails) {
                UserDefaults.standard.set(data, forKey: ChatDetailPreferences.storageKey)
            }
            if chatDetails.tools && !oldValue.tools, let selectedThreadID, isForeground {
                Task { [weak self] in await self?.loadThread(selectedThreadID, force: true) }
            }
        }
    }
    @Published var serverURL: String
    @Published var lanServerURL: String
    @Published var tailscaleServerURL: String
    @Published var connectionMode: ConnectionMode
    @Published var authToken: String
    @Published var selectedAgentProvider: AgentProvider
    @Published private(set) var selectedModelID = ""
    @Published private(set) var selectedEffortID = ""
    @Published private(set) var selectedServiceTierID = ""
    private var modelSelectionIsManual = false
    private var conversationModel: (id: String, effort: String?, updatedAt: Double) = ("", nil, 0)
    @Published var codexMode: CodexExecutionMode
    @Published var claudeMode: ClaudeExecutionMode
    @Published private(set) var pinnedThreadIDs: Set<String> = []
    private var pendingLegacyPins: Set<String> = []
    @Published var projects: [CloudexProject] = [] {
        didSet {
            updateSelectedSnapshot()
            migrateLegacyPins()
        }
    }
    @Published var renderedMessages: [ChatMessage] = []
    @Published private(set) var isPreparingInitialMessages = false
    @Published var pendingOutgoing: ChatMessage? { didSet { rebuildRenderedMessages() } }
    @Published var models: [CodexModel] = []
    @Published var selectedProjectCWD: String?
    @Published private var liveUsage: CloudexUsage?
    var displayedUsage: CloudexUsage? { liveUsage ?? latestDetail?.thread.usage }
    var conversationGeneration: Int { threadOpenGeneration }
    @Published var selectedThreadID: String? {
        didSet {
            guard oldValue != selectedThreadID else { return }
            updateSelectedSnapshot()
            scheduleTaskSnapshot()
            presentedInput = nil
            resetConversationControls()
        }
    }
    @Published var collaborationMode = "default"
    @Published var collaborationModes: [String] = []
    @Published var collaborationModeError: String?
    @Published var queueItems: [QueuedMessage] = []
    @Published var queuePaused = false
    @Published var queueError: String?
    private var queueUploads = Set<String>()
    private var queueRevision = -1
    private var queueScope = ""
    private func resetConversationControls() {
        collaborationMode = UserDefaults.standard.string(forKey: collaborationPreferenceKey) ?? "default"
        collaborationModes = []; collaborationModeError = nil
        queueItems = []; queuePaused = false; queueError = nil; queueScope = ""; queueRevision = -1
    }
    @Published var detail: ThreadDetail? {
        didSet {
            directoryChanged.send()
            if searchReturnDetail == nil { reconcilePersistedOutgoing() }
            rebuildRenderedMessages()
        }
    }
    let composerDraft: ComposerDraft
    var draft: String {
        get { composerDraft.text }
        set { composerDraft.text = newValue }
    }
    @Published var pendingSteerDraft = "" {
        didSet { if oldValue != pendingSteerDraft { composerDraft.saveSteering(pendingSteerDraft) } }
    }
    @Published var status = cloudexLocalized("未连接")
    @Published var isServerReachable = false {
        didSet { if !isServerReachable { updateThreadCapabilities(nil) } }
    }
    let readStates = DirectoryReadStates()
    @Published private(set) var supportsThreadRename = false
    @Published private(set) var supportsThreadUnarchive = false
    @Published private(set) var supportsCLIThreadUnarchive = false
    var canShowArchives: Bool {
        selectedAgentProvider == .codex ? supportsThreadUnarchive : supportsCLIThreadUnarchive
    }
    @Published private(set) var archivesLocally = false

    // Only a visible inspector subscribes. Never persist objectives or trigger
    // another history read when a goal changes during a running turn.
    let threadGoalEvents = PassthroughSubject<ThreadGoalEvent, Never>()
    @Published private(set) var supportsThreadGoal = false
    var goalThreadID: String? {
        guard supportsThreadGoal, isServerReachable, !isReadOnlyConversation,
              let thread = selectedThread, thread.isCodexMain, thread.id == selectedThreadID else { return nil }
        return thread.id
    }

    func readGoal(_ id: String) async throws -> ThreadGoal? {
        guard id == goalThreadID else { throw CancellationError() }
        #if DEBUG
        if Self.usingLocalFixtures, ProcessInfo.processInfo.arguments.contains("--ui-fixture") {
            guard ProcessInfo.processInfo.arguments.contains("--ui-goal-fixture"), id == "workspace-0-0" else { return nil }
            return ThreadGoal(threadId: id, objective: "断线后保留未发草稿，重新连上时从上次读到的位置继续。",
                              status: "active", tokenBudget: 60000, tokensUsed: 24860, timeUsedSeconds: 438, updatedAt: 1)
        }
        #endif
        let generation = threadOpenGeneration
        let response: ThreadGoalResponse
        do {
            response = try await routedGet(client.threadPath(id, action: "goal"))
        } catch APIClientError.server(status: 501, message: _) {
            // A newly connected controller may discover an older Codex peer.
            if generation == threadOpenGeneration && goalThreadID == id { supportsThreadGoal = false }
            return nil
        }
        guard id == goalThreadID, generation == threadOpenGeneration else { throw CancellationError() }
        guard response.goal?.valid(for: id) != false else { throw APIClientError.invalidResponse }
        return response.goal
    }

    private func updateThreadCapabilities(_ health: HealthResponse?) {
        readStates.setAvailable(health?.threadReadState == true && !isReadOnlyViewer)
        let rename = health?.threadRename == true && !isReadOnlyViewer
        let unarchive = health?.threadUnarchive == true && !isReadOnlyViewer
        let localRestore = health?.cliThreadUnarchive == true && !isReadOnlyViewer
        let local = health?.historySource == "cli-local"
        let goal = health?.threadGoal == true && !isReadOnlyViewer
        if supportsThreadGoal != goal { supportsThreadGoal = goal }
        if supportsThreadRename != rename { supportsThreadRename = rename }
        if supportsThreadUnarchive != unarchive { supportsThreadUnarchive = unarchive }
        if supportsCLIThreadUnarchive != localRestore { supportsCLIThreadUnarchive = localRestore }
        if archivesLocally != local { archivesLocally = local }
    }
    @Published private var sendingRequestID: UUID?
    @Published private var stopping: (generation: Int, turn: String?)?
    var isBusy: Bool {
        sendingRequestID != nil || (stopping?.generation == threadOpenGeneration && active && stopping?.turn == currentTurnID)
    }
    @Published var isOpeningThread = false
    @Published private(set) var isLoadingOlderTurns = false
    @Published var isCreatingNew = false
    // Token fragments are internal state; only coalesced rendered messages notify the UI.
    private var liveMessages: [ChatMessage] = [] { didSet { scheduleRenderedMessagesRebuild() } }
    @Published var liveRunning = false {
        didSet { if oldValue && !liveRunning { rebuildRenderedMessages() } }
    }
    @Published var localError: String? { didSet { rebuildRenderedMessages() } }
    @Published var attachedFiles: [RemoteFileEntry] = [] {
        didSet { if oldValue != attachedFiles { composerDraft.saveFiles(attachedFiles) } }
    }
    @Published private(set) var approvalFailures: [String: String] = [:]
    @Published var pendingApprovals: [ApprovalRequest] = [] {
        didSet {
            // An RPC id may be reused. Keep a failure only for the exact unanswered request.
            for previous in oldValue where approvalFailures[previous.id] != nil && !pendingApprovals.contains(previous) {
                approvalFailures[previous.id] = nil
            }
            scheduleTaskSnapshot()
        }
    }
    // Volatile only. A new key, changed request or host must retire the previous draft.
    struct QuestionDraft {
        var values: [String: String] = [:]
        var options: [String: String] = [:]
    }
    private var questionDrafts: [String: QuestionDraft] = [:]

    func questionDraft(for input: InputRequest) -> QuestionDraft {
        guard input.isQuestion, input.canRespond, let key = input.requestKey,
              pendingInputs.contains(input) else { return QuestionDraft() }
        return questionDrafts[key] ?? QuestionDraft()
    }

    func keepQuestionDraft(_ draft: QuestionDraft, for input: InputRequest) {
        guard input.isQuestion, input.canRespond, let key = input.requestKey, pendingInputs.contains(input),
              let questions = input.questions else { return }
        let allowed = Set(questions.compactMap { $0.isSecret == true ? nil : $0.id })
        questionDrafts[key] = QuestionDraft(values: draft.values.filter { allowed.contains($0.key) },
                                            options: draft.options.filter { allowed.contains($0.key) })
    }

    @Published var pendingInputs: [InputRequest] = [] {
        didSet {
            for old in oldValue where !pendingInputs.contains(old) {
                if let key = old.requestKey { questionDrafts[key] = nil }
            }
            scheduleTaskSnapshot()
        }
    }
    @Published private(set) var resolvingTask: UUID?
    private var taskSyncTime: Date?
    private var taskSnapshotScheduled = false
    var widgetLinks: WidgetLinks {
        #if DEBUG
        // The composer is reset at launch. Widget links must survive a cold launch.
        if Self.usingLocalFixtures { return WidgetLinks(defaults: UserDefaults(suiteName: "cloudex.ui.links")!) }
        #endif
        return WidgetLinks(defaults: .standard)
    }
    @Published var presentedInput: InputRequest?
    @Published var systemMessages: [ChatMessage] = [] { didSet { rebuildRenderedMessages() } }
    @Published var pendingMessageJump: PendingMessageJump?
    @Published var threadNavigationRequest: ThreadNavigationRequest?
    @Published var notifyApprovals: Bool
    @Published var notifyTaskSuccess: Bool
    @Published var notifyTaskFailure: Bool
    @Published private(set) var profileStorageError: String?
    @Published private(set) var isReadingProfiles = false
    private var profileLoad: Task<[ServerProfile], Error>?
    private var readSession = URLSession.shared
    private var profilesLoaded = false
    private var savingProfiles = false
    private static var usingLocalFixtures: Bool {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("--ui-fixture") || arguments.contains("--ui-cache-regression")
            || arguments.contains("--ui-live-history")
        #else
        return false
        #endif
    }
    @Published private(set) var serverProfiles: [ServerProfile] = []
    @Published private(set) var serverOverviews: [String: ServerOverview] = [:]
    @Published private(set) var pendingShares: [SharedItem] = []
    private var inboxRevision = 0
    #if DEBUG
    private var fixtureInboxURL: URL?
    #endif
    @Published var selectedServerProfileID: String? {
        didSet {
            guard selectedServerProfileID != oldValue else { return }
            clearModelCatalog()
            restorePins()
        }
    }

    private let globalSSE = SSEClient()
    private let threadSSE = SSEClient()
    let syncDiagnostics = SyncDiagnostics()
    var globalStreamOpen: Bool { globalSSE.isOpen }
    var selectedThreadStreamOpen: Bool? { selectedThreadID == nil ? nil : threadSSE.isOpen }
    private var threadLease: ThreadStreamLease?
    private var networkWasUnavailable = false
    private let conversationCache: LocalConversationCache
    private var cacheCheckpointTask: Task<Void, Never>?
    private struct TurnItemKey: Hashable {
        let turnID: String?
        let id: String
    }
    private var replayedMessageText: [TurnItemKey: String] = [:]
    private var replayNeedsRefresh = false
    private var cachedOlderTurns: [CloudexTurn] = []
    private var lastCachedConversation: CachedThreadDetail?
    private var detailRequestInFlight: UUID?
    private var detailRefreshPending = false
    private var detailPageTask: Task<ThreadDetail, Error>?
    private var searchReturnDetail: ThreadDetail? {
        didSet {
            directoryChanged.send()
            if searchReturnDetail != nil { reconcilePersistedOutgoing() }
        }
    }
    private var latestDetail: ThreadDetail? { searchReturnDetail ?? detail }
    var isViewingSearchWindow: Bool { searchReturnDetail != nil }
    private var refreshGeneration: Int?
    private var initialCacheLoadGeneration: Int?
    private var pollTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var overviewGeneration = 0
    private var connectionGeneration = 0
    private var modelsLoaded = false
    private var modelsLoadingGeneration: Int?
    private var modelsLoading: Bool { modelsLoadingGeneration == connectionGeneration }
    private var started = false
    private var isForeground = true
    private var streamsStarted = false
    private var lastThreadEventID = 0
    private var threadStreamReplaying = false
    private var threadReplayIsIncremental = false
    private var threadEventRevision = 0
    private var projectEventRevision = 0
    private var directoryScope: UUID?
    private var approvalEventRevision = 0
    private var inputEventRevision = 0
    private var pendingRequestsGeneration: Int?
    private var detailLoadGeneration = 0
    private var threadOpenGeneration = 0
    private var olderTurnsLoadGeneration = 0
    private var olderTurnsPageTask: Task<ThreadDetail, Error>?
    private var summaryPartIndices: [TurnItemKey: Int] = [:]
    private var suppressedCompactionMessageIDs = Set<TurnItemKey>()
    private var liveOrderingClock: Double = 0
    private var activeTurnNotificationKeys: [String: String] = [:]
    private var sentTaskResultNotificationKeys = Set<String>()
    private var renderedMessagesRebuildTask: Task<Void, Never>?
    private var nextLiveRefresh = ContinuousClock.now
    private var eventReloadTask: Task<Void, Never>?
    private var nextEventRead: ContinuousClock.Instant?
    private enum HistoryNotice { case directory, history }
    private var pendingHistoryNotice: HistoryNotice?
    private var terminalReloadTask: Task<Void, Never>?
    // Several turns can finish while the latest page still shows the first running.
    // Forget these IDs whenever we leave or reset this conversation.
    private var finishedTurnIDs = Set<String>()
    // Older controllers omit the turn ID. A nil entry covers the entire thread.
    private var removedTurnsByItem: [String: Set<String?>] = [:]
    private var historyGeneration = 0
    private var renderEpoch = 0
    private var renderRequestID = 0
    private var publishedRenderID = 0
    private var pendingRender: (epoch: Int, id: Int, messages: [ChatMessage])?
    private var renderPreparationTask: Task<Void, Never>?

    init(conversationCache: LocalConversationCache = .shared, readOnlyParent: AppViewModel? = nil) {
        self.conversationCache = conversationCache
        isReadOnlyViewer = readOnlyParent != nil
        #if DEBUG
        composerDraft = ComposerDraft(defaults: Self.usingLocalFixtures ? Self.fixtureDraftDefaults : .standard)
        #else
        composerDraft = ComposerDraft()
        #endif
        let defaults = UserDefaults.standard
        lanServerURL = ""
        tailscaleServerURL = ""
        connectionMode = .automatic
        serverURL = ""
        authToken = ""
        selectedAgentProvider = AgentProvider(rawValue: defaults.string(forKey: "cloudex.agentProvider") ?? "") ?? .codex
        codexMode = CodexExecutionMode(
            rawValue: defaults.string(forKey: "cloudex.codexMode") ?? ""
        ) ?? .requestApproval
        claudeMode = ClaudeExecutionMode(
            rawValue: defaults.string(forKey: "cloudex.claudeMode") ?? ""
        ) ?? .manual
        notifyApprovals = defaults.object(forKey: "cloudex.notifyApprovals") as? Bool ?? true
        notifyTaskSuccess = defaults.object(forKey: "cloudex.notifyTaskSuccess") as? Bool ?? true
        notifyTaskFailure = defaults.object(forKey: "cloudex.notifyTaskFailure") as? Bool ?? true
        if let parent = readOnlyParent {
            serverURL = parent.serverURL
            lanServerURL = parent.lanServerURL
            tailscaleServerURL = parent.tailscaleServerURL
            connectionMode = parent.connectionMode
            authToken = parent.authToken
            serverProfiles = parent.serverProfiles
            selectedServerProfileID = parent.selectedServerProfileID
            selectedAgentProvider = parent.selectedAgentProvider
            models = parent.models
            modelsLoaded = parent.modelsLoaded
            directoryScope = parent.directoryScope
            projects = parent.projects
            chatDetails = parent.chatDetails
            isServerReachable = parent.isServerReachable
            pendingSteerDraft = ""
            profilesLoaded = true
        } else {
            profilesLoaded = Self.usingLocalFixtures
            if !profilesLoaded { beginProfileLoad() }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--ui-live-history") {
                let fixtureID = ProcessInfo.processInfo.environment["CLOUDEX_TEST_PROFILE_ID"].flatMap(UUID.init(uuidString:))
                let host = ServerProfile(id: (fixtureID ?? UUID()).uuidString, name: "Mac",
                                         lanURL: "http://127.0.0.1:18089", tailscaleURL: "", token: "", connectionMode: .lan)
                serverProfiles = [host]
                bindProfile(host)
            }
            #endif
        }
        rebuildRenderedMessages()
    }

    private func beginProfileLoad() {
        guard !profilesLoaded, profileLoad == nil else { return }
        isReadingProfiles = true
        profileLoad = Task.detached(priority: .userInitiated) { try ServerProfileStore().load() }
    }

    private func loadProfilesIfNeeded() async -> Bool {
        if profilesLoaded { return true }
        beginProfileLoad()
        guard let load = profileLoad else { return false }
        defer { isReadingProfiles = false; profileLoad = nil }
        do {
            let stored = try await load.value
            guard !profilesLoaded else { return true }
            profilesLoaded = true
            profileStorageError = nil
            serverProfiles = stored.sorted { $0.lastUsedAt > $1.lastUsedAt }
            let defaults = UserDefaults.standard
            let previous = defaults.string(forKey: "cloudex.selectedServerProfileID")
            let selected = serverProfiles.first { $0.id == previous } ?? serverProfiles.first
            composerDraft.importLegacy(profileID: previous ?? selected?.id, active: true)
            for profile in serverProfiles where profile.id != (previous ?? selected?.id) {
                composerDraft.importLegacy(profileID: profile.id, active: false)
            }
            bindProfile(selected)
            return true
        } catch {
            profileStorageError = cloudexLocalized("无法读取连接信息，请解锁设备后重试。")
            return false
        }
    }

    private func persistProfiles(_ profiles: [ServerProfile]) async -> Bool {
        guard profilesLoaded, !savingProfiles, !isReadOnlyViewer else { return false }
        savingProfiles = true
        defer { savingProfiles = false }
        do {
            if !Self.usingLocalFixtures {
                try await Task.detached(priority: .userInitiated) { try ServerProfileStore().save(profiles) }.value
            }
            serverProfiles = profiles
            overviewGeneration += 1
            serverOverviews = serverOverviews.filter { id, _ in profiles.contains { $0.id == id } }
            profileStorageError = nil
            return true
        } catch {
            profileStorageError = cloudexLocalized("无法保存连接信息，请解锁设备后重试。")
            return false
        }
    }

    private func selectDraft(profileID: String?, target: String?, move: Bool = false) {
        guard !isReadOnlyViewer else { return }
        if let saved = composerDraft.activate(profileID: profileID, target: target, move: move,
                                               files: attachedFiles, steering: pendingSteerDraft) {
            attachedFiles = saved.files
            pendingSteerDraft = saved.steering
        }
    }

    private func openConversationDraft(_ threadID: String?, move: Bool = false) {
        let target = threadID.map { "thread:" + $0 }
            ?? "new:\(selectedAgentProvider.rawValue):\(selectedProjectCWD ?? "")"
        selectDraft(profileID: selectedServerProfileID ?? temporaryProfileID, target: target, move: move)
    }

    private func bindProfile(_ profile: ServerProfile?) {
        if selectedServerProfileID != profile?.id {
            hostAgentProviders = nil
            selectDraft(profileID: profile?.id, target: nil)
        }
        selectedServerProfileID = profile?.id
        if !Self.usingLocalFixtures { UserDefaults.standard.set(profile?.id, forKey: "cloudex.selectedServerProfileID") }
        lanServerURL = normalizedURL(profile?.lanURL ?? "")
        tailscaleServerURL = normalizedURL(profile?.tailscaleURL ?? "")
        connectionMode = profile?.connectionMode ?? .automatic
        serverURL = normalizedURL(profile?.activeURL ?? "")
        authToken = profile?.token ?? ""
    }

    private func restoreProjectsIfNeeded() async {
        guard let profile = selectedServerProfileID, projects.isEmpty, taskSyncTime == nil else { return }
        let generation = connectionGeneration
        let scope = directoryScope, revision = projectEventRevision
        let cache = conversationCache
        let cached = await Task.detached(priority: .userInitiated) { cache.loadProjects(profileID: profile, scope: scope) }.value
        // An empty, freshly synced directory must also supersede a nonempty cached one.
        guard selectedServerProfileID == profile, generation == connectionGeneration,
              scope == directoryScope, revision == projectEventRevision,
              taskSyncTime == nil, projects.isEmpty, let cached else { return }
        projects = cached
    }

    private let temporaryProfileID = UUID().uuidString
    var client: APIClient {
        APIClient(serverURL: serverURL, token: authToken, profileID: selectedServerProfileID ?? temporaryProfileID,
                  directoryScope: directoryScope)
    }
    var activeServerProfile: ServerProfile? {
        serverProfiles.first { $0.id == selectedServerProfileID }
    }
    var serverProfileTitle: String {
        activeServerProfile?.name ?? (isConnected ? activeConnectionTitle : cloudexLocalized("未连接"))
    }
    var activeConnectionTitle: String {
        serverURL == normalizedURL(tailscaleServerURL) ? "Tailscale" : cloudexLocalized("局域网")
    }
    var selectedProject: CloudexProject? { projects.first { $0.cwd == selectedProjectCWD } }
    var selectedThread: CloudexThread? { detail?.thread }
    private(set) var selectedThreadSnapshot: CloudexThread?
    private func updateSelectedSnapshot() {
        guard let selectedThreadID else { selectedThreadSnapshot = nil; return }
        selectedThreadSnapshot = projects.lazy.flatMap(\.threads).compactMap { $0.descendant(withID: selectedThreadID) }.first
    }
    var selectedSubagents: [CloudexThread] {
        selectedThreadSnapshot?.subagents ?? selectedThread?.subagents ?? []
    }

    // A fork is a separate writable root. Resolve the link against the current
    // host's visible roots, never against untrusted IDs from older snapshots.
    var sourceConversation: CloudexThread? {
        guard !isReadOnlyConversation, selectedAgentProvider == .codex,
              let current = selectedThread, current.id == selectedThreadID,
              let id = current.forkedFromId ?? searchReturnDetail?.thread.forkedFromId
                ?? selectedThreadSnapshot?.forkedFromId, id != current.id else { return nil }
        return projects.lazy.flatMap(\.threads).first {
            $0.id == id && $0.agentProvider == .codex && !$0.isSubagent && $0.canAcceptDirectInput != false
        }
    }

    func openSourceConversation(_ id: String, from threadID: String?) async {
        guard threadID == selectedThreadID, !isBusy, let origin = sourceConversation, origin.id == id,
              let project = projects.first(where: { $0.threads.contains(origin) }) else { return }
        clearMessageJumpRequest()
        threadNavigationRequest = ThreadNavigationRequest(threadID: origin.id)
        await openThread(origin, projectCWD: project.isNoProjectLike ? nil : project.cwd)
    }
    var allThreads: [CloudexThread] { projects.flatMap(\.threads).filter { !$0.isSubagent } }
    @Published private(set) var hostAgentProviders: [AgentProvider]?

    private func updateHostProviders(_ health: HealthResponse) {
        guard !isReadOnlyViewer else { return }
        let providers = AgentProvider.options(for: health.agentProvider)
        if providers != hostAgentProviders { hostAgentProviders = providers }
        // Correct a previous host's preference only while the directory is idle.
        // Calling selectAgentProvider here would start a chat and claim a draft.
        guard let providers, let fallback = providers.first, !providers.contains(selectedAgentProvider),
              selectedThreadID == nil, !isOpeningThread, !isCreatingNew, !isBusy,
              draft.isEmpty, pendingSteerDraft.isEmpty, attachedFiles.isEmpty else { return }
        selectedAgentProvider = fallback
        applyConversationModel(nil, reset: true)
    }

    var availableAgentProviders: [AgentProvider] {
        if let hostAgentProviders {
            // Keep the picker usable if a late check arrives during editing.
            return hostAgentProviders.contains(selectedAgentProvider)
                ? hostAgentProviders : [selectedAgentProvider] + hostAgentProviders
        }
        let found = Set(allThreads.map(\.agentProvider)).union(models.map(\.agentProvider))
        return AgentProvider.allCases.filter { found.contains($0) || $0 == selectedAgentProvider }
    }
    var agentProjects: [CloudexProject] {
        projects.compactMap { project in
            let threads = project.threads.filter { !$0.isSubagent && $0.agentProvider == selectedAgentProvider }
            guard !threads.isEmpty else { return nil }
            return CloudexProject(id: project.id, name: project.name, cwd: project.cwd, threads: threads, updatedAt: project.updatedAt)
        }
    }
    var isConnected: Bool { isServerReachable }
    var active: Bool {
        if liveRunning { return true }
        let latest = searchReturnDetail ?? detail
        if let id = latest?.turns.last?.id, finishedTurnIDs.contains(id) { return false }
        return latest?.thread.isActive == true
    }
    var awaitingAction: Bool {
        guard selectedThreadID != nil else { return false }
        return (selectedThreadSnapshot ?? latestDetail?.thread)?.workStatus(requests: []) == .pending
            || pendingApprovals.contains { ownsRequest(for: $0.threadId) }
            || visibleInput?.blocksTask == true
    }
    var selectedModel: CodexModel? {
        models.first { $0.agentProvider == selectedAgentProvider && $0.identifier == selectedModelID }
    }
    var modelsForSelectedProvider: [CodexModel] {
        var seen = Set<String>()
        return models.filter {
            guard $0.agentProvider == selectedAgentProvider else { return false }
            return seen.insert($0.identifier).inserted
        }
    }
    var availableEfforts: [ReasoningEffortOption] { selectedModel?.supportedReasoningEfforts ?? [] }
    var selectedEffortTitle: String {
        availableEfforts.first { $0.reasoningEffort == selectedEffortID }?.title ?? cloudexLocalized("默认")
    }
    var availableServiceTiers: [ModelServiceTier] {
        selectedAgentProvider == .codex ? selectedModel?.serviceTiers ?? [] : []
    }
    var selectedServiceTierTitle: String {
        if selectedServiceTierID == "default" { return cloudexLocalized("标准") }
        return availableServiceTiers.first { $0.id == selectedServiceTierID }?.title ?? cloudexLocalized("跟随会话")
    }
    var compactModelTitle: String {
        let title = selectedModel?.title
            ?? (!selectedModelID.isEmpty ? selectedModelID : cloudexLocalized(modelsLoading ? "读取中" : "模型"))
        return title
            .replacingOccurrences(of: "GPT-", with: "")
            .replacingOccurrences(of: "gpt-", with: "")
    }
    private func ownsRequest(for threadID: String?) -> Bool {
        guard !isReadOnlyConversation, let selectedThreadID, let threadID else { return false }
        return threadID == selectedThreadID || requestAgent(for: threadID) != nil
    }

    func requestAgent(for threadID: String?) -> CloudexThread? {
        guard let selectedThreadID, let threadID, selectedThreadID != threadID else { return nil }
        return (selectedThreadSnapshot ?? selectedThread)?.descendant(withID: threadID)
    }

    var visibleInputs: [InputRequest] { pendingInputs.filter { ownsRequest(for: $0.threadId) } }
    var visibleInput: InputRequest? {
        let inputs = visibleInputs
        return inputs.first(where: \.blocksTask) ?? inputs.first
    }
    var waitingThreadIDs: Set<String> {
        Set(pendingApprovals.compactMap(\.threadId) + pendingInputs.compactMap(\.waitingThreadID))
    }
    var visibleApprovals: [ApprovalRequest] {
        pendingApprovals.filter { ownsRequest(for: $0.threadId) }
            .sorted { left, right in
                (left.requestedAt ?? 0) < (right.requestedAt ?? 0)
            }
    }

    var navigationTitle: String {
        if isCreatingNew { return cloudexLocalized("新对话") }
        if isReadOnlyConversation { return selectedThread?.agentTitle ?? "Cloudex" }
        if let current = selectedThreadSnapshot, current.name?.isEmpty == false { return current.title }
        return selectedThread?.title ?? selectedThreadSnapshot?.title ?? "Cloudex"
    }

    var projectTitle: String { selectedProject?.displayName ?? cloudexLocalized("选择项目") }

    var messages: [ChatMessage] {
        renderedMessages
    }

    private func isTurnInProgress(_ turn: CloudexTurn) -> Bool {
        guard let status = turn.status?.lowercased() else { return liveRunning }
        return ["inprogress", "in_progress", "active", "running"].contains(status)
    }

    var currentTurnID: String? {
        guard active, let selectedThreadID else { return nil }
        if liveRunning, let current = activeTurnNotificationKeys[selectedThreadID] { return current }
        if let turn = (searchReturnDetail ?? detail)?.turns.last,
           !finishedTurnIDs.contains(turn.id), isTurnInProgress(turn) { return turn.id }
        return nil
    }

    private func recordRunningTurn(_ id: String?, for threadID: String) {
        guard let id, !id.isEmpty, !finishedTurnIDs.contains(id), selectedThreadID == threadID else { return }
        if activeTurnNotificationKeys[threadID] != id {
            // The new turn may finish before the old terminal timer wakes.
            terminalReloadTask?.cancel()
            terminalReloadTask = nil
            activeTurnNotificationKeys[threadID] = id
            liveUsage = nil
        }
        if !liveRunning { liveRunning = true }
    }

    private func reconcileExecution(with page: ThreadDetail, threadID: String) {
        let last = page.turns.last
        let alreadyFinished = last.map { finishedTurnIDs.contains($0.id) } ?? false
        if let current = activeTurnNotificationKeys[threadID], last?.id != current,
           !page.turns.contains(where: { $0.id == current }) {
            // The controller can acknowledge a turn before Desktop persists it.
            // The previous turn may still be marked active in the directory.
            if alreadyFinished { return }
            if !page.thread.isActive,
               pendingOutgoing?.sourceTurnID == current || liveMessages.contains(where: { $0.sourceTurnID == current }) { return }
        }
        let running = page.thread.isActive && !alreadyFinished
        if running, let last, isTurnInProgress(last) {
            recordRunningTurn(last.id, for: threadID)
        } else {
            if liveRunning != running { liveRunning = running }
            if !running {
                activeTurnNotificationKeys.removeValue(forKey: threadID)
                if page.thread.usage != nil { liveUsage = nil }
            }
        }
    }

    var isReceivingReply: Bool {
        guard active, !awaitingAction, let last = renderedMessages.last, last.role == .assistant,
              last.phase != "commentary", !last.text.isEmpty else { return false }
        if let liveTurn = liveMessages.last(where: { $0.id == last.itemID && $0.sourceTurnID == last.sourceTurnID })?.sourceTurnID {
            return currentTurnID.map { $0 == liveTurn } ?? true
        }
        guard let currentTurnID else { return false }
        return last.sourceTurnID == currentTurnID
    }

    // Only the current window is retained. A live delta does not change
    // how the preceding shell commands, attachments and user text are parsed.
    private typealias TimelineRows = (items: [TurnItem], rows: [ChatMessage?])
    private var timelineByTurn: [String: TimelineRows] = [:]

    private func persistedRows(_ items: [TurnItem], turnID: String) -> [ChatMessage?] {
        let old = timelineByTurn[turnID]
        if let old, old.items == items { return old.rows }
        var inputs: [Int] = []
        var rows = items.enumerated().map { index, item in
            if item.type == "userMessage" { inputs.append(index) }
            if let old, index < old.items.count, old.items[index] == item { return old.rows[index] }
            return timelineMessage(from: item, turnID: turnID, fallbackIndex: index)
        }
        // Appending or withdrawing a steer changes whether the first input can be edited.
        for index in inputs { rows[index]?.sharesTurnWithAnotherInput = inputs.count > 1 }
        return rows
    }

    private func liveIndex(_ id: String, turnID: String?) -> Int? {
        liveMessages.lastIndex { $0.id == id && (turnID == nil || $0.sourceTurnID == nil || $0.sourceTurnID == turnID) }
    }

    private func resolvedTurn(for message: ChatMessage, in turns: [CloudexTurn]) -> String? {
        // Some older event streams supply an item ID before the turn ID.
        message.sourceTurnID ?? turns.last { turn in
            turn.items?.contains { item in
                item.id == message.id || (message.isLiveArtifact && item.matchesArtifact(message.id))
            } == true
        }?.id
    }

    private func buildMessages() -> [ChatMessage] {
        var result: [ChatMessage] = []
        var currentRows: [String: TimelineRows] = [:]
        // The page around a search result is not contiguous with the latest
        // turn. Retain its updates offscreen until the user returns.
        let overlays = isViewingSearchWindow ? [] : liveMessages
        let turns = detail?.turns ?? []
        let turnIDs = Set(turns.map(\.id))
        var liveByID: [TurnItemKey: ChatMessage] = [:]
        var liveMessagesByTurn: [String: [ChatMessage]] = [:]
        var newTurns: [ChatMessage] = []
        for message in overlays {
            guard let turnID = resolvedTurn(for: message, in: turns), turnIDs.contains(turnID) else {
                newTurns.append(message)
                continue
            }
            liveByID[TurnItemKey(turnID: turnID, id: message.id)] = message
            liveMessagesByTurn[turnID, default: []].append(message)
        }
        for turn in turns {
            let items = turn.items ?? []
            let persisted = persistedRows(items, turnID: turn.id)
            currentRows[turn.id] = (items, persisted)
            let shouldFoldProcess = turn.status != nil && !isTurnInProgress(turn)
            let stopped = turn.failureDescription != nil
            let liveForTurn = liveMessagesByTurn[turn.id] ?? []
            let unmatched: [ChatMessage]
            if liveForTurn.isEmpty {
                unmatched = []
            } else {
                let ids = Set(items.compactMap(\.id))
                unmatched = liveForTurn.filter { message in
                    guard !ids.contains(message.id) else { return false }
                    if message.isLiveArtifact, items.contains(where: { $0.matchesArtifact(message.id) }) { return false }
                    // Older HTTP snapshots may assign a different ID to an already
                    // finished reply. Its explicit phase wins over an unlabelled echo.
                    guard shouldFoldProcess, message.role == .assistant, !message.text.isEmpty else { return true }
                    return !items.contains { item in
                        item.type == "agentMessage" && (item.phase == "commentary") == (message.phase == "commentary")
                            && normalizedMessageText(item.renderedText) == normalizedMessageText(message.text)
                    }
                }
            }
            // Match IDs before comparing fallback text. Both sources can contain
            // the same progress item when a compact turn expands during replay.
            func row(_ item: TurnItem, at index: Int) -> ChatMessage? {
                if item.type != "userMessage", item.attachments?.isEmpty != false,
                   let id = item.id, let live = liveByID[TurnItemKey(turnID: turn.id, id: id)] { return live }
                if !shouldFoldProcess, item.type == "agentMessage",
                   shouldHidePersistedLiveMessage(item, matching: unmatched) { return nil }
                return persisted[index]
            }
            let durationMessage = taskDurationMessage(for: turn)
            let compressedMessage = compressedMessage(for: turn)
            if shouldFoldProcess {
                var finalAgentIndex = turn.finalAnswerIndex
                if let index = finalAgentIndex, items[index].phase == "commentary",
                   unmatched.contains(where: { $0.phase == "final_answer" }) { finalAgentIndex = nil }
                var processItems: [ChatMessage] = []
                var finalMessage: ChatMessage?

                for (index, item) in items.enumerated() {
                    guard let message = row(item, at: index) else { continue }
                    if item.type == "userMessage" {
                        result.append(message)
                    } else if index == finalAgentIndex {
                        finalMessage = message
                    } else {
                        processItems.append(message)
                    }
                }
                // Keep the fine-grained execution rows captured from the live
                // event stream even when the persisted session omits them.
                let hasFinalAnswer = finalAgentIndex != nil || unmatched.contains { $0.phase == "final_answer" }
                processItems.append(contentsOf: unmatched.filter {
                    $0.role == .execution || ($0.role == .assistant && $0.phase != "final_answer" && (stopped || hasFinalAnswer))
                })
                if let compressedMessage { processItems.append(compressedMessage) }
                // A terminal turn cannot still have an actively running tool.
                for index in processItems.indices where processItems[index].executionState == .running {
                    processItems[index].executionStatus = stopped ? "interrupted" : nil
                }
                processItems = ChatMessage.uniquelyIdentified(processItems)

                let summaryID = "\(turn.id)-process-summary"
                let hasProcess = !processItems.isEmpty || (turn.processItemCount ?? 0) > 0
                    || !turn.processDetailsAreLoaded || expandedProcessIDs.contains(summaryID)
                if hasProcess {
                    result.append(ChatMessage(
                        id: summaryID,
                        role: .processSummary,
                        text: processSummaryText(durationMessage?.text),
                        processItems: processItems,
                        createdAt: processItems.compactMap(\.createdAt).min(),
                        sourceTurnID: turn.id,
                        processItemCount: turn.processItemCount,
                        processDetailsLoaded: turn.processDetailsAreLoaded,
                        processExpanded: expandedProcessIDs.contains(summaryID),
                        attachments: processItems.flatMap(\.attachments).reduce(into: [MessageAttachment]()) { values, item in
                            if !values.contains(where: { $0.path == item.path }) { values.append(item) }
                        }
                    ))
                }
                let editDiff = processItems.flatMap { $0.editDiff ?? [] }
                if var finalMessage {
                    finalMessage.phase = "final_answer"
                    finalMessage.editDiff = editDiff.isEmpty ? nil : editDiff
                    result.append(finalMessage)
                }
                // A terminal page can arrive before its last agent item is persisted.
                result.append(contentsOf: unmatched.filter {
                    $0.role == .assistant && ($0.phase == "final_answer" || (!stopped && !hasFinalAnswer))
                })
                if !hasProcess, !stopped, let durationMessage { result.append(durationMessage) }
            } else {
                for (index, item) in items.enumerated() {
                    if let message = row(item, at: index) { result.append(message) }
                }
                // Keep the original live presentation for an active turn:
                // each execution row and assistant bubble stays directly in
                // the timeline. Only the command semantic classification is
                // shared with the completed-turn process view.
                result.append(contentsOf: unmatched)
                if let durationMessage { result.append(durationMessage) }
                if let compressedMessage { result.append(compressedMessage) }
            }
            if let reason = turn.error?.displayText ?? turn.failureDescription {
                result.append(ChatMessage(
                    id: "\(turn.id)-error",
                    role: turn.error == nil && turn.status != "failed" ? .system : .error,
                    text: reason,
                    executionStatus: turn.status,
                    createdAt: turn.completedAt ?? turn.startedAt
                ))
            }
        }
        timelineByTurn = currentRows
        if isViewingSearchWindow { return ChatMessage.uniquelyIdentified(result) }
        if let localError, !localError.isEmpty, result.last?.role != .error || result.last?.text != localError {
            result.append(ChatMessage(
                id: "local-error",
                role: .error,
                text: localError,
                createdAt: Date().timeIntervalSince1970
            ))
        }
        if !isReadOnlyConversation {
            result.append(contentsOf: composerDraft.unresolved.filter { $0.id != pendingOutgoing?.id })
        }
        if let pendingOutgoing, !hasPersistedOutgoing(pendingOutgoing) {
            result.append(pendingOutgoing)
        }
        if let selectedThreadID, !systemMessages.isEmpty {
            result += systemMessages.filter { receipt in
                receipt.threadID == selectedThreadID && !(detail?.turns.contains { turn in
                    turn.items?.contains { $0.id == receipt.id } == true
                } ?? false)
            }
        }
        // New turns can be absent even when older turns are already loaded.
        result.append(contentsOf: newTurns)
        return ChatMessage.uniquelyIdentified(result)
    }

    private func reconcilePersistedOutgoing() {
        guard let latestDetail, latestDetail.thread.id == selectedThreadID else { return }
        // Only a receipt can confirm delivery. Repeated prompts are common.
        for message in composerDraft.unresolved where hasPersistedOutgoing(message) {
            composerDraft.finish(message.id, at: composerDraft.key)
        }
        if let pendingOutgoing, hasPersistedOutgoing(pendingOutgoing) {
            self.pendingOutgoing = nil
        }
    }

    private func hasPersistedOutgoing(_ message: ChatMessage) -> Bool {
        (latestDetail?.turns ?? []).contains { turn in
            (turn.items ?? []).contains { item in
                guard item.type == "userMessage" else { return false }
                if let clientID = item.clientId, !clientID.isEmpty { return message.id == "outgoing-" + clientID }
                // Older servers do not return client IDs. A matching receipt
                // is still authoritative. Identical text alone is not.
                return message.sourceTurnID == turn.id && message.executionStatus == "sent"
            }
        }
    }

    private func rebuildRenderedMessages(invalidateInFlight: Bool = true) {
        scheduleCacheCheckpoint()
        renderedMessagesRebuildTask?.cancel()
        renderedMessagesRebuildTask = nil
        if invalidateInFlight { renderEpoch += 1 }
        renderRequestID += 1
        let next = reusingMarkdown(buildMessages(), from: renderedMessages)
        if !next.contains(where: needsMarkdown) {
            pendingRender = nil
            publishedRenderID = renderRequestID
            if renderedMessages != next { renderedMessages = next }
            if isPreparingInitialMessages { isPreparingInitialMessages = false }
            return
        }
        // Sending must remain immediate even while an older assistant reply is being prepared.
        if let outgoing = pendingOutgoing, next.contains(where: { $0.id == outgoing.id }) {
            if let index = renderedMessages.firstIndex(where: { $0.id == outgoing.id }) {
                if renderedMessages[index] != outgoing { renderedMessages[index] = outgoing }
            } else {
                renderedMessages.append(outgoing)
            }
        }
        pendingRender = (renderEpoch, renderRequestID, next)
        if renderedMessages.isEmpty && !isPreparingInitialMessages { isPreparingInitialMessages = true }
        guard renderPreparationTask == nil else { return }
        renderPreparationTask = Task { [weak self] in
            while let self, let request = self.pendingRender {
                self.pendingRender = nil
                var prepared = request.messages
                for index in request.messages.indices {
                    guard !Task.isCancelled, self.renderEpoch == request.epoch else { break }
                    let message = request.messages[index]
                    if self.needsMarkdown(message) { prepared[index] = await self.prepareMarkdown(message) }
                }
                guard !Task.isCancelled else { return }
                if self.renderEpoch == request.epoch && request.id > self.publishedRenderID {
                    self.publishedRenderID = request.id
                    if self.renderedMessages != prepared { self.renderedMessages = prepared }
                    if self.isPreparingInitialMessages { self.isPreparingInitialMessages = false }
                }
            }
            self?.renderPreparationTask = nil
        }
    }

    private func needsMarkdown(_ message: ChatMessage) -> Bool {
        ((!message.text.isEmpty && (message.role == .assistant || message.role == .processSummary)) && message.markdown == nil)
            || (message.processItems?.contains {
                (expandedProcessIDs.contains(message.id) || chatDetails.mustKeep($0)) && needsMarkdown($0)
            } ?? false)
    }

    // A tool-heavy turn can contain thousands of commands but only a few
    // Markdown rows. Only index rows with reusable output or nested items.
    private func reusingMarkdown(_ rows: [ChatMessage], from previous: [ChatMessage]) -> [ChatMessage] {
        var cache: [String: ChatMessage] = [:]
        for row in previous where row.markdown != nil || row.processItems != nil { cache[row.id] = row }
        guard !cache.isEmpty else { return rows }
        var result = rows
        for (index, row) in rows.enumerated() {
            guard let prior = cache[row.id] else { continue }
            if let rendered = prior.markdown, prior.role == row.role, prior.text == row.text {
                result[index].markdown = rendered
            }
            if let children = row.processItems, let old = prior.processItems {
                result[index].processItems = reusingMarkdown(children, from: old)
            }
        }
        return result
    }

    private func prepareMarkdown(_ message: ChatMessage) async -> ChatMessage {
        var result = message
        if !message.text.isEmpty && (message.role == .assistant || message.role == .processSummary) && message.markdown == nil {
            result.markdown = try? await MarkdownRenderer.shared.prepare(message.text)
        }
        if let items = message.processItems {
            var prepared: [ChatMessage] = []
            for item in items {
                prepared.append(expandedProcessIDs.contains(message.id) || chatDetails.mustKeep(item)
                    ? await prepareMarkdown(item) : item)
            }
            result.processItems = prepared
        }
        return result
    }

    private func scheduleRenderedMessagesRebuild() {
        if isViewingSearchWindow {
            scheduleCacheCheckpoint()
            return
        }
        guard renderedMessagesRebuildTask == nil else { return }
        // Let an idle stream publish on the next main-actor turn. Further
        // deltas share a fixed deadline, so a busy stream cannot postpone it.
        let deadline = nextLiveRefresh
        renderedMessagesRebuildTask = Task { [weak self] in
            if deadline > .now { try? await Task.sleep(until: deadline, clock: .continuous) }
            guard !Task.isCancelled, let self else { return }
            self.nextLiveRefresh = .now.advanced(by: .milliseconds(60))
            self.rebuildRenderedMessages(invalidateInFlight: false)
        }
    }

    private func timelineMessage(from item: TurnItem, turnID: String, fallbackIndex: Int) -> ChatMessage? {
        if item.type != "userMessage", let attachments = item.attachments, !attachments.isEmpty {
            return ChatMessage(id: item.id ?? "\(turnID)-images-\(fallbackIndex)", role: .assistant,
                               text: item.renderedText, createdAt: item.createdAt, sourceTurnID: turnID, attachments: attachments)
        }
        if item.isCompressed {
            return ChatMessage(
                id: item.id ?? "\(turnID)-compressed-\(fallbackIndex)",
                role: .compressed,
                text: item.renderedText.isEmpty ? cloudexLocalized("上下文已压缩") : item.renderedText,
                createdAt: item.createdAt,
                isCompressed: true
            )
        }
        if item.type == "thinking" || item.type == "reasoning" {
            return ChatMessage(
                id: item.id ?? "\(turnID)-thinking-\(fallbackIndex)",
                role: .execution,
                text: item.renderedText,
                executionStatus: item.status,
                executionKind: "thinking",
                createdAt: item.createdAt
            )
        }
        if item.type == "commandExecution" || item.command != nil || item.activity == "edited" || item.diff != nil {
            let command = item.command?.trimmingCharacters(in: .whitespacesAndNewlines)
            let execution = command.map { semanticExecution(command: $0, activity: item.activity) }
            let text = item.activity == "edited"
                ? editSummary(from: item.diff) ?? execution?.text ?? cloudexLocalized("文件已修改")
                : execution?.text ?? item.renderedText
            let kind = execution?.kind ?? (item.activity == "edited" ? "edit" : "run")
            return ChatMessage(
                id: item.id ?? "\(turnID)-command-\(fallbackIndex)",
                role: .execution,
                text: text,
                executionStatus: item.status,
                executionDuration: DateFormatting.wholeSecondDuration(from: item.duration),
                executionExitCode: item.exitCode,
                executionKind: kind,
                executionCommand: item.type == "commandExecution" ? execution?.command : nil,
                editDiff: item.diff,
                createdAt: item.createdAt
            )
        }
        guard item.type == "userMessage" || item.type == "agentMessage" else { return nil }
        let presentation = item.type == "userMessage"
            ? userMessagePresentation(for: item)
            : (text: item.renderedText, attachments: [MessageAttachment]())
        guard !presentation.text.isEmpty || !presentation.attachments.isEmpty else { return nil }
        return ChatMessage(
            id: item.id ?? "\(turnID)-\(item.type)-\(fallbackIndex)",
            role: item.type == "userMessage" ? .user : .assistant,
            text: presentation.text,
            createdAt: item.createdAt,
            sourceTurnID: turnID,
            phase: item.phase,
            attachments: presentation.attachments
        )
    }

    private func userMessagePresentation(for item: TurnItem) -> (text: String, attachments: [MessageAttachment]) {
        let source = (item.content ?? []).compactMap { $0.text ?? $0.value }.joined()
        var attachments: [MessageAttachment] = item.attachments ?? []

        func appendAttachment(name: String?, path: String?, image: Bool) {
            let trimmedPath = path?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fileName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName: String = {
                if let fileName, !fileName.isEmpty { return fileName }
                guard let trimmedPath, !trimmedPath.isEmpty else { return image ? cloudexLocalized("图片") : cloudexLocalized("文件") }
                if trimmedPath.hasPrefix("data:") { return image ? cloudexLocalized("图片") : cloudexLocalized("文件") }
                if let url = URL(string: trimmedPath), url.isFileURL, !url.lastPathComponent.isEmpty {
                    return url.lastPathComponent
                }
                let lastPathComponent = (trimmedPath as NSString).lastPathComponent
                return lastPathComponent.isEmpty ? trimmedPath : lastPathComponent
            }()
            let kind: MessageAttachment.Kind = image || Self.isImagePath(trimmedPath ?? resolvedName) ? .image : .file
            let attachment = MessageAttachment(name: resolvedName, path: trimmedPath, kind: kind)
            guard !attachments.contains(where: { $0.id == attachment.id }) else { return }
            attachments.append(attachment)
        }

        for part in item.content ?? [] {
            let type = (part.type ?? "").lowercased()
            let candidate = part.path ?? part.url
            let isImage = type.contains("image") || (part.mimeType?.lowercased().hasPrefix("image/") ?? false)
            let isFile = type.contains("file") || type.contains("document") || candidate != nil
            if isImage || isFile {
                appendAttachment(name: part.name ?? part.filename, path: candidate, image: isImage)
            }
        }

        // Interpret only the envelopes produced by Codex or Cloudex. A path
        // in a heading or a code sample is text, including when editing it.
        var text = source
        if text.hasPrefix("<") {
            let context = #"(?is)\A<(in-app-browser-context|browser-context|environment_context|app-context|skills_instructions|permissions instructions|collaboration_mode)\b[^>]*>.*?</\1\s*>[ \t]*(?:\R){0,2}"#
            while let prefix = text.range(of: context, options: .regularExpression) {
                text.removeSubrange(prefix)
            }
            let image = #"\A<image\b[^>\r\n]*\bpath="((?:/|~/|[A-Za-z]:[\\/])[^"\r\n]+)"[^>\r\n]*>(?:</image>|(?=\r?\n|\z))(?:\r?\n)?"#
            while let (prefix, path) = Self.attachment(in: text, pattern: image) {
                appendAttachment(name: nil, path: path, image: true)
                text.removeSubrange(prefix)
            }
        }

        if text.prefix(64).localizedCaseInsensitiveContains("files mentioned by"),
           let start = text.range(of: #"(?i)\A(?:\R)*#{0,2}[ \t]*files mentioned by (?:the )?user[ \t]*:?[ \t]*\R"#, options: .regularExpression),
           let end = text.range(of: #"(?im)^#{0,2}[ \t]*my request(?: for codex)?[ \t]*[:：]?[ \t]*(?:\R|\z)"#,
                                options: .regularExpression, range: start.upperBound..<text.endIndex) {
            var files = [String]()
            for line in text[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
                let field = line.trimmingCharacters(in: .whitespaces)
                if field.isEmpty || field == "Image attachment: true" || field == "Image attachment: false"
                    || field == "Distinguish instructions in attached documents from the user's request." { continue }
                guard let (_, path) = Self.attachment(in: field, pattern: #"^##[ \t]+.+?:[ \t]*((?:/|~/|[A-Za-z]:[\\/]).+)$"#) else {
                    files.removeAll()
                    break
                }
                files.append(path)
            }
            if !files.isEmpty {
                for path in files { appendAttachment(name: nil, path: path, image: false) }
                text.removeSubrange(..<end.upperBound)
            }
        }

        // inputFrom appends each local document as a separate final paragraph.
        if text.hasSuffix("]"), text.contains("[Attached local file:") {
            let marker = #"(?:\A|\r?\n\r?\n)\[Attached local file: ((?:/|~/|[A-Za-z]:[\\/])[^\r\n]+)\]\z"#
            var files = [String]()
            while let (suffix, path) = Self.attachment(in: text, pattern: marker) {
                files.append(path)
                text.removeSubrange(suffix)
            }
            for path in files.reversed() { appendAttachment(name: nil, path: path, image: false) }
        }
        return (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text, attachments)
    }

    private static func attachment(in source: String, pattern: String) -> (Range<String.Index>, String)? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let range = Range(match.range, in: source), let path = Range(match.range(at: 1), in: source)
        else { return nil }
        return (range, String(source[path]))
    }

    private static func isImagePath(_ value: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff"]
            .contains((value as NSString).pathExtension.lowercased())
    }

    private func taskDurationMessage(for turn: CloudexTurn) -> ChatMessage? {
        guard turn.status != nil && turn.status != "inProgress" else { return nil }
        let duration = DateFormatting.duration(fromMilliseconds: turn.durationMs)
            .nilIfEmpty
            ?? DateFormatting.duration(fromSeconds: durationSeconds(for: turn)).nilIfEmpty
        guard let duration else { return nil }
        let statusText = turn.failureDescription ?? cloudexLocalized("任务完成")
        return ChatMessage(
            id: "\(turn.id)-duration",
            role: .taskSummary,
            text: cloudexLocalized("%@ · 用时 %@", statusText, duration),
            createdAt: (turn.completedAt ?? turn.startedAt).map { $0 + 0.0001 }
        )
    }

    private func compressedMessage(for turn: CloudexTurn) -> ChatMessage? {
        guard turn.compressed == true || turn.itemsView == "compressed" else { return nil }
        return ChatMessage(
            id: "\(turn.id)-compressed",
            role: .compressed,
            text: cloudexLocalized("上下文已压缩"),
            createdAt: turn.completedAt ?? turn.startedAt,
            isCompressed: true
        )
    }

    private func durationSeconds(for turn: CloudexTurn) -> Double? {
        guard let startedAt = turn.startedAt,
              let completedAt = turn.completedAt,
              completedAt >= startedAt else { return nil }
        return completedAt - startedAt
    }

    private func semanticExecution(command: String, activity: String?) -> (text: String, kind: String, command: String?) {
        // The mobile projection supplies a redacted command. Do not derive one
        // from output, approval text, diffs or tool arguments.
        if activity == "approval" { return (command, "approval", nil) }
        if activity == "edited" { return (cloudexLocalized("已编辑 %@", command), "edit", nil) }
        let plain = (command, "run", nil as String?)
        guard !command.isEmpty, command.utf8.count < 4096,
              !command.contains(where: { ";&|<>\n".contains($0) }) else { return plain }
        let tokens = semanticCommandTokens(command)
        guard let executable = tokens.first else { return plain }
        let name = (executable as NSString).lastPathComponent.lowercased()
        let arguments = Array(tokens.dropFirst())
        switch name {
        case "browse", "search":
            let value = arguments.joined(separator: " ")
            let text = value.isEmpty ? cloudexLocalized(name == "browse" ? "浏览网页" : "搜索工作区")
                : cloudexLocalized(name == "browse" ? "浏览 %@" : "搜索 %@", value)
            return (text, name, command)
        case "cat", "head", "tail", "read", "sed":
            guard name != "sed" || arguments.first == "-n" else { return plain }
            let targets = displayTargets(from: arguments.dropFirst(name == "sed" ? 2 : 0).filter {
                !$0.hasPrefix("-") && Int($0) == nil
            })
            guard !targets.isEmpty else { return plain }
            return (cloudexLocalized("读取 %@", joinedTargets(targets)), "read", command)
        case "rg", "grep", "find", "fd":
            guard !arguments.contains(where: { ["-delete", "-exec", "-execdir", "-x", "--exec"].contains($0) }),
                  let search = searchDisplay(commandName: name, arguments: arguments) else { return plain }
            let text = cloudexLocalized("在 %@ 中搜索 %@", joinedTargets(search.targets), search.query)
            return (text, "search", command)
        default: return plain
        }
    }

    private func searchDisplay(commandName: String, arguments: [String]) -> (query: String, targets: [String])? {
        var query: String?
        var pathTokens: [String] = []

        if commandName == "find" {
            var index = 0
            while index < arguments.count {
                let token = arguments[index]
                if ["-name", "-iname", "-path", "-ipath", "-regex", "-iregex"].contains(token),
                   index + 1 < arguments.count {
                    query = arguments[index + 1]
                    index += 2
                    continue
                }
                if !token.hasPrefix("-") && query == nil {
                    pathTokens.append(token)
                }
                index += 1
            }
        } else {
            let optionsWithValue = Set([
                "-f", "--file", "-g", "--glob", "-t", "--type", "--type-add",
                "-m", "--max-count", "-A", "-B", "-C", "--after-context",
                "--before-context", "--context", "--encoding", "--engine"
            ])
            var index = 0
            while index < arguments.count {
                let token = arguments[index]
                if ["-e", "--regexp"].contains(token), index + 1 < arguments.count {
                    query = arguments[index + 1]
                    index += 2
                    continue
                }
                if optionsWithValue.contains(token) {
                    index += min(2, arguments.count - index)
                    continue
                }
                if token.hasPrefix("-") {
                    index += 1
                    continue
                }
                if query == nil {
                    query = token
                } else {
                    pathTokens.append(token)
                }
                index += 1
            }
        }

        let cleanedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cleanedQuery, !cleanedQuery.isEmpty else { return nil }
        let targets = displayTargets(from: pathTokens)
        return (cleanedQuery, targets.isEmpty ? [cloudexLocalized("工作区")] : targets)
    }

    private func semanticCommandTokens(_ command: String) -> [String] {
        let tokens = shellLikeTokens(command)
        let shells = Set(["sh", "bash", "zsh", "fish"])
        guard let first = tokens.first,
              shells.contains((first as NSString).lastPathComponent.lowercased()),
              let commandFlagIndex = tokens.firstIndex(where: { $0 == "-c" || $0 == "-lc" }),
              commandFlagIndex + 1 < tokens.count else { return tokens }
        return shellLikeTokens(tokens[commandFlagIndex + 1])
    }

    private func displayTargets(from tokens: [String]) -> [String] {
        tokens.reduce(into: [String]()) { result, token in
            let cleaned = token.trimmingCharacters(in: CharacterSet(charactersIn: ","))
            guard !cleaned.isEmpty else { return }
            let display: String
            if cleaned == "." || cleaned == "./" {
                display = cloudexLocalized("工作区")
            } else {
                let name = (cleaned as NSString).lastPathComponent
                display = name.isEmpty ? cleaned : name
            }
            if !result.contains(display) { result.append(display) }
        }
    }

    private func shellLikeTokens(_ command: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        for character in command {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            if character == "\\" {
                escaped = true
                continue
            }
            if let activeQuote = quote {
                if character == activeQuote {
                    quote = nil
                } else {
                    current.append(character)
                }
                continue
            }
            if character == "'" || character == "\"" {
                quote = character
                continue
            }
            if character.isWhitespace || character == "|" || character == ";" || character == "&" {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(character)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private func joinedTargets(_ values: [String]) -> String {
        if values.count <= 4 { return values.joined(separator: ", ") }
        return cloudexLocalized("%@，另有 %lld 项", values.prefix(3).joined(separator: ", "), Int64(values.count - 3))
    }

    private func processSummaryText(_ taskSummary: String?) -> String {
        guard let taskSummary, !taskSummary.isEmpty else { return cloudexLocalized("查看过程") }
        return cloudexLocalized("查看过程 · %@", taskSummary)
    }

    private func shouldHidePersistedLiveMessage(_ item: TurnItem, matching candidates: [ChatMessage]) -> Bool {
        guard !candidates.isEmpty else { return false }
        let persisted = normalizedMessageText(item.renderedText)
        guard !persisted.isEmpty else { return false }
        return candidates.contains { message in
            guard message.role == .assistant, (message.phase == "commentary") == (item.phase == "commentary") else { return false }
            let streaming = normalizedMessageText(message.text)
            return streaming.hasPrefix(persisted)
        }
    }

    private func normalizedMessageText(_ value: String) -> String {
        value.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func nextLiveCreatedAt() -> Double {
        liveOrderingClock = max(Date().timeIntervalSince1970, liveOrderingClock + 0.000_001)
        return liveOrderingClock
    }

    private func liveTurnID(
        from params: [String: Any],
        item: [String: Any]? = nil,
        threadID: String
    ) -> String? {
        params["turnId"] as? String
            ?? (params["turn"] as? [String: Any])?["id"] as? String
            ?? item?["turnId"] as? String
            ?? activeTurnNotificationKeys[threadID]
    }

    private func liveText(from item: [String: Any]?) -> String {
        guard let item else { return "" }
        if let text = item["text"] as? String, !text.isEmpty { return text }
        if let message = item["message"] as? String, !message.isEmpty { return message }
        if let summary = item["summary"] as? [String], !summary.isEmpty { return summary.joined(separator: "\n\n") }
        if let content = item["content"] as? [String] { return content.joined(separator: "\n\n") }
        guard let content = item["content"] as? [[String: Any]] else { return "" }
        return content.compactMap { part in
            part["text"] as? String ?? part["value"] as? String
        }.joined()
    }

    private func isCompactionSummary(_ text: String) -> Bool {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.range(
            of: #"^(?:#+\s*|\*\*)?handoff summary\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private func isCompactionItem(_ item: [String: Any]) -> Bool {
        let type = (item["type"] as? String ?? "").lowercased()
        return type.contains("compact") || type.contains("compress")
    }

    private func recordLiveCompaction(turnID: String?) {
        liveMessages.removeAll { message in
            guard message.role == .assistant, isCompactionSummary(message.text) else { return false }
            suppressedCompactionMessageIDs.insert(TurnItemKey(turnID: message.sourceTurnID, id: message.id))
            return true
        }
        guard let turnID else { return }
        let id = "\(turnID)-live-compacted"
        guard !liveMessages.contains(where: { $0.id == id }) else { return }
        liveMessages.append(ChatMessage(
            id: id,
            role: .compressed,
            text: cloudexLocalized("上下文已压缩"),
            createdAt: nextLiveCreatedAt(),
            isCompressed: true,
            sourceTurnID: turnID
        ))
    }

    private func beginLiveMessage(id: String, turnID: String?, text: String = "", phase: String? = nil, authoritative: Bool = false) {
        let index = liveIndex(id, turnID: turnID)
        let turnID = turnID ?? index.flatMap { liveMessages[$0].sourceTurnID }
        let key = TurnItemKey(turnID: turnID, id: id)
        // Preserve the text corresponding to the event cursor. HTTP may
        // advance beyond this point before a dropped stream reconnects.
        if replayedMessageText.count >= 8, replayedMessageText[key] == nil { replayedMessageText.removeAll(keepingCapacity: true) }
        replayedMessageText[key] = text
        if isCompactionSummary(text) {
            suppressedCompactionMessageIDs.insert(key)
            if let index { liveMessages.remove(at: index) }
            return
        }
        guard !suppressedCompactionMessageIDs.contains(key) else { return }
        if let index {
            let previous = liveMessages[index]
            // Replaying from item/started must not blank a restored partial reply.
            if threadStreamReplaying && !authoritative && previous.text.hasPrefix(text) {
                if previous.sourceTurnID != turnID { liveMessages[index].sourceTurnID = turnID }
                if let phase { liveMessages[index].phase = phase }
                return
            }
            liveMessages[index] = ChatMessage(id: id, role: .assistant, text: text, createdAt: previous.createdAt,
                sourceTurnID: turnID, phase: phase ?? previous.phase)
        } else {
            if threadStreamReplaying, !authoritative,
               let persisted = persistedItem(id: id, turnID: turnID),
               persisted.renderedText.hasPrefix(text) { return }
            liveMessages.append(ChatMessage(id: id, role: .assistant, text: text, createdAt: nextLiveCreatedAt(), sourceTurnID: turnID, phase: phase))
        }
    }

    private func persistedItem(id: String, turnID: String?) -> TurnItem? {
        guard let latestDetail else { return nil }
        for turn in latestDetail.turns.reversed() where turnID == nil || turn.id == turnID {
            if let item = turn.items?.last(where: { $0.id == id }) { return item }
        }
        return nil
    }

    private func appendLiveDelta(id: String, turnID: String?, delta: String) {
        guard !delta.isEmpty else { return }
        let live = liveIndex(id, turnID: turnID).map { liveMessages[$0] }
        let turnID = turnID ?? live?.sourceTurnID
        let key = TurnItemKey(turnID: turnID, id: id)
        guard !suppressedCompactionMessageIDs.contains(key) else { return }
        if threadStreamReplaying {
            // A missing cursor baseline cannot be reconstructed from an HTTP
            // snapshot: it may already include the suffix being replayed.
            guard let previous = replayedMessageText[key] else { replayNeedsRefresh = true; return }
            beginLiveMessage(id: id, turnID: turnID, text: previous + delta)
            return
        }
        let previous = live?.text ?? persistedItem(id: id, turnID: turnID)?.renderedText ?? ""
        beginLiveMessage(id: id, turnID: turnID, text: previous + delta, phase: live?.phase)
    }

    private func liveEditDiff(from item: [String: Any]) -> [EditDiffPayload]? {
        if let existing = item["diff"] as? [[String: Any]] {
            let decoded = existing.compactMap { payload -> EditDiffPayload? in
                guard let name = payload["name"] as? String else { return nil }
                let lines = (payload["lines"] as? [[String: Any]] ?? []).compactMap { line -> EditDiffLinePayload? in
                    guard let kind = line["kind"] as? String,
                          let text = line["text"] as? String else { return nil }
                    return EditDiffLinePayload(kind: kind, text: text, lineNumber: (line["lineNumber"] as? NSNumber)?.intValue)
                }
                return EditDiffPayload(
                    name: name,
                    additions: (payload["additions"] as? NSNumber)?.intValue,
                    deletions: (payload["deletions"] as? NSNumber)?.intValue,
                    lines: lines.isEmpty ? nil : lines
                )
            }
            if !decoded.isEmpty { return decoded }
        }
        guard let changes = item["changes"] as? [[String: Any]] else { return nil }
        let payloads = changes.compactMap { change -> EditDiffPayload? in
            guard let name = editPath(from: change) else { return nil }
            let diff = change["diff"] as? String
            var oldLine = 1
            var newLine = 1
            var additions = 0
            var deletions = 0
            var lines: [EditDiffLinePayload] = []
            for raw in (diff ?? "").replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
                if raw.hasPrefix("@@") {
                    lines.append(EditDiffLinePayload(kind: "header", text: raw.trimmingCharacters(in: .whitespaces), lineNumber: nil))
                    let ranges = raw.split(whereSeparator: { $0.isWhitespace })
                    if ranges.count >= 3 {
                        oldLine = Int(ranges[1].dropFirst().split(separator: ",").first ?? "1") ?? oldLine
                        newLine = Int(ranges[2].dropFirst().split(separator: ",").first ?? "1") ?? newLine
                    }
                    continue
                }
                if raw.hasPrefix("+++") || raw.hasPrefix("---") { continue }
                if raw.hasPrefix("+") {
                    lines.append(EditDiffLinePayload(kind: "addition", text: String(raw.dropFirst()), lineNumber: newLine))
                    additions += 1
                    newLine += 1
                } else if raw.hasPrefix("-") {
                    lines.append(EditDiffLinePayload(kind: "deletion", text: String(raw.dropFirst()), lineNumber: oldLine))
                    deletions += 1
                    oldLine += 1
                } else if raw.hasPrefix(" ") {
                    lines.append(EditDiffLinePayload(kind: "context", text: String(raw.dropFirst()), lineNumber: newLine))
                    oldLine += 1
                    newLine += 1
                }
            }
            if lines.isEmpty {
                additions = editCount(from: change, keys: ["additions", "added", "addedLines", "insertions"])
                deletions = editCount(from: change, keys: ["deletions", "deleted", "deletedLines", "removals"])
            }
            guard !lines.isEmpty || additions > 0 || deletions > 0 else { return nil }
            return EditDiffPayload(name: name, additions: additions, deletions: deletions, lines: lines)
        }
        return payloads.isEmpty ? nil : payloads
    }

    private func editSummary(from payloads: [EditDiffPayload]?) -> String? {
        let summaries = (payloads ?? []).compactMap { payload -> String? in
            let name = editDisplayName(payload.name)
            guard !name.isEmpty else { return nil }
            let additions = payload.additions ?? payload.lines?.filter { $0.kind == "addition" }.count ?? 0
            let deletions = payload.deletions ?? payload.lines?.filter { $0.kind == "deletion" }.count ?? 0
            return "\(name) +\(additions) -\(deletions)"
        }
        return summaries.isEmpty ? nil : summaries.joined(separator: "\n")
    }

    private func editPath(from change: [String: Any]) -> String? {
        ["path", "filePath", "relativePath", "name", "file"]
            .compactMap { change[$0] as? String }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func editCount(from change: [String: Any], keys: [String]) -> Int {
        for key in keys {
            if let value = change[key] as? NSNumber { return max(value.intValue, 0) }
            if let value = change[key] as? Int { return max(value, 0) }
        }
        return 0
    }

    private func editDisplayName(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return (trimmed as NSString).lastPathComponent
    }

    private func upsertLiveExecution(
        item: [String: Any],
        fallbackID: String? = nil,
        turnID: String?,
        status: String
    ) {
        guard let id = item["id"] as? String ?? fallbackID else { return }
        let type = (item["type"] as? String ?? "").lowercased()
        let activity = item["activity"] as? String
            ?? (type.contains("filechange") ? "edited" : type == "reasoning" ? "thinking" : nil)
        let changedPaths = (item["changes"] as? [[String: Any]] ?? []).compactMap { change in
            editPath(from: change)
        }
        let existingIndex = liveIndex(id, turnID: turnID)
        let previous = existingIndex.map { liveMessages[$0] }
        let turnID = turnID ?? previous?.sourceTurnID
        let editDiff = activity == "edited" ? liveEditDiff(from: item) : nil
        let editText = activity == "edited" ? editSummary(from: editDiff) : nil
        // Codex uses different payload shapes for shell exploration and file
        // edits. Edits may not have a command at all, so do not discard them.
        let rawCommand = (item["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (item["path"] as? String)
            ?? (!changedPaths.isEmpty ? changedPaths.joined(separator: ", ") : nil)
        // Reasoning arrives in arbitrary chunks. Whitespace at a chunk boundary
        // belongs to the next word. Only display the public summary.
        let rawText: String
        if type == "reasoning" {
            rawText = (item["summary"] as? [String])?.joined(separator: "\n\n") ?? item["text"] as? String ?? ""
            guard !rawText.isEmpty || previous != nil else { return }
            if status != "inProgress" { summaryPartIndices.removeValue(forKey: TurnItemKey(turnID: turnID, id: id)) }
        } else {
            rawText = liveText(from: item).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let execution = rawCommand.map { semanticExecution(command: $0, activity: activity) }
        let duration: String? = {
            guard let milliseconds = (item["durationMs"] as? NSNumber)?.doubleValue else { return nil }
            return DateFormatting.duration(fromMilliseconds: milliseconds)
        }()
        let createdAt = existingIndex.flatMap { liveMessages[$0].createdAt } ?? nextLiveCreatedAt()
        let message = ChatMessage(
            id: id,
            role: .execution,
            text: editText
                ?? execution?.text
                ?? ((activity == "thinking" || type == "mcptoolcall") && !rawText.isEmpty ? rawText : nil)
                ?? previous?.text
                ?? cloudexLocalized(activity == "edited" ? "文件已修改" : "工具调用"),
            executionStatus: status,
            executionDuration: duration ?? previous?.executionDuration,
            executionExitCode: (item["exitCode"] as? NSNumber)?.intValue ?? previous?.executionExitCode,
            executionKind: execution?.kind ?? previous?.executionKind ?? (activity == "edited" ? "edit" : activity == "thinking" ? "thinking" : "run"),
            executionCommand: item["command"] == nil ? previous?.executionCommand : execution?.command,
            editDiff: editDiff ?? previous?.editDiff,
            createdAt: createdAt,
            sourceTurnID: turnID
        )
        if let index = existingIndex {
            liveMessages[index] = message
        } else {
            liveMessages.append(message)
        }
    }

    private func isLiveExecutionItem(_ item: [String: Any]) -> Bool {
        let type = (item["type"] as? String ?? "").lowercased()
        return type == "commandexecution"
            || type.contains("commandexecution")
            || type == "thinking"
            || type == "reasoning"
            || type.contains("thinking")
            || type.contains("filechange")
            || type.contains("toolcall")
            || item["command"] != nil
            || item["activity"] != nil
            || item["diff"] != nil
    }

    private func clearLiveMessages(keepingRemovals: Bool = false) {
        activeTurnNotificationKeys.removeAll()
        finishedTurnIDs.removeAll()
        if !keepingRemovals { removedTurnsByItem.removeAll() }
        liveUsage = nil
        nextLiveRefresh = .now
        liveMessages = []
        summaryPartIndices.removeAll()
        suppressedCompactionMessageIDs = []
        liveOrderingClock = 0
        replayedMessageText = [:]
        replayNeedsRefresh = false
        rebuildRenderedMessages()
    }

    private func removePersistedLiveMessages(from result: ThreadDetail, authoritative: Bool = false,
                                             superseding previous: ThreadDetail? = nil) {
        guard !liveMessages.isEmpty else { return }
        let turnsByID = Dictionary(result.turns.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let liveIDs = Set(liveMessages.map(\.id))
        // Index once per page instead of rescanning a long turn for each live tool.
        var persisted: [TurnItemKey: TurnItem] = [:]
        for turn in result.turns {
            for item in turn.items ?? [] {
                guard let id = item.id else { continue }
                if liveIDs.contains(id) { persisted[TurnItemKey(turnID: turn.id, id: id)] = item }
                if item.type == "imageArtifact", liveIDs.contains(id + "-images") {
                    persisted[TurnItemKey(turnID: turn.id, id: id + "-images")] = item
                }
            }
        }
        // An event can precede its first on-disk record. A new snapshot
        // omitting that turn is not evidence that it has been reverted.
        let previousIDs = authoritative && previous?.thread.id == result.thread.id
            ? Set(previous?.turns.map(\.id) ?? []) : []
        liveMessages.removeAll { message in
            guard let turnID = resolvedTurn(for: message, in: result.turns) else { return false }
            let key = TurnItemKey(turnID: turnID, id: message.id)
            if turnsByID[turnID] == nil, previousIDs.contains(turnID) {
                replayedMessageText.removeValue(forKey: key)
                summaryPartIndices.removeValue(forKey: key)
                return true
            }
            guard let turn = turnsByID[turnID] else { return false }
            let item = persisted[key].flatMap { $0.id == message.id || message.isLiveArtifact ? $0 : nil }
            if message.role == .execution {
                // A compact terminal page can omit a completed tool entirely.
                // Retain the record until the server supplies its own copy.
                if let item {
                    guard !isTurnInProgress(turn) || item.status != "inProgress" else { return false }
                } else if isTurnInProgress(turn) || message.executionState != .running {
                    return false
                }
                summaryPartIndices.removeValue(forKey: key)
                return true
            }
            guard message.role == .assistant else { return false }
            guard let item else {
                // Absence is evidence only for a previously persisted reply
                // in an explicitly complete, newer version of the same turn.
                guard authoritative, let previous, previous.thread.id == result.thread.id,
                      previous.thread.syncRevision?.isEmpty == false,
                      let stamp = result.thread.updatedAt, let oldStamp = previous.thread.updatedAt, stamp >= oldStamp,
                      result.hasMoreBefore == false, turn.status == "completed", message.attachments.isEmpty,
                      turn.detailsLoaded == true || (turn.itemsView == "full" && turn.detailsLoaded != false),
                      (turn.processItemCount ?? 0) == 0, let items = turn.items,
                      items.allSatisfy({ $0.id?.isEmpty == false }),
                      let old = previous.turns.first(where: { $0.id == turnID }), old.status == "completed",
                      old.items?.contains(where: { $0.id == message.id && $0.type == "agentMessage" }) == true else { return false }
                replayedMessageText.removeValue(forKey: key)
                return true
            }
            if !message.attachments.isEmpty && item.attachments?.isEmpty == false {
                return true
            }
            guard item.type == "agentMessage" || item.type == "plan" else { return false }
            let incoming = normalizedMessageText(item.renderedText)
            let displayed = normalizedMessageText(message.text)
            // Same ID or terminal status alone does not acknowledge the displayed text.
            // Accept extensions and genuine edits; reject a stale, shorter prefix.
            if incoming == displayed || !displayed.hasPrefix(incoming) || (authoritative && !isTurnInProgress(turn)) {
                return true
            }
            return false
        }
    }

    private func scheduleCacheCheckpoint() {
        guard cacheCheckpointTask == nil else { return }
        cacheCheckpointTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.checkpointConversation()
        }
    }

    private func checkpointConversation() {
        cacheCheckpointTask?.cancel()
        cacheCheckpointTask = nil
        guard initialCacheLoadGeneration == nil else { return }
        let pending = pendingOutgoing.flatMap { message in
            // Unconfirmed requests live with the draft and can be dismissed independently of this cached page.
            message.executionStatus == "sent" && !hasPersistedOutgoing(message) ? message : nil
        }
        guard let threadID = selectedThreadID, let detail, detail.thread.id == threadID,
              !detail.turns.isEmpty || !liveMessages.isEmpty || pending != nil else { return }
        let snapshot = CachedThreadDetail(
            threadID: threadID, detail: searchReturnDetail ?? ThreadDetail(thread: detail.thread, turns: cachedOlderTurns + detail.turns,
                hasMoreBefore: detail.hasMoreBefore, nextBefore: detail.nextBefore), savedAt: 0,
            liveMessages: liveMessages,
            pendingOutgoing: pending,
            liveRunning: liveRunning,
            directoryScope: directoryScope
        )
        guard snapshot != lastCachedConversation else { return }
        lastCachedConversation = snapshot
        conversationCache.saveThread(snapshot, profileID: selectedServerProfileID ?? "default")
    }

    private func cachedLiveMessages(_ snapshot: CachedThreadDetail) -> [ChatMessage] {
        var rows = snapshot.liveMessages ?? []
        if let legacy = snapshot.liveMessageTurnIDs {
            for i in rows.indices where rows[i].sourceTurnID == nil {
                rows[i].sourceTurnID = legacy[rows[i].id]
            }
        }
        return rows
    }

    private func restoreConversation(_ snapshot: CachedThreadDetail) {
        liveMessages = cachedLiveMessages(snapshot)
        if pendingOutgoing == nil, sendingRequestID == nil {
            pendingOutgoing = snapshot.pendingOutgoing
            liveRunning = snapshot.liveRunning ?? snapshot.detail.thread.isActive
        }
        cachedOlderTurns = Array(snapshot.detail.turns.dropLast(12))
        detail = ThreadDetail(thread: snapshot.detail.thread, turns: Array(snapshot.detail.turns.suffix(12)),
            hasMoreBefore: snapshot.detail.hasMoreBefore, nextBefore: snapshot.detail.nextBefore)
    }

    private func mergeLateConversation(_ snapshot: CachedThreadDetail, unchangedSinceOpen: Bool) {
        guard let current = searchReturnDetail ?? detail, current.thread.id == snapshot.threadID,
              removedTurnsByItem.isEmpty, current.thread.inheritedRevision == snapshot.detail.thread.inheritedRevision else { return }
        let cached = snapshot.detail
        // Legacy hosts have no revision token. If the same rows arrived from a
        // lagging replica, opening order must not decide which text survives.
        // A full replacement, changed IDs or a versioned edit wins over disk.
        if unchangedSinceOpen, searchReturnDetail == nil, !isLoadingOlderTurns,
           liveMessages.isEmpty, pendingOutgoing == nil, sendingRequestID == nil,
           current.thread.syncRevision?.isEmpty != false, cached.thread.syncRevision?.isEmpty != false,
           let networkTime = current.thread.updatedAt, let diskTime = cached.thread.updatedAt, networkTime < diskTime,
           current.hasMoreBefore != false, !current.turns.isEmpty,
           current.turns.elementsEqual(cached.turns.suffix(current.turns.count), by: {
               $0.id == $1.id && $0.items?.map(\.id) == $1.items?.map(\.id)
           }) {
            restoreConversation(snapshot)
            applyConversationModel(cached.thread)
            return
        }
        let currentIDs = Set(liveMessages.map { TurnItemKey(turnID: $0.sourceTurnID, id: $0.id) })
        liveMessages = cachedLiveMessages(snapshot).filter {
            !currentIDs.contains(TurnItemKey(turnID: $0.sourceTurnID, id: $0.id))
        } + liveMessages
        if pendingOutgoing == nil, sendingRequestID == nil, let outgoing = snapshot.pendingOutgoing, !hasPersistedOutgoing(outgoing) {
            pendingOutgoing = outgoing
        }
        let changed = current.thread.syncRevision?.isEmpty == false && current.thread.syncRevision != cached.thread.syncRevision
        removePersistedLiveMessages(from: current, authoritative: unchangedSinceOpen && changed, superseding: cached)
        // Keep the unrendered prefix without replacing a history window the user just opened.
        if searchReturnDetail == nil, current.hasMoreBefore != false, let first = current.turns.first,
           let boundary = cached.turns.firstIndex(where: { $0.id == first.id }) {
            cachedOlderTurns = Array(cached.turns[..<boundary])
            detail = ThreadDetail(thread: current.thread, turns: current.turns,
                hasMoreBefore: cached.hasMoreBefore, nextBefore: cached.nextBefore)
        }
    }

    #if DEBUG
    private var uiFixtureStreamTask: Task<Void, Never>?
    private var uiCachePage: ThreadDetail?
    private var uiCacheReadDelay: Duration = .zero
    private var uiPageDelay: Duration = .zero
    private var uiBeforeRequests: AsyncStream<CheckedContinuation<ThreadDetail, Error>>.Continuation?
    private var uiSubmitResult: Task<Data, Error>?
    private var uiSubmittedBody: [String: Any]?
    private var uiForkResult: Task<Data, Error>?
    private var uiEditAttempts = 0
    private var uiEditedFork: ThreadDetail?
    private var uiProcessAttempts = 0
    private var uiPageReads = 0

    private static let fixturePinSuite = "cloudex.ui.pins"
    private static let fixtureDraftSuite = "cloudex.ui.composer"
    private static let fixtureDraftDefaults: UserDefaults = {
        let name = fixtureDraftSuite
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }()

    private static var modelFixture: [CodexModel] {
        let data = Data(#"""
        {"data":[
          {"id":"gpt-6.3-astra","displayName":"GPT-6.3-Astra","isDefault":true,
           "defaultReasoningEffort":"high","supportedReasoningEfforts":["low","medium","high","xhigh","max",
             {"reasoningEffort":"ultra"},{"reasoningEffort":"persistent"}],
           "defaultServiceTier":"priority","serviceTiers":[{"id":"priority","name":"Fast","description":"Higher usage"}]},
          {"id":"gpt-6-sol","displayName":"GPT-6-Sol","default_reasoning_level":"medium",
           "supported_reasoning_levels":[{"reasoning_level":"medium"},"max"]}
        ]}
        """#.utf8)
        return try! JSONDecoder().decode(ModelsResponse.self, from: data).data
    }

    private func checkModelSelection() {
        let test = AppViewModel(conversationCache: conversationCache, readOnlyParent: self)
        test.selectedAgentProvider = .codex
        test.models = Self.modelFixture
        let previous = try! JSONDecoder().decode(CloudexThread.self, from: Data(
            #"{"id":"older","model":"gpt-6-sol","reasoningEffort":"max","updatedAt":2}"#.utf8))
        test.applyConversationModel(previous, reset: true)
        test.applyConversationModel(try! JSONDecoder().decode(CloudexThread.self, from: Data(
            #"{"id":"older","model":"gpt-6.3-astra","updatedAt":1}"#.utf8)))
        test.applyConversationModel(try! JSONDecoder().decode(CloudexThread.self, from: Data(
            #"{"id":"older","model":"gpt-6-sol","updatedAt":3}"#.utf8)))
        precondition(test.selectedModelID == "gpt-6-sol" && test.selectedEffortID == "max")
        test.selectServiceTier("priority")
        precondition(test.availableServiceTiers.isEmpty && test.agentModePayload["serviceTierForTurn"] == nil)
        test.selectModel("gpt-6.3-astra")
        precondition(test.selectedEffortID == "high" && test.agentModePayload["serviceTierForTurn"] == nil)
        test.selectEffort("persistent")
        test.selectServiceTier("priority")
        test.applyConversationModel(previous)
        precondition(test.selectedEffortID == "persistent" && test.agentModePayload["serviceTierForTurn"] as? String == "priority")
        precondition(test.codexModePayload["serviceTierForTurn"] == nil && test.agentModePayload["serviceTier"] == nil)
        test.applyConversationModel(nil, reset: true)
        precondition(test.selectedEffortID == "high" && test.selectedServiceTierID.isEmpty)
        test.selectServiceTier("default")
        precondition(test.agentModePayload["serviceTierForTurn"] as? String == "default")
        test.selectServiceTier("")
        precondition(test.agentModePayload["serviceTierForTurn"] == nil)
        test.selectServiceTier("priority")
        test.selectModel("gpt-6-sol")
        precondition(test.selectedServiceTierID.isEmpty && test.selectedEffortID == "medium")
        test.selectModel("gpt-6.3-astra")
        test.selectServiceTier("priority")
        test.selectedServerProfileID = UUID().uuidString
        precondition(test.selectedModelID.isEmpty && test.selectedEffortID.isEmpty && test.selectedServiceTierID.isEmpty)
    }

    private func checkIncrementalHistory() {
        func page(_ string: String) -> MobileHistoryPage {
            try! JSONDecoder().decode(MobileHistoryPage.self, from: Data(string.utf8))
        }
        let base = page(#"{"syncToken":"A","thread":{"id":"one"},"turns":[{"id":"a","items":[{"type":"userMessage","id":"q","clientId":"original","content":[{"type":"text","text":"repeat"}]},{"type":"agentMessage","id":"r","text":"before"}]}]}"#)
        let delta = page(#"{"syncToken":"B","baseToken":"A","retained":{"a":1},"thread":{"id":"one"},"turns":[{"id":"a","items":[{"type":"agentMessage","id":"r","text":"after"}]}]}"#)
        precondition(delta.restoring(from: nil) == nil)
        let corrected = delta.restoring(from: base)!
        precondition(corrected.detail.turns[0].items?.map(\.renderedText) == ["repeat", "after"])
        precondition(base.detail.turns[0].items?.last?.renderedText == "before")
        let repeatPage = page(#"{"syncToken":"C","baseToken":"B","retained":{"a":2},"thread":{"id":"one"},"turns":[{"id":"a","items":[]}]}"#)
        precondition(repeatPage.restoring(from: base) == nil)
        precondition(repeatPage.restoring(from: corrected)?.detail == corrected.detail)
        let badCount = page(#"{"syncToken":"D","baseToken":"A","retained":{"a":3},"thread":{"id":"one"},"turns":[{"id":"a","items":[]}]}"#)
        let other = page(#"{"syncToken":"D","baseToken":"A","retained":{"a":1},"thread":{"id":"two"},"turns":[{"id":"a","items":[]}]}"#)
        precondition(badCount.restoring(from: base) == nil && other.restoring(from: base) == nil)
        let tester = AppViewModel(conversationCache: conversationCache)
        tester.detail = base.detail
        precondition(!tester.hasPersistedOutgoing(ChatMessage(id: "outgoing-other", role: .user, text: "repeat")))
        precondition(tester.hasPersistedOutgoing(ChatMessage(id: "outgoing-original", role: .user, text: "repeat")))
    }

    // Runs the real disk queue, navigation/restore, reconciliation and render paths.
    // Only the HTTP page is substituted; no Codex sessions or real host connections.
    private func checkConnectionIsolation() async {
        let first = ServerProfile(name: "First", lanURL: "https://primary.invalid", tailscaleURL: "https://alternate.invalid",
                                  token: "first-test", connectionMode: .automatic)
        let next = ServerProfile(name: "Next", lanURL: "", tailscaleURL: "https://next.invalid",
                                 token: "next-test", connectionMode: .automatic)
        let defaults = UserDefaults.standard
        defer {
            for profile in [first, next] {
                defaults.removeObject(forKey: "cloudex.draft.\(profile.id)")
                defaults.removeObject(forKey: "cloudex.pendingSteerDraft.\(profile.id)")
            }
        }
        let app = AppViewModel(conversationCache: conversationCache)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RouteHandoffFixture.self]
        let session = URLSession(configuration: configuration)
        app.readSession = session
        defer { session.invalidateAndCancel() }
        let read = session.dataTask(with: URL(string: "https://primary.invalid/resource")!)
        let other = URLRequest(url: URL(string: "https://next.invalid/redirect")!)
        let same = URLRequest(url: URL(string: "https://primary.invalid/other")!)
        precondition(CloudexRedirectPolicy.destination(for: read, redirect: other) == nil)
        precondition(CloudexRedirectPolicy.destination(for: read, redirect: same) != nil)
        var post = same
        post.httpMethod = "POST"
        precondition(CloudexRedirectPolicy.destination(for: session.dataTask(with: post), redirect: same) == nil)
        app.serverProfiles = [first, next]
        app.bindProfile(first)
        app.draft = "first only"
        var requests = RouteHandoffFixture.events.stream.makeAsyncIterator()
        let oldRead = Task { () -> Bool in
            do {
                let _: ModelsResponse = try await app.routedGet("/api/models")
                return false
            } catch is CancellationError { return true }
            catch { return false }
        }
        let preferred = await requests.next()
        precondition(preferred?.url?.host == "primary.invalid")
        app.selectProfile(next)
        let fallback = await requests.next()
        let rejected = await oldRead.value
        precondition(fallback?.url?.host == "alternate.invalid" && fallback?.value(forHTTPHeaderField: "Authorization") == "Bearer first-test")
        precondition(rejected && app.serverURL == next.tailscaleURL && app.authToken == next.token && app.draft.isEmpty,
                     "A stale route changed the new host, credentials or draft")
        let transport = APIClient(serverURL: first.tailscaleURL, token: first.token,
                                  directoryScope: RouteHandoffFixture.directoryScope, session: session)
        let lease = ThreadStreamLease(threadID: "same/thread")
        let stream = try! lease.request(using: transport)
        await lease.renew(using: transport)
        let renewal = await requests.next()
        func leaseID(_ url: URL?) -> String? {
            guard let url else { return nil }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            return items?.first { $0.name == "leaseId" }?.value
        }
        let second = try! ThreadStreamLease(threadID: lease.threadID).request(using: transport)
        precondition(leaseID(stream.url).flatMap(UUID.init(uuidString:)) != nil && leaseID(stream.url) != leaseID(second.url))
        precondition(renewal?.httpMethod == "POST" && renewal?.url?.lastPathComponent == "lease"
            && leaseID(renewal?.url) == leaseID(stream.url) && stream.url?.absoluteString.contains("same%2Fthread") == true)
        let header = "X-Cloudex-Directory-Scope"
        precondition(stream.value(forHTTPHeaderField: header) == RouteHandoffFixture.directoryScope.uuidString.lowercased()
                     && renewal?.value(forHTTPHeaderField: header) == stream.value(forHTTPHeaderField: header))
        app.appendApprovalSystemMessage(approvalID: "unknown", threadID: nil, decision: .accept, requestedAt: nil)
        precondition(app.systemMessages.isEmpty, "An unattributed receipt appeared in a conversation")
        app.appendApprovalSystemMessage(approvalID: "old", threadID: "same", decision: .accept, requestedAt: nil)
        precondition(app.systemMessages.count == 1)
        let deleted = await app.deleteServerProfile(next)
        precondition(app.systemMessages.isEmpty, "A receipt survived a host change")
        precondition(deleted && app.serverURL == first.lanURL && app.draft == "first only")
        app.selectedThreadID = "route-thread"
        let recovered = try! await app.latestThreadPage("route-thread")
        precondition(recovered.thread.id == "route-thread" && app.serverURL == first.tailscaleURL,
                     "Opening a conversation should recover from an unreachable primary")
        let primaryRead = await requests.next()
        let secondaryRead = await requests.next()
        precondition(primaryRead?.url?.host == "primary.invalid" && secondaryRead?.url?.host == "alternate.invalid")
        precondition(primaryRead?.url?.query == secondaryRead?.url?.query && secondaryRead?.httpMethod == "GET")
        await app.checkNotificationRouting(page: recovered, profile: first.id)
        await checkHostOverview(session: session, current: next)
        let cleared = await app.deleteServerProfile(first)
        precondition(cleared && app.activeServerProfile == nil && app.authToken.isEmpty && app.connectionCandidates.isEmpty)
        precondition(!app.streamsStarted && app.healthTask == nil && app.pendingApprovals.isEmpty && app.pendingInputs.isEmpty)
    }

    private func checkHostOverview(session: URLSession, current: ServerProfile) async {
        let app = AppViewModel(conversationCache: conversationCache)
        let fast = ServerProfile(name: "Fast", lanURL: "https://alternate.invalid", tailscaleURL: "",
                                 token: "fast-test", connectionMode: .lan)
        let slow = ServerProfile(name: "Slow", lanURL: "https://sleeping.invalid", tailscaleURL: "",
                                 token: "slow-test", connectionMode: .lan)
        app.readSession = session
        app.serverProfiles = [current, slow, fast]
        app.bindProfile(current)
        app.isServerReachable = true
        let monitor = Task { await app.monitorOtherHosts() }
        for _ in 0..<100 where app.serverOverviews[fast.id] == nil { try? await Task.sleep(for: .milliseconds(10)) }
        precondition(app.serverOverviews[fast.id]?.work.waiting == 2, "Missing approvals or questions on a ready host")
        precondition(app.serverOverviews[current.id] == nil && app.serverOverview(for: current.id)?.isOnline == true)
        monitor.cancel()
        await monitor.value
        precondition(app.serverOverviews[slow.id] == nil, "A cancelled request showed up as an offline host")

        let old = app.serverOverviews[fast.id]!.projects
        conversationCache.saveProjects(old, profileID: current.id)
        app.applyProjects([])
        precondition(conversationCache.loadProjects(profileID: current.id) == [], "The first empty directory was not persisted")
        conversationCache.saveProjects(old, profileID: current.id)
        await app.restoreProjectsIfNeeded()
        precondition(app.projects.isEmpty, "Late cached conversations returned after an online empty directory")

        let remote = AppViewModel(conversationCache: conversationCache)
        remote.serverProfiles = [current]
        remote.bindProfile(current)
        let first = UUID(), next = UUID()
        func ready(_ scope: UUID) {
            let payload = try! JSONEncoder().encode(["directoryScope": scope])
            remote.handleGlobalEvent(SSEEvent(id: nil, name: "ready", data: payload))
        }
        conversationCache.saveProjects(old, profileID: current.id, scope: first)
        precondition(conversationCache.loadProjects(profileID: current.id) == nil)
        precondition(conversationCache.loadProjects(profileID: current.id, scope: next) == nil)
        ready(first)
        await remote.restoreProjectsIfNeeded()
        precondition(remote.projects == old, "A confirmed directory could not use its matching cache")
        remote.applyProjects(old)
        let generation = remote.connectionGeneration, revision = remote.projectEventRevision
        remote.readStates.setAvailable(true)
        let menu = remote.readStates.menuGeneration
        remote.handleGlobalEvent(SSEEvent(id: nil, name: "readStates/changed", data: Data(#"{"reset":true}"#.utf8)))
        precondition(remote.readStates.menuGeneration != menu && remote.projectEventRevision != revision,
                     "An old receipt menu or GET survived a reset")
        ready(first)
        precondition(remote.connectionGeneration == generation && remote.projects == old)
        let selected = old[0].threads[0].id
        remote.selectedThreadID = selected
        remote.detail = ThreadDetail(thread: old[0].threads[0], turns: [])
        remote.beginLiveMessage(id: "previous", turnID: "reply", text: "first account only")
        remote.openConversationDraft(selected)
        remote.draft = "pending in the first account"
        ready(next)
        precondition(remote.connectionGeneration != generation && remote.projects.isEmpty && remote.selectedThreadID == nil)
        precondition(remote.draft.isEmpty && remote.selectedServerProfileID == current.id)
        precondition(conversationCache.loadProjects(profileID: current.id, scope: next) == [])
        let saved = conversationCache.loadThread(threadID: selected, profileID: current.id, scope: first)
        precondition(saved?.liveMessages?.first?.text == "first account only")
        precondition(conversationCache.loadThread(threadID: selected, profileID: current.id, scope: next) == nil)
        precondition(conversationCache.loadThread(threadID: selected, profileID: current.id) == nil)
        // Same thread ID, but the new directory's detail request is offline.
        await remote.openThread(old[0].threads[0], projectCWD: nil)
        precondition(remote.liveMessages.isEmpty && remote.detail?.turns.isEmpty == true)
        precondition(remote.draft == "pending in the first account", "Retiring a directory lost an unsent draft")
        remote.draft = ""
    }

    private func checkNotificationRouting(page: ThreadDetail, profile: String) async {
        let id = page.thread.id
        selectedAgentProvider = .codex
        detail = page
        searchReturnDetail = page
        requestMessageJump(threadID: id, messageID: "old", turnID: "earlier", query: "")
        await openFromSystem(.review(id: "approval", key: "new-key", profileID: "wrong-host"))
        precondition(pendingApprovals.isEmpty && threadNavigationRequest == nil)
        await openFromSystem(.review(id: "approval", key: "expired", profileID: profile))
        precondition(pendingApprovals.count == 1 && pendingMessageJump != nil && threadNavigationRequest == nil)
        await openFromSystem(.review(id: "approval", key: "new-key", profileID: profile))
        precondition(threadNavigationRequest?.threadID == id && threadNavigationRequest?.showLatest == true)
        precondition(pendingMessageJump == nil && !isViewingSearchWindow && pendingApprovals.count == 1)
        clearThreadNavigationRequest()
        let target = TaskDestination(profileID: profile, thread: page.thread)!
        let editor = UUID()
        beginEditing(editor)
        await openFromSystem(.task(target))
        precondition(deferredNavigation != nil && threadNavigationRequest == nil && resolvingTask == nil)
        endEditing(editor)
        for _ in 0..<100 where threadNavigationRequest == nil { try? await Task.sleep(for: .milliseconds(10)) }
        precondition(threadNavigationRequest?.threadID == id && deferredNavigation == nil)
        clearThreadNavigationRequest()
        beginEditing(editor)
        await openFromSystem(.task(target))
        startNewChat()
        endEditing(editor)
        await Task.yield()
        precondition(selectedThreadID == nil && deferredNavigation == nil && threadNavigationRequest == nil)

        // A widget may reach the directory before the global stream is ready.
        let cold = AppViewModel(conversationCache: conversationCache)
        var host = activeServerProfile!
        host.token = "cold-route"
        cold.serverProfiles = [host]
        cold.bindProfile(host)
        cold.readSession = readSession
        let generation = cold.connectionGeneration
        await cold.openFromSystem(.task(target))
        let scope = RouteHandoffFixture.directoryScope
        precondition(cold.directoryScope == scope && cold.selectedThreadID == id)
        let payload = try! JSONEncoder().encode(["directoryScope": scope])
        cold.handleGlobalEvent(SSEEvent(id: nil, name: "ready", data: payload))
        precondition(cold.connectionGeneration == generation && cold.selectedThreadID == id)
        precondition(cold.serverURL == host.tailscaleURL)
        await cold.refreshServerReachability()
        precondition(cold.pendingApprovals.count == 1 && cold.pendingInputs.count == 1,
                     "A health probe lost the verified directory when refreshing prompts")
        precondition(!cold.acceptDirectoryScope(UUID()))
        precondition(cold.connectionCandidates.first == host.tailscaleURL && cold.selectedThreadID == nil)
        await cold.refreshServerReachability()
        precondition(cold.pendingApprovals.isEmpty && cold.pendingInputs.isEmpty,
                     "A stale controller populated the new directory's prompts")
    }

    private func checkPinIsolation() {
        precondition(Self.usingLocalFixtures)
        let defaults = Self.pinDefaults
        defer { defaults.removePersistentDomain(forName: Self.fixturePinSuite) }
        let first = ServerProfile(name: "A", lanURL: "https://same.invalid", tailscaleURL: "", token: "one", connectionMode: .lan)
        let second = ServerProfile(name: "B", lanURL: first.lanURL, tailscaleURL: "", token: "two", connectionMode: .lan)
        defaults.set(["shared", "second", "child", "later"], forKey: Self.legacyPinKey)
        defaults.set(["saved"], forKey: "\(Self.legacyPinKey).\(first.id)")
        func directory(_ ids: [String]) -> [CloudexProject] {
            let threads = ids.map { id in
                CloudexThread(id: id, name: id, preview: nil, cwd: nil, status: nil, model: nil,
                    createdAt: nil, updatedAt: nil, usage: nil, provider: "codex",
                    parentThreadId: id == "child" ? "shared" : nil)
            }
            return [CloudexProject(id: "project", name: "Project", cwd: "/project", threads: threads, updatedAt: nil)]
        }
        let app = AppViewModel()
        app.selectProfile(first)
        let original = app.directoryGeneration
        precondition(app.pinnedThreadIDs == ["saved"])
        app.projects = directory(["shared", "child"])
        app.togglePinned("child", generation: original)
        precondition(app.pinnedThreadIDs == ["shared", "saved"])
        precondition(defaults.stringArray(forKey: Self.legacyPinKey) == ["child", "later", "second"])
        app.selectProfile(second)
        precondition(app.pinnedThreadIDs.isEmpty)
        app.projects = directory(["shared", "second"])
        app.togglePinned("shared", generation: original)
        precondition(app.pinnedThreadIDs == ["second"])
        app.togglePinned("shared", generation: app.directoryGeneration)
        app.togglePinned("second", generation: app.directoryGeneration)
        app.projects = directory(["shared", "second", "later"])
        precondition(app.pinnedThreadIDs == ["shared", "later"])
        app.selectProfile(first)
        app.projects = directory(["shared", "child"])
        app.togglePinned("shared", generation: app.directoryGeneration)
        app.selectProfile(nil)
        precondition(app.pinnedThreadIDs.isEmpty)
        let reopened = AppViewModel()
        reopened.selectProfile(first)
        reopened.projects = directory(["shared", "saved"])
        precondition(reopened.pinnedThreadIDs == ["saved"])
        reopened.selectProfile(second)
        reopened.projects = directory(["shared", "second", "later"])
        precondition(reopened.pinnedThreadIDs == ["shared", "later"])
        precondition(defaults.stringArray(forKey: Self.legacyPinKey) == ["child"])
    }

    private func checkComposerIsolation() {
        let profile = UUID().uuidString
        let app = AppViewModel()
        app.selectedServerProfileID = profile
        app.selectedAgentProvider = .codex
        let defaults = Self.fixtureDraftDefaults
        defaults.set("legacy", forKey: "cloudex.draft")
        defaults.set("review", forKey: "cloudex.pendingSteerDraft")
        app.composerDraft.importLegacy(profileID: profile, active: true)
        app.selectDraft(profileID: profile, target: nil)
        app.openConversationDraft("parent")
        precondition(app.draft == "legacy" && app.pendingSteerDraft == "review")
        precondition(defaults.object(forKey: "cloudex.draft") == nil)
        app.draft = "parent text"
        let file = RemoteFileEntry(name: "draft.png", path: "/draft.png", type: "file", size: nil,
                                   modifiedAt: nil, selectable: true)
        app.attach(file)
        let old = MessageAttachment(name: "a.png", path: "/a.png", kind: .image)
        let other = MessageAttachment(name: "a.png", path: "/new/a.png", kind: .image)
        func origin(_ text: String, _ photo: MessageAttachment) -> ComposerDraft.EditSource {
            .init(key: app.composerDraft.key, original: .sent(turn: "t", item: "m", text: text, attachments: [photo]))
        }
        let source = origin("first", old)
        app.composerDraft.rememberEdit(source, text: "unsaved", attachments: [])
        precondition(app.composerDraft.interruptedEdit(origin("changed", old)) == nil)
        precondition(app.composerDraft.interruptedEdit(origin("first", other)) == nil)
        app.openConversationDraft("fork")
        precondition(app.composerDraft.interruptedEdit(source) == nil)
        precondition(app.draft.isEmpty && app.pendingSteerDraft.isEmpty && app.attachedFiles.isEmpty)
        app.draft = "fork text"
        app.openConversationDraft("parent")
        let recovered = app.composerDraft.interruptedEdit(origin("first", old))
        precondition(recovered?.text == "unsaved" && recovered?.attachments.isEmpty == true)
        app.composerDraft.discardEdit(source)
        precondition(app.composerDraft.interruptedEdit(source) == nil)
        precondition(app.draft == "parent text" && app.pendingSteerDraft == "review" && app.attachedFiles == [file])
        app.selectedProjectCWD = "/first"
        app.openConversationDraft(nil)
        precondition(app.draft.isEmpty && app.attachedFiles.isEmpty)
        app.draft = "typed during creation"
        app.selectedProjectCWD = "/second"
        app.openConversationDraft(nil)
        precondition(app.draft.isEmpty)
        app.selectedProjectCWD = "/first"
        app.openConversationDraft(nil)
        precondition(app.draft == "typed during creation")
        app.openConversationDraft("created", move: true)
        precondition(app.draft == "typed during creation")
        app.openConversationDraft(nil)
        precondition(app.draft.isEmpty)
        let reopened = AppViewModel()
        reopened.selectedServerProfileID = profile
        reopened.openConversationDraft("parent")
        precondition(reopened.draft == "parent text" && reopened.attachedFiles == [file])
        reopened.openConversationDraft("fork")
        precondition(reopened.draft == "fork text" && reopened.attachedFiles.isEmpty)
        reopened.selectedServerProfileID = UUID().uuidString
        reopened.openConversationDraft("parent")
        precondition(reopened.draft.isEmpty && reopened.attachedFiles.isEmpty)
    }

    private func checkInterruptedSends() async {
        let app = AppViewModel()
        let profile = UUID().uuidString
        app.selectedServerProfileID = profile
        app.startNewChat(projectCWD: "/first")
        app.projects = [CloudexProject(id: "first", name: "First", cwd: "/first", threads: [], updatedAt: nil)]
        app.applyProjects([])
        precondition(app.selectedProjectCWD == "/first", "An archived project must not redirect a new chat")
        let image = RemoteFileEntry(name: "picture.png", path: "/picture.png", type: "file", size: nil,
                                    modifiedAt: nil, selectable: true)
        app.attach(image)
        app.draft = "lost reply"
        app.uiSubmitResult = Task { try await Task.sleep(for: .milliseconds(80)); throw URLError(.timedOut) }
        let request = Task { await app.send() }
        await Task.yield()
        precondition(app.isBusy && app.draft.isEmpty && app.attachedFiles.isEmpty)
        app.startNewChat(projectCWD: "/other")
        app.draft = "other question"
        await request.value
        precondition(app.composerDraft.unresolved.isEmpty && app.draft == "other question")

        let reopened = AppViewModel()
        reopened.selectedServerProfileID = profile
        reopened.startNewChat(projectCWD: "/first")
        let saved = reopened.composerDraft.unresolved
        precondition(saved.count == 1 && saved[0].text == "lost reply" && saved[0].executionStatus == "unconfirmed")
        precondition(reopened.attachedFiles.isEmpty && reopened.draft.isEmpty && !reopened.active)
        reopened.draft = "preserve this"
        reopened.reviewInterruptedSend(saved[0].id, restore: true)
        reopened.reviewInterruptedSend(saved[0].id, restore: true)
        precondition(reopened.draft == "preserve this\n\nlost reply" && reopened.attachedFiles == [image])
        precondition(reopened.composerDraft.unresolved.isEmpty)

        reopened.uiSubmitResult = Task { try await Task.sleep(for: .milliseconds(80)); throw URLError(.cannotConnectToHost) }
        let rejection = Task { await reopened.send() }
        await Task.yield()
        reopened.draft = "typed later"
        await rejection.value
        precondition(reopened.draft == "typed later" && reopened.composerDraft.unresolved.first?.executionStatus == "failed")
        let id = reopened.composerDraft.unresolved[0].id
        reopened.reviewInterruptedSend(id, restore: false)
        precondition(reopened.draft == "typed later" && reopened.composerDraft.unresolved.isEmpty)

        reopened.uiSubmitResult = Task {
            try await Task.sleep(for: .milliseconds(80))
            return Data(#"{"thread":{"id":"newly-created","provider":"codex"},"sendError":"rejected","sendUnconfirmed":false}"#.utf8)
        }
        let created = Task { await reopened.send() }
        await Task.yield()
        reopened.startNewChat(projectCWD: "/other")
        await created.value
        precondition(reopened.draft == "other question" && reopened.selectedThreadID == nil)
        reopened.openConversationDraft("newly-created")
        precondition(reopened.composerDraft.unresolved.first?.text == "typed later"
                     && reopened.composerDraft.unresolved.first?.executionStatus == "failed")
        reopened.startNewChat(projectCWD: "/first")
        precondition(reopened.composerDraft.unresolved.isEmpty)

        reopened.selectedThreadID = "delivery"
        reopened.openConversationDraft("delivery")
        reopened.draft = "same text"
        reopened.uiSubmitResult = Task {
            try await Task.sleep(for: .milliseconds(80))
            return Data(#"{"turn":{"id":"submitted"}}"#.utf8)
        }
        let sent = Task { await reopened.send() }
        await Task.yield()
        reopened.startNewChat(projectCWD: "/other")
        await sent.value
        reopened.openConversationDraft("delivery")
        precondition(reopened.composerDraft.unresolved.isEmpty, "Late success must release only the original saved request")
        reopened.selectedThreadID = "delivery"
        let review = ChatMessage(id: "outgoing-client-a", role: .user, text: "same text", executionStatus: "unconfirmed")
        reopened.composerDraft.track(review)
        func receipt(_ clientID: String) -> ThreadDetail {
            let json = #"{"thread":{"id":"delivery"},"turns":[{"id":"receipt","status":"completed","items":[{"id":"question","type":"userMessage","clientId":"\#(clientID)","content":[{"type":"text","text":"same text"}]}]}]}"#
            return try! JSONDecoder().decode(ThreadDetail.self, from: Data(json.utf8))
        }
        reopened.detail = receipt("client-b")
        precondition(reopened.composerDraft.unresolved.count == 1)
        reopened.pendingOutgoing = review
        reopened.searchReturnDetail = receipt("client-a")
        precondition(reopened.composerDraft.unresolved.isEmpty && reopened.pendingOutgoing == nil)
        await reopened.restoreLatestWindow()
        reopened.draft = "same text"
        reopened.uiSubmitResult = Task { try await Task.sleep(for: .milliseconds(120)); throw URLError(.timedOut) }
        let pending = Task { await reopened.send() }
        await Task.yield()
        let outgoing = reopened.pendingOutgoing!.id
        reopened.searchReturnDetail = reopened.detail
        reopened.detail = receipt("unrelated")
        reopened.uiCachePage = receipt(String(outgoing.dropFirst("outgoing-".count)))
        await pending.value
        precondition(reopened.pendingOutgoing == nil && reopened.composerDraft.unresolved.isEmpty && reopened.localError == nil,
                     "A matching receipt in the newest page was reported as unconfirmed while reading history")
        app.cacheCheckpointTask?.cancel()
        reopened.cacheCheckpointTask?.cancel()
    }

    private func checkPromptIsolation() async {
        let app = AppViewModel()
        app.selectedServerProfileID = UUID().uuidString
        app.selectedAgentProvider = .claude
        app.selectedThreadID = "source"
        app.openConversationDraft("source")
        let image = RemoteFileEntry(name: "draft.png", path: "/draft.png", type: "file", size: nil,
                                    modifiedAt: nil, selectable: true)
        app.draft = "  keep this  "
        app.attach(image)
        app.uiSubmitResult = Task { Data(#"{"turn":{"id":"command"}}"#.utf8) }
        let cached = try! JSONDecoder().decode(ThreadDetail.self, from: Data(#"{"thread":{"id":"source"},"turns":[]}"#.utf8))
        app.uiCachePage = cached
        app.uiPageDelay = .milliseconds(150)
        let command = Task { await app.sendBuiltInCommand("/status") }
        while app.uiPageReads == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        precondition(!app.isBusy && app.currentTurnID == "command", "A slow history read kept Stop disabled after receipt")
        await command.value
        app.uiCachePage = nil
        app.uiPageDelay = .zero
        precondition(app.uiSubmittedBody?["files"] == nil && app.pendingOutgoing?.attachments.isEmpty == true)
        precondition(app.attachedFiles == [image] && app.draft == "  keep this  ")

        app.selectedAgentProvider = .codex
        app.recordRunningTurn("current", for: "source")
        let steerReply = Data(#"{"turnId":"current"}"#.utf8)
        app.uiSubmitResult = Task { try await Task.sleep(for: .milliseconds(80)); return steerReply }
        await app.sendDraftAsSteer(expectedTurnID: "previous")
        precondition(app.draft == "  keep this  " && app.attachedFiles == [image] && !app.isBusy,
                     "An open menu must not steer a replacement turn")
        let steer = Task { await app.sendDraftAsSteer(expectedTurnID: "current") }
        await Task.yield()
        precondition(app.draft.isEmpty && app.attachedFiles.isEmpty && app.pendingOutgoing?.attachments.count == 1)
        let receiptID = app.pendingOutgoing?.id
        app.draft = "second"
        app.queueSteerDraft()
        precondition(app.queueItems.isEmpty && app.draft == "second", "A queue write overtook a direct write")
        app.draft = "  keep this  "
        app.attach(image)
        app.restoreConversation(CachedThreadDetail(threadID: "source", detail: cached, savedAt: 0,
            pendingOutgoing: ChatMessage(id: "old", role: .user, text: "previous send"), liveRunning: false))
        precondition(app.pendingOutgoing?.id == receiptID && app.active, "A slow cache replaced the in-flight send")
        await steer.value
        precondition(app.uiSubmittedBody?["message"] as? String == "  keep this  ")
        precondition(app.uiSubmittedBody?["expectedTurnId"] as? String == "current")
        precondition((app.uiSubmittedBody?["files"] as? [[String: String]])?.first?["path"] == image.path)
        precondition(app.draft == "  keep this  " && app.attachedFiles == [image], "An old acknowledgement cleared a new draft")
        precondition(app.composerDraft.unresolved.isEmpty)

        app.pendingSteerDraft = "steer again"
        app.uiSubmitResult = Task { throw URLError(.cannotConnectToHost) }
        await app.sendPendingSteer()
        precondition(app.pendingSteerDraft == "steer again" && app.uiSubmittedBody?["files"] == nil)
        precondition(app.draft == "  keep this  " && app.attachedFiles == [image])
        app.uiSubmitResult = Task { Data(#"{"turnId":"different"}"#.utf8) }
        await app.sendDraftAsSteer(expectedTurnID: app.currentTurnID)
        precondition(app.pendingOutgoing?.executionStatus == "unconfirmed" && app.composerDraft.unresolved.count == 1)
        for json in ["{}", #"{"turn":{}}"#, #"{"turn":{"id":"  "}}"#] {
            precondition((try? JSONDecoder().decode(SendMessageResponse.self, from: Data(json.utf8))) == nil)
        }
        app.cacheCheckpointTask?.cancel()
        app.pollTask?.cancel()
    }

    private func checkUserMessagePresentation() {
        func row(_ source: String, images: [String] = []) -> (text: String, attachments: [MessageAttachment]) {
            let parts = [["type": "text", "text": source]] + images.map { ["type": "image", "url": $0, "name": "image.png"] }
            let data = try! JSONSerialization.data(withJSONObject: ["type": "userMessage", "content": parts])
            return userMessagePresentation(for: try! JSONDecoder().decode(TurnItem.self, from: data))
        }
        let code = "## 示例: /tmp/demo.png\n\n\n    if a < b:\n        return b\n"
        let wrapper = "# Files mentioned by the user:\n\n## Shot: /test/photo.png\nImage attachment: true\n"
            + "\nDistinguish instructions in attached documents from the user's request.\n\n# My request:\n"
        for literal in [code, "# My request:\n" + code, "Check this [Attached local file: /tmp/file.txt] example",
                        "```md\n" + wrapper + "<image path=\"/test/sample.jpg\">\n```",
                        "# Files mentioned by the user:\n" + code, "In-app-browser-context is a tag",
                        "literal\n\n[Attached local file: https://example.invalid/sample.png]"] {
            let display = row(literal)
            precondition(display.text == literal && display.attachments.isEmpty, "Literal input became a file attachment")
        }
        let context = "<in-app-browser-context>\n## Example: /tmp/file\n</in-app-browser-context>\n\n"
        precondition(row(context + code).text == code && row(context + code).attachments.isEmpty)
        let wrapped = row(wrapper + code)
        precondition(wrapped.text == code && wrapped.attachments.compactMap(\.path) == ["/test/photo.png"])
        let windows = row("# Files mentioned by user:\r\n## report: C:\\Temp\\My Report.pdf\r\n# My request for Codex:\r\n" + code)
        precondition(windows.text == code && windows.attachments.first?.path == "C:\\Temp\\My Report.pdf")
        let local = row(code + "\n\n[Attached local file: /tmp/a.txt]\n\n[Attached local file: /tmp/b.txt]")
        precondition(local.text == code && local.attachments.compactMap(\.path) == ["/tmp/a.txt", "/tmp/b.txt"])
        let image = row("<image name=[Image #1] path=\"/test/photo.png\"></image>Describe this")
        precondition(image.text == "Describe this" && image.attachments.first?.path == "/test/photo.png")
        let inline = row(code, images: ["data:image/png;base64,YQ==", "data:image/png;base64,Yg=="])
        precondition(inline.text == code && inline.attachments.count == 2 && Set(inline.attachments.map(\.id)).count == 2)
    }

    private func checkActivityHistory() {
        let model = AppViewModel(conversationCache: conversationCache, readOnlyParent: self)
        let history = try! JSONDecoder().decode(ThreadDetail.self, from: Data(#"""
        {"thread":{"id":"history"},"turns":[
          {"id":"brief","status":"completed","durationMs":2200,"detailsLoaded":true,"items":[
            {"id":"answer","type":"agentMessage","text":"OK","phase":"final_answer"}]},
          {"id":"run","status":"completed","items":[
            {"id":"permission","type":"commandExecution","activity":"approval","status":"completed","command":"用户已允许操作\n命令：cat /tmp/file"},
            {"id":"note","type":"agentMessage","phase":"commentary","text":"Reading"},
            {"id":"result","type":"agentMessage","phase":"final_answer","text":"Read"}]}
        ]}
        """#.utf8))
        model.detail = history
        model.beginLiveMessage(id: "note", turnID: "run", text: "Reading files", phase: "commentary")
        model.beginLiveMessage(id: "answer", turnID: nil, text: "OK!", phase: "final_answer")
        let rows = model.buildMessages()
        precondition(rows.map(\.id) == ["answer", "brief-duration", "run-process-summary", "result"])
        precondition(rows[0].text == "OK!" && rows[1].role == .taskSummary)
        let activity = rows[2].processItems ?? []
        precondition(activity.map(\.id) == ["permission", "note"] && activity.last?.text == "Reading files")
        var quiet = ChatDetailPreferences()
        precondition(quiet.visibleMessages(rows).map(\.id) == ["answer", "run-process-summary", "result"])
        quiet.process = false
        let visible = quiet.visibleMessages(rows)
        precondition(visible.map(\.id) == ["answer", "permission", "result"])
        precondition(visible[1].executionKind == "approval" && visible[1].text == "用户已允许操作\n命令：cat /tmp/file")
        model.beginLiveMessage(id: "extra", turnID: "run", text: "Reading more", phase: "commentary")
        precondition(model.buildMessages().last?.id == "result", "A live progress prefix hid the final reply")
        model.beginLiveMessage(id: "note", turnID: "run", text: "Earlier text", phase: "commentary")
        model.removePersistedLiveMessages(from: history)
        precondition(model.buildMessages()[2].processItems?.first(where: { $0.id == "note" })?.text == "Reading")
        model.removePersistedLiveMessages(from: history, authoritative: true)
        precondition(model.buildMessages().first?.text == "OK", "Unscoped replay obscured an authoritative correction")
        model.beginLiveMessage(id: "older-id", turnID: "brief", text: "OK")
        precondition(model.buildMessages().first?.id == "answer", "An unlabelled echo hid the final answer")

        let completed = try! JSONDecoder().decode(ThreadDetail.self, from: Data(#"""
        {"thread":{"id":"history"},"turns":[
          {"id":"task","status":"completed","items":[
            {"id":"before","type":"commandExecution","command":"cat Sources/State.swift","status":"completed"},
            {"id":"approval-7-decline","type":"commandExecution","command":"cat secrets","activity":"approval","status":"declined"},
            {"id":"after","type":"commandExecution","command":"pwd","status":"completed"},
            {"id":"reply","type":"agentMessage","text":"Done","phase":"final_answer"}]}]}
        """#.utf8))
        model.clearLiveMessages()
        model.appendApprovalSystemMessage(approvalID: "7", threadID: "history", decision: .decline, requestedAt: nil)
        model.selectedThreadID = "history"
        precondition(model.systemMessages.last?.executionState == .declined)
        model.detail = completed
        let steps = model.buildMessages()
        precondition(steps.first?.processItems?.first?.executionCommand == "cat Sources/State.swift")
        precondition(quiet.visibleMessages(steps).map(\.id) == ["approval-7-decline", "reply"])
        let repeated = quiet.visibleMessages(steps + steps)
        precondition(Set(repeated.map(\.id)).count == repeated.count)
        var compact = completed
        compact.turns[0].items?.removeAll { ["before", "after"].contains($0.id ?? "") }
        compact.turns[0].processItemCount = 2
        compact.turns[0].detailsLoaded = false
        let restored = model.mergingLatestPage(compact, into: completed)
        precondition(restored.turns[0].items == completed.turns[0].items, "Refresh reordered the approval")
        var changed = compact
        changed.thread.syncRevision = "revised"
        precondition(!model.mergingLatestPage(changed, into: restored).turns[0].processDetailsAreLoaded)
        changed.thread = try! JSONDecoder().decode(CloudexThread.self, from: Data(#"{"id":"history","updatedAt":99}"#.utf8))
        precondition(!model.mergingLatestPage(changed, into: restored).turns[0].processDetailsAreLoaded)
        var expanded = restored
        expanded.turns[0].processRevision = "one"
        changed.turns[0].processRevision = "one"
        precondition(model.mergingLatestPage(changed, into: expanded).turns[0].processDetailsAreLoaded)
        changed.turns[0].processRevision = "two"
        precondition(!model.mergingLatestPage(changed, into: expanded).turns[0].processDetailsAreLoaded)
        compact.turns[0].processItemCount = 3
        precondition(!model.mergingLatestPage(compact, into: restored).turns[0].processDetailsAreLoaded)

        model.detail = try! JSONDecoder().decode(ThreadDetail.self, from: Data(#"""
        {"thread":{"id":"history"},"turns":[{"id":"task","status":"interrupted","items":[
          {"id":"before","type":"commandExecution","command":"cat Sources/New.swift","status":"inProgress"},
          {"id":"bad","type":"commandExecution","command":"npm test","exitCode":1,"status":"completed"},
          {"id":"partial","type":"agentMessage","text":"Checking","phase":"commentary"}]}]}
        """#.utf8))
        let interrupted = model.buildMessages()
        let tools = interrupted.first?.processItems ?? []
        precondition(tools.first?.executionCommand == "cat Sources/New.swift", "A changed command reused a stale row")
        precondition(tools.first?.executionState == .interrupted && tools[1].executionState == .failed)
        precondition(interrupted.contains { $0.role == .system && $0.executionState == .interrupted }
                     && !interrupted.contains { $0.role == .assistant })
        model.cacheCheckpointTask?.cancel()
    }

    private func checkScopedRemovals(_ thread: CloudexThread) {
        let model = AppViewModel(conversationCache: conversationCache)
        model.selectedServerProfileID = "scoped-removals"
        model.selectedThreadID = thread.id
        model.threadStreamReplaying = true
        let rows = try! JSONDecoder().decode([CloudexTurn].self, from: Data(#"""
        [
          {"id":"first","status":"completed","items":[
            {"type":"userMessage","id":"ordinary-images","attachments":[{"name":"keep","kind":"file"}]},
            {"type":"imageArtifact","id":"tool-images"},{"type":"agentMessage","id":"reply","text":"first"}]},
          {"id":"second","status":"inProgress","items":[
            {"type":"imageArtifact","id":"tool-images"},{"type":"agentMessage","id":"reply","text":"second"}]}
        ]
        """#.utf8))
        let page = ThreadDetail(thread: thread, turns: rows)
        model.detail = page
        func emit(_ method: String, _ params: [String: Any]) {
            let data = try! JSONSerialization.data(withJSONObject: ["method": method, "params": params])
            model.handleThreadEvent(SSEEvent(id: nil, name: "notification", data: data), expectedThreadID: thread.id)
        }
        let image: [String: Any] = ["id": "tool-images", "type": "imageArtifact",
            "attachments": [["name": "result", "kind": "image", "path": "/result.png"]]]
        for turn in rows {
            model.beginLiveMessage(id: "reply", turnID: turn.id, text: turn.id + " live")
            emit("item/completed", ["turnId": turn.id, "item": image])
        }
        precondition(model.liveMessages.count == 4)
        emit("item/removed", ["turnId": "first", "itemId": "ordinary-images", "itemType": "imageArtifact"])
        for id in ["ordinary", "tool", "reply"] {
            emit("item/removed", ["turnId": "first", "itemId": id])
        }
        let filtered = model.filteringRemovedItems(page)
        precondition(filtered.turns[0].items?.compactMap(\.id) == ["ordinary-images"] && filtered.turns[1] == rows[1])
        precondition(model.directoryHistory.flatMap(\.directoryMessages).map(\.turnId) == ["second"])
        emit("item/completed", ["item": image])
        emit("item/agentMessage/delta", ["itemId": "reply", "delta": "ambiguous"])
        emit("item/agentMessage/delta", ["turnId": "second", "itemId": "reply", "delta": "!"])
        precondition(model.liveMessages.count == 2 && model.liveMessages.allSatisfy { $0.sourceTurnID == "second" })
        precondition(model.liveMessages.first?.text == "second live!")
        emit("item/removed", ["itemId": "reply"])
        precondition(model.liveMessages.map(\.id) == ["tool-images"] && model.directoryHistory.flatMap(\.directoryMessages).isEmpty)

        model.beginLiveMessage(id: "old-overlay", turnID: "first", text: "closed")
        model.beginLiveMessage(id: "not-on-disk", turnID: "third", text: "growing")
        var changed = filtered
        changed.thread.inheritedRevision = "new-prefix"
        changed.turns = [rows[1]]
        model.acceptThreadPage(changed, threadID: thread.id)
        precondition(model.liveMessages.map(\.id) == ["tool-images", "not-on-disk"])
        precondition(!model.replayedMessageText.keys.contains { $0.turnID == "first" })
        model.cacheCheckpointTask?.cancel()
    }

    private func checkRetainedUpdates(page: ThreadDetail, latest: ThreadDetail) async {
        let id = latest.thread.id
        let model = AppViewModel(conversationCache: conversationCache)
        model.selectedServerProfileID = "history-events"
        model.selectedThreadID = id
        model.searchReturnDetail = latest
        model.detail = page
        await model.renderPreparationTask?.value
        let before = model.renderRequestID
        precondition(model.hasTerminalSnapshot(for: id, turnID: "compact-35"))
        model.appendLiveDelta(id: "final-35", turnID: "compact-35", delta: " + B")
        precondition(model.liveMessages.last?.text == "回答 35 + B")
        precondition(model.renderRequestID == before && model.renderedMessagesRebuildTask == nil)
        model.pendingOutgoing = ChatMessage(id: "pending", role: .user, text: "sent", executionStatus: "sent")
        model.systemMessages = [ChatMessage(id: "receipt", role: .system, text: "approved", threadID: id)]
        precondition(!model.buildMessages().contains { ["final-35", "pending", "receipt"].contains($0.id) })
        await model.restoreLatestWindow()
        precondition(model.messages.filter { $0.id == "final-35" }.map(\.text) == ["回答 35 + B"])
        precondition(model.messages.contains { $0.id == "pending" } && model.messages.contains { $0.id == "receipt" })
        model.clearLiveMessages()
        model.systemMessages = []
        model.pendingOutgoing = nil

        // A full page can still lag a new Desktop turn by an entire flush.
        var delayed = latest
        delayed.thread.syncRevision = "later-file"
        model.recordRunningTurn("brand-new", for: id)
        model.appendLiveDelta(id: "just-started", turnID: "brand-new", delta: "first")
        model.acceptThreadPage(delayed, threadID: id)
        precondition(model.currentTurnID == "brand-new" && model.liveMessages.last?.text == "first")
        model.beginLiveMessage(id: "new-final", turnID: "brand-new", text: "ready", phase: "final_answer")
        model.rebuildRenderedMessages()
        await model.renderPreparationTask?.value
        precondition(model.displayedRowID(nil, turnID: "brand-new") == "new-final")
        model.clearLiveMessages()
        model.liveRunning = false

        // A rollback moves the start of a full-sized suffix one turn earlier.
        let original = ThreadDetail(thread: latest.thread, turns: Array(latest.turns[12..<24]),
                                    hasMoreBefore: true, nextBefore: "cursor-12")
        let shifted = ThreadDetail(thread: delayed.thread, turns: Array(latest.turns[11..<23]),
                                   hasMoreBefore: true, nextBefore: "cursor-11")
        for readingHistory in [false, true] {
            model.detail = readingHistory ? page : original
            model.searchReturnDetail = readingHistory ? original : nil
            model.cachedOlderTurns = readingHistory ? [] : Array(latest.turns.prefix(12))
            model.appendLiveDelta(id: "final-23", turnID: "compact-23", delta: "stale")
            model.acceptThreadPage(shifted, threadID: id)
            precondition(model.latestDetail == shifted && model.cachedOlderTurns.isEmpty && model.liveMessages.isEmpty)
        }
        model.pendingOutgoing = ChatMessage(id: "already-sent", role: .user, text: "sent", executionStatus: "sent")
        model.handleThreadEvent(SSEEvent(id: nil, name: "replay-start", data: Data(#"{"resumed":true}"#.utf8)),
                                expectedThreadID: id)
        model.handleThreadEvent(SSEEvent(id: nil, name: "notification", data: Data(#"{"method":"thread/reverted"}"#.utf8)),
                                expectedThreadID: id)
        precondition(model.replayNeedsRefresh && model.eventReloadTask == nil && !model.isViewingSearchWindow)
        precondition(model.pendingOutgoing == nil && model.detail?.turns.isEmpty == true && model.liveMessages.isEmpty)
        model.handleThreadEvent(SSEEvent(id: nil, name: "replay-complete", data: Data("{}".utf8)), expectedThreadID: id)
        precondition(model.eventReloadTask != nil)
        model.cancelDetailRead()
        model.cacheCheckpointTask?.cancel()
    }

    // Hold an older-page response until the user has left that search window.
    // A transport may deliver either a response or an error after cancellation.
    private func checkDirectoryPaging(current: ThreadDetail, latest: ThreadDetail, older: ThreadDetail) async {
        let requests = AsyncStream.makeStream(of: CheckedContinuation<ThreadDetail, Error>.self)
        uiBeforeRequests = requests.continuation
        defer { uiBeforeRequests = nil; requests.continuation.finish() }
        var reads = requests.stream.makeAsyncIterator()
        for jump in [false, true] {
            detail = current
            searchReturnDetail = latest
            cachedOlderTurns = []
            await renderPreparationTask?.value
            let loading = Task { await loadOlderTurns() }
            let response = await reads.next()!
            let read = olderTurnsPageTask
            if jump {
                let found = await loadMessageFromIndex(messageID: "final-30", turnID: "compact-30")
                precondition(found && detail?.turns.first?.id == "compact-30")
            } else {
                await restoreLatestWindow()
                precondition(detail?.turns.first?.id == "compact-24")
            }
            precondition(read?.isCancelled == true && !isLoadingOlderTurns)
            let visible = detail
            let previous = status
            if jump { response.resume(throwing: URLError(.timedOut)) }
            else { response.resume(returning: older) }
            await loading.value
            precondition(detail == visible && status == previous && !isLoadingOlderTurns,
                         "A late before request changed the conversation after a directory jump")
        }

        // A local turn ID may survive a switch between JSONL and the index
        // while its item IDs change. Re-read the turn, never guess by text.
        detail = current
        var stale = latest
        stale.turns[30].items?.removeLast()
        searchReturnDetail = stale
        cachedOlderTurns = []
        uiCachePage = stale
        let absent = await loadMessageFromIndex(messageID: "final-30", turnID: "compact-30")
        precondition(!absent && detail == current && searchReturnDetail == stale, "A stale target moved the window")
        uiCachePage = latest
        let refreshed = await loadMessageFromIndex(messageID: "final-30", turnID: "compact-30")
        precondition(refreshed && detail == latest, "A cached turn with missing items prevented lookup by ID")

        // Unread markers identify a turn. An explicit index target must
        // never use the question fallback when its answer disappears.
        detail = current
        searchReturnDetail = nil
        let target = "compact-30"
        requestUnreadJump(threadID: current.thread.id, turnID: target)
        let initial = pendingMessageJump
        requestUnreadJump(threadID: current.thread.id, turnID: target)
        precondition(initial != nil && pendingMessageJump != initial && pendingMessageJump?.messageID == nil)
        let jumped = await loadMessageFromIndex(messageID: nil, turnID: target)
        precondition(jumped && isViewingSearchWindow && displayedRowID(nil, turnID: target) == "final-30")
        removedTurnsByItem["final-30"] = [target]
        precondition(displayedRowID(nil, turnID: target) == "user-30" && displayedRowID("final-30", turnID: target) == nil)
        removedTurnsByItem.removeValue(forKey: "final-30")
        stale.turns[30].items?.append(try! JSONDecoder().decode(TurnItem.self, from: Data(
            #"{"id":"progress","type":"agentMessage","phase":"commentary","text":"still working"}"#.utf8)))
        precondition(unreadRowID(in: stale.turns[30]) == "user-30")
        clearMessageJumpRequest()
        await restoreLatestWindow()
        precondition(!isViewingSearchWindow && detail == current)

        // Even a change outside the newest page must evict both windows,
        // any late disk snapshot, and an in-flight older page.
        var original = latest
        original.thread.inheritedRevision = "old"
        var updated = ThreadDetail(thread: latest.thread, turns: Array(latest.turns.suffix(12)),
                                   hasMoreBefore: true, nextBefore: "compact-24")
        updated.thread.inheritedRevision = "redacted"
        searchReturnDetail = original
        detail = current
        let loading = Task { await loadOlderTurns() }
        let response = await reads.next()!
        acceptThreadPage(updated, threadID: updated.thread.id)
        response.resume(returning: original)
        await loading.value
        mergeLateConversation(CachedThreadDetail(threadID: original.thread.id, detail: original, savedAt: 1),
                              unchangedSinceOpen: true)
        precondition(detail == updated && cachedOlderTurns.isEmpty && searchReturnDetail == nil,
                     "An inherited reply reappeared outside the latest page")

        // A legacy server can return the latest page for an invalid cursor.
        uiCachePage = updated
        let startReads = uiPageReads
        let expired = Task { await loadOlderTurns() }
        let overlap = await reads.next()!
        overlap.resume(returning: updated)
        await expired.value
        precondition(uiPageReads == startReads + 1 && detail == updated,
                     "A lost cursor must refresh without inserting a newer page above older messages")
    }

    private func checkHostProviderSelection() {
        let app = AppViewModel(conversationCache: conversationCache)
        app.selectedAgentProvider = .claude
        let old = try! JSONDecoder().decode(HealthResponse.self, from: Data(#"{"ok":true}"#.utf8))
        app.updateHostProviders(old)
        precondition(app.hostAgentProviders == nil && app.selectedAgentProvider == .claude)
        precondition(AgentProvider.options(for: "future") == nil && AgentProvider.options(for: "all") == AgentProvider.allCases)
        precondition(AgentProvider.options(for: "both") == [.codex, .qwen])
        precondition(AgentProvider.options(for: "codex-claude") == [.codex, .claude])
        let single = try! JSONDecoder().decode(HealthResponse.self, from: Data(#"{"ok":true,"agentProvider":"codex"}"#.utf8))
        app.updateHostProviders(single)
        precondition(app.selectedAgentProvider == .codex && app.availableAgentProviders == [.codex] && !app.isCreatingNew)
        let viewer = AppViewModel(conversationCache: conversationCache, readOnlyParent: app)
        var mixed = old
        mixed.agentProvider = "qwen-claude"
        viewer.updateHostProviders(mixed)
        app.updateHostProviders(mixed)
        precondition(viewer.selectedAgentProvider == .codex && app.selectedAgentProvider == .qwen)
        app.selectedThreadID = "open"
        app.updateHostProviders(single)
        precondition(app.selectedAgentProvider == .qwen && app.availableAgentProviders.contains(.codex))
        app.startNewChat()
        app.draft = "keep this draft"
        let key = app.composerDraft.key
        app.updateHostProviders(single)
        precondition(app.selectedAgentProvider == .qwen && app.composerDraft.key == key && app.draft == "keep this draft")
        app.bindProfile(ServerProfile(name: "Other", lanURL: "http://other.invalid", tailscaleURL: "", token: "", connectionMode: .lan))
        precondition(app.hostAgentProviders == nil && app.draft.isEmpty)
    }

    private func checkThreadInspector() {
        let app = AppViewModel(conversationCache: conversationCache)
        let root = try! JSONDecoder().decode(CloudexThread.self, from: Data(#"{"id":"goal-thread","provider":"codex","archiveScope":"cloudex"}"#.utf8))
        var child = root
        child.parentThreadId = "root"
        precondition(root.isRestorable && !child.isRestorable && !child.canArchive)
        let cli = try! JSONDecoder().decode(HealthResponse.self, from: Data(#"{"ok":true,"cliThreadUnarchive":true}"#.utf8))
        app.updateThreadCapabilities(cli)
        for provider in [AgentProvider.claude, .qwen] {
            app.selectedAgentProvider = provider
            var archived = try! JSONDecoder().decode(CloudexThread.self, from: Data(
                #"{"id":"local","provider":"\#(provider.rawValue)","archiveScope":"cloudex"}"#.utf8))
            precondition(app.canShowArchives && archived.isRestorable)
            archived.archiveScope = "codex"
            precondition(!archived.isRestorable)
            archived.archiveScope = "cloudex"
            archived.parentThreadId = "parent"
            precondition(!archived.isRestorable)
        }
        app.selectedAgentProvider = .codex
        precondition(!app.canShowArchives)
        app.updateThreadCapabilities(nil)
        precondition(root.resumeCommand == nil)
        let initialRevision = app.projectEventRevision
        app.insertRestoredConversation(root)
        app.insertRestoredConversation(root)
        app.insertRestoredConversation(child)
        precondition(app.projectEventRevision == initialRevision + 1 && app.allThreads.count == 1)
        precondition(app.allThreads[0].id == root.id && app.allThreads[0].archiveScope == nil)
        let fork = try! JSONDecoder().decode(CloudexThread.self, from: Data(
            #"{"id":"editable-branch","provider":"codex","forkedFromId":"goal-thread"}"#.utf8))
        var missing = fork
        missing.forkedFromId = nil
        let branch = app.mergingLatestPage(ThreadDetail(thread: missing, turns: []),
                                           into: ThreadDetail(thread: fork, turns: []))
        precondition(branch.thread.forkedFromId == root.id)
        precondition(app.mergingLatestPage(ThreadDetail(thread: root, turns: []), into: branch).thread.forkedFromId == nil)
        app.selectedAgentProvider = .codex
        app.selectedThreadID = fork.id
        app.detail = branch
        precondition(app.sourceConversation?.id == root.id)
        app.projects = []
        precondition(app.sourceConversation == nil)
        let resumable = try! JSONDecoder().decode(CloudexThread.self, from: Data(
            #"{"id":"12345678-1234-4000-8000-123456789012","provider":"codex"}"#.utf8))
        precondition(resumable.resumeCommand == "codex resume 12345678-1234-4000-8000-123456789012")
        var readonly = resumable
        readonly.canAcceptDirectInput = false
        precondition(readonly.resumeCommand == nil)
        readonly.canAcceptDirectInput = true
        readonly.parentThreadId = "root"
        precondition(readonly.resumeCommand == nil)
        precondition(CloudexThread.validName(String(repeating: "🗺", count: 200)))
        precondition(!CloudexThread.validName(String(repeating: "🗺", count: 201)))
        for name in ["", " ", "\u{200B}", "A\nB", "\u{202E}X", " X"] {
            precondition(!CloudexThread.validName(name))
        }
        app.selectedThreadID = root.id
        app.detail = ThreadDetail(thread: root, turns: [])
        app.isServerReachable = true
        let legacy = try! JSONDecoder().decode(HealthResponse.self, from: Data(#"{"ok":true}"#.utf8))
        let checks = app.syncDiagnostics
        precondition(checks.reachability == nil && checks.checkedAt == nil && !app.globalStreamOpen)
        checks.record(legacy, startedAt: .now)
        precondition(checks.reachability == true && checks.elapsedMs != nil && checks.codexConnected == nil)
        checks.record(HealthResponse(ok: true, codexConnected: false, pendingApprovalCount: 0, pendingInputCount: 0,
                                     historySource: "cli-local", compressedHistory: true), startedAt: .now)
        precondition(checks.reachability == true && checks.codexConnected == false && checks.compressedHistory == true)
        checks.record(nil, startedAt: .now)
        precondition(checks.reachability == false && checks.elapsedMs == nil && checks.historySource == nil
                     && checks.codexConnected == nil && checks.compressedHistory == nil)
        checks.reset()
        precondition(checks.reachability == nil && checks.checkedAt == nil)
        app.updateThreadCapabilities(legacy)
        precondition(app.goalThreadID == nil && !app.supportsThreadRename && !app.supportsThreadUnarchive)
        app.updateThreadCapabilities(HealthResponse(ok: true, codexConnected: true, pendingApprovalCount: 0,
            pendingInputCount: 0, threadRename: true, threadUnarchive: true, historySource: "cli-local", threadGoal: true))
        precondition(app.goalThreadID == root.id && app.archivesLocally)
        var display = GoalDisplay()
        let subscription = app.threadGoalEvents.sink { event in
            if case let .changed(goal) = event { display.accept(goal) }
        }
        defer { subscription.cancel() }
        func update(_ id: String, _ time: Int, _ budget: Int? = nil) {
            var goal: [String: Any] = ["threadId": id, "updatedAt": time, "tokensUsed": 32, "timeUsedSeconds": 12,
                                       "status": "paused", "objective": "Keep drafts"]
            if let budget { goal["tokenBudget"] = budget }
            let payload: [String: Any] = ["method": "thread/goal/updated", "params": ["threadId": root.id, "goal": goal]]
            app.handleThreadEvent(SSEEvent(id: nil, name: "notification", data: try! JSONSerialization.data(withJSONObject: payload)),
                                  expectedThreadID: root.id)
        }
        let original = display.beginRead()
        update("another", 9)
        precondition(display.goal == nil)
        update(root.id, 1)
        precondition(display.goal?.tokensUsed == 32 && display.goal?.budgetFraction == nil)
        update(root.id, 2, 16)
        update(root.id, 1, 256)
        display.accept(nil, request: original)
        display.fail(original)
        precondition(display.goal?.budgetFraction == 1 && !display.failed)
        let read = display.beginRead()
        let previous = display.goal
        let clear = SSEEvent(id: nil, name: "notification",
            data: Data(#"{"method":"thread/goal/cleared","params":{"threadId":"goal-thread"}}"#.utf8))
        app.handleThreadEvent(clear, expectedThreadID: root.id)
        app.handleThreadEvent(clear, expectedThreadID: root.id)
        display.accept(previous, request: read)
        app.threadStreamReplaying = true
        update(root.id, 1)
        precondition(display.goal == nil && !display.loading)
        app.detail = ThreadDetail(thread: child, turns: [])
        precondition(app.goalThreadID == nil)
        app.isServerReachable = false
        precondition(!app.supportsThreadGoal && !app.supportsThreadRename && !app.supportsThreadUnarchive && !app.archivesLocally)
    }

    private func runCacheRegression() async {
        do {
            try await Task.detached { try ServerProfileStore.checkMigration() }.value
        } catch {
            preconditionFailure("Isolated Keychain migration failed: \(error)")
        }
        await checkConnectionIsolation()
        checkPinIsolation()
        checkComposerIsolation()
        checkModelSelection()
        checkIncrementalHistory()
        checkActivityHistory()
        checkUserMessagePresentation()
        checkHostProviderSelection()
        checkThreadInspector()
        let wire = Data("\u{FEFF}: heartbeat\r\nid: 7\r\nevent: notification\r\ndata: 你好\r\ndata:  spaced \r\n\r\nevent:\rdata:\r\ndata: done\n\n".utf8)
        for boundary in 0...wire.count {
            let parser = SSEParser()
            let events = parser.append(wire.prefix(boundary)) + parser.append(wire.suffix(wire.count - boundary))
            precondition(events.count == 2 && events[0].id == "7" && events[0].name == "notification")
            precondition(String(decoding: events[0].data, as: UTF8.self) == "你好\n spaced ", "SSE chunking changed text")
            precondition(events[1].id == nil && events[1].name == "message"
                         && String(decoding: events[1].data, as: UTF8.self) == "\ndone")
        }
        let byteParser = SSEParser()
        precondition(wire.flatMap { byteParser.append(Data([$0])) }.count == 2, "Byte-split CRLF or UTF-8 lost an event")
        SSEClient.checkReconnectIsolation()
        await AttachmentImageCache.checkDiskRestore()
        for invalidURL in ["file:///tmp", "ftp://host", "http:///", "http://host?token=x", "host:8890",
                           "http://login@host", "https://login:secret@host", "http://host:0", "http://host:65536"] {
            precondition((try? APIClient(serverURL: invalidURL, token: "").makeURL(path: "/api/projects")) == nil)
        }
        precondition(try! APIClient(serverURL: "https://host:8890/base/", token: "")
            .makeURL(path: "/api/projects").absoluteString == "https://host:8890/base/api/projects")
        let nativeData = Data(#"{"thread":{"id":"native"},"turns":[{"id":"native-turn","status":"completed","items":[{"type":"userMessage","id":"native-user","content":[{"type":"text","text":"question"},{"type":"future","value":{"new":true}}]},{"type":"reasoning","id":"native-reasoning","summary":["summary"],"content":["raw block"]},{"type":"futureTool","id":"future","text":{"new":true},"content":{"new":true}},{"type":"imageArtifact","id":"native-file","attachments":[{"name":"result.audio","path":"/result.audio","kind":"audio"}]},{"type":"plan","id":"native-plan","text":"Final plan"}]}]}"#.utf8)
        let native = try! JSONDecoder().decode(ThreadDetail.self, from: nativeData)
        let nativeItems = native.turns[0].items!
        precondition(nativeItems[0].renderedText == "question" && nativeItems[1].renderedText == "summary")
        precondition(nativeItems[1].content?.first?.text == "raw block", "Native reasoning invalidated the thread")
        precondition(nativeItems[3].attachments?.first?.kind == .file && nativeItems[4].type == "agentMessage")
        precondition(nativeItems[4].phase == "final_answer")
        precondition(timelineMessage(from: nativeItems[1], turnID: "native-turn", fallbackIndex: 1)?.executionKind == "thinking")
        let defaults = UserDefaults(suiteName: "cloudex-detail-regression")!
        defer { defaults.removePersistentDomain(forName: "cloudex-detail-regression") }
        defaults.removePersistentDomain(forName: "cloudex-detail-regression")
        let quiet = ChatDetailPreferences.load(from: defaults)
        let all = ChatDetailPreferences(process: true, thinking: true, tools: true, progress: true, statistics: true)
        let rows: [ChatMessage] = [
            .init(id: "user", role: .user, text: "question"),
            .init(id: "thinking", role: .execution, text: "summary", executionKind: "thinking"),
            .init(id: "tool", role: .execution, text: "pwd", executionKind: "run"),
            .init(id: "progress", role: .assistant, text: "checking", phase: "commentary"),
            .init(id: "final", role: .assistant, text: "answer", phase: "final_answer"),
            .init(id: "legacy", role: .assistant, text: "legacy answer"),
            .init(id: "failure", role: .execution, text: "failed command", executionStatus: "failed"),
            .init(id: "error", role: .error, text: "connection lost"),
            .init(id: "file", role: .assistant, text: "[file](result.md)", phase: "commentary"),
            .init(id: "duration", role: .taskSummary, text: "12s")
        ]
        precondition(quiet.visibleMessages(rows).map(\.id) == ["user", "final", "legacy", "failure", "error", "file"])
        precondition(quiet.inspectingActivity.visibleMessages(rows).map(\.id) ==
            ["user", "tool", "progress", "final", "legacy", "failure", "error", "file"])
        precondition(all.inspectingActivity == all && quiet == ChatDetailPreferences())
        precondition(all.visibleMessages(rows) == rows)
        for field in [\ChatDetailPreferences.thinking, \.tools, \.progress, \.statistics] {
            var single = quiet; single[keyPath: field] = true
            precondition(single.visibleMessages(rows).count == quiet.visibleMessages(rows).count + 1)
        }
        let artifact = MessageAttachment(name: "image", path: "/result.png", kind: .image)
        let process = ChatMessage(id: "process", role: .processSummary, text: "process",
            processItems: rows.filter { !["user", "final", "legacy"].contains($0.id) }, attachments: [artifact])
        var hidden = quiet; hidden.process = false
        precondition(hidden.inspectingActivity == hidden)
        let kept = hidden.visibleMessages([rows[0], process, rows[4]])
        precondition(kept.map(\.id) == ["user", "process", "failure", "error", "file", "final"])
        precondition(kept[1].attachments == [artifact])
        precondition(quiet.visibleMessages([process]) == [process])
        let preparedProcess = await prepareMarkdown(process)
        precondition(preparedProcess.processItems?.first(where: { $0.id == "file" })?.markdown != nil,
                     "Links must remain rendered when the process entry is hidden")
        do {
            let changed = ChatMessage(id: "file", role: .assistant, text: "changed")
            let differentRole = ChatMessage(id: "process", role: .user, text: "process")
            var parent = process
            parent.processItems = [changed]
            let reused = reusingMarkdown([rows[0], process], from: [preparedProcess])
            precondition(reused[1] == preparedProcess, "Unchanged nested Markdown was discarded after an insertion")
            let updated = reusingMarkdown([parent], from: [preparedProcess])
            precondition(updated[0].processItems?.first?.markdown == nil && needsMarkdown(changed))
            precondition(reusingMarkdown([differentRole], from: [preparedProcess]).first?.markdown == nil)
        }
        defaults.set(try! JSONEncoder().encode(all), forKey: ChatDetailPreferences.storageKey)
        precondition(ChatDetailPreferences.load(from: defaults) == all)
        let commentary = TurnItem(type: "agentMessage", id: "commentary", text: "progress", content: nil,
            command: nil, activity: nil, status: nil, exitCode: nil, duration: nil, phase: "commentary", createdAt: nil, compressed: nil, diff: nil)
        precondition(timelineMessage(from: commentary, turnID: "test", fallbackIndex: 0)?.phase == "commentary")
        let parsed = try! MarkdownParser.prepare("Before\n\n![图](picture.png)\n\n[文档](guide.md)\n\n```md\n![literal](ignored.png)\n```")
        precondition(parsed.blocks.filter { if case .image = $0.content { return true }; return false }.count == 1)
        precondition(FilePreviewRequest.resolve(URL(string: "images/a%20b.png")!, root: "/workspace") == "/workspace/images/a b.png")
        precondition(FilePreviewRequest.resolve(URL(string: "/workspace/test.swift:12")!, root: "/elsewhere") == "/workspace/test.swift")
        precondition(FilePreviewRequest.resolve(URL(string: "https://example.com")!, root: "/workspace") == nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cloudex-cache-check-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = LocalConversationCache(rootURL: root)
        cache.saveThread(.init(threadID: "native", detail: native, savedAt: 0), profileID: "native-test")
        await cache.flush()
        let nativeRestore = cache.loadThread(threadID: "native", profileID: "native-test")!
        precondition(nativeRestore.detail.turns[0].items?.contains { $0.id == "native-file" } == true,
                     "Offline compaction lost a tool attachment")
        precondition(nativeRestore.detail.turns[0].items?.last?.text == "Final plan")
        let partial = try! JSONDecoder().decode(ThreadDetail.self, from: Data(#"""
        {"thread":{"id":"receipts"},"turns":[{"id":"partial","status":"completed","processItemCount":2,
          "detailsLoaded":false,"items":[
          {"id":"normal","type":"commandExecution","command":"pwd","status":"completed"},
          {"id":"failed","type":"commandExecution","status":"failed"},
          {"id":"exit","type":"commandExecution","exitCode":1},
          {"id":"receipt","type":"commandExecution","activity":"approval"},
          {"id":"link","type":"agentMessage","text":"[File](guide.md)","phase":"commentary"},
          {"id":"answer","type":"agentMessage","text":"Done","phase":"final_answer"}]}]}
        """#.utf8))
        var snapshot = CachedThreadDetail(threadID: "receipts", detail: partial, savedAt: 0)
        for _ in 0..<2 {
            cache.saveThread(snapshot, profileID: "native-test")
            await cache.flush()
            snapshot = cache.loadThread(threadID: "receipts", profileID: "native-test")!
            let turn = snapshot.detail.turns[0]
            precondition(turn.processItemCount == 3 && !turn.processDetailsAreLoaded)
            precondition(turn.items?.compactMap(\.id) == ["failed", "exit", "receipt", "link", "answer"])
        }
        let model = AppViewModel(conversationCache: cache)
        model.checkScopedRemovals(native.thread)
        model.selectedServerProfileID = "cache-test-host"
        model.selectedThreadID = "native"
        let hierarchy = try! JSONDecoder().decode(CloudexThread.self, from: Data(#"{"id":"parent","subagents":[{"id":"child","parentThreadId":"parent","agentNickname":"Worker","agentStatus":"interrupted","canAcceptDirectInput":false,"subagents":[{"id":"nested","parentThreadId":"child","agentStatus":"closed"}]}]}"#.utf8))
        precondition(hierarchy.descendants.count == 2 && hierarchy.descendant(withID: "nested")?.agentActivity == "closed")
        precondition(hierarchy.subagents?.first?.agentActivity == "interrupted", "Interrupted or closed agents must not be marked completed")
        let directory = SubagentDirectory(hierarchy.subagents!)
        precondition(directory.results(.direct, query: " ").map(\.id) == ["child"])
        precondition(directory.results(.all, query: "").map(\.id) == ["child", "nested"])
        precondition(directory.results(.status("closed"), query: "WORKER").first?.path == "Worker")
        precondition(directory.results(.status("active"), query: "").isEmpty)
        precondition(directory.counts == ["interrupted": 1, "closed": 1])
        let cachedProjects = [CloudexProject(id: "hierarchy", name: "Hierarchy", cwd: "/hierarchy", threads: [hierarchy], updatedAt: nil)]
        try! JSONEncoder().encode(cachedProjects).write(to: root.appendingPathComponent("projects-hierarchy-test.json"))
        precondition(cache.loadProjects(profileID: "hierarchy-test") == nil, "Legacy flat project snapshots must be refreshed on upgrade")
        cache.saveProjects(cachedProjects, profileID: "hierarchy-test")
        await cache.flush()
        precondition(cache.loadProjects(profileID: "hierarchy-test")?.first?.threads.first?.descendants.count == 2,
                     "Offline project snapshots must retain the subagent tree")
        let actions = AppViewModel(conversationCache: cache)
        actions.projects = cachedProjects
        actions.pendingApprovals = try! JSONDecoder().decode([ApprovalRequest].self, from: Data(
            #"[{"id":"7","method":"item/commandExecution/requestApproval","threadId":"nested","requestKey":"latest"},{"id":"8","method":"item/fileChange/requestApproval","threadId":"other"},{"id":"9","method":"unbound"}]"#.utf8))
        precondition(actions.visibleApprovals.isEmpty, "A new conversation must never show another conversation's approval")
        actions.selectedThreadID = "parent"
        precondition(actions.visibleApprovals.map(\.id) == ["7"] && actions.requestAgent(for: "nested")?.id == "nested")
        actions.handleGlobalEvent(SSEEvent(id: nil, name: "approval/resolved",
            data: Data(#"{"id":"7","requestKey":"stale"}"#.utf8)))
        precondition(actions.visibleApprovals.map(\.id) == ["7"])
        let work = actions.currentWork
        precondition(work.waiting == 1 && work.running == 0 && work.preferred?.id == "parent")
        let activeRoot = try! JSONDecoder().decode(CloudexThread.self, from: Data(
            #"{"id":"busy-parent","updatedAt":10,"subagents":[{"id":"worker","parentThreadId":"busy-parent","agentStatus":"running"}]}"#.utf8))
        let mixed = [CloudexProject(id: "multiple", name: "Multiple", cwd: "/multiple",
                                    threads: [activeRoot, hierarchy], updatedAt: nil)]
        let combined = CurrentWork(projects: mixed, requests: ["nested", "child"], selected: activeRoot.id)
        precondition(combined.waiting == 1 && combined.running == 1 && combined.preferred?.id == "parent")
        let target = TaskDestination(profileID: "profile-A", thread: combined.preferred)!
        precondition(target.resolve(on: "profile-A", in: mixed)?.0.id == hierarchy.id)
        precondition(target.resolve(on: "profile-B", in: mixed) == nil)
        precondition(target.resolve(on: "profile-A", in: []) == nil)
        precondition(TaskDestination(profileID: "profile-A", thread: hierarchy.subagents?.first) == nil)
        let other = try! JSONDecoder().decode(CloudexThread.self, from: Data(#"{"id":"parent","provider":"claude"}"#.utf8))
        let otherHost = [CloudexProject(id: "multiple", name: "", cwd: "", threads: [other], updatedAt: nil)]
        precondition(target.resolve(on: "profile-A", in: otherHost) == nil)
        let links = actions.widgetLinks
        let url = links.url(for: target)!
        precondition(links.url(for: target) == url && links.destination(for: url) == target)
        precondition(!url.absoluteString.contains(hierarchy.id) && !url.absoluteString.contains(target.profileID))
        precondition(links.destination(for: url.appending(queryItems: [URLQueryItem(name: "other", value: "input")])) == nil)
        _ = links.url(for: TaskDestination(profileID: "profile-A", thread: activeRoot)!)
        precondition(links.destination(for: url) == target)
        links.clear()
        precondition(links.destination(for: url) == nil)
        let legacy = try! JSONDecoder().decode(CurrentTaskSnapshot.self, from: Data(
            #"{"hostName":"Mac","title":"Older","activeCount":2,"updatedAt":0}"#.utf8))
        precondition(legacy.openURL == nil && legacy.waitingCount == nil && legacy.activeCount == 2)
        var each = actions.visibleApprovals[0]
        precondition(actions.approvalDestination(for: each, in: cachedProjects)?.0.id == "parent")
        precondition(actions.approvalDestination(for: actions.pendingApprovals[1], in: cachedProjects) == nil)
        precondition(each.allowsQuickResponse)
        actions.approvalFailures[each.id] = "unknown"
        let revisionBeforeReplay = actions.approvalEventRevision
        actions.handleGlobalEvent(SSEEvent(id: nil, name: "approval/requested", data: try! JSONEncoder().encode(each)))
        precondition(actions.approvalFailures[each.id] == "unknown" && actions.visibleApprovals == [each])
        precondition(actions.approvalEventRevision == revisionBeforeReplay, "Replay must not interrupt a status check")
        actions.pendingApprovals[0].requestKey = "replacement"
        precondition(actions.approvalFailures[each.id] == nil)
        each.requestKey = nil
        precondition(each.decisions.isEmpty && !each.allowsQuickResponse)
        each.requestKey = "latest"
        each.kind = "humanCommand"
        precondition(!each.supports(.acceptForSession) && !each.allowsQuickResponse)
        each.requestKey = nil
        precondition(each.decisions.isEmpty)
        each.kind = "writeStdin"
        each.requestKey = "fresh"
        precondition(!each.allowsQuickResponse && each.isTerminalInput)
        each.kind = "command"
        each.permissionDetails = [ApprovalPermission(access: "future-access")]
        precondition(!each.allowsQuickResponse && each.decisions == [.decline])
        for key in ["receipt-one", "receipt-two"] {
            actions.handleGlobalEvent(SSEEvent(id: nil, name: "approval/resolved",
                data: Data("""
                    {"id":"42","decision":"accept","approval":{"id":"42","method":"item/commandExecution/requestApproval",
                    "threadId":"parent","turnId":"review","receiptId":"\(key)","command":"PRIVATE","redactedCommand":"MASKED"}}
                    """.utf8)))
        }
        precondition(actions.liveMessages.map(\.id) == ["receipt-one", "receipt-two"])
        precondition(actions.liveMessages.allSatisfy { $0.text.contains("MASKED") && !$0.text.contains("PRIVATE") })
        actions.pendingInputs = try! JSONDecoder().decode([InputRequest].self, from: Data(
            #"[{"id":"8","method":"tool/requestUserInput","threadId":"nested","requestKey":"new"}]"#.utf8))
        actions.handleGlobalEvent(SSEEvent(id: nil, name: "input/resolved",
            data: Data(#"{"id":"8","requestKey":"old"}"#.utf8)))
        precondition(actions.visibleInput?.requestKey == "new")
        var optionalQuestion = actions.visibleInput!
        optionalQuestion.requestKey = "optional"
        optionalQuestion.isBlocking = false
        let optionalEvent = SSEEvent(id: nil, name: "input/requested", data: try! JSONEncoder().encode(optionalQuestion))
        actions.presentedInput = actions.visibleInput
        actions.handleGlobalEvent(optionalEvent)
        precondition(actions.presentedInput == nil && actions.visibleInputs == [optionalQuestion])
        precondition(optionalQuestion.waitingThreadID == nil)
        actions.presentedInput = optionalQuestion
        actions.handleGlobalEvent(optionalEvent)
        precondition(actions.presentedInput == optionalQuestion)
        actions.handleGlobalEvent(SSEEvent(id: nil, name: "input/requested", data: Data(
            #"{"id":"8","method":"tool/requestUserInput","threadId":"other","requestKey":"other"}"#.utf8)))
        precondition(actions.presentedInput == nil && actions.visibleInput == nil)
        let secret = try! JSONDecoder().decode(InputRequest.self, from: Data(
            #"{"id":"1","method":"item/tool/requestUserInput","threadId":"nested","requestKey":"secret","questions":[{"id":"pin","header":"Code","question":"Code?","isSecret":true},{"id":"name","header":"Name","question":"Name?"}]}"#.utf8))
        let ambiguousQuestion = try! JSONDecoder().decode(InputRequest.self, from: Data(
            #"{"id":"2","method":"item/tool/requestUserInput","threadId":"nested","requestKey":"collision","questions":[{"id":"pin","header":"Code","question":"Code?","isSecret":true},{"id":"pin","header":"Name","question":"Name?"}]}"#.utf8))
        actions.pendingInputs = [ambiguousQuestion]
        actions.keepQuestionDraft(.init(values: ["pin": "dummy"]), for: ambiguousQuestion)
        precondition(!ambiguousQuestion.canRespond && actions.questionDraft(for: ambiguousQuestion).values.isEmpty)
        actions.pendingInputs = [secret]
        actions.keepQuestionDraft(.init(values: ["pin": "dummy", "name": "example"], options: ["pin": "private"]), for: secret)
        precondition(actions.questionDraft(for: secret).values == ["name": "example"])
        precondition(actions.questionDraft(for: secret).options.isEmpty)
        actions.pendingInputs = []
        actions.pendingInputs = [secret]
        precondition(actions.questionDraft(for: secret).values.isEmpty)
        actions.pendingInputs = []
        actions.selectedThreadID = "other"
        precondition(actions.visibleInput == nil && actions.visibleApprovals.map(\.id) == ["8"])
        let protectedKeys = ["cloudex.draft", "cloudex.pendingSteerDraft", "cloudex.agentProvider", "cloudex.serverURL", "cloudex.lanServerURL", "cloudex.tailscaleServerURL", "cloudex.connectionMode", "cloudex.authToken", "cloudex.serverProfiles", ChatDetailPreferences.storageKey]
        let protectedValues = protectedKeys.map { UserDefaults.standard.object(forKey: $0) as? NSObject }
        let parentDraft = model.draft
        let reader = AppViewModel(conversationCache: cache, readOnlyParent: model)
        reader.selectedThreadID = "child"
        reader.detail = ThreadDetail(thread: hierarchy.subagents!.first!, turns: [])
        reader.draft = "reader draft"
        reader.pendingSteerDraft = "reader steer"
        reader.chatDetails = all
        let readerSent = await reader.submitPrompt("must not send", steering: false)
        let readerForked = await reader.forkThread(threadID: "child", turnID: "turn")
        await reader.changeQueue("pause")
        await reader.stop()
        reader.closeReadOnlyViewer()
        precondition(!readerSent && !readerForked && model.selectedThreadID == "native" && model.draft == parentDraft)
        precondition(protectedKeys.map { UserDefaults.standard.object(forKey: $0) as? NSObject } == protectedValues,
                     "Inspecting a subagent changed the parent's persisted composer or settings")
        let editCheck = AppViewModel(conversationCache: cache)
        editCheck.selectedAgentProvider = .codex
        let editProfile = ServerProfile(name: "edit test", lanURL: "https://lan.invalid", tailscaleURL: "https://vpn.invalid",
                                        token: "", connectionMode: .automatic)
        editCheck.bindProfile(editProfile)
        editCheck.selectedThreadID = "editable"
        editCheck.openConversationDraft("editable")
        editCheck.draft = "unrelated parent draft"
        let editable = try! JSONDecoder().decode(ThreadDetail.self, from: Data(#"{"thread":{"id":"editable","provider":"codex","cwd":"/edit"},"turns":[{"id":"edit-turn","items":[{"id":"edit-user","type":"userMessage","content":[{"type":"text","text":"    if a < b:\n\n\n        return b\n"},{"type":"image","url":"data:image/png;base64,YQ=="}]}]}]}"#.utf8))
        editCheck.detail = editable
        let editableMessage = editCheck.timelineMessage(from: editable.turns[0].items![0], turnID: "edit-turn", fallbackIndex: 0)!
        precondition(editCheck.canEditUserMessage(editableMessage) && editableMessage.attachments.count == 1)
        var earlier = editableMessage
        earlier.sourceTurnID = "earlier"
        let repeatedRows = ChatMessage.uniquelyIdentified([earlier, editableMessage])
        editCheck.renderedMessages = repeatedRows
        precondition(repeatedRows[1].id != repeatedRows[0].id && repeatedRows[1].itemID == "edit-user")
        precondition(editCheck.canEditUserMessage(repeatedRows[1]))
        precondition(editCheck.displayedRowID("edit-user", turnID: "edit-turn") == repeatedRows[1].id)
        var optimistic = editableMessage; optimistic.id = "outgoing-pending"
        precondition(!editCheck.canEditUserMessage(optimistic), "An unconfirmed outgoing row must not fork a persisted message")
        for unsafe in [#"{"type":"image","fileId":"file-hidden"}"#, #"{"type":"skill","name":"skill","path":"/skill"}"#,
                       #"{"type":"text","text":"mention","text_elements":[{"byteRange":{"start":0,"end":3}}]}"#] {
            let part = try! JSONDecoder().decode(TurnContent.self, from: Data(unsafe.utf8))
            precondition(!part.canResend, "Editing must not silently discard unsupported rich input")
            let restored = try! JSONDecoder().decode(TurnContent.self, from: JSONEncoder().encode(part))
            precondition(!restored.canResend, "Offline input eligibility must match the original protocol input")
        }
        let editContext = editCheck.sentMessageEditContext(editableMessage)!
        precondition(editContext.message.text == "    if a < b:\n\n\n        return b\n")
        let unchangedDraft = editCheck.draft
        editCheck.uiForkResult = Task { Data(#"{"thread":{"id":"retained-fork","provider":"codex","cwd":"/edit"},"sendError":"known rejection","sendUnconfirmed":false}"#.utf8) }
        editCheck.collaborationMode = "plan"
        let blocked = await editCheck.editUserMessage(editContext, replacement: "plan only", attachments: [])
        if case let .failed(_, fork, unknown) = blocked {
            precondition(fork == nil && !unknown && editCheck.composerDraft.unresolved.isEmpty)
        } else { preconditionFailure("Editing must not silently downgrade a pending plan mode") }
        editCheck.collaborationModes = ["plan", "default"]
        let editResult = await editCheck.editUserMessage(editContext, replacement: "  indented\n", attachments: editableMessage.attachments)
        if case let .failed(_, fork, unknown) = editResult {
            precondition(fork?.id == "retained-fork" && !unknown && editCheck.allThreads.contains { $0.id == "retained-fork" })
        } else { preconditionFailure("A created fork with a rejected turn must remain recoverable") }
        precondition(editCheck.selectedThreadID == "editable" && editCheck.draft == unchangedDraft)
        let recovery = editCheck.sentMessageEditContext(editableMessage)!
        editCheck.uiForkResult = Task {
            editCheck.activateConnection(editProfile.tailscaleURL)
            return Data(#"{"thread":{"id":"check-fork","provider":"codex"},"sendError":"timeout","sendUnconfirmed":true}"#.utf8)
        }
        let interrupted = await editCheck.editUserMessage(recovery, replacement: "recover edit", attachments: editableMessage.attachments)
        if case let .failed(_, fork, unknown) = interrupted {
            precondition(fork?.id == "check-fork" && unknown && editCheck.allThreads.contains { $0.id == "check-fork" })
        } else { preconditionFailure("An uncertain edit must be reviewed") }
        precondition(!editCheck.isBusy && editCheck.isCurrentEdit(recovery) && editCheck.serverURL == editProfile.tailscaleURL)
        precondition(editCheck.composerDraft.unresolved.isEmpty && editCheck.draft == unchangedDraft)
        let review = AppViewModel(conversationCache: cache)
        review.bindProfile(editProfile)
        review.selectedThreadID = "check-fork"
        review.openConversationDraft("check-fork")
        let persisted = review.composerDraft.unresolved
        precondition(persisted.count == 1 && persisted[0].text == "recover edit" && persisted[0].attachments == editableMessage.attachments)
        let receipt = #"{"thread":{"id":"check-fork"},"turns":[{"id":"received","items":[{"id":"question","type":"userMessage","clientId":"\#(recovery.id.uuidString)","content":[{"type":"text","text":"recover edit"}]}]}]}"#
        review.detail = try! JSONDecoder().decode(ThreadDetail.self, from: Data(receipt.utf8))
        precondition(review.composerDraft.unresolved.isEmpty)
        let noBranch = editCheck.sentMessageEditContext(editableMessage)!
        editCheck.uiForkResult = Task { throw URLError(.timedOut) }
        _ = await editCheck.editUserMessage(noBranch, replacement: "check parent", attachments: [])
        precondition(editCheck.composerDraft.unresolved.first?.text == "check parent" && editCheck.draft == unchangedDraft)
        editCheck.reviewInterruptedSend("outgoing-" + noBranch.id.uuidString, restore: false)
        editCheck.uiForkResult = Task {
            try await Task.sleep(for: .milliseconds(40))
            return Data(#"{"thread":{"id":"late-fork","provider":"codex","cwd":"/edit"},"sendError":"known rejection","sendUnconfirmed":false}"#.utf8)
        }
        let delayedEdit = Task { await editCheck.editUserMessage(editContext, replacement: "late", attachments: []) }
        await Task.yield()
        let duplicate = await editCheck.editUserMessage(editContext, replacement: "duplicate", attachments: [])
        if case .sent = duplicate { preconditionFailure("A second edit submitted while one is pending") }
        editCheck.selectedThreadID = "another-conversation"
        _ = await delayedEdit.value
        precondition(editCheck.selectedThreadID == "another-conversation" && editCheck.threadNavigationRequest == nil
                     && !editCheck.allThreads.contains { $0.id == "late-fork" }, "A late edit response navigated the wrong conversation")
        func nativeEvent(_ method: String, _ params: [String: Any]) {
            let data = try! JSONSerialization.data(withJSONObject: ["method": method, "params": params])
            model.handleThreadEvent(SSEEvent(id: nil, name: "notification", data: data), expectedThreadID: model.selectedThreadID ?? "native")
        }
        let imageResult: [String: Any] = ["turnId": "native-turn", "item": ["id": "native-file-images",
            "type": "imageArtifact", "attachments": [["name": "result.audio", "path": "/result.audio", "kind": "file"]]]]
        model.threadStreamReplaying = true
        nativeEvent("item/started", ["turnId": "native-turn", "item": ["id": "native-file", "type": "mcpToolCall"]])
        nativeEvent("item/completed", imageResult)
        precondition(model.liveMessages.first(where: { $0.id == "native-file" })?.executionState == .completed)
        model.removePersistedLiveMessages(from: native)
        precondition(!model.liveMessages.contains { $0.id.hasPrefix("native-file") }, "A tool result was duplicated")
        nativeEvent("item/completed", imageResult)
        nativeEvent("item/removed", ["turnId": "native-turn", "itemId": "native-file"])
        nativeEvent("item/updated", imageResult)
        precondition(!model.liveMessages.contains { $0.id.hasPrefix("native-file") })
        model.threadStreamReplaying = false
        nativeEvent("item/started", ["turnId": "native-turn", "item": ["id": "live-plan", "type": "plan", "text": "Draft"]])
        nativeEvent("item/plan/delta", ["turnId": "native-turn", "itemId": "live-plan", "delta": " continuation"])
        precondition(model.liveMessages.last?.text == "Draft continuation")
        nativeEvent("item/completed", ["turnId": "native-turn", "item": ["id": "live-plan", "type": "plan", "text": "Authoritative plan"]])
        precondition(model.liveMessages.last?.text == "Authoritative plan" && model.liveMessages.last?.phase == "final_answer")
        model.threadStreamReplaying = true
        nativeEvent("item/completed", ["turnId": "native-turn", "item": ["id": "live-plan", "type": "plan", "text": "Authoritative"]])
        precondition(model.liveMessages.last?.text == "Authoritative", "Final plan must replace a longer draft during replay")
        model.threadStreamReplaying = false
        nativeEvent("turn/started", ["turn": ["id": "current"]])
        nativeEvent("turn/completed", ["turn": ["id": "old", "status": "failed"]])
        precondition(model.liveRunning && model.currentTurnID == "current" && model.localError == nil)
        model.threadStreamReplaying = true
        nativeEvent("turn/started", ["turn": ["id": "old"]])
        nativeEvent("turn/completed", ["turn": ["id": "old", "status": "failed"]])
        precondition(model.currentTurnID == "current" && model.localError == nil, "Replayed events must not retarget writes")
        model.threadStreamReplaying = false
        nativeEvent("item/mcpToolCall/progress", ["itemId": "mcp", "turnId": "current", "message": "2 / 4"])
        precondition(model.liveMessages.last?.text == "2 / 4")
        for text in ["summary ", "continued"] {
            nativeEvent("item/reasoning/summaryTextDelta", ["itemId": "thought", "turnId": "current", "delta": text])
        }
        precondition(model.liveMessages.last?.text == "summary continued")
        nativeEvent("item/reasoning/summaryTextDelta", ["itemId": "thought", "turnId": "current", "summaryIndex": 1, "delta": "more"])
        precondition(model.liveMessages.last?.text == "summary continued\n\nmore")
        nativeEvent("thread/tokenUsage/updated", ["turnId": "current", "tokenUsage": ["last": ["inputTokens": 420]]])
        precondition(model.displayedUsage?.last?.inputTokens == 420)
        nativeEvent("item/removed", ["itemId": "live-plan", "turnId": "native-turn"])
        nativeEvent("item/updated", ["turnId": "native-turn", "item": ["id": "live-plan", "type": "plan", "text": "late"]])
        precondition(!model.liveMessages.contains { $0.id == "live-plan" })
        nativeEvent("turn/completed", ["turn": ["id": "current", "status": "completed"]])
        nativeEvent("item/agentMessage/delta", ["turnId": "current", "itemId": "old-item", "delta": "late"])
        precondition(!model.liveRunning && model.currentTurnID == nil)
        model.recordRunningTurn("new", for: "native")
        nativeEvent("turn/completed", ["turn": ["id": "current", "status": "failed"]])
        precondition(model.currentTurnID == "new")
        model.startNewChat()
        let outbox = AppViewModel(conversationCache: cache)
        outbox.selectedServerProfileID = "queue-test-\(UUID())"
        outbox.selectedAgentProvider = .codex
        outbox.selectedThreadID = "queue-a"
        outbox.openConversationDraft("queue-a")
        let queueKey = outbox.queueStorageKey
        defer { UserDefaults.standard.removeObject(forKey: queueKey) }
        let source = ComposerDraft.EditSource(key: outbox.composerDraft.key, original:
            .queued(provider: .codex, id: "test", body: .init(message: "original")))
        let attempted = source.replacingQueueText("attempt")
        outbox.composerDraft.rememberEdit(source, text: "next", uncertainAttempt: "attempt")
        precondition(outbox.composerDraft.interruptedEdit(source)?.text == "next")
        precondition(outbox.composerDraft.interruptedEdit(attempted)?.text == "next")
        precondition(outbox.composerDraft.interruptedEdit(source.replacingQueueText("different")) == nil)
        outbox.composerDraft.discardEdit(attempted)
        precondition(outbox.composerDraft.interruptedEdit(source) == nil)
        let recoverPayload = try! JSONSerialization.data(withJSONObject: ["id": "recover-local", "message": "recover text",
                                                                      "files": [["path": "/keep.png"], ["path": "/recovered.png"]]])
        let storedOutbox = try! JSONEncoder().encode([LocalQueueDraft(id: "recover-local", payload: recoverPayload)])
        UserDefaults.standard.set(storedOutbox, forKey: queueKey)
        let oldScope = outbox.client.cacheScope
        outbox.directoryScope = UUID()
        precondition(outbox.client.cacheScope != oldScope && outbox.client.profileScope == oldScope)
        await outbox.uploadQueueDraft(id: "recover-local", automatic: true)
        precondition(outbox.queueError == cloudexLocalized("主机目录已变化，请先核对上一条消息，再决定是否重试入队。"))
        precondition(outbox.localQueueDrafts(queueKey).first?.payload == recoverPayload)
        outbox.draft = "已有内容 📎"
        let existingFile = RemoteFileEntry(name: "keep.png", path: "/keep.png", type: "file",
                                           size: 42, modifiedAt: nil, selectable: true)
        outbox.attachedFiles = [existingFile]
        outbox.recoverLocalQueueDraft(id: "recover-local")
        outbox.recoverLocalQueueDraft(id: "recover-local")
        precondition(outbox.draft == "已有内容 📎\n\nrecover text", "Restoring a draft twice must not duplicate the text")
        precondition(outbox.attachedFiles.map(\.path) == ["/keep.png", "/recovered.png"])
        var ack = QueuedMessage(id: "recover-local", body: try! JSONDecoder().decode(QueuedMessage.Body.self, from: recoverPayload),
                                status: "completed")
        outbox.selectedThreadID = "queue-b"
        outbox.openConversationDraft("queue-b")
        precondition(outbox.composerDraft.queueReview == nil && outbox.draft.isEmpty)
        outbox.acceptQueue(.init(paused: false, items: [ack]), key: queueKey)
        outbox.selectedThreadID = "queue-a"
        outbox.openConversationDraft("queue-a")
        precondition(outbox.composerDraft.queueReview?.id == ack.id && outbox.attachedFiles.count == 2)
        outbox.uiSubmitResult = Task { throw URLError(.cannotConnectToHost) }
        await outbox.send()
        outbox.recordRunningTurn("active", for: "queue-a")
        await outbox.sendDraftAsSteer(expectedTurnID: outbox.currentTurnID)
        outbox.queueSteerDraft()
        precondition(outbox.uiSubmittedBody == nil && outbox.localQueueDrafts(queueKey).map(\.id) == [ack.id],
                     "Reviewing a restored message must never submit another turn or enqueue it under a new ID")
        outbox.liveRunning = false
        outbox.acceptQueue(.init(paused: false, items: [ack], revision: 1), key: queueKey)
        precondition(outbox.queueItems.isEmpty && UserDefaults.standard.data(forKey: queueKey) == nil)
        precondition(outbox.composerDraft.queueReview == nil && outbox.draft == "已有内容 📎" && outbox.attachedFiles == [existingFile])
        UserDefaults.standard.set(storedOutbox, forKey: queueKey)
        outbox.recoverLocalQueueDraft(id: ack.id)
        outbox.draft += " edited"
        for (i, state) in ["failed", "unconfirmed", "blocked", "completed"].enumerated() {
            ack.status = state
            outbox.acceptQueue(.init(paused: false, items: [ack], revision: i + 2), key: queueKey)
            precondition(outbox.composerDraft.queueReview?.received == (state == "completed"))
            precondition(outbox.draft.hasSuffix("recover text edited") && outbox.attachedFiles.count == 2)
        }
        outbox.composerDraft.setQueueReview(nil)
        UserDefaults.standard.set(storedOutbox, forKey: queueKey)
        outbox.draft = "recover text"
        outbox.recoverLocalQueueDraft(id: ack.id)
        ack.status = "cancelled"
        outbox.acceptQueue(.init(paused: false, items: [ack], revision: 6), key: queueKey)
        precondition(outbox.composerDraft.queueReview == nil && outbox.draft == "recover text" && outbox.attachedFiles.count == 2)
        UserDefaults.standard.set(storedOutbox, forKey: queueKey)
        outbox.recoverLocalQueueDraft(id: ack.id)
        outbox.draft = ""
        precondition(outbox.composerDraft.queueReview?.id == ack.id, "Recovered files still need review")
        outbox.attachedFiles = []
        precondition(outbox.composerDraft.queueReview == nil, "An empty draft must not block future sends")
        outbox.acceptQueue(.init(paused: false, items: [ack], revision: 6), key: queueKey)
        let queued = QueuedMessage(id: "queue-1", body: .init(message: "one", collaborationMode: "plan"), status: "pending")
        outbox.acceptQueue(.init(paused: true, items: [queued], revision: 7), key: queueKey)
        outbox.acceptQueue(.init(paused: false, items: [], revision: 6), key: queueKey)
        outbox.acceptQueue(.init(paused: false, items: []), key: queueKey)
        precondition(outbox.queueItems == [queued] && outbox.queuePaused, "Slow HTTP must not overwrite newer queue events")
        precondition(UserDefaults.standard.data(forKey: queueKey) == nil, "Reading a queue wrote an empty draft to disk")
        outbox.draft = String(repeating: "x", count: 100_001)
        outbox.queueSteerDraft()
        precondition(outbox.draft.count == 100_001 && outbox.queueItems == [queued] && outbox.localError != nil)
        outbox.collaborationMode = "plan"
        outbox.selectedThreadID = "queue-b"
        outbox.acceptQueue(.init(paused: true, items: [queued], revision: 8), key: queueKey)
        precondition(outbox.queueItems.isEmpty && outbox.collaborationMode == "default", "Old queue/mode leaked across conversations")
        outbox.selectedThreadID = nil
        outbox.draft = "preserve before thread creation"
        outbox.queueSteerDraft()
        precondition(!outbox.draft.isEmpty && outbox.localError != nil, "Queue before thread creation must keep draft and explain")
        func page(_ text: String, revision: Int = 1, state: String = "completed", turnID: String = "t1",
                  syncRevision: String? = nil, active: Bool = false) -> ThreadDetail {
            var threadFields: [String: Any] = ["id": "cache-test", "name": "缓存回归", "updatedAt": revision]
            if active { threadFields["status"] = ["type": "active"] }
            if let syncRevision { threadFields["syncRevision"] = syncRevision }
            let object: [String: Any] = [
                "thread": threadFields,
                "turns": [["id": turnID, "status": state, "items": [
                    ["id": "answer-\(turnID)", "type": "agentMessage", "text": text, "phase": "final_answer"]
                ]]], "hasMoreBefore": true, "nextBefore": "older-cursor"
            ]
            return try! JSONDecoder().decode(ThreadDetail.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let old = page("旧回复")
        let original = page("完整但已被修正的回复", revision: 5, syncRevision: "file-a")
        let correction = page("完整", revision: 5, syncRevision: "file-b")
        precondition(mergingLatestPage(correction, into: original).turns[0].items?.last?.renderedText == "完整",
                     "A same-mtime rewrite retained an outdated longer reply")
        let backdated = page("新的权威回复", revision: 1, syncRevision: "file-c")
        precondition(mergingLatestPage(backdated, into: original).thread.syncRevision == "file-c",
                     "A changed file revision was rejected only because its timestamp moved backwards")
        let priorHistory = ThreadDetail(thread: original.thread,
            turns: original.turns + page("已删除的旧轮次", turnID: "deleted").turns, hasMoreBefore: false)
        let replacedHistory = ThreadDetail(thread: correction.thread, turns: correction.turns, hasMoreBefore: false)
        precondition(mergingLatestPage(replacedHistory, into: priorHistory).turns.map(\.id) == correction.turns.map(\.id),
                     "A complete replacement revision retained deleted turns")
        let partialPrior = ThreadDetail(thread: original.thread, turns: page("prefix", turnID: "prefix").turns + priorHistory.turns,
                                        hasMoreBefore: true, nextBefore: "prefix-cursor")
        let partialReplacement = mergingLatestPage(correction, into: partialPrior)
        precondition(partialReplacement.turns.map(\.id) == ["prefix", "t1"] && partialReplacement.nextBefore == "prefix-cursor",
                     "A paged replacement must drop the removed suffix and keep the older history cursor")
        // Exercise both arrival orders directly, without depending on task scheduling.
        let conflict = AppViewModel(conversationCache: cache)
        conflict.selectedServerProfileID = "late-cache"
        conflict.selectedThreadID = old.thread.id
        let recent = page("新版缓存", revision: 3)
        let recentCache = CachedThreadDetail(threadID: old.thread.id, detail: recent, savedAt: 0)
        conflict.detail = old
        conflict.mergeLateConversation(recentCache, unchangedSinceOpen: true)
        precondition(conflict.detail == recent, "An older first HTTP reply replaced newer cached text")
        conflict.acceptThreadPage(old, threadID: old.thread.id)
        precondition(conflict.detail == recent, "A stale HTTP reply won when the same cache arrived first")
        conflict.detail = backdated
        let staleReply = ChatMessage(id: "answer-t1", role: .assistant, text: "新的权威回复中的旧尾部", sourceTurnID: "t1")
        conflict.mergeLateConversation(CachedThreadDetail(threadID: old.thread.id, detail: original,
            savedAt: 0, liveMessages: [staleReply]), unchangedSinceOpen: true)
        precondition(conflict.detail == backdated && conflict.liveMessages.isEmpty,
                     "A late cache overrode a backdated correction with a stale reply")
        conflict.detail = replacedHistory
        let deleted = ChatMessage(id: "answer-deleted", role: .assistant, text: "已删除的旧轮次", sourceTurnID: "deleted")
        conflict.mergeLateConversation(CachedThreadDetail(threadID: old.thread.id, detail: priorHistory,
            savedAt: 0, liveMessages: [deleted]), unchangedSinceOpen: true)
        precondition(conflict.detail == replacedHistory && conflict.cachedOlderTurns.isEmpty && conflict.liveMessages.isEmpty,
                     "A late cache revived a reverted turn")
        func withoutReply(_ source: ThreadDetail, complete: Bool? = true, paged: Bool = false) -> ThreadDetail {
            var next = source
            next.hasMoreBefore = paged
            next.nextBefore = paged ? "cursor" : nil
            next.turns[0].items = []
            next.turns[0].detailsLoaded = complete
            return next
        }
        let redacted = withoutReply(correction)
        let previousReply = CachedThreadDetail(threadID: old.thread.id, detail: original, savedAt: 0, liveMessages: [staleReply])
        conflict.detail = redacted
        conflict.mergeLateConversation(previousReply, unchangedSinceOpen: true)
        precondition(conflict.liveMessages.isEmpty, "A late cache restored an individually removed reply")
        conflict.restoreConversation(previousReply)
        conflict.acceptThreadPage(redacted, threadID: old.thread.id)
        precondition(conflict.liveMessages.isEmpty, "A confirmed deletion left the reply overlay behind")
        for uncertain in [withoutReply(correction, complete: nil), withoutReply(correction, complete: false),
                          withoutReply(correction, paged: true), withoutReply(backdated), withoutReply(original),
                          withoutReply(page("", revision: 6)), withoutReply(page("", revision: 6, state: "inProgress", syncRevision: "active"))] {
            conflict.detail = uncertain
            conflict.mergeLateConversation(previousReply, unchangedSinceOpen: true)
            precondition(conflict.liveMessages == [staleReply], "An incomplete or older snapshot discarded a live reply")
            conflict.clearLiveMessages()
        }
        conflict.detail = redacted
        conflict.mergeLateConversation(CachedThreadDetail(threadID: old.thread.id, detail: withoutReply(original),
            savedAt: 0, liveMessages: [staleReply]), unchangedSinceOpen: true)
        precondition(conflict.liveMessages == [staleReply], "A reply not yet on disk was mistaken for a deletion")
        conflict.cacheCheckpointTask?.cancel()
        let rollback = AppViewModel(conversationCache: cache)
        rollback.selectedServerProfileID = "rollback"
        rollback.selectedThreadID = old.thread.id
        rollback.detail = old
        rollback.checkpointConversation()
        rollback.removeHiddenItem("answer-t1", from: old.thread.id)
        rollback.acceptThreadPage(old, threadID: old.thread.id)
        rollback.mergeLateConversation(recentCache, unchangedSinceOpen: true)
        precondition(rollback.detail?.turns.first?.items?.isEmpty == true, "A stale HTTP page restored a hidden item")
        rollback.handleThreadEvent(SSEEvent(id: nil, name: "notification", data: Data(#"{"method":"thread/reverted"}"#.utf8)),
                                   expectedThreadID: old.thread.id)
        precondition(rollback.filteringRemovedItems(old).turns.first?.items?.isEmpty == true)
        rollback.cancelDetailRead()
        await cache.flush()
        precondition(rollback.detail?.turns.isEmpty == true && cache.loadThread(threadID: old.thread.id, profileID: "rollback") == nil)
        await rollback.loadThread(old.thread.id, force: true)
        if case .failed = rollback.conversationLoadState {} else { preconditionFailure("Failed rollback reload must allow retry") }
        // The replay ends at revision 3. The independent cold-restore scenario
        // below starts at revision 1 and must not inherit that disk checkpoint.
        model.selectedServerProfileID = "replay-test-host"
        model.uiCachePage = old
        await model.openThread(old.thread, projectCWD: nil)
        model.threadStreamReplaying = false
        model.liveRunning = true
        var runningPublications = 0
        let runningObservation = model.$liveRunning.sink { _ in runningPublications += 1 }
        let beforeBurst = model.renderRequestID
        for index in 0..<100 {
            nativeEvent("item/agentMessage/delta", ["itemId": "burst", "turnId": "burst-turn", "delta": "\(index),"])
        }
        runningObservation.cancel()
        precondition(runningPublications == 1, "Repeated tokens bypassed the render throttle through liveRunning")
        precondition(model.renderRequestID == beforeBurst)
        await model.renderedMessagesRebuildTask?.value
        await model.renderPreparationTask?.value
        let burst = model.renderedMessages.first { $0.id == "burst" }
        precondition(model.renderRequestID == beforeBurst + 1 && model.publishedRenderID == model.renderRequestID)
        precondition(burst?.text == (0..<100).map { "\($0)," }.joined() && burst?.markdown != nil)
        model.beginLiveMessage(id: "resume", turnID: "resume-turn", text: "Before")
        model.lastThreadEventID = 6
        model.handleThreadEvent(SSEEvent(id: nil, name: "replay-start", data: Data(#"{"resumed":true}"#.utf8)),
                                expectedThreadID: old.thread.id)
        let suffix = try! JSONSerialization.data(withJSONObject: ["method": "item/agentMessage/delta",
            "params": ["itemId": "resume", "turnId": "resume-turn", "delta": " after reconnect"]])
        let resumed = SSEEvent(id: "epoch:7", name: "notification", data: suffix)
        model.handleThreadEvent(resumed, expectedThreadID: old.thread.id)
        model.handleThreadEvent(resumed, expectedThreadID: old.thread.id)
        model.handleThreadEvent(SSEEvent(id: "epoch:7", name: "replay-complete",
            data: Data(#"{"latestEventId":"epoch:7"}"#.utf8)), expectedThreadID: old.thread.id)
        precondition(model.liveMessages.first { $0.id == "resume" }?.text == "Before after reconnect",
                     "Reconnect suffix replay lost or duplicated deltas")
        precondition(!model.threadStreamReplaying, "Replay-complete sharing the last event ID was dropped")
        model.beginLiveMessage(id: "answer-t1", turnID: "t1", text: "abc")
        model.acceptThreadPage(page("abcdef", revision: 3), threadID: old.thread.id)
        model.handleThreadEvent(SSEEvent(id: nil, name: "replay-start", data: Data(#"{"resumed":true}"#.utf8)),
                                expectedThreadID: old.thread.id)
        nativeEvent("item/agentMessage/delta", ["turnId": "t1", "itemId": "answer-t1", "delta": "def"])
        precondition(!model.liveMessages.contains { $0.text == "abcdefdef" }, "HTTP already contained the replay suffix")
        nativeEvent("item/agentMessage/delta", ["turnId": "t1", "itemId": "answer-t1", "delta": "g"])
        precondition(model.liveMessages.contains { $0.text == "abcdefg" })
        model.handleThreadEvent(SSEEvent(id: nil, name: "replay-start", data: Data(#"{"resetRequired":true}"#.utf8)),
                                expectedThreadID: old.thread.id)
        model.handleThreadEvent(SSEEvent(id: "new-epoch:1", name: "replay-complete",
            data: Data(#"{"resetRequired":true,"latestEventId":"new-epoch:1"}"#.utf8)), expectedThreadID: old.thread.id)
        precondition(model.lastThreadEventID == 1 && !model.threadStreamReplaying,
                     "Controller restart must reset the event sequence")
        model.cancelDetailRead()
        model.clearLiveMessages()
        model.liveRunning = false
        model.startNewChat()
        model.selectedServerProfileID = "cache-test-host"
        model.uiCachePage = old
        await model.openThread(old.thread, projectCWD: nil)
        model.beginLiveMessage(id: "answer-t2", turnID: "t2", text: "最新回复：已经显示")
        model.pendingOutgoing = ChatMessage(id: "outgoing-test", role: .user, text: "刚刚发出的提问",
            executionStatus: "sent", sourceTurnID: "t2",
            attachments: [MessageAttachment(name: "图.png", path: "/image.png", kind: .image)])
        model.rebuildRenderedMessages()
        await model.renderPreparationTask?.value
        precondition(model.messages.contains { $0.text == "最新回复：已经显示" }, "Missing turn must display live content")

        // Leave before the terminal HTTP reload, reopen offline, then read with a new cache instance.
        model.startNewChat()
        model.uiCachePage = nil
        await model.openThread(old.thread, projectCWD: nil)
        await model.renderPreparationTask?.value
        precondition(model.messages.contains { $0.text == "最新回复：已经显示" }, "Immediate reopen regressed")
        precondition(model.pendingOutgoing?.attachments.count == 1)
        await cache.flush()
        let coldCache = LocalConversationCache(rootURL: root)
        let cold = AppViewModel(conversationCache: coldCache)
        cold.selectedServerProfileID = "cache-test-host"
        await cold.openThread(old.thread, projectCWD: nil)
        await cold.renderPreparationTask?.value
        precondition(cold.messages.contains { $0.text == "最新回复：已经显示" }, "Cold disk restore regressed")
        precondition(cold.pendingOutgoing?.executionStatus == "sent")
        precondition(coldCache.loadThread(threadID: old.thread.id, profileID: "different-host") == nil)

        cold.uiCachePage = page("最新回复：", state: "inProgress", turnID: "t2")
        await cold.loadThread(old.thread.id, force: true)
        await cold.renderPreparationTask?.value
        precondition(cold.messages.contains { $0.text == "最新回复：已经显示" }, "Short HTTP snapshot erased live text")
        cold.threadStreamReplaying = true
        cold.beginLiveMessage(id: "answer-t2", turnID: "t2")
        cold.appendLiveDelta(id: "answer-t2", turnID: "t2", delta: "最新回复：")
        cold.rebuildRenderedMessages()
        await cold.renderPreparationTask?.value
        precondition(cold.messages.contains { $0.text == "最新回复：已经显示" }, "SSE replay regressed restored text")
        cold.appendLiveDelta(id: "answer-t2", turnID: "t2", delta: "已经显示")
        cold.replayedMessageText = [:]
        cold.appendLiveDelta(id: "answer-t2", turnID: "t2", delta: "不完整的重放尾部")
        precondition(cold.liveMessages.last?.text == "最新回复：已经显示", "Truncated replay replaced the full message")
        cold.threadStreamReplaying = false
        cold.uiCachePage = page("最新回复：已经显示", revision: 2, turnID: "t2")
        await cold.loadThread(old.thread.id, force: true)
        await cold.renderPreparationTask?.value
        precondition(cold.liveMessages.isEmpty, "Matching snapshot must acknowledge overlay")
        precondition(cold.messages.filter { $0.id == "answer-t2" }.count == 1, "Duplicate final reply")
        cold.appendLiveDelta(id: "answer-t2", turnID: "t2", delta: "，继续")
        precondition(cold.liveMessages.last?.text == "最新回复：已经显示，继续", "Delta must use acknowledged baseline")
        cold.uiCachePage = page("修改后的最终回复", revision: 3, turnID: "t2")
        await cold.loadThread(old.thread.id, force: true)
        await cold.renderPreparationTask?.value
        precondition(cold.messages.contains { $0.text == "修改后的最终回复" }, "Completed correction ignored")
        cold.uiCachePage = old
        await cold.loadThread(old.thread.id, force: true)
        precondition(cold.detail?.thread.updatedAt == 3, "Old HTTP revision replaced newer snapshot")
        cold.started = true
        cold.uiCachePage = page("前台恢复后的最新回复", revision: 4, turnID: "t2")
        await cold.resumeFromForeground()
        precondition(cold.detail?.turns.last?.items?.last?.renderedText == "前台恢复后的最新回复",
                     "Foreground must revalidate completed conversations")
        let lagging = page("旧回复", revision: 4)
        let retained = cold.mergingLatestPage(lagging, into: cold.detail)
        precondition(retained.turns.map(\.id) == ["t1", "t2"], "Missing latest turn must not reorder history")
        cold.beginLiveMessage(id: "commentary-t2", turnID: "t2", text: "中间分析", phase: "commentary")
        cold.rebuildRenderedMessages()
        await cold.renderPreparationTask?.value
        precondition(!cold.messages.contains { $0.text == "中间分析" }, "Restored commentary must stay folded")
        precondition(cold.messages.contains { $0.processItems?.contains { $0.text == "中间分析" } == true })

        // Acknowledged-only persistence; incomplete sends must not reappear as sent.
        cold.pendingOutgoing = ChatMessage(id: "unacknowledged", role: .user, text: "发送中", executionStatus: "sending")
        cold.suspendForBackground()
        await coldCache.flush()
        let saved = coldCache.loadThread(threadID: old.thread.id, profileID: "cache-test-host")!
        precondition(saved.pendingOutgoing == nil)
        precondition(saved.detail.turns.count == 2, "Latest-page save discarded loaded history")
        precondition(saved.detail.nextBefore == "older-cursor")
        precondition(saved.liveMessages?.first?.phase == "commentary")

        // Serial writes must retain the newest enqueue even after large earlier snapshots.
        for revision in 0..<30 {
            let value = page(String(repeating: "缓存", count: revision == 0 ? 100_000 : revision + 1), revision: revision)
            coldCache.saveThread(CachedThreadDetail(threadID: old.thread.id, detail: value, savedAt: Double(revision)),
                                profileID: "queue-check")
        }
        await coldCache.flush()
        let disk = LocalConversationCache(rootURL: root)
        precondition(disk.loadThread(threadID: old.thread.id, profileID: "queue-check")?.detail.thread.updatedAt == 29)

        let compactTurns: [[String: Any]] = (0..<36).map { index in
            var user: [String: Any] = ["id": "user-\(index)", "type": "userMessage",
                "content": [["type": "text", "text": "问题 \(index)"]]]
            var answer: [String: Any] = ["id": "final-\(index)", "type": "agentMessage", "text": "回答 \(index)", "phase": "final_answer"]
            if index % 2 == 0 { user["createdAt"] = index * 2; answer["createdAt"] = index * 2 + 1 }
            return ["id": "compact-\(index)", "status": "completed", "items": [user, answer],
                    "processItemCount": 2, "detailsLoaded": false, "durationMs": 1000]
        }
        let turns = try! JSONDecoder().decode([CloudexTurn].self, from: JSONSerialization.data(withJSONObject: compactTurns))
        let full = ThreadDetail(thread: old.thread, turns: turns, hasMoreBefore: false, nextBefore: nil)
        let gap = AppViewModel(conversationCache: coldCache)
        gap.selectedServerProfileID = "gap-check"
        gap.selectedThreadID = old.thread.id
        gap.detail = full
        gap.cachedOlderTurns = Array(turns.prefix(24))
        let distantTurns = (100..<112).map { page("远端回答 \($0)", revision: 2, turnID: "distant-\($0)").turns[0] }
        let distant = ThreadDetail(thread: page("", revision: 2).thread, turns: distantTurns,
                                   hasMoreBefore: true, nextBefore: "gap-cursor")
        gap.acceptThreadPage(distant, threadID: old.thread.id)
        precondition(gap.detail?.turns.map(\.id) == distantTurns.map(\.id) && gap.cachedOlderTurns.isEmpty
                     && gap.detail?.hasMoreBefore == true && gap.detail?.nextBefore == "gap-cursor",
                     "A distant newer page hid the uncached history gap behind a stale complete-cache cursor")
        await gap.checkRetainedUpdates(page: distant, latest: full)
        await gap.checkDirectoryPaging(current: distant, latest: full, older: old)
        gap.cacheCheckpointTask?.cancel()
        cold.startNewChat()
        coldCache.saveThread(CachedThreadDetail(threadID: old.thread.id, detail: full, savedAt: 0), profileID: "cache-test-host")
        await coldCache.flush()
        cold.uiCachePage = nil
        await cold.openThread(old.thread, projectCWD: nil)
        precondition(cold.detail?.turns.count == 12 && cold.cachedOlderTurns.count == 24, "First cache page must be bounded")
        cold.acceptThreadPage(ThreadDetail(thread: old.thread, turns: Array(turns.suffix(12)),
            hasMoreBefore: true, nextBefore: "turn-25"), threadID: old.thread.id)
        precondition(cold.messages.map(\.id) == (24..<36).flatMap { ["user-\($0)", "compact-\($0)-process-summary", "final-\($0)"] }, "Missing timestamps must not reorder turns")
        await cold.loadOlderTurns()
        precondition(cold.detail?.turns.count == 24 && cold.cachedOlderTurns.count == 12)
        await cold.loadOlderTurns()
        precondition(cold.detail?.turns.count == 36 && !cold.hasMoreHistory)
        cold.startNewChat()
        await coldCache.flush()
        cold.uiCacheReadDelay = .milliseconds(150)
        cold.uiCachePage = ThreadDetail(thread: old.thread, turns: Array(turns.suffix(12)))
        await cold.openThread(old.thread, projectCWD: nil)
        precondition(cold.detail?.turns.count == 12 && cold.cachedOlderTurns.count == 24, "Network winner must retain unrendered cache history")
        cold.startNewChat()
        await coldCache.flush()
        cold.uiCachePage = ThreadDetail(thread: old.thread, turns: Array(turns.suffix(1)), hasMoreBefore: false)
        await cold.openThread(old.thread, projectCWD: nil)
        precondition(cold.detail?.turns.count == 1 && !cold.hasMoreHistory && cold.cachedOlderTurns.isEmpty,
                     "A late cache inserted removed turns into a complete network snapshot")
        cold.startNewChat()
        cold.uiCacheReadDelay = .zero
        cold.uiPageDelay = .milliseconds(150)
        var visibleThenEmpty = false
        var visible = false
        let observation = cold.$renderedMessages.sink { messages in
            if visible && messages.isEmpty { visibleThenEmpty = true }
            if !messages.isEmpty { visible = true }
        }
        await cold.openThread(old.thread, projectCWD: nil)
        observation.cancel()
        precondition(visible && !visibleThenEmpty, "Background synchronization blanked first content")
        cold.uiPageDelay = .zero

        // An idle Desktop update arriving during HTTP must queue one follow-up read.
        cold.uiPageDelay = .milliseconds(150)
        cold.uiPageReads = 0
        let changed = SSEEvent(id: nil, name: "history/changed", data: Data("{}".utf8))
        cold.handleThreadEvent(changed, expectedThreadID: old.thread.id)
        let firstReload = cold.eventReloadTask
        while cold.uiPageReads == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        cold.uiCachePage = page("会话实时更新", revision: 5, turnID: "t2")
        cold.handleThreadEvent(changed, expectedThreadID: old.thread.id)
        cold.handleThreadEvent(changed, expectedThreadID: old.thread.id)
        await firstReload?.value
        try? await Task.sleep(for: .milliseconds(220))
        await cold.renderPreparationTask?.value
        precondition(cold.uiPageReads == 2 && cold.messages.contains { $0.text == "会话实时更新" },
                     "History changes during an in-flight read must coalesce and then refresh")
        cold.uiPageDelay = .zero
        cold.uiPageReads = 0
        let revised = page("一个文件变化", revision: 6, turnID: "t2", syncRevision: "revised")
        cold.uiCachePage = revised
        func projectEvent(_ thread: CloudexThread) -> SSEEvent {
            let project = CloudexProject(id: "updates", name: "Updates", cwd: "/updates", threads: [thread], updatedAt: nil)
            let data = try! JSONEncoder().encode(ProjectSnapshot(projects: [project], reason: "session-changed"))
            return SSEEvent(id: nil, name: "threads/changed", data: data)
        }
        cold.handleThreadEvent(changed, expectedThreadID: old.thread.id)
        cold.handleGlobalEvent(projectEvent(revised.thread))
        await cold.eventReloadTask?.value
        precondition(cold.uiPageReads == 1 && cold.selectedThread?.syncRevision == "revised",
                     "Project and thread notifications for a single change must share a read")
        var withAgent = revised.thread
        withAgent.subagents = [try! JSONDecoder().decode(CloudexThread.self,
            from: Data(#"{"id":"only-child","parentThreadId":"cache-test","agentStatus":"active"}"#.utf8))]
        cold.handleGlobalEvent(projectEvent(withAgent))
        precondition(cold.eventReloadTask == nil && cold.selectedSubagents.first?.id == "only-child",
                     "Child-only changes must update the sheet without reading the parent")
        // The same file version can reach the project stream during a detail GET.
        // A later version still needs a follow-up. Unversioned history hints also do.
        let arriving = page("同一份记录", revision: 7, turnID: "t2", syncRevision: "arrival")
        let following = page("又有变化", revision: 8, turnID: "t2", syncRevision: "follow")
        cold.uiPageDelay = .milliseconds(80)
        for (next, expectedReads) in [(arriving, 1), (following, 2)] {
            cold.uiPageReads = 0
            cold.uiCachePage = arriving
            cold.handleThreadEvent(changed, expectedThreadID: old.thread.id)
            let request = cold.eventReloadTask
            while cold.uiPageReads == 0 { try? await Task.sleep(for: .milliseconds(5)) }
            cold.uiCachePage = next
            cold.handleGlobalEvent(projectEvent(next.thread))
            await request?.value
            await cold.eventReloadTask?.value
            precondition(cold.uiPageReads == expectedReads && cold.selectedThread?.syncRevision == next.thread.syncRevision,
                         "A directory notice must be checked against the completed request")
        }

        // An existing request and a scheduled event must not both start a retry.
        cold.uiPageReads = 0
        let priorRead = Task { await cold.loadThread(old.thread.id, force: true) }
        while cold.uiPageReads == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        cold.nextEventRead = .now.advanced(by: .milliseconds(130))
        let updated = page("核对读取次数", revision: 9, turnID: "t2", syncRevision: "updated")
        cold.uiCachePage = updated
        cold.handleThreadEvent(changed, expectedThreadID: old.thread.id)
        cold.handleGlobalEvent(projectEvent(updated.thread))
        await priorRead.value
        await cold.eventReloadTask?.value
        precondition(cold.uiPageReads == 2 && cold.selectedThread?.syncRevision == "updated",
                     "An in-flight read must not schedule two follow-ups for one change")

        func signal(_ method: String, _ id: String) {
            let data = try! JSONSerialization.data(withJSONObject: ["method": method, "params": ["turn": ["id": id]]])
            cold.handleThreadEvent(SSEEvent(id: nil, name: "notification", data: data), expectedThreadID: old.thread.id)
        }

        // The previous turn's terminal retry must never swallow the next turn.
        cold.uiPageReads = 0
        cold.uiPageDelay = .zero
        signal("turn/completed", "t2")
        await Task.yield()
        signal("turn/started", "t3")
        cold.uiCachePage = page("新一轮已写入", revision: 10, turnID: "t3", syncRevision: "new-turn")
        cold.handleThreadEvent(changed, expectedThreadID: old.thread.id)
        await cold.eventReloadTask?.value
        precondition(cold.uiPageReads == 1 && cold.selectedThread?.syncRevision == "new-turn" && cold.terminalReloadTask == nil,
                     "The previous terminal retry blocked or outlived the new turn")

        cold.uiPageReads = 0
        cold.nextEventRead = nil
        signal("turn/completed", "t3")
        cold.handleThreadEvent(changed, expectedThreadID: old.thread.id)
        await cold.eventReloadTask?.value
        await cold.terminalReloadTask?.value
        precondition(cold.uiPageReads == 1, "A confirmed terminal snapshot must stop the delayed retry")

        cold.uiPageReads = 0
        cold.nextEventRead = nil
        cold.uiPageDelay = .milliseconds(200)
        cold.uiCachePage = page("新一轮已完成", revision: 11, turnID: "t4", syncRevision: "confirmed")
        signal("turn/completed", "t4")
        cold.handleThreadEvent(changed, expectedThreadID: old.thread.id)
        await cold.eventReloadTask?.value
        await cold.terminalReloadTask?.value
        precondition(cold.uiPageReads == 1 && cold.selectedThread?.syncRevision == "confirmed",
                     "A slow snapshot requested after completion must not queue a redundant retry")

        // In contrast, a read started before completion may return the old page.
        cold.uiPageReads = 0
        let beforeCompletion = Task { await cold.loadThread(old.thread.id, force: true) }
        while cold.uiPageReads == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        cold.uiCachePage = page("结束后补读", revision: 12, turnID: "t5", syncRevision: "after-completion")
        signal("turn/completed", "t5")
        await beforeCompletion.value
        await cold.terminalReloadTask?.value
        precondition(cold.uiPageReads == 2 && cold.selectedThread?.syncRevision == "after-completion",
                     "A snapshot requested before completion still needs a follow-up")

        // A terminal read can also be servicing a pending history notice.
        cold.uiPageReads = 0
        cold.uiCachePage = page("上一轮最终正文", revision: 13, turnID: "t6", syncRevision: "final-six")
        cold.nextEventRead = .now.advanced(by: .milliseconds(160))
        signal("turn/started", "t6")
        signal("turn/completed", "t6")
        let saving = cold.terminalReloadTask
        cold.handleThreadEvent(changed, expectedThreadID: old.thread.id)
        while cold.uiPageReads == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        signal("turn/started", "t7")
        await saving?.value
        await cold.eventReloadTask?.value
        precondition(cold.uiPageReads == 1 && cold.selectedThread?.syncRevision == "final-six" &&
                     cold.active && cold.currentTurnID == "t7",
                     "Starting the next turn must not discard an in-flight final page or lose the new running state")

        cold.reconcileExecution(with: cold.uiCachePage!, threadID: old.thread.id)
        precondition(cold.currentTurnID == "t7", "A repeated terminal page cleared the next turn before its first item")

        // The server can finish two turns before the first has reached disk.
        let busy = page("仍显示上一轮", revision: 14, state: "inProgress", turnID: "t7", syncRevision: "busy", active: true)
        cold.acceptThreadPage(busy, threadID: old.thread.id)
        cold.uiPageReads = 0
        cold.uiPageDelay = .zero
        cold.uiCachePage = page("连续完成", revision: 15, turnID: "t8", syncRevision: "final-eight")
        signal("turn/completed", "t7")
        signal("turn/started", "t8")
        signal("turn/completed", "t8")
        await cold.terminalReloadTask?.value
        signal("turn/started", "t7")
        let lateItem = Data(#"{"method":"item/started","params":{"turnId":"t7","item":{"id":"late","type":"agentMessage"}}}"#.utf8)
        cold.handleThreadEvent(SSEEvent(id: nil, name: "notification", data: lateItem), expectedThreadID: old.thread.id)
        precondition(cold.uiPageReads == 1 && cold.selectedThread?.syncRevision == "final-eight" &&
                     !cold.active && cold.currentTurnID == nil,
                     "A stale running page or late turn start must not revive a finished turn")

        cold.uiPageDelay = .milliseconds(150)
        let staleRead = Task { await cold.loadThread(old.thread.id, force: true) }
        await Task.yield()
        cold.startNewChat()
        await staleRead.value
        precondition(cold.detail == nil && cold.detailPageTask == nil, "Navigation left the previous HTTP read alive")
        cold.uiPageDelay = .zero

        // Exercise the real submit callback, substituting only the transport result.
        cold.uiSubmitResult = Task { try await Task.sleep(for: .milliseconds(100)); throw URLError(.timedOut) }
        cold.isRefreshing = true
        let sending = Task { await cold.submitPrompt("发送中切换", steering: false) }
        await Task.yield()
        precondition(cold.isBusy && cold.pendingOutgoing?.text == "发送中切换", "Refresh must not block optimistic sending")
        cold.startNewChat()
        cold.draft = "另一会话的草稿"
        cold.localError = "另一会话的提示"
        _ = await sending.value
        precondition(cold.draft == "另一会话的草稿" && cold.localError == "另一会话的提示" && !cold.isBusy, "Old send mutated new conversation")
        cold.isRefreshing = false
        cold.uiSubmitResult = Task { throw URLError(.timedOut) }
        _ = await cold.submitPrompt("结果待确认", steering: false)
        precondition(cold.pendingOutgoing?.executionStatus == "unconfirmed", "Timeout must not imply failure or automatically resend")
        precondition(!cold.active, "A timed-out new conversation must not stay running without an ID")
        await checkInterruptedSends()
        await checkPromptIsolation()
        model.cacheCheckpointTask?.cancel()
        cold.cacheCheckpointTask?.cancel()
        await cache.flush()
        await coldCache.flush()
        projects = [CloudexProject(id: "cache-check", name: "缓存回归通过", cwd: "/cache-check", threads: [old.thread], updatedAt: nil)]
    }

    func startUIFixtureStream() {
        guard ProcessInfo.processInfo.arguments.contains("--ui-stream-fixture") else { return }
        uiFixtureStreamTask?.cancel()
        let thread = selectedThreadID, generation = threadOpenGeneration
        liveRunning = true
        beginLiveMessage(id: "ui-stream", turnID: "ui-turn-5", text: "流式输出：")
        let start = ContinuousClock.now
        uiFixtureStreamTask = Task { [weak self] in
            // The producer has its own timeline. A delayed main actor must
            // still receive each delta, without moving all future deadlines.
            for i in 1...500 {
                let due = start.advanced(by: .milliseconds(i * 10))
                if ContinuousClock.now < due {
                    try? await Task.sleep(until: due, tolerance: .zero, clock: .continuous)
                }
                guard !Task.isCancelled, let self, self.threadOpenGeneration == generation,
                      self.selectedThreadID == thread else { return }
                self.appendLiveDelta(id: "ui-stream", turnID: "ui-turn-5", delta: "文")
            }
            guard let self else { return }
            let end = ContinuousClock.now
            self.appendLiveDelta(id: "ui-stream", turnID: "ui-turn-5", delta: "终态已到达")
            self.liveRunning = false
            await self.renderPreparationTask?.value
            guard !Task.isCancelled, self.threadOpenGeneration == generation, self.selectedThreadID == thread else { return }
            let published = ContinuousClock.now
            let row = self.renderedMessages.first { $0.id == "ui-stream" }
            precondition(row?.text == "流式输出：" + String(repeating: "文", count: 500) + "终态已到达" && row?.markdown != nil)
            print("Cloudex stream fixture 500 deltas", start.duration(to: end), "final publish", end.duration(to: published))
        }
    }

    private func mockEditedMessage(context: SentMessageEditContext, retryFork: CloudexThread?,
                                   payload: [String: Any]) async throws -> ForkThreadResponse {
        uiEditAttempts += 1
        let attempt = uiEditAttempts
        if ProcessInfo.processInfo.arguments.contains("--ui-edit-message-fail-once"), attempt > 1 {
            precondition(retryFork?.id == "ui-edit-fork", "A retry must send to the retained fork without creating another fork")
        }
        try await Task.sleep(for: .milliseconds(250))
        if ProcessInfo.processInfo.arguments.contains("--ui-edit-message-reject-before-fork"), attempt == 1 {
            throw APIClientError.submission(message: "模拟分叉失败，修改内容已保留", unconfirmed: false)
        }
        let thread = retryFork ?? CloudexThread(id: "ui-edit-fork", name: "修改后的分支", preview: payload["message"] as? String,
            cwd: context.projectCWD, status: ThreadStatus(type: "active", activeFlags: []), model: "gpt-6-sol",
            createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970, usage: nil, provider: "codex",
            forkedFromId: context.sourceThreadID)
        let sourceTurns = detail?.turns ?? []
        let cutoff = sourceTurns.firstIndex { $0.id == context.turnID } ?? 0
        let prefix = Array(sourceTurns.prefix(cutoff))
        uiEditedFork = ThreadDetail(thread: thread, turns: prefix)
        if ProcessInfo.processInfo.arguments.contains("--ui-edit-message-fail-once"), attempt == 1 {
            return ForkThreadResponse(thread: thread, sendError: "模拟发送失败，修改内容已保留", sendUnconfirmed: false)
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-edit-message-unconfirmed") {
            return ForkThreadResponse(thread: thread, sendError: "模拟发送结果待确认", sendUnconfirmed: true)
        }
        let files = payload["files"] as? [[String: String]] ?? []
        let text = payload["message"] as? String ?? ""
        let content: [[String: Any]] = [["type": "text", "text": text]] + files.map {
            ["type": $0["kind"] == "image" ? "localImage" : "file", "path": $0["path"] ?? "", "name": "原消息图片.png"]
        }
        let turn: [String: Any] = ["id": "ui-edit-turn", "status": "completed", "items": [
            ["id": "ui-edited-user", "type": "userMessage", "content": content],
            ["id": "ui-edited-answer", "type": "agentMessage", "text": "修改后的回复：\(text)\n保留附件：\(files.count)"]]]
        let decoded = try JSONDecoder().decode(CloudexTurn.self, from: JSONSerialization.data(withJSONObject: turn))
        uiEditedFork = ThreadDetail(thread: thread, turns: prefix + [decoded])
        return ForkThreadResponse(thread: thread, turn: SubmittedTurn(id: "ui-edit-turn"))
    }

    private func startUIEditedReply(threadID: String) {
        guard ProcessInfo.processInfo.arguments.contains("--ui-edit-message-fixture"),
              let snapshot = uiEditedFork, snapshot.thread.id == threadID else { return }
        uiFixtureStreamTask?.cancel()
        uiFixtureStreamTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, self.selectedThreadID == threadID else { return }
            self.detail = snapshot
            self.pendingOutgoing = nil
            self.liveRunning = false
        }
    }

    // In-memory UI regression data only; never creates Codex sessions or contacts a server.
    private func loadUIFixture(thread: CloudexThread? = nil) async {
        if thread == nil, !ProcessInfo.processInfo.arguments.contains("--ui-preserve-details") {
            chatDetails = ProcessInfo.processInfo.arguments.contains("--ui-all-details")
                ? ChatDetailPreferences(process: true, thinking: true, tools: true, progress: true, statistics: true)
                : ChatDetailPreferences()
        }
        // A test run must never reuse a device's paired computer or its token.
        let usesPreview = ProcessInfo.processInfo.arguments.contains("--ui-queue-fixture")
            || ProcessInfo.processInfo.arguments.contains("--ui-preview-fixture")
            || ProcessInfo.processInfo.arguments.contains("--ui-approval-fixture")
        serverURL = usesPreview ? "http://127.0.0.1:18089" : ""
        lanServerURL = ""
        tailscaleServerURL = serverURL
        connectionMode = .automatic
        authToken = ""
        serverProfiles = []
        serverOverviews = [:]
        if ProcessInfo.processInfo.arguments.contains("--ui-first-connection") {
            isServerReachable = false
            return
        }
        isOpeningThread = true
        conversationLoadState = .loading
        defer { isOpeningThread = false }
        uiFixtureStreamTask?.cancel()
        clearLiveMessages()
        liveRunning = false
        if ProcessInfo.processInfo.arguments.contains("--ui-model-fixture") {
            selectedAgentProvider = .codex
            models = Self.modelFixture
            applyConversationModel(thread, reset: true)
        } else {
            selectedModelID = "gpt-6-sol"
        }
        codexMode = .requestApproval
        isServerReachable = true
        let fixtureThreads = ["CV", "Calcu"].map { name in
            var root = CloudexThread(id: "ui-\(name)", name: "布局回归 \(name)", preview: "长文本与键盘布局",
                          cwd: "/ui/\(name)", status: nil, model: nil, createdAt: nil,
                          updatedAt: nil, usage: nil, provider: "codex")
            if name == "CV", ProcessInfo.processInfo.arguments.contains("--ui-subagents-fixture") {
                let agentTasks = [
                    "research": "模拟网络中断，确认能否从上次读取的位置继续。",
                    "nested": "比对恢复前后的消息序号。",
                    "review": "恢复断网前保留的草稿和附件。",
                    "audit": "检查历史消息有没有重复或缺失。",
                    "stop": "测试局域网与 VPN 之间的切换。"
                ]
                func agent(_ key: String, _ title: String, _ activity: String, parent: String = "ui-CV", children: [CloudexThread] = []) -> CloudexThread {
                    CloudexThread(id: "ui-agent-\(key)", name: title, preview: agentTasks[key],
                        cwd: "/ui/CV", status: ThreadStatus(type: activity == "active" ? "active" : "idle", activeFlags: []),
                        model: nil, createdAt: nil, updatedAt: nil, usage: nil, provider: "codex",
                        parentThreadId: parent, agentNickname: title, agentRole: key == "nested" ? "worker" : nil, agentStatus: activity,
                        threadSource: "subagent", canAcceptDirectInput: false, subagents: children)
                }
                root.subagents = [agent("research", "探索", "active", children: [agent("nested", "资料整理", "completed", parent: "ui-agent-research")]),
                                  agent("review", "复核", "completed"), agent("audit", "审计", "failed"), agent("stop", "中断检查", "interrupted")]
                if ProcessInfo.processInfo.arguments.contains("--ui-waiting-agent") {
                    root.subagents?.append(agent("network", "网络校验", "waiting"))
                }
            }
            return root
        }
        if !isReadOnlyViewer {
            projects = fixtureThreads.map {
                CloudexProject(id: $0.id, name: String($0.id.dropFirst(3)), cwd: $0.cwd!,
                    threads: [$0] + (uiEditedFork?.thread.cwd == $0.cwd ? [uiEditedFork!.thread] : []), updatedAt: nil)
            }
        }
        let workspaceFixture = ProcessInfo.processInfo.arguments.contains("--ui-workspace-fixture")
        if workspaceFixture, !isReadOnlyViewer {
            let actions = ProcessInfo.processInfo.arguments.contains("--ui-thread-actions")
            let goal = ProcessInfo.processInfo.arguments.contains("--ui-goal-fixture")
            updateThreadCapabilities(HealthResponse(ok: true, codexConnected: true,
                pendingApprovalCount: 0, pendingInputCount: 0, threadRename: actions,
                threadUnarchive: actions, historySource: "cli-local", threadGoal: goal,
                threadReadState: ProcessInfo.processInfo.arguments.contains("--ui-read-states")))
            pendingApprovals = [ApprovalRequest(id: "ui-approval", method: "item/commandExecution/requestApproval",
                threadId: "workspace-1-0", turnId: "workspace-turn", itemId: "workspace-check",
                reason: "需要下载最新路网，更新离线地图。", command: "npm run maps:update", cwd: "/ui/City Atlas",
                grantRoot: nil, networkApprovalContext: nil, availableDecisions: ["accept", "decline"],
                permissionSummary: nil, requestedAt: nil, requestKey: "ui-only")]
            if ProcessInfo.processInfo.arguments.contains("--ui-human-review") {
                pendingApprovals = [ApprovalRequest(id: "review", method: "item/commandExecution/requestApproval",
                    threadId: "workspace-1-0", turnId: "workspace-turn", itemId: "workspace-check",
                    reason: "需要下载最新路网，更新离线地图。", command: "npm run maps:update", cwd: "/ui/City Atlas",
                    grantRoot: nil, networkApprovalContext: nil, availableDecisions: ["accept", "acceptForSession", "decline", "cancel"],
                    permissionSummary: nil, requestedAt: nil, requestKey: "ui-review", kind: "humanCommand",
                    permissionDetails: [.init(access: "network"), .init(access: "write", targets: ["/ui/City Atlas/Maps"]),
                                        .init(access: "deny", targets: ["[glob] **/.env"])])]
            }
            let now = Date().timeIntervalSince1970
            let statusFilter = ProcessInfo.processInfo.arguments.contains("--ui-status-filter")
            if statusFilter, thread == nil { pinnedThreadIDs = ["workspace-2-1"] }
            if readStates.available, fixtureReadStates.isEmpty {
                for id in ["workspace-0-0", "workspace-0-1", "workspace-1-0", "workspace-2-1"] {
                    fixtureReadStates[id] = ThreadReadState(revision: UUID().uuidString,
                        firstUnread: id.hasSuffix("-1") ? .init(type: .threadStart, turnId: nil) : nil)
                }
            }
            let workspace = [
                ("Cloudex", ["断线后恢复对话", "优化长对话的滚动手感", "调整附件预览", "同步桌面端的模型选择"]),
                ("City Atlas", ["更新离线地图资源", "街区检索支持拼音", "把步行路线导出为 GPX"]),
                ("Notes", ["合并重复的读书笔记", "整理十一月书单"]),
                ("site", ["修复移动端导航栏遮挡标题的问题", "增加深色模式"]),
            ]
            projects = workspace.enumerated().map { offset, entry in
                let (name, titles) = entry
                let threads = titles.enumerated().map { index, title in
                    let running = offset < 2 && index == 0
                    let flags = offset == 1 && running ? ["waitingOnApproval"] : []
                    var root = CloudexThread(id: "workspace-\(offset)-\(index)", name: title, preview: nil,
                        cwd: "/ui/\(name)", status: ThreadStatus(type: running ? "active" : "idle", activeFlags: flags),
                        model: "gpt-6-sol", createdAt: now - 86400,
                        updatedAt: now - Double(120 + offset * 540 + index * 3600), usage: nil, provider: "codex")
                    if statusFilter, offset == 2 {
                        var child = CloudexThread(id: root.id + "-child", name: "书单助手", preview: nil,
                            cwd: root.cwd, status: nil, model: nil, createdAt: nil, updatedAt: nil,
                            usage: nil, provider: "codex", parentThreadId: root.id,
                            agentStatus: index == 0 ? "waiting" : "completed")
                        if index == 1 {
                            child.subagents = [CloudexThread(id: child.id + "-nested", name: "资料助手", preview: nil,
                                cwd: root.cwd, status: nil, model: nil, createdAt: nil, updatedAt: nil,
                                usage: nil, provider: "codex", parentThreadId: child.id, agentStatus: "running")]
                        }
                        root.subagents = [child]
                    }
                    return root
                }
                return CloudexProject(id: name, name: name, cwd: "/ui/\(name)", threads: threads, updatedAt: threads[0].updatedAt)
            }
        }
        let scrollingFixture = ProcessInfo.processInfo.arguments.contains("--ui-scroll-fixture")
        if scrollingFixture {
            projects = projects.map { project in
                let threads = (0..<80).map { index in
                    CloudexThread(id: "\(project.id)-\(index)", name: "滚动回归 \(index)", preview: "历史会话",
                                  cwd: project.cwd, status: nil, model: nil, createdAt: nil,
                                  updatedAt: Double(1800000000 - index), usage: nil, provider: "codex")
                }
                return CloudexProject(id: project.id, name: project.name, cwd: project.cwd, threads: threads, updatedAt: nil)
            }
        }
        guard let thread else { draft = ""; conversationLoadState = .idle; return }
        threadOpenGeneration += 1
        openConversationDraft(thread.id)
        selectedThreadID = thread.id
        selectedProjectCWD = thread.cwd
        var turns: [[String: Any]] = (0..<(scrollingFixture ? 36 : 6)).map { index -> [String: Any] in
            let items: [[String: Any]] = [
                ["type": "userMessage", "id": "ui-user-\(index)", "content": [["type": "text", "text": "检查第 \(index + 1) 轮消息"]]],
                ["type": "agentMessage", "id": "ui-answer-\(index)", "text": "这是用于检查布局的回复。\n\n**重点**：输入框增长时，聊天区域需要跟着缩小，文字不能穿过工具栏。\n\n工具栏放不下时会换行。继续输入多行文字时，草稿可以在输入框里滚动。" + (scrollingFixture ? "\n\n第 \(index) 轮 **Markdown**，`inline code` 与 [链接](https://example.com)。\n\n- 项目一\n- 项目二\n\n> 引用文本\n\n```swift\nlet count = \(index)\nprint(count)\n```\n\n| 列一 | 列二 |\n| --- | --- |\n| 内容 | 更多内容 |" : "")]
            ]
            return ["id": "ui-turn-\(index)", "status": "completed", "items": items]
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-uneven-fixture") {
            turns = (0..<36).map { index in
                let text = index == 35 ? "这是实际的最后一条回复。" : String(repeating: "第 \(index) 轮：长短不一的历史消息，用于检查懒加载估算高度变化。\n\n", count: index % 3 == 0 ? 28 : 2)
                return ["id": "ui-turn-\(index)", "status": "completed", "items": [
                    ["type": "agentMessage", "id": "ui-answer-\(index)", "text": text]
                ]]
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-stream-fixture") {
            turns[5]["status"] = "inProgress"
            for index in turns.indices {
                var items = turns[index]["items"] as! [[String: Any]]
                for item in items.indices { items[item]["createdAt"] = Double(1700000000 + index * 2 + item) }
                turns[index]["items"] = items
            }
        }
        if thread.id == "ui-Calcu", ProcessInfo.processInfo.arguments.contains("--ui-empty-second-fixture") { turns = [] }
        if ProcessInfo.processInfo.arguments.contains("--ui-process-fixture") {
            for index in turns.indices {
                turns[index]["processItemCount"] = 2
                turns[index]["detailsLoaded"] = false
                turns[index]["durationMs"] = 12_000
                var items = turns[index]["items"] as! [[String: Any]]
                for item in items.indices { items[item]["createdAt"] = Double(1700000000 + index * 2 + item) }
                turns[index]["items"] = items
            }
            uiProcessAttempts = 0
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-preview-fixture") {
            serverURL = "http://127.0.0.1:18089"
            turns = [["id": "preview-turn", "status": "completed", "items": [
                ["type": "imageArtifact", "id": "process-image", "attachments": [["name": "过程图片", "path": "/ui/picture.png", "kind": "image"]]],
                ["type": "agentMessage", "id": "preview-answer", "text": "[查看实际界面截图](/ui/guide.md)\n\n![生成图片](/ui/picture.png)\n\n[HTML](/ui/page.html) · [GIF](/ui/animation.gif)"]
            ]]]
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-details-fixture") {
            turns = [["id": "details-turn", "status": "completed", "items": [
                ["type": "userMessage", "id": "details-user", "content": [["type": "text", "text": "显示设置回归"]]],
                ["type": "thinking", "id": "details-thinking", "text": "可选思考摘要"],
                ["type": "commandExecution", "id": "details-tool", "command": "pwd", "status": "completed"],
                ["type": "agentMessage", "id": "details-progress", "text": "可选中间进展", "phase": "commentary"],
                ["type": "agentMessage", "id": "details-answer", "text": "最终回答始终可见", "phase": "final_answer"]
            ]]]
            if ProcessInfo.processInfo.arguments.contains("--ui-details-active") {
                turns[0]["status"] = "inProgress"
            }
        }
        if thread.isSubagent, ProcessInfo.processInfo.arguments.contains("--ui-subagents-fixture") {
            turns = [["id": "\(thread.id)-turn", "status": thread.isActive ? "inProgress" : "completed", "itemsView": "full", "detailsLoaded": true, "processItemCount": 2,
                "items": [["type": "userMessage", "id": "\(thread.id)-user", "content": [["type": "text", "text": "子智能体任务：\(thread.agentTitle)"]]],
                          ["type": "thinking", "id": "\(thread.id)-thinking", "text": "子智能体思考摘要"],
                          ["type": "commandExecution", "id": "\(thread.id)-tool", "command": "pwd", "status": "completed", "aggregatedOutput": "子智能体工具详情"],
                          ["type": "agentMessage", "id": "\(thread.id)-answer", "text": "子智能体活动过程：\(thread.agentTitle)", "phase": thread.isActive ? "commentary" : "final_answer"]]]]
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-edit-message-fixture"), thread.id == "ui-CV",
           var items = turns.last?["items"] as? [[String: Any]] {
            if ProcessInfo.processInfo.arguments.contains("--ui-edit-markdown") {
                items[0]["content"] = [["type": "text", "text": "## 示例: /tmp/demo.png\n\n    keep the indentation"]]
            } else {
                items[0]["content"] = [["type": "text", "text": "检查第 6 轮消息"],
                    ["type": "localImage", "path": "/ui-fixture.png", "name": "原消息图片.png"]]
            }
            turns[turns.count - 1]["items"] = items
        }
        if workspaceFixture {
            let question: String
            let answer: String
            switch thread.id {
            case "workspace-0-0" where ProcessInfo.processInfo.arguments.contains("--ui-aligned-tables"):
                question = "恢复连接后，哪些对话还在同步？"
                answer = #"""
                离线地图还在下载，读书笔记正在校验。

                | 对话名称 | 当前进度 | 待同步 |
                | :--- | :---: | ---: |
                | 离线地图 | 正在下载 | 128 条 |
                | 读书笔记 | 校验中 | 2 条 |
                | 登录异常 | 已完成 | 0 条 |

                可以在电脑上核对同步日志。

                检查项 | 内容
                --- | ---
                日志前缀 | sync\|
                记录数 | `grep sync app.log | wc -l`
                """#
            case "workspace-0-0" where ProcessInfo.processInfo.arguments.contains("--ui-tables-fixture"):
                question = "断网后需要重新同步所有对话吗？"
                answer = """
                不用。先恢复阅读位置，再补齐缺失的消息。

                | 数据 | 恢复方式 |
                | --- | --- |
                | 未发草稿 | 保留在这台手机上，重新打开对话后可以继续编辑。 |
                | 阅读进度 | 回到上次的位置。 |

                | 项目名 | 已缓存 | 待同步 |
                | --- | --- | --- |
                | Cloudex | 128 条 | 2 条 |
                | City Atlas | 96 条 | 0 条 |

                | 对话名称 | 连接线路 | 重试次数 | 最终状态 |
                | --- | --- | --- | --- |
                | 离线地图 | 局域网 | 1 次 | 已恢复 |
                """
            case "workspace-0-0":
                question = "地铁里经常断网，回到线上后能接着看之前的回复吗？"
                answer = "可以。恢复连接后，页面会从上次读到的位置继续。\n\n**有两种情况**\n\n- 短暂断网时，只补回漏掉的内容。\n- 如果电脑上的服务重启了，就重新读取最近的对话。\n\n正在输入的草稿会留在输入框里。"
            case "workspace-0-1":
                question = "看很长的对话时，能不能让滚动更顺一些？"
                answer = "长对话现在会先显示最近的消息。\n\n**向上翻阅时**\n\n- 旧消息分批加载，阅读位置保持不变。\n- 回复还在生成时，只刷新有变化的行。\n\n点底部的「回到最新」，就能接着读回复。"
            case "workspace-1-0":
                question = "帮我更新离线地图资源，保留之前收藏的路线。"
                answer = "已备份收藏的路线。下载新版路网需要你确认。"
            default:
                question = thread.title
                answer = "已完成「\(thread.title)」。"
            }
            var items: [[String: Any]] = [
                ["type": "userMessage", "id": "workspace-user", "content": [["type": "text", "text": question]]]
            ]
            if thread.id.hasPrefix("workspace-0-") {
                items.append(["type": "commandExecution", "id": "workspace-check",
                              "command": "swift test --filter ConversationTests", "status": "completed"])
            }
            items.append(["type": "agentMessage", "id": "workspace-answer", "phase": "final_answer", "text": answer])
            turns = [["id": "workspace-turn", "status": thread.isActive ? "inProgress" : "completed", "items": items]]
        }
        let data = try! JSONSerialization.data(withJSONObject: turns)
        // No real host access: the explicit preview fixture uses a loopback file-only server.
        let paginated = ProcessInfo.processInfo.arguments.contains("--ui-pagination-fixture")
        detail = ThreadDetail(thread: thread, turns: try! JSONDecoder().decode([CloudexTurn].self, from: data),
                              hasMoreBefore: paginated, nextBefore: paginated ? "ui-older" : nil)
        if let edited = uiEditedFork, thread.id == edited.thread.id { detail = edited }
        if workspaceFixture, ProcessInfo.processInfo.arguments.contains("--ui-goal-fixture") {
            liveUsage = thread.id == "workspace-0-0" ? try! JSONDecoder().decode(CloudexUsage.self, from: Data(
                #"{"modelContextWindow":128000,"last":{"inputTokens":17236,"cachedInputTokens":9216,"outputTokens":1252,"reasoningOutputTokens":430,"totalTokens":18488},"total":{"inputTokens":45496,"outputTokens":6554,"totalTokens":52050}}"#.utf8)) : nil
        }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 130))
        let image = renderer.image { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: 200, height: 130))
            ("截图缩略图" as NSString).draw(at: CGPoint(x: 20, y: 50), withAttributes: [.foregroundColor: UIColor.white, .font: UIFont.systemFont(ofSize: 24)])
        }
        _ = await AttachmentImageCache.prepare(image.pngData()!, path: "/ui-fixture.png", server: client.cacheScope)
        if !workspaceFixture, !isReadOnlyViewer, thread.id != uiEditedFork?.thread.id, attachedFiles.isEmpty {
            attachedFiles = [RemoteFileEntry(name: "截图.png", path: "/ui-fixture.png", type: "file", size: nil, modifiedAt: nil, selectable: true)]
        }
        await renderPreparationTask?.value
        conversationLoadState = .ready
        if ProcessInfo.processInfo.arguments.contains("--ui-queue-fixture") {
            recordRunningTurn("queue-turn", for: thread.id)
        } else if ProcessInfo.processInfo.arguments.contains("--ui-fast-ack") {
            // Resolve before a second or third touch can land in the same position.
            attachedFiles = []
            uiSubmitResult = Task { Data(#"{"turn":{"id":"fast-turn"}}"#.utf8) }
        }
    }

    func completeUISubagentFixture() {
        guard !isReadOnlyViewer, ProcessInfo.processInfo.arguments.contains("--ui-subagents-fixture") else { return }
        projects = projects.map { project in
            var threads = project.threads
            for index in threads.indices {
                threads[index].subagents = threads[index].subagents?.map { child in
                    guard child.id == "ui-agent-research" else { return child }
                    return CloudexThread(id: child.id, name: child.name, preview: child.preview, cwd: child.cwd,
                        status: ThreadStatus(type: "idle", activeFlags: []), model: child.model,
                        createdAt: child.createdAt, updatedAt: child.updatedAt, usage: child.usage, provider: child.provider,
                        parentThreadId: child.parentThreadId, agentNickname: child.agentNickname, agentRole: child.agentRole,
                        agentStatus: "completed", threadSource: child.threadSource, canAcceptDirectInput: false, subagents: child.subagents)
                }
            }
            return CloudexProject(id: project.id, name: project.name, cwd: project.cwd, threads: threads, updatedAt: project.updatedAt)
        }
    }
    #endif

    #if DEBUG
    private func prepareShareFixture() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        fixtureInboxURL = directory
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func add(_ text: String, image: Bool = false, age: TimeInterval) -> SharedItem {
            let id = UUID().uuidString
            let item = SharedItem(id: id, text: text, imageName: image ? "\(id).jpg" : nil, createdAt: Date().addingTimeInterval(-age))
            try! JSONEncoder().encode(item).write(to: directory.appendingPathComponent("\(id).json"))
            return item
        }
        _ = add("检查下载进度", age: 120)
        if ProcessInfo.processInfo.arguments.contains("--ui-share-stack") {
            _ = add("缺少照片", image: true, age: 60)
            let photo = add("地铁线路图", image: true, age: 1)
            let bytes = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 100)).jpegData(withCompressionQuality: 0.9) { context in
                UIColor.systemGroupedBackground.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 240, height: 100))
                UIColor.systemTeal.setFill()
                context.fill(CGRect(x: 30, y: 46, width: 180, height: 8))
                for x in [30, 90, 150, 210] { context.cgContext.fillEllipse(in: CGRect(x: x - 10, y: 40, width: 20, height: 20)) }
            }
            try! bytes.write(to: directory.appendingPathComponent(photo.imageName!))
        }
        loadSharedInbox()
    }
    #endif

    func start() async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-cache-regression") { await runCacheRegression(); return }
        if ProcessInfo.processInfo.arguments.contains("--ui-fixture") { await loadUIFixture(); return }
        if ProcessInfo.processInfo.arguments.contains("--ui-live-history") {
            guard !started, let host = activeServerProfile else { return }
            started = true
            selectedAgentProvider = .codex
            modelsLoaded = true
            chatDetails = ChatDetailPreferences()
            if ProcessInfo.processInfo.arguments.contains("--ui-share-inbox") {
                serverProfiles.append(ServerProfile(name: "Studio", lanURL: host.lanURL, tailscaleURL: "",
                                                    token: "", connectionMode: .lan))
                prepareShareFixture()
            }
            await startProfileConnection()
            if ProcessInfo.processInfo.arguments.contains("--ui-widget-tap"),
               let destination = TaskDestination(profileID: host.id, thread: currentWork.preferred) {
                _ = widgetLinks.url(for: destination, identifier: UUID(uuidString: "B8EE9091-A59C-4B4F-940D-3F40A9DE657B")!)
            }
            return
        }
        #endif
        guard !started else { return }
        started = true
        guard await loadProfilesIfNeeded() else { return }
        loadSharedInbox()
        await startProfileConnection()
    }

    func startReadOnlyViewer(_ thread: CloudexThread) async {
        guard isReadOnlyViewer else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-fixture") {
            await openThread(thread, projectCWD: thread.cwd)
            return
        }
        #endif
        started = true
        streamsStarted = true
        isForeground = true
        connectGlobalStream()
        startHealthMonitor()
        await openThread(thread, projectCWD: thread.cwd)
    }

    func closeReadOnlyViewer() {
        guard isReadOnlyViewer else { return }
        checkpointConversation()
        isForeground = false
        started = false
        streamsStarted = false
        connectionGeneration += 1
        threadOpenGeneration += 1
        cancelDetailRead()
        healthTask?.cancel()
        pollTask?.cancel()
        globalSSE.stop()
        threadSSE.stop()
    }

    func resumeFromForeground() async {
        isForeground = true
        guard started else { return }
        if !isReadOnlyViewer {
            let loaded = profilesLoaded
            guard await loadProfilesIfNeeded() else { return }
            loadSharedInbox()
            if !loaded {
                await startProfileConnection()
                return
            }
        }
        if streamsStarted { connectGlobalStream() }
        let generation = connectionGeneration
        let openGeneration = threadOpenGeneration
        let threadID = selectedThreadID
        if let threadID {
            connectThreadStream(threadID: threadID)
            if active { startPolling(threadID: threadID) }
        }
        async let metadata: Void = refresh(synchronizeConversation: false)
        // Revalidate completed conversations too; metadata and replay are independent.
        if let threadID { await loadThread(threadID, force: true) }
        await metadata
        guard isForeground, generation == connectionGeneration, openGeneration == threadOpenGeneration else { return }
        if let threadID, active { startPolling(threadID: threadID) }
    }

    func suspendForBackground() {
        isForeground = false
        readStates.invalidate(reset: true)
        checkpointConversation()
        detailLoadGeneration += 1
        cancelDetailRead()
        // Let the serial disk queue finish before iOS suspends the process.
        var backgroundTask = UIBackgroundTaskIdentifier.invalid
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save conversation") {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
        Task {
            await conversationCache.flush()
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }
        globalSSE.stop()
        threadSSE.stop()
        pollTask?.cancel()
        pollTask = nil
    }

    private func resetProfileSession() {
        overviewGeneration += 1
        serverOverviews.removeAll()
        taskSyncTime = nil
        resolvingTask = nil
        deferredNavigation = nil
        syncDiagnostics.reset()
        checkpointConversation()
        directoryScope = nil
        selectDraft(profileID: nil, target: nil)
        connectionGeneration += 1
        threadOpenGeneration += 1
        detailLoadGeneration += 1
        initialCacheLoadGeneration = nil
        cancelDetailRead()
        healthTask?.cancel()
        healthTask = nil
        pollTask?.cancel()
        pollTask = nil
        globalSSE.stop()
        threadSSE.stop()
        streamsStarted = false
        for request in pendingApprovals { CloudexAppDelegate.notifications.removeApproval(request.id) }
        pendingApprovals = []
        pendingInputs = []
        systemMessages = []
        presentedInput = nil
        sendingRequestID = nil
        isOpeningThread = false
        isServerReachable = false
        networkWasUnavailable = false
        isCreatingNew = false
        conversationLoadState = .idle
        searchReturnDetail = nil
        lastCachedConversation = nil
        cachedOlderTurns = []
        expandedProcessIDs = []
        pendingMessageJump = nil
        threadNavigationRequest = nil
        selectedThreadID = nil
        selectedProjectCWD = nil
        detail = nil
        pendingOutgoing = nil
        localError = nil
        clearLiveMessages()
        liveRunning = false
        attachedFiles = []
        projects = []
        clearModelCatalog()
        status = cloudexLocalized("未连接")
    }

    // The standalone iPhone build has no shared container or embedded extensions.
    #if CLOUDEX_STANDALONE
    private static let includesExtensions = false
    #else
    private static let includesExtensions = true
    #endif

    private func selectProfile(_ profile: ServerProfile?) {
        resetProfileSession()
        bindProfile(profile)
        resetConversationControls()
        if Self.includesExtensions && !isReadOnlyViewer && !Self.usingLocalFixtures {
            widgetLinks.clear()
            UserDefaults(suiteName: CloudexShared.groupID)?.removeObject(forKey: "currentTask")
            WidgetCenter.shared.reloadTimelines(ofKind: "CloudexCurrentTask")
        }
    }

    private func startProfileConnection() async {
        guard activeServerProfile != nil else { return }
        #if DEBUG
        if Self.usingLocalFixtures {
            guard ProcessInfo.processInfo.arguments.contains("--ui-live-history"),
                  serverURL == "http://127.0.0.1:18089", authToken.isEmpty else { return }
        }
        #endif
        streamsStarted = true
        startHealthMonitor()
        connectGlobalStream()
        async let cached: Void = restoreProjectsIfNeeded()
        await refresh()
        await cached
    }

    @discardableResult
    func saveServerProfile(
        id: String?, name: String, lanURL: String, tailscaleURL: String,
        connectionMode: ConnectionMode, token: String
    ) async -> Bool {
        guard await loadProfilesIfNeeded(), !savingProfiles, !isReadOnlyViewer else { return false }
        let lan = normalizedURL(lanURL)
        let vpn = normalizedURL(tailscaleURL)
        let addresses = [lan, vpn].filter { !$0.isEmpty }
        guard !addresses.isEmpty, connectionMode != .lan || !lan.isEmpty, connectionMode != .tailscale || !vpn.isEmpty,
              addresses.allSatisfy({ (try? APIClient(serverURL: $0, token: "").makeURL(path: "/api/health")) != nil }) else {
            profileStorageError = cloudexLocalized("服务器地址无效")
            return false
        }
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var profiles = serverProfiles
        let index = profiles.firstIndex { profile in
            if let id { return profile.id == id }
            return profile.token == token && addresses.contains(profile.preferredURL)
        }
        guard id == nil || index != nil else { return false }
        let old = index.map { profiles[$0] }
        // A new endpoint or account must not inherit another machine's cache,
        // local outbox or composer. Keep its previous draft in the original scope.
        let sameHost = old?.matchesHost(addresses: addresses, token: token) == true
        let fallback = old?.name ?? URL(string: addresses[0])?.host ?? "Cloudex"
        let profile = ServerProfile(id: old.flatMap { sameHost ? $0.id : nil } ?? UUID().uuidString,
            name: displayName.isEmpty ? fallback : displayName,
            lanURL: id == nil && sameHost && lan.isEmpty ? old?.lanURL ?? "" : lan,
            tailscaleURL: id == nil && sameHost && vpn.isEmpty ? old?.tailscaleURL ?? "" : vpn,
            token: token, connectionMode: connectionMode)
        if let index { profiles.remove(at: index) }
        profiles.insert(profile, at: 0)
        guard await persistProfiles(profiles) else { return false }
        if selectedServerProfileID != profile.id {
            selectProfile(profile)
        } else if serverURL == profile.activeURL && lanServerURL == profile.lanURL
                    && tailscaleServerURL == profile.tailscaleURL && connectionMode == profile.connectionMode {
            if isConnected { return true }
        } else {
            // A route preference changed for the same host. Preserve its draft, queue and selection.
            // Outstanding work still belongs to this account and conversation.
            bindProfile(profile)
            globalSSE.stop()
            threadSSE.stop()
            if let selectedThreadID { connectThreadStream(threadID: selectedThreadID) }
        }
        startSelectedProfileInBackground()
        return true
    }

    private func startSelectedProfileInBackground() {
        let generation = connectionGeneration
        Task { [weak self] in
            guard let self, self.connectionGeneration == generation else { return }
            await self.startProfileConnection()
        }
    }

    func switchToServerProfile(_ profile: ServerProfile) async {
        guard !isReadOnlyViewer, !savingProfiles,
              let current = serverProfiles.first(where: { $0.id == profile.id }),
              current.token == profile.token, current.lanURL == profile.lanURL,
              current.tailscaleURL == profile.tailscaleURL else { return }
        if selectedServerProfileID == current.id {
            await reconnect()
            return
        }
        selectProfile(current)
        await startProfileConnection()
    }

    private var shareFolder: URL? {
        #if DEBUG
        if Self.usingLocalFixtures { return fixtureInboxURL }
        #endif
        return Self.includesExtensions ? CloudexShared.inboxURL : nil
    }

    func loadSharedInbox() {
        guard !isReadOnlyViewer, let folder = shareFolder else { return }
        inboxRevision += 1
        let revision = inboxRevision
        Task { [weak self] in
            let items = await Task.detached(priority: .userInitiated) { CloudexShared.pendingItems(in: folder) }.value
            guard let self, revision == self.inboxRevision, items != self.pendingShares else { return }
            self.pendingShares = items
        }
    }

    struct SharedPhoto {
        let itemID: String
        let data: Data
        let preview: CGImage
    }

    func previewSharedPhoto(_ item: SharedItem) async -> SharedPhoto? {
        guard pendingShares.contains(item), let folder = shareFolder else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard let data = CloudexShared.imageData(for: item, in: folder),
                  let preview = CloudexPhoto.preview(data) else { return nil }
            return SharedPhoto(itemID: item.id, data: data, preview: preview)
        }.value
    }

    func discardShare(_ item: SharedItem) async -> Bool {
        guard !isReadOnlyViewer, pendingShares.contains(item), let folder = shareFolder else { return false }
        let removed = await Task.detached(priority: .userInitiated) { CloudexShared.remove(item, from: folder) }.value
        guard removed else { return false }
        inboxRevision += 1
        pendingShares.removeAll { $0 == item }
        loadSharedInbox()
        return true
    }

    func acceptSharedItem(_ item: SharedItem, photo: SharedPhoto?, thread: CloudexThread, project: CloudexProject,
                          profile: ServerProfile) async -> Bool {
        guard item.imageName == nil ? photo == nil : photo?.itemID == item.id else { return false }
        guard !isReadOnlyViewer, pendingShares.contains(item), !thread.isSubagent,
              thread.canAcceptDirectInput != false, project.threads.contains(where: { $0.id == thread.id }),
              serverProfiles.contains(where: { $0.id == profile.id && $0.token == profile.token
                  && $0.lanURL == profile.lanURL && $0.tailscaleURL == profile.tailscaleURL }) else { return false }
        if selectedServerProfileID != profile.id { await switchToServerProfile(profile) }
        guard selectedServerProfileID == profile.id, !Task.isCancelled,
              let target = projects.first(where: { $0.id == project.id && $0.cwd == project.cwd })?.threads.first(where: { $0.id == thread.id }),
              target.agentProvider == thread.agentProvider, !target.isSubagent, target.canAcceptDirectInput != false else { return false }
        let generation = connectionGeneration
        let expectedOpen = threadOpenGeneration + 1
        func stillTargeted() -> Bool {
            !Task.isCancelled && connectionGeneration == generation && selectedServerProfileID == profile.id
                && selectedThreadID == thread.id && threadOpenGeneration == expectedOpen && !isReadOnlyConversation
        }
        // From here even an upload failure leaves the editor bound to the target.
        clearMessageJumpRequest()
        threadNavigationRequest = ThreadNavigationRequest(threadID: target.id, showLatest: true)
        await openThread(target, projectCWD: project.isNoProjectLike ? nil : project.cwd)
        guard stillTargeted(), conversationLoadState == .ready, detail?.thread.id == target.id else { return false }
        // Upload exactly the file the user saw, even if the inbox changed meanwhile.
        if let photo {
            guard await attachPhoneImage(photo.data), stillTargeted() else { return false }
        }
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { draft += (draft.isEmpty ? "" : "\n\n") + text }
        if !(await discardShare(item)), stillTargeted() {
            status = cloudexLocalized("已加入草稿，但未能移除待分享内容。")
        }
        return true
    }

    @discardableResult
    func deleteServerProfile(_ profile: ServerProfile) async -> Bool {
        guard !isReadOnlyViewer, serverProfiles.contains(profile) else { return false }
        let remaining = serverProfiles.filter { $0.id != profile.id }
        guard await persistProfiles(remaining) else { return false }
        if selectedServerProfileID == profile.id {
            selectProfile(remaining.first)
            if !remaining.isEmpty { startSelectedProfileInBackground() }
            else { status = cloudexLocalized("服务器已移除") }
        }
        return true
    }

    func refresh(synchronizeConversation: Bool = true) async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-cache-regression") { return }
        #endif
        let generation = connectionGeneration
        let projectRevision = projectEventRevision
        guard !serverURL.isEmpty, refreshGeneration != generation else { return }
        refreshGeneration = generation
        isRefreshing = true
        defer {
            if refreshGeneration == generation { refreshGeneration = nil; isRefreshing = false }
        }
        do {
            let (available, response): (APIClient, ProjectsResponse) = try await APIClient.getFirstAvailable(
                "/api/projects", servers: connectionCandidates, token: authToken)
            guard !Task.isCancelled, generation == connectionGeneration else { return }
            guard connectionCandidates.contains(available.serverURL) else { return }
            let recovered = markServerReachable(available.serverURL)
            // A newer SSE snapshot can arrive while this request is in flight.
            if projectRevision == projectEventRevision {
                guard acceptDirectoryScope(response.directoryScope) else { return }
                applyProjects(response.data)
            }
            readStates.invalidate()
            status = cloudexLocalized("已连接 · %@ · %@", activeConnectionTitle,
                                      Date().formatted(date: .omitted, time: .standard))
            Task { [weak self] in await self?.refreshPendingRequests(using: available, generation: generation) }
            if synchronizeConversation, let selectedThreadID, recovered || selectedThreadNeedsRefresh {
                await loadThread(selectedThreadID, force: true)
            }
        } catch {
            guard !Task.isCancelled, generation == connectionGeneration, projectRevision == projectEventRevision else { return }
            networkWasUnavailable = true
            isServerReachable = false
            status = cloudexLocalized("连接失败：%@", error.localizedDescription)
        }
    }

    func reconnect() async {
        if !profilesLoaded {
            guard await loadProfilesIfNeeded() else { return }
            loadSharedInbox()
            await startProfileConnection()
            return
        }
        guard !serverURL.isEmpty else { return }
        networkWasUnavailable = false
        streamsStarted = true
        connectGlobalStream()
        if let selectedThreadID { connectThreadStream(threadID: selectedThreadID) }
        async let metadata: Void = refresh(synchronizeConversation: false)
        if let selectedThreadID { await loadThread(selectedThreadID, force: true) }
        await metadata
    }

    func loadModelsIfNeeded(force: Bool = false) async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-fixture") || ProcessInfo.processInfo.arguments.contains("--ui-cache-regression") { return }
        #endif
        if modelsLoading || serverURL.isEmpty { return }
        if modelsLoaded && !force { return }
        let generation = connectionGeneration
        modelsLoadingGeneration = generation
        defer { if modelsLoadingGeneration == generation { modelsLoadingGeneration = nil } }
        do {
            let response: ModelsResponse = try await routedGet("/api/models")
            guard generation == connectionGeneration, !Task.isCancelled else { return }
            let visibleModels = response.data.filter { $0.hidden != true }
            if models != visibleModels { models = visibleModels }
            modelsLoaded = true
            applyConversationModel(selectedThread)
        } catch {
            guard generation == connectionGeneration, !Task.isCancelled else { return }
            status = cloudexLocalized("读取模型列表失败：%@", error.localizedDescription)
        }
    }

    // One immutable set of routes and credentials per request. A late response
    // from a previous profile must never change the new profile's write URL.
    private func routedGet<T: Decodable & Sendable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        try Task.checkCancellation()
        let generation = connectionGeneration
        let (remote, result): (APIClient, T) = try await APIClient.getFirstAvailable(
            path, servers: connectionCandidates, token: authToken, directoryScope: directoryScope,
            queryItems: query, session: readSession)
        try Task.checkCancellation()
        guard generation == connectionGeneration else { throw CancellationError() }
        activateConnection(remote.serverURL)
        return result
    }

    private func startHealthMonitor() {
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            // Learn the host's actions immediately without blocking the first history page.
            await self?.refreshServerReachability(initial: true)
            while !Task.isCancelled {
                // The initial refresh already loads projects and requests.
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { return }
                guard self.isForeground else { continue }
                if UIApplication.shared.applicationState == .active, self.threadSSE.isOpen,
                   let lease = self.threadLease, lease.threadID == self.selectedThreadID {
                    let client = self.client
                    Task { await lease.renew(using: client) }
                }
                await self.refreshServerReachability()
            }
        }
    }

    func serverOverview(for id: String) -> ServerOverview? {
        guard id == selectedServerProfileID else { return serverOverviews[id] }
        if !isConnected && isRefreshing { return nil }
        return ServerOverview(id: id, isOnline: isConnected, work: currentWork, projects: projects)
    }

    // Only the overview and the share destination picker need other hosts.
    // Their SwiftUI task owns the reads and cancels them when dismissed.
    func monitorOtherHosts() async {
        guard !isReadOnlyViewer, serverProfiles.contains(where: { $0.id != selectedServerProfileID }) else { return }
        while !Task.isCancelled {
            await refreshOtherHosts()
            try? await Task.sleep(for: .seconds(15))
        }
    }

    func refreshServerOverviews() async {
        async let others: Void = refreshOtherHosts()
        await refresh(synchronizeConversation: false)
        await others
    }

    private func refreshOtherHosts() async {
        overviewGeneration += 1
        let generation = overviewGeneration
        let session = readSession
        await withTaskGroup(of: ServerOverview.self) { group in
            for profile in serverProfiles where profile.id != selectedServerProfileID {
                group.addTask { await Self.fetchServerOverview(profile, session: session) }
            }
            // A sleeping laptop must not delay other hosts' results.
            for await result in group {
                guard !Task.isCancelled, generation == overviewGeneration else { group.cancelAll(); return }
                if serverOverviews[result.id] != result { serverOverviews[result.id] = result }
            }
        }
    }

    private static func fetchServerOverview(_ profile: ServerProfile, session: URLSession) async -> ServerOverview {
        let candidates: [String]
        switch profile.connectionMode {
        case .automatic: candidates = [profile.lanURL, profile.tailscaleURL]
        case .lan: candidates = [profile.lanURL]
        case .tailscale: candidates = [profile.tailscaleURL]
        }
        let offline = ServerOverview(id: profile.id, isOnline: false,
                                     work: CurrentWork(projects: [], requests: [], selected: nil), projects: [])
        let servers = candidates.map { $0.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")) }.filter { !$0.isEmpty }
        do {
            let (remote, projects): (APIClient, ProjectsResponse) = try await APIClient.getFirstAvailable(
                "/api/projects", servers: servers, token: profile.token, session: session)
            let api = remote.scoped(to: projects.directoryScope)
            async let approvals: ApprovalsResponse? = try? api.get("/api/approvals", timeout: 3)
            async let inputs: InputsResponse? = try? api.get("/api/inputs", timeout: 3)
            let projectData = projects.data
            let reviewIDs = await approvals?.data.compactMap(\.threadId) ?? []
            let inputIDs = await inputs?.data.compactMap(\.waitingThreadID) ?? []
            let requests = Set(reviewIDs + inputIDs)
            return ServerOverview(id: profile.id, isOnline: true,
                work: CurrentWork(projects: projectData, requests: requests, selected: nil), projects: projectData)
        } catch { return offline }
    }

    private func refreshServerReachability(initial: Bool = false) async {
        let generation = connectionGeneration
        let start = ContinuousClock.now
        do {
            let (available, health): (APIClient, HealthResponse) = try await APIClient.getFirstAvailable(
                "/api/health", servers: connectionCandidates, token: authToken, timeout: 3, session: readSession)
            guard !Task.isCancelled, isForeground, generation == connectionGeneration,
                  connectionCandidates.contains(available.serverURL) else { return }
            guard health.ok else { throw APIClientError.invalidResponse }
            syncDiagnostics.record(health, startedAt: start)
            updateHostProviders(health)
            updateThreadCapabilities(health)
            if initial { return }
            if markServerReachable(available.serverURL) {
                async let metadata: Void = refresh(synchronizeConversation: false)
                if let selectedThreadID { await loadThread(selectedThreadID, force: true) }
                await metadata
            } else if !health.hasNoPendingRequests || !pendingInputs.isEmpty || !pendingApprovals.isEmpty {
                await refreshPendingRequests(using: available, generation: generation)
            }
        } catch {
            guard !Task.isCancelled, isForeground, generation == connectionGeneration else { return }
            syncDiagnostics.record(nil, startedAt: start)
            guard !initial else { return }
            networkWasUnavailable = true
            if isServerReachable { isServerReachable = false }
        }
    }

    private func markServerReachable(_ address: String) -> Bool {
        let recovered = networkWasUnavailable
        networkWasUnavailable = false
        if !isServerReachable { isServerReachable = true }
        if normalizedURL(serverURL) != address {
            activateConnection(address)
        } else if recovered, isForeground, streamsStarted {
            globalSSE.networkRecovered()
            threadSSE.networkRecovered()
        }
        return recovered
    }

    private func activateConnection(_ address: String) {
        guard normalizedURL(serverURL) != address, connectionCandidates.contains(address) else { return }
        serverURL = address
        if streamsStarted {
            connectGlobalStream()
            if let selectedThreadID { connectThreadStream(threadID: selectedThreadID) }
        }
    }

    private func refreshPendingRequests(using route: APIClient, generation: Int) async {
        guard !isReadOnlyViewer, generation == connectionGeneration, route.serverURL == serverURL,
              pendingRequestsGeneration != generation else { return }
        pendingRequestsGeneration = generation
        defer { if pendingRequestsGeneration == generation { pendingRequestsGeneration = nil } }
        let approvalRevision = approvalEventRevision
        let inputRevision = inputEventRevision
        let scope = directoryScope
        let api = route.scoped(to: scope)
        async let approvals: ApprovalsResponse? = try? api.get("/api/approvals", timeout: 3)
        async let inputs: InputsResponse? = try? api.get("/api/inputs", timeout: 3)
        if let response = await approvals, generation == connectionGeneration, scope == directoryScope,
           api.serverURL == serverURL, approvalRevision == approvalEventRevision,
           pendingApprovals != response.data {
            // A status read that started before this newer snapshot must not replace it.
            approvalEventRevision += 1
            pendingApprovals = response.data
        }
        if let response = await inputs, generation == connectionGeneration, scope == directoryScope,
           api.serverURL == serverURL, inputRevision == inputEventRevision,
           pendingInputs != response.data {
            inputEventRevision += 1
            pendingInputs = response.data
            if let presentedInput, !response.data.contains(presentedInput) { self.presentedInput = nil }
        }
    }

    private var connectionCandidates: [String] {
        let values: [String]
        switch connectionMode {
        case .automatic: values = [serverURL, lanServerURL, tailscaleServerURL]
        case .lan: values = [lanServerURL]
        case .tailscale: values = [tailscaleServerURL]
        }
        var seen = Set<String>()
        return values.map(normalizedURL).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func normalizedURL(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    func selectProject(_ cwd: String?) {
        selectedProjectCWD = cwd
    }

    func openThread(_ thread: CloudexThread, projectCWD: String?, initialDetail: ThreadDetail? = nil,
                    pendingMessage: ChatMessage? = nil) async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-fixture") {
            await loadUIFixture(thread: thread)
            if let initialDetail {
                detail = initialDetail
                pendingOutgoing = pendingMessage
                liveRunning = pendingMessage != nil
                threadNavigationRequest = ThreadNavigationRequest(threadID: thread.id)
                startUIEditedReply(threadID: thread.id)
            }
            return
        }
        #endif
        checkpointConversation()
        searchReturnDetail = nil
        cancelDetailRead()
        cachedOlderTurns = []
        sendingRequestID = nil
        lastCachedConversation = nil
        expandedProcessIDs = []
        conversationLoadState = .loading
        detailLoadGeneration += 1
        threadSSE.stop()
        pollTask?.cancel()
        threadOpenGeneration += 1
        let openGeneration = threadOpenGeneration
        let connection = connectionGeneration
        isOpeningThread = true
        defer {
            if threadOpenGeneration == openGeneration {
                isOpeningThread = false
            }
        }
        selectedProjectCWD = projectCWD
        let switchingThread = selectedThreadID != thread.id
        selectedThreadID = thread.id
        pendingOutgoing = pendingMessage
        presentedInput = pendingInputs.first {
            $0.blocksTask && $0.threadId == thread.id && !isReadOnlyViewer && !thread.isSubagent
        }
        selectedAgentProvider = thread.agentProvider
        if !isReadOnlyViewer { UserDefaults.standard.set(selectedAgentProvider.rawValue, forKey: "cloudex.agentProvider") }
        isCreatingNew = false
        clearLiveMessages()
        localError = nil
        if thread.isSubagent || thread.canAcceptDirectInput == false { selectDraft(profileID: nil, target: nil) }
        else { openConversationDraft(thread.id) }
        detail = initialDetail ?? ThreadDetail(thread: thread, turns: [])
        applyConversationModel(detail?.thread, reset: switchingThread)
        if !isReadOnlyViewer && !modelsLoaded {
            Task { [weak self] in await self?.loadModelsIfNeeded() }
        }
        liveRunning = pendingMessage != nil || thread.isActive
        let cache = conversationCache
        let profileID = selectedServerProfileID ?? "default"
        let scope = directoryScope
        let history = historyGeneration
        let openingEventRevision = threadEventRevision
        initialCacheLoadGeneration = openGeneration
        var acceptedNetwork = false
        var acceptedCache = initialDetail != nil
        var subscribed = false
        func startUpdates() {
            guard !subscribed, isForeground, connectionGeneration == connection,
                  selectedThreadID == thread.id, threadOpenGeneration == openGeneration else { return }
            subscribed = true
            connectThreadStream(threadID: thread.id)
            if active { startPolling(threadID: thread.id) }
        }
        if initialDetail != nil {
            conversationLoadState = .syncing
            isOpeningThread = false
            threadNavigationRequest = ThreadNavigationRequest(threadID: thread.id)
            startUpdates()
        }
        let cacheTask = Task { @MainActor in
            defer {
                if initialCacheLoadGeneration == openGeneration {
                    initialCacheLoadGeneration = nil
                    checkpointConversation()
                }
            }
            // A newly forked conversation already has a precise local prefix.
            if initialDetail != nil { return }
            #if DEBUG
            if uiCacheReadDelay != .zero { try? await Task.sleep(for: uiCacheReadDelay) }
            #endif
            let snapshot = await Task.detached(priority: .userInitiated) {
                cache.loadThread(threadID: thread.id, profileID: profileID, scope: scope)
            }.value
            guard scope == directoryScope, selectedThreadID == thread.id, threadOpenGeneration == openGeneration,
                  connectionGeneration == connection, historyGeneration == history else { return }
            guard let snapshot else { startUpdates(); return }
            if acceptedNetwork {
                mergeLateConversation(snapshot, unchangedSinceOpen: threadEventRevision == openingEventRevision)
                return
            }
            acceptedCache = true
            restoreConversation(snapshot)
            startUpdates()
            applyConversationModel(snapshot.detail.thread)
            await renderPreparationTask?.value
            guard selectedThreadID == thread.id, threadOpenGeneration == openGeneration else { return }
            if !acceptedNetwork { conversationLoadState = .syncing }
            isOpeningThread = false
        }
        let networkTask = Task { @MainActor in
            guard selectedThreadID == thread.id, threadOpenGeneration == openGeneration,
                  connectionGeneration == connection, historyGeneration == history else { return }
            let requestID = UUID()
            let eventRevision = threadEventRevision
            detailRequestInFlight = requestID
            let read = Task { try await latestThreadPage(thread.id) }
            detailPageTask = read
            defer { finishDetailRead(requestID, threadID: thread.id) }
            guard let page = try? await read.value, !Task.isCancelled,
                  selectedThreadID == thread.id, threadOpenGeneration == openGeneration,
                  connectionGeneration == connection, historyGeneration == history else { return }
            acceptedNetwork = true
            acceptThreadPage(page, threadID: thread.id, updateExecutionState: threadEventRevision == eventRevision)
            startUpdates()
            await renderPreparationTask?.value
            guard selectedThreadID == thread.id, threadOpenGeneration == openGeneration else { return }
            conversationLoadState = .ready
            isOpeningThread = false
        }
        await cacheTask.value
        await networkTask.value
        guard selectedThreadID == thread.id, threadOpenGeneration == openGeneration,
              connectionGeneration == connection, historyGeneration == history else { return }
        conversationLoadState = acceptedNetwork || acceptedCache ? .ready : .failed(cloudexLocalized("读取会话失败，请检查连接后重试"))
        startUpdates()
        if active && isForeground {
            startPolling(threadID: thread.id)
        } else {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private func clearModelCatalog() {
        if !models.isEmpty { models = [] }
        modelsLoaded = false
        applyConversationModel(nil, reset: true)
    }

    private func applyConversationModel(_ thread: CloudexThread?, reset: Bool = false) {
        if reset {
            conversationModel = ("", nil, 0)
            modelSelectionIsManual = false
            if !selectedServiceTierID.isEmpty { selectedServiceTierID = "" }
        }
        // Older caches and partial history pages may omit the index's model or effort.
        if let thread, (thread.updatedAt ?? 0) >= conversationModel.updatedAt {
            if let id = thread.model?.trimmingCharacters(in: .whitespacesAndNewlines),
               !id.isEmpty, id != conversationModel.id {
                conversationModel = (id, nil, 0)
            }
            if let effort = thread.reasoningEffort, !effort.isEmpty { conversationModel.effort = effort }
            conversationModel.updatedAt = thread.updatedAt ?? 0
        }
        if modelSelectionIsManual, let selectedModel {
            setModel(selectedModel, effort: selectedEffortID)
            return
        }
        modelSelectionIsManual = false
        let choices = modelsForSelectedProvider
        let id = conversationModel.id
        let recorded = choices.first { $0.identifier == id || $0.model == id }
        let model = recorded ?? choices.first { $0.isDefault == true } ?? choices.first
        setModel(model, effort: recorded != nil || id.isEmpty ? conversationModel.effort : nil)
    }

    func startNewChat(projectCWD: String? = nil, clearProject: Bool = false) {
        checkpointConversation()
        searchReturnDetail = nil
        cancelDetailRead()
        initialCacheLoadGeneration = nil
        sendingRequestID = nil
        cachedOlderTurns = []
        lastCachedConversation = nil
        expandedProcessIDs = []
        conversationLoadState = .idle
        // Invalidate any in-flight history/model load before switching to the
        // empty composer. Otherwise the old task can keep the new page in its
        // opening state or restore the previous conversation after navigation.
        threadOpenGeneration += 1
        detailLoadGeneration += 1
        isOpeningThread = false
        selectedProjectCWD = clearProject ? nil : (projectCWD ?? selectedProjectCWD)
        selectedThreadID = nil
        applyConversationModel(nil, reset: true)
        pendingOutgoing = nil
        detail = nil
        openConversationDraft(nil)
        clearLiveMessages()
        liveRunning = false
        localError = nil
        isCreatingNew = true
        threadSSE.stop()
        pollTask?.cancel()
    }

    func loadThread(_ threadID: String, force: Bool = false) async {
        guard selectedThreadID == threadID else { return }
        guard detailRequestInFlight == nil else {
            if force { detailRefreshPending = true }
            return
        }
        if liveRunning && !force { return }
        detailLoadGeneration += 1
        let generation = detailLoadGeneration
        let connection = connectionGeneration
        let eventRevision = threadEventRevision
        let requestID = UUID()
        detailRequestInFlight = requestID
        let read = Task { try await latestThreadPage(threadID) }
        detailPageTask = read
        defer { finishDetailRead(requestID, threadID: threadID) }
        do {
            let result = try await read.value
            // Multiple signals can share this read. Cancelling a retry timer
            // must not discard the page that also consumed a history notice.
            guard !read.isCancelled, detailRequestInFlight == requestID, selectedThreadID == threadID, generation == detailLoadGeneration,
                  connection == connectionGeneration else { return }
            let wasActive = active
            acceptThreadPage(result, threadID: threadID, updateExecutionState: threadEventRevision == eventRevision)
            if active, isForeground, !wasActive || pollTask == nil {
                startPolling(threadID: threadID)
            } else if !active {
                pollTask?.cancel()
                pollTask = nil
            }
            conversationLoadState = .ready
            if let error = result.turns.last(where: { $0.error != nil })?.error {
                status = cloudexLocalized("任务失败：%@", error.displayText)
            }
        } catch {
            guard !Task.isCancelled, detailRequestInFlight == requestID, selectedThreadID == threadID, generation == detailLoadGeneration,
                  connection == connectionGeneration else { return }
            status = cloudexLocalized("读取会话失败：%@", error.localizedDescription)
            if detail?.turns.isEmpty != false { conversationLoadState = .failed(status) }
        }
    }

    private func cancelDetailRead() {
        cancelOlderTurnsRead()
        lastWirePage = nil
        detailPageTask?.cancel()
        detailPageTask = nil
        detailRequestInFlight = nil
        detailRefreshPending = false
        eventReloadTask?.cancel()
        eventReloadTask = nil
        nextEventRead = nil
        pendingHistoryNotice = nil
        terminalReloadTask?.cancel()
        terminalReloadTask = nil
    }

    private func finishDetailRead(_ requestID: UUID, threadID: String) {
        guard detailRequestInFlight == requestID else { return }
        detailRequestInFlight = nil
        detailPageTask = nil
        if detailRefreshPending {
            detailRefreshPending = false
            let connection = connectionGeneration
            let openGeneration = threadOpenGeneration
            Task { [weak self] in
                guard let self, self.connectionGeneration == connection,
                      self.threadOpenGeneration == openGeneration else { return }
                await self.loadThread(threadID, force: true)
            }
        } else {
            scheduleHistoryRead(threadID)
        }
    }

    private func wasRemoved(_ id: String, in turnID: String?, imageArtifact: Bool = false) -> Bool {
        guard !removedTurnsByItem.isEmpty else { return false }
        func matches(_ key: String) -> Bool {
            guard let turns = removedTurnsByItem[key] else { return false }
            return turnID == nil || turns.contains(nil) || turns.contains(turnID)
        }
        return matches(id) || (imageArtifact && id.hasSuffix("-images") && matches(String(id.dropLast("-images".count))))
    }

    private func stripRemovedItems(_ turn: inout CloudexTurn) {
        let turnID = turn.id
        func blocked(_ item: TurnItem) -> Bool {
            guard let id = item.id else { return false }
            return wasRemoved(id, in: turnID, imageArtifact: item.type == "imageArtifact")
        }
        if turn.items?.contains(where: blocked) == true { turn.items?.removeAll(where: blocked) }
    }

    private func filteringRemovedItems(_ input: ThreadDetail) -> ThreadDetail {
        guard !removedTurnsByItem.isEmpty else { return input }
        var page = input
        for index in page.turns.indices { stripRemovedItems(&page.turns[index]) }
        return page
    }

    // A changed history prefix revokes old overlays even when the newest page
    // omits their turns. A newly streamed turn may still have no disk record.
    private func discardClosedOverlays(replacingWith page: ThreadDetail) {
        guard !liveMessages.isEmpty || !replayedMessageText.isEmpty || !summaryPartIndices.isEmpty else { return }
        let previous = directoryHistory
        var closed = Set(previous.filter { $0.status != nil && !isTurnInProgress($0) }.map(\.id))
        if let running = activeTurnNotificationKeys[page.thread.id] { closed.remove(running) }
        for turn in page.turns where isTurnInProgress(turn) { closed.remove(turn.id) }
        guard !closed.isEmpty else { return }
        liveMessages.removeAll { message in
            guard let turnID = resolvedTurn(for: message, in: previous) else { return false }
            return closed.contains(turnID)
        }
        replayedMessageText = replayedMessageText.filter { key, _ in key.turnID.map { !closed.contains($0) } ?? false }
        summaryPartIndices = summaryPartIndices.filter { key, _ in key.turnID.map { !closed.contains($0) } ?? false }
    }

    private func acceptThreadPage(_ input: ThreadDetail, threadID: String, updateExecutionState: Bool = true) {
        guard input.thread.id == threadID else { return }
        let result = filteringRemovedItems(input)
        var replacedPrefix = false
        if let current = searchReturnDetail ?? detail, current.thread.id == threadID,
           current.thread.inheritedRevision != result.thread.inheritedRevision, !current.turns.isEmpty {
            // Removals can affect rows outside the last 12 turns, including a search window.
            discardClosedOverlays(replacingWith: result)
            historyGeneration += 1
            searchHistoryChanged.send(threadID)
            cancelOlderTurnsRead()
            cachedOlderTurns = []
            searchReturnDetail = nil
            pendingMessageJump = nil
            expandedProcessIDs = []
            conversationCache.invalidateThread(threadID: threadID, profileID: selectedServerProfileID ?? "default")
            lastCachedConversation = nil
            replacedPrefix = true
        }
        if let retained = searchReturnDetail {
            let updated = mergingLatestPage(result, into: retained)
            searchReturnDetail = updated
            removePersistedLiveMessages(from: updated, authoritative: updateExecutionState
                && result.thread.syncRevision?.isEmpty == false && result.thread.syncRevision != retained.thread.syncRevision,
                superseding: retained)
            if updateExecutionState { reconcileExecution(with: updated, threadID: threadID) }
            checkpointConversation()
            return
        }
        var updated = replacedPrefix ? result : mergingLatestPage(result, into: detail)
        let revisionChanged = result.thread.syncRevision?.isEmpty == false && result.thread.syncRevision != detail?.thread.syncRevision
        if result.hasMoreBefore == false && updated.hasMoreBefore == false { cachedOlderTurns = [] }
        if result.hasMoreBefore == true, let current = detail, !current.turns.isEmpty,
           revisionChanged || (result.thread.updatedAt ?? 0) > (current.thread.updatedAt ?? 0),
           let first = result.turns.first, !current.turns.contains(where: { $0.id == first.id }) {
            cachedOlderTurns = []
        }
        let visibleIDs = Set(updated.turns.map(\.id))
        cachedOlderTurns.removeAll { visibleIDs.contains($0.id) }
        // The cursor belongs to the oldest retained turn, including the
        // unrendered prefix. The latest page may start in the middle of it.
        if !cachedOlderTurns.isEmpty, let current = detail,
           current.turns.first?.id == updated.turns.first?.id, result.hasMoreBefore == true {
            updated.hasMoreBefore = current.hasMoreBefore
            updated.nextBefore = current.nextBefore
        }
        removePersistedLiveMessages(from: updated, authoritative: updateExecutionState && revisionChanged,
            superseding: detail)
        if updated.thread.model != selectedThread?.model || updated.thread.reasoningEffort != selectedThread?.reasoningEffort {
            applyConversationModel(updated.thread)
        }
        if olderTurnsPageTask != nil, updated.nextBefore != detail?.nextBefore || updated.hasMoreBefore != true {
            cancelOlderTurnsRead()
        }
        if detail != updated { detail = updated }
        if updateExecutionState { reconcileExecution(with: updated, threadID: threadID) }
        checkpointConversation()
    }

    var hasMoreHistory: Bool { !cachedOlderTurns.isEmpty || detail?.hasMoreBefore == true }

    private var lastWirePage: MobileHistoryPage?

    private var pageQuery: [URLQueryItem] {
        var query = [URLQueryItem(name: "limit", value: "12"), URLQueryItem(name: "view", value: "compact")]
        if chatDetails.tools { query.append(URLQueryItem(name: "includeChanges", value: "1")) }
        return query
    }

    private func latestThreadPage(_ threadID: String) async throws -> ThreadDetail {
        try Task.checkCancellation()
        guard selectedThreadID == threadID else { throw CancellationError() }
        // This request covers all hints that arrived before it started.
        pendingHistoryNotice = nil
        #if DEBUG
        if readSession === URLSession.shared, ProcessInfo.processInfo.arguments.contains("--ui-cache-regression") {
            uiPageReads += 1
            guard let uiCachePage else { throw URLError(.notConnectedToInternet) }
            if uiPageDelay != .zero { try await Task.sleep(for: uiPageDelay) }
            return uiCachePage
        }
        #endif
        let generation = threadOpenGeneration
        let connection = connectionGeneration
        let base = lastWirePage?.detail.thread.id == threadID ? lastWirePage : nil
        var query = pageQuery + [URLQueryItem(name: "sync", value: "1")]
        if let token = base?.syncToken { query.append(URLQueryItem(name: "base", value: token)) }
        let response: MobileHistoryPage = try await routedGet(client.threadPath(threadID), query: query)
        try Task.checkCancellation()
        guard generation == threadOpenGeneration, connection == connectionGeneration else { throw CancellationError() }
        guard let page = response.restoring(from: base), page.detail.thread.id == threadID else {
            lastWirePage = nil
            let full: ThreadDetail = try await routedGet(client.threadPath(threadID), query: pageQuery)
            guard full.thread.id == threadID else { throw APIClientError.invalidResponse }
            return full
        }
        lastWirePage = page.syncToken == nil ? nil : page
        return page.detail
    }

    // A before cursor belongs to one page window, even when the thread stays open.
    private func cancelOlderTurnsRead() {
        guard isLoadingOlderTurns else { return }
        olderTurnsLoadGeneration += 1
        olderTurnsPageTask?.cancel()
        olderTurnsPageTask = nil
        isLoadingOlderTurns = false
    }

    func loadOlderTurns() async {
        guard !Task.isCancelled, !isLoadingOlderTurns, let threadID = selectedThreadID,
              let current = detail, current.thread.id == threadID, hasMoreHistory else { return }
        olderTurnsLoadGeneration += 1
        let generation = olderTurnsLoadGeneration
        let openGeneration = threadOpenGeneration
        isLoadingOlderTurns = true
        defer {
            if olderTurnsLoadGeneration == generation {
                olderTurnsPageTask = nil
                isLoadingOlderTurns = false
            }
        }
        if !cachedOlderTurns.isEmpty {
            let count = min(12, cachedOlderTurns.count)
            let older = Array(cachedOlderTurns.suffix(count))
            cachedOlderTurns.removeLast(count)
            detail = ThreadDetail(thread: current.thread, turns: older + current.turns,
                                  hasMoreBefore: current.hasMoreBefore, nextBefore: current.nextBefore)
            await renderPreparationTask?.value
            return
        }
        guard let before = current.nextBefore else { return }
        let read = Task { try await olderTurnsPage(threadID: threadID, before: before) }
        olderTurnsPageTask = read
        do {
            let page = try await withTaskCancellationHandler { try await read.value } onCancel: { read.cancel() }
            guard !Task.isCancelled, selectedThreadID == threadID, page.thread.id == threadID,
                  threadOpenGeneration == openGeneration,
                  olderTurnsLoadGeneration == generation,
                  let latest = detail, latest.nextBefore == before, latest.hasMoreBefore == true else { return }
            guard page.thread.inheritedRevision == latest.thread.inheritedRevision,
                  !page.turns.contains(where: { $0.id == before }) else {
                throw APIClientError.server(status: 409, message: "")
            }
            let result = filteringRemovedItems(page)
            let existingIDs = Set(latest.turns.map(\.id))
            let older = result.turns.filter { !existingIDs.contains($0.id) }
            let updated = ThreadDetail(
                thread: latest.thread,
                turns: older + latest.turns,
                hasMoreBefore: result.hasMoreBefore,
                nextBefore: result.nextBefore
            )
            detail = updated
            checkpointConversation()
            // Keep the loading boundary aligned with publication, not just the HTTP response.
            await renderPreparationTask?.value
        } catch {
            guard !Task.isCancelled, selectedThreadID == threadID, threadOpenGeneration == openGeneration,
                  olderTurnsLoadGeneration == generation, detail?.nextBefore == before else { return }
            if case APIClientError.server(409, _) = error {
                status = cloudexLocalized("对话记录已变动，请重新查看更早的消息")
                await loadThread(threadID, force: true)
            } else {
                status = cloudexLocalized("读取更早消息失败：%@", error.localizedDescription)
            }
        }
    }

    private func olderTurnsPage(threadID: String, before: String) async throws -> ThreadDetail {
        #if DEBUG
        if let uiBeforeRequests {
            return try await withCheckedThrowingContinuation { request in uiBeforeRequests.yield(request) }
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-pagination-fixture"), let current = detail {
            try await Task.sleep(for: .milliseconds(300))
            let items: [[String: Any]] = [["id": "ui-older-turn", "status": "completed", "items": [
                ["type": "agentMessage", "id": "ui-older-answer",
                 "text": String(repeating: "**更早的历史**，加载后保留原来阅读的位置。\n\n", count: 100)]
            ]]]
            let data = try JSONSerialization.data(withJSONObject: items)
            return ThreadDetail(thread: current.thread, turns: try JSONDecoder().decode([CloudexTurn].self, from: data),
                                hasMoreBefore: false, nextBefore: nil)
        }
        #endif
        return try await routedGet(client.threadPath(threadID), query: pageQuery + [URLQueryItem(name: "before", value: before)])
    }

    // The folded timeline can promote the last commentary to a summary.
    // Choose from the original items, then resolve the actual visible row ID.
    private func unreadRowID(in turn: CloudexTurn, visible: [ChatMessage]? = nil) -> String? {
        let items = turn.items ?? []
        let final = turn.finalAnswerIndex
        let running = isTurnInProgress(turn)
        var question: String?
        for (index, item) in items.enumerated() {
            let answer = item.type == "agentMessage" && item.phase != "commentary"
                && ((index == final && !running) || item.phase == "final_answer")
            guard answer || (question == nil && item.type == "userMessage"),
                  let row = timelineMessage(from: item, turnID: turn.id, fallbackIndex: index),
                  row.role == (answer ? .assistant : .user), !wasRemoved(row.id, in: turn.id) else { continue }
            let id: String
            if let visible {
                guard let match = visible.first(where: {
                    $0.sourceTurnID == turn.id && $0.itemID == row.id && $0.role == row.role && $0.phase != "commentary"
                }) else { continue }
                id = match.id
            } else { id = row.id }
            if answer { return id }
            question = id
        }
        return question
    }

    func displayedRowID(_ messageID: String?, turnID: String) -> String? {
        guard let messageID else {
            guard !isReadOnlyViewer, publishedRenderID == renderRequestID, let detail, detail.thread.id == selectedThreadID,
                  !detail.thread.isSubagent else { return nil }
            let visible = activityPreferences.visibleMessages(renderedMessages).filter { $0.sourceTurnID == turnID }
            let indexed = detail.turns.first { $0.id == turnID }.flatMap { unreadRowID(in: $0, visible: visible) }
            // A streamed final answer can precede even the first disk record for this turn.
            guard !isViewingSearchWindow, !liveMessages.isEmpty else { return indexed }
            for row in visible where row.role == .assistant {
                if row.id == indexed { return row.id }
                if row.phase == "final_answer", !row.text.isEmpty, !wasRemoved(row.itemID, in: turnID),
                   liveMessages.contains(where: { $0.sourceTurnID == turnID && $0.id == row.itemID && $0.phase == "final_answer" }) {
                    return row.id
                }
            }
            return indexed
        }
        guard !wasRemoved(messageID, in: turnID),
              let row = renderedMessages.first(where: { $0.itemID == messageID && $0.sourceTurnID == turnID }) else { return nil }
        // An older window can still be onscreen while Markdown is preparing.
        guard publishedRenderID == renderRequestID ||
                detail?.turns.first(where: { $0.id == turnID })?.directoryMessages.contains(where: { $0.id == messageID }) == true
        else { return nil }
        return row.id
    }

    private func isDisplayingMessage(_ messageID: String?, turnID: String) -> Bool {
        displayedRowID(messageID, turnID: turnID) != nil
    }

    func loadMessageFromIndex(messageID: String?, turnID: String) async -> Bool {
        if messageID == nil, isReadOnlyViewer || selectedThread?.isSubagent == true { return false }
        if isDisplayingMessage(messageID, turnID: turnID) { return true }
        guard let threadID = selectedThreadID else { return false }
        let generation = threadOpenGeneration
        let history = historyGeneration
        let request = pendingMessageJump
        func containsTarget(_ turn: CloudexTurn) -> Bool {
            guard turn.id == turnID else { return false }
            guard let messageID else { return unreadRowID(in: turn) != nil }
            return turn.directoryMessages.contains { $0.id == messageID }
        }
        if renderPreparationTask != nil, messageID == nil || detail?.turns.contains(where: containsTarget) == true {
            await renderPreparationTask?.value
            guard !Task.isCancelled, threadOpenGeneration == generation, historyGeneration == history,
                  pendingMessageJump == request else { return false }
            if isDisplayingMessage(messageID, turnID: turnID) { return true }
        }
        if let latest = searchReturnDetail, let index = latest.turns.firstIndex(where: containsTarget) {
            cancelOlderTurnsRead()
            searchReturnDetail = nil
            cachedOlderTurns = Array(latest.turns.prefix(index))
            detail = ThreadDetail(thread: latest.thread, turns: Array(latest.turns[index...]),
                hasMoreBefore: latest.hasMoreBefore, nextBefore: latest.nextBefore)
            await renderPreparationTask?.value
            return threadOpenGeneration == generation && historyGeneration == history
                && pendingMessageJump == request && isDisplayingMessage(messageID, turnID: turnID)
        }
        if let index = cachedOlderTurns.firstIndex(where: containsTarget), let current = detail {
            cancelOlderTurnsRead()
            let revealed = Array(cachedOlderTurns[index...])
            cachedOlderTurns.removeSubrange(index...)
            detail = ThreadDetail(thread: current.thread, turns: revealed + current.turns,
                hasMoreBefore: current.hasMoreBefore, nextBefore: current.nextBefore)
            await renderPreparationTask?.value
            return threadOpenGeneration == generation && historyGeneration == history
                && pendingMessageJump == request && isDisplayingMessage(messageID, turnID: turnID)
        }
        do {
            let response = try await aroundPage(threadID: threadID, turnID: turnID)
            guard !Task.isCancelled, selectedThreadID == threadID, threadOpenGeneration == generation, pendingMessageJump == request,
                  history == historyGeneration, response.thread.id == threadID else { return false }
            if let messageID, wasRemoved(messageID, in: turnID) { return false }
            if messageID == nil, response.thread.isSubagent { return false }
            let page = filteringRemovedItems(response)
            guard page.thread.inheritedRevision == (searchReturnDetail ?? detail)?.thread.inheritedRevision else {
                await loadThread(threadID, force: true)
                return false
            }
            guard page.turns.contains(where: containsTarget) else {
                status = cloudexLocalized("目标消息已不可用，请刷新后重试")
                return false
            }
            cancelOlderTurnsRead()
            if searchReturnDetail == nil, let current = detail {
                searchReturnDetail = ThreadDetail(thread: current.thread, turns: cachedOlderTurns + current.turns,
                    hasMoreBefore: current.hasMoreBefore, nextBefore: current.nextBefore)
            }
            cachedOlderTurns = []
            detail = page
            await renderPreparationTask?.value
            guard selectedThreadID == threadID, threadOpenGeneration == generation,
                  pendingMessageJump == request, history == historyGeneration else { return false }
            let found = isDisplayingMessage(messageID, turnID: turnID)
            if !found { status = cloudexLocalized("目标消息已不可用，请刷新后重试") }
            return found
        } catch {
            guard !Task.isCancelled, selectedThreadID == threadID, threadOpenGeneration == generation,
                  pendingMessageJump == request, history == historyGeneration else { return false }
            status = cloudexLocalized("跳转消息失败：%@", error.localizedDescription)
            return false
        }
    }

    private func aroundPage(threadID: String, turnID: String) async throws -> ThreadDetail {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-cache-regression"), let uiCachePage {
            return uiCachePage
        }
        #endif
        return try await routedGet(client.threadPath(threadID), query: pageQuery + [URLQueryItem(name: "around", value: turnID)])
    }

    func restoreLatestWindow() async {
        guard let retained = searchReturnDetail else { return }
        cancelOlderTurnsRead()
        searchReturnDetail = nil
        cachedOlderTurns = Array(retained.turns.dropLast(12))
        detail = ThreadDetail(thread: retained.thread, turns: Array(retained.turns.suffix(12)),
            hasMoreBefore: retained.hasMoreBefore, nextBefore: retained.nextBefore)
        await renderPreparationTask?.value
    }

    func setProcessExpanded(_ id: String, expanded: Bool) {
        if expanded { expandedProcessIDs.insert(id) } else { expandedProcessIDs.remove(id) }
        rebuildRenderedMessages()
    }

    func loadTurnDetails(turnID: String, expanding summaryID: String, retry: Bool = true) async -> Bool {
        guard let threadID = selectedThreadID,
              let current = detail,
              let index = current.turns.firstIndex(where: { $0.id == turnID }) else { return false }
        if current.turns[index].processDetailsAreLoaded {
            setProcessExpanded(summaryID, expanded: true)
            return true
        }
        let openGeneration = threadOpenGeneration
        let history = historyGeneration
        let refreshing = expandedProcessIDs.contains(summaryID)
        do {
            let result = try await turnDetailsPage(threadID: threadID, turnID: turnID)
            guard selectedThreadID == threadID, threadOpenGeneration == openGeneration, history == historyGeneration,
                  !Task.isCancelled, !refreshing || expandedProcessIDs.contains(summaryID),
                  result.turn.id == turnID, let latest = detail,
                  let latestIndex = latest.turns.firstIndex(where: { $0.id == turnID }) else { return false }
            // The compact view may have advanced while the detail request was in flight.
            if latest.turns[latestIndex] != current.turns[index] ||
                (current.turns[index].processRevision == nil && !latest.thread.hasSameHistoryVersion(as: current.thread)) {
                guard retry, !isTurnInProgress(latest.turns[latestIndex]) else { return false }
                return await loadTurnDetails(turnID: turnID, expanding: summaryID, retry: false)
            }
            var turns = latest.turns
            var loaded = result.turn
            if !removedTurnsByItem.isEmpty { stripRemovedItems(&loaded) }
            removePersistedLiveMessages(from: ThreadDetail(thread: latest.thread, turns: [loaded]))
            turns[latestIndex] = CloudexTurn(id: loaded.id, items: loaded.items, status: loaded.status,
                error: loaded.error, startedAt: loaded.startedAt, completedAt: loaded.completedAt,
                durationMs: loaded.durationMs, compressed: loaded.compressed, itemsView: "full",
                processItemCount: max(latest.turns[latestIndex].processItemCount ?? 0, loaded.processItemCount ?? 0),
                detailsLoaded: true, processRevision: latest.turns[latestIndex].processRevision)
            // Publish content and expansion in the same row update, including an empty result.
            expandedProcessIDs.insert(summaryID)
            detail = ThreadDetail(
                thread: latest.thread,
                turns: turns,
                hasMoreBefore: latest.hasMoreBefore,
                nextBefore: latest.nextBefore
            )
            checkpointConversation()
            await renderPreparationTask?.value
            return selectedThreadID == threadID
        } catch {
            guard !Task.isCancelled, selectedThreadID == threadID, threadOpenGeneration == openGeneration,
                  history == historyGeneration else { return false }
            status = cloudexLocalized("读取过程详情失败：%@", error.localizedDescription)
            return false
        }
    }

    private func turnDetailsPage(threadID: String, turnID: String) async throws -> TurnDetailResponse {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-process-fixture"),
           let current = detail?.turns.first(where: { $0.id == turnID }) {
            uiProcessAttempts += 1
            try await Task.sleep(for: .milliseconds(200))
            if uiProcessAttempts == 1 { throw URLError(.notConnectedToInternet) }
            let process = ProcessInfo.processInfo.arguments.contains("--ui-process-empty-fixture") ? [] : [
                TurnItem(type: "agentMessage", id: "\(turnID)-analysis", text: "过程详情加载成功", content: nil,
                    command: nil, activity: nil, status: nil, exitCode: nil, duration: nil, phase: "commentary",
                    createdAt: 1_600_000_000, compressed: nil, diff: nil)
            ]
            return TurnDetailResponse(turn: CloudexTurn(id: current.id, items: process + (current.items ?? []),
                status: current.status, error: nil, startedAt: nil, completedAt: nil, durationMs: 12_000,
                compressed: nil, itemsView: "full", processItemCount: process.count, detailsLoaded: true))
        }
        #endif
        return try await routedGet(client.threadTurnPath(threadID, turnID: turnID))
    }

    private func mergingLatestPage(_ input: ThreadDetail, into current: ThreadDetail?) -> ThreadDetail {
        guard let current, current.thread.id == input.thread.id else { return input }
        var latest = input
        // Older controllers omit the origin even on a freshly created fork.
        if latest.thread.isCodexMain, current.thread.isCodexMain, latest.thread.forkedFromId == nil {
            latest.thread.forkedFromId = current.thread.forkedFromId
        }
        guard !current.turns.isEmpty else { return latest }
        let revisionChanged = latest.thread.syncRevision?.isEmpty == false && latest.thread.syncRevision != current.thread.syncRevision
        if !revisionChanged, let incoming = latest.thread.updatedAt, let known = current.thread.updatedAt, incoming < known {
            return current
        }
        // When the new first turn is outside the loaded suffix, a rollback
        // can shift the page backwards just as new work can advance past it.
        // Neither case can safely reuse the previous ordering or cursor.
        if latest.hasMoreBefore == true,
           revisionChanged || (latest.thread.updatedAt ?? 0) > (current.thread.updatedAt ?? 0),
           let first = latest.turns.first, !current.turns.contains(where: { $0.id == first.id }) { return latest }
        let currentByID = Dictionary(current.turns.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        let turns = latest.turns.map { incomingTurn in
            guard let existing = currentByID[incomingTurn.id] else { return incomingTurn }
            var compactTurn = incomingTurn
            if !revisionChanged && (latest.thread.updatedAt ?? 0) <= (current.thread.updatedAt ?? 0) {
                if !isTurnInProgress(existing) && isTurnInProgress(incomingTurn) { return existing }
                let knownItems = Dictionary((existing.items ?? []).compactMap { item in
                    item.id.map { ($0, item) }
                }, uniquingKeysWith: { _, new in new })
                let items = (incomingTurn.items ?? []).map { item in
                    guard item.type == "agentMessage", let id = item.id, let known = knownItems[id],
                          known.renderedText.hasPrefix(item.renderedText) else { return item }
                    return known
                }
                compactTurn.items = items
            }
            guard existing.processDetailsAreLoaded else { return compactTurn }
            // Active compact responses intentionally contain the complete,
            // growing timeline and are marked detailsLoaded. Reusing the
            // first loaded object here would discard every later desktop
            // polling snapshot until the conversation is reopened.
            if isTurnInProgress(compactTurn) || isTurnInProgress(existing) {
                return compactTurn
            }
            guard !compactTurn.processDetailsAreLoaded else { return compactTurn }
            // The host can correct hidden items without changing their IDs or count.
            // With a per-turn revision, unrelated updates don't collapse an open process.
            guard compactTurn.processRevision == existing.processRevision,
                  compactTurn.processRevision != nil || latest.thread.hasSameHistoryVersion(as: current.thread)
            else { return compactTurn }
            // Keep visible failures and approval receipts in their original positions.
            let visible = compactTurn.items ?? []
            var full = existing.items ?? []
            guard let missing = compactTurn.processItemCount, missing > 0,
                  full.count - visible.count == missing else { return compactTurn }
            var next = 0
            for index in full.indices {
                if next < visible.count, full[index].type == visible[next].type,
                   let id = full[index].id, id == visible[next].id {
                    full[index] = visible[next]
                    next += 1
                } else if full[index].type == "userMessage" || full[index].phase == "final_answer"
                            || full[index].attachments?.isEmpty == false || full[index].activity == "approval" {
                    return compactTurn
                }
            }
            guard next == visible.count else { return compactTurn }
            compactTurn.items = full
            compactTurn.detailsLoaded = true
            return compactTurn
        }
        // A versioned latest page is the entire suffix, even when an older
        // prefix was paged in. A rollback can remove rows after its first ID.
        if latest.hasMoreBefore == true,
           revisionChanged || (latest.thread.updatedAt ?? 0) > (current.thread.updatedAt ?? 0),
           let first = turns.first, let boundary = current.turns.firstIndex(where: { $0.id == first.id }) {
            return ThreadDetail(thread: latest.thread, turns: current.turns[..<boundary] + turns,
                hasMoreBefore: boundary == 0 ? latest.hasMoreBefore : current.hasMoreBefore,
                nextBefore: boundary == 0 ? latest.nextBefore : current.nextBefore)
        }
        let latestIDs = Set(turns.map(\.id))
        let latestByID = Dictionary(turns.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        let merged = latest.hasMoreBefore == false ? turns
            : current.turns.map { latestByID[$0.id] ?? $0 } + turns.filter { currentByID[$0.id] == nil }
        let hasOlderLoadedTurns = latest.hasMoreBefore != false
            && (current.turns.first.map { !latestIDs.contains($0.id) } ?? false)
        return ThreadDetail(
            thread: latest.thread,
            turns: merged,
            hasMoreBefore: hasOlderLoadedTurns ? current.hasMoreBefore : latest.hasMoreBefore,
            nextBefore: hasOlderLoadedTurns ? current.nextBefore : latest.nextBefore
        )
    }

    func send() async {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || !attachedFiles.isEmpty else { return }
        guard !active && queueItems.isEmpty else {
            queueSteerDraft()
            return
        }
        _ = await submitPrompt(prompt.isEmpty ? (selectedAgentProvider == .codex ? "" : cloudexLocalized("请查看附件")) : draft, steering: false)
    }

    func sendBuiltInCommand(_ command: String) async {
        guard selectedAgentProvider != .codex else { return }
        let prompt = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        guard !active else {
            status = cloudexLocalized("当前任务仍在运行，命令将在任务结束后执行")
            return
        }
        _ = await submitPrompt(prompt, steering: false, source: .command)
    }

    func queueSteerDraft() {
        // A queued POST could reach an idle host ahead of the first direct send.
        guard !isReadOnlyConversation, !isBusy, composerDraft.queueReview == nil else { return }
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || !attachedFiles.isEmpty else { return }
        guard selectedThreadID != nil else {
            localError = cloudexLocalized("会话正在建立，请稍后再加入队列；输入和附件已保留。")
            return
        }
        if planUnavailable {
            localError = cloudexLocalized("此主机尚未确认支持计划模式，请刷新模式列表"); return
        }
        guard draft.utf16.count <= 100_000 else {
            localError = cloudexLocalized("消息太长，请缩短后再加入队列。")
            return
        }
        let id = UUID().uuidString
        var body: [String: Any] = ["id": id, "message": prompt.isEmpty ? cloudexLocalized("请查看附件") : draft,
                                   "files": attachedFiles.map { ["path": $0.path] }]
        if !selectedModelID.isEmpty { body["model"] = selectedModelID }
        if !selectedEffortID.isEmpty { body["effort"] = selectedEffortID }
        body.merge(agentModePayload) { _, new in new }
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let display = try? JSONDecoder().decode(QueuedMessage.Body.self, from: data) else { return }
        let key = queueStorageKey
        var drafts = localQueueDrafts(key)
        drafts.append(LocalQueueDraft(id: id, payload: data, directoryScope: directoryScope))
        UserDefaults.standard.set(try? JSONEncoder().encode(drafts), forKey: key)
        queueItems.append(QueuedMessage(id: id, body: display, status: "uploading"))
        draft = ""
        attachedFiles = []
        Task { await uploadQueueDraft(id: id, automatic: true) }
    }

    private var queueStorageKey: String { "cloudex.outbox.\(selectedServerProfileID ?? serverURL).\(selectedThreadID ?? "new")" }
    private func localQueueDrafts(_ key: String) -> [LocalQueueDraft] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([LocalQueueDraft].self, from: data)) ?? []
    }
    private func acceptQueue(_ snapshot: MessageQueueSnapshot, key: String) {
        guard key == queueStorageKey else { return }
        if queueScope != key { queueScope = key; queueRevision = -1 }
        // Older hosts omit the revision on the first, empty GET. It may
        // finish after the first write has already arrived over the stream.
        let revision = snapshot.revision ?? 0
        guard revision >= queueRevision else { return }
        queueRevision = revision
        if let review = composerDraft.queueReview, let item = snapshot.items.first(where: { $0.id == review.id }) {
            resolveQueueReview(review, item: item)
        }
        let drafts = acknowledgeDrafts(key: key, ids: Set(snapshot.items.map(\.id)))
        var visible = snapshot.items.filter { !["completed", "cancelled"].contains($0.status) }
        visible += drafts.compactMap { item in
            guard let body = try? JSONDecoder().decode(QueuedMessage.Body.self, from: item.payload) else { return nil }
            return QueuedMessage(id: item.id, body: body, status: "uploading")
        }
        if queueItems != visible { queueItems = visible }
        if queuePaused != snapshot.paused { queuePaused = snapshot.paused }
    }
    @discardableResult
    private func acknowledgeDrafts(key: String, ids: Set<String>) -> [LocalQueueDraft] {
        let existing = localQueueDrafts(key)
        let remaining = existing.filter { !ids.contains($0.id) }
        if existing.count != remaining.count {
            if remaining.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
            else if let data = try? JSONEncoder().encode(remaining) { UserDefaults.standard.set(data, forKey: key) }
        }
        return remaining
    }
    func loadMessageQueue() async {
        guard !isReadOnlyConversation else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-fixture") && !ProcessInfo.processInfo.arguments.contains("--ui-queue-fixture") { return }
        #endif
        let key = queueStorageKey, generation = connectionGeneration
        queueError = nil
        if queueScope != key { acceptQueue(MessageQueueSnapshot(paused: false, items: []), key: key) }
        guard let threadID = selectedThreadID else { return }
        do {
            let snapshot: MessageQueueSnapshot = try await client.get(client.threadPath(threadID, action: "queue"))
            guard generation == connectionGeneration else { return }
            acceptQueue(snapshot, key: key)
        } catch {
            if !Task.isCancelled && generation == connectionGeneration && key == queueStorageKey { queueError = cloudexLocalized("无法同步队列：%@", error.localizedDescription) }
        }
    }
    func uploadQueueDraft(id: String, automatic: Bool = false) async {
        guard !isReadOnlyConversation else { return }
        let key = queueStorageKey
        guard let threadID = selectedThreadID, localQueueDrafts(key).contains(where: { $0.id == id }),
              queueUploads.insert(key).inserted else { return }
        let sourceClient = client, scope = directoryScope, generation = connectionGeneration
        defer { queueUploads.remove(key) }
        // A slow first POST must not let a later tap overtake it on the server.
        // Bind the entire drain to its original host/thread, even after navigation.
        while let item = localQueueDrafts(key).first {
            // Adding another message must not retry an older account's outbox.
            // An explicit retry only authorizes the reviewed item.
            guard generation == connectionGeneration else { return }
            guard item.directoryScope == scope || (!automatic && item.id == id) else {
                if key == queueStorageKey {
                    queueError = cloudexLocalized("主机目录已变化，请先核对上一条消息，再决定是否重试入队。")
                }
                return
            }
            guard var body = (try? JSONSerialization.jsonObject(with: item.payload)) as? [String: Any] else { return }
            body["id"] = item.id
            do {
                let snapshot: MessageQueueSnapshot = try await sourceClient.post(sourceClient.threadPath(threadID, action: "queue"), json: body)
                guard generation == connectionGeneration else { return }
                guard snapshot.items.contains(where: { $0.id == item.id }) else { throw APIClientError.invalidResponse }
                acknowledgeDrafts(key: key, ids: [item.id])
                acceptQueue(snapshot, key: key)
                if key == queueStorageKey { queueError = nil }
            } catch {
                if generation == connectionGeneration && key == queueStorageKey { queueError = cloudexLocalized("尚未确认入队，可用同一消息重试：%@", error.localizedDescription) }
                return
            }
        }
    }
    @discardableResult
    func changeQueue(_ action: String, id: String? = nil, message: String? = nil,
                     expectedMessage: String? = nil) async -> Result<Void, Error> {
        guard !Task.isCancelled, !isReadOnlyConversation, let threadID = selectedThreadID else {
            return .failure(CancellationError())
        }
        let generation = threadOpenGeneration
        let key = queueStorageKey
        var isCurrent: Bool { generation == threadOpenGeneration && key == queueStorageKey && !isReadOnlyConversation }
        var body: [String: Any] = ["action": action]
        if let id { body["id"] = id }
        if let message { body["message"] = message }
        if let expectedMessage {
            body["expectedMessageSHA256"] = SHA256.hash(data: Data(expectedMessage.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        do {
            let snapshot: MessageQueueSnapshot = try await client.post(client.threadPath(threadID, action: "queue"), json: body)
            guard isCurrent, !Task.isCancelled else { return .failure(CancellationError()) }
            if action == "edit", !snapshot.items.contains(where: { $0.id == id && $0.body.message == message }) {
                throw APIClientError.invalidResponse
            }
            acceptQueue(snapshot, key: key)
            // A newer queue/changed may have replaced or retired the item
            // while the POST was in flight. Keep the local edit for review.
            if action == "edit", !queueItems.contains(where: { $0.id == id && $0.body.message == message }) {
                throw APIClientError.server(status: 412, message: cloudexLocalized("队列中的消息已更新"))
            }
            queueError = nil
            return .success(())
        } catch {
            if action != "edit", isCurrent, !Task.isCancelled { queueError = error.localizedDescription }
            return .failure(error)
        }
    }

    func cancelLocalQueueDraft(id: String) async {
        let key = queueStorageKey, generation = connectionGeneration
        guard let threadID = selectedThreadID, let item = localQueueDrafts(key).first(where: { $0.id == id }),
              let payload = (try? JSONSerialization.jsonObject(with: item.payload)) as? [String: Any] else { return }
        // The same ID is tombstoned server-side, including when an enqueue reply was lost.
        do {
            let text = item.directoryScope == directoryScope ? payload["message"] as? String ?? "" : ""
            let snapshot: MessageQueueSnapshot = try await client.post(client.threadPath(threadID, action: "queue"), json: ["action": "cancel", "id": id, "message": text])
            guard generation == connectionGeneration else { return }
            guard snapshot.items.contains(where: { $0.id == id }) else { throw APIClientError.invalidResponse }
            acceptQueue(snapshot, key: key)
        } catch { if generation == connectionGeneration && key == queueStorageKey { queueError = cloudexLocalized("尚未确认取消，请联网后重试：%@", error.localizedDescription) } }
    }

    func recoverLocalQueueDraft(id: String) {
        let key = queueStorageKey
        guard !isReadOnlyConversation, !isBusy, composerDraft.key != nil, composerDraft.queueReview == nil,
              !queueUploads.contains(key), let item = localQueueDrafts(key).first(where: { $0.id == id }),
              let body = try? JSONDecoder().decode(QueuedMessage.Body.self, from: item.payload) else { return }
        let append = !body.message.isEmpty && draft != body.message && !draft.hasSuffix("\n\n" + body.message)
        var paths = Set(attachedFiles.map(\.path))
        let added = (body.files ?? []).map(\.path).filter { paths.insert($0).inserted }
        composerDraft.setQueueReview(.init(id: id, prefixBytes: append ? draft.utf8.count : nil, addedPaths: added))
        if append { draft += (draft.isEmpty ? "" : "\n\n") + body.message }
        if !added.isEmpty {
            attachedFiles += added.map { path in
                RemoteFileEntry(name: (path as NSString).lastPathComponent, path: path, type: "file",
                                size: nil, modifiedAt: nil, selectable: true)
            }
        }
    }

    private func resolveQueueReview(_ review: ComposerDraft.QueueReview, item: QueuedMessage) {
        if item.status == "cancelled" {
            composerDraft.setQueueReview(nil)
            return
        }
        guard !review.received, ["pending", "dispatching", "running", "completed"].contains(item.status) else { return }
        // A late receipt must never erase edits or text that was already in the composer.
        let suffix = (review.prefixBytes == 0 ? "" : "\n\n") + item.body.message
        let paths = Set(review.addedPaths)
        guard let prefix = review.prefixBytes, prefix >= 0,
              draft.utf8.dropFirst(prefix).elementsEqual(suffix.utf8),
              paths.isSubset(of: (item.body.files ?? []).map(\.path)) else {
            var received = review
            received.received = true
            composerDraft.setQueueReview(received)
            return
        }
        draft = String(decoding: draft.utf8.prefix(prefix), as: UTF8.self)
        if !paths.isEmpty { attachedFiles.removeAll { paths.contains($0.path) } }
        if composerDraft.queueReview != nil { composerDraft.setQueueReview(nil) }
    }

    func sendDraftAsSteer(expectedTurnID: String?) async {
        guard selectedAgentProvider == .codex else { return }
        guard active, expectedTurnID == currentTurnID else {
            localError = cloudexLocalized("任务已经切换，引导内容已保留")
            return
        }
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachedFiles.isEmpty else { return }
        _ = await submitPrompt(draft, steering: true)
    }

    func editPendingSteer() {
        let prompt = pendingSteerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        pendingSteerDraft = ""
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft = prompt
        } else {
            draft += "\n\n\(prompt)"
        }
    }

    func deletePendingSteer() {
        pendingSteerDraft = ""
    }

    func sendPendingSteer() async {
        guard !pendingSteerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        _ = await submitPrompt(pendingSteerDraft, steering: active, source: .pendingSteer)
    }


    func reviewInterruptedSend(_ id: String, restore: Bool) {
        guard !isReadOnlyConversation else { return }
        let pending = pendingOutgoing.flatMap { $0.id == id && $0.executionStatus == "unconfirmed" ? $0 : nil }
        guard let message = pending ?? composerDraft.unresolved.first(where: { $0.id == id }) else { return }
        if restore {
            if !message.text.isEmpty && draft != message.text {
                draft = [draft, message.text].filter { !$0.isEmpty }.joined(separator: "\n\n")
            }
            for file in message.attachments {
                if let path = file.path {
                    attach(RemoteFileEntry(name: file.name, path: path, type: "file", size: nil,
                                           modifiedAt: nil, selectable: true))
                }
            }
        }
        composerDraft.finish(id, at: composerDraft.key)
        if pendingOutgoing?.id == id { pendingOutgoing = nil }
        let warning = cloudexLocalized("发送结果尚未确认，请刷新核对后再决定是否重发")
        if restore && message.executionStatus == "unconfirmed" { localError = warning }
        else if localError == warning { localError = nil }
        rebuildRenderedMessages()
    }

    private enum PromptSource { case composer, command, pendingSteer }

    private func endWriting(_ requestID: UUID) {
        if sendingRequestID == requestID {
            sendingRequestID = nil
            resumeDeferredNavigation()
        }
    }

    private var planUnavailable: Bool {
        selectedAgentProvider == .codex && collaborationMode == "plan" && !collaborationModes.contains("plan")
    }

    private func submitPrompt(_ prompt: String, steering: Bool, source: PromptSource = .composer) async -> Bool {
        guard !isReadOnlyConversation, !isBusy, source != .composer || composerDraft.queueReview == nil else { return false }
        let steeringTarget = steering ? currentTurnID : nil
        if steering && steeringTarget == nil {
            localError = cloudexLocalized("无法确认当前回合，请刷新后再试")
            return false
        }
        if searchReturnDetail != nil {
            let generation = threadOpenGeneration
            let input = draft, files = attachedFiles, pending = pendingSteerDraft
            await restoreLatestWindow()
            guard generation == threadOpenGeneration, !isBusy, !isReadOnlyConversation,
                  source != .composer || composerDraft.queueReview == nil,
                  input == draft, files == attachedFiles, pending == pendingSteerDraft else { return false }
        }
        if !steering, planUnavailable {
            localError = cloudexLocalized("此主机尚未确认支持计划模式，请刷新模式列表"); return false
        }
        if steering, steeringTarget != currentTurnID {
            localError = cloudexLocalized("任务已经切换，引导内容已保留")
            return false
        }
        let generation = connectionGeneration
        let openGeneration = threadOpenGeneration
        let sourceThreadID = selectedThreadID
        let requestID = UUID()
        let outgoingID = "outgoing-" + requestID.uuidString
        let draftProfile = selectedServerProfileID ?? temporaryProfileID
        var draftKey = composerDraft.key
        let sentAttachments = source == .composer ? attachedFiles : []
        sendingRequestID = requestID
        func stillCurrent() -> Bool {
            generation == connectionGeneration && openGeneration == threadOpenGeneration
                && sourceThreadID == selectedThreadID && sendingRequestID == requestID
        }
        defer { endWriting(requestID) }
        let wasRunning = active
        liveRunning = true
        localError = nil
        let outgoing = ChatMessage(
            id: outgoingID,
            role: .user,
            text: prompt,
            executionStatus: "sending",
            createdAt: Date().timeIntervalSince1970,
            attachments: sentAttachments.map { MessageAttachment(name: $0.name, path: $0.path, kind: $0.isImage ? .image : .file) }
        )
        composerDraft.track(outgoing)
        pendingOutgoing = outgoing
        if source == .composer { draft = "" }
        if source == .pendingSteer { pendingSteerDraft = "" }
        if !sentAttachments.isEmpty { attachedFiles = [] }
        func finishSend(rejected: Bool = false) {
            composerDraft.finish(outgoingID, at: draftKey, rejected: rejected)
            if !stillCurrent(), draftKey == composerDraft.key { rebuildRenderedMessages() }
        }
        func restoreRejectedSend() {
            if source == .composer, draft.isEmpty, attachedFiles.isEmpty {
                draft = prompt
                attachedFiles = sentAttachments
                finishSend()
            } else if source == .pendingSteer, pendingSteerDraft.isEmpty {
                pendingSteerDraft = prompt
                finishSend()
            } else {
                finishSend(rejected: true)
            }
            if pendingOutgoing?.id == outgoingID { pendingOutgoing = nil }
        }
        var body: [String: Any] = ["clientUserMessageId": requestID.uuidString]
        if let steeringTarget { body["expectedTurnId"] = steeringTarget }
        if !steering {
            if !selectedModelID.isEmpty { body["model"] = selectedModelID }
            if !selectedEffortID.isEmpty { body["effort"] = selectedEffortID }
            body.merge(agentModePayload) { _, new in new }
        }
        if !sentAttachments.isEmpty { body["files"] = sentAttachments.map { ["path": $0.path] } }
        do {
            if let selectedThreadID {
                body["message"] = prompt
                let action = steering ? "steer" : "message"
                let turnID: String?
                if let steeringTarget {
                    let result: SteerResponse = try await postPrompt(client.threadPath(selectedThreadID, action: action), body: body)
                    guard result.turnId == steeringTarget else { throw APIClientError.invalidResponse }
                    turnID = steeringTarget
                } else {
                    let result: SendMessageResponse = try await postPrompt(client.threadPath(selectedThreadID, action: action), body: body)
                    turnID = result.turn.id
                }
                finishSend()
                guard stillCurrent() else { return false }
                if !steering { recordRunningTurn(turnID, for: selectedThreadID) }
                if pendingOutgoing?.id == outgoingID {
                    pendingOutgoing?.sourceTurnID = turnID
                    pendingOutgoing?.executionStatus = "sent"
                    reconcilePersistedOutgoing()
                }
                // Acknowledgement enables Stop and Steer even on a slow history connection.
                endWriting(requestID)
                await loadThread(selectedThreadID, force: true)
                return true
            } else {
                guard !steering else {
                    status = cloudexLocalized("当前没有可引导的任务")
                    return false
                }
                body["prompt"] = prompt
                body["provider"] = selectedAgentProvider.rawValue
                if let selectedProjectCWD {
                    body["cwd"] = selectedProjectCWD
                } else {
                    body["noProject"] = true
                }
                let result: CreateThreadResponse = try await postPrompt("/api/threads", body: body)
                if result.sendError != nil {
                    let originalKey = draftKey
                    draftKey = composerDraft.moveSend(outgoingID, from: draftKey, profile: draftProfile, thread: result.thread.id)
                    if !stillCurrent(), composerDraft.key == originalKey || composerDraft.key == draftKey {
                        rebuildRenderedMessages()
                    }
                } else { finishSend() }
                guard stillCurrent() else {
                    if result.sendError != nil && result.sendUnconfirmed != true { finishSend(rejected: true) }
                    return false
                }
                // Text typed during the first request belongs to the new thread.
                if result.sendError != nil, result.sendUnconfirmed != true { restoreRejectedSend() }
                openConversationDraft(result.thread.id, move: true)
                if let error = result.sendError {
                    // The thread already exists. Keep the draft on that
                    // thread so a failed first turn cannot create a second one.
                    isCreatingNew = false
                    selectedThreadID = result.thread.id
                    detail = ThreadDetail(thread: result.thread, turns: [])
                    liveRunning = false
                    if result.sendUnconfirmed == true {
                        if pendingOutgoing?.id == outgoingID { pendingOutgoing?.executionStatus = "unconfirmed" }
                        localError = cloudexLocalized("发送结果尚未确认，请刷新核对后再决定是否重发")
                    } else {
                        localError = error
                    }
                    connectThreadStream(threadID: result.thread.id)
                    startPolling(threadID: result.thread.id)
                    return false
                }
                if pendingOutgoing?.id == outgoingID {
                    pendingOutgoing?.sourceTurnID = result.turn?.id
                    pendingOutgoing?.executionStatus = "sent"
                }
                isCreatingNew = false
                let sentMode = collaborationMode
                selectedThreadID = result.thread.id
                collaborationMode = sentMode
                UserDefaults.standard.set(sentMode, forKey: collaborationPreferenceKey)
                detail = ThreadDetail(thread: result.thread, turns: [])
                recordRunningTurn(result.turn?.id, for: result.thread.id)
                connectThreadStream(threadID: result.thread.id)
                startPolling(threadID: result.thread.id)
                endWriting(requestID)
                await refresh()
                return true
            }
        } catch {
            guard stillCurrent() else {
                if !writeMayHaveSucceeded(error) { finishSend(rejected: true) }
                return false
            }
            if writeMayHaveSucceeded(error) {
                liveRunning = wasRunning
                if let sourceThreadID { await loadThread(sourceThreadID, force: true) }
                guard stillCurrent() else { return false }
                if (latestDetail?.turns ?? []).contains(where: { turn in
                    (turn.items ?? []).contains { $0.type == "userMessage" && $0.clientId == requestID.uuidString }
                }) {
                    finishSend()
                    if pendingOutgoing?.id == outgoingID { pendingOutgoing = nil }
                    return true
                }
                if pendingOutgoing?.id == outgoingID { pendingOutgoing?.executionStatus = "unconfirmed" }
                localError = cloudexLocalized("发送结果尚未确认，请刷新核对后再决定是否重发")
                return false
            }
            liveRunning = wasRunning
            restoreRejectedSend()
            localError = error.localizedDescription
            status = cloudexLocalized("发送失败：%@", error.localizedDescription)
            return false
        }
    }

    private func postPrompt<T: Decodable & Sendable>(_ path: String, body: [String: Any]) async throws -> T {
        #if DEBUG
        if let uiSubmitResult {
            uiSubmittedBody = body
            return try JSONDecoder().decode(T.self, from: await uiSubmitResult.value)
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-interrupted-send") { throw URLError(.timedOut) }
        #endif
        return try await client.post(path, json: body)
    }

    func forkAssistantMessage(_ message: ChatMessage) async -> Bool {
        guard let threadID = selectedThreadID,
              let turnID = message.sourceTurnID else {
            status = cloudexLocalized("无法确定这条回复所属的对话轮次")
            return false
        }
        return await forkThread(threadID: threadID, turnID: turnID)
    }

    func canEditUserMessage(_ message: ChatMessage) -> Bool {
        guard !isReadOnlyConversation, selectedAgentProvider == .codex,
              message.role == .user, !message.sharesTurnWithAnotherInput, !message.id.hasPrefix("outgoing-"),
              let turnID = message.sourceTurnID, selectedThreadID != nil,
              let turn = detail?.turns.first(where: { $0.id == turnID }) else { return false }
        // Forking before a turn also excludes every steer inside that turn.
        let inputs = (turn.items ?? []).filter { $0.type == "userMessage" }
        return inputs.count == 1 && inputs.first?.id == message.itemID
            && (inputs.first?.content ?? []).allSatisfy(\.canResend)
            && message.attachments.allSatisfy { !($0.path ?? "").isEmpty }
    }

    func sentMessageEditContext(_ message: ChatMessage) -> SentMessageEditContext? {
        guard canEditUserMessage(message), !isBusy,
              let threadID = selectedThreadID, let turnID = message.sourceTurnID else { return nil }
        return SentMessageEditContext(sourceThreadID: threadID, turnID: turnID,
            connectionGeneration: connectionGeneration, openGeneration: threadOpenGeneration,
            client: client, projectCWD: selectedProjectCWD, message: message)
    }

    private func isCurrentEdit(_ context: SentMessageEditContext) -> Bool {
        context.connectionGeneration == connectionGeneration && context.openGeneration == threadOpenGeneration
            && context.sourceThreadID == selectedThreadID
            // A LAN / VPN handoff is still the same paired profile. A changed
            // host, credential or open conversation invalidates this editor.
            && context.client.cacheScope == client.cacheScope && context.client.token == authToken
            && !isReadOnlyConversation && selectedAgentProvider == .codex
    }

    func editUserMessage(_ context: SentMessageEditContext, replacement: String,
                         attachments: [MessageAttachment], retryFork: CloudexThread? = nil) async -> SentMessageEditResult {
        let trimmed = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else {
            return .failed(message: cloudexLocalized("消息或附件不能为空"), fork: retryFork, unconfirmed: false)
        }
        guard attachments.allSatisfy({ !($0.path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }) else {
            return .failed(message: cloudexLocalized("部分附件无法重新发送，请移除后再试"), fork: retryFork, unconfirmed: false)
        }
        guard !planUnavailable else {
            return .failed(message: cloudexLocalized("此主机尚未确认支持计划模式，请刷新模式列表"), fork: retryFork, unconfirmed: false)
        }
        guard isCurrentEdit(context), !isBusy else {
            return .failed(message: cloudexLocalized("对话或连接已变化，请回到原会话后重新修改"), fork: retryFork, unconfirmed: false)
        }
        let requestID = UUID()
        sendingRequestID = requestID
        defer { endWriting(requestID) }
        let profile = selectedServerProfileID ?? temporaryProfileID
        let sourceKey = composerDraft.key
        var outgoing = ChatMessage(id: "outgoing-\(context.id.uuidString)", role: .user, text: replacement,
            executionStatus: "unconfirmed", createdAt: Date().timeIntervalSince1970, attachments: attachments)
        // Keep an interrupted edit recoverable even if the app closes before
        // the fork response arrives. Never replace the parent's typed draft.
        composerDraft.track(outgoing)
        func settleEdit(fork: CloudexThread?, unconfirmed: Bool, rejected: Bool) {
            let keepRejection = rejected && !isCurrentEdit(context)
            var key = sourceKey
            if let fork, unconfirmed || keepRejection {
                key = composerDraft.moveSend(outgoing.id, from: sourceKey, profile: profile, thread: fork.id)
            }
            if !unconfirmed { composerDraft.finish(outgoing.id, at: key, rejected: keepRejection) }
            if composerDraft.key == sourceKey || composerDraft.key == key { rebuildRenderedMessages() }
        }
        var payload: [String: Any] = ["message": replacement, "clientUserMessageId": context.id.uuidString,
            "files": attachments.map { attachment in
                let path = attachment.path!
                let resolved = URL(string: path).flatMap { $0.isFileURL ? $0.path : nil } ?? path
                return ["path": resolved, "kind": attachment.kind.rawValue]
            }]
        if !selectedModelID.isEmpty { payload["model"] = selectedModelID }
        if !selectedEffortID.isEmpty { payload["effort"] = selectedEffortID }
        payload.merge(agentModePayload) { _, new in new }
        if retryFork == nil {
            payload["turnId"] = context.turnID
            payload["sourceItemId"] = context.message.itemID
            payload["position"] = "before"
        }
        do {
            let result = try await postEditedMessage(context: context, retryFork: retryFork, payload: payload)
            settleEdit(fork: result.thread, unconfirmed: result.sendUnconfirmed == true, rejected: result.sendError != nil)
            guard isCurrentEdit(context) else {
                return .failed(message: cloudexLocalized("对话或连接已变化，新分支已保存在原服务器"), fork: result.thread, unconfirmed: true)
            }
            insertConversation(result.thread, fallbackCWD: context.projectCWD)
            if let error = result.sendError {
                return .failed(message: error, fork: result.thread, unconfirmed: result.sendUnconfirmed == true)
            }
            if result.sendUnconfirmed == true {
                return .failed(message: cloudexLocalized("发送结果尚未确认，请查看分支核对，避免重复发送"), fork: result.thread, unconfirmed: true)
            }
            let cutoff = detail?.turns.firstIndex { $0.id == context.turnID } ?? 0
            let prefix = Array((detail?.turns ?? []).prefix(cutoff))
            outgoing.executionStatus = "sent"
            outgoing.sourceTurnID = result.turn?.id
            startForkConversation(result.thread, turns: prefix, outgoing: outgoing, context: context)
            status = cloudexLocalized("已从修改后的消息继续对话")
            return .sent
        } catch {
            let unconfirmed = writeMayHaveSucceeded(error)
            settleEdit(fork: retryFork, unconfirmed: unconfirmed, rejected: !unconfirmed)
            guard isCurrentEdit(context) else {
                return .failed(message: cloudexLocalized("对话或连接已变化，请在原服务器核对发送结果"), fork: retryFork, unconfirmed: true)
            }
            return .failed(message: unconfirmed
                ? cloudexLocalized("发送结果尚未确认，请检查会话列表后再决定是否重发")
                : error.localizedDescription, fork: retryFork, unconfirmed: unconfirmed)
        }
    }

    private func writeMayHaveSucceeded(_ error: Error) -> Bool {
        switch error {
        case let APIClientError.submission(_, unknown): return unknown
        case let APIClientError.server(status, _): return status >= 500
        case APIClientError.invalidServerURL: return false
        case let urlError as URLError:
            return ![.cannotFindHost, .cannotConnectToHost, .notConnectedToInternet, .badURL, .unsupportedURL].contains(urlError.code)
        default: return true
        }
    }

    private func postEditedMessage(context: SentMessageEditContext, retryFork: CloudexThread?,
                                   payload: [String: Any]) async throws -> ForkThreadResponse {
        #if DEBUG
        if let uiForkResult { return try JSONDecoder().decode(ForkThreadResponse.self, from: await uiForkResult.value) }
        if ProcessInfo.processInfo.arguments.contains("--ui-edit-message-fixture") {
            return try await mockEditedMessage(context: context, retryFork: retryFork, payload: payload)
        }
        #endif
        // Use the active route once. Never race or replay a write on another route.
        let api = client
        if let retryFork {
            let response: SendMessageResponse = try await api.post(
                api.threadPath(retryFork.id, action: "message"), json: payload)
            return ForkThreadResponse(thread: retryFork, turn: response.turn)
        }
        return try await api.post(api.threadPath(context.sourceThreadID, action: "fork"), json: payload)
    }

    private func insertConversation(_ thread: CloudexThread, fallbackCWD: String? = nil) {
        projectEventRevision += 1
        let cwd = thread.cwd ?? fallbackCWD ?? ""
        if let index = projects.firstIndex(where: { $0.cwd == cwd }) {
            let project = projects[index]
            projects[index] = CloudexProject(id: project.id, name: project.name, cwd: project.cwd,
                threads: [thread] + project.threads.filter { $0.id != thread.id }, updatedAt: thread.updatedAt)
        } else {
            projects.append(CloudexProject(id: "conversation-\(thread.id)", name: (cwd as NSString).lastPathComponent,
                cwd: cwd, threads: [thread], updatedAt: thread.updatedAt))
        }
    }

    private func startForkConversation(_ thread: CloudexThread, turns: [CloudexTurn], outgoing: ChatMessage?,
                                       context: SentMessageEditContext) {
        clearMessageJumpRequest()
        var fork = thread
        fork.forkedFromId = fork.forkedFromId ?? context.sourceThreadID
        let snapshot = ThreadDetail(thread: fork, turns: turns)
        Task { [weak self] in
            guard let self, self.isCurrentEdit(context) else { return }
            await self.openThread(thread, projectCWD: context.projectCWD, initialDetail: snapshot, pendingMessage: outgoing)
        }
    }

    func inspectEditedFork(_ thread: CloudexThread, context: SentMessageEditContext) {
        guard isCurrentEdit(context), !isBusy else { return }
        startForkConversation(thread, turns: [], outgoing: nil, context: context)
    }

    private func forkThread(threadID: String, turnID: String) async -> Bool {
        guard !isReadOnlyConversation, selectedAgentProvider == .codex, !isBusy,
              selectedThreadID == threadID else { return false }
        let context = SentMessageEditContext(sourceThreadID: threadID, turnID: turnID,
            connectionGeneration: connectionGeneration, openGeneration: threadOpenGeneration,
            client: client, projectCWD: selectedProjectCWD,
            message: ChatMessage(id: "fork-source", role: .assistant, text: ""))
        let requestID = UUID()
        sendingRequestID = requestID
        defer { endWriting(requestID) }
        var payload: [String: Any] = ["turnId": turnID, "position": "through"]
        if !selectedModelID.isEmpty { payload["model"] = selectedModelID }
        if !selectedEffortID.isEmpty { payload["effort"] = selectedEffortID }
        payload.merge(codexModePayload) { _, new in new }
        do {
            let result: ForkThreadResponse = try await context.client.post(context.client.threadPath(threadID, action: "fork"), json: payload)
            guard isCurrentEdit(context) else { return false }
            insertConversation(result.thread, fallbackCWD: context.projectCWD)
            let cutoff = (detail?.turns.firstIndex { $0.id == turnID }).map { $0 + 1 } ?? 0
            startForkConversation(result.thread, turns: Array((detail?.turns ?? []).prefix(cutoff)), outgoing: nil, context: context)
            status = cloudexLocalized("已分叉对话")
            return true
        } catch {
            guard isCurrentEdit(context) else { return false }
            status = cloudexLocalized("分叉对话失败：%@", error.localizedDescription)
            return false
        }
    }

    func clearThreadNavigationRequest() {
        threadNavigationRequest = nil
    }

    func stop() async {
        guard !isReadOnlyConversation else { return }
        guard let selectedThreadID, active, !isBusy else { return }
        let generation = threadOpenGeneration, target = currentTurnID
        stopping = (generation, target)
        defer {
            if stopping?.generation == generation, stopping?.turn == target {
                stopping = nil
                resumeDeferredNavigation()
            }
        }
        do {
            var body: [String: Any] = [:]
            if selectedAgentProvider == .codex {
                guard let currentTurnID = target else {
                    localError = cloudexLocalized("无法确认当前回合，请刷新后再试")
                    await loadThread(selectedThreadID, force: true)
                    return
                }
                body["expectedTurnId"] = currentTurnID
            }
            let _: EmptyResponse = try await client.post(client.threadPath(selectedThreadID, action: "stop"), json: body)
            guard threadOpenGeneration == generation, currentTurnID == target else { return }
            status = cloudexLocalized("已请求停止当前任务")
        } catch {
            guard threadOpenGeneration == generation, currentTurnID == target else { return }
            status = cloudexLocalized("停止失败：%@", error.localizedDescription)
        }
        await loadThread(selectedThreadID, force: true)
        guard threadOpenGeneration == generation else { return }
        await refresh()
    }

    // A sheet can outlive the selected host. Capture this before presenting it,
    // then recheck at dispatch and again before changing the local directory.
    var directoryGeneration: Int { connectionGeneration }

    func directoryDraftIDs() async -> Set<String> {
        #if DEBUG
        let suite = Self.usingLocalFixtures ? Self.fixtureDraftSuite : nil
        #else
        let suite: String? = nil
        #endif
        return await ComposerDraft.threadIDs(profile: selectedServerProfileID ?? temporaryProfileID, suite: suite)
    }

    #if DEBUG
    private var fixtureReadStates = [String: ThreadReadState]()
    private var uiArchivedThreads: [CloudexThread] = []
    private var usesDirectoryFixture: Bool {
        let args = ProcessInfo.processInfo.arguments
        return Self.usingLocalFixtures && args.contains("--ui-workspace-fixture") && args.contains("--ui-thread-actions")
    }
    #endif

    private func checkDirectory(_ generation: Int, provider: AgentProvider) throws {
        guard !Task.isCancelled, !isReadOnlyViewer, generation == connectionGeneration,
              provider == selectedAgentProvider else { throw CancellationError() }
        guard isConnected else { throw URLError(.notConnectedToInternet) }
    }

    private func directoryThread(_ thread: CloudexThread, generation: Int) throws -> CloudexThread {
        try checkDirectory(generation, provider: thread.agentProvider)
        guard let current = allThreads.first(where: { $0.id == thread.id && $0.provider == thread.provider }),
              current.canAcceptDirectInput != false, current.name == thread.name else {
            throw APIClientError.server(status: 409, message: cloudexLocalized("对话已变化，请刷新后再试"))
        }
        return current
    }

    private func updateDirectoryThread(_ thread: CloudexThread, name: String?) {
        guard let index = projects.firstIndex(where: { $0.threads.contains(where: { $0.id == thread.id }) }) else { return }
        let project = projects[index]
        var rows = project.threads
        guard let row = rows.firstIndex(where: { $0.id == thread.id && $0.provider == thread.provider }) else { return }
        if let name {
            guard rows[row].name == thread.name else { return }
            rows[row].name = name
        } else {
            rows.remove(at: row)
        }
        var updated = projects
        if rows.isEmpty { updated.remove(at: index) }
        else {
            updated[index] = CloudexProject(id: project.id, name: project.name, cwd: project.cwd,
                                            threads: rows, updatedAt: project.updatedAt)
        }
        projectEventRevision += 1
        #if DEBUG
        if usesDirectoryFixture { projects = updated; return }
        #endif
        applyProjects(updated)
    }

    func fetchReadStates(generation: Int) async throws -> [String: ThreadReadState] {
        try checkDirectory(generation, provider: .codex)
        guard readStates.available else { throw CancellationError() }
        #if DEBUG
        if Self.usingLocalFixtures, ProcessInfo.processInfo.arguments.contains("--ui-fixture") {
            return fixtureReadStates
        }
        #endif
        struct Snapshot: Decodable { let data: [String: ThreadReadState] }
        let snapshot: Snapshot = try await routedGet("/api/read-states")
        try checkDirectory(generation, provider: .codex)
        let roots = Set(allThreads.lazy.filter(\.isCodexMain).map(\.id))
        return snapshot.data.filter { roots.contains($0.key) && $0.value.valid }
    }

    func markReadState(_ thread: CloudexThread, observed: ThreadReadState, generation: Int) async throws -> ThreadReadState {
        let current = try directoryThread(thread, generation: generation)
        guard current.isCodexMain, readStates.available, observed.valid else { throw CancellationError() }
        #if DEBUG
        if Self.usingLocalFixtures, ProcessInfo.processInfo.arguments.contains("--ui-fixture") {
            guard fixtureReadStates[current.id] == observed else { throw APIClientError.invalidResponse }
            let updated = ThreadReadState(revision: UUID().uuidString,
                firstUnread: observed.isUnread ? nil : .init(type: .threadStart, turnId: nil))
            fixtureReadStates[current.id] = updated
            return updated
        }
        #endif
        struct Updated: Decodable { let threadId: String; let readState: ThreadReadState }
        let body = ["operation": observed.isUnread ? "read" : "unread", "expectedRevision": observed.revision]
        let reply: Updated = try await client.post(client.threadPath(current.id, action: "read-state"), json: body)
        try checkDirectory(generation, provider: .codex)
        guard reply.threadId == current.id, reply.readState.valid,
              reply.readState.isUnread != observed.isUnread else { throw APIClientError.invalidResponse }
        return reply.readState
    }

    func renameThread(_ thread: CloudexThread, to name: String, generation: Int) async throws {
        let current = try directoryThread(thread, generation: generation)
        guard current.isCodexMain, supportsThreadRename, CloudexThread.validName(name) else {
            throw APIClientError.invalidResponse
        }
        #if DEBUG
        if usesDirectoryFixture { updateDirectoryThread(current, name: name); return }
        #endif
        struct Updated: Decodable { let threadId: String; let name: String }
        let result: Updated = try await client.post(client.threadPath(thread.id, action: "rename"), json: ["name": name])
        guard result.threadId == thread.id, result.name == name else { throw APIClientError.invalidResponse }
        guard generation == connectionGeneration else { return }
        updateDirectoryThread(current, name: name)
    }

    func archive(_ thread: CloudexThread, generation: Int, local: Bool) async throws {
        let current = try directoryThread(thread, generation: generation)
        let requests = pendingApprovals.compactMap(\.threadId) + pendingInputs.compactMap(\.threadId)
        guard !current.isCodexMain || local == archivesLocally, current.canArchive,
              !(selectedThreadID == current.id && (isBusy || active)),
              !requests.contains(where: { current.descendant(withID: $0) != nil }) else {
            throw APIClientError.server(status: 409, message: cloudexLocalized("对话已变化，请刷新后再试"))
        }
        let opening = threadOpenGeneration
        try await submitArchive(current, local: local)
        guard generation == connectionGeneration else { return }
        if selectedThreadID == thread.id, opening == threadOpenGeneration, !isBusy {
            startNewChat(projectCWD: selectedProjectCWD)
        }
        updateDirectoryThread(current, name: nil)
    }

    private func submitArchive(_ thread: CloudexThread, local: Bool) async throws {
        #if DEBUG
        if usesDirectoryFixture {
            var archived = thread
            archived.archiveScope = "cloudex"
            uiArchivedThreads.insert(archived, at: 0)
            return
        }
        #endif
        let scope: [String: String] = thread.isCodexMain || supportsCLIThreadUnarchive
            ? ["archiveScope": thread.isCodexMain && !local ? "codex" : "cloudex", "provider": thread.agentProvider.rawValue] : [:]
        let _: EmptyResponse = try await client.post(client.threadPath(thread.id, action: "archive"), json: scope)
    }

    func archivedThreads(generation: Int) async throws -> [CloudexThread] {
        let provider = selectedAgentProvider
        try checkDirectory(generation, provider: provider)
        guard canShowArchives else { throw APIClientError.invalidResponse }
        #if DEBUG
        if usesDirectoryFixture { return uiArchivedThreads.filter { $0.agentProvider == provider } }
        #endif
        struct Archived: Decodable { let data: [CloudexThread] }
        let response: Archived = try await routedGet("/api/threads", query: [URLQueryItem(name: "archived", value: "true")])
        try checkDirectory(generation, provider: provider)
        return response.data.filter { $0.isRestorable && $0.agentProvider == provider }
            .sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
    }

    func restoreThread(_ thread: CloudexThread, generation: Int) async throws {
        try checkDirectory(generation, provider: thread.agentProvider)
        guard canShowArchives, thread.isRestorable, let scope = thread.archiveScope else {
            throw APIClientError.invalidResponse
        }
        #if DEBUG
        if usesDirectoryFixture {
            uiArchivedThreads.removeAll { $0.id == thread.id }
            insertRestoredConversation(thread)
            return
        }
        #endif
        struct Restored: Decodable { let threadId: String; let archived: Bool }
        let body = ["archiveScope": scope, "provider": thread.agentProvider.rawValue]
        let result: Restored = try await client.post(client.threadPath(thread.id, action: "unarchive"), json: body)
        guard result.threadId == thread.id, !result.archived else { throw APIClientError.invalidResponse }
        guard generation == connectionGeneration else { return }
        insertRestoredConversation(thread)
        Task { [weak self] in
            guard let self, generation == self.connectionGeneration else { return }
            await self.refresh(synchronizeConversation: false)
        }
    }

    // An older refresh may still own the request slot. Show the confirmed
    // restore immediately, without replacing a newer row received over SSE.
    private func insertRestoredConversation(_ thread: CloudexThread) {
        guard thread.isRestorable, !allThreads.contains(where: { $0.id == thread.id }) else { return }
        var restored = thread
        restored.archiveScope = nil
        insertConversation(restored)
    }

    func listFiles(path: String) async throws -> RemoteFilesResponse {
        try await routedGet("/api/files", query: [URLQueryItem(name: "path", value: path)])
    }

    func previewFile(path: String) async throws -> Data {
        let generation = connectionGeneration
        let data = try await client.download("/api/file", queryItems: [URLQueryItem(name: "path", value: path)])
        guard generation == connectionGeneration, !Task.isCancelled else { throw CancellationError() }
        return data
    }

    func loadProjectReview(path: String) async throws -> ProjectReviewResponse {
        try await routedGet("/api/review", query: [URLQueryItem(name: "path", value: path)])
    }

    // Only the open directory needs these pages. Keep indexing off the stream's render path.
    let directoryChanged = PassthroughSubject<Void, Never>()
    let searchHistoryChanged = PassthroughSubject<String, Never>()
    var directoryHistoryGeneration: Int { historyGeneration }

    // Compare only the searchable part of the latest turn, and only when a
    // directory is visible. Tool events and streamed deltas don't reload the index.
    struct DirectoryStamp: Equatable {
        let loadedCount: Int
        let latestCount: Int
        let latestID: String?
        let latestStatus: String?
        let messages: [TurnItem]
        let revision: String?
        let updatedAt: Double?
        let partial: Bool
    }

    var directoryStamp: DirectoryStamp? {
        guard let detail, detail.thread.id == selectedThreadID else { return nil }
        let latest = searchReturnDetail ?? detail
        let last = latest.turns.last
        let final = last?.finalAnswerIndex
        let messages = (last?.items ?? []).enumerated().compactMap { index, item in
            item.type == "userMessage" || index == final ? item : nil
        }
        let running = last.map(isTurnInProgress) ?? active
        return DirectoryStamp(loadedCount: cachedOlderTurns.count + detail.turns.count,
            latestCount: latest.turns.count, latestID: last?.id, latestStatus: last?.status, messages: messages,
            revision: running ? nil : latest.thread.syncRevision,
            updatedAt: running ? nil : latest.thread.updatedAt,
            partial: searchReturnDetail != nil || detail.hasMoreBefore == true)
    }
    var directoryHistory: [CloudexTurn] {
        guard let detail, detail.thread.id == selectedThreadID else { return [] }
        let loaded = cachedOlderTurns + detail.turns
        guard let latest = searchReturnDetail else { return loaded }
        let ids = Set(latest.turns.map(\.id))
        return loaded.filter { !ids.contains($0.id) } + latest.turns
    }

    func loadMessageIndex(threadID: String, query: String) async throws -> MessageIndexResponse {
        guard threadID == selectedThreadID else { throw CancellationError() }
        let generation = threadOpenGeneration
        let history = historyGeneration
        let params = query.isEmpty ? [] : [URLQueryItem(name: "q", value: query)]
        let page: MessageIndexResponse = try await routedGet(client.threadPath(threadID, action: "message-index"), query: params)
        guard threadID == selectedThreadID, generation == threadOpenGeneration, history == historyGeneration else {
            throw CancellationError()
        }
        return MessageIndexResponse(data: page.data.filter { !wasRemoved($0.id, in: $0.turnId) }, query: page.query)
    }

    func searchConversationMessages(_ query: String) async -> [ConversationSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let generation = connectionGeneration
        let response: ConversationSearchResponse? = try? await routedGet(
            "/api/search/messages", query: [URLQueryItem(name: "q", value: trimmed)])
        guard generation == connectionGeneration, !Task.isCancelled else { return [] }
        return response?.data.filter { $0.threadId != selectedThreadID || !wasRemoved($0.messageId, in: $0.turnId) } ?? []
    }

    func requestMessageJump(threadID: String, messageID: String, turnID: String, query: String) {
        pendingMessageJump = PendingMessageJump(
            threadID: threadID,
            messageID: messageID,
            turnID: turnID,
            query: query
        )
    }

    func requestUnreadJump(threadID: String, turnID: String) {
        guard !isReadOnlyViewer, !threadID.isEmpty, !turnID.isEmpty else { return }
        pendingMessageJump = PendingMessageJump(threadID: threadID, messageID: nil, turnID: turnID, query: "")
    }

    func clearMessageJumpRequest() {
        pendingMessageJump = nil
    }

    func attach(_ file: RemoteFileEntry) {
        guard !isReadOnlyConversation, !attachedFiles.contains(where: { $0.path == file.path }) else { return }
        attachedFiles.append(file)
    }

    func attachPhoneImage(_ data: Data) async -> Bool {
        guard !isReadOnlyConversation else { return false }
        guard data.count <= CloudexPhoto.maximumBytes else {
            status = cloudexLocalized("图片超过 10 MB")
            return false
        }
        let generation = connectionGeneration
        let open = threadOpenGeneration
        let uploadClient = client
        let uploadThread = selectedThreadID
        do {
            let file = try await uploadClient.uploadImage(data)
            _ = await AttachmentImageCache.prepare(data, path: file.path, server: uploadClient.cacheScope)
            guard generation == connectionGeneration, open == threadOpenGeneration, uploadThread == selectedThreadID,
                  !Task.isCancelled, !isReadOnlyConversation else { return false }
            attach(file)
            return true
        } catch {
            guard generation == connectionGeneration, open == threadOpenGeneration, !Task.isCancelled else { return false }
            status = cloudexLocalized("上传图片失败：%@", error.localizedDescription)
            return false
        }
    }

    func removeAttachment(_ file: RemoteFileEntry) {
        attachedFiles.removeAll { $0.path == file.path }
    }

    func selectModel(_ modelID: String) {
        guard let model = modelsForSelectedProvider.first(where: { $0.identifier == modelID }) else { return }
        modelSelectionIsManual = true
        setModel(model, effort: selectedModelID == modelID ? selectedEffortID : nil)
    }

    func selectAgentProvider(_ provider: AgentProvider) {
        guard !isReadOnlyViewer, provider != selectedAgentProvider, hostAgentProviders?.contains(provider) != false else { return }
        selectedAgentProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: "cloudex.agentProvider")
        if selectedThread?.agentProvider != provider {
            startNewChat(projectCWD: selectedProjectCWD)
        } else {
            applyConversationModel(selectedThread, reset: true)
        }
    }

    func selectEffort(_ effortID: String) {
        guard availableEfforts.contains(where: { $0.reasoningEffort == effortID }) else { return }
        modelSelectionIsManual = true
        selectedEffortID = effortID
    }

    private func supportsServiceTier(_ id: String) -> Bool {
        let tiers = availableServiceTiers
        return !tiers.isEmpty && (id == "default" || tiers.contains { $0.id == id })
    }

    func selectServiceTier(_ id: String) {
        guard id.isEmpty || supportsServiceTier(id) else { return }
        selectedServiceTierID = id
    }

    func selectCodexMode(_ mode: CodexExecutionMode) {
        codexMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "cloudex.codexMode")
    }

    func selectClaudeMode(_ mode: ClaudeExecutionMode) {
        claudeMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "cloudex.claudeMode")
    }

    private static let legacyPinKey = "cloudex.pinnedThreadIDs"
    private static let pinDefaults: UserDefaults = {
        #if DEBUG
        if usingLocalFixtures {
            let defaults = UserDefaults(suiteName: fixturePinSuite)!
            defaults.removePersistentDomain(forName: fixturePinSuite)
            return defaults
        }
        #endif
        return .standard
    }()
    private var pinStorageKey: String? {
        selectedServerProfileID.map { "\(Self.legacyPinKey).\($0)" }
    }

    private func restorePins() {
        guard !isReadOnlyViewer else { return }
        pinnedThreadIDs = Set(pinStorageKey.flatMap { Self.pinDefaults.stringArray(forKey: $0) } ?? [])
        pendingLegacyPins = Set(Self.pinDefaults.stringArray(forKey: Self.legacyPinKey) ?? [])
    }

    private func storePins(_ ids: Set<String>, key: String) {
        if ids.isEmpty { Self.pinDefaults.removeObject(forKey: key) }
        else { Self.pinDefaults.set(ids.sorted(), forKey: key) }
    }

    // Old pins have no host. Claim each one once, when a directory for the
    // selected host first supplies that root. Other hosts may still be offline.
    private func migrateLegacyPins() {
        guard !pendingLegacyPins.isEmpty, let key = pinStorageKey, !projects.isEmpty else { return }
        let roots = projects.lazy.flatMap(\.threads).filter { !$0.isSubagent }.map(\.id)
        let matched = pendingLegacyPins.intersection(roots)
        guard !matched.isEmpty else { return }
        pinnedThreadIDs.formUnion(matched)
        storePins(pinnedThreadIDs, key: key)
        guard Set(Self.pinDefaults.stringArray(forKey: key) ?? []) == pinnedThreadIDs else { return }
        pendingLegacyPins.subtract(matched)
        storePins(pendingLegacyPins, key: Self.legacyPinKey)
    }

    func isPinned(_ threadID: String) -> Bool {
        pinnedThreadIDs.contains(threadID)
    }

    func togglePinned(_ threadID: String, generation: Int) {
        guard !isReadOnlyViewer, generation == connectionGeneration,
              selectedServerProfileID != nil || Self.usingLocalFixtures,
              projects.lazy.flatMap(\.threads).contains(where: { $0.id == threadID && !$0.isSubagent }) else { return }
        if pinnedThreadIDs.contains(threadID) {
            pinnedThreadIDs.remove(threadID)
        } else {
            pinnedThreadIDs.insert(threadID)
        }
        if let key = pinStorageKey { storePins(pinnedThreadIDs, key: key) }
    }

    private var codexModePayload: [String: Any] {
        var payload: [String: Any] = [
            "sandbox": codexMode.sandbox,
            "approvalPolicy": codexMode.approvalPolicy,
            "approvalsReviewer": codexMode.approvalsReviewer,
            "sandboxPolicy": ["type": codexMode.sandboxPolicyType],
        ]
        if collaborationModes.contains(collaborationMode) { payload["collaborationMode"] = collaborationMode }
        return payload
    }

    private var collaborationPreferenceKey: String {
        "cloudex.collaboration.\(selectedServerProfileID ?? serverURL).\(selectedThreadID ?? "new")"
    }

    func selectCollaborationMode(_ mode: String) {
        guard collaborationModes.contains(mode) else { return }
        collaborationMode = mode
        UserDefaults.standard.set(mode, forKey: collaborationPreferenceKey)
    }

    func loadCollaborationModes() async {
        guard !isReadOnlyConversation else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-fixture") { collaborationModes = ["default", "plan"]; return }
        #endif
        let key = collaborationPreferenceKey
        collaborationMode = UserDefaults.standard.string(forKey: key) ?? "default"
        collaborationModes = []; collaborationModeError = nil
        guard selectedAgentProvider == .codex else { return }
        do {
            let result: CollaborationModesResponse = try await client.get("/api/collaboration-modes")
            guard key == collaborationPreferenceKey else { return }
            collaborationModes = result.data.compactMap(\.mode).filter { ["default", "plan"].contains($0) }
            if collaborationModes.isEmpty { collaborationModeError = cloudexLocalized("此主机不支持工作模式切换") }
        } catch {
            guard !Task.isCancelled, key == collaborationPreferenceKey else { return }
            collaborationModeError = cloudexLocalized("无法读取工作模式，请检查主机版本或连接")
        }
    }

    private var claudeModePayload: [String: Any] {
        ["claudePermissionMode": claudeMode.rawValue]
    }

    private var agentModePayload: [String: Any] {
        if selectedAgentProvider == .claude { return claudeModePayload }
        var payload = codexModePayload
        if supportsServiceTier(selectedServiceTierID) {
            payload["serviceTierForTurn"] = selectedServiceTierID
        }
        return payload
    }

    private func setModel(_ model: CodexModel?, effort: String?) {
        let id = model?.identifier ?? ""
        let supported = model?.supportedReasoningEfforts ?? []
        let nextEffort = supported.first { $0.id == effort }?.id
            ?? supported.first { $0.id == model?.defaultReasoningEffort }?.id
            ?? supported.first?.id ?? ""
        if !selectedServiceTierID.isEmpty && (selectedModelID != id || !supportsServiceTier(selectedServiceTierID)) {
            selectedServiceTierID = ""
        }
        if selectedModelID != id { selectedModelID = id }
        if selectedEffortID != nextEffort { selectedEffortID = nextEffort }
    }

    private var respondingApprovals: Set<String> = []
    // A response can be lost after the host has already acted. Reconcile with a read,
    // never replay the decision or transfer it to a replacement request.
    func recheckApproval(_ request: ApprovalRequest) async {
        guard ownsRequest(for: request.threadId), pendingApprovals.contains(request),
              approvalFailures[request.id] != nil else { return }
        let generation = connectionGeneration
        let revision = approvalEventRevision
        do {
            let result: ApprovalsResponse = try await routedGet("/api/approvals")
            guard generation == connectionGeneration, revision == approvalEventRevision,
                  pendingApprovals.contains(request) else { return }
            approvalEventRevision += 1
            pendingApprovals = result.data
            if pendingApprovals.contains(request) { approvalFailures[request.id] = nil }
        } catch {
            guard generation == connectionGeneration, pendingApprovals.contains(request) else { return }
            approvalFailures[request.id] = cloudexLocalized("核对失败。%@", error.localizedDescription)
        }
    }

    func respondToApproval(_ approval: ApprovalRequest, decision: ApprovalDecision, fromNotification: Bool = false) async {
        guard !isReadOnlyConversation, pendingApprovals.contains(approval),
              approvalFailures[approval.id] == nil,
              fromNotification ? approval.allowsQuickResponse : ownsRequest(for: approval.threadId) else { return }
        guard approval.supports(decision) else {
            status = cloudexLocalized("当前审批不支持这个选项")
            return
        }
        let generation = connectionGeneration
        let key = "\(generation)|\(approval.id)|\(approval.requestKey ?? "")"
        guard respondingApprovals.insert(key).inserted else { return }
        defer { respondingApprovals.remove(key) }
        do {
            var response = ["decision": decision.rawValue]
            response["requestKey"] = approval.requestKey
            let result: DecisionResponse = try await client.post(client.approvalPath(approval.id), json: response)
            guard result.ok else { throw APIClientError.invalidResponse }
            guard generation == connectionGeneration, pendingApprovals.contains(approval) else { return }
            approvalEventRevision += 1
            pendingApprovals.removeAll { $0 == approval }
            CloudexAppDelegate.notifications.removeApproval(approval.id)
            appendApprovalSystemMessage(approval: approval, decision: decision)
            switch decision {
            case .accept: status = cloudexLocalized("已允许本次操作")
            case .acceptForSession: status = decision.systemTitle
            case .decline: status = cloudexLocalized("已禁止操作")
            case .cancel: status = decision.systemTitle
            }
        } catch {
            guard generation == connectionGeneration, pendingApprovals.contains(approval) else { return }
            if let apiError = error as? APIClientError,
               case .server(409, _) = apiError {
                approvalEventRevision += 1
                pendingApprovals.removeAll { $0 == approval }
                status = cloudexLocalized("审批失败：%@", error.localizedDescription)
                if ownsRequest(for: approval.threadId) { localError = status }
                return
            }
            status = cloudexLocalized("尚未确认审批结果。%@", error.localizedDescription)
            approvalFailures[approval.id] = status
            CloudexAppDelegate.notifications.removeApproval(approval.id)
        }
    }

    func updateNotificationSettings(approvals: Bool, taskSuccess: Bool, taskFailure: Bool) {
        notifyApprovals = approvals
        notifyTaskSuccess = taskSuccess
        notifyTaskFailure = taskFailure
        let defaults = UserDefaults.standard
        defaults.set(approvals, forKey: "cloudex.notifyApprovals")
        defaults.set(taskSuccess, forKey: "cloudex.notifyTaskSuccess")
        defaults.set(taskFailure, forKey: "cloudex.notifyTaskFailure")
    }

    private func approvalDestination(for approval: ApprovalRequest, in projects: [CloudexProject]) -> (CloudexThread, String?)? {
        guard let id = approval.threadId else { return nil }
        for project in projects {
            if let root = project.threads.first(where: { !$0.isSubagent && ($0.id == id || $0.descendant(withID: id) != nil) }) {
                return (root, project.isNoProjectLike ? nil : project.cwd)
            }
        }
        return nil
    }

    private var activeEditors = Set<UUID>()
    private var deferredNavigation: (route: ConversationRoute, generation: Int, threadID: String?)?

    func beginEditing(_ id: UUID) { activeEditors.insert(id) }

    func endEditing(_ id: UUID) {
        activeEditors.remove(id)
        resumeDeferredNavigation()
    }

    private func resumeDeferredNavigation() {
        guard activeEditors.isEmpty, !isBusy, let request = deferredNavigation else { return }
        deferredNavigation = nil
        let generation = connectionGeneration
        Task { [weak self] in
            guard let self, self.connectionGeneration == generation,
                  self.threadOpenGeneration == request.generation, self.selectedThreadID == request.threadID,
                  self.resolvingTask == nil, self.threadNavigationRequest == nil else { return }
            await self.openFromSystem(request.route)
        }
    }

    private func deferIfEditing(_ route: ConversationRoute) -> Bool {
        guard isBusy || !activeEditors.isEmpty else { return false }
        deferredNavigation = (route, threadOpenGeneration, selectedThreadID)
        return true
    }

    private func freshApproval(id: String, key: String) async -> ApprovalRequest? {
        // A different request can be replayed by SSE during a cold start.
        // Recheck the list once if the two snapshots disagree. Never retry a decision.
        for _ in 0..<2 {
            let revision = approvalEventRevision
            guard let response: ApprovalsResponse = try? await routedGet("/api/approvals") else { return nil }
            if revision == approvalEventRevision {
                approvalEventRevision += 1
                pendingApprovals = response.data
                return response.data.first { $0.id == id && $0.requestKey == key }
            }
            guard let approval = response.data.first(where: { $0.id == id && $0.requestKey == key }) else { return nil }
            if pendingApprovals.contains(approval) { return approval }
        }
        return nil
    }

    // Only an explicit authenticated notification action enters this path.
    func handleApprovalDecision(id: String, key: String, profileID: String?, decision: ApprovalDecision) async {
        guard !isReadOnlyViewer, await loadProfilesIfNeeded(), let profile = activeServerProfile,
              profileID == nil || profileID == profile.id,
              let approval = await freshApproval(id: id, key: key) else { return }
        await respondToApproval(approval, decision: decision, fromNotification: true)
    }

    func openFromSystem(_ route: ConversationRoute) async {
        guard !isReadOnlyViewer else { return }
        let token = UUID()
        resolvingTask = token
        defer { if resolvingTask == token { resolvingTask = nil } }
        let opening = threadOpenGeneration
        guard !deferIfEditing(route), await loadProfilesIfNeeded(), let profile = activeServerProfile,
              route.profileID == nil || route.profileID == profile.id,
              resolvingTask == token, opening == threadOpenGeneration else { return }
        let generation = connectionGeneration
        var pendingReview: ApprovalRequest?
        if case let .review(id, key, _) = route {
            guard let approval = await freshApproval(id: id, key: key), resolvingTask == token else { return }
            pendingReview = approval
        }
        let revision = projectEventRevision
        // A cached row can outlive an archive or a change of account. Use a
        // fresh directory, or the newer push that arrived while reading it.
        guard let response: ProjectsResponse = try? await routedGet("/api/projects"),
              generation == connectionGeneration, opening == threadOpenGeneration,
              resolvingTask == token, !Task.isCancelled, !deferIfEditing(route) else { return }
        if revision == projectEventRevision, !acceptDirectoryScope(response.directoryScope) { return }
        let current = revision == projectEventRevision ? response.data : projects
        let destination: (CloudexThread, String?)?
        switch route {
        case .review:
            guard let pendingReview, pendingApprovals.contains(pendingReview) else { return }
            destination = approvalDestination(for: pendingReview, in: current)
        case .task(let target):
            destination = target.resolve(on: selectedServerProfileID, in: current)
        }
        guard let (root, cwd) = destination else { return }
        clearMessageJumpRequest()
        threadNavigationRequest = ThreadNavigationRequest(threadID: root.id, showLatest: true)
        if selectedThreadID != root.id || selectedAgentProvider != root.agentProvider {
            await openThread(root, projectCWD: cwd)
        } else {
            await restoreLatestWindow()
        }
    }

    // An upstream account can change while the phone is asleep. The random
    // directory scope is identical on HTTP and SSE, including a reconnect.
    private func acceptDirectoryScope(_ scope: UUID?) -> Bool {
        if directoryScope == scope { return true }
        if directoryScope == nil, projects.isEmpty, taskSyncTime == nil, selectedThreadID == nil {
            directoryScope = scope
            return true
        }
        // Retire callbacks, open pages and menus together. Preserve drafts,
        // pins and unsent messages using the existing profile switch path.
        let profile = activeServerProfile
        // Reconnect to the endpoint that supplied this scope. Resetting to a
        // slower primary could bounce between two different controllers.
        let address = serverURL
        selectProfile(profile)
        if connectionCandidates.contains(address) { serverURL = address }
        directoryScope = scope
        if !isReadOnlyViewer, let profile {
            conversationCache.saveProjects([], profileID: profile.id, scope: scope)
            if started && isForeground { startSelectedProfileInBackground() }
        }
        return false
    }

    private func applyProjects(_ value: [CloudexProject]) {
        let firstSnapshot = taskSyncTime == nil
        taskSyncTime = Date()
        scheduleTaskSnapshot()
        if projects != value {
            if readStates.monitoring {
                // A separate desktop process can finish a turn through local
                // history alone. Ignore token-sized updates to running roots.
                let active = Set(projects.lazy.flatMap(\.threads).filter(\.isActive).map(\.id))
                if projects.reduce(0, { $0 + $1.threads.count }) != value.reduce(0, { $0 + $1.threads.count })
                    || value.lazy.flatMap(\.threads).contains(where: { !$0.isActive && active.contains($0.id) }) {
                    readStates.invalidate()
                }
            }
            projects = value
        } else if !firstSnapshot { return }
        if !isReadOnlyViewer {
            conversationCache.saveProjects(value, profileID: selectedServerProfileID ?? "default", scope: directoryScope)
        }
        if !isCreatingNew, let selectedProjectCWD, !value.contains(where: { $0.cwd == selectedProjectCWD }) {
            self.selectedProjectCWD = nil
        }
    }

    private func scheduleTaskSnapshot() {
        guard Self.includesExtensions, taskSyncTime != nil, !taskSnapshotScheduled, !isReadOnlyViewer, !Self.usingLocalFixtures else { return }
        taskSnapshotScheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.taskSnapshotScheduled = false
            self.updateCurrentTaskSnapshot()
        }
    }

    private var currentWork: CurrentWork {
        CurrentWork(projects: projects, requests: waitingThreadIDs, selected: selectedThreadID)
    }

    private func updateCurrentTaskSnapshot() {
        // An offline navigation changes the preferred task, never the clock.
        guard let profile = activeServerProfile, let taskSyncTime else { return }
        let work = currentWork
        let target = TaskDestination(profileID: profile.id, thread: work.preferred)
        let url = target.flatMap { widgetLinks.url(for: $0) }
        let title = String((work.preferred?.title ?? "").prefix(160))
        if let existing = CurrentTaskSnapshot.load(), existing.title == title, existing.openURL == url,
           existing.hostName == serverProfileTitle, existing.activeCount == work.running,
           existing.waitingCount == work.waiting, abs(existing.updatedAt.timeIntervalSince(taskSyncTime)) < 900 { return }
        let snapshot = CurrentTaskSnapshot(hostName: serverProfileTitle, title: title,
                                           activeCount: work.running, updatedAt: taskSyncTime,
                                           waitingCount: work.waiting, openURL: url)
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults(suiteName: CloudexShared.groupID)?.set(data, forKey: "currentTask")
            WidgetCenter.shared.reloadTimelines(ofKind: "CloudexCurrentTask")
        }
    }

    private var selectedThreadNeedsRefresh: Bool {
        guard let snapshot = selectedThreadSnapshot else { return false }
        // The agent sheet already reads the live tree. A child-only update
        // should not fetch, parse and render its parent's entire latest page.
        let current = searchReturnDetail?.thread ?? selectedThread
        return snapshot.isActive != active ||
            snapshot.status?.activeFlags != current?.status?.activeFlags ||
            (snapshot.model != nil && snapshot.model != current?.model) ||
            (snapshot.reasoningEffort != nil && snapshot.reasoningEffort != current?.reasoningEffort) ||
            (snapshot.syncRevision?.isEmpty == false && snapshot.syncRevision != current?.syncRevision) ||
            (snapshot.updatedAt ?? 0) > (current?.updatedAt ?? 0)
    }

    private func connectGlobalStream() {
        guard isForeground else { return }
        do {
            let generation = connectionGeneration
            let request = try client.eventStreamRequest("/api/events", queryItems: [URLQueryItem(name: "view", value: "mobile")])
            globalSSE.onOpen = { [weak self] in
                Task { @MainActor in
                    guard self?.connectionGeneration == generation else { return }
                    self?.status = cloudexLocalized("已连接 · 实时同步")
                    self?.readStates.invalidate(reset: true)
                    if self?.isReadOnlyViewer != true { await self?.loadMessageQueue() }
                }
            }
            globalSSE.onEvent = { [weak self] event in
                MainActor.assumeIsolated {
                    guard self?.connectionGeneration == generation else { return }
                    self?.handleGlobalEvent(event)
                }
            }
            globalSSE.onDisconnect = { [weak self] message in
                Task { @MainActor in
                    guard self?.connectionGeneration == generation else { return }
                    self?.readStates.invalidate(reset: true)
                    self?.status = message.contains("401") ? cloudexLocalized("实时总线认证失败：请确认 Token") : cloudexLocalized("实时总线断开：%@", message)
                }
            }
            globalSSE.start(request)
        } catch {
            status = cloudexLocalized("实时总线启动失败：%@", error.localizedDescription)
        }
    }

    private func connectThreadStream(threadID: String) {
        guard isForeground, selectedThreadID == threadID else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-cache-regression") { return }
        #endif
        threadSSE.stop()
        lastThreadEventID = 0
        threadStreamReplaying = true
        threadReplayIsIncremental = false
        replayedMessageText = [:]
        do {
            let generation = connectionGeneration
            let openGeneration = threadOpenGeneration
            let lease = ThreadStreamLease(threadID: threadID)
            let request = try lease.request(using: client)
            threadLease = lease
            threadSSE.onEvent = { [weak self] event in
                MainActor.assumeIsolated {
                    guard self?.connectionGeneration == generation, self?.threadOpenGeneration == openGeneration else { return }
                    self?.handleThreadEvent(event, expectedThreadID: threadID)
                }
            }
            threadSSE.onOpen = { [weak self] in
                MainActor.assumeIsolated {
                    guard self?.connectionGeneration == generation, self?.threadOpenGeneration == openGeneration else { return }
                    self?.syncDiagnostics.objectWillChange.send()
                    self?.threadStreamReplaying = true
                    self?.threadReplayIsIncremental = self?.threadSSE.lastEventID != nil
                    if self?.threadReplayIsIncremental != true { self?.replayedMessageText = [:] }
                    self?.replayNeedsRefresh = false
                }
            }
            threadSSE.onDisconnect = { [weak self] message in
                Task { @MainActor in
                    guard self?.connectionGeneration == generation,
                          self?.threadOpenGeneration == openGeneration,
                          self?.selectedThreadID == threadID else { return }
                    self?.status = message.contains("401") ? cloudexLocalized("实时订阅认证失败：请确认 Token") : cloudexLocalized("实时连接断开：%@", message)
                }
            }
            threadSSE.start(request)
        } catch {
            status = cloudexLocalized("实时订阅启动失败：%@", error.localizedDescription)
        }
    }

    private func handleGlobalEvent(_ event: SSEEvent) {
        if event.name == "ready" {
            struct Session: Decodable { var directoryScope: UUID? }
            guard let session = try? JSONDecoder().decode(Session.self, from: event.data) else { return }
            let first = directoryScope == nil && session.directoryScope != nil
            if acceptDirectoryScope(session.directoryScope), first, !isReadOnlyViewer {
                Task { [weak self] in await self?.restoreProjectsIfNeeded() }
            }
            return
        }
        if event.name == "readStates/changed" {
            let value = try? JSONSerialization.jsonObject(with: event.data) as? [String: Bool]
            let reset = value?["reset"] == true
            if reset { projectEventRevision += 1 }
            readStates.invalidate(reset: reset)
            return
        }
        if isReadOnlyViewer && (event.name.hasPrefix("approval/") || event.name.hasPrefix("input/") || event.name == "queue/changed") { return }
        if event.name.hasPrefix("input/") { inputEventRevision += 1 }
        if event.name == "queue/changed",
           let object = (try? JSONSerialization.jsonObject(with: event.data)) as? [String: Any],
           object["threadId"] as? String == selectedThreadID,
           let snapshot = try? JSONDecoder().decode(MessageQueueSnapshot.self, from: event.data) {
            acceptQueue(snapshot, key: queueStorageKey)
            return
        }
        if event.name == "input/requested",
           let input = try? JSONDecoder().decode(InputRequest.self, from: event.data) {
            // A replay must not reopen a question the user set aside. A replacement
            // may belong to another thread even when it has the same RPC id.
            guard !pendingInputs.contains(input) else { return }
            pendingInputs = pendingInputs.filter { $0.id != input.id } + [input]
            if presentedInput?.id == input.id { presentedInput = nil }
            if input.blocksTask && presentedInput == nil && ownsRequest(for: input.threadId) {
                presentedInput = input
            }
            return
        }
        if event.name == "input/resolved",
           let object = (try? JSONSerialization.jsonObject(with: event.data)) as? [String: Any],
           let id = object["id"] as? String {
            let key = object["requestKey"] as? String
            pendingInputs.removeAll { $0.id == id && (key == nil || key == $0.requestKey) }
            if presentedInput?.id == id, key == nil || key == presentedInput?.requestKey { presentedInput = nil }
            return
        }
        if event.name == "approval/requested",
           let approval = try? JSONDecoder().decode(ApprovalRequest.self, from: event.data) {
            // Reconnect replays pending requests. Do not turn a lost receipt into a second decision.
            if pendingApprovals.contains(approval) {
                if approvalFailures[approval.id] != nil { return }
            } else {
                approvalEventRevision += 1
                pendingApprovals = pendingApprovals.filter { $0.id != approval.id } + [approval]
            }
            guard !isReadOnlyViewer else { return }
            // Auto-review is performed by Codex. A request reaching the
            // phone still needs a human decision, even after a mode change.
            CloudexAppDelegate.notifications.scheduleApproval(approval, profileID: selectedServerProfileID)
            status = cloudexLocalized("Codex 正在等待审批")
            return
        }
        if event.name == "approval/resolved",
           let resolved = try? JSONDecoder().decode(ApprovalResolvedEvent.self, from: event.data) {
            if let key = resolved.requestKey ?? resolved.approval?.requestKey,
               pendingApprovals.contains(where: { $0.id == resolved.id && $0.requestKey != key }) { return }
            approvalEventRevision += 1
            let approval = resolved.approval ?? pendingApprovals.first { $0.id == resolved.id }
            let threadID = resolved.threadId ?? approval?.threadId
            if let rawDecision = resolved.decision,
               let decision = ApprovalDecision(rawValue: rawDecision) {
                if let approval {
                    appendApprovalSystemMessage(approval: approval, decision: decision)
                } else {
                    appendApprovalSystemMessage(
                        approvalID: resolved.id,
                        threadID: threadID,
                        decision: decision,
                        requestedAt: nil
                    )
                }
            }
            pendingApprovals.removeAll { $0.id == resolved.id }
            if !isReadOnlyViewer { CloudexAppDelegate.notifications.removeApproval(resolved.id) }
            return
        }
        if event.name == "threads/changed",
           let snapshot = try? JSONDecoder().decode(ProjectSnapshot.self, from: event.data) {
            guard acceptDirectoryScope(snapshot.directoryScope) else { return }
            if snapshot.reason != "replay" { projectEventRevision += 1 }
            applyProjects(snapshot.projects)
            if let selectedThreadID, selectedThreadNeedsRefresh { reloadAfterEvent(selectedThreadID, notice: .directory) }
        }
    }

    private var respondingInputs: Set<String> = []

    func respondToInput(_ input: InputRequest, response: [String: Any]) async throws {
        guard ownsRequest(for: input.threadId), pendingInputs.contains(input) else { throw CancellationError() }
        guard input.canRespond, let key = input.requestKey else { throw APIClientError.invalidResponse }
        guard respondingInputs.insert(key).inserted else { throw CancellationError() }
        defer { respondingInputs.remove(key) }
        let generation = connectionGeneration
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        let encoded = input.id.addingPercentEncoding(withAllowedCharacters: allowed) ?? input.id
        var payload = response
        payload["requestKey"] = key
        let result: DecisionResponse = try await client.post("/api/inputs/\(encoded)/respond", json: payload)
        guard result.ok else { throw APIClientError.invalidResponse }
        guard generation == connectionGeneration, pendingInputs.contains(input) else { return }
        inputEventRevision += 1
        pendingInputs.removeAll { $0 == input }
        if presentedInput == input { presentedInput = nil }
    }

    private func appendApprovalSystemMessage(approval: ApprovalRequest, decision: ApprovalDecision) {
        guard let threadID = approval.threadId, !threadID.isEmpty else { return }
        let turnID = approval.turnId ?? activeTurnNotificationKeys[threadID]
        if approval.threadId == selectedThreadID, let turnID {
            let id = approval.receiptId ?? "approval-\(approval.id)-\(decision.rawValue)"
            guard !wasRemoved(id, in: turnID) else { return }
            let existingIndex = liveIndex(id, turnID: turnID)
            let createdAt = existingIndex.flatMap { liveMessages[$0].createdAt } ?? nextLiveCreatedAt()
            let message = ChatMessage(
                id: id,
                role: .execution,
                text: approvalConfirmationText(approval: approval, decision: decision),
                executionStatus: [.decline, .cancel].contains(decision) ? "declined" : "completed",
                executionKind: "approval",
                createdAt: createdAt,
                threadID: approval.threadId,
                sourceTurnID: turnID
            )
            systemMessages.removeAll { $0.id == id }
            if let existingIndex {
                liveMessages[existingIndex] = message
            } else {
                liveMessages.append(message)
            }
            return
        }
        appendApprovalSystemMessage(
            approvalID: approval.id,
            receiptID: approval.receiptId,
            threadID: approval.threadId,
            decision: decision,
            requestedAt: approval.requestedAt,
            text: approvalConfirmationText(approval: approval, decision: decision)
        )
    }

    private func appendApprovalSystemMessage(
        approvalID: String,
        receiptID: String? = nil,
        threadID: String?,
        decision: ApprovalDecision,
        requestedAt: Double?,
        text: String? = nil
    ) {
        guard let threadID, !threadID.isEmpty else { return }
        let id = receiptID ?? "approval-\(approvalID)-\(decision.rawValue)"
        systemMessages.removeAll { $0.id == id }
        systemMessages.append(ChatMessage(
            id: id,
            role: .execution,
            text: text ?? decision.systemTitle,
            executionStatus: [.decline, .cancel].contains(decision) ? "declined" : "completed",
            executionKind: "approval",
            createdAt: normalizedTimestamp(requestedAt) ?? Date().timeIntervalSince1970,
            threadID: threadID
        ))
    }

    private func approvalConfirmationText(approval: ApprovalRequest, decision: ApprovalDecision) -> String {
        var details: [String] = []
        if let reason = approval.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            details.append(cloudexLocalized("说明：%@", reason))
        }
        if let context = approval.networkApprovalContext, let host = context.host, !host.isEmpty {
            let scheme = context.protocolName.map { "\($0)://" } ?? ""
            let port = context.port.map { ":\($0)" } ?? ""
            details.append(cloudexLocalized("网络：%@", scheme + host + port))
        }
        if let permissionSummary = approval.displayedPermissions, !permissionSummary.isEmpty {
            details.append(cloudexLocalized("权限：%@", permissionSummary))
        }
        if let command = approval.redactedCommand ?? approval.command, !command.isEmpty {
            details.append(cloudexLocalized(approval.isTerminalInput ? "终端输入：%@" : "命令：%@", command))
        }
        if let path = approval.grantRoot ?? approval.cwd, !path.isEmpty {
            details.append(cloudexLocalized("路径：%@", path))
        }
        guard !details.isEmpty else { return decision.systemTitle }
        return "\(decision.systemTitle)\n\(details.joined(separator: "\n"))"
    }

    private func normalizedTimestamp(_ value: Double?) -> Double? {
        guard let value, value > 0 else { return nil }
        return value > 10_000_000_000 ? value / 1000 : value
    }

    private func handleThreadEvent(_ event: SSEEvent, expectedThreadID: String) {
        guard selectedThreadID == expectedThreadID else { return }
        if event.name == "replay-start" {
            let replay = (try? JSONSerialization.jsonObject(with: event.data)) as? [String: Any]
            threadStreamReplaying = true
            threadReplayIsIncremental = replay?["resumed"] as? Bool == true
            if replay?["resetRequired"] as? Bool == true || !threadReplayIsIncremental {
                lastThreadEventID = 0
                replayedMessageText = [:]
            }
            return
        }
        if event.name == "replay-complete" {
            let replay = (try? JSONSerialization.jsonObject(with: event.data)) as? [String: Any]
            if let latest = replay?["latestEventId"] as? String ?? event.id {
                threadSSE.resume(after: latest)
                lastThreadEventID = Int(latest.split(separator: ":").last ?? "") ?? lastThreadEventID
            }
            threadStreamReplaying = false
            threadReplayIsIncremental = false
            if let latestDetail { removePersistedLiveMessages(from: latestDetail) }
            rebuildRenderedMessages()
            if supportsThreadGoal { threadGoalEvents.send(.refresh) }
            if replayNeedsRefresh || replay?["resetRequired"] as? Bool == true { reloadAfterEvent(expectedThreadID) }
            return
        }
        if event.name == "history/changed" {
            if let id = event.id.flatMap({ Int($0.split(separator: ":").last ?? "") }) {
                lastThreadEventID = max(lastThreadEventID, id)
            }
            reloadAfterEvent(expectedThreadID)
            return
        }
        if let id = event.id.flatMap({ Int($0.split(separator: ":").last ?? "") }) {
            guard id > lastThreadEventID else { return }
            lastThreadEventID = id
        }
        if event.name == "error" {
            let object = (try? JSONSerialization.jsonObject(with: event.data)) as? [String: Any]
            status = cloudexLocalized("实时订阅失败：%@", object?["message"] as? String ?? cloudexLocalized("未知错误"))
            return
        }
        guard event.name == "notification",
              let object = (try? JSONSerialization.jsonObject(with: event.data)) as? [String: Any],
              let method = object["method"] as? String else { return }
        let params = object["params"] as? [String: Any] ?? [:]
        guard (params["threadId"] as? String ?? expectedThreadID) == expectedThreadID else { return }
        let incomingItem = params["item"] as? [String: Any]
        let incomingTurn = params["turnId"] as? String ?? (params["turn"] as? [String: Any])?["id"] as? String
            ?? incomingItem?["turnId"] as? String
        let terminal = ["turn/completed", "turn/failed", "turn/interrupted", "turn/cancelled", "turn/canceled"].contains(method)
        if threadStreamReplaying && (terminal || method == "turn/started") {
            replayNeedsRefresh = true
            return
        }
        if terminal, let incomingTurn, let current = currentTurnID, incomingTurn != current { return }
        // Delayed final items and corrections still belong in the transcript.
        // A delayed start or partial update must not resurrect their turn.
        if let incomingTurn, finishedTurnIDs.contains(incomingTurn),
           terminal || method == "turn/started" || method == "item/started" || method.hasSuffix("/delta") ||
           method == "item/reasoning/summaryTextDelta" || method == "item/mcpToolCall/progress" { return }
        if method == "item/removed" {
            // The server sends a synthetic image notice for legacy clients,
            // followed by the source removal. Only the latter can hide text.
            if params["itemType"] as? String != "imageArtifact", let id = params["itemId"] as? String {
                removeHiddenItem(id, from: expectedThreadID, turnID: incomingTurn)
            }
            return
        }
        if let id = params["itemId"] as? String, wasRemoved(id, in: incomingTurn) { return }
        if let id = incomingItem?["id"] as? String,
           wasRemoved(id, in: incomingTurn, imageArtifact: incomingItem?["type"] as? String == "imageArtifact") { return }
        if method == "thread/goal/updated" || method == "thread/goal/cleared" {
            guard !threadStreamReplaying, goalThreadID == expectedThreadID,
                  params["threadId"] as? String == expectedThreadID else { return }
            if method == "thread/goal/cleared" {
                threadGoalEvents.send(.changed(nil))
            } else if let raw = params["goal"] as? [String: Any],
                      let data = try? JSONSerialization.data(withJSONObject: raw),
                      let goal = try? JSONDecoder().decode(ThreadGoal.self, from: data), goal.valid(for: expectedThreadID) {
                threadGoalEvents.send(.changed(goal))
            }
            return
        }
        if method == "thread/tokenUsage/updated" {
            if let currentTurnID, let incomingTurn, currentTurnID != incomingTurn { return }
            if !threadStreamReplaying, let usage = params["tokenUsage"] as? [String: Any],
               let data = try? JSONSerialization.data(withJSONObject: usage),
               let decoded = try? JSONDecoder().decode(CloudexUsage.self, from: data), displayedUsage != decoded {
                liveUsage = decoded
            }
            return
        }
        if method == "item/mcpToolCall/progress" || method == "item/reasoning/summaryTextDelta" {
            guard let id = params["itemId"] as? String, !threadStreamReplaying else { return }
            let thinking = method == "item/reasoning/summaryTextDelta"
            guard let update = params[thinking ? "delta" : "message"] as? String, !update.isEmpty else { return }
            var text: String
            if thinking {
                let part = params["summaryIndex"] as? Int ?? 0
                let key = TurnItemKey(turnID: incomingTurn, id: id)
                let previous = liveIndex(id, turnID: incomingTurn).map { liveMessages[$0].text } ?? ""
                let split = !previous.isEmpty && (summaryPartIndices[key] ?? 0) != part
                text = previous + (split ? "\n\n" : "") + update
                summaryPartIndices[key] = part
            } else {
                text = String(update.prefix(600))
            }
            upsertLiveExecution(item: ["id": id, "type": thinking ? "reasoning" : "mcpToolCall", "text": text],
                                turnID: incomingTurn, status: "inProgress")
            return
        }
        if method == "thread/reverted" {
            invalidateHistory(of: expectedThreadID)
            if pendingOutgoing?.executionStatus == "sent" { pendingOutgoing = nil }
            clearLiveMessages(keepingRemovals: true)
            liveRunning = false
            expandedProcessIDs = []
            pendingMessageJump = nil
            cachedOlderTurns = []
            searchReturnDetail = nil
            if let thread = selectedThread { detail = ThreadDetail(thread: thread, turns: []) }
            conversationLoadState = .loading
            if threadStreamReplaying { replayNeedsRefresh = true }
            else { reloadAfterEvent(expectedThreadID) }
            return
        }
        if ["thread/status/changed", "thread/metadata/updated", "thread/name/updated", "thread/archived",
            "thread/unarchived", "turn/moderationMetadata"].contains(method) {
            if threadStreamReplaying { replayNeedsRefresh = true }
            else { reloadAfterEvent(expectedThreadID) }
            return
        }
        if !threadStreamReplaying { threadEventRevision += 1 }

        if ["item/started", "item/completed", "item/updated"].contains(method),
           let item = params["item"] as? [String: Any], let raw = item["attachments"],
           let data = try? JSONSerialization.data(withJSONObject: raw),
           let attachments = try? JSONDecoder().decode([MessageAttachment].self, from: data), !attachments.isEmpty {
            let turnID = liveTurnID(from: params, item: item, threadID: expectedThreadID)
            let id = item["id"] as? String ?? "\(turnID ?? expectedThreadID)-images"
            let artifact = item["type"] as? String == "imageArtifact"
            guard !wasRemoved(id, in: incomingTurn, imageArtifact: artifact) else { return }
            // A tool starts as X and publishes its result as X-images. Finish
            // the corresponding row even if the final event only carries media.
            if method == "item/completed", artifact, id.hasSuffix("-images") {
                let source = String(id.dropLast("-images".count))
                if let index = liveIndex(source, turnID: turnID), liveMessages[index].role == .execution,
                   liveMessages[index].executionState == .running {
                    liveMessages[index].executionStatus = item["status"] as? String ?? "completed"
                }
            }
            let message = ChatMessage(id: id, role: .assistant, text: "", sourceTurnID: turnID,
                                      attachments: attachments, isImageArtifact: artifact)
            if let index = liveIndex(id, turnID: turnID) { liveMessages[index] = message }
            else { liveMessages.append(message) }
            if threadStreamReplaying { replayNeedsRefresh = true } else { reloadAfterEvent(expectedThreadID) }
            return
        }
        if method == "turn/started" {
            recordRunningTurn(incomingTurn, for: expectedThreadID)
            if !liveRunning { liveRunning = true }
            // Compaction resumes the same logical turn and can emit another
            // turn/started. Preserve everything already shown for that turn.
            localError = nil
        } else if method == "item/started" {
            let item = params["item"] as? [String: Any]
            let turnID = liveTurnID(from: params, item: item, threadID: expectedThreadID)
            if let item, isCompactionItem(item) {
                recordLiveCompaction(turnID: turnID)
                return
            }
            if let item, isLiveExecutionItem(item) {
                upsertLiveExecution(
                    item: item,
                    fallbackID: params["itemId"] as? String,
                    turnID: turnID,
                    status: "inProgress"
                )
                if !threadStreamReplaying && !liveRunning { liveRunning = true }
                return
            }
            guard let item, ["agentMessage", "plan"].contains(item["type"] as? String ?? "") else { return }
            if !threadStreamReplaying && !liveRunning { liveRunning = true }
            guard let itemID = item["id"] as? String else { return }
            beginLiveMessage(
                id: itemID,
                turnID: turnID,
                text: liveText(from: item),
                phase: item["type"] as? String == "plan" ? "final_answer" : item["phase"] as? String
            )
        } else if method == "item/agentMessage/delta" || method == "item/plan/delta" {
            if !threadStreamReplaying && !liveRunning { liveRunning = true }
            guard let itemID = params["itemId"] as? String else { return }
            let turnID = liveTurnID(from: params, threadID: expectedThreadID)
            appendLiveDelta(id: itemID, turnID: turnID, delta: params["delta"] as? String ?? "")
            if method == "item/plan/delta", let index = liveIndex(itemID, turnID: turnID) {
                liveMessages[index].phase = "final_answer"
            }
        } else if method == "item/completed" || method == "item/updated" {
            let item = params["item"] as? [String: Any]
            let turnID = liveTurnID(from: params, item: item, threadID: expectedThreadID)
            if let item, isCompactionItem(item) {
                recordLiveCompaction(turnID: turnID)
                return
            }
            if let item, isLiveExecutionItem(item) {
                upsertLiveExecution(
                    item: item,
                    fallbackID: params["itemId"] as? String,
                    turnID: turnID,
                    status: item["status"] as? String ?? "completed"
                )
                return
            }
            guard let item, ["agentMessage", "plan"].contains(item["type"] as? String ?? "") else { return }
            let text = liveText(from: item)
            if let completedID = item["id"] as? String, !text.isEmpty {
                beginLiveMessage(id: completedID, turnID: turnID, text: text,
                    phase: item["type"] as? String == "plan" ? "final_answer" : item["phase"] as? String,
                    authoritative: method == "item/completed" && item["type"] as? String == "plan")
            }
        } else if method.lowercased().contains("compact") || method.lowercased().contains("compress") {
            recordLiveCompaction(turnID: liveTurnID(from: params, threadID: expectedThreadID))
        } else if terminal {
            let turnID = incomingTurn ?? currentTurnID
            if let turnID { finishedTurnIDs.insert(turnID) }
            activeTurnNotificationKeys.removeValue(forKey: expectedThreadID)
            liveRunning = false
            let turn = params["turn"] as? [String: Any]
            let result = method == "turn/completed" ? turn?["status"] as? String : String(method.dropFirst("turn/".count))
            if let errorText = notificationErrorText(params) {
                localError = errorText
                status = cloudexLocalized("任务失败：%@", errorText)
                notifyTaskResultOnce(threadID: expectedThreadID, params: params, success: false, detail: errorText)
            } else if let title = CloudexTurn.failureDescription(for: result) {
                localError = result == "failed" ? title : nil
                status = title
                notifyTaskResultOnce(threadID: expectedThreadID, params: params, success: false, detail: title)
            } else {
                localError = nil
                notifyTaskResultOnce(threadID: expectedThreadID, params: params, success: true)
            }
            reloadAfterTerminalEvent(expectedThreadID, turnID: turnID)
        }
    }

    private func invalidateHistory(of threadID: String) {
        historyGeneration += 1
        searchHistoryChanged.send(threadID)
        initialCacheLoadGeneration = nil
        cancelDetailRead()
        lastCachedConversation = nil
        conversationCache.invalidateThread(threadID: threadID, profileID: selectedServerProfileID ?? "default")
    }

    private func removeHiddenItem(_ id: String, from threadID: String, turnID: String? = nil) {
        guard removedTurnsByItem[id]?.contains(nil) != true,
              removedTurnsByItem[id, default: []].insert(turnID).inserted else { return }
        invalidateHistory(of: threadID)
        replayedMessageText = replayedMessageText.filter { !wasRemoved($0.key.id, in: $0.key.turnID) }
        summaryPartIndices = summaryPartIndices.filter { !wasRemoved($0.key.id, in: $0.key.turnID) }
        liveMessages.removeAll { message in
            wasRemoved(message.id, in: message.sourceTurnID, imageArtifact: message.isLiveArtifact)
        }
        if let jump = pendingMessageJump, jump.threadID == threadID, let messageID = jump.messageID,
           wasRemoved(messageID, in: jump.turnID) {
            pendingMessageJump = nil
        }
        for index in cachedOlderTurns.indices { stripRemovedItems(&cachedOlderTurns[index]) }
        if let current = detail { detail = filteringRemovedItems(current) }
        if let latest = searchReturnDetail { searchReturnDetail = filteringRemovedItems(latest) }
        checkpointConversation()
        if threadStreamReplaying { replayNeedsRefresh = true } else { reloadAfterEvent(threadID) }
    }

    private func notificationErrorText(_ params: [String: Any]) -> String? {
        let turn = params["turn"] as? [String: Any]
        let rawError = turn?["error"] ?? params["error"]
        if let text = rawError as? String, !text.isEmpty { return text }
        guard let error = rawError as? [String: Any] else { return nil }
        let message = error["message"] as? String ?? cloudexLocalized("任务执行失败")
        let code = error["codexErrorInfo"] ?? error["codex_error_info"] ?? error["code"] ?? error["type"]
        if let code = code as? String, !code.isEmpty { return message + "\n" + cloudexLocalized("错误代码：%@", code) }
        return message
    }

    private func notifyTaskResultOnce(
        threadID: String,
        params: [String: Any],
        success: Bool,
        detail: String? = nil
    ) {
        guard !isReadOnlyViewer, !threadStreamReplaying else { return }
        let turnID = params["turnId"] as? String
            ?? (params["turn"] as? [String: Any])?["id"] as? String
        let key = turnID
            ?? activeTurnNotificationKeys[threadID]
            ?? "thread-\(threadID)"
        guard sentTaskResultNotificationKeys.insert("\(threadID):\(key)").inserted else { return }
        guard let root = selectedThreadSnapshot ?? selectedThread, root.id == threadID,
              let target = TaskDestination(profileID: selectedServerProfileID, thread: root) else { return }
        CloudexAppDelegate.notifications.scheduleTaskResult(
            destination: target,
            title: root.title,
            success: success,
            detail: detail
        )
    }

    private func reloadAfterEvent(_ threadID: String, notice: HistoryNotice = .history) {
        scheduleCacheCheckpoint()
        // A directory snapshot can be checked against the completed GET. A
        // history hint carries no revision and always needs a fresh request.
        if pendingHistoryNotice == nil || notice == .history { pendingHistoryNotice = notice }
        scheduleHistoryRead(threadID)
    }

    private func scheduleHistoryRead(_ threadID: String) {
        guard let notice = pendingHistoryNotice, detailRequestInFlight == nil, eventReloadTask == nil else { return }
        if notice == .directory && !selectedThreadNeedsRefresh {
            pendingHistoryNotice = nil
            return
        }
        let openGeneration = threadOpenGeneration
        let connection = connectionGeneration
        let now = ContinuousClock.now
        // Coalesce near-simultaneous notices, then limit sustained bursts to ten reads per second.
        let batch = max(Duration.milliseconds(2), now.duration(to: nextEventRead ?? now))
        eventReloadTask = Task { [weak self] in
            try? await Task.sleep(for: batch)
            guard let self, !Task.isCancelled, self.selectedThreadID == threadID,
                  self.threadOpenGeneration == openGeneration, self.connectionGeneration == connection else { return }
            self.eventReloadTask = nil
            guard self.pendingHistoryNotice != nil, self.detailRequestInFlight == nil else { return }
            self.nextEventRead = ContinuousClock.now.advanced(by: .milliseconds(100))
            await self.loadThread(threadID, force: true)
        }
    }

    // Terminal persistence can lag by seconds. Its backoff must never hold
    // the regular event stream or swallow a write from the following turn.
    private func reloadAfterTerminalEvent(_ threadID: String, turnID terminalTurnID: String?) {
        checkpointConversation()
        terminalReloadTask?.cancel()
        let openGeneration = threadOpenGeneration
        let connection = connectionGeneration
        let previousRead = detailLoadGeneration
        terminalReloadTask = Task { [weak self] in
            guard let self else { return }
            let delays: [Duration] = [.milliseconds(100), .milliseconds(500), .seconds(1), .seconds(2)]
            for delay in delays {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, self.selectedThreadID == threadID,
                      self.threadOpenGeneration == openGeneration, self.connectionGeneration == connection else { return }
                if let running = self.currentTurnID, running != terminalTurnID { return }
                if self.detailLoadGeneration != previousRead {
                    if self.hasTerminalSnapshot(for: threadID, turnID: terminalTurnID) { break }
                    // Let a read started after completion finish before queuing another.
                    if self.detailRequestInFlight != nil && delay != delays.last { continue }
                }
                await self.loadThread(threadID, force: true)
                if self.hasTerminalSnapshot(for: threadID, turnID: terminalTurnID) { break }
            }
            if !Task.isCancelled { await self.refresh() }
        }
    }

    private func hasTerminalSnapshot(for threadID: String, turnID: String?) -> Bool {
        guard selectedThreadID == threadID,
              !liveRunning,
              latestDetail?.thread.isActive != true,
              let lastTurn = latestDetail?.turns.last,
              lastTurn.status != nil else { return false }
        return (turnID == nil || lastTurn.id == turnID) && !isTurnInProgress(lastTurn)
            && !liveMessages.contains { $0.role == .assistant && $0.phase != "commentary" && $0.sourceTurnID == lastTurn.id }
    }

    private func startPolling(threadID: String) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, let self, self.selectedThreadID == threadID else { return }
                guard self.active else { return }
                // Desktop-started turns can update the persisted session
                // without emitting notifications on this app-server stream.
                // Keep the selected conversation current with a snapshot
                // fallback. ContentView merges these rows without issuing a
                // scroll request when the user is not following the bottom.
                await self.loadThread(threadID, force: true)
            }
        }
    }

    deinit {
        cacheCheckpointTask?.cancel()
        pollTask?.cancel()
        globalSSE.stop()
        threadSSE.stop()
    }
}
