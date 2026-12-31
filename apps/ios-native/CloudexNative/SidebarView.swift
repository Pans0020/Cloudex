import SwiftUI
import Combine
import UIKit

// Home navigation does not subscribe to token-by-token conversation publications.
@MainActor
private final class HomeUpdates: ObservableObject {
    private var subscription: AnyCancellable?
    private var draftSubscription: AnyCancellable?
    private var draftLoad: Task<Void, Never>?
    @Published private(set) var draftIDs: Set<String>?
    private var filterInput: (projects: [CloudexProject], pinned: Set<String>, query: String, matches: Set<String>)?
    private var filtered: [CloudexProject] = []

    func observeDrafts(_ model: AppViewModel?) {
        draftSubscription = nil
        draftLoad?.cancel()
        draftIDs = nil
        guard let model else { return }
        let host = model.directoryGeneration
        draftSubscription = model.composerDraft.presenceChanged
            .debounce(for: .milliseconds(80), scheduler: RunLoop.main)
            .prepend(())
            .sink { [weak self, weak model] in
                guard let self, let model, model.directoryGeneration == host else { return }
                self.draftLoad?.cancel()
                self.draftLoad = Task { [weak self] in
                    let ids = await model.directoryDraftIDs()
                    guard !Task.isCancelled, model.directoryGeneration == host else { return }
                    if self?.draftIDs != ids { self?.draftIDs = ids }
                }
            }
    }

    func projects(_ projects: [CloudexProject], pinned: Set<String>, query: String, matches: Set<String>) -> [CloudexProject] {
        if let old = filterInput, old.projects == projects, old.pinned == pinned, old.query == query, old.matches == matches {
            return filtered
        }
        filterInput = (projects, pinned, query, matches)
        filtered = projects.compactMap { project in
            let threads = project.threads.filter { thread in
                !pinned.contains(thread.id) && (query.isEmpty || matches.contains(thread.id)
                    || [thread.title, thread.preview ?? "", thread.cwd ?? "", project.displayName]
                        .contains { $0.localizedCaseInsensitiveContains(query) })
            }.sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
            guard !threads.isEmpty else { return nil }
            return CloudexProject(id: project.id, name: project.name, cwd: project.cwd,
                threads: threads, updatedAt: project.updatedAt)
        }.sorted { lhs, rhs in
            if lhs.isNoProjectLike != rhs.isNoProjectLike { return !lhs.isNoProjectLike }
            return (lhs.updatedAt ?? 0) > (rhs.updatedAt ?? 0)
        }
        return filtered
    }
    init(_ model: AppViewModel) {
        subscription = Publishers.MergeMany([
            model.readStates.objectWillChange.eraseToAnyPublisher(),
            model.$projects.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$selectedAgentProvider.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$hostAgentProviders.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$resolvingTask.map { _ in () }.eraseToAnyPublisher(),
            model.$pinnedThreadIDs.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$serverProfiles.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$serverOverviews.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$selectedServerProfileID.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$selectedThreadID.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$selectedProjectCWD.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$isServerReachable.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$supportsThreadRename.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$supportsThreadUnarchive.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$supportsCLIThreadUnarchive.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$archivesLocally.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$pendingApprovals.map { $0.compactMap(\.threadId) }.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$pendingInputs.map { $0.compactMap(\.waitingThreadID) }.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$isRefreshing.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$isReadingProfiles.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$profileStorageError.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$pendingShares.map { _ in () }.eraseToAnyPublisher(),
            model.$threadNavigationRequest.map { _ in () }.eraseToAnyPublisher(),
            model.$models.map { _ in () }.eraseToAnyPublisher()
        ]).receive(on: RunLoop.main).sink { [weak self] in self?.objectWillChange.send() }
    }
}

private enum ConversationFilter: String {
    case all, pending, running, drafts, unread

    var label: String {
        switch self {
        case .all: "全部"
        case .pending: "待处理"
        case .running: "运行中"
        case .drafts: "有草稿"
        case .unread: "未读"
        }
    }

    var emptyTitle: String {
        switch self {
        case .all: "没有对话"
        case .pending: "没有待处理的对话"
        case .running: "没有运行中的对话"
        case .drafts: "没有草稿"
        case .unread: "没有未读对话"
        }
    }
}

// Only a root conversation appears in the directory. A request anywhere
// below it takes priority over running work, with one count per root.
private struct DirectoryActivity {
    var pending = Set<String>()
    var running = Set<String>()
    var drafts = Set<String>()
    var unread = Set<String>()
    var hasReadStates = false

    init(projects: [CloudexProject], requests: Set<String>, draftIDs: Set<String>?, states: [String: ThreadReadState]) {
        for project in projects {
            for thread in project.threads {
                switch thread.workStatus(requests: requests) {
                case .pending: pending.insert(thread.id)
                case .running: running.insert(thread.id)
                default: break
                }
                if draftIDs?.contains(thread.id) == true { drafts.insert(thread.id) }
                if thread.isCodexMain, let state = states[thread.id] {
                    hasReadStates = true
                    if state.isUnread { unread.insert(thread.id) }
                }
            }
        }
    }

    func ids(for filter: ConversationFilter) -> Set<String>? {
        switch filter {
        case .all: nil
        case .pending: pending
        case .running: running
        case .drafts: drafts
        case .unread: unread
        }
    }
}

