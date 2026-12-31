import SwiftUI
import gitdiff
import UIKit
import QuickLook
import Foundation
import PhotosUI

private enum ConversationSubpage: Hashable {
    case conversation
    case files
    case review
}

// Only the composer observes keystrokes; the message tree does not re-render.
private struct ComposerDraftScope<Content: View>: View {
    @ObservedObject var draft: ComposerDraft
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

struct AttachmentThumbnail: View {
    let path: String
    let client: APIClient
    @State private var loadedKey: String?
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        let key = client.cacheScope + "|" + path
        Group {
            if loadedKey == key, let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: failed ? "photo.badge.exclamationmark" : "photo")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.tertiarySystemFill))
            }
        }
        .task(id: key) {
            image = nil
            failed = false
            loadedKey = key
            let cached = await AttachmentImageCache.cachedImage(path: path, server: client.cacheScope)
            guard !Task.isCancelled else { return }
            image = cached
            guard image == nil else { return }
            do {
                let data: Data
                if path.hasPrefix("data:image/"), let encoded = path.split(separator: ",", maxSplits: 1).last,
                   let decoded = Data(base64Encoded: String(encoded)) {
                    data = decoded
                } else {
                    if let url = URL(string: path), ["http", "https"].contains(url.scheme ?? "") {
                        let (download, response) = try await URLSession.shared.download(from: url)
                        defer { try? FileManager.default.removeItem(at: download) }
                        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
                              (try download.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 50 * 1024 * 1024 else { throw URLError(.cannotDecodeContentData) }
                        data = try Data(contentsOf: download)
                    } else { data = try await client.download("/api/file", queryItems: [URLQueryItem(name: "path", value: path)]) }
                }
                guard !Task.isCancelled else { return }
                let prepared = await AttachmentImageCache.prepare(data, path: path, server: client.cacheScope)
                guard !Task.isCancelled else { return }
                image = prepared
                failed = image == nil
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

private struct ComposerTextInput: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.isScrollEnabled = true
        view.clipsToBounds = true
        // Keep CLI flags and quoted strings verbatim in the composer.
        view.smartDashesType = .no
        view.smartQuotesType = .no
        view.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        view.textContainer.lineFragmentPadding = 0
        view.accessibilityIdentifier = "message-input"
        view.accessibilityLabel = cloudexLocalized("消息输入框")
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.markedTextRange == nil, view.text != text {
            view.text = text
            view.invalidateIntrinsicContentSize()
        }
        if context.coordinator.requestedFocus != focused {
            context.coordinator.requestedFocus = focused
            if focused && !view.isFirstResponder { view.becomeFirstResponder() }
            if !focused && view.isFirstResponder { view.resignFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let maximum = (uiView.font?.lineHeight ?? 22) * 5 + 20
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: min(maximum, max(44, ceil(height))))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerTextInput
        var requestedFocus = false
        init(_ parent: ComposerTextInput) { self.parent = parent }
        func textViewDidChange(_ view: UITextView) {
            parent.text = view.text
            view.invalidateIntrinsicContentSize()
        }
        func textViewDidBeginEditing(_ view: UITextView) {
            if !parent.focused { parent.focused = true }
        }
        func textViewDidEndEditing(_ view: UITextView) {
            if parent.focused { parent.focused = false }
        }
    }
}


struct ContentView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @StateObject private var chatListActions = ChatListActions()
    @StateObject private var speechInput = SpeechInputController()
    let expectedThreadID: String?
    let onToggleDirectory: (() -> Void)?
    let showsDirectoryButton: Bool
    let onClose: (() -> Void)?
    @State private var showingFilePicker = false
    @State private var attachmentGeneration: Int?
    @State private var filePreview: FilePreviewRequest?
    @State private var editingQueueItem: QueuedMessageEdit?
    @State private var showingPhotosPicker = false
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var latestVisible = true
    @State private var footerID = "chat-footer-" + UUID().uuidString
    @State private var messageTextHighlight: MessageTextHighlight?
    @State private var loadingJump: PendingMessageJump?
    @State private var collapseProcessRequest = 0
    @State private var floatingCollapseVisible = false
    @State private var showingConversationInfo = false
    @State private var showingMessageDirectory = false
    @State private var taskTimerTurnID: String?
    @State private var taskTimerStartedAt: Double?
    @State private var taskTimerCompletedAt: Double?
    @State private var taskTimerHidden = true
    @State private var composerFocused = false
    @State private var showingSubagents = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var editingUserMessage: SentMessageEditContext?

    init(
        expectedThreadID: String? = nil,
        onToggleDirectory: (() -> Void)? = nil,
        showsDirectoryButton: Bool = true,
        onClose: (() -> Void)? = nil
    ) {
        self.expectedThreadID = expectedThreadID
        self.onToggleDirectory = onToggleDirectory
        self.showsDirectoryButton = showsDirectoryButton
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 0) {
        if let origin = viewModel.sourceConversation, expectedThreadID == viewModel.selectedThreadID {
            Button {
                composerFocused = false
                Task { await viewModel.openSourceConversation(origin.id, from: expectedThreadID) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch").accessibilityHidden(true)
                    Text("原对话").fontWeight(.semibold).fixedSize()
                    Text(origin.title).foregroundStyle(CloudexTheme.secondary)
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").font(.caption.weight(.medium)).accessibilityHidden(true)
                }
                .font(.subheadline)
                .foregroundStyle(CloudexTheme.accent)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(CloudexTheme.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("open-source-conversation")
            .accessibilityLabel(cloudexLocalized("返回原对话，%@", origin.title))
            .disabled(viewModel.isBusy)
            .padding(.horizontal, 14)
            .padding(.top, 6)
        }
        if !viewModel.selectedSubagents.isEmpty {
            Button { showingSubagents = true } label: {
                SubagentSummary(agents: viewModel.selectedSubagents).equatable()
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("subagent-summary")
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 4)
        }
        ZStack {
            liquidBackground
            chat
            if floatingCollapseVisible {
                VStack {
                    HStack {
                        Button {
                            collapseProcessRequest += 1
                            floatingCollapseVisible = false
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.caption.weight(.bold))
                                .frame(width: 34, height: 34)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .liquidGlass(in: Circle(), interactive: true)
                        .accessibilityLabel(cloudexLocalized("收起查看过程"))
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 14)
                    .padding(.top, 14)
                    Spacer(minLength: 0)
                }
                .transition(.scale.combined(with: .opacity))
                .zIndex(10)
            }
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                if !latestVisible || viewModel.isViewingSearchWindow {
                    HStack {
                        Spacer(minLength: 0)
                        Button {
                            showLatestChatContent()
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.body.weight(.semibold))
                                .frame(width: 42, height: 42)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .liquidGlass(in: Circle(), interactive: true)
                        .shadow(color: .black.opacity(0.1), radius: 10, y: 4)
                        .accessibilityLabel("滚动到最新消息")
                        .transition(.scale.combined(with: .opacity))
                        Spacer(minLength: 0)
                    }
                    .padding(.bottom, 6)
                }
            }
            .animation(.easeInOut(duration: 0.18), value: latestVisible)
        }
        .clipped()
        if !viewModel.isReadOnlyConversation {
            ComposerDraftScope(draft: viewModel.composerDraft) {
                composer
            }
        }
        }
        .background(CloudexTheme.canvas)
        .environment(\.previewClient, viewModel.client)
        .environment(\.previewRoot, viewModel.selectedThread?.cwd ?? viewModel.selectedProjectCWD ?? "")
        .environment(\.openURL, OpenURLAction { url in
            let root = viewModel.selectedThread?.cwd ?? viewModel.selectedProjectCWD ?? ""
            if let path = FilePreviewRequest.resolve(url, root: root) {
                filePreview = FilePreviewRequest(path: path, client: viewModel.client, root: root)
                return .handled
            }
            return ["http", "https", "mailto"].contains(url.scheme ?? "") ? .systemAction : .discarded
        })
        .sheet(item: $filePreview) { FilePreviewSheet(request: $0) }
        .sheet(item: $editingUserMessage) { context in
            SentMessageEditor(viewModel: viewModel, context: context)
                .protectEdits(viewModel)
        }
        .sheet(isPresented: $showingSubagents) {
            SubagentDirectoryView(parent: viewModel)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(cloudexLocalized("关闭"))
                    .accessibilityIdentifier("subagents-close")
                }
            }
            #if DEBUG
            if !viewModel.isReadOnlyConversation, ProcessInfo.processInfo.arguments.contains("--ui-subagents-fixture") {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { viewModel.completeUISubagentFixture() } label: {
                        Image(systemName: "checkmark.circle")
                    }
                    .accessibilityLabel("模拟子智能体完成")
                    .accessibilityIdentifier("subagents-complete-fixture")
                }
            }
            if ProcessInfo.processInfo.arguments.contains("--ui-stream-fixture") {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(viewModel.liveRunning ? "流式进行中" : "模拟连续回复") { viewModel.startUIFixtureStream() }
                }
            }
            #endif
            if let input = viewModel.visibleInput {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        viewModel.presentedInput = input
                    } label: {
                        Image(systemName: "questionmark.bubble")
                    }
                    .accessibilityLabel("回答 Codex 问题")
                }
            }
            ToolbarItem(placement: .principal) {
                if viewModel.selectedThread != nil {
                    Button { showingConversationInfo = true } label: { conversationTitle }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("conversation-info")
                        .accessibilityHint("查看对话信息")
                } else {
                    conversationTitle
                }
            }
            if showsDirectoryButton {
                if let onToggleDirectory {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: onToggleDirectory) {
                            Image(systemName: "list.bullet")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("打开侧边面板")
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showingMessageDirectory = true
                        } label: {
                            Image(systemName: "list.bullet")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("打开侧边面板")
                    }
                }
            }
        }
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar(.visible, for: .navigationBar)
        .onAppear {
            prepareNewChatRouteIfNeeded()
        }
        .onDisappear { speechInput.stop() }
        .onChange(of: viewModel.conversationGeneration) { _, _ in
            showingConversationInfo = false
            messageTextHighlight = nil
            loadingJump = nil
            editingQueueItem = nil
            showingFilePicker = false
            showingPhotosPicker = false
            selectedPhoto = nil
            attachmentGeneration = nil
            filePreview = nil
            speechInput.stop()
        }
        .task(id: "\(viewModel.serverURL)|\(viewModel.selectedThreadID ?? "new")|\(viewModel.selectedAgentProvider)") {
            guard !viewModel.isReadOnlyConversation else { return }
            async let queue: Void = viewModel.loadMessageQueue()
            async let modes: Void = viewModel.loadCollaborationModes()
            _ = await (queue, modes)
        }
        .sheet(item: $editingQueueItem) { edit in
            QueuedMessageEditor(viewModel: viewModel, edit: edit)
        }
        .alert("语音输入", isPresented: Binding(
            get: { speechInput.errorMessage != nil },
            set: { if !$0 { speechInput.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { speechInput.errorMessage = nil }
        } message: {
            Text(speechInput.errorMessage ?? "")
        }
        .sheet(isPresented: $showingFilePicker) {
            RemoteFilePickerView(
                isPresented: $showingFilePicker,
                initialPath: viewModel.selectedProjectCWD ?? viewModel.selectedThread?.cwd ?? viewModel.projects.first?.cwd ?? ""
            ) { file in
                if attachmentGeneration == viewModel.conversationGeneration { viewModel.attach(file) }
            }
            .environmentObject(viewModel)
        }
        .photosPicker(isPresented: $showingPhotosPicker, selection: $selectedPhoto, matching: .images)
        .onChange(of: selectedPhoto) { _, item in
            guard let item else { return }
            guard let generation = attachmentGeneration, generation == viewModel.conversationGeneration else {
                selectedPhoto = nil
                return
            }
            Task {
                defer { if selectedPhoto == item { selectedPhoto = nil } }
                guard let data = try? await item.loadTransferable(type: Data.self) else {
                    guard generation == viewModel.conversationGeneration, selectedPhoto == item, !Task.isCancelled else { return }
                    viewModel.status = cloudexLocalized("无法读取所选照片")
                    return
                }
                let jpeg = await Task.detached(priority: .userInitiated) {
                    CloudexPhoto.jpeg(from: data)
                }.value
                guard generation == viewModel.conversationGeneration, selectedPhoto == item, !Task.isCancelled else { return }
                guard let jpeg else { viewModel.status = cloudexLocalized("无法读取所选照片"); return }
                _ = await viewModel.attachPhoneImage(jpeg)
            }
        }
        .sheet(item: $viewModel.presentedInput) { input in
            InputRequestSheet(input: input)
                .environmentObject(viewModel)
                .protectEdits(viewModel)
        }
        .sheet(isPresented: $showingConversationInfo) {
            ConversationInfoSheet()
                .environmentObject(viewModel)
                .id(viewModel.conversationGeneration)
        }
        .sheet(isPresented: $showingMessageDirectory) {
            NavigationStack {
                MessageJumpListView(onSelect: { messageID, turnID, query in
                    guard let threadID = viewModel.selectedThreadID else { return }
                    viewModel.requestMessageJump(threadID: threadID, messageID: messageID, turnID: turnID, query: query)
                })
                .environmentObject(viewModel)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showingMessageDirectory = false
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
        .onChange(of: viewModel.detail, initial: true) { _, _ in syncTaskTimerState() }
        .onChange(of: viewModel.liveRunning, initial: true) { _, _ in syncTaskTimerState() }
        .onChange(of: viewModel.renderedMessages) { _, _ in fulfillPendingMessageJumpIfPossible() }
        .onChange(of: viewModel.isOpeningThread) { _, opening in
            if !opening { fulfillPendingMessageJumpIfPossible() }
        }
        .onChange(of: viewModel.pendingMessageJump, initial: true) { _, _ in fulfillPendingMessageJumpIfPossible() }
        .onReceive(viewModel.$threadNavigationRequest) { request in
            if let request, request.showLatest, request.threadID == expectedThreadID,
               request.threadID == viewModel.selectedThreadID { showLatestChatContent() }
        }
    }

    private var liquidBackground: some View {
        CloudexTheme.canvas
        .ignoresSafeArea()
    }

    private var conversationTitle: some View {
        VStack(spacing: 1) {
            HStack(spacing: 4) {
                Text(viewModel.navigationTitle)
                    .font(.headline)
                    .lineLimit(1)
                if viewModel.selectedThread != nil {
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(CloudexTheme.secondary)
                        .accessibilityHidden(true)
                }
            }
            HStack(spacing: 5) {
                let indicator = navigationIndicator
                Image(systemName: indicator.symbol)
                    .font(.system(size: indicator.symbol == "circle.fill" ? 6 : 11, weight: .medium))
                    .foregroundStyle(indicator.tint)
                    .accessibilityHidden(true)
                Text(navigationActivity)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .foregroundStyle(CloudexTheme.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(navigationActivity)
        }
        .frame(maxWidth: 220, minHeight: 44)
        .contentShape(Rectangle())
    }

    private var navigationIndicator: (symbol: String, tint: Color) {
        if !viewModel.isConnected { return ("wifi.slash", CloudexTheme.attention) }
        if viewModel.isReadOnlyConversation {
            let agent = viewModel.selectedThreadSnapshot ?? viewModel.selectedThread
            return (agent?.activitySymbol ?? "questionmark", agent?.activityTint ?? CloudexTheme.secondary)
        }
        if viewModel.awaitingAction { return ("exclamationmark.bubble.fill", CloudexTheme.attention) }
        return (viewModel.active ? "waveform" : "circle.fill", CloudexTheme.accent)
    }

    private var navigationActivity: String {
        if !viewModel.isConnected { return cloudexLocalized("未连接") }
        if viewModel.isReadOnlyConversation {
            return (viewModel.selectedThreadSnapshot ?? viewModel.selectedThread)?.agentActivityTitle ?? cloudexLocalized("状态未知")
        }
        if viewModel.awaitingAction { return cloudexLocalized("待处理") }
        if viewModel.isReceivingReply { return cloudexLocalized("正在回复") }
        if viewModel.active { return cloudexLocalized("运行中") }
        if let project = viewModel.selectedProject { return project.displayName }
        if viewModel.isCreatingNew, let cwd = viewModel.selectedProjectCWD, !cwd.isEmpty {
            return (cwd as NSString).lastPathComponent
        }
        return viewModel.serverProfileTitle
    }

    private var chat: some View {
        let ready = isExpectedChatReady && viewModel.conversationLoadState != .loading
        let messages = ready ? viewModel.activityPreferences.visibleMessages(viewModel.renderedMessages) : []
        let rows = ready && hasChatFooter
            ? messages + [ChatMessage(id: footerID, role: .system, text: "")]
            : messages
        return NativeChatList(
            conversationID: "\(viewModel.selectedServerProfileID ?? "")|\(expectedThreadID ?? "")",
            rows: rows,
            ready: ready,
            hasMore: viewModel.hasMoreHistory,
            loadingOlder: viewModel.isLoadingOlderTurns,
            presentationKey: "\(viewModel.active)|\(collapseProcessRequest)|\(messageTextHighlight?.messageID ?? "")|\(messageTextHighlight?.query ?? "")|\(viewModel.serverURL)|\(viewModel.client.cacheScope)|\(viewModel.chatDetails)",
            actions: chatListActions,
            onLatestVisibilityChanged: { latestVisible = $0 },
            onLoadOlder: { Task { await viewModel.loadOlderTurns() } }
        ) { message in
            if message.id == footerID {
                ChatFooter(viewModel: viewModel, onQuickFill: fillComposer,
                           onSendPendingSteer: { submit { await $0.sendPendingSteer() } },
                           editingQueueItem: $editingQueueItem)
            } else {
                MessageBubble(
                    viewModel: viewModel, client: viewModel.client, isActive: viewModel.active,
                    allowsConversationActions: !viewModel.isReadOnlyConversation,
                    allowsMessageEdit: viewModel.canEditUserMessage(message),
                    message: message, preferences: viewModel.chatDetails,
                    highlightQuery: messageTextHighlight?.messageID == message.id ? messageTextHighlight?.query : nil,
                    collapseRequest: $collapseProcessRequest,
                    onQuickFill: fillComposer,
                    onEdit: {
                        composerFocused = false
                        editingUserMessage = viewModel.sentMessageEditContext(message)
                    },
                    onFork: { await viewModel.forkAssistantMessage(message) },
                    onProcessInteraction: { _ in chatListActions.preserveReadingPosition() },
                    onFloatingProcessCollapse: { chatListActions.preserveReadingPosition() },
                    onFloatingStateChange: { floatingCollapseVisible = $0 }
                )
                .environmentObject(viewModel)
                .environment(\.previewClient, viewModel.client)
                .environment(\.previewRoot, viewModel.selectedThread?.cwd ?? viewModel.selectedProjectCWD ?? "")
                .environment(\.openURL, OpenURLAction { url in
                    let root = viewModel.selectedThread?.cwd ?? viewModel.selectedProjectCWD ?? ""
                    if let path = FilePreviewRequest.resolve(url, root: root) {
                        filePreview = FilePreviewRequest(path: path, client: viewModel.client, root: root)
                        return .handled
                    }
                    return ["http", "https", "mailto"].contains(url.scheme ?? "") ? .systemAction : .discarded
                })
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("message-\(message.id)")
            }
        }
        .overlay {
            if rows.isEmpty {
                if viewModel.conversationLoadState == .loading {
                    ProgressView("正在打开对话…")
                } else if case let .failed(error) = viewModel.conversationLoadState {
                    VStack(spacing: 12) {
                        Text(error).foregroundStyle(.secondary)
                        Button("重试") {
                            if let thread = viewModel.selectedThread ?? viewModel.selectedThreadSnapshot {
                                Task { await viewModel.openThread(thread, projectCWD: viewModel.selectedProjectCWD) }
                            } else if let id = viewModel.selectedThreadID {
                                Task { await viewModel.loadThread(id, force: true) }
                            }
                        }
                    }
                } else {
                    CloudexEmptyState(symbol: "bubble.left.and.text.bubble.right",
                        title: viewModel.isCreatingNew ? "" : "这段对话还没有消息",
                        detail: viewModel.isReadOnlyConversation ? "子智能体开始活动后，过程会显示在这里。" : "写下指令，或添加图片和文件。")
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var speedMenu: some View {
        Menu {
            Picker("选择响应速度", selection: Binding(
                get: { viewModel.selectedServiceTierID },
                set: { viewModel.selectServiceTier($0) }
            )) {
                Text("跟随会话").tag("")
                Text("标准").tag("default")
                ForEach(viewModel.availableServiceTiers) { tier in
                    Text(cloudexLocalized("%@（可能额外收费）", tier.title)).tag(tier.id)
                }
            }
        } label: {
            Label("响应速度", systemImage: "bolt")
        }
    }

    private var modelAccessibilityValue: String {
        var values = [viewModel.compactModelTitle, viewModel.selectedEffortTitle]
        if !viewModel.availableServiceTiers.isEmpty { values.append(viewModel.selectedServiceTierTitle) }
        return values.joined(separator: " · ")
    }

    private var composer: some View {
        VStack(spacing: 1) {
            if let review = viewModel.composerDraft.queueReview {
                HStack(spacing: 8) {
                    if review.received {
                        Text("原消息已入队。请核对草稿，避免重复发送。")
                        Button("已核对，继续编辑") {
                            if viewModel.composerDraft.queueReview?.id == review.id {
                                viewModel.composerDraft.setQueueReview(nil)
                            }
                        }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("queue-review-finish")
                    } else if let item = viewModel.queueItems.first(where: { $0.id == review.id }) {
                        Text(cloudexLocalized(item.status == "uploading"
                            ? "核对期间暂停发送。请在原消息菜单中重试入队或取消入队。"
                            : "请核对待处理消息，再移除原消息或继续队列。"))
                    } else {
                        Text("已恢复草稿。请先同步队列核对是否已接收，避免重复发送。")
                        Button("核对发送结果") { Task { await viewModel.loadMessageQueue() } }
                            .frame(minHeight: 44)
                    }
                }
                .font(.footnote)
                .foregroundStyle(CloudexTheme.attention)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 5)
                .accessibilityIdentifier("queue-review")
            }
            if !viewModel.attachedFiles.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(viewModel.attachedFiles) { file in
                            HStack(spacing: 5) {
                                if file.isImage {
                                    AttachmentThumbnail(path: file.path, client: viewModel.client)
                                        .frame(width: 64, height: 48)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .accessibilityIdentifier("attachment-thumbnail")
                                } else {
                                    Image(systemName: "doc")
                                    Text(file.name).lineLimit(1).frame(maxWidth: 180)
                                }
                                Button { viewModel.removeAttachment(file) } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel("移除\(file.name)")
                            }
                            .font(.footnote)
                            .padding(.leading, 7)
                            .padding(.vertical, 4)
                            .background(CloudexTheme.accent.opacity(0.075),
                                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }

            if typeSize.isAccessibilitySize {
                HStack(spacing: 3) {
                    attachmentAndVoiceControls
                    Spacer(minLength: 0)
                    executionModeMenu
                }
                .padding(.horizontal, 8)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) { modelMenu; usageControls }
                        .padding(.horizontal, 8)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        attachmentAndVoiceControls
                        modelMenu
                        executionModeMenu
                        usageControls
                    }
                    .padding(.horizontal, 8)
                }
            }

            composerControlStack
        }
        .padding(.top, viewModel.attachedFiles.isEmpty ? 3 : 10)
        .padding(.bottom, 6)
        .background(CloudexTheme.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(composerFocused ? CloudexTheme.accent.opacity(0.65) : CloudexTheme.line.opacity(0.68),
                              lineWidth: composerFocused ? 1.2 : 0.8)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 12)
        .padding(.top, 5)
        .padding(.bottom, 6)
        .background(CloudexTheme.canvas)
    }

    private var modelMenu: some View {
        Menu {
            if viewModel.selectedAgentProvider == .codex {
                Picker("工作模式（下条消息生效）", selection: Binding(
                    get: { viewModel.collaborationMode }, set: { viewModel.selectCollaborationMode($0) }
                )) {
                    ForEach(viewModel.collaborationModes, id: \.self) { mode in
                        Text(cloudexLocalized(mode == "plan" ? "计划模式" : "普通执行")).tag(mode)
                    }
                }
                if let error = viewModel.collaborationModeError { Text(error) }
            }
            Button {
                Task { await viewModel.loadModelsIfNeeded(force: true) }
            } label: {
                Label("刷新模型列表", systemImage: "arrow.clockwise")
            }

            Menu {
                if viewModel.modelsForSelectedProvider.isEmpty {
                    Button {
                        Task { await viewModel.loadModelsIfNeeded(force: true) }
                    } label: {
                        Label("读取模型列表", systemImage: "arrow.clockwise")
                    }
                } else {
                    Picker("选择模型", selection: Binding(
                        get: { viewModel.selectedModelID },
                        set: { viewModel.selectModel($0) }
                    )) {
                        ForEach(viewModel.modelsForSelectedProvider, id: \.identifier) { model in
                            Text(model.title).tag(model.identifier)
                        }
                    }
                }
            } label: {
                Label("模型", systemImage: "cpu")
            }

            Menu {
                if viewModel.availableEfforts.isEmpty {
                    Text("默认")
                } else {
                    Picker("选择推理强度", selection: Binding(
                        get: { viewModel.selectedEffortID },
                        set: { viewModel.selectEffort($0) }
                    )) {
                        ForEach(viewModel.availableEfforts) { effort in
                            Text(effort.title).tag(effort.reasoningEffort)
                        }
                    }
                }
            } label: {
                Label("推理强度", systemImage: "gauge.with.dots.needle.67percent")
            }
            if !viewModel.availableServiceTiers.isEmpty { speedMenu }
        } label: {
            HStack(spacing: 5) {
                Text(viewModel.compactModelTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if viewModel.selectedAgentProvider == .codex && viewModel.collaborationMode == "plan" {
                    Text("计划").foregroundStyle(CloudexTheme.accent)
                }
                Text("·")
                    .foregroundStyle(.secondary)
                Text(viewModel.selectedEffortTitle)
                    .lineLimit(1)
                if !viewModel.selectedServiceTierID.isEmpty {
                    Text(viewModel.selectedServiceTierTitle)
                        .lineLimit(1)
                        .foregroundStyle(CloudexTheme.accent)
                }
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            // Keep the capsule intrinsic to the model/effort labels.
            // A maxWidth frame makes SwiftUI consume the remaining
            // toolbar width, which appears as an empty tail.
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background(CloudexTheme.accent.opacity(0.085), in: Capsule())
        .foregroundStyle(CloudexTheme.accent)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("切换模型和推理强度")
        .accessibilityValue(modelAccessibilityValue)
        .task(id: viewModel.serverURL) { await viewModel.loadModelsIfNeeded() }
    }

    private var executionModeMenu: some View {
        Group {
            if viewModel.selectedAgentProvider == .claude {
                Menu {
                    Picker("模式", selection: Binding(
                        get: { viewModel.claudeMode },
                        set: { viewModel.selectClaudeMode($0) }
                    )) {
                        ForEach(ClaudeExecutionMode.allCases) { mode in
                            Label(mode.title, systemImage: mode.systemImage).tag(mode)
                        }
                    }
                } label: {
                    Label(viewModel.claudeMode.title, systemImage: viewModel.claudeMode.systemImage)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .contentShape(Capsule())
                }
            } else {
                Menu {
                    Picker("模式", selection: Binding(
                        get: { viewModel.codexMode },
                        set: { viewModel.selectCodexMode($0) }
                    )) {
                        ForEach(CodexExecutionMode.allCases) { mode in
                            Label(mode.title, systemImage: mode.systemImage).tag(mode)
                        }
                    }
                } label: {
                    Label(viewModel.codexMode.title, systemImage: viewModel.codexMode.systemImage)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .contentShape(Capsule())
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(CloudexTheme.secondary)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .layoutPriority(0)
        .accessibilityLabel("切换执行模式")
    }

    @ViewBuilder
    private var usageControls: some View {
        if viewModel.chatDetails.statistics {
            taskTimerBubble

            Button {
                showingConversationInfo = true
            } label: {
                Text(contextRemainingLabel)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .liquidGlass(in: Capsule(), interactive: true)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .accessibilityLabel("查看本轮 Token 使用量")
        }
    }

    private var agentBuiltInCommands: [AgentBuiltInCommand] {
        guard viewModel.selectedAgentProvider != .codex else { return [] }
        return [
            AgentBuiltInCommand(command: "/model", title: "model", detail: "查看或切换模型", argumentHint: "<name>"),
            AgentBuiltInCommand(command: "/effort", title: "effort", detail: "设置推理强度", argumentHint: "<low|medium|high|xhigh|max|ultracode|auto>"),
            AgentBuiltInCommand(command: "/branch", title: "branch", detail: "创建当前对话分支", argumentHint: "[name]"),
            AgentBuiltInCommand(command: "/cd", title: "cd", detail: "查看或切换工作目录", argumentHint: "<path>"),
            AgentBuiltInCommand(command: "/compact", title: "compact", detail: "压缩当前上下文", argumentHint: "[instructions]"),
            AgentBuiltInCommand(command: "/context", title: "context", detail: "查看上下文使用情况", argumentHint: nil),
            AgentBuiltInCommand(command: "/status", title: "status", detail: "查看当前会话状态", argumentHint: nil),
            AgentBuiltInCommand(command: "/usage", title: "usage", detail: "查看用量", argumentHint: nil),
            AgentBuiltInCommand(command: "/cost", title: "cost", detail: "查看本轮成本", argumentHint: nil),
            AgentBuiltInCommand(command: "/resume", title: "resume", detail: "恢复会话", argumentHint: "[session]"),
            AgentBuiltInCommand(command: "/rename", title: "rename", detail: "重命名当前会话", argumentHint: "<name>"),
            AgentBuiltInCommand(command: "/permissions", title: "permissions", detail: "查看权限设置", argumentHint: nil),
            AgentBuiltInCommand(command: "/memory", title: "memory", detail: "查看记忆设置", argumentHint: nil),
            AgentBuiltInCommand(command: "/mcp", title: "mcp", detail: "管理 MCP 连接", argumentHint: nil),
            AgentBuiltInCommand(command: "/agents", title: "agents", detail: "管理子代理", argumentHint: nil),
            AgentBuiltInCommand(command: "/skills", title: "skills", detail: "查看可用技能", argumentHint: nil),
            AgentBuiltInCommand(command: "/doctor", title: "doctor", detail: "诊断 Claude 环境", argumentHint: nil),
            AgentBuiltInCommand(command: "/debug", title: "debug", detail: "查看调试信息", argumentHint: nil),
            AgentBuiltInCommand(command: "/verify", title: "verify", detail: "验证当前任务", argumentHint: nil),
            AgentBuiltInCommand(command: "/init", title: "init", detail: "初始化项目配置", argumentHint: nil),
        ]
    }

    private var slashSuggestions: [AgentBuiltInCommand] {
        let input = viewModel.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.hasPrefix("/"), !input.contains("\n") else { return [] }
        let parts = input.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        let command = String(parts[0]).lowercased()
        if parts.count > 1 {
            guard let item = agentBuiltInCommands.first(where: { $0.command == command }), command == "/effort" else { return [] }
            let prefix = String(parts[1]).lowercased()
            return ["low", "medium", "high", "xhigh", "max", "ultracode", "auto"]
                .filter { prefix.isEmpty || $0.hasPrefix(prefix) }
                .map { AgentBuiltInCommand(command: "\(command) \($0)", title: $0, detail: item.detail, argumentHint: nil) }
        }
        return agentBuiltInCommands.filter { item in
            command == "/" || item.command.hasPrefix(command)
        }
    }

    private func fillComposer(_ text: String) {
        speechInput.stop()
        if !text.isEmpty, viewModel.draft != text, !viewModel.draft.hasSuffix("\n\n" + text) {
            viewModel.draft = [viewModel.draft, text].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        composerFocused = true
    }

    private func submit(_ action: @escaping @MainActor (AppViewModel) async -> Void) {
        speechInput.stop()
        let generation = viewModel.conversationGeneration
        Task {
            guard generation == viewModel.conversationGeneration else { return }
            await action(viewModel)
        }
    }

    private func toggleDictation() {
        guard !speechInput.isRecording else { speechInput.stop(); return }
        let generation = viewModel.conversationGeneration
        var expected = viewModel.draft
        let prefix = expected.isEmpty ? "" : expected + " "
        speechInput.start { [weak viewModel, weak speechInput] transcript in
            guard let viewModel, generation == viewModel.conversationGeneration,
                  viewModel.draft == expected else {
                speechInput?.stop()
                return
            }
            expected = prefix + transcript
            viewModel.draft = expected
        }
    }

    private var attachmentAndVoiceControls: some View {
        Group {
            Menu {
                Button {
                    attachmentGeneration = viewModel.conversationGeneration
                    showingFilePicker = true
                } label: {
                    Label("电脑文件", systemImage: "folder")
                }
                Button {
                    attachmentGeneration = viewModel.conversationGeneration
                    showingPhotosPicker = true
                } label: {
                    Label("手机照片", systemImage: "photo")
                }
            } label: {
                Image(systemName: "paperclip")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("添加附件")

            Button(action: toggleDictation) {
                Image(systemName: speechInput.isRecording ? "stop.circle.fill" : "mic")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(speechInput.isRecording ? Color.red : Color.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(cloudexLocalized(speechInput.isRecording ? "停止语音输入" : "开始语音输入"))

            if !agentBuiltInCommands.isEmpty {
                Menu {
                    ForEach(agentBuiltInCommands) { item in
                        Button {
                            if item.argumentHint != nil {
                                fillComposer("\(item.command) ")
                            } else {
                                submit { await $0.sendBuiltInCommand(item.command) }
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("/\(item.title)")
                                Text(item.argumentHint.map { "\(cloudexLocalized(item.detail))  \($0)" } ?? cloudexLocalized(item.detail))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } label: {
                    Text("/")
                        .font(.system(size: 22, weight: .medium, design: .rounded))
                        .frame(width: 38, height: 34)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .liquidGlass(in: Capsule(), interactive: true)
                .accessibilityLabel("打开内置命令")
            }
            if speechInput.isRecording {
                Text("正在听写")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
    }

    private var composerControlStack: some View {
            HStack(alignment: .bottom, spacing: 4) {
                ComposerTextInput(text: Binding(get: { viewModel.draft }, set: {
                                      speechInput.stop()
                                      viewModel.draft = $0
                                  }),
                                  focused: Binding(get: { composerFocused }, set: { composerFocused = $0 }))
                    .overlay(alignment: .topLeading) {
                        if viewModel.draft.isEmpty {
                            Text(cloudexLocalized(viewModel.selectedThreadID == nil ? "向 Codex 发送新指令…" : "继续发送指令…"))
                                .foregroundStyle(CloudexTheme.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 10)
                                .allowsHitTesting(false)
                        }
                    }

                if viewModel.active || (!viewModel.queueItems.isEmpty && (!viewModel.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !viewModel.attachedFiles.isEmpty)) {
                    if viewModel.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && viewModel.attachedFiles.isEmpty {
                        Button { Task { await viewModel.stop() } } label: {
                            Image(systemName: "stop.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(CloudexTheme.onAction)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .background(Color.primary, in: Circle())
                        .disabled(viewModel.isBusy)
                        .accessibilityLabel("停止任务")
                    } else {
                        Button {
                            speechInput.stop()
                            viewModel.queueSteerDraft()
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.body.bold())
                                .foregroundStyle(CloudexTheme.onAction)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .background(CloudexTheme.accent, in: Circle())
                        .accessibilityLabel(cloudexLocalized("等待发送"))
                        .contextMenu {
                            if viewModel.active && viewModel.selectedAgentProvider == .codex {
                                Button("立即补充当前任务") { submit { await $0.sendDraftAsSteer() } }
                            }
                        }
                        .opacity(viewModel.composerDraft.queueReview == nil ? 1 : 0.45)
                        .disabled(viewModel.composerDraft.queueReview != nil)
                    }
                } else {
                    Button { submit { await $0.send() } } label: {
                        Group {
                            Image(systemName: "arrow.up")
                                .font(.body.bold())
                                .foregroundStyle(CloudexTheme.onAction)
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .background(CloudexTheme.accent, in: Circle())
                    .opacity(isSendButtonDisabled ? 0.45 : 1)
                    .disabled(isSendButtonDisabled)
                    .accessibilityLabel("发送消息")
                }
            }
            .padding(.trailing, 7)
            .padding(.leading, 10)
            .overlay(alignment: .bottomLeading) {
                if !slashSuggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(slashSuggestions.prefix(8)) { item in
                            Button {
                                guard slashSuggestions.contains(where: { $0.command == item.command }) else { return }
                                speechInput.stop()
                                if item.argumentHint != nil {
                                    viewModel.draft = "\(item.command) "
                                    composerFocused = true
                                } else {
                                    if !viewModel.isBusy && !viewModel.active { viewModel.draft = "" }
                                    submit { await $0.sendBuiltInCommand(item.command) }
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Text(item.command)
                                        .font(.callout.weight(.semibold))
                                    if let hint = item.argumentHint {
                                        Text(hint)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                    Text(cloudexLocalized(item.detail))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: 340, alignment: .leading)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
                    .offset(y: -52)
                }
            }
    }

    private var isSendButtonDisabled: Bool {
        viewModel.isBusy || viewModel.composerDraft.queueReview != nil
            || (viewModel.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && viewModel.attachedFiles.isEmpty)
    }

    private var isExpectedChatReady: Bool {
        let isNewChat = expectedThreadID?.hasPrefix("new-") == true
        return isNewChat || expectedThreadID == viewModel.selectedThreadID
    }

    private func prepareNewChatRouteIfNeeded() {
        guard !viewModel.isReadOnlyConversation else { return }
        guard expectedThreadID?.hasPrefix("new-") == true else { return }
        let isNoProjectRoute = expectedThreadID?.hasPrefix("new-no-project-") == true
        // Navigation can render the destination before the sidebar action's
        // state mutation has reached this view (especially in the iPad split
        // view). Make the route authoritative so an in-flight old-thread
        // loader cannot leave the new composer showing an endless spinner.
        guard !viewModel.isCreatingNew || viewModel.selectedThreadID != nil else { return }
        viewModel.startNewChat(
            projectCWD: isNoProjectRoute ? nil : viewModel.selectedProjectCWD,
            clearProject: isNoProjectRoute
        )
    }

    // Keep a live footer only while it has a control or a status to display.
    private var hasChatFooter: Bool {
        if viewModel.isBusy || (viewModel.active && !viewModel.awaitingAction && !viewModel.isReceivingReply) { return true }
        guard !viewModel.isReadOnlyConversation else { return false }
        return viewModel.awaitingAction || !viewModel.queueItems.isEmpty
            || !viewModel.pendingSteerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (!viewModel.active && viewModel.collaborationMode == "plan" && viewModel.selectedThreadID != nil)
    }

    private func showLatestChatContent() {
        let thread = viewModel.selectedThreadID
        let generation = viewModel.conversationGeneration
        viewModel.clearMessageJumpRequest()
        Task {
            guard viewModel.conversationGeneration == generation, viewModel.pendingMessageJump == nil else { return }
            await viewModel.restoreLatestWindow()
            guard viewModel.selectedThreadID == thread, viewModel.conversationGeneration == generation,
                  viewModel.pendingMessageJump == nil else { return }
            latestVisible = true
            messageTextHighlight = nil
            chatListActions.showLatest()
        }
    }

    private func showMessage(_ messageID: String, highlightQuery: String) {
        messageTextHighlight = highlightQuery.isEmpty ? nil : MessageTextHighlight(messageID: messageID, query: highlightQuery)
        chatListActions.showMessage(messageID)
    }

    private func fulfillPendingMessageJumpIfPossible() {
        guard isExpectedChatReady, !viewModel.isOpeningThread,
              let request = viewModel.pendingMessageJump,
              request.threadID == viewModel.selectedThreadID else { return }
        guard let rowID = viewModel.displayedRowID(request.messageID, turnID: request.turnID) else {
            let generation = viewModel.conversationGeneration
            guard loadingJump != request else { return }
            loadingJump = request
            Task {
                guard viewModel.pendingMessageJump == request, viewModel.conversationGeneration == generation else { return }
                let loaded = await viewModel.loadMessageFromIndex(messageID: request.messageID, turnID: request.turnID)
                guard loadingJump == request, viewModel.conversationGeneration == generation else { return }
                loadingJump = nil
                guard viewModel.pendingMessageJump == request else { return }
                viewModel.clearMessageJumpRequest()
                if loaded, let target = viewModel.displayedRowID(request.messageID, turnID: request.turnID) {
                    showMessage(target, highlightQuery: request.query)
                } else { viewModel.status = cloudexLocalized("没有找到目标消息，请重试") }
            }
            return
        }
        viewModel.clearMessageJumpRequest()
        showMessage(rowID, highlightQuery: request.query)
    }

    private var contextRemainingLabel: String {
        guard let usage = viewModel.displayedUsage,
              let window = usage.modelContextWindow,
              let remaining = usage.contextRemaining else { return cloudexLocalized("上下文") }
        let percent = Int((Double(remaining) / Double(window) * 100).rounded())
        return cloudexLocalized("余 %lld%%", Int64(percent))
    }

    @ViewBuilder
    private var taskTimerBubble: some View {
        if !taskTimerHidden, taskTimerTurnID != nil {
            if let completedAt = taskTimerCompletedAt {
                taskTimerButton(duration: taskDurationText(at: completedAt), completed: true)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    taskTimerButton(duration: taskDurationText(at: context.date.timeIntervalSince1970), completed: false)
                }
            }
        }
    }

    private func taskTimerButton(duration: String, completed: Bool) -> some View {
        Button {
            let wasCompleted = taskTimerCompletedAt != nil
            if wasCompleted {
                taskTimerHidden = true
                taskTimerTurnID = nil
            }
            // Use the same explicit bottom-scroll path as the existing
            // "latest message" button, including deceleration cancellation.
            showLatestChatContent()
        } label: {
            HStack(spacing: 5) {
                if completed {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                Text(duration)
                    .lineLimit(1)
            }
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .liquidGlass(in: Capsule(), interactive: true)
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
        .accessibilityLabel(completed
            ? cloudexLocalized("任务已完成，点击查看最新对话")
            : cloudexLocalized("任务已用时 %@", duration))
    }

    private func syncTaskTimerState() {
        guard isExpectedChatReady else { return }
        let runningTurn = viewModel.active
            ? viewModel.detail?.turns.last(where: { turn in
                guard let status = turn.status?.lowercased() else { return false }
                return ["inprogress", "in_progress", "active", "running"].contains(status)
            })
            : nil
        if let runningTurn {
            if taskTimerTurnID == nil || taskTimerCompletedAt != nil || taskTimerTurnID != runningTurn.id {
                taskTimerTurnID = runningTurn.id
                taskTimerStartedAt = runningTurn.startedAt ?? Date().timeIntervalSince1970
                taskTimerCompletedAt = nil
                taskTimerHidden = false
            } else if taskTimerStartedAt == nil {
                taskTimerStartedAt = runningTurn.startedAt ?? Date().timeIntervalSince1970
            }
            return
        }

        // A newly submitted task can be running before the first server
        // snapshot creates its turn. Start a provisional clock immediately.
        if viewModel.liveRunning && (taskTimerTurnID == nil || taskTimerCompletedAt != nil) {
            taskTimerTurnID = "pending-\(viewModel.selectedThreadID ?? "new")"
            taskTimerStartedAt = Date().timeIntervalSince1970
            taskTimerCompletedAt = nil
            taskTimerHidden = false
            return
        }

        guard let taskTimerTurnID,
              !taskTimerTurnID.hasPrefix("pending-") else {
            if !viewModel.liveRunning { taskTimerCompletedAt = taskTimerCompletedAt ?? Date().timeIntervalSince1970 }
            return
        }
        guard let turn = viewModel.detail?.turns.first(where: { $0.id == taskTimerTurnID }) else { return }
        guard let status = turn.status?.lowercased(),
              !["inprogress", "in_progress", "active", "running"].contains(status) else { return }
        if taskTimerCompletedAt == nil {
            let fallback = taskTimerStartedAt.map { $0 + (turn.durationMs ?? 0) / 1000 }
            taskTimerCompletedAt = turn.completedAt ?? fallback ?? Date().timeIntervalSince1970
            taskTimerHidden = false
        }
    }

    private func taskDurationText(at timestamp: Double) -> String {
        guard let started = taskTimerStartedAt else { return cloudexLocalized("%lld秒", Int64(0)) }
        return DateFormatting.duration(fromSeconds: max(0, timestamp - started))
    }
}

private struct QueuedMessageEdit: Identifiable {
    let id: String
    let generation: Int
    var text: String
}

private struct QueuedMessageEditor: View {
    let viewModel: AppViewModel
    @State var edit: QueuedMessageEdit
    @State private var saving = false
    @State private var saveError: String?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    private var tooLong: Bool { edit.text.utf16.count > 100_000 }
    private var canSave: Bool { !saving && !tooLong && edit.text.contains { !$0.isWhitespace } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let warning = tooLong ? cloudexLocalized("消息太长，请缩短后再保存。") : saveError {
                        Text(warning)
                            .font(.subheadline)
                            .foregroundStyle(CloudexTheme.attention)
                            .accessibilityIdentifier("queue-edit-error")
                    }
                    TextEditor(text: $edit.text)
                        .frame(minHeight: 160)
                        .focused($focused)
                        .disabled(saving)
                        .accessibilityLabel(cloudexLocalized("修改消息内容"))
                        .accessibilityIdentifier("queue-edit-input")
                }
                .listRowBackground(CloudexTheme.surface)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(CloudexTheme.homeCanvas)
            .tint(CloudexTheme.accent)
            .navigationTitle("修改排队消息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(saving)
                        .accessibilityIdentifier("queue-edit-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: save) {
                        if saving { ProgressView().controlSize(.small).accessibilityLabel("正在保存…") }
                        else { Text(cloudexLocalized(saveError == nil ? "保存" : "重试")) }
                    }
                    .disabled(!canSave)
                    .accessibilityIdentifier("queue-edit-save")
                }
            }
            .task { focused = true }
        }
        .interactiveDismissDisabled(saving)
        .protectEdits(viewModel)
    }

    private func save() {
        guard canSave else { return }
        saving = true
        focused = false
        saveError = nil
        Task { [edit] in
            guard edit.generation == viewModel.conversationGeneration else { return }
            let result = await viewModel.changeQueue("edit", id: edit.id, message: edit.text)
            guard edit.generation == viewModel.conversationGeneration else { return }
            switch result {
            case .success:
                dismiss()
            case .failure(let error):
                saving = false
                if let api = error as? APIClientError, case .server(let status, _) = api {
                    saveError = [404, 409].contains(status) ? cloudexLocalized("这条消息已无法修改。") : error.localizedDescription
                } else {
                    saveError = cloudexLocalized("尚未确认保存，请检查连接后重试。")
                }
            }
        }
    }
}

private struct ChatFooter: View {
    @ObservedObject var viewModel: AppViewModel
    let onQuickFill: (String) -> Void
    let onSendPendingSteer: () -> Void
    @Binding var editingQueueItem: QueuedMessageEdit?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 12) {
            if !viewModel.isReadOnlyConversation {
                ForEach(viewModel.visibleApprovals) { approval in
                    ApprovalBubble(approval: approval).environmentObject(viewModel)
                }
                if viewModel.awaitingAction && viewModel.visibleApprovals.isEmpty {
                    if let input = viewModel.visibleInput {
                        Button {
                            viewModel.presentedInput = input
                        } label: {
                            Label("回答 Codex 问题", systemImage: "questionmark.bubble")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered).tint(CloudexTheme.accent)
                    } else {
                        Label("请在电脑端查看待处理请求。", systemImage: "desktopcomputer")
                            .font(.subheadline).foregroundStyle(CloudexTheme.attention)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if !viewModel.pendingSteerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    PendingSteerBubble(text: viewModel.pendingSteerDraft, isSending: viewModel.isBusy,
                        onEdit: { viewModel.editPendingSteer(); onQuickFill("") },
                        onDelete: { viewModel.deletePendingSteer() },
                        onSend: onSendPendingSteer)
                }
                if !viewModel.queueItems.isEmpty {
                    HStack {
                        Text("待处理消息 · \(viewModel.queueItems.count)").font(.caption.weight(.medium))
                        Spacer()
                        Button(cloudexLocalized(viewModel.queuePaused ? "继续队列" : "暂停队列")) {
                            Task { await viewModel.changeQueue(viewModel.queuePaused ? "resume" : "pause") }
                        }.font(.caption)
                    }
                    ForEach(viewModel.queueItems) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(cloudexLocalized(item.statusTitle)).font(.caption).foregroundStyle(CloudexTheme.accent)
                                if item.body.collaborationMode == "plan" { Text("计划").font(.caption) }
                                Spacer()
                                Menu {
                                    if item.status == "uploading" {
                                        Button("重试入队") { Task { await viewModel.uploadQueueDraft(id: item.id) } }
                                        Button("恢复到输入框核对") { viewModel.recoverLocalQueueDraft(id: item.id) }
                                        Button("取消入队", role: .destructive) { Task { await viewModel.cancelLocalQueueDraft(id: item.id) } }
                                    } else if !["running", "dispatching"].contains(item.status) {
                                        if !["unconfirmed", "failed"].contains(item.status) {
                                            Button("修改") {
                                                editingQueueItem = QueuedMessageEdit(id: item.id,
                                                    generation: viewModel.conversationGeneration, text: item.body.message)
                                            }
                                            Button("上移") { Task { await viewModel.changeQueue("up", id: item.id) } }
                                        }
                                        Button(cloudexLocalized(item.status == "unconfirmed" ? "已核对，停止追踪此消息" : "删除"), role: .destructive) {
                                            Task { await viewModel.changeQueue("cancel", id: item.id) }
                                        }
                                    }
                                } label: { Image(systemName: "ellipsis").frame(width: 44, height: 32) }
                                .accessibilityIdentifier("queue-actions-\(item.id)")
                            }
                            Text(item.body.message).font(.body).frame(maxWidth: .infinity, alignment: .leading)
                            if let files = item.body.files, !files.isEmpty {
                                Text("附件 · \(files.count)").font(.caption).foregroundStyle(.secondary)
                            }
                            if let error = item.error { Text(error).font(.caption).foregroundStyle(.red) }
                        }.padding(12).cloudexSurface(radius: 16)
                    }
                }
                if let error = viewModel.queueError, !viewModel.queueItems.isEmpty {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                if !viewModel.active && viewModel.collaborationMode == "plan" && viewModel.selectedThreadID != nil {
                    Button("按此计划执行") {
                        viewModel.selectCollaborationMode("default")
                        onQuickFill(cloudexLocalized("请按刚才确认的计划开始执行。"))
                    }.font(.subheadline)
                }
            }
            if viewModel.isBusy || (viewModel.active && !viewModel.awaitingAction && !viewModel.isReceivingReply && viewModel.visibleApprovals.isEmpty) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .symbolEffect(.variableColor.iterative, options: .nonRepeating, isActive: !reduceMotion)
                        .foregroundStyle(CloudexTheme.accent)
                        .accessibilityHidden(true)
                    Text(cloudexLocalized(viewModel.isBusy ? "正在发送…" : "正在处理…")).font(.footnote)
                }
                .foregroundStyle(CloudexTheme.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct AgentBuiltInCommand: Identifiable {
    let command: String
    let title: String
    let detail: String
    let argumentHint: String?

    var id: String { command }
}



private struct PendingSteerBubble: View {
    let text: String
    let isSending: Bool
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onSend: () -> Void

    var body: some View {
        HStack(alignment: .bottom) {
            Spacer(minLength: 42)

            VStack(alignment: .leading, spacing: 8) {
                Text("旧版待发送草稿 · 请核对所属会话")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)

                Text(text)
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)

                HStack(spacing: 6) {
                    Spacer(minLength: 10)

                    Button {
                        onEdit()
                    } label: {
                        Image(systemName: "pencil")
                            .frame(width: 28, height: 24)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(isSending)
                    .accessibilityLabel("编辑待发送内容")

                    Button {
                        onDelete()
                    } label: {
                        Image(systemName: "trash")
                            .frame(width: 28, height: 24)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(isSending)
                    .accessibilityLabel("删除待发送内容")

                    Button(action: onSend) {
                        if isSending {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 28, height: 24)
                        } else {
                            Image(systemName: "arrow.up")
                                .frame(width: 28, height: 24)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.blue)
                    .disabled(isSending)
                    .accessibilityLabel("发送为引导对话")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .cloudexSurface(radius: 18, selected: true)
        }
    }
}

private extension CloudexThread {
    var activityTint: Color {
        switch agentActivity {
        case "active": return CloudexTheme.accent
        case "waiting", "pending": return CloudexTheme.attention
        case "failed": return CloudexTheme.failure
        default: return CloudexTheme.secondary
        }
    }

    var activitySymbol: String {
        switch agentActivity {
        case "active": return "waveform"
        case "completed": return "checkmark"
        case "waiting": return "ellipsis.bubble"
        case "pending": return "clock"
        case "interrupted": return "pause.fill"
        case "closed": return "stop.fill"
        case "failed": return "exclamationmark.triangle"
        default: return "questionmark"
        }
    }
}

private struct SubagentSummary: View, Equatable {
    let agents: [CloudexThread]
    var isButton = true

    var body: some View {
        let all = agents.flatMap { [$0] + $0.descendants }
        let groups = Dictionary(grouping: all, by: \.agentActivity)
        let summary = CloudexThread.activityOrder.compactMap { key -> String? in
            guard let group = groups[key], let first = group.first else { return nil }
            return cloudexLocalized("%lld %@", Int64(group.count), first.agentActivityTitle)
        }.joined(separator: " · ")
        let title = cloudexLocalized("子智能体") + " · \(all.count)"
        let completed = groups["completed"]?.count ?? 0
        return HStack(spacing: 11) {
            ZStack {
                Circle().stroke(CloudexTheme.accent.opacity(0.15), lineWidth: 3)
                Circle().trim(from: 0, to: CGFloat(completed) / CGFloat(max(1, all.count)))
                    .stroke(CloudexTheme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "person.2.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(CloudexTheme.accent)
            }
            .frame(width: 34, height: 34)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(summary)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(CloudexTheme.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isButton {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(CloudexTheme.secondary)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
        .background(CloudexTheme.accent.opacity(isButton ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 16))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title + " · " + summary)
        .accessibilityHint(isButton ? cloudexLocalized("查看子智能体的状态与活动过程") : "")
    }
}

private struct SubagentRow: View, Equatable {
    let agent: CloudexThread
    let path: String?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: agent.activitySymbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(agent.activityTint)
                .frame(width: 34, height: 34)
                .background(agent.activityTint.opacity(0.10), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        name.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        activity.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        name
                        activity
                    }
                }
                if let preview = agent.preview?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !preview.isEmpty && preview != agent.agentTitle {
                    Text(preview).font(.subheadline).foregroundStyle(CloudexTheme.secondary).lineLimit(2)
                }
                if let path {
                    Label {
                        Text(path).lineLimit(2).truncationMode(.head)
                            .accessibilityIdentifier("subagent-path-\(agent.id)")
                    } icon: {
                        Image(systemName: "arrow.turn.down.right")
                    }
                    .font(.footnote).foregroundStyle(CloudexTheme.accent)
                }
                if agent.agentRole?.isEmpty == false || agent.subagents?.isEmpty == false {
                    HStack(spacing: 8) {
                        if let role = agent.agentRole, !role.isEmpty { Text(role).lineLimit(1) }
                        nestedCount
                    }
                    .font(.footnote).foregroundStyle(CloudexTheme.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
    }

    private var name: some View {
        Text(agent.agentTitle).font(.body.weight(.semibold)).lineLimit(2)
    }

    private var activity: some View {
        Text(agent.agentActivityTitle)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(agent.activityTint)
            .accessibilityIdentifier("subagent-status-\(agent.id)")
    }

    @ViewBuilder
    private var nestedCount: some View {
        if let children = agent.subagents, !children.isEmpty {
            Label(cloudexLocalized("子智能体") + " · \(agent.descendants.count)", systemImage: "arrow.triangle.branch")
        }
    }
}

private struct SubagentDirectoryView: View {
    @ObservedObject var parent: AppViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SubagentBrowser(agents: parent.selectedSubagents)
                .equatable()
                .navigationTitle(cloudexLocalized("子智能体"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(cloudexLocalized("关闭"))
                        .accessibilityIdentifier("subagents-close")
                    }
                }
                // Finishing a task removes it from the active filter. Keep
                // its detail open as long as it still belongs to this tree.
                .navigationDestination(for: String.self) { id in
                    if let child = parent.selectedSubagents.lazy.compactMap({ $0.descendant(withID: id) }).first {
                        SubagentConversationView(thread: child, parent: parent, onClose: { dismiss() })
                    } else {
                        ContentUnavailableView("此子智能体已不在当前对话中", systemImage: "person.slash")
                    }
                }
        }
    }
}

private struct SubagentBrowser: View, Equatable {
    let agents: [CloudexThread]
    @State private var query = ""
    @State private var filter = SubagentDirectory.Filter.direct

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.agents == rhs.agents }

    var body: some View {
        let directory = SubagentDirectory(agents)
        let rows = directory.results(filter, query: query)
        let narrowed = filter != .direct || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        List {
            if agents.isEmpty {
                Text("暂无子智能体").foregroundStyle(.secondary)
            } else {
                Section {
                    VStack(spacing: 8) {
                        SubagentSummary(agents: agents, isButton: false).equatable()
                        if directory.entries.count > 1 || narrowed {
                            HStack(spacing: 10) {
                                DirectorySearchField(text: $query, visible: true, identifier: "subagent-search",
                                                     placeholder: "搜索各层子智能体")
                                    .frame(minHeight: 44)
                                    .fixedSize(horizontal: false, vertical: true)
                                filterMenu(directory)
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                Section {
                    if rows.isEmpty {
                        ContentUnavailableView("没有匹配的子智能体", systemImage: "line.3.horizontal.decrease")
                            .listRowBackground(Color.clear)
                    }
                    ForEach(rows) { row in
                        NavigationLink(value: row.id) {
                            SubagentRow(agent: row.agent, path: row.path).equatable()
                                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] + 46 }
                        }
                        .accessibilityIdentifier("subagent-row-\(row.id)")
                        .listRowBackground(CloudexTheme.surface)
                    }
                } header: {
                    HStack {
                        Text(cloudexLocalized(narrowed ? "全部层级 · %lld" : "直属子智能体 · %lld", Int64(rows.count)))
                            .foregroundStyle(CloudexTheme.secondary)
                        Spacer(minLength: 6)
                        if narrowed {
                            Button {
                                filter = .direct
                                query = ""
                            } label: {
                                Label(resetTitle, systemImage: "xmark.circle.fill")
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(CloudexTheme.accent)
                            .accessibilityLabel(cloudexLocalized("清除筛选"))
                            .accessibilityValue(resetTitle)
                            .accessibilityIdentifier("subagent-reset")
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .textCase(nil)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .listSectionSpacing(12)
        .contentMargins(.top, 10, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .background(CloudexTheme.homeCanvas)
    }

    private var resetTitle: String {
        if case let .status(key) = filter { return CloudexThread.activityTitle(for: key) }
        return cloudexLocalized("清除筛选")
    }

    private func filterMenu(_ directory: SubagentDirectory) -> some View {
        Menu {
            Button {
                query = ""
                filter = .direct
            } label: {
                Label("仅看直属", systemImage: "person.2")
            }
            if directory.entries.count > agents.count || filter == .all {
                Button { filter = .all } label: {
                    Label("全部层级", systemImage: "arrow.triangle.branch")
                }
            }
            Divider()
            ForEach(CloudexThread.activityOrder, id: \.self) { key in
                if let count = directory.counts[key] {
                    Button { filter = .status(key) } label: {
                        let title = CloudexThread.activityTitle(for: key) + " · \(count)"
                        if filter == .status(key) { Label(title, systemImage: "checkmark") }
                        else { Text(title) }
                    }
                    .accessibilityIdentifier("subagent-filter-\(key)")
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(filter == .direct ? CloudexTheme.accent : CloudexTheme.onAction)
                .frame(width: 44, height: 44)
                .background(filter == .direct ? CloudexTheme.surface : CloudexTheme.accent, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("subagent-filter")
        .accessibilityLabel(cloudexLocalized("筛选子智能体"))
    }
}

private struct SubagentConversationView: View {
    let thread: CloudexThread
    let onClose: () -> Void
    @StateObject private var viewModel: AppViewModel
    @Environment(\.scenePhase) private var scenePhase

    init(thread: CloudexThread, parent: AppViewModel, onClose: @escaping () -> Void) {
        self.thread = thread
        self.onClose = onClose
        _viewModel = StateObject(wrappedValue: AppViewModel(readOnlyParent: parent))
    }

    var body: some View {
        ContentView(expectedThreadID: thread.id, onClose: onClose)
            .environmentObject(viewModel)
            .task { await viewModel.startReadOnlyViewer(thread) }
            .onDisappear { viewModel.closeReadOnlyViewer() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await viewModel.resumeFromForeground() }
                } else if phase == .background {
                    viewModel.suspendForBackground()
                }
            }
    }
}

private struct SentMessageEditor: View {
    @ObservedObject var viewModel: AppViewModel
    let context: SentMessageEditContext
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var attachments: [MessageAttachment]
    @State private var isSubmitting = false
    @State private var error: String?
    @State private var retryFork: CloudexThread?
    @State private var unconfirmed = false
    @FocusState private var focused: Bool

    init(viewModel: AppViewModel, context: SentMessageEditContext) {
        self.viewModel = viewModel
        self.context = context
        _text = State(initialValue: context.message.text)
        _attachments = State(initialValue: context.message.attachments)
    }

    private var canSend: Bool {
        !isSubmitting && !unconfirmed
            && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
            && attachments.allSatisfy { !($0.path ?? "").isEmpty }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 160)
                        .focused($focused)
                        .disabled(isSubmitting || unconfirmed)
                        .accessibilityLabel(cloudexLocalized("修改消息内容"))
                        .accessibilityIdentifier("sent-message-edit-input")
                } footer: {
                    Text(cloudexLocalized("会从这条消息重新开始，原对话保留。"))
                        .foregroundStyle(CloudexTheme.secondary)
                }
                .listRowBackground(CloudexTheme.surface)
                if !attachments.isEmpty {
                    Section(cloudexLocalized("附件")) {
                        ForEach(attachments) { attachment in
                            HStack(spacing: 10) {
                                if attachment.kind == .image, let path = attachment.path {
                                    AttachmentThumbnail(path: path, client: context.client)
                                        .frame(width: 50, height: 44)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .accessibilityHidden(true)
                                } else {
                                    Image(systemName: attachment.systemImage).foregroundStyle(CloudexTheme.secondary)
                                }
                                Text(attachment.name).lineLimit(2)
                                Spacer()
                                Button {
                                    attachments.removeAll { $0.id == attachment.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(CloudexTheme.secondary)
                                        .frame(width: 44, height: 44).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isSubmitting || unconfirmed)
                                .accessibilityLabel(cloudexLocalized("移除附件：%@", attachment.name))
                                .accessibilityIdentifier("sent-message-edit-remove-attachment")
                            }
                        }
                    }
                    .listRowBackground(CloudexTheme.surface)
                }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                            .accessibilityIdentifier("sent-message-edit-error")
                        if unconfirmed {
                            Text(cloudexLocalized("请先核对分支中的消息，避免重复发送。"))
                                .foregroundStyle(.secondary)
                        }
                        if unconfirmed, let retryFork {
                            Button(cloudexLocalized("查看分支")) {
                                focused = false
                                viewModel.inspectEditedFork(retryFork, context: context)
                                dismiss()
                            }
                            .accessibilityIdentifier("sent-message-edit-inspect-fork")
                        }
                    }
                }
            }
            .listSectionSpacing(18)
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(CloudexTheme.homeCanvas)
            .tint(CloudexTheme.accent)
            .navigationTitle(cloudexLocalized("修改并重新发送"))
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("sent-message-editor")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(cloudexLocalized("取消")) { dismiss() }
                        .disabled(isSubmitting)
                        .accessibilityIdentifier("sent-message-edit-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard canSend else { return }
                        focused = false
                        isSubmitting = true
                        error = nil
                        Task {
                            let result = await viewModel.editUserMessage(context, replacement: text,
                                attachments: attachments, retryFork: retryFork)
                            isSubmitting = false
                            switch result {
                            case .sent: dismiss()
                            case let .failed(message, fork, unknown):
                                error = message
                                retryFork = fork
                                unconfirmed = unknown
                            }
                        }
                    } label: {
                        if isSubmitting { ProgressView().controlSize(.small) }
                        else { Text(cloudexLocalized("重新发送")) }
                    }
                    .disabled(!canSend)
                    .accessibilityIdentifier("sent-message-edit-send")
                }
            }
            .interactiveDismissDisabled(isSubmitting)
            .task { focused = true }
        }
    }
}

private struct MessageBubble: View, Equatable {
    @Environment(\.dynamicTypeSize) private var typeSize
    // Used for user actions only; unrelated model publications must not invalidate every row.
    let viewModel: AppViewModel
    let client: APIClient
    let isActive: Bool
    let allowsConversationActions: Bool
    let allowsMessageEdit: Bool
    let message: ChatMessage
    let preferences: ChatDetailPreferences
    let highlightQuery: String?
    @Binding var collapseRequest: Int
    let onQuickFill: (String) -> Void
    let onEdit: () -> Void
    let onFork: () async -> Bool
    let onProcessInteraction: (Bool) -> Void
    let onFloatingProcessCollapse: () -> Void
    let onFloatingStateChange: (Bool) -> Void
    @State private var isPerformingAction = false
    @State private var isErrorExpanded = false
    @State private var copied = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewModel === rhs.viewModel && lhs.client.serverURL == rhs.client.serverURL
            && lhs.client.cacheScope == rhs.client.cacheScope && lhs.client.token == rhs.client.token && lhs.isActive == rhs.isActive
            && lhs.allowsConversationActions == rhs.allowsConversationActions
            && lhs.allowsMessageEdit == rhs.allowsMessageEdit
            && lhs.message == rhs.message && lhs.highlightQuery == rhs.highlightQuery
            && lhs.preferences == rhs.preferences
            && lhs.collapseRequest == rhs.collapseRequest
    }

    @ViewBuilder
    var body: some View {
        if message.role == .execution {
            ExecutionStepRow(message: message, showStatistics: preferences.statistics)
        } else if message.role == .processSummary {
            ProcessSummaryBubble(
                message: message,
                collapseRequest: $collapseRequest,
                onInteraction: onProcessInteraction,
                onFloatingCollapse: onFloatingProcessCollapse,
                onFloatingStateChange: onFloatingStateChange
            )
            .padding(.bottom, -4)
        } else if message.role == .taskSummary || message.role == .compressed || message.role == .system {
            SystemTimelineBubble(message: message)
        } else if message.role == .assistant {
            messageContent
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if message.role == .error {
            // Errors are status messages like assistant responses: give the
            // bubble the row's proposed width instead of letting its text
            // intrinsic size determine the red outline's width.
            messageContent
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack {
                if message.role == .user { Spacer(minLength: typeSize.isAccessibilitySize ? 4 : 42) }
                AdaptiveConversationLayout(maximumFraction: typeSize.isAccessibilitySize ? 1 : 0.82) {
                    messageContent
                }
                if message.role != .user && message.role != .assistant {
                    Spacer(minLength: 42)
                }
            }
            .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
        }
    }

    private var messageContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if message.role == .error {
                Label(cloudexLocalized("错误"), systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.red)
            } else if message.role == .assistant && message.phase == "commentary" {
                Label(cloudexLocalized("中间消息"), systemImage: "waveform")
                    .font(.footnote.weight(.medium)).foregroundStyle(CloudexTheme.accent)
            }

            if message.role == .error {
                VStack(alignment: .leading, spacing: 6) {
                    Text(message.text)
                        .font(.body)
                        .foregroundStyle(Color.red)
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                        .lineLimit(isErrorExpanded || !canExpandError ? nil : 2)
                }
            } else {
                if !message.attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(message.attachments) { attachment in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 7) {
                                    Image(systemName: attachment.systemImage)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Text(attachment.name)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 0)
                                }
                                if attachment.kind == .image, let path = attachment.path {
                                    MarkdownImage(destination: path, label: attachment.name)
                                } else if let path = attachment.path, let url = URL(string: path) {
                                    Link("浏览文件", destination: url)
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .cloudexSurface(radius: 15)
                        }
                    }
                    .padding(.bottom, message.text.isEmpty ? 0 : 3)
                }

                if !message.text.isEmpty {
                    MarkdownText(
                        document: message.markdown,
                        fallbackText: message.text,
                        highlightQuery: highlightQuery
                    )
                        .font(.body)
                        .foregroundStyle(message.role == .error ? Color.red : Color.primary)
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                }
            }

            if preferences.tools, message.role == .assistant,
               let editDiff = message.editDiff,
               !editDiff.isEmpty {
                EditSummaryCard(payloads: editDiff)
                    .padding(.top, 5)
            }

            messageFooter
        }
        .padding(.horizontal, message.role == .assistant ? 3 : (typeSize.isAccessibilitySize ? 11 : 15))
        .padding(.top, message.role == .assistant ? 3 : 13)
        .padding(.bottom, message.role == .assistant ? 0 : 4)
        .frame(maxWidth: message.role == .assistant || message.role == .error ? .infinity : nil,
               alignment: .leading)
        .background {
            if message.role == .user {
                RoundedRectangle(cornerRadius: 20, style: .continuous).fill(CloudexTheme.userBubble)
            } else if message.role == .error {
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.red.opacity(0.06))
            }
        }
    }

    private var canExpandError: Bool {
        message.text.count > 100 || message.text.contains("\n")
    }


    private var messageTime: String {
        DateFormatting.messageTime(from: message.createdAt)
    }

    private var messageFooter: some View {
        let outgoing = message.id.hasPrefix("outgoing-")
        let needsReview = outgoing && (message.executionStatus == "unconfirmed" || message.executionStatus == "failed")
        return HStack(spacing: 0) {
            if preferences.statistics, !needsReview, !messageTime.isEmpty {
                Text(messageTime)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if needsReview {
                Text(cloudexLocalized(message.executionStatus == "failed" ? "未发送" : "发送结果待确认"))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(CloudexTheme.attention)
            } else if outgoing {
                Text(cloudexLocalized(message.executionStatus == "sent" ? "已发送" : "发送中…"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if message.role != .assistant { Spacer(minLength: 4) }

            if message.role == .error && canExpandError {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isErrorExpanded.toggle()
                    }
                } label: {
                    Image(systemName: isErrorExpanded ? "chevron.up" : "chevron.down")
                        .footerHitTarget()
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(cloudexLocalized(isErrorExpanded ? "收起" : "展开"))
            }

            if message.role == .user || message.role == .assistant {
                if !message.text.isEmpty {
                    Button {
                        UIPasteboard.general.string = message.text
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .footerHitTarget()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(copied ? CloudexTheme.accent : CloudexTheme.secondary)
                    .accessibilityLabel(cloudexLocalized(copied ? "已复制" : "复制消息"))
                    .sensoryFeedback(.success, trigger: copied) { _, new in new }
                    .task(id: copied) {
                        guard copied else { return }
                        try? await Task.sleep(for: .seconds(1.25))
                        if !Task.isCancelled { copied = false }
                    }
                }

                if allowsConversationActions, message.role == .user {
                    if allowsMessageEdit {
                        Button(action: onEdit) {
                            Image(systemName: "square.and.pencil").fontWeight(.medium).footerHitTarget()
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(CloudexTheme.accent)
                        .accessibilityLabel(cloudexLocalized("修改并重新发送"))
                        .accessibilityIdentifier("edit-message-\(message.id)")
                    }
                    if needsReview {
                        Menu {
                            Button("恢复到输入框核对") {
                                viewModel.reviewInterruptedSend(message.id, restore: true)
                                onQuickFill("")
                            }
                            Button("已核对，停止追踪此消息", role: .destructive) {
                                viewModel.reviewInterruptedSend(message.id, restore: false)
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle").footerHitTarget()
                        }
                        .foregroundStyle(CloudexTheme.accent)
                        .accessibilityLabel("核对发送结果")
                        .accessibilityIdentifier("review-interrupted-send")
                    } else if !message.text.isEmpty {
                        Button {
                            onQuickFill(message.text)
                        } label: {
                            Image(systemName: "text.badge.plus")
                                .footerHitTarget()
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(CloudexTheme.secondary)
                        .disabled(isPerformingAction)
                        .accessibilityLabel("填充到输入框")
                    }
                } else if allowsConversationActions, !isActive {
                    Button {
                        Task {
                            isPerformingAction = true
                            _ = await onFork()
                            isPerformingAction = false
                        }
                    } label: {
                        if isPerformingAction {
                            ProgressView().controlSize(.mini)
                                .footerHitTarget()
                        } else {
                            Image(systemName: "arrow.triangle.branch")
                                .footerHitTarget()
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(CloudexTheme.secondary)
                    .disabled(message.sourceTurnID == nil || isPerformingAction)
                    .accessibilityLabel("从这里分叉对话")
                }
            }
        }
        .font(.subheadline)
    }
}

private extension View {
    func footerHitTarget() -> some View {
        frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

private struct ProcessSummaryBubble: View {
    @EnvironmentObject private var viewModel: AppViewModel
    let message: ChatMessage
    @Binding var collapseRequest: Int
    let onInteraction: (Bool) -> Void
    let onFloatingCollapse: () -> Void
    let onFloatingStateChange: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var expanded: Bool {
        get { message.processExpanded }
        nonmutating set { viewModel.setProcessExpanded(message.id, expanded: newValue) }
    }
    @State private var expansionGeneration = 0
    @State private var expandedContentHeight: CGFloat = 0
    @State private var collapseButtonVisible = true
    @State private var bubbleVisible = true
    @State private var loadingDetails = false
    @State private var detailsError: String?

    private func toggleProcess() {
        guard !loadingDetails else { return }
        onInteraction(!expanded)
        detailsError = nil
        if expanded || message.processDetailsLoaded {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                if expanded { expansionGeneration += 1 }
                expanded.toggle()
            }
        } else {
            Task { await readActivity() }
        }
    }

    private func readActivity() async {
        guard !loadingDetails, let turnID = message.sourceTurnID else { return }
        detailsError = nil
        loadingDetails = true
        let loaded = await viewModel.loadTurnDetails(turnID: turnID, expanding: message.id)
        loadingDetails = false
        if !loaded && !Task.isCancelled { detailsError = cloudexLocalized("过程详情加载失败，点击重试") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
                Button {
                    toggleProcess()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(CloudexTheme.accent)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                        Text(viewModel.chatDetails.statistics ? message.text : cloudexLocalized("查看过程"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(CloudexTheme.secondary)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("process-toggle-\(message.sourceTurnID ?? message.id)")
                .modifier(ScrollVisibilityModifier { visible in
                    collapseButtonVisible = visible
                    updateFloatingState()
                })

                ForEach(message.attachments) { attachment in
                    if attachment.kind == .image, let path = attachment.path {
                        MarkdownImage(destination: path, label: attachment.name)
                    } else if let path = attachment.path, let url = URL(string: path) {
                        Link(destination: url) { Label(attachment.name, systemImage: attachment.systemImage) }
                    } else {
                        Label(attachment.name, systemImage: attachment.systemImage)
                    }
                }
                if expanded {
                    VStack(alignment: .leading, spacing: 8) {
                        let items = (message.processItems ?? []).filter(viewModel.chatDetails.inspectingActivity.includes)
                        if message.processDetailsLoaded && (message.processItems ?? []).isEmpty {
                            Text("暂无过程详情").foregroundStyle(CloudexTheme.secondary)
                        } else if message.processDetailsLoaded && items.isEmpty {
                            Text("过程细节已在设置中隐藏").foregroundStyle(.secondary)
                        }
                        ForEach(items) { item in
                            if item.role == .execution {
                                ExecutionStepRow(message: item, showStatistics: viewModel.chatDetails.statistics)
                                    .id("\(item.id)-\(expansionGeneration)")
                            } else {
                                VStack(alignment: .leading, spacing: 4) {
                                    if item.role != .assistant {
                                        Text(processItemTitle(item))
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    MarkdownText(document: item.markdown, fallbackText: item.text)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                    let time = DateFormatting.messageTime(from: item.createdAt)
                                    if viewModel.chatDetails.statistics, !time.isEmpty {
                                        Text(time)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity.combined(with: .offset(y: -10)))
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: ProcessContentHeightKey.self, value: geometry.size.height)
                        }
                    }
                }
                if loadingDetails { ProgressView("正在读取过程…") }
                if let detailsError {
                    Button { Task { await readActivity() } } label: {
                        Text(detailsError).font(.footnote).foregroundStyle(CloudexTheme.failure)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("retry-process-details")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, expanded || loadingDetails || !message.attachments.isEmpty ? 10 : 0)
            .cloudexSurface(radius: 16)
            // Keep the expanded process content constrained to the same
            // bubble width as its header. Without an explicit finite width,
            // long shell commands and diff rows can make the VStack choose
            // an intrinsic width larger than the rounded rectangle.
            .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: expanded && !message.processDetailsLoaded) {
            if expanded && !message.processDetailsLoaded { await readActivity() }
        }
        .onChange(of: message.id) { _, _ in
            expansionGeneration += 1
            expandedContentHeight = 0
            collapseButtonVisible = true
            bubbleVisible = true
            onFloatingStateChange(false)
        }
        .onPreferenceChange(ProcessContentHeightKey.self) { height in
            expandedContentHeight = height
            updateFloatingState()
        }
        .modifier(ScrollVisibilityModifier { visible in
            bubbleVisible = visible
            updateFloatingState()
        })
        .onChange(of: expanded) { _, _ in
            updateFloatingState()
        }
        .onChange(of: collapseRequest) { _, _ in
            guard expanded else { return }
            onFloatingCollapse()
            withAnimation(.easeInOut(duration: 0.3)) {
                expanded = false
                expansionGeneration += 1
            }
            onFloatingStateChange(false)
        }
        .onDisappear {
            onFloatingStateChange(false)
        }
    }

    private func processItemTitle(_ item: ChatMessage) -> String {
        switch item.role {
        case .assistant: return cloudexLocalized("中间消息")
        case .compressed: return cloudexLocalized("上下文已压缩")
        case .taskSummary: return cloudexLocalized("任务")
        case .system: return cloudexLocalized("系统")
        case .error: return cloudexLocalized("错误")
        default: return cloudexLocalized("过程")
        }
    }

    private var shouldShowFloatingCollapse: Bool {
        guard expandedContentHeight > 0 else { return false }
        return expandedContentHeight > UIScreen.main.bounds.height
    }

    private func updateFloatingState() {
        onFloatingStateChange(expanded && shouldShowFloatingCollapse && bubbleVisible && !collapseButtonVisible)
    }
}

private struct EditSummaryCard: View {
    let payloads: [EditDiffPayload]
    @State private var showingReview = false

    private var additions: Int {
        payloads.reduce(0) { total, payload in
            total + (payload.additions ?? payload.lines?.filter { $0.kind == "addition" }.count ?? 0)
        }
    }

    private var deletions: Int {
        payloads.reduce(0) { total, payload in
            total + (payload.deletions ?? payload.lines?.filter { $0.kind == "deletion" }.count ?? 0)
        }
    }

    private var fileNames: String {
        let names = payloads.map { displayName($0.name) }.reduce(into: [String]()) { result, name in
            if !result.contains(name) { result.append(name) }
        }
        if names.count <= 3 { return names.joined(separator: ", ") }
        return "\(names.prefix(3).joined(separator: ", ")) + \(names.count - 3)"
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "doc.badge.plus")
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 54, height: 54)
                .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(cloudexLocalized("已编辑 %@", fileNames))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text("+\(additions)").foregroundStyle(.green)
                    Text("-\(deletions)").foregroundStyle(.red)
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button { showingReview = true } label: {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.body.weight(.medium))
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(cloudexLocalized("审核修改"))
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(Color(.separator).opacity(0.45), lineWidth: 0.6)
        }
        .sheet(isPresented: $showingReview) {
            TurnReviewSheet(payloads: payloads)
        }
    }

    private func displayName(_ value: String) -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "files" }
        return (name as NSString).lastPathComponent
    }

}


private struct TurnReviewSheet: View {
    let payloads: [EditDiffPayload]
    @Environment(\.dismiss) private var dismiss

    private var totalAdditions: Int {
        payloads.reduce(0) { total, payload in
            total + (payload.additions ?? payload.lines?.filter { $0.kind == "addition" }.count ?? 0)
        }
    }

    private var totalDeletions: Int {
        payloads.reduce(0) { total, payload in
            total + (payload.deletions ?? payload.lines?.filter { $0.kind == "deletion" }.count ?? 0)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.branch")
                            .foregroundStyle(.secondary)
                        Text(cloudexLocalized("本轮修改"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("+\(totalAdditions)")
                            .foregroundStyle(.green)
                        Text("-\(totalDeletions)")
                            .foregroundStyle(.red)
                    }
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(.tertiarySystemBackground))

                    CodexStyleDiffRenderer(payloads: payloads, expanded: true)
                }
                .padding(12)
            }
            .navigationTitle(cloudexLocalized("审核修改"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(cloudexLocalized("完成")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct ProcessContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct ScrollVisibilityModifier: ViewModifier {
    let onChange: (Bool) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollVisibilityChange(threshold: 0.1, onChange)
        } else {
            content
        }
    }
}

private struct SystemTimelineBubble: View {
    let message: ChatMessage

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: iconName)
            Text(message.text)
                .lineLimit(1)
        }
        .font(message.role == .taskSummary ? .body.weight(.semibold) : .caption.weight(.semibold))
        .foregroundStyle(CloudexTheme.secondary)
        .fixedSize(horizontal: message.role != .taskSummary, vertical: false)
        .frame(maxWidth: message.role == .taskSummary ? .infinity : nil,
               alignment: message.role == .taskSummary ? .leading : .center)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(.tertiarySystemBackground), in: Capsule())
        .frame(maxWidth: .infinity,
               alignment: message.role == .taskSummary ? .leading : .center)
    }

    private var iconName: String {
        if message.role == .compressed { return "archivebox.fill" }
        if message.executionState == .interrupted {
            return message.executionStatus == "interrupted" ? "pause.circle" : "stop.circle"
        }
        return "timer"
    }
}

struct MarkdownText: View {
    let document: PreparedMarkdown?
    let fallbackText: String
    var highlightQuery: String? = nil

    var body: some View {
        Group {
            if let document {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(document.blocks) { block in
                        switch block.content {
                        case let .paragraph(value):
                            Text(styled(value)).frame(maxWidth: .infinity, alignment: .leading)
                        case let .quote(value):
                            HStack(alignment: .top, spacing: 9) {
                                Rectangle().fill(Color.secondary.opacity(0.45)).frame(width: 3)
                                Text(styled(value)).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(.vertical, 2)
                        case let .list(items):
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(items) { item in
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Text(item.marker).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                                        Text(styled(item.text)).frame(maxWidth: .infinity, alignment: .leading)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        case let .code(value, language):
                            MarkdownCodeBlock(source: value, language: language)
                        case let .table(rows):
                            MarkdownTableView(rows: rows, highlightQuery: highlightQuery)
                        case let .image(destination, label):
                            MarkdownImage(destination: destination, label: label)
                        }
                    }
                }
            } else {
                // Optimistic outgoing messages are literal text and appear immediately.
                Text(highlightedAttributedString(fallbackText, query: highlightQuery))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func styled(_ text: AttributedString) -> AttributedString {
        highlightedAttributedString(markdownInlineCodeBackground(text), query: highlightQuery)
    }
}

private struct AdaptiveConversationLayout: Layout {
    private let maximumWidth: CGFloat = 720
    let maximumFraction: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let availableWidth = proposal.width ?? maximumWidth
        let widthLimit = min(maximumWidth, max(1, availableWidth * maximumFraction))
        let width = min(max(subview.sizeThatFits(.unspecified).width, 1), widthLimit)
        let measured = subview.sizeThatFits(.init(width: width, height: proposal.height))
        return CGSize(width: width, height: measured.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}


private struct MarkdownCodeBlock: View {
    let source: String
    let language: String
    @State private var didCopy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if !language.isEmpty {
                    Text(language.lowercased())
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Button {
                    UIPasteboard.general.string = source
                    withAnimation(.easeInOut(duration: 0.16)) {
                        didCopy = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            didCopy = false
                        }
                    }
                } label: {
                    Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .frame(width: 28, height: 24)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(cloudexLocalized(didCopy ? "已复制" : "复制代码"))
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(source.isEmpty ? " " : source)
                    .font(.system(.callout, design: .monospaced))
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private struct MarkdownTableView: View {
    let rows: [[AttributedString]]
    let highlightQuery: String?

    var body: some View {
        let columnCount = rows.map(\.count).max() ?? 0
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    GridRow {
                        ForEach(0..<columnCount, id: \.self) { column in
                            Text(highlightedAttributedString(markdownInlineCodeBackground(row.indices.contains(column) ? row[column] : AttributedString("")), query: highlightQuery))
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                // A horizontal ScrollView gives Grid an
                                // unbounded width proposal. Give each cell a
                                // real wrapping width so Text reports its
                                // full height back to the row measurement.
                                .frame(width: 180, alignment: .leading)
                                .lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(rowIndex == 0 ? Color(.secondarySystemBackground) : Color(.tertiarySystemBackground))
                                .overlay {
                                    Rectangle().stroke(Color.secondary.opacity(0.18), lineWidth: 0.5)
                                }
                        }
                    }
                }
            }
            .padding(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

}

private struct ExecutionStepRow: View {
    let message: ChatMessage
    let showStatistics: Bool
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let title = hasEditDiff ? editTitle : message.text
        let command: String? = message.executionCommand.flatMap { $0.isEmpty || $0 == title ? nil : $0 }
        let showDiff = hasEditDiff && editPayloads.contains { $0.lines?.isEmpty == false }
        let canExpand = showDiff || command != nil || title.prefix(101).count > 100 || title.filter(\.isNewline).count > 2
        VStack(alignment: .leading, spacing: 0) {
            if canExpand {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded.toggle() }
                } label: {
                    summary(title, expandable: true)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("execution-toggle-\(message.id)")
                .accessibilityHint(cloudexLocalized(expanded ? "收起" : "展开"))
            } else {
                summary(title, expandable: false)
            }

            // Outside the button so selecting or copying a command won't collapse the row.
            if expanded, let command {
                Text(verbatim: command)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(CloudexTheme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.bottom, 8)
            }
            if expanded && showDiff {
                CodexStyleDiffRenderer(payloads: editPayloads, expanded: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summary(_ title: String, expandable: Bool) -> some View {
        let status = indicator
        return HStack(alignment: .top, spacing: 10) {
            Group {
                if let symbol = status.symbol {
                    Image(systemName: symbol).foregroundStyle(status.tint)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 18, height: 20)
            .accessibilityLabel(cloudexLocalized(status.title))
            .accessibilityHidden(status.showTitle)

            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: title)
                    .font(.system(.subheadline, design: .monospaced).weight(.medium))
                    .foregroundStyle(CloudexTheme.secondary)
                    .lineLimit(expandable && !expanded ? 3 : nil)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
                if let detail = detailText(status.showTitle ? status.title : nil) {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(status.showTitle ? status.tint : CloudexTheme.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if hasEditDiff {
                Text("+\(totalEditAdditions) -\(totalEditDeletions)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(CloudexTheme.secondary)
                    .monospacedDigit()
            }
            if expandable {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(CloudexTheme.secondary)
                    .padding(.top, 3)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var indicator: (symbol: String?, tint: Color, title: String, showTitle: Bool) {
        switch message.executionState {
        case .running: return (nil, CloudexTheme.secondary, "运行中", true)
        case .completed: return ("checkmark.circle.fill", CloudexTheme.accent, "已完成", false)
        case .failed: return ("xmark.circle.fill", CloudexTheme.failure, "失败", true)
        case .declined: return ("hand.raised.fill", CloudexTheme.attention, "已禁止操作", true)
        case .interrupted: return ("pause.circle", CloudexTheme.secondary, "已中断", true)
        case .unknown: return ("questionmark.circle", CloudexTheme.secondary, "状态未知", false)
        }
    }

    private func detailText(_ statusTitle: String?) -> String? {
        var values: [String] = []
        if let statusTitle { values.append(cloudexLocalized(statusTitle)) }
        if message.executionState == .failed, let code = message.executionExitCode {
            values.append(cloudexLocalized("退出码 %lld", Int64(code)))
        }
        if showStatistics {
            if let duration = message.executionDuration, !duration.isEmpty { values.append(duration) }
            let time = DateFormatting.messageTime(from: message.createdAt)
            if !time.isEmpty { values.append(time) }
        }
        return values.isEmpty ? nil : values.joined(separator: " · ")
    }

    private var editTitle: String {
        let names = editPayloads.map { editDisplayName($0.name) }
        guard !names.isEmpty else { return message.text }
        let files = names.prefix(2).joined(separator: ", ")
        if names.count <= 2 { return cloudexLocalized("已编辑 %@", files) }
        return cloudexLocalized("已编辑 %@，另有 %lld 个文件", files, Int64(names.count - 2))
    }

    private var editPayloads: [EditDiffPayload] {
        message.editDiff ?? []
    }

    private var hasEditDiff: Bool {
        message.executionKind == "edit" && !editPayloads.isEmpty
    }

    private var totalEditAdditions: Int {
        editPayloads.reduce(0) { total, payload in
            total + (payload.additions ?? payload.lines?.filter { $0.kind == "addition" }.count ?? 0)
        }
    }

    private var totalEditDeletions: Int {
        editPayloads.reduce(0) { total, payload in
            total + (payload.deletions ?? payload.lines?.filter { $0.kind == "deletion" }.count ?? 0)
        }
    }

    private func editDisplayName(_ value: String) -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return cloudexLocalized("文件") }
        return (name as NSString).lastPathComponent
    }
}

private struct CodexStyleDiffRenderer: View {
    let payloads: [EditDiffPayload]
    let expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(files) { file in
                VStack(alignment: .leading, spacing: 0) {
                    if files.count > 1 {
                        HStack(alignment: .firstTextBaseline) {
                            Text(file.displayName)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(fileStats(file))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color(.tertiarySystemBackground))
                    }

                    ForEach(visibleLines(file)) { line in
                        CodexDiffLineRow(line: line)
                    }

                    if !expanded && hiddenLineCount(file) > 0 {
                        Text("⋮")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 54)
                            .padding(.vertical, 2)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color(.separator).opacity(0.45), lineWidth: 0.6)
                }
            }
        }
    }

    private var files: [DiffFile] {
        var groups: [(path: String, payloads: [(Int, EditDiffPayload)])] = []
        var indexes: [String: Int] = [:]

        for (index, payload) in payloads.enumerated() {
            let path = payload.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let groupIndex = indexes[path] {
                groups[groupIndex].payloads.append((index, payload))
            } else {
                indexes[path] = groups.count
                groups.append((path: path, payloads: [(index, payload)]))
            }
        }

        return groups.map { group in
            DiffFile(
                oldPath: displayName(group.path),
                newPath: displayName(group.path),
                hunks: group.payloads.map { hunk(from: $0.1, index: $0.0) }
            )
        }
    }

    private func visibleLines(_ file: DiffFile) -> [DiffLine] {
        let lines = file.hunks.flatMap(\.lines)
        return changedLinesWithContext(lines)
    }

    /// Shows every changed line, plus exactly one context line before and after
    /// each contiguous change group. Unrelated code is represented by an ellipsis.
    private func changedLinesWithContext(_ lines: [DiffLine]) -> [DiffLine] {
        let changedIndexes = lines.indices.filter { index in
            lines[index].type == .added || lines[index].type == .removed
        }
        guard !changedIndexes.isEmpty else {
            return Array(lines.prefix(2))
        }

        var ranges: [ClosedRange<Int>] = []
        for index in changedIndexes {
            let proposed = max(lines.startIndex, index - 1)...min(lines.index(before: lines.endIndex), index + 1)
            if let last = ranges.last, proposed.lowerBound <= last.upperBound + 1 {
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, proposed.upperBound)
            } else {
                ranges.append(proposed)
            }
        }

        var result: [DiffLine] = []
        for (offset, range) in ranges.enumerated() {
            if offset > 0 {
                result.append(DiffLine(type: .header, content: "⋮", oldLineNumber: nil, newLineNumber: nil))
            }
            result.append(contentsOf: lines[range])
        }
        return result
    }

    private func hiddenLineCount(_ file: DiffFile) -> Int {
        max(file.hunks.flatMap(\.lines).count - visibleLines(file).count, 0)
    }

    private func fileStats(_ file: DiffFile) -> String {
        let lines = file.hunks.flatMap(\.lines)
        let added = lines.filter { $0.type == .added }.count
        let removed = lines.filter { $0.type == .removed }.count
        return "+\(added) -\(removed)"
    }

    private func displayName(_ value: String) -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "files" }
        return (name as NSString).lastPathComponent
    }

    private func hunk(from payload: EditDiffPayload, index: Int) -> DiffHunk {
        let sourceLines = payload.lines ?? []
        let start = firstLineNumber(in: sourceLines) ?? 1
        let mappedLines = mapLines(sourceLines, start: start)
        let oldCount = mappedLines.filter { $0.type == .context || $0.type == .removed }.count
        let newCount = mappedLines.filter { $0.type == .context || $0.type == .added }.count
        return DiffHunk(
            oldStart: start,
            oldCount: max(oldCount, 1),
            newStart: start,
            newCount: max(newCount, 1),
            header: "@@ -\(start),\(max(oldCount, 1)) +\(start),\(max(newCount, 1)) @@",
            lines: mappedLines
        )
    }

    private func mapLines(_ lines: [EditDiffLinePayload], start: Int) -> [DiffLine] {
        var oldCursor = start
        var newCursor = start
        return lines.map { line in
            switch line.kind {
            case "addition":
                let number = line.lineNumber ?? newCursor
                newCursor = number + 1
                return DiffLine(type: .added, content: content(line.text), oldLineNumber: nil, newLineNumber: number)
            case "deletion":
                let number = line.lineNumber ?? oldCursor
                oldCursor = number + 1
                return DiffLine(type: .removed, content: content(line.text), oldLineNumber: number, newLineNumber: nil)
            case "header":
                return DiffLine(type: .header, content: headerContent(line.text), oldLineNumber: nil, newLineNumber: nil)
            default:
                let number = line.lineNumber ?? min(oldCursor, newCursor)
                oldCursor = number + 1
                newCursor = number + 1
                return DiffLine(type: .context, content: content(line.text), oldLineNumber: number, newLineNumber: number)
            }
        }
    }

    private func firstLineNumber(in lines: [EditDiffLinePayload]) -> Int? {
        lines.compactMap(\.lineNumber).filter { $0 > 0 }.min()
    }

    private func content(_ value: String) -> String {
        if value.hasPrefix("+") || value.hasPrefix("-") || value.hasPrefix(" ") {
            return String(value.dropFirst())
        }
        return value
    }

    private func headerContent(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("@@") { return "⋮" }
        return trimmed == "..." ? "⋮" : trimmed
    }
}

struct CodexDiffLineRow: View {
    let line: DiffLine

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Text(lineNumber)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
                .padding(.trailing, 8)

            Text(prefix)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(prefixColor)
                .frame(width: 14, alignment: .leading)

            Text(displayContent)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(textColor)
                .lineLimit(nil)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .padding(.trailing, 8)
        .background(backgroundColor)
    }

    private var lineNumber: String {
        switch line.type {
        case .added, .context:
            return line.newLineNumber.map(String.init) ?? line.oldLineNumber.map(String.init) ?? ""
        case .removed:
            return line.oldLineNumber.map(String.init) ?? ""
        case .header:
            return ""
        }
    }

    private var prefix: String {
        switch line.type {
        case .added: return "+"
        case .removed: return "-"
        case .context, .header: return " "
        }
    }

    private var displayContent: String {
        let text = line.content.isEmpty ? " " : line.content
        return line.type == .header ? "⋮" : text
    }

    private var prefixColor: Color {
        switch line.type {
        case .added: return .green
        case .removed: return .red
        case .context, .header: return .secondary
        }
    }

    private var textColor: Color {
        switch line.type {
        case .added: return .green
        case .removed: return .red
        case .context: return .primary
        case .header: return .secondary
        }
    }

    private var backgroundColor: Color {
        switch line.type {
        case .added: return Color.green.opacity(0.10)
        case .removed: return Color.red.opacity(0.10)
        case .context, .header: return Color(.secondarySystemBackground).opacity(0.55)
        }
    }
}

private struct InputRequestSheet: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @Environment(\.dismiss) private var dismiss
    let input: InputRequest
    @State private var values: [String: String] = [:]
    @State private var rawContent = "{}"
    @State private var error: String?
    @State private var sending = false

    private var isQuestion: Bool { input.method == "item/tool/requestUserInput" || input.method == "tool/requestUserInput" }

    var body: some View {
        NavigationStack {
            Form {
                if let agent = viewModel.requestAgent(for: input.threadId) {
                    Label(cloudexLocalized("子智能体") + " · " + agent.agentTitle, systemImage: "person.2.fill")
                }
                if let message = input.message, !message.isEmpty {
                    Section { Text(message) }
                }
                if let description = input.description, !description.isEmpty {
                    Section { Text(description) }
                }
                if let challenge = input.challenge, !challenge.isEmpty {
                    Section("验证请求") { Text(challenge).textSelection(.enabled) }
                }
                if let url = input.url, let destination = URL(string: url),
                   destination.scheme == "https" || destination.scheme == "http" {
                    Section { Link("打开验证页面", destination: destination) }
                }
                if isQuestion {
                    ForEach(input.questions ?? []) { question in
                        Section(question.header) {
                            Text(question.question)
                            if let options = question.options, !options.isEmpty {
                                Picker("选择回答", selection: value(for: question.id)) {
                                    Text("请选择").tag("")
                                    ForEach(options, id: \.label) { option in
                                        Text(option.label).tag(option.label)
                                    }
                                }
                                ForEach(options, id: \.label) { option in
                                    Text("\(option.label)：\(option.description)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if question.isSecret == true {
                                SecureField("回答", text: value(for: question.id))
                            } else {
                                TextField(optionsLabel(question), text: value(for: question.id))
                            }
                        }
                    }
                } else if let fields = input.fields, !fields.isEmpty {
                    ForEach(fields) { field in
                        Section(field.title) {
                            if let options = field.options, !options.isEmpty {
                                Picker(field.title, selection: value(for: field.key)) {
                                    Text("请选择").tag("")
                                    ForEach(options, id: \.self) { option in
                                        Text(option).tag(option)
                                    }
                                }
                            } else if field.type == "boolean" {
                                Toggle(field.title, isOn: Binding(
                                    get: { values[field.key] == "true" },
                                    set: { values[field.key] = $0 ? "true" : "false" }
                                ))
                            } else {
                                TextField(field.type == "array" ? cloudexLocalized("JSON 数组") : field.title,
                                          text: value(for: field.key))
                                    .textInputAutocapitalization(.never)
                            }
                            if let description = field.description {
                                Text(description).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else if input.mode != "url" {
                    Section("回应内容 (JSON)") {
                        TextEditor(text: $rawContent).frame(minHeight: 120)
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .scrollContentBackground(.hidden)
            .background(CloudexTheme.homeCanvas)
            .navigationTitle(input.title ?? cloudexLocalized(isQuestion ? "Codex 提问" : "补充信息"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("提交") { Task { await submit(action: "accept") } }
                        .disabled(sending)
                }
                if !isQuestion {
                    ToolbarItem(placement: .bottomBar) {
                        Button("拒绝") { Task { await submit(action: "decline") } }
                            .disabled(sending)
                    }
                }
            }
        }
    }

    private func value(for key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { values[key] = $0 })
    }

    private func optionsLabel(_ question: InputQuestion) -> String {
        cloudexLocalized(question.options?.isEmpty == false ? "或输入其他回答" : "回答")
    }

    private func response(action: String) throws -> [String: Any] {
        if isQuestion {
            var answers: [String: Any] = [:]
            for question in input.questions ?? [] {
                let answer = (values[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !answer.isEmpty else { throw InputError.message(cloudexLocalized("请回答：%@", question.question)) }
                answers[question.id] = ["answers": [answer]]
            }
            return ["answers": answers]
        }
        if action != "accept" { return ["action": action] }
        var content: [String: Any] = [:]
        if let fields = input.fields, !fields.isEmpty {
            for field in fields {
                let value = (values[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if field.required && value.isEmpty && field.type != "boolean" {
                    throw InputError.message(cloudexLocalized("请填写：%@", field.title))
                }
                if field.type == "boolean" {
                    if field.required || !value.isEmpty { content[field.key] = value == "true" }
                    continue
                }
                if value.isEmpty { continue }
                switch field.type {
                case "integer":
                    guard let number = Int(value) else { throw InputError.message(cloudexLocalized("%@ 需要整数", field.title)) }
                    content[field.key] = number
                case "number":
                    guard let number = Double(value) else { throw InputError.message(cloudexLocalized("%@ 需要数字", field.title)) }
                    content[field.key] = number
                case "array":
                    guard let data = value.data(using: .utf8),
                          let array = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? [Any] else {
                        throw InputError.message(cloudexLocalized("%@ 需要 JSON 数组", field.title))
                    }
                    content[field.key] = array
                case "object":
                    guard let data = value.data(using: .utf8),
                          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        throw InputError.message(cloudexLocalized("%@ 需要 JSON 对象", field.title))
                    }
                    content[field.key] = object
                default: content[field.key] = value
                }
            }
        } else if input.mode != "url" {
            guard let data = rawContent.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw InputError.message(cloudexLocalized("回应内容需要 JSON 对象"))
            }
            content = object
        }
        return ["action": "accept", "content": content]
    }

    private func submit(action: String) async {
        do {
            let payload = try response(action: action)
            sending = true
            try await viewModel.respondToInput(input, response: payload)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
        sending = false
    }

    private enum InputError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            if case let .message(text) = self { return text }
            return nil
        }
    }
}

private struct ApprovalBubble: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @Environment(\.dynamicTypeSize) private var typeSize
    let approval: ApprovalRequest
    @State private var submitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
                Label(cloudexLocalized(cardTitle), systemImage: "exclamationmark.shield.fill")
                    .font(.headline)
                    .foregroundStyle(CloudexTheme.attention)
                if let agent = viewModel.requestAgent(for: approval.threadId) {
                    Label(cloudexLocalized("子智能体") + " · " + agent.agentTitle, systemImage: "person.2.fill")
                        .font(.subheadline.weight(.medium))
                }

                if let reason = approval.reason, !reason.isEmpty {
                    Text(reason)
                        .font(.subheadline)
                }
                if let destination = networkDestination {
                    detailRow(title: "网络", value: destination)
                }
                if let permissionSummary = approval.displayedPermissions, !permissionSummary.isEmpty {
                    detailRow(title: "权限", value: permissionSummary)
                }
                if let command = approval.command, !command.isEmpty {
                    detailRow(title: approval.isTerminalInput ? "终端输入" : "命令", value: command)
                }
                if let path = approval.grantRoot ?? approval.cwd, !path.isEmpty {
                    detailRow(title: approval.isFileChange ? "路径" : "目录", value: path)
                }

                let decisions = approval.decisions
                if decisions.isEmpty {
                    Text("请在电脑端确认此请求").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    let stack = typeSize.isAccessibilitySize || (decisions.count == 3 && typeSize > .large)
                    let count = stack ? 1 : decisions.count == 4 ? 2 : decisions.count
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: count), spacing: 8) {
                        ForEach(decisions, id: \.self) { decision in
                            switch decision {
                            case .accept: approvalButton(allowTitle, decision: decision, color: CloudexTheme.accent)
                            case .acceptForSession: approvalButton("本会话允许", decision: decision, color: CloudexTheme.accent)
                            case .decline: approvalButton("禁止", decision: decision, color: CloudexTheme.failure)
                            case .cancel: approvalButton("取消任务", decision: decision, color: CloudexTheme.failure)
                            }
                        }
                    }
                }
        }
        .disabled(submitting)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CloudexTheme.attention.opacity(0.055), in: RoundedRectangle(cornerRadius: 19))
        .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(CloudexTheme.attention.opacity(0.22)))
    }

    private var networkDestination: String? {
        guard let context = approval.networkApprovalContext, let host = context.host else { return nil }
        let scheme = context.protocolName.map { "\($0)://" } ?? ""
        let port = context.port.map { ":\($0)" } ?? ""
        return "\(scheme)\(host)\(port)"
    }

    private var cardTitle: String {
        if approval.isHumanCheckpoint { return "此操作需单独确认" }
        if approval.isTerminalInput { return "向终端输入需要审批" }
        if approval.isPermissionRequest { return "额外权限需要审批" }
        if approval.isFileChange { return "文件修改需要审批" }
        return "操作需要审批"
    }

    private var allowTitle: String {
        if approval.isHumanCheckpoint { return "仅允许本次" }
        if approval.isPermissionRequest { return "允许本轮" }
        return "允许"
    }

    private func detailRow(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(cloudexLocalized(title)).font(.footnote).foregroundStyle(CloudexTheme.secondary)
            Text(value).font(.footnote.monospaced()).textSelection(.enabled)
        }
    }

    private func approvalButton(_ title: String, decision: ApprovalDecision, color: Color) -> some View {
        Button {
            guard !submitting else { return }
            submitting = true
            Task {
                await viewModel.respondToApproval(approval, decision: decision)
                submitting = false
            }
        } label: {
            Text(cloudexLocalized(title)).font(.subheadline.weight(.semibold))
                .foregroundStyle(color)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 13))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct MessageJumpItem: Identifiable, Sendable {
    let id: String
    let messages: [MessageIndexItem]
    let durationMs: Double?

    // A steer belongs to the same turn. Keep every user message and let each
    // question or reply jump to its own ID, including assistant-only turns.
    static func results(turns: [CloudexTurn], remote: MessageIndexResponse? = nil, query: String) async -> [Self] {
        let worker = Task.detached(priority: .userInitiated) { () -> [Self] in
            let local = Dictionary(turns.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
            let index = remote?.data ?? []
            var byTurn = Dictionary(grouping: index, by: \.turnId)
            var order = index.map(\.turnId)
            // Older hosts only return previews. While a directory is open the
            // latest local turn can also grow after its remote index was read.
            let needsLocal = remote == nil || (!query.isEmpty && remote?.query == nil)
            let localTurns = needsLocal ? turns[...] : turns.suffix(1)
            for turn in localTurns {
                guard !Task.isCancelled else { return [] }
                byTurn[turn.id] = turn.directoryMessages
                order.append(turn.id)
            }
            var rows: [Self] = []
            for id in order {
                guard !Task.isCancelled else { return [] }
                guard !id.isEmpty, let source = byTurn.removeValue(forKey: id) else { continue }
                var seen = Set<String>()
                var matches = query.isEmpty
                var messages: [MessageIndexItem] = []
                for message in source where !message.id.isEmpty && seen.insert(message.id).inserted {
                    let text = (query.isEmpty ? String(message.text.prefix(240)) : message.text)
                        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    guard !text.isEmpty else { continue }
                    let snippet: String
                    if !query.isEmpty, let hit = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
                        matches = true
                        let start = text.index(hit.lowerBound, offsetBy: -18, limitedBy: text.startIndex) ?? text.startIndex
                        let end = text.index(hit.upperBound, offsetBy: 110, limitedBy: text.endIndex) ?? text.endIndex
                        snippet = (start > text.startIndex ? "…" : "") + text[start..<end] + (end < text.endIndex ? "…" : "")
                    } else {
                        snippet = String(text.prefix(240))
                    }
                    var summary = snippet
                    if message.role == "assistant", snippet.contains("**") || snippet.contains("`") || snippet.contains("]("),
                       let inline = try? AttributedString(markdown: snippet,
                           options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                        let plain = String(inline.characters)
                        // Preserve literal queries for Markdown syntax and hidden link targets.
                        if !plain.isEmpty && (query.isEmpty || plain.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil) {
                            summary = plain
                        }
                    }
                    messages.append(MessageIndexItem(id: message.id, turnId: id, role: message.role,
                                                     text: summary, createdAt: message.createdAt))
                }
                if matches && !messages.isEmpty {
                    rows.append(Self(id: id, messages: messages, durationMs: local[id]?.durationMs))
                }
            }
            return rows
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    var metadata: String {
        let start = messages.first?.createdAt
        let date = DateFormatting.string(from: start)
        let duration: String
        if let durationMs { duration = DateFormatting.duration(fromMilliseconds: durationMs) }
        else if let start, messages.count > 1, let end = messages.last?.createdAt,
                messages.last?.role == "assistant", end > start {
            duration = DateFormatting.duration(fromSeconds: end - start)
        } else { duration = "" }
        return [date, duration.isEmpty ? "" : cloudexLocalized("处理 %@", duration)].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

private struct ConversationDirectory: View {
    @EnvironmentObject private var viewModel: AppViewModel
    let threadID: String
    let bookmarkKey: String
    let visible: Bool
    let onSelect: (MessageIndexItem, String) -> Void
    @State private var query = ""
    @State private var resultQuery = ""
    @State private var rows: [MessageJumpItem] = []
    @State private var bookmarks: Set<String> = []
    @State private var bookmarkedOnly = false
    @State private var indexing = true
    @State private var fetching = false
    @State private var warning: String?
    @State private var retry = 0
    @State private var history: AppViewModel.DirectoryStamp?
    @State private var remote: (request: Request, response: MessageIndexResponse)?

    private struct Request: Equatable {
        let query: String
        let lastID: String?
        let status: String?
        let revision: String?
        let updatedAt: Double?
        let connected: Bool
        let visible: Bool
        let partial: Bool
        let retry: Int
    }

    private struct ResultsKey: Equatable {
        let request: Request
        let history: AppViewModel.DirectoryStamp?
        let hasRemote: Bool
    }

    var body: some View {
        let request = Request(query: query.split(whereSeparator: \.isWhitespace).joined(separator: " "),
            lastID: history?.latestID, status: history?.latestStatus,
            revision: history?.revision, updatedAt: history?.updatedAt,
            connected: viewModel.isConnected, visible: visible && history != nil,
            partial: history?.partial == true, retry: retry)
        let page = remote?.request == request ? remote?.response : nil
        let key = ResultsKey(request: request, history: history, hasRemote: page != nil)
        let searching = indexing || fetching
        let filtered = bookmarkedOnly ? rows.filter { bookmarks.contains($0.id) } : rows
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                DirectorySearchField(text: $query, visible: visible)
                    .frame(minHeight: 44)
                    .fixedSize(horizontal: false, vertical: true)
                Button { bookmarkedOnly.toggle() } label: {
                    Image(systemName: bookmarkedOnly ? "bookmark.fill" : "bookmark")
                        .foregroundStyle(bookmarkedOnly ? CloudexTheme.onAction : CloudexTheme.accent)
                        .frame(width: 44, height: 44)
                        .background(bookmarkedOnly ? CloudexTheme.accent : CloudexTheme.surface, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("directory-bookmarks")
                .accessibilityLabel(cloudexLocalized(bookmarkedOnly ? "显示全部消息" : "只看本机书签"))
                .accessibilityAddTraits(bookmarkedOnly ? .isSelected : [])
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            if let warning {
                HStack {
                    Text(cloudexLocalized(warning)).font(.footnote).foregroundStyle(CloudexTheme.secondary)
                    Spacer()
                    Button("重试") { retry += 1 }.frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal, 20)
            }
            if filtered.isEmpty {
                if searching {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !resultQuery.isEmpty {
                    ContentUnavailableView("没有匹配的消息", systemImage: "magnifyingglass")
                } else if bookmarkedOnly {
                    ContentUnavailableView {
                        Label("暂无书签", systemImage: "bookmark")
                    } description: {
                        Text("在对话目录中点书签图标，保存这一轮问答。")
                    } actions: {
                        Button("显示全部消息") { bookmarkedOnly = false }
                    }
                } else {
                    ContentUnavailableView("暂无对话", systemImage: "text.bubble")
                }
            } else {
                List(filtered) { row in
                    resultRow(row)
                        .listRowBackground(CloudexTheme.surface)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 10, trailing: 6))
                }
                .listStyle(.insetGrouped)
                .contentMargins(.top, 0, for: .scrollContent)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .overlay(alignment: .top) {
                    if searching { ProgressView().progressViewStyle(.linear) }
                }
            }
        }
        .background(CloudexTheme.homeCanvas)
        .onAppear { bookmarks = Set(UserDefaults.standard.stringArray(forKey: bookmarkKey) ?? []) }
        .onChange(of: query) { _, _ in retry = 0 }
        .onChange(of: visible, initial: true) { _, shown in history = shown ? viewModel.directoryStamp : nil }
        .onReceive(viewModel.directoryChanged) {
            if visible { history = viewModel.directoryStamp }
        }
        .task(id: request) { await refresh(request) }
        .task(id: key) {
            guard request.visible else { return }
            indexing = true
            let result = await MessageJumpItem.results(turns: viewModel.directoryHistory, remote: page, query: request.query)
            guard !Task.isCancelled else { return }
            rows = result
            resultQuery = request.query
            indexing = false
        }
    }

    @ViewBuilder
    private func resultRow(_ row: MessageJumpItem) -> some View {
        let marked = bookmarks.contains(row.id)
        HStack(alignment: .top, spacing: 2) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(row.messages) { message in
                    let question = message.role == "user"
                    Button { onSelect(message, resultQuery) } label: {
                        Text(highlightedAttributedString(message.text, query: resultQuery))
                            .font(question ? .headline : .subheadline)
                            .foregroundStyle(question ? Color.primary : CloudexTheme.secondary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(cloudexLocalized(question ? "跳转到问题：%@" : "跳转到回复：%@", message.text))
                    .accessibilityIdentifier("directory-\(message.role)-\(message.id)")
                }
                let metadata = row.metadata
                if !metadata.isEmpty {
                    Text(metadata).font(.caption.monospacedDigit()).foregroundStyle(CloudexTheme.secondary)
                        .padding(.top, 6)
                }
            }
            Button {
                if marked { bookmarks.remove(row.id) } else { bookmarks.insert(row.id) }
                if bookmarks.isEmpty { UserDefaults.standard.removeObject(forKey: bookmarkKey) }
                else { UserDefaults.standard.set(Array(bookmarks), forKey: bookmarkKey) }
            } label: {
                Image(systemName: marked ? "bookmark.fill" : "bookmark")
                    .foregroundStyle(marked ? CloudexTheme.accent : CloudexTheme.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("directory-bookmark-\(row.id)")
            .accessibilityLabel(cloudexLocalized(marked ? "移除本机书签" : "添加本机书签"))
            .accessibilityValue(row.messages.first?.text ?? "")
        }
    }

    private func refresh(_ request: Request) async {
        remote = nil
        fetching = false
        warning = nil
        guard request.visible, request.partial else { return }
        let query = request.query
        fetching = true
        defer { if !Task.isCancelled { fetching = false } }
        guard request.connected || request.retry > 0 else {
            warning = "仅显示已加载的消息"
            return
        }
        do {
            if !query.isEmpty { try await Task.sleep(for: .milliseconds(220)) }
            let page = try await viewModel.loadMessageIndex(threadID: threadID, query: query)
            try Task.checkCancellation()
            remote = (request, page)
            if !query.isEmpty && page.query == nil { warning = "旧版主机仅支持搜索已加载的消息和历史摘要" }
        } catch {
            guard !Task.isCancelled else { return }
            warning = "仅显示已加载的消息"
        }
    }
}

// UISearchTextField exposes marked text, so unfinished Chinese and Japanese
// composition never starts a search or gets overwritten by a network update.
private struct DirectorySearchField: UIViewRepresentable {
    @Binding var text: String
    let visible: Bool
    var identifier = "directory-search"
    var placeholder = "在此对话中查找"

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeUIView(context: Context) -> UISearchTextField {
        let field = UISearchTextField()
        field.accessibilityIdentifier = identifier
        field.placeholder = cloudexLocalized(placeholder)
        field.accessibilityLabel = field.placeholder
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.returnKeyType = .search
        field.clearButtonMode = .always
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addTarget(context.coordinator, action: #selector(Coordinator.edited(_:)), for: .editingChanged)
        field.delegate = context.coordinator
        return field
    }

    func updateUIView(_ field: UISearchTextField, context: Context) {
        if field.markedTextRange == nil, field.text != text { field.text = text }
        if !visible && field.isFirstResponder { field.resignFirstResponder() }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        let text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }
        @objc func edited(_ field: UITextField) {
            if field.markedTextRange == nil { text.wrappedValue = field.text ?? "" }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            return true
        }
    }
}


struct IPadConversationDirectoryView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    let onSelect: (_ messageID: String, _ turnID: String, _ query: String) -> Void
    let onOpenPage: (() -> Void)?
    let onClosePage: (() -> Void)?
    var showsNavigationChrome = true

    @ViewBuilder
    var body: some View {
        Group {
            if showsNavigationChrome {
                NavigationStack {
                    directoryContent
                        .toolbar {
                            if let onClosePage {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button(action: onClosePage) {
                                        Image(systemName: "chevron.left")
                                    }
                                    .accessibilityLabel("返回三栏视图")
                                }
                            }
                        }
                }
            } else {
                directoryContent
            }
        }
    }

    private var directoryContent: some View {
        MessageJumpListView(
            onSelect: onSelect,
            onExpand: onOpenPage,
            dismissOnSelection: false,
            showsNavigationChrome: showsNavigationChrome
        )
        .environmentObject(viewModel)
    }
}

private struct MessageJumpListView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var viewModel: AppViewModel
    let onSelect: (_ messageID: String, _ turnID: String, _ query: String) -> Void
    var onExpand: (() -> Void)? = nil
    var dismissOnSelection = true
    var showsNavigationChrome = true
    @State private var pendingSelection: (request: PendingMessageJump, generation: Int)?
    @State private var selectedSubpage = ConversationSubpage.conversation
    @State private var visitedSubpages: Set<ConversationSubpage> = [.conversation]

    private var pageTitle: LocalizedStringKey {
        switch selectedSubpage {
        case .conversation: "对话目录"
        case .files: "文件"
        case .review: "审阅"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("页面", selection: $selectedSubpage) {
                Label("对话", systemImage: "bubble.left.and.bubble.right")
                    .tag(ConversationSubpage.conversation)
                Label("文件", systemImage: "folder")
                    .tag(ConversationSubpage.files)
                Label("审阅", systemImage: "doc.text.magnifyingglass")
                    .tag(ConversationSubpage.review)
            }
            .pickerStyle(.segmented)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)

            ZStack {
                conversationDirectory
                    .opacity(selectedSubpage == .conversation ? 1 : 0)
                    .allowsHitTesting(selectedSubpage == .conversation)
                    .accessibilityHidden(selectedSubpage != .conversation)

                if visitedSubpages.contains(.files) { WorkspaceFilesView(rootPath: workspaceRoot)
                    .environmentObject(viewModel)
                    .id(workspaceID)
                    .opacity(selectedSubpage == .files ? 1 : 0)
                    .allowsHitTesting(selectedSubpage == .files)
                    .accessibilityHidden(selectedSubpage != .files)
                }

                if visitedSubpages.contains(.review) { ProjectReviewView(rootPath: workspaceRoot)
                    .environmentObject(viewModel)
                    .id(workspaceID)
                    .opacity(selectedSubpage == .review ? 1 : 0)
                    .allowsHitTesting(selectedSubpage == .review)
                    .accessibilityHidden(selectedSubpage != .review)
                }
            }
        }
        .navigationTitle(pageTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: selectedSubpage) { _, page in visitedSubpages.insert(page) }
        .onChange(of: workspaceID) { _, _ in visitedSubpages = [.conversation, selectedSubpage] }
        .modifier(DirectoryNavigationChromeModifier(
            isVisible: showsNavigationChrome,
            onExpand: onExpand
        ))
        .onDisappear {
            guard let selection = pendingSelection else { return }
            pendingSelection = nil
            // Wait until the pop transition has handed scrolling back to the
            // parent conversation before starting its explicit positioning.
            DispatchQueue.main.async {
                let request = selection.request
                guard let messageID = request.messageID, request.threadID == viewModel.selectedThreadID,
                      selection.generation == viewModel.conversationGeneration else { return }
                onSelect(messageID, request.turnID, request.query)
            }
        }
    }

    @ViewBuilder
    private var conversationDirectory: some View {
        if let threadID = viewModel.selectedThreadID {
            let key = "cloudex.bookmarks.\(viewModel.client.profileScope).\(viewModel.selectedAgentProvider.rawValue).\(threadID)"
            ConversationDirectory(threadID: threadID, bookmarkKey: key, visible: selectedSubpage == .conversation) { item, query in
                guard viewModel.selectedThreadID == threadID else { return }
                if dismissOnSelection {
                    pendingSelection = (PendingMessageJump(threadID: threadID, messageID: item.id,
                        turnID: item.turnId, query: query), viewModel.conversationGeneration)
                    dismiss()
                } else {
                    onSelect(item.id, item.turnId, query)
                }
            }
            .id("\(key).\(viewModel.conversationGeneration).\(viewModel.directoryHistoryGeneration)")
        } else {
            ContentUnavailableView("暂无对话", systemImage: "text.bubble")
        }
    }

    private var workspaceID: String { viewModel.client.cacheScope + "|" + workspaceRoot }

    private var workspaceRoot: String {
        viewModel.selectedProjectCWD
            ?? viewModel.selectedThread?.cwd
            ?? ""
    }
}

private struct DirectoryNavigationChromeModifier: ViewModifier {
    let isVisible: Bool
    let onExpand: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if isVisible {
            content
                .toolbar {
                    if let onExpand {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(action: onExpand) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                            }
                            .accessibilityLabel("打开侧边面板页面")
                        }
                    }
                }
                .toolbar(.visible, for: .navigationBar)
        } else {
            content
        }
    }
}

extension View {
    @ViewBuilder
    func nativeTopScrollEdgeEffect() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }

    @ViewBuilder
    func liquidGlass<S: Shape>(
        in shape: S,
        interactive: Bool = false,
        tint: Color? = nil
    ) -> some View {
        modifier(CloudexGlassModifier(shape: shape, interactive: interactive, tint: tint))
    }
}
