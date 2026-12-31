import SwiftUI
import Combine
import UIKit

// Home navigation does not subscribe to token-by-token conversation publications.
@MainActor
private final class HomeUpdates: ObservableObject {
    private var subscription: AnyCancellable?
    private var filterInput: (projects: [CloudexProject], pinned: Set<String>, query: String, matches: Set<String>)?
    private var filtered: [CloudexProject] = []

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
            model.$projects.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$selectedAgentProvider.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$pinnedThreadIDs.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$serverProfiles.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$serverOverviews.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$selectedServerProfileID.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$selectedThreadID.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$selectedProjectCWD.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$isServerReachable.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$pendingApprovals.map { $0.compactMap(\.threadId) }.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$pendingInputs.map { $0.compactMap(\.threadId) }.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$isRefreshing.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$isReadingProfiles.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$profileStorageError.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$pendingShares.map { _ in () }.eraseToAnyPublisher(),
            model.$threadNavigationRequest.map { _ in () }.eraseToAnyPublisher(),
            model.$models.map { _ in () }.eraseToAnyPublisher()
        ]).receive(on: RunLoop.main).sink { [weak self] in self?.objectWillChange.send() }
    }
}

struct CloudexRootView: View {
    let viewModel: AppViewModel
    @StateObject private var homeUpdates: HomeUpdates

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
    @State private var showAllRecent = false
    @State private var showingHosts = false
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
        .onChange(of: viewModel.threadNavigationRequest) { _, request in
            guard let request else { return }
            lastOpenedThreadID = request.threadID
            if usesIPadLayout {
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
        .onChange(of: viewModel.selectedThreadID) { old, new in
            // Selected threads can be archived directly from the iPad sidebar.
            if usesIPadLayout, let old, new == nil, iPadSelectedThreadRoute == old {
                iPadSelectedThreadRoute = nil
            }
        }
        .onChange(of: viewModel.selectedServerProfileID) { oldValue, newValue in
            guard oldValue != newValue else { return }
            navigationPath = []
            iPadSelectedThreadRoute = nil
            restoredIPadSelection = false
            expandedProjectIDs = []
            showAllRecent = false
            searchQuery = ""
            searchMatches = []
            if oldValue != nil { lastOpenedThreadID = "" }
        }
        .onChange(of: viewModel.pendingShares) { _, shares in
            if presentingSharedItem == nil, !viewModel.serverProfiles.isEmpty { presentingSharedItem = shares.first }
        }
        .onChange(of: searchQuery) { _, query in
            scheduleMessageSearch(query)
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
        }
        .sheet(isPresented: $showingHosts) {
            NavigationStack {
                List { serverOverviewSection }
                    .scrollContentBackground(.hidden)
                    .background(CloudexTheme.homeCanvas)
                    .navigationTitle("主机")
                    .navigationBarTitleDisplayMode(.inline)
                    .task { await viewModel.refreshServerOverviews() }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showingHosts = false }
                        }
                    }
            }
        }
        .sheet(item: $presentingSharedItem) { item in
            SharedDestinationSheet(item: item) { profile, project, thread in
                guard await viewModel.acceptSharedItem(item, thread: thread, project: project,
                                                       profile: profile) else { return false }
                presentingSharedItem = nil
                lastOpenedThreadID = thread.id
                if usesIPadLayout {
                    iPadSelectedThreadRoute = thread.id
                    iPadPreferredCompactColumn = .detail
                } else {
                    navigationPath = [thread.id]
                }
                return true
            }
            .environmentObject(viewModel)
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

    private var pendingThreadIDs: Set<String> {
        var pending = Set(viewModel.pendingApprovals.compactMap(\.threadId) + viewModel.pendingInputs.compactMap(\.threadId))
        for project in viewModel.projects {
            for thread in project.threads {
                if thread.awaitingAction || (thread.subagents?.isEmpty == false &&
                    thread.descendants.contains(where: { pending.contains($0.id) || $0.awaitingAction })) {
                    pending.insert(thread.id)
                }
            }
        }
        return pending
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
        let projects = filteredProjects
        let matches = matchesByThreadID
        let pinned = pinnedConversations
        let searching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let pending = pendingThreadIDs
        let recent = searching ? [] : recentConversations(in: projects, pending: pending)
        return List {
            Section {
                homeHeader
                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 4, trailing: 0))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            if !searching, !viewModel.serverProfiles.isEmpty, !viewModel.pendingShares.isEmpty {
                Button { presentingSharedItem = viewModel.pendingShares.first } label: {
                    Label("待分享 \(viewModel.pendingShares.count)", systemImage: "square.and.arrow.down")
                }
            }

            if !recent.isEmpty {
                Section {
                    ForEach(recent.prefix(showAllRecent ? recent.count : 3)) { entry in
                        conversationButton(entry.thread, projectCWD: entry.projectCWD,
                                           projectTitle: entry.project.displayName,
                                           needsAction: pending.contains(entry.thread.id))
                            .listRowInsets(EdgeInsets(top: 4, leading: 15, bottom: 4, trailing: 15))
                            .listRowBackground(conversationBackground(entry.thread))
                    }
                } header: {
                    HStack(alignment: .firstTextBaseline) {
                        homeHeading("最近对话")
                        if recent.count > 3 {
                            Button {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { showAllRecent.toggle() }
                            } label: {
                                Text(cloudexLocalized(showAllRecent ? "收起" : "查看全部"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(CloudexTheme.accent)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("recent-toggle")
                        }
                    }
                    .textCase(nil)
                }
            }

            if !pinned.isEmpty {
                Section {
                    ForEach(pinned) { entry in
                        VStack(alignment: .leading, spacing: 0) {
                            conversationButton(entry.thread, projectCWD: entry.projectCWD,
                                               projectTitle: entry.project.displayName,
                                               needsAction: pending.contains(entry.thread.id))
                            ForEach(matches[entry.thread.id] ?? []) { match in
                                searchMatchButton(match, thread: entry.thread, projectCWD: entry.projectCWD)
                            }
                        }
                        .listRowBackground(conversationBackground(entry.thread))
                    }
                } header: { homeHeading("置顶") }
            }

            ForEach(projects) { project in
                Section {
                    projectHeader(project, pending: pending)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        .listRowBackground(projectCardBackground(project, first: true, last: isProjectCollapsed(project)))
                    if !isProjectCollapsed(project) {
                        ForEach(project.threads) { thread in
                            VStack(alignment: .leading, spacing: 0) {
                                conversationButton(thread, projectCWD: project.isNoProjectLike ? nil : project.cwd,
                                                   needsAction: pending.contains(thread.id))

                                ForEach(matches[thread.id] ?? []) { match in
                                    searchMatchButton(
                                        match,
                                        thread: thread,
                                        projectCWD: project.isNoProjectLike ? nil : project.cwd
                                    )
                                }
                            }
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowBackground(projectCardBackground(project, last: thread.id == project.threads.last?.id,
                                                                     selected: thread.id == viewModel.selectedThreadID))
                        }
                    }
                } header: {
                    if project.id == projects.first?.id {
                        homeHeading("项目", count: projects.count)
                    }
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
        .listSectionSpacing(10)
        .contentMargins(.top, 6, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(CloudexTheme.homeCanvas)
        .refreshable { await viewModel.refresh() }
        .scrollDismissesKeyboard(.interactively)
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if canBrowse { conversationSearchBar(isWindowedIPad: windowed, bottomSafeArea: bottomSafeArea) }
        }
    }

    private func conversationBackground(_ thread: CloudexThread) -> some View {
        CloudexTheme.surface.overlay(
            CloudexTheme.accent.opacity(usesIPadLayout && iPadSelectedThreadRoute == thread.id ? 0.11 : 0)
        )
    }

    private func recentConversations(in projects: [CloudexProject], pending: Set<String>) -> [PinnedConversation] {
        projects.flatMap { project in
            project.threads.map { PinnedConversation(project: project, thread: $0) }
        }.sorted { lhs, rhs in
            let left = lhs.thread, right = rhs.thread
            if pending.contains(left.id) != pending.contains(right.id) { return pending.contains(left.id) }
            if left.isActive != right.isActive { return left.isActive }
            return (left.updatedAt ?? 0) > (right.updatedAt ?? 0)
        }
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
            HStack(spacing: 9) {
                if let mark = UIImage(named: "CloudexNotificationIcon.png") {
                    Image(uiImage: mark)
                        .renderingMode(.original)
                        .resizable()
                        .frame(width: 36, height: 36)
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
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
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
                        onSelect: { messageID, turnID in
                            requestIPadMessageJump(messageID: messageID, turnID: turnID)
                            showingIPadDirectory = false
                        },
                        onOpenPage: nil,
                        onClosePage: nil,
                        showsNavigationChrome: false
                    )
                    .navigationTitle("侧边面板")
                    .navigationBarTitleDisplayMode(.inline)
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

    @ViewBuilder
    private var serverOverviewSection: some View {
        if !viewModel.serverProfiles.isEmpty {
        Section("主机") {
            if !viewModel.pendingShares.isEmpty {
                Button {
                    presentingSharedItem = viewModel.pendingShares.first
                } label: {
                    Label("待分享 \(viewModel.pendingShares.count)", systemImage: "square.and.arrow.down")
                }
            }
            ForEach(viewModel.serverProfiles) { profile in
                let overview = viewModel.serverOverviews.first { $0.id == profile.id }
                Button {
                    showingHosts = false
                    guard viewModel.selectedServerProfileID != profile.id else { return }
                    Task { await viewModel.switchToServerProfile(profile) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "server.rack")
                            .foregroundStyle(overview?.isOnline == true ? Color.green : Color.secondary)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(profile.name).fontWeight(.medium)
                                if viewModel.selectedServerProfileID == profile.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.tint)
                                }
                            }
                            Text(overview.map { host in
                                host.isOnline
                                    ? cloudexLocalized(
                                        "%lld 个项目 · %lld 个运行中 · %lld 个待审批",
                                        Int64(host.projectCount), Int64(host.activeThreads.count), Int64(host.pendingApprovalCount)
                                    )
                                    : cloudexLocalized("离线")
                            } ?? cloudexLocalized("检查中"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let title = overview?.activeThreads.first {
                                Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        if let pending = overview?.pendingApprovalCount, pending > 0 {
                            Text("\(pending)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(cloudexLocalized("%@，%@", profile.name,
                                                     cloudexLocalized(overview?.isOnline == true ? "在线" : "离线")))
            }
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
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minHeight: 44)
        }
        .accessibilityLabel("切换服务器")
        .accessibilityValue(cloudexLocalized("%@，%@", viewModel.serverProfileTitle,
                                             cloudexLocalized(viewModel.isConnected ? "已连接" : "未连接")))
    }

    private var filteredProjects: [CloudexProject] {
        homeUpdates.projects(viewModel.agentProjects, pinned: viewModel.pinnedThreadIDs,
            query: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines), matches: Set(matchesByThreadID.keys))
    }

    private var pinnedConversations: [PinnedConversation] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return viewModel.agentProjects
            .flatMap { project in
                project.threads.map { PinnedConversation(project: project, thread: $0) }
            }
            .filter { pinned in
                viewModel.isPinned(pinned.thread.id)
                    && (query.isEmpty
                        || matchesByThreadID[pinned.thread.id]?.isEmpty == false
                        || [
                            pinned.thread.title,
                            pinned.thread.preview ?? "",
                            pinned.thread.cwd ?? "",
                            pinned.project.displayName,
                        ].contains { $0.localizedCaseInsensitiveContains(query) })
            }
            .sorted { ($0.thread.updatedAt ?? 0) > ($1.thread.updatedAt ?? 0) }
    }

    private func requestIPadMessageJump(messageID: String, turnID: String) {
        guard let threadID = viewModel.selectedThreadID else { return }
        viewModel.requestMessageJump(
            threadID: threadID,
            messageID: messageID,
            turnID: turnID,
            query: ""
        )
    }

    private func iPadSidebarWidth(for totalWidth: CGFloat) -> CGFloat {
        min(340, max(290, totalWidth * 0.36))
    }

    private func restoreIPadSelectionIfNeeded() async {
        guard usesIPadLayout, !restoredIPadSelection, iPadSelectedThreadRoute == nil else { return }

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

    private func isProjectCollapsed(_ project: CloudexProject) -> Bool {
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return !isSearching && !expandedProjectIDs.contains(project.id)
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
        .accessibilityLabel("新对话")
        .accessibilityIdentifier("new-conversation-menu")
    }

    private func projectCardBackground(_ project: CloudexProject, first: Bool = false, last: Bool = false,
                                       selected: Bool = false) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: first ? 22 : 0, bottomLeadingRadius: last ? 22 : 0,
                                           bottomTrailingRadius: last ? 22 : 0, topTrailingRadius: first ? 22 : 0)
        // Native row separators divide conversations; never stroke each row as a box.
        // A translucent fill does not need a separate live blur for every scrolling row.
        return shape.fill(CloudexTheme.surface.opacity(0.82))
            .overlay(shape.fill(CloudexTheme.accent.opacity(selected ? 0.09 : 0)))
            .overlay {
                if first && last {
                    shape.strokeBorder(CloudexTheme.line.opacity(0.35), lineWidth: 0.5)
                }
            }
    }

    private func projectHeader(_ project: CloudexProject, pending: Set<String>) -> some View {
        let expanded = !isProjectCollapsed(project)
        let searching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let waiting = project.threads.count { pending.contains($0.id) }
        let running = project.threads.count { $0.isActive && !pending.contains($0.id) }
        let activity = [
            waiting > 0 ? cloudexLocalized("%lld %@", Int64(waiting), cloudexLocalized("待处理")) : nil,
            running > 0 ? cloudexLocalized("%lld %@", Int64(running), cloudexLocalized("运行中")) : nil
        ].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 6) {
            let header = HStack(spacing: 12) {
                    Image(systemName: project.isNoProjectLike ? "tray.fill" : expanded ? "folder.fill" : "folder")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(CloudexTheme.accent)
                        .frame(width: 38, height: 38)
                        .background(CloudexTheme.accent.opacity(expanded ? 0.14 : 0.075),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(project.displayName)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if !activity.isEmpty {
                            Text(activity)
                                .font(.footnote.weight(.medium))
                                .multilineTextAlignment(.leading)
                                .foregroundStyle(waiting > 0 ? CloudexTheme.attention : CloudexTheme.accent)
                        }
                    }
                    Spacer(minLength: 0)
                    Text("\(project.threads.count)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(CloudexTheme.secondary)
                    if !searching {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .foregroundStyle(CloudexTheme.secondary)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            if searching {
                header.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            } else {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { toggleProject(project) }
                } label: { header }
                .buttonStyle(.plain)
                .accessibilityLabel(cloudexLocalized(expanded ? "折叠%@" : "展开%@", project.displayName))
                .accessibilityValue([cloudexLocalized("%lld 个对话", Int64(project.threads.count)), activity]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
            }
            if expanded && !searching {
                Button { startConversation(in: project) } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(CloudexTheme.accent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("在\(project.displayName)中新建对话")
            }
        }
    }

    private func conversationButton(_ thread: CloudexThread, projectCWD: String?,
                                    projectTitle: String? = nil, needsAction: Bool = false) -> some View {
        Button {
            viewModel.clearMessageJumpRequest()
            lastOpenedThreadID = thread.id
            // Push immediately so the navigation bar switches to the child
            // page while the thread data is loading.
            showConversation(thread.id)
            Task {
                await viewModel.openThread(thread, projectCWD: projectCWD)
            }
        } label: {
            ThreadRow(thread: thread, projectTitle: projectTitle, needsAction: needsAction)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button(role: .destructive) {
                Task { await viewModel.archive(thread.id) }
            } label: {
                Label("归档", systemImage: "archivebox")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            pinButton(thread)
        }
    }

    private func pinButton(_ thread: CloudexThread) -> some View {
        Button {
            viewModel.togglePinned(thread.id)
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
        Button {
            viewModel.requestMessageJump(
                threadID: thread.id,
                messageID: match.messageId,
                turnID: match.turnId,
                query: searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            lastOpenedThreadID = thread.id
            showConversation(thread.id)
            Task {
                await viewModel.openThread(thread, projectCWD: projectCWD)
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: match.role == "user" ? "person.fill" : "sparkles")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)

                Text(searchHighlightedText(match.snippet))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .padding(.vertical, 8)
            .overlay(alignment: .top) {
                Divider().padding(.leading, 38)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
        isSearchingMessages = true
        searchRequest = Task {
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            let matches = await viewModel.searchConversationMessages(trimmed)
            guard !Task.isCancelled,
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
                    conversationSearchControls(useLiquidGlass: true)
                }
            } else {
                conversationSearchControls(useLiquidGlass: false)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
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

    private func conversationSearchControls(useLiquidGlass: Bool) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 19))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField(cloudexLocalized("搜索对话"), text: $searchQuery,
                          prompt: Text(cloudexLocalized("搜索对话")).foregroundStyle(Color(uiColor: .secondaryLabel)))
                    .focused($searchFieldFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { searchFieldFocused = false }

                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索内容")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 52)
            .contentShape(Capsule())
            .modifier(SearchFieldSurface(useLiquidGlass: useLiquidGlass))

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
                .buttonStyle(.plain)
                .modifier(SearchCloseSurface(useLiquidGlass: useLiquidGlass))
                .accessibilityLabel("退出搜索")
                .transition(.scale(scale: 0.65).combined(with: .opacity))
            } else if viewModel.isConnected || !viewModel.projects.isEmpty {
                newConversationMenu
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: searchFieldFocused)
    }

    private var agentProviderSwitcher: some View {
        Group {
            if viewModel.availableAgentProviders.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(viewModel.availableAgentProviders) { provider in
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    viewModel.selectAgentProvider(provider)
                                }
                            } label: {
                                Text(provider.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(viewModel.selectedAgentProvider == provider ? .primary : .secondary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 7)
                            }
                            .buttonStyle(.plain)
                            .contentShape(Capsule())
                            .liquidGlass(
                                in: Capsule(),
                                interactive: true,
                                tint: viewModel.selectedAgentProvider == provider
                                    ? Color.accentColor.opacity(0.2)
                                    : nil
                            )
                            .accessibilityLabel("切换到\(provider.title)对话")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 3)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(.clear)
    }

}

private struct SharedDestinationSheet: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @Environment(\.dismiss) private var dismiss
    let item: SharedItem
    let onSelect: (ServerProfile, CloudexProject, CloudexThread) async -> Bool
    @State private var importing = false
    @State private var importFailed = false

    var body: some View {
        NavigationStack {
            List {
                if !item.text.isEmpty || item.imageName != nil {
                    Section("分享内容") {
                        if let imageName = item.imageName {
                            Label(imageName, systemImage: "photo")
                        }
                        if !item.text.isEmpty { Text(item.text).lineLimit(4) }
                    }
                }
                ForEach(viewModel.serverProfiles) { profile in
                    let overview = viewModel.serverOverviews.first { $0.id == profile.id }
                    Section(profile.name) {
                        if let overview, overview.isOnline {
                            ForEach(overview.projects) { project in
                                ForEach(project.threads.filter { !$0.isSubagent && $0.canAcceptDirectInput != false }) { thread in
                                    Button {
                                        guard !importing else { return }
                                        importing = true
                                        Task {
                                            importFailed = !(await onSelect(profile, project, thread))
                                            importing = false
                                        }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(thread.title).lineLimit(2)
                                            Text(project.displayName)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        } else {
                            Text(cloudexLocalized(overview == nil ? "正在检查连接" : "主机离线"))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("选择会话")
            .overlay { if importing { ProgressView().padding(18).cloudexSurface() } }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("稍后") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { Task { await viewModel.refreshServerOverviews(force: true) } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新主机")
                }
            }
            .task { await viewModel.refreshServerOverviews() }
        }
        .disabled(importing)
        .interactiveDismissDisabled(importing)
        .alert("未能导入分享内容，请重新选择目标对话。", isPresented: $importFailed) {
            Button("好", role: .cancel) {}
        }
    }
}

private struct PinnedConversation: Identifiable, Equatable {
    let project: CloudexProject
    let thread: CloudexThread

    var id: String { thread.id }
    var projectCWD: String? {
        project.isNoProjectLike ? nil : project.cwd
    }
}

private struct SearchFieldSurface: ViewModifier {
    let useLiquidGlass: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), useLiquidGlass {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content.background(.ultraThinMaterial, in: Capsule())
        }
    }
}

private struct SearchCloseSurface: ViewModifier {
    let useLiquidGlass: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), useLiquidGlass {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(.ultraThinMaterial, in: Circle())
        }
    }
}

private final class SearchBarGlassContainerView: UIView {
    let searchBar = UISearchBar(frame: .zero)
    private var glassContentView: UIView?
    private var searchFieldGlassView: UIVisualEffectView?
    private var cancelButtonGlassView: UIVisualEffectView?

    override init(frame: CGRect) {
        super.init(frame: frame)

        let hostView: UIView
        if #available(iOS 26.0, *) {
            let containerEffect = UIGlassContainerEffect()
            // Apple defines this as the distance at which neighboring glass
            // elements begin merging. Keep it slightly wider than the native
            // search bar gap so the cancel button visibly adheres to the field.
            containerEffect.spacing = 20
            let effectView = UIVisualEffectView(effect: containerEffect)
            effectView.backgroundColor = .clear
            hostView = effectView

            let fieldEffect = UIGlassEffect(style: .regular)
            fieldEffect.isInteractive = true
            let fieldGlassView = UIVisualEffectView(effect: fieldEffect)
            fieldGlassView.isUserInteractionEnabled = false

            let cancelEffect = UIGlassEffect(style: .regular)
            cancelEffect.isInteractive = true
            let cancelGlassView = UIVisualEffectView(effect: cancelEffect)
            cancelGlassView.isUserInteractionEnabled = false
            cancelGlassView.isHidden = true

            effectView.contentView.addSubview(fieldGlassView)
            effectView.contentView.addSubview(cancelGlassView)
            effectView.contentView.addSubview(searchBar)
            glassContentView = effectView.contentView
            searchFieldGlassView = fieldGlassView
            cancelButtonGlassView = cancelGlassView
        } else {
            hostView = UIView(frame: .zero)
            hostView.addSubview(searchBar)
        }

        backgroundColor = .clear
        hostView.translatesAutoresizingMaskIntoConstraints = false
        searchBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostView)

        NSLayoutConstraint.activate([
            hostView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostView.topAnchor.constraint(equalTo: topAnchor),
            hostView.bottomAnchor.constraint(equalTo: bottomAnchor),
            searchBar.leadingAnchor.constraint(equalTo: hostView.leadingAnchor),
            searchBar.trailingAnchor.constraint(equalTo: hostView.trailingAnchor),
            searchBar.topAnchor.constraint(equalTo: hostView.topAnchor),
            searchBar.bottomAnchor.constraint(equalTo: hostView.bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard #available(iOS 26.0, *),
              let glassContentView,
              let searchFieldGlassView,
              let cancelButtonGlassView else { return }

        searchBar.layoutIfNeeded()

        let textField = searchBar.searchTextField
        let fieldFrame = textField.convert(textField.bounds, to: glassContentView)
        searchFieldGlassView.frame = fieldFrame
        searchFieldGlassView.layer.cornerRadius = fieldFrame.height / 2
        searchFieldGlassView.layer.cornerCurve = .continuous
        searchFieldGlassView.clipsToBounds = true

        let cancelButton = allSubviews(of: searchBar)
            .compactMap { $0 as? UIButton }
            .first { !$0.isDescendant(of: textField) && !$0.isHidden && $0.alpha > 0.01 }

        guard let cancelButton else {
            cancelButtonGlassView.isHidden = true
            return
        }

        let cancelFrame = cancelButton.convert(cancelButton.bounds, to: glassContentView)
        cancelButtonGlassView.frame = cancelFrame
        cancelButtonGlassView.layer.cornerRadius = cancelFrame.height / 2
        cancelButtonGlassView.layer.cornerCurve = .continuous
        cancelButtonGlassView.clipsToBounds = true
        cancelButtonGlassView.isHidden = cancelFrame.isEmpty
    }

    private func allSubviews(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap(allSubviews(of:))
    }
}

private struct SystemSearchField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let prompt: String

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> SearchBarGlassContainerView {
        let container = SearchBarGlassContainerView(frame: .zero)
        let searchBar = container.searchBar
        searchBar.delegate = context.coordinator
        searchBar.searchBarStyle = .default
        searchBar.placeholder = prompt
        searchBar.autocapitalizationType = .none
        searchBar.autocorrectionType = .no
        searchBar.returnKeyType = .search
        searchBar.setShowsCancelButton(false, animated: false)
        return container
    }

    func updateUIView(_ container: SearchBarGlassContainerView, context: Context) {
        context.coordinator.parent = self
        let searchBar = container.searchBar
        if searchBar.text != text {
            searchBar.text = text
        }
        if searchBar.showsCancelButton != isFocused {
            searchBar.setShowsCancelButton(isFocused, animated: searchBar.window != nil)
        }
        if isFocused, !searchBar.isFirstResponder {
            searchBar.becomeFirstResponder()
        } else if !isFocused, searchBar.isFirstResponder {
            searchBar.resignFirstResponder()
        }
    }

    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: SystemSearchField

        init(_ parent: SystemSearchField) {
            self.parent = parent
        }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            // During Chinese/Japanese/Korean IME composition UISearchBar sends
            // textDidChange for the unfinished marked (拼音) text. Do not use
            // that temporary text to filter conversations until composition
            // has been committed.
            guard searchBar.searchTextField.markedTextRange == nil else { return }
            parent.text = searchText
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            parent.isFocused = false
            searchBar.resignFirstResponder()
        }

        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            parent.isFocused = true
            searchBar.setShowsCancelButton(true, animated: true)
        }

        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
            parent.isFocused = false
        }

        func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
            parent.text = ""
            parent.isFocused = false
            searchBar.text = ""
            searchBar.setShowsCancelButton(false, animated: true)
            searchBar.resignFirstResponder()
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @Binding var isPresented: Bool

    @State private var snapshot = SidebarSnapshot.empty

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        viewModel.startNewChat(projectCWD: viewModel.selectedProjectCWD)
                        isPresented = false
                    } label: {
                        Label("新对话", systemImage: "square.and.pencil")
                            .fontWeight(.semibold)
                    }
                }

                Section("有项目") {
                    if snapshot.projectGroups.isEmpty {
                        Text("没有项目").foregroundStyle(.secondary)
                    }
                    ForEach(snapshot.projectGroups) { project in
                        NavigationLink(value: project.id) {
                            ProjectRow(project: project)
                                .equatable()
                        }
                    }
                }

                Section("无项目") {
                    if snapshot.noProjectThreads.isEmpty {
                        Text("没有对话").foregroundStyle(.secondary)
                    }
                    ForEach(snapshot.noProjectThreads) { thread in
                        ThreadRow(thread: thread)
                            .equatable()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                Task {
                                    await viewModel.openThread(thread, projectCWD: nil)
                                    isPresented = false
                                }
                            }
                            .swipeActions {
                                archiveButton(thread)
                            }
                    }
                }
            }
            .navigationTitle("项目与对话")
            .navigationDestination(for: String.self) { projectID in
                if let project = snapshot.project(id: projectID) {
                    ProjectThreadsView(project: project, threads: project.sortedThreads, isPresented: $isPresented)
                        .environmentObject(viewModel)
                } else {
                    Text("项目不存在")
                        .foregroundStyle(.secondary)
                }
            }
            .onAppear {
                snapshot = SidebarSnapshot(projects: viewModel.agentProjects)
            }
            .onReceive(viewModel.$projects.removeDuplicates()) { projects in
                snapshot = SidebarSnapshot(projects: viewModel.agentProjects)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { Task { await viewModel.refresh() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { isPresented = false }
                }
            }
        }
    }

    private func archiveButton(_ thread: CloudexThread) -> some View {
        Button(role: .destructive) {
            Task { await viewModel.archive(thread.id) }
        } label: {
            Label("归档", systemImage: "archivebox")
        }
    }
}


private struct SidebarSnapshot: Equatable {
    static let empty = SidebarSnapshot(projectGroups: [], noProjectThreads: [])

    let projectGroups: [CloudexProject]
    let noProjectThreads: [CloudexThread]

    init(projects: [CloudexProject]) {
        self.projectGroups = projects
            .filter { !$0.isNoProjectLike }
            .map { $0.withSortedThreads }
            .sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
        self.noProjectThreads = projects
            .filter(\.isNoProjectLike)
            .flatMap(\.threads)
            .sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
    }

    private init(projectGroups: [CloudexProject], noProjectThreads: [CloudexThread]) {
        self.projectGroups = projectGroups
        self.noProjectThreads = noProjectThreads
    }

    func project(id: String) -> CloudexProject? {
        projectGroups.first { $0.id == id }
    }
}

private extension CloudexProject {
    var sortedThreads: [CloudexThread] {
        threads.sorted { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }
    }

    var withSortedThreads: CloudexProject {
        CloudexProject(id: id, name: name, cwd: cwd, threads: sortedThreads, updatedAt: updatedAt)
    }
}

private struct ProjectThreadsView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    let project: CloudexProject
    let threads: [CloudexThread]
    @Binding var isPresented: Bool

    var body: some View {
        List {
            Section {
                Button {
                    viewModel.startNewChat(projectCWD: project.cwd)
                    isPresented = false
                } label: {
                    Label("在此项目中新建对话", systemImage: "square.and.pencil")
                }
            }

            Section("对话") {
                if threads.isEmpty {
                    Text("这个项目还没有对话").foregroundStyle(.secondary)
                }
                ForEach(threads) { thread in
                    ThreadRow(thread: thread)
                        .equatable()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            Task {
                                await viewModel.openThread(thread, projectCWD: project.cwd)
                                isPresented = false
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                Task { await viewModel.archive(thread.id) }
                            } label: {
                                Label("归档", systemImage: "archivebox")
                            }
                        }
                }
            }
        }
        .navigationTitle(project.displayName)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ProjectRow: View, Equatable {
    let project: CloudexProject

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder")
                .foregroundStyle(.blue)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(project.displayName)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(cloudexLocalized("%lld 个对话", Int64(project.threads.count)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct ThreadRow: View, Equatable {
    let thread: CloudexThread
    var projectTitle: String?
    var needsAction = false

    private var waiting: Bool {
        needsAction || thread.awaitingAction
    }

    private func metadata(updated: String, tint: Color, project: String?) -> some View {
        HStack(spacing: 6) {
            if waiting || thread.isActive {
                Text(cloudexLocalized(waiting ? "待处理" : "运行中"))
                    .fontWeight(.semibold)
                    .foregroundStyle(tint)
                    .layoutPriority(1)
            }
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
        return HStack(spacing: prominent ? 12 : 10) {
            Image(systemName: waiting ? "exclamationmark.bubble.fill" : thread.isActive ? "waveform" : "bubble.left")
                .font(.system(size: prominent ? 18 : 15, weight: .medium))
                .foregroundStyle(waiting || thread.isActive ? tint : CloudexTheme.secondary)
                .frame(width: prominent ? 36 : 24, height: 36)
                .background(prominent ? (waiting || thread.isActive ? tint : CloudexTheme.secondary).opacity(0.10) : .clear, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(thread.title)
                    .font(prominent ? .body.weight(.semibold) : .subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if prominent || waiting || thread.isActive || !updated.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        metadata(updated: updated, tint: tint, project: projectTitle)
                        if let projectTitle {
                            VStack(alignment: .leading, spacing: 3) {
                                metadata(updated: updated, tint: tint, project: nil)
                                Text(projectTitle).lineLimit(2).multilineTextAlignment(.leading)
                            }
                        }
                    }
                    .font(.footnote)
                    .foregroundStyle(CloudexTheme.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !prominent {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, prominent ? 8 : 5)
        .frame(minHeight: 44)
    }
}