struct CloudexRootView: View {
    let viewModel: AppViewModel
    @StateObject private var homeUpdates: HomeUpdates
    @Environment(\.scenePhase) private var scenePhase

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        _homeUpdates = StateObject(wrappedValue: HomeUpdates(viewModel))
    }
    @AppStorage("cloudex.lastOpenedThreadID") private var lastOpenedThreadID = ""
    @State private var navigationPath: [String] = []
    @State private var searchQuery = ""
    @State private var showingSettings = false
    @State private var presentingSharedItem: SharedItem?
    @FocusState private var searchFieldFocused: Bool
    @State private var searchMatches: [ConversationSearchMatch] = []
    @State private var searchRequest: Task<Void, Never>?
    @State private var isSearchingMessages = false
    @State private var expandedProjectIDs: Set<String> = []
    @State private var conversationFilter: ConversationFilter?
    @State private var showingHosts = false
    @State private var showShareAfterHosts = false
    @State private var directoryAction: DirectoryAction?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var iPadColumnVisibility: NavigationSplitViewVisibility = .all
    @State private var iPadPreferredCompactColumn: NavigationSplitViewColumn = .sidebar
    @State private var showingIPadDirectory = false
    @State private var iPadSelectedThreadRoute: String?
    @State private var restoredIPadSelection = false

    var body: some View {
        rootNavigation
        .task {
            await viewModel.start()
            await viewModel.loadModelsIfNeeded()
            await restoreIPadSelectionIfNeeded()
        }
        .onChange(of: navigationPath) { _, _ in
            // Do not leave the keyboard attached while transitioning to a chat.
            searchFieldFocused = false
        }
        .onChange(of: viewModel.directoryGeneration) { _, _ in
            // A remote account change can retire the directory on the same host.
            // The first profile binding does not advance the generation.
            directoryAction = nil
            if viewModel.threadNavigationRequest == nil {
                navigationPath = []
                iPadSelectedThreadRoute = nil
                restoredIPadSelection = false
                lastOpenedThreadID = ""
            }
            expandedProjectIDs = []
            conversationFilter = nil
            searchQuery = ""
            searchMatches = []
        }
        .onChange(of: viewModel.threadNavigationRequest) { _, request in
            guard let request else { return }
            directoryAction = nil
            lastOpenedThreadID = request.threadID
            if usesIPadLayout {
                restoredIPadSelection = true
                showingIPadDirectory = false
                iPadSelectedThreadRoute = request.threadID
                iPadPreferredCompactColumn = .detail
            } else {
                // The shared model has already switched to this fork. Replace
                // the old route so Back returns to the conversation directory.
                if navigationPath.isEmpty { navigationPath.append(request.threadID) }
                else { navigationPath[navigationPath.count - 1] = request.threadID }
            }
            viewModel.clearThreadNavigationRequest()
        }
        .onChange(of: viewModel.projects.isEmpty) { _, empty in
            if usesIPadLayout, !empty { Task { await restoreIPadSelectionIfNeeded() } }
        }
        .onChange(of: viewModel.resolvingTask) { _, task in
            if usesIPadLayout, task == nil { Task { await restoreIPadSelectionIfNeeded() } }
        }
        .onChange(of: viewModel.selectedThreadID) { old, new in
            // Replace the temporary route only while this composer is still
            // visible. Do not reopen a conversation after the user went back.
            if let new, old == nil {
                if usesIPadLayout, iPadSelectedThreadRoute?.hasPrefix("new-") == true {
                    iPadSelectedThreadRoute = new
                    lastOpenedThreadID = new
                } else if !usesIPadLayout, navigationPath.last?.hasPrefix("new-") == true {
                    navigationPath[navigationPath.count - 1] = new
                    lastOpenedThreadID = new
                }
            }
            // Selected threads can be archived directly from the iPad sidebar.
            if usesIPadLayout, let old, new == nil, iPadSelectedThreadRoute == old {
                iPadSelectedThreadRoute = nil
            }
        }
        .onChange(of: viewModel.selectedAgentProvider) { _, _ in
            searchMatches = []
            scheduleMessageSearch(searchQuery)
            directoryAction = nil
            conversationFilter = nil
            if usesIPadLayout { Task { await restoreIPadSelectionIfNeeded() } }
        }
        .onChange(of: conversationFilter != nil) { _, expanded in
            homeUpdates.observeDrafts(expanded ? viewModel : nil)
        }
        .onChange(of: searchFieldFocused) { _, focused in
            if focused { conversationFilter = nil }
        }
        .onChange(of: viewModel.pendingShares) { old, shares in
            guard presentingSharedItem == nil, !showingHosts, !showingSettings,
                  directoryAction == nil, !viewModel.serverProfiles.isEmpty else { return }
            let previous = Set(old.map(\.id))
            presentingSharedItem = shares.last { !previous.contains($0.id) }
        }
        .onChange(of: searchQuery) { _, query in
            if !query.isEmpty { conversationFilter = nil }
            searchMatches = []
            scheduleMessageSearch(query)
        }
        .onReceive(viewModel.searchHistoryChanged) { threadID in
            guard !searchQuery.isEmpty else { return }
            searchMatches.removeAll { $0.threadId == threadID }
            scheduleMessageSearch(searchQuery)
        }
        .onDisappear {
            searchRequest?.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: .cloudexOpenNotificationSettings)) { _ in
            showingSettings = true
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(isPresented: $showingSettings)
                .environmentObject(viewModel)
                .protectEdits(viewModel)
        }
        .sheet(item: $directoryAction) { action in
            DirectoryActionSheet(viewModel: viewModel, action: action)
                .protectEdits(viewModel)
        }
        .sheet(isPresented: $showingHosts, onDismiss: {
            if showShareAfterHosts {
                showShareAfterHosts = false
                presentingSharedItem = viewModel.pendingShares.last
            }
        }) {
            NavigationStack {
                List { serverOverviewSection }
                    .scrollContentBackground(.hidden)
                    .background(CloudexTheme.homeCanvas)
                    .navigationTitle("主机")
                    .navigationBarTitleDisplayMode(.inline)
                    .modifier(HostOverviewRefresh(model: viewModel))
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showingHosts = false }
                        }
                    }
            }
        }
        .sheet(item: $presentingSharedItem, onDismiss: {
            if usesIPadLayout { Task { await restoreIPadSelectionIfNeeded() } }
        }) { item in
            SharedDestinationSheet(item: item)
                .environmentObject(viewModel)
                .protectEdits(viewModel)
        }
    }

    private var usesIPadLayout: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    @ViewBuilder
    private var rootNavigation: some View {
        if usesIPadLayout && canBrowse {
            iPadNavigation
        } else {
            phoneNavigation
                .frame(maxWidth: usesIPadLayout ? 530 : .infinity)
                .frame(maxWidth: .infinity)
                .background(CloudexTheme.homeCanvas.ignoresSafeArea())
        }
    }

    private var phoneNavigation: some View {
        NavigationStack(path: $navigationPath) {
            workspaceList()
                .navigationDestination(for: String.self) { threadID in
                    ContentView(expectedThreadID: threadID)
                }
        }
    }

    private func workspaceList(windowed: Bool = false, bottomSafeArea: CGFloat = 0) -> some View {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !query.isEmpty
        let selection = searching || searchFieldFocused ? nil : conversationFilter
        let expanded = selection != nil
        let matches = matchesByThreadID
        let allProjects = viewModel.agentProjects
        let matchIDs = Set(matches.keys)
        let projects = expanded ? allProjects : homeUpdates.projects(allProjects, pinned: viewModel.pinnedThreadIDs,
                                                                    query: query, matches: matchIDs)
        let pinned = expanded ? [] : pinnedConversations(in: allProjects, query: query, matches: matchIDs)
        let activity = DirectoryActivity(projects: allProjects, requests: viewModel.waitingThreadIDs, draftIDs: homeUpdates.draftIDs,
                                         states: viewModel.readStates.rows)
        let readScope = viewModel.readStates.available && viewModel.isConnected && viewModel.selectedAgentProvider == .codex
            && scenePhase == .active && !allProjects.isEmpty ? viewModel.directoryGeneration : nil
        let recent = searching ? [] : recentConversations(in: projects, activity: activity, expanded: expanded)
        let filter = selection ?? .all
        let visible = activity.ids(for: filter).map { ids in recent.filter { ids.contains($0.id) } } ?? recent
        return List {
            Section {
                homeHeader
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 4, trailing: 0))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            if searching || searchFieldFocused || (projects.isEmpty && pinned.isEmpty) {
                archiveEntry
            }

            if !searching, !viewModel.serverProfiles.isEmpty, !viewModel.pendingShares.isEmpty {
                Button { presentingSharedItem = viewModel.pendingShares.last } label: {
                    pendingShareLabel
                }
                .buttonStyle(CloudexPressStyle())
                .workspaceRow()
            }

            if !recent.isEmpty {
                if expanded {
                    Section {
                        statusFilters(activity, total: recent.count, selected: filter)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        if viewModel.readStates.isStale {
                            Button { viewModel.readStates.invalidate(immediate: true) } label: {
                                Label("未读标记可能已过期，点此刷新", systemImage: "arrow.clockwise")
                                    .font(.footnote)
                                    .frame(minHeight: CloudexTheme.actionSize)
                            }
                            .buttonStyle(CloudexPressStyle())
                            .foregroundStyle(CloudexTheme.attention)
                            .accessibilityIdentifier("refresh-read-states")
                            .listRowBackground(Color.clear)
                        }
                    } header: {
                        recentHeading("全部对话", expanded: true)
                    }
                }
                Section {
                    if filter == .unread, viewModel.readStates.awaitingSnapshot {
                        if !viewModel.readStates.isStale {
                            ProgressView().accessibilityLabel("正在加载")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                    } else if visible.isEmpty { emptyFilter(filter) }
                    ForEach(visible) { entry in
                        conversationRow(entry, activity: activity, showProject: true)
                    }
                } header: {
                    if !expanded { recentHeading("最近对话", expanded: false) }
                }
            }

            if !pinned.isEmpty {
                Section {
                    ForEach(pinned) { entry in
                        conversationRow(entry, activity: activity, showProject: true, matches: matches[entry.id] ?? [])
                    }
                } header: {
                    if recent.isEmpty && !searching { recentHeading("置顶", expanded: false) }
                    else { homeHeading("置顶") }
                }
            }

            if !expanded && !projects.isEmpty {
                Section {
                    ForEach(projects) { project in
                        let open = searching || expandedProjectIDs.contains(project.id)
                        projectHeader(project, status: activity, expanded: open, searching: searching)
                            .workspaceRow(tint: open ? 0.115 : 0)
                        if open {
                            ForEach(project.threads) { thread in
                                conversationRow(.init(project: project, thread: thread), activity: activity,
                                                showProject: false, matches: matches[thread.id] ?? [])
                            }
                        }
                    }
                } header: {
                    homeHeading("项目", count: projects.count)
                }
            }

            if isSearchingMessages || ((viewModel.isRefreshing || viewModel.isReadingProfiles) && projects.isEmpty && pinned.isEmpty) {
                HStack {
                    Spacer()
                    ProgressView().accessibilityLabel("正在加载")
                    Spacer()
                }
                .listRowBackground(Color.clear)
            } else if projects.isEmpty && pinned.isEmpty {
                emptyHome(searching: searching)
                    .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(12)
        .contentMargins(.horizontal, CloudexTheme.edge, for: .scrollContent)
        .contentMargins(.top, 8, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(CloudexTheme.homeCanvas)
        .refreshable { await viewModel.refresh() }
        .task(id: readScope) {
            if let readScope { await viewModel.readStates.monitor(viewModel, generation: readScope) }
        }
        .onChange(of: activity.hasReadStates || viewModel.readStates.awaitingSnapshot) { _, available in
            if !available, conversationFilter == .unread { conversationFilter = .all }
        }
        .alert(cloudexLocalized("未读标记"), isPresented: Binding(
            get: { viewModel.readStates.notice != nil },
            set: { if !$0 { viewModel.readStates.notice = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: { Text(viewModel.readStates.notice ?? "") }
        .scrollDismissesKeyboard(.interactively)
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if canBrowse { conversationSearchBar(isWindowedIPad: windowed, bottomSafeArea: bottomSafeArea) }
        }
    }

    private func recentConversations(in projects: [CloudexProject], activity: DirectoryActivity,
                                     expanded: Bool) -> [DirectoryConversation] {
        func precedes(_ lhs: DirectoryConversation, _ rhs: DirectoryConversation) -> Bool {
            let left = lhs.thread, right = rhs.thread
            if activity.pending.contains(left.id) != activity.pending.contains(right.id) { return activity.pending.contains(left.id) }
            if activity.running.contains(left.id) != activity.running.contains(right.id) { return activity.running.contains(left.id) }
            return (left.updatedAt ?? 0) > (right.updatedAt ?? 0)
        }
        let rows = projects.lazy.flatMap { project in
            project.threads.lazy.map { DirectoryConversation(project: project, thread: $0) }
        }
        if expanded { return rows.sorted(by: precedes) }
        // Keep only the visible three. Strict comparisons preserve input order on ties.
        var top = [DirectoryConversation]()
        for row in rows {
            if top.count == 3 {
                guard precedes(row, top[2]) else { continue }
                top.removeLast()
            }
            top.insert(row, at: top.firstIndex { precedes(row, $0) } ?? top.endIndex)
        }
        return top
    }

    private func recentHeading(_ title: String, expanded: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if expanded {
                HStack(spacing: 0) {
                    ViewThatFits(in: .horizontal) {
                        Text(cloudexLocalized(title)).fixedSize(horizontal: true, vertical: false)
                        Text("对话").lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .font(.title3.bold())
                    .foregroundStyle(Color.primary)
                    .accessibilityLabel(cloudexLocalized(title))
                    .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                }
            } else {
                homeHeading(title)
            }
            if !searchFieldFocused {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        conversationFilter = expanded ? nil : .all
                    }
                } label: {
                    HStack(spacing: 4) {
                        if expanded && typeSize.isAccessibilitySize {
                            Image(systemName: "chevron.up").font(.body.weight(.semibold))
                        } else {
                            Text(cloudexLocalized(expanded ? "收起" : "查看全部"))
                                .font(.subheadline.weight(.medium))
                            if !typeSize.isAccessibilitySize {
                                Image(systemName: "chevron.down")
                                    .rotationEffect(.degrees(expanded ? 180 : 0))
                                    .font(.caption.weight(.semibold))
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .foregroundStyle(CloudexTheme.accent)
                    .frame(minWidth: CloudexTheme.actionSize, minHeight: CloudexTheme.actionSize)
                    .contentShape(Rectangle())
                }
                .buttonStyle(CloudexPressStyle())
                .accessibilityLabel(cloudexLocalized(expanded ? "收起" : "查看全部"))
                .accessibilityIdentifier("recent-toggle")
            }
        }
        .textCase(nil)
    }

    private func statusFilters(_ activity: DirectoryActivity, total: Int, selected: ConversationFilter) -> some View {
        let checkingUnread = selected == .unread && viewModel.readStates.awaitingSnapshot
        let showUnread = activity.hasReadStates || checkingUnread
        func choice(_ filter: ConversationFilter, allowWrap: Bool = false) -> some View {
            let count = activity.ids(for: filter)?.count ?? total
            let loading = (filter == .drafts && homeUpdates.draftIDs == nil) || (filter == .unread && checkingUnread)
            let active = selected == filter
            let label = cloudexLocalized(filter.label)
            return Button {
                conversationFilter = filter
            } label: {
                HStack(spacing: 4) {
                    // Move the whole button to another row before splitting a short label.
                    Text(label).fixedSize(horizontal: !allowWrap, vertical: true)
                    Text(loading ? "…" : String(count))
                        .monospacedDigit()
                        .foregroundStyle(active ? CloudexTheme.onAction : CloudexTheme.secondary)
                        .fixedSize()
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, minHeight: CloudexTheme.actionSize)
                .foregroundStyle(active ? CloudexTheme.onAction : Color.primary)
                .background(active ? CloudexTheme.accent : .clear,
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: active)
            }
            .buttonStyle(CloudexPressStyle())
            .disabled(loading)
            .accessibilityLabel(label)
            .accessibilityValue(loading ? cloudexLocalized("正在加载") : String(count))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("recent-filter-\(filter.rawValue)")
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                choice(.all)
                if showUnread { choice(.unread) }
                choice(.pending)
                choice(.running)
                choice(.drafts)
            }
            if showUnread {
                VStack(spacing: 4) {
                    HStack(spacing: 4) { choice(.all); choice(.unread); choice(.drafts) }
                    HStack(spacing: 4) { choice(.pending); choice(.running) }
                }
            }
            VStack(spacing: 4) {
                HStack(spacing: 4) { choice(.all); choice(.pending) }
                HStack(spacing: 4) { choice(.running); choice(.drafts) }
                if showUnread { choice(.unread) }
            }
            VStack(spacing: 4) {
                choice(.all, allowWrap: true)
                if showUnread { choice(.unread, allowWrap: true) }
                choice(.pending, allowWrap: true)
                choice(.running, allowWrap: true)
                choice(.drafts, allowWrap: true)
            }
        }
        .padding(4)
        .background(CloudexTheme.surface, in: RoundedRectangle(cornerRadius: CloudexTheme.panelRadius, style: .continuous))
        .sensoryFeedback(.selection, trigger: selected)
    }

    private func emptyFilter(_ filter: ConversationFilter) -> some View {
        VStack(spacing: 8) {
            Text(cloudexLocalized(filter.emptyTitle)).font(.headline)
            Button { conversationFilter = .all } label: {
                Text("显示全部对话").frame(minHeight: CloudexTheme.actionSize).contentShape(Rectangle())
            }
            .buttonStyle(CloudexPressStyle())
            .foregroundStyle(CloudexTheme.accent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .listRowBackground(Color.clear)
    }

    private func homeHeading(_ title: String, count: Int? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(cloudexLocalized(title)).font(.title3.bold()).foregroundStyle(Color.primary)
            if let count {
                Text("\(count)").font(.subheadline.weight(.medium).monospacedDigit()).foregroundStyle(CloudexTheme.secondary)
            }
            Spacer(minLength: 0)
        }
        .textCase(nil)
        .accessibilityAddTraits(.isHeader)
    }

    private var canBrowse: Bool {
        viewModel.isConnected || viewModel.activeServerProfile != nil || !viewModel.projects.isEmpty
    }

    private func emptyHome(searching: Bool) -> some View {
        VStack(spacing: 0) {
            if searching {
                CloudexEmptyState(symbol: "magnifyingglass", title: "没有找到匹配的对话",
                                  detail: "试试项目名、对话标题或消息中的关键词。")
            } else if let error = viewModel.profileStorageError {
                CloudexEmptyState(symbol: "lock", title: "未连接", detail: error)
                Button("重试") { Task { await viewModel.reconnect() } }.buttonStyle(.borderedProminent)
            } else if viewModel.isConnected {
                CloudexEmptyState(symbol: "bubble.left.and.text.bubble.right", title: "没有对话",
                                  detail: "新建对话后，会在这里显示。")
                Button("新对话") {
                    startConversation(in: nil)
                }.buttonStyle(.borderedProminent)
            } else if viewModel.activeServerProfile != nil {
                CloudexEmptyState(symbol: "wifi.exclamationmark", title: viewModel.serverProfileTitle,
                                  detail: "请下拉刷新，或检查服务器连接。")
                Button("重新连接") { Task { await viewModel.reconnect() } }.buttonStyle(.borderedProminent)
            } else {
                FirstConnectionView()
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var homeHeader: some View {
        let separateHost = usesIPadLayout || typeSize.isAccessibilitySize
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let mark = UIImage(named: "CloudexNotificationIcon.png") {
                    Image(uiImage: mark)
                        .renderingMode(.original)
                        .resizable()
                        .frame(width: CloudexTheme.iconSize, height: CloudexTheme.iconSize)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityHidden(true)
                }
                Text("Cloudex")
                    .font(.title.bold())
                    .tracking(-0.7)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityAddTraits(.isHeader)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if canBrowse && !separateHost { hostControl }
                Button { showingSettings = true } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: CloudexTheme.actionSize, height: CloudexTheme.actionSize)
                        .contentShape(Circle())
                }
                .buttonStyle(CloudexPressStyle())
                .liquidGlass(in: Circle(), interactive: true)
                .accessibilityLabel("打开设置")
            }
            if canBrowse && separateHost { hostControl }
            agentProviderSwitcher
        }
        .padding(.top, 4)
    }

    private var hostControl: some View {
        serverMenu
            .buttonStyle(CloudexPressStyle())
            .foregroundStyle(viewModel.isConnected ? CloudexTheme.accent : CloudexTheme.attention)
            .liquidGlass(in: Capsule(), interactive: true, tint: CloudexTheme.accent.opacity(0.035))
    }

    private var iPadNavigation: some View {
        GeometryReader { geometry in
            ZStack(alignment: .trailing) {
                NavigationSplitView(
                    columnVisibility: $iPadColumnVisibility,
                    preferredCompactColumn: $iPadPreferredCompactColumn
                ) {
                    workspaceList(
                        windowed: isWindowedIPad(for: geometry.size),
                        bottomSafeArea: geometry.safeAreaInsets.bottom
                    )
                        .toolbar(removing: .sidebarToggle)
                        .navigationSplitViewColumnWidth(
                            min: 290,
                            ideal: iPadSidebarWidth(for: geometry.size.width),
                            max: 360
                        )
                } detail: {
                    Group {
                        if let route = iPadSelectedThreadRoute {
                            NavigationStack {
                                ContentView(
                                    expectedThreadID: route,
                                    onToggleDirectory: { showingIPadDirectory = true },
                                    showsDirectoryButton: false
                                )
                                .id(route)
                            }
                            .navigationTitle(viewModel.navigationTitle)
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button { showingIPadDirectory = true } label: {
                                        Image(systemName: "list.bullet")
                                            .frame(width: 44, height: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .accessibilityLabel("打开侧边面板")
                                }
                            }
                            .toolbar(.visible, for: .navigationBar)
                        } else {
                            ContentUnavailableView(
                                cloudexLocalized("选择一个对话"),
                                systemImage: "bubble.left.and.bubble.right",
                                description: Text(cloudexLocalized("从左侧栏打开对话或创建新对话。"))
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .toolbar {
                        if horizontalSize == .regular {
                            ToolbarItem(placement: .topBarLeading) {
                                Button {
                                    withAnimation(reduceMotion ? nil : .default) {
                                        iPadColumnVisibility = iPadColumnVisibility == .detailOnly ? .all : .detailOnly
                                    }
                                } label: {
                                    Image(systemName: "sidebar.left")
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityIdentifier("workspace-sidebar-toggle")
                                .accessibilityLabel(cloudexLocalized(iPadColumnVisibility == .detailOnly ? "显示会话列表" : "隐藏会话列表"))
                            }
                        }
                    }
                }
                .navigationSplitViewStyle(.balanced)
                .environment(\.cloudexIsWindowedIPad, isWindowedIPad(for: geometry.size))
                .environment(\.cloudexBottomSafeArea, geometry.safeAreaInsets.bottom)

            }
            .sheet(isPresented: $showingIPadDirectory) {
                NavigationStack {
                    IPadConversationDirectoryView(
                        onSelect: { messageID, turnID, query in
                            requestIPadMessageJump(messageID: messageID, turnID: turnID, query: query)
                            showingIPadDirectory = false
                        },
                        onOpenPage: nil,
                        onClosePage: nil,
                        showsNavigationChrome: false
                    )
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                showingIPadDirectory = false
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .accessibilityLabel("关闭侧边面板")
                        }
                    }
                }
                .interactiveDismissDisabled(true)
                .presentationDragIndicator(.hidden)
            }
        }
    }

    private var pendingShareLabel: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.and.arrow.down")
                .frame(width: CloudexTheme.iconSize, height: CloudexTheme.iconSize)
                .accessibilityHidden(true)
            Text("待分享 \(viewModel.pendingShares.count)")
                .font(.body.weight(.medium))
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.semibold))
                .accessibilityHidden(true)
        }
        .foregroundStyle(CloudexTheme.accent)
        .padding(.horizontal, CloudexTheme.inset)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private var serverOverviewSection: some View {
        Section {
            if !viewModel.serverProfiles.isEmpty && !viewModel.pendingShares.isEmpty {
                Button {
                    showShareAfterHosts = true
                    showingHosts = false
                } label: {
                    pendingShareLabel
                }
                .buttonStyle(CloudexPressStyle())
                .workspaceRow()
                .accessibilityIdentifier("host-pending-shares")
            }
            ForEach(viewModel.serverProfiles) { profile in
                let overview = viewModel.serverOverview(for: profile.id)
                Button {
                    showingHosts = false
                    guard viewModel.selectedServerProfileID != profile.id else { return }
                    Task { await viewModel.switchToServerProfile(profile) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "server.rack")
                            .foregroundStyle(overview?.isOnline == true ? CloudexTheme.accent : CloudexTheme.secondary)
                            .frame(width: CloudexTheme.iconSize, height: CloudexTheme.iconSize)
                            .background(CloudexTheme.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name).font(.body.weight(.semibold))
                            Text(overview.map { host in
                                host.isOnline
                                    ? cloudexLocalized(
                                        "%lld 个项目 · %lld 个运行中 · %lld 个待处理",
                                        Int64(host.projects.count), Int64(host.work.running), Int64(host.work.waiting)
                                    )
                                    : cloudexLocalized("离线")
                            } ?? cloudexLocalized("检查中"))
                                .font(.footnote)
                                .foregroundStyle((overview?.work.waiting ?? 0) > 0 ? CloudexTheme.attention : CloudexTheme.secondary)
                            if let title = overview?.work.preferred?.title {
                                Text(title).font(.footnote).foregroundStyle(CloudexTheme.secondary).lineLimit(2)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if viewModel.selectedServerProfileID == profile.id {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(CloudexTheme.accent)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, CloudexTheme.inset)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(CloudexPressStyle())
                .workspaceRow()
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(viewModel.selectedServerProfileID == profile.id ? .isSelected : [])
            }
        }
    }

    private var serverMenu: some View {
        Menu {
            if viewModel.serverProfiles.isEmpty {
                Text("暂无已保存服务器")
            } else {
                ForEach(viewModel.serverProfiles) { profile in
                    Button {
                        Task { await viewModel.switchToServerProfile(profile) }
                    } label: {
                        Label(profile.name, systemImage: viewModel.selectedServerProfileID == profile.id ? "checkmark" : "server.rack")
                    }
                }
            }
            Divider()
            archiveEntry
            if !viewModel.serverProfiles.isEmpty {
                Button { showingHosts = true } label: {
                    Label("主机概览", systemImage: "desktopcomputer")
                }
            }
            Button {
                showingSettings = true
            } label: {
                Label("管理服务器", systemImage: "slider.horizontal.3")
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(viewModel.isConnected ? Color.green : Color.red)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(viewModel.isConnected ? viewModel.serverProfileTitle : cloudexLocalized("未连接"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: CloudexTheme.actionSize)
            .contentShape(Capsule())
        }
        .accessibilityLabel("切换服务器")
        .accessibilityValue(cloudexLocalized("%@，%@", viewModel.serverProfileTitle,
                                             cloudexLocalized(viewModel.isConnected ? "已连接" : "未连接")))
    }

    private func pinnedConversations(in projects: [CloudexProject], query: String, matches: Set<String>) -> [DirectoryConversation] {
        guard !viewModel.pinnedThreadIDs.isEmpty else { return [] }
        return projects
            .flatMap { project in
                project.threads.filter { viewModel.isPinned($0.id) }.map { DirectoryConversation(project: project, thread: $0) }
            }
            .filter { pinned in
                query.isEmpty
                        || matches.contains(pinned.thread.id)
                        || [
                            pinned.thread.title,
                            pinned.thread.preview ?? "",
                            pinned.thread.cwd ?? "",
                            pinned.project.displayName,
                        ].contains { $0.localizedCaseInsensitiveContains(query) }
            }
            .sorted { ($0.thread.updatedAt ?? 0) > ($1.thread.updatedAt ?? 0) }
    }

    private func requestIPadMessageJump(messageID: String, turnID: String, query: String) {
        guard let threadID = viewModel.selectedThreadID else { return }
        viewModel.requestMessageJump(
            threadID: threadID,
            messageID: messageID,
            turnID: turnID,
            query: query
        )
    }

    private func iPadSidebarWidth(for totalWidth: CGFloat) -> CGFloat {
        min(340, max(290, totalWidth * 0.36))
    }

    private func restoreIPadSelectionIfNeeded() async {
        guard usesIPadLayout, !restoredIPadSelection, iPadSelectedThreadRoute == nil,
              presentingSharedItem == nil, !viewModel.isCreatingNew, viewModel.resolvingTask == nil,
              viewModel.threadNavigationRequest == nil else { return }

        let projectThreads: [(project: CloudexProject, thread: CloudexThread)] = viewModel.agentProjects.flatMap { project in
            project.threads.map { thread in
                (project: project, thread: thread)
            }
        }
        let target = projectThreads.first { $0.thread.id == lastOpenedThreadID }
            ?? projectThreads.max { ($0.thread.updatedAt ?? 0) < ($1.thread.updatedAt ?? 0) }

        guard let (project, thread) = target else { return }
        restoredIPadSelection = true
        iPadSelectedThreadRoute = thread.id
        lastOpenedThreadID = thread.id
        await viewModel.openThread(
            thread,
            projectCWD: project.isNoProjectLike ? nil : project.cwd
        )
    }

    private func toggleProject(_ project: CloudexProject) {
        if expandedProjectIDs.contains(project.id) {
            expandedProjectIDs.remove(project.id)
        } else {
            expandedProjectIDs.insert(project.id)
        }
    }

    private var matchesByThreadID: [String: [ConversationSearchMatch]] {
        Dictionary(grouping: searchMatches, by: \.threadId)
    }

    private func startConversation(in project: CloudexProject?) {
        let cwd = project?.isNoProjectLike == false ? project?.cwd : nil
        viewModel.clearMessageJumpRequest()
        viewModel.startNewChat(projectCWD: cwd, clearProject: cwd == nil)
        showConversation((cwd == nil ? "new-no-project-" : "new-") + UUID().uuidString)
    }

    private func showConversation(_ route: String) {
        searchFieldFocused = false
        if usesIPadLayout {
            iPadSelectedThreadRoute = route
            iPadPreferredCompactColumn = .detail
        } else {
            navigationPath.append(route)
        }
    }

    private var newConversationMenu: some View {
        Menu {
            Button { startConversation(in: nil) } label: {
                Label("无项目", systemImage: "tray")
            }
            ForEach(viewModel.agentProjects.filter { !$0.isNoProjectLike }) { project in
                Button { startConversation(in: project) } label: {
                    Label(project.displayName, systemImage: "folder")
                }
            }
        } label: {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(CloudexTheme.onAction)
                .frame(width: 52, height: 52)
                .background(CloudexTheme.accent, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(CloudexPressStyle())
        .accessibilityLabel("新对话")
        .accessibilityIdentifier("new-conversation-menu")
    }

    private func projectHeader(_ project: CloudexProject, status: DirectoryActivity,
                               expanded: Bool, searching: Bool) -> some View {
        let waiting = project.threads.count { status.pending.contains($0.id) }
        let running = project.threads.count { status.running.contains($0.id) }
        let tint = waiting > 0 ? CloudexTheme.attention : CloudexTheme.accent
        let activity = [
            waiting > 0 ? cloudexLocalized("%lld %@", Int64(waiting), cloudexLocalized("待处理")) : nil,
            running > 0 ? cloudexLocalized("%lld %@", Int64(running), cloudexLocalized("运行中")) : nil
        ].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 0) {
            let header = HStack(spacing: 12) {
                Image(systemName: project.isNoProjectLike ? "tray" : "folder")
                    .symbolVariant(expanded ? .fill : .none)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: CloudexTheme.iconSize, height: CloudexTheme.iconSize)
                    .background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(project.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if !activity.isEmpty {
                        Text(activity)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(tint)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    Text("\(project.threads.count)")
                        .font(.subheadline.weight(.medium).monospacedDigit())
                        .lineLimit(1)
                    if !searching {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                }
                .foregroundStyle(CloudexTheme.secondary)
                .fixedSize()
            }
            .frame(minHeight: CloudexTheme.actionSize)
            .padding(.leading, CloudexTheme.inset)
            .padding(.trailing, expanded && !searching ? 8 : CloudexTheme.inset)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            if searching {
                header.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            } else {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { toggleProject(project) }
                } label: { header }
                .buttonStyle(CloudexPressStyle())
                .accessibilityLabel(cloudexLocalized(expanded ? "折叠%@" : "展开%@", project.displayName))
                .accessibilityValue([cloudexLocalized("%lld 个对话", Int64(project.threads.count)), activity]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
            }
            if expanded && !searching {
                Button { startConversation(in: project) } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(CloudexTheme.accent)
                        .frame(width: CloudexTheme.actionSize, height: CloudexTheme.actionSize)
                        .padding(.trailing, 4)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(CloudexPressStyle())
                .accessibilityLabel("在\(project.displayName)中新建对话")
            }
        }
    }

    private func conversationRow(_ entry: DirectoryConversation, activity: DirectoryActivity, showProject: Bool,
                                 matches: [ConversationSearchMatch] = []) -> some View {
        let thread = entry.thread, projectCWD = entry.projectCWD
        let selected = usesIPadLayout ? iPadSelectedThreadRoute == thread.id
            : !showProject && viewModel.selectedThreadID == thread.id
        let host = viewModel.directoryGeneration
        let local = viewModel.archivesLocally
        let needsAction = activity.pending.contains(thread.id)
        let running = activity.running.contains(thread.id)
        let state = thread.isCodexMain ? viewModel.readStates.rows[thread.id] : nil
        let menu = viewModel.readStates.menuGeneration
        func open(firstUnread: Bool) {
            guard host == viewModel.directoryGeneration, thread.agentProvider == viewModel.selectedAgentProvider else { return }
            if firstUnread, !viewModel.readStates.isStale, menu == viewModel.readStates.menuGeneration,
               let turnID = state?.firstTurnID, state == viewModel.readStates.rows[thread.id] {
                viewModel.requestUnreadJump(threadID: thread.id, turnID: turnID)
            } else {
                viewModel.clearMessageJumpRequest()
            }
            lastOpenedThreadID = thread.id
            // Push immediately so the navigation bar switches to the child
            // page while the thread data is loading.
            showConversation(thread.id)
            Task {
                guard host == viewModel.directoryGeneration, thread.agentProvider == viewModel.selectedAgentProvider else { return }
                await viewModel.openThread(thread, projectCWD: projectCWD)
            }
        }
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                open(firstUnread: conversationFilter == .unread)
            } label: {
                ThreadRow(thread: thread, projectTitle: showProject ? entry.project.displayName : nil,
                          waiting: needsAction, running: running, unread: state?.isUnread == true,
                          allowInlineDate: !typeSize.isAccessibilitySize)
                    .equatable()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(CloudexPressStyle())
            .accessibilityValue(state?.isUnread == true ? cloudexLocalized("未读") : "")
            .contextMenu {
                if let state {
                    if state.firstTurnID != nil, !viewModel.readStates.isStale {
                        Button { open(firstUnread: true) } label: {
                            Label("从首条未读打开", systemImage: "text.line.first.and.arrowtriangle.forward")
                        }
                    }
                    readButton(thread, observed: state, host: host, menu: menu)
                }
                pinButton(thread)
                threadActions(thread, host: host, local: local, needsAction: needsAction)
            }
            ForEach(matches, id: \.rowID) { match in
                searchMatchButton(match, thread: thread, projectCWD: projectCWD)
            }
        }
        .workspaceRow(tint: selected ? 0.11 : 0)
        .swipeActions(allowsFullSwipe: false) {
            threadActions(thread, host: host, local: local, needsAction: needsAction)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            pinButton(thread)
            if let state { readButton(thread, observed: state, host: host, menu: menu) }
        }
    }

    @ViewBuilder
    private var archiveEntry: some View {
        if viewModel.canShowArchives {
            let host = viewModel.directoryGeneration
            Button {
                guard host == viewModel.directoryGeneration else { return }
                searchFieldFocused = false
                directoryAction = DirectoryAction(generation: host, kind: .archived(searchQuery))
            } label: {
                Label("已归档", systemImage: "archivebox")
            }
            .accessibilityIdentifier("archived-conversations")
        }
    }

    @ViewBuilder
    private func threadActions(_ thread: CloudexThread, host: Int, local: Bool, needsAction: Bool) -> some View {
        if viewModel.isConnected, !thread.isSubagent, thread.canAcceptDirectInput != false {
            if thread.isCodexMain, viewModel.supportsThreadRename {
                Button {
                    guard host == viewModel.directoryGeneration else { return }
                    searchFieldFocused = false
                    directoryAction = DirectoryAction(generation: host, kind: .rename(thread))
                } label: { Label("重命名", systemImage: "pencil") }
                .tint(CloudexTheme.accent)
            }
            if !needsAction, thread.canArchive {
                Button {
                    guard host == viewModel.directoryGeneration else { return }
                    searchFieldFocused = false
                    directoryAction = DirectoryAction(generation: host, kind: .archive(thread, local))
                } label: { Label("归档", systemImage: "archivebox") }
                .tint(CloudexTheme.attention)
            }
        }
    }

    private func readButton(_ thread: CloudexThread, observed: ThreadReadState, host: Int, menu: Int) -> some View {
        Button {
            Task { await viewModel.readStates.toggle(thread, observed: observed, on: viewModel, generation: host, menuGeneration: menu) }
        } label: {
            Label(cloudexLocalized(observed.isUnread ? "标为已读" : "标为未读"),
                  systemImage: observed.isUnread ? "envelope.open" : "envelope.badge")
        }
        .disabled(viewModel.readStates.isStale || viewModel.readStates.saving.contains(thread.id))
        .tint(CloudexTheme.accent)
    }

    private func pinButton(_ thread: CloudexThread) -> some View {
        let host = viewModel.directoryGeneration
        return Button {
            viewModel.togglePinned(thread.id, generation: host)
        } label: {
            Label(
                cloudexLocalized(viewModel.isPinned(thread.id) ? "取消置顶" : "置顶"),
                systemImage: viewModel.isPinned(thread.id) ? "pin.slash" : "pin"
            )
        }
        .tint(.orange)
    }

    private func searchMatchButton(
        _ match: ConversationSearchMatch,
        thread: CloudexThread,
        projectCWD: String?
    ) -> some View {
        let host = viewModel.directoryGeneration
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return Button {
            guard host == viewModel.directoryGeneration, thread.agentProvider == viewModel.selectedAgentProvider,
                  query == searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            viewModel.requestMessageJump(
                threadID: thread.id,
                messageID: match.messageId,
                turnID: match.turnId,
                query: query
            )
            lastOpenedThreadID = thread.id
            showConversation(thread.id)
            Task {
                guard host == viewModel.directoryGeneration, thread.agentProvider == viewModel.selectedAgentProvider else { return }
                await viewModel.openThread(thread, projectCWD: projectCWD)
            }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: match.role == "user" ? "person.fill" : "sparkles")
                    .font(.caption)
                    .foregroundStyle(CloudexTheme.secondary)
                    .frame(width: CloudexTheme.iconSize, height: 18)

                Text(searchHighlightedText(match.snippet))
                    .font(.subheadline)
                    .foregroundStyle(CloudexTheme.secondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 8)
            .frame(minHeight: CloudexTheme.actionSize)
            .overlay(alignment: .top) {
                Divider().padding(.leading, CloudexTheme.iconSize + 12)
            }
            .padding(.horizontal, CloudexTheme.inset)
            .contentShape(Rectangle())
        }
        .buttonStyle(CloudexPressStyle())
        .accessibilityLabel("跳转到匹配消息：\(match.snippet)")
    }

    private func searchHighlightedText(_ text: String) -> AttributedString {
        highlightedAttributedString(
            text,
            query: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private func scheduleMessageSearch(_ query: String) {
        searchRequest?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchMatches = []
            isSearchingMessages = false
            return
        }
        let directory = viewModel.directoryGeneration
        let provider = viewModel.selectedAgentProvider
        isSearchingMessages = true
        searchRequest = Task {
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            let matches = await viewModel.searchConversationMessages(trimmed)
            guard !Task.isCancelled, directory == viewModel.directoryGeneration,
                  provider == viewModel.selectedAgentProvider,
                  searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
            searchMatches = matches
            isSearchingMessages = false
        }
    }

    @ViewBuilder
    private func conversationSearchBar(isWindowedIPad: Bool, bottomSafeArea: CGFloat) -> some View {
        Group {
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 4) {
                    conversationSearchControls
                }
            } else {
                conversationSearchControls
            }
        }
        .padding(.horizontal, CloudexTheme.edge)
        .padding(.top, 12)
        .padding(.bottom, bottomControlPadding(isWindowedIPad: isWindowedIPad, bottomSafeArea: bottomSafeArea))
        .background {
            let canvas = CloudexTheme.homeCanvas
            LinearGradient(stops: [.init(color: canvas.opacity(0), location: 0),
                                   .init(color: canvas, location: 0.16)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
        }
    }

    private func bottomControlPadding(isWindowedIPad: Bool, bottomSafeArea: CGFloat) -> CGFloat {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return 8 }
        guard isWindowedIPad else { return 0 }
        return max(0, 24 - bottomSafeArea)
    }

    private func isWindowedIPad(for size: CGSize) -> Bool {
        let screen = UIScreen.main.bounds.size
        let screenWidth = max(screen.width, screen.height)
        let screenHeight = min(screen.width, screen.height)
        let windowWidth = max(size.width, size.height)
        let windowHeight = min(size.width, size.height)
        return windowWidth < screenWidth - 48 || windowHeight < screenHeight - 48
    }

    private var conversationSearchControls: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 19))
                    .foregroundStyle(searchFieldFocused ? CloudexTheme.accent : CloudexTheme.secondary)
                    .accessibilityHidden(true)

                TextField(cloudexLocalized("搜索对话"), text: $searchQuery,
                          prompt: Text(cloudexLocalized(usesIPadLayout ? "搜索" : "搜索对话")).foregroundStyle(CloudexTheme.secondary))
                    .accessibilityLabel("搜索对话")
                    .focused($searchFieldFocused)
                    .frame(minHeight: CloudexTheme.actionSize)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { searchFieldFocused = false }

                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(CloudexTheme.secondary)
                            .frame(width: CloudexTheme.actionSize, height: CloudexTheme.actionSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(CloudexPressStyle())
                    .accessibilityLabel("清除搜索内容")
                }
            }
            .padding(.leading, CloudexTheme.inset)
            .padding(.trailing, searchQuery.isEmpty ? CloudexTheme.inset : 4)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 52)
            .contentShape(Capsule())
            .liquidGlass(in: Capsule(), interactive: true)
            .overlay {
                Capsule()
                    .strokeBorder(CloudexTheme.accent.opacity(searchFieldFocused ? 0.65 : 0), lineWidth: 1)
                    .allowsHitTesting(false)
            }

            if searchFieldFocused {
                Button {
                    searchQuery = ""
                    searchFieldFocused = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 52, height: 52)
                        .contentShape(Circle())
                }
                .buttonStyle(CloudexPressStyle())
                .liquidGlass(in: Circle(), interactive: true)
                .accessibilityLabel("退出搜索")
                .transition(.scale(scale: 0.92).combined(with: .opacity))
            } else if viewModel.isConnected || !viewModel.projects.isEmpty {
                newConversationMenu
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: searchFieldFocused)
    }

    private var agentProviderSwitcher: some View {
        Group {
            if viewModel.availableAgentProviders.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(viewModel.availableAgentProviders) { provider in
                            Button {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                    viewModel.selectAgentProvider(provider)
                                }
                            } label: {
                                Text(provider.title)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(viewModel.selectedAgentProvider == provider ? CloudexTheme.accent : CloudexTheme.secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .frame(minHeight: CloudexTheme.actionSize)
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(CloudexPressStyle())
                            .contentShape(Capsule())
                            .liquidGlass(
                                in: Capsule(),
                                interactive: true,
                                tint: viewModel.selectedAgentProvider == provider
                                    ? CloudexTheme.accent.opacity(0.12)
                                    : nil
                            )
                            .accessibilityAddTraits(viewModel.selectedAgentProvider == provider ? .isSelected : [])
                            .accessibilityLabel("切换到\(provider.title)对话")
                        }
                    }
                    .padding(.vertical, 4)
                }
                .scrollClipDisabled()
            }
        }
        .frame(maxWidth: .infinity)
        .background(.clear)
    }

}

// Keep both automatic and manual reads scoped to the visible sheet.
private struct HostOverviewRefresh: ViewModifier {
    let model: AppViewModel
    var showButton = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var manual: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .task(id: scenePhase) {
                if scenePhase == .active { await model.monitorOtherHosts() }
                else { manual?.cancel() }
            }
            .onDisappear { manual?.cancel() }
            .refreshable { await refresh().value }
            .toolbar {
                if showButton {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { _ = refresh() } label: {
                            if manual == nil { Image(systemName: "arrow.clockwise") }
                            else { ProgressView() }
                        }
                        .disabled(manual != nil)
                        .accessibilityLabel("刷新主机")
                    }
                }
            }
    }

    private func refresh() -> Task<Void, Never> {
        if let manual { return manual }
        let task = Task {
            defer { manual = nil }
            guard scenePhase == .active, !Task.isCancelled else { return }
            await model.refreshServerOverviews()
        }
        manual = task
        return task
    }
}

private struct SharedDestinationSheet: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @Environment(\.dismiss) private var dismiss
    @State var item: SharedItem
    @State private var importing = false
    @State private var error: String?
    @State private var search = ""
    @State private var preview: AppViewModel.SharedPhoto?
    @State private var failedPreviewID: String?
    @State private var confirmingDiscard = false
    @State private var upload: (profile: ServerProfile, entry: DirectoryConversation)?

    private var index: Int? { viewModel.pendingShares.firstIndex(of: item) }
    private var photo: AppViewModel.SharedPhoto? { preview?.itemID == item.id ? preview : nil }

    private func select(_ newIndex: Int) {
        guard !importing, viewModel.pendingShares.indices.contains(newIndex) else { return }
        item = viewModel.pendingShares[newIndex]
        preview = nil
        failedPreviewID = nil
    }

    private func discard() {
        guard !importing, let index else { return }
        importing = true
        Task {
            let removed = await viewModel.discardShare(item)
            importing = false
            if !removed { error = cloudexLocalized("未能移除待分享内容。") }
            else if viewModel.pendingShares.isEmpty { dismiss() }
            else { select(min(index, viewModel.pendingShares.count - 1)) }
        }
    }

    private func importDraft(_ entry: DirectoryConversation, profile: ServerProfile) {
        guard !importing else { return }
        importing = true
        Task {
            let success = await viewModel.acceptSharedItem(item, photo: photo, thread: entry.thread,
                                                           project: entry.project, profile: profile)
            importing = false
            if success { dismiss() }
            else { error = cloudexLocalized("未能导入分享内容，请重新选择目标对话。") }
        }
    }

    @ViewBuilder
    private var shareContent: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                if item.imageName != nil {
                    if let photo {
                        Image(decorative: photo.preview, scale: 1)
                            .resizable().scaledToFit().frame(maxHeight: 132)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .frame(maxWidth: .infinity)
                            .privacySensitive()
                            .accessibilityElement()
                            .accessibilityLabel("图片")
                            .accessibilityIdentifier("share-image-preview")
                    } else if failedPreviewID == item.id {
                        Label("无法读取图片，请重新分享或切换到其他内容。", systemImage: "photo.badge.exclamationmark")
                            .font(.subheadline).foregroundStyle(CloudexTheme.attention)
                            .accessibilityIdentifier("share-image-error")
                    } else { ProgressView().frame(maxWidth: .infinity) }
                }
                if !item.text.isEmpty { Text(verbatim: item.text).lineLimit(3).privacySensitive() }
                HStack(spacing: 8) {
                    Text(item.createdAt, format: .dateTime.month().day().hour().minute())
                        .font(.footnote).foregroundStyle(CloudexTheme.secondary)
                    Spacer(minLength: 0)
                    Button(role: .destructive) { confirmingDiscard = true } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(CloudexTheme.failure)
                            .frame(width: CloudexTheme.actionSize, height: CloudexTheme.actionSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(CloudexPressStyle())
                    .accessibilityLabel("移除这条分享")
                    .accessibilityIdentifier("discard-share")
                }
            }
        } header: {
            HStack(spacing: 0) {
                Text("分享内容").foregroundStyle(.primary)
                Spacer(minLength: 0)
                if let index, viewModel.pendingShares.count > 1 {
                    Button { select(index - 1) } label: {
                        Image(systemName: "chevron.backward")
                            .frame(width: CloudexTheme.actionSize, height: CloudexTheme.actionSize)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("上一条分享").disabled(index == 0)
                    Text(verbatim: "\(index + 1) / \(viewModel.pendingShares.count)").monospacedDigit()
                        .foregroundStyle(CloudexTheme.secondary)
                    Button { select(index + 1) } label: {
                        Image(systemName: "chevron.forward")
                            .frame(width: CloudexTheme.actionSize, height: CloudexTheme.actionSize)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("下一条分享").disabled(index + 1 >= viewModel.pendingShares.count)
                }
            }
            .buttonStyle(CloudexPressStyle())
            .foregroundStyle(CloudexTheme.accent)
        } footer: {
            if item.imageName != nil { Text("确认上传后，图片会保存到对应主机，消息将保留在草稿中。") }
            else { Text("内容会填入草稿，确认后再发送。") }
        }
        .listRowBackground(CloudexTheme.surface)
        .task(id: item.id) {
            guard item.imageName != nil, photo == nil else { return }
            let selection = item
            let loaded = await viewModel.previewSharedPhoto(selection)
            guard !Task.isCancelled, selection == item else { return }
            preview = loaded
            failedPreviewID = loaded == nil ? item.id : nil
        }
    }

    private func destinations(_ overview: ServerOverview, host: String, query: String) -> [DirectoryConversation] {
        let hostMatches = query.isEmpty || host.localizedCaseInsensitiveContains(query)
        return overview.projects.flatMap { project in
            let projectMatches = hostMatches || project.displayName.localizedCaseInsensitiveContains(query)
            return project.threads.compactMap { thread -> DirectoryConversation? in
                guard !thread.isSubagent, thread.canAcceptDirectInput != false,
                      projectMatches || thread.title.localizedCaseInsensitiveContains(query) else { return nil }
                return DirectoryConversation(project: project, thread: thread)
            }
        }
    }

    private func destinationRow(_ entry: DirectoryConversation, profile: ServerProfile) -> some View {
        Button {
            if item.imageName != nil { upload = (profile, entry) }
            else { importDraft(entry, profile: profile) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.thread.title).font(.body.weight(.medium)).lineLimit(2)
                    Text(entry.project.displayName)
                        .font(.footnote)
                        .foregroundStyle(CloudexTheme.secondary)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "arrow.right").font(.footnote.weight(.medium))
                    .foregroundStyle(CloudexTheme.accent).accessibilityHidden(true)
            }
            .padding(.horizontal, CloudexTheme.inset)
            .padding(.vertical, 12)
            .frame(minHeight: CloudexTheme.actionSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(CloudexPressStyle())
        .listRowInsets(EdgeInsets())
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] + CloudexTheme.inset }
        .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] - CloudexTheme.inset }
        .disabled(index == nil || (item.imageName != nil && photo == nil))
        .accessibilityIdentifier("share-destination-" + entry.id)
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        NavigationStack {
            List {
                shareContent
                ForEach(viewModel.serverProfiles) { profile in
                    let overview = viewModel.serverOverview(for: profile.id)
                    Section(profile.name) {
                        if let overview, overview.isOnline {
                            let rows = destinations(overview, host: profile.name, query: query)
                            if rows.isEmpty {
                                Text(cloudexLocalized(query.isEmpty ? "没有可接收分享的会话" : "没有找到匹配的对话"))
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(rows) { destinationRow($0, profile: profile) }
                        } else {
                            Text(cloudexLocalized(overview == nil ? "正在检查连接" : "主机离线"))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .listRowBackground(CloudexTheme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .background(CloudexTheme.homeCanvas)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("选择会话")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "搜索主机、项目或对话")
            .overlay { if importing { ProgressView().padding(18).cloudexSurface() } }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("稍后") { dismiss() } }
            }
            .modifier(HostOverviewRefresh(model: viewModel, showButton: true))
        }
        .disabled(importing)
        .interactiveDismissDisabled(importing)
        .alert("移除这条分享？", isPresented: $confirmingDiscard) {
            Button("移除", role: .destructive) { discard() }
            Button("取消", role: .cancel) {}
        }
        .alert("上传图片并加入草稿？", isPresented: Binding(get: { upload != nil }, set: { if !$0 { upload = nil } }),
               presenting: upload) { target in
            Button("上传图片") { importDraft(target.entry, profile: target.profile) }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text(verbatim: [target.profile.name, target.entry.project.displayName, target.entry.thread.title].joined(separator: " · "))
        }
        .alert(Text(verbatim: error ?? ""), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) {}
        }
    }
}

private struct DirectoryConversation: Identifiable, Equatable {
    let project: CloudexProject
    let thread: CloudexThread

    var id: String { thread.id }
    var projectCWD: String? {
        project.isNoProjectLike ? nil : project.cwd
    }
}

private struct DirectoryAction: Identifiable {
    enum Kind {
        case rename(CloudexThread)
        case archive(CloudexThread, Bool)
        case archived(String)
    }

    let id = UUID()
    let generation: Int
    let kind: Kind
}

private struct DirectoryActionSheet: View {
    let viewModel: AppViewModel
    let action: DirectoryAction
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var focused: Bool
    @State private var name = ""
    @State private var saving = false
    @State private var errorText: String?

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        switch action.kind {
        case .archived(let query):
            ArchivedConversations(viewModel: viewModel, generation: action.generation, query: query)
        case .archive(let thread, let local):
            editor(thread, localArchive: local)
        case .rename(let thread):
            editor(thread, localArchive: nil)
                .onAppear {
                    name = thread.title
                    focused = true
                }
        }
    }

    private func editor(_ thread: CloudexThread, localArchive: Bool?) -> some View {
        let rename = localArchive == nil
        let valid = CloudexThread.validName(trimmed) && trimmed != thread.title
        return NavigationStack {
            Form {
                Section {
                    if rename {
                        HStack {
                            TextField(cloudexLocalized("对话名称"), text: $name)
                                .focused($focused)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .accessibilityIdentifier("thread-name")
                                .onSubmit { if valid { save(thread, localArchive: nil) } }
                            if !name.isEmpty {
                                Button {
                                    name = ""
                                    focused = true
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(CloudexTheme.secondary)
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("清除名称")
                            }
                        }
                    } else {
                        Text(thread.title).font(.headline).lineLimit(4)
                    }
                } header: {
                    Text(viewModel.serverProfileTitle).textCase(nil)
                } footer: {
                    if rename {
                        if !trimmed.isEmpty && !CloudexThread.validName(trimmed) {
                            Text("请输入最多 200 个字符的单行名称。").foregroundStyle(CloudexTheme.failure)
                        } else {
                            Text("新名称将同步到 Codex。")
                        }
                    } else if !thread.isCodexMain && !viewModel.canShowArchives {
                        Text("这台主机暂不支持恢复。归档后，对话和本机草稿会从列表中隐藏。")
                    } else if thread.isCodexMain && localArchive == false {
                        Text("此对话也会在 Codex 中归档。排队消息将暂停。")
                    } else {
                        Text("仅在这台主机的 Cloudex 中归档。排队消息将暂停。")
                    }
                }
                if let errorText {
                    Text(errorText).font(.subheadline).foregroundStyle(CloudexTheme.failure)
                }
            }
            .disabled(saving)
            .scrollContentBackground(.hidden)
            .background(CloudexTheme.homeCanvas)
            .navigationTitle(cloudexLocalized(rename ? "重命名对话" : "归档对话"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().accessibilityLabel("正在处理…")
                    } else {
                        Button(cloudexLocalized(rename ? "保存" : "归档")) {
                            save(thread, localArchive: localArchive)
                        }
                        .accessibilityIdentifier("confirm-thread-action")
                        .disabled(rename && !valid)
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
    }

    private func save(_ thread: CloudexThread, localArchive: Bool?) {
        guard !saving else { return }
        let title = trimmed
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do {
                if let localArchive {
                    try await viewModel.archive(thread, generation: action.generation, local: localArchive)
                } else {
                    try await viewModel.renameThread(thread, to: title, generation: action.generation)
                }
                dismiss()
            } catch is CancellationError { dismiss() }
            catch { errorText = error.localizedDescription }
        }
    }
}

private struct ArchivedConversations: View {
    let viewModel: AppViewModel
    let generation: Int
    @State var query: String
    @Environment(\.dismiss) private var dismiss
    @State private var threads: [CloudexThread] = []
    @State private var selected: CloudexThread?
    @State private var restoring: String?
    @State private var loading = true
    @State private var searching = false
    @State private var errorText: String?

    private var visibleThreads: [CloudexThread] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return threads }
        return threads.filter { thread in
            [thread.title, thread.preview ?? "", thread.cwd ?? ""].contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }

    var body: some View {
        let visible = visibleThreads
        return NavigationStack {
            List {
                if let errorText {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(errorText).font(.subheadline).foregroundStyle(CloudexTheme.failure)
                        Button("刷新") { Task { await reload() } }
                            .frame(minHeight: 44)
                            .disabled(loading || restoring != nil)
                    }
                }
                if !visible.isEmpty {
                    Section {
                        ForEach(visible) { thread in
                            row(thread)
                        }
                    } header: { Text(viewModel.serverProfileTitle).textCase(nil) }
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity).accessibilityLabel("正在加载")
                        .listRowBackground(Color.clear)
                } else if errorText == nil {
                    CloudexEmptyState(symbol: threads.isEmpty ? "archivebox" : "magnifyingglass",
                        title: threads.isEmpty ? "没有已归档的对话" : "没有找到匹配的对话",
                        detail: threads.isEmpty ? "此主机上已归档的对话会显示在这里。" : "试试项目名或对话标题。")
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(CloudexTheme.homeCanvas)
            .navigationTitle(cloudexLocalized("已归档"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text("搜索已归档对话"))
            .refreshable { if !loading && restoring == nil && selected == nil { await reload() } }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.disabled(restoring != nil)
                }
            }
            .alert(cloudexLocalized("恢复对话"), isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
                   presenting: selected) { thread in
                Button("取消", role: .cancel) {}
                Button("恢复") { restore(thread) }
            } message: { thread in
                Text(thread.title + "\n\n" + cloudexLocalized(thread.archiveScope == "codex"
                    ? "此对话也会在 Codex 中恢复。排队消息仍会暂停。"
                    : "仅在这台主机的 Cloudex 中恢复。排队消息仍会暂停。"))
            }
        }
        .interactiveDismissDisabled(restoring != nil)
        .task { await reload() }
    }

    private func row(_ thread: CloudexThread) -> some View {
        let scope = thread.archiveScope == "codex" ? "Codex" : "Cloudex"
        let cwd = thread.cwd.map { ($0 as NSString).lastPathComponent } ?? ""
        let updated = DateFormatting.compact(from: thread.updatedAt)
        return Button { selected = thread } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(thread.title).font(.body.weight(.medium)).lineLimit(3)
                    Text([scope, cwd, updated].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(CloudexTheme.secondary).lineLimit(2)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if restoring == thread.id { ProgressView() }
                else {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.title2)
                        .foregroundStyle(CloudexTheme.accent)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(restoring != nil || loading)
        .accessibilityHint("恢复对话")
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            threads = try await viewModel.archivedThreads(generation: generation)
            errorText = nil
        } catch is CancellationError {}
        catch { errorText = error.localizedDescription }
    }

    private func restore(_ thread: CloudexThread) {
        guard restoring == nil, !loading else { return }
        restoring = thread.id
        errorText = nil
        Task {
            defer { restoring = nil }
            do {
                try await viewModel.restoreThread(thread, generation: generation)
                threads.removeAll { $0.id == thread.id }
                if threads.isEmpty { searching = false }
            } catch is CancellationError { dismiss() }
            catch APIClientError.server(status: 409, message: _) {
                threads.removeAll { $0.id == thread.id }
                await reload()
                if errorText == nil { errorText = cloudexLocalized("对话已变化，请重新核对归档范围。") }
            } catch { errorText = error.localizedDescription }
        }
    }
}

private extension View {
    // Keep the padding inside each button so the whole native row stays tappable.
    func workspaceRow(tint: Double = 0) -> some View {
        listRowInsets(EdgeInsets())
            .listRowBackground(CloudexTheme.surface.overlay(CloudexTheme.accent.opacity(tint)))
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] + CloudexTheme.inset + CloudexTheme.iconSize + 12 }
            .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] - CloudexTheme.inset }
    }
}

private struct ThreadRow: View, Equatable {
    let thread: CloudexThread
    var projectTitle: String?
    let waiting: Bool
    let running: Bool
    let unread: Bool
    let allowInlineDate: Bool

    @ViewBuilder private func status(tint: Color) -> some View {
        if waiting || running {
            Text(cloudexLocalized(waiting ? "待处理" : "运行中"))
                .fontWeight(.semibold)
                .foregroundStyle(tint)
                .layoutPriority(1)
        }
    }

    private func metadata(updated: String, tint: Color, project: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            status(tint: tint)
            if let project { Text(project).lineLimit(1) }
            Spacer(minLength: 0)
            if !updated.isEmpty {
                Text(updated).monospacedDigit().lineLimit(1)
            }
        }
    }

    var body: some View {
        let prominent = projectTitle != nil
        let tint = waiting ? CloudexTheme.attention : CloudexTheme.accent
        let updated = DateFormatting.compact(from: thread.updatedAt)
        let hasSubtitle = prominent || waiting || running || (!allowInlineDate && !updated.isEmpty)
        return HStack(spacing: 12) {
            Image(systemName: waiting ? "exclamationmark.bubble.fill" : running ? "waveform" : "bubble.left")
                .font(.system(size: prominent ? 18 : 15, weight: .medium))
                .foregroundStyle(waiting || running ? tint : CloudexTheme.secondary)
                .frame(width: CloudexTheme.iconSize, height: CloudexTheme.iconSize)
                .background(prominent ? (waiting || running ? tint : CloudexTheme.secondary).opacity(0.10) : .clear, in: Circle())
                .overlay(alignment: .topTrailing) {
                    if unread {
                        Circle().fill(CloudexTheme.accent)
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(CloudexTheme.surface, lineWidth: 1.5))
                            .offset(x: 2, y: prominent ? 0 : 4)
                    }
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(thread.title)
                    .font(prominent ? .body.weight(.semibold) : .callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if hasSubtitle {
                    ViewThatFits(in: .horizontal) {
                        metadata(updated: updated, tint: tint, project: projectTitle)
                        VStack(alignment: .leading, spacing: 3) {
                            ViewThatFits(in: .horizontal) {
                                metadata(updated: updated, tint: tint, project: nil)
                                VStack(alignment: .leading, spacing: 3) {
                                    status(tint: tint)
                                    if !updated.isEmpty { Text(updated).monospacedDigit() }
                                }
                            }
                            if let projectTitle {
                                Text(projectTitle).lineLimit(2).multilineTextAlignment(.leading)
                            }
                        }
                    }
                    .font(.footnote)
                    .foregroundStyle(CloudexTheme.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !hasSubtitle && !updated.isEmpty {
                Text(updated).font(.footnote).monospacedDigit().lineLimit(1)
                    .foregroundStyle(CloudexTheme.secondary)
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, CloudexTheme.inset)
        .padding(.vertical, prominent ? 12 : 8)
        .frame(minHeight: CloudexTheme.actionSize)
    }
}
