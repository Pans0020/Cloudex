import SwiftUI

private extension View {
    func messageEditorForm() -> some View {
        self
            .listSectionSpacing(12)
            .contentMargins(.top, 16, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(CloudexTheme.homeCanvas)
            .tint(CloudexTheme.accent)
    }
}

private struct RecoverEditButton: View {
    let draft: ComposerDraft
    let source: ComposerDraft.EditSource
    let restore: (ComposerDraft.InterruptedEdit) -> Void

    var body: some View {
        if let edit = draft.interruptedEdit(source) {
            Button {
                guard draft.interruptedEdit(source) != nil else { return }
                draft.discardEdit(source)
                restore(edit)
            } label: {
                Label("恢复未保存的修改", systemImage: "arrow.uturn.backward")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: CloudexTheme.actionSize, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(CloudexTheme.accent)
            .buttonStyle(CloudexPressStyle())
            .accessibilityIdentifier("recover-interrupted-edit")
        }
    }
}

struct QueuedMessageEdit: Identifiable {
    let id: String
    let generation: Int
    let text: String
    let source: ComposerDraft.EditSource
}

struct QueuedMessageEditor: View {
    let viewModel: AppViewModel
    let edit: QueuedMessageEdit
    @State private var text: String
    @ScaledMetric(relativeTo: .body) private var previewHeight = 160
    @State private var readingLatest = false
    @State private var latestMessage: String?
    @State private var uncertainAttempt: String?
    @State private var confirmingReplacement = false
    @State private var noLongerEditable = false
    @State private var saving = false
    @State private var saveError: String?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    init(viewModel: AppViewModel, edit: QueuedMessageEdit) {
        self.viewModel = viewModel
        self.edit = edit
        _text = State(initialValue: edit.text)
    }

    private var tooLong: Bool { text.utf16.count > 100_000 }
    private var canSave: Bool {
        !saving && !noLongerEditable && !tooLong && text.contains { !$0.isWhitespace }
            && (saveError != nil || text != (latestMessage ?? edit.text))
    }

    var body: some View {
        NavigationStack {
            Form {
                if let latestMessage, !noLongerEditable {
                    Section {
                        let content = Text(verbatim: latestMessage)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .padding(.horizontal, 5)
                            .accessibilityIdentifier("queue-edit-latest")
                        ViewThatFits(in: .vertical) {
                            content
                            VStack(alignment: .leading, spacing: 0) {
                                content.lineLimit(4)
                                Button {
                                    focused = false
                                    readingLatest = true
                                } label: {
                                    HStack {
                                        Text("查看全文")
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                    }
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(CloudexTheme.accent)
                                    .padding(.horizontal, 5)
                                    .frame(minHeight: CloudexTheme.actionSize)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(CloudexPressStyle())
                                .accessibilityIdentifier("queue-edit-read-more")
                            }
                            .accessibilityElement(children: .contain)
                        }
                        .frame(maxHeight: previewHeight)
                    } header: {
                        Label("队列中的消息已更新", systemImage: "arrow.triangle.2.circlepath")
                            .foregroundStyle(CloudexTheme.attention)
                    }
                    .listRowBackground(CloudexTheme.surface)
                }
                Section {
                    if !saving && !noLongerEditable && latestMessage == nil && text == edit.text {
                        RecoverEditButton(draft: viewModel.composerDraft, source: edit.source) { recovered in
                            text = recovered.text
                            if recovered.needsComparison { latestMessage = edit.text }
                        }
                    }
                    if let warning = tooLong ? cloudexLocalized("消息太长，请缩短后再保存。") : saveError {
                        Text(warning)
                            .font(.subheadline)
                            .foregroundStyle(CloudexTheme.attention)
                            .accessibilityIdentifier("queue-edit-error")
                    }
                    TextEditor(text: $text)
                        .font(.body)
                        .lineSpacing(3)
                        .frame(minHeight: 160)
                        .focused($focused)
                        .disabled(saving)
                        .accessibilityLabel(cloudexLocalized("修改消息内容"))
                        .accessibilityIdentifier("queue-edit-input")
                } header: {
                    if latestMessage != nil {
                        Label("我的修改", systemImage: "square.and.pencil")
                            .foregroundStyle(CloudexTheme.secondary)
                    }
                }
                .listRowBackground(CloudexTheme.surface)
            }
            .messageEditorForm()
            .navigationTitle("修改排队消息")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $readingLatest) {
                ScrollView {
                    Text(verbatim: latestMessage ?? "")
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(16)
                        .accessibilityIdentifier("queue-edit-full-text")
                }
                .navigationTitle("队列中的消息")
                .navigationBarTitleDisplayMode(.inline)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(saving)
                        .accessibilityIdentifier("queue-edit-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if noLongerEditable {
                        CopyTextButton(value: text, label: "复制消息")
                            .disabled(text.isEmpty)
                            .accessibilityIdentifier("queue-edit-copy")
                    } else {
                        Button {
                            if latestMessage != nil { confirmingReplacement = true }
                            else { save() }
                        } label: {
                            if saving { ProgressView().controlSize(.small).accessibilityLabel("正在保存…") }
                            else if latestMessage != nil { Text("替换") }
                            else { Text(cloudexLocalized(saveError == nil ? "保存" : "重试")) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canSave)
                        .accessibilityIdentifier("queue-edit-save")
                        .confirmationDialog("用我的修改替换队列中的最新内容？", isPresented: $confirmingReplacement, titleVisibility: .visible) {
                            Button("确认替换", role: .destructive, action: save)
                            Button("取消", role: .cancel) {}
                        }
                    }
                }
            }
            .task { if latestMessage == nil { focused = true } }
        }
        .interactiveDismissDisabled(saving || text != (latestMessage ?? edit.text))
        .onDisappear {
            if edit.generation != viewModel.conversationGeneration, text != (latestMessage ?? edit.text) {
                let source = latestMessage.map(edit.source.replacingQueueText) ?? edit.source
                viewModel.composerDraft.rememberEdit(source, text: text, needsComparison: latestMessage != nil,
                                                     uncertainAttempt: uncertainAttempt)
            }
        }
        .protectEdits(viewModel)
    }

    private func save() {
        guard canSave else { return }
        saving = true
        focused = false
        saveError = nil
        // After a lost response the server may already have this editor's
        // last attempt. A different version still requires a fresh comparison.
        let expected = uncertainAttempt ?? latestMessage ?? edit.text
        Task { [edit, text] in
            guard edit.generation == viewModel.conversationGeneration else { return }
            let result = await viewModel.changeQueue("edit", id: edit.id, message: text, expectedMessage: expected)
            guard edit.generation == viewModel.conversationGeneration else { return }
            switch result {
            case .success:
                viewModel.composerDraft.discardEdit(edit.source)
                dismiss()
            case .failure(let error):
                defer { saving = false }
                if let api = error as? APIClientError, case .server(let status, _) = api {
                    if status == 412 || status == 409 {
                        await viewModel.loadMessageQueue()
                        guard edit.generation == viewModel.conversationGeneration else { return }
                        guard viewModel.queueError == nil else {
                            saveError = cloudexLocalized("无法核对最新内容，请检查连接后重试。")
                            return
                        }
                        if let current = viewModel.queueItems.first(where: { $0.id == edit.id }),
                           ["pending", "blocked"].contains(current.status) {
                            // A writer conflict can be temporary. Keep Retry
                            // available if the queue still has the expected text.
                            if status == 409, current.body.message == expected {
                                saveError = error.localizedDescription
                            } else {
                                uncertainAttempt = nil
                                latestMessage = current.body.message
                            }
                            return
                        }
                    }
                    noLongerEditable = [404, 409, 412].contains(status)
                    saveError = noLongerEditable ? cloudexLocalized("这条消息已无法修改。") : error.localizedDescription
                } else {
                    uncertainAttempt = text
                    saveError = cloudexLocalized("尚未确认保存，请检查连接后重试。")
                }
            }
        }
    }
}

struct SentMessageEditor: View {
    @ObservedObject var viewModel: AppViewModel
    let context: SentMessageEditContext
    @State private var source: ComposerDraft.EditSource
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
        _source = State(initialValue: ComposerDraft.EditSource(key: viewModel.composerDraft.key,
            original: .sent(turn: context.turnID, item: context.message.itemID,
                            text: context.message.text, attachments: context.message.attachments)))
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
                    if !isSubmitting, !unconfirmed, text == context.message.text, attachments == context.message.attachments {
                        RecoverEditButton(draft: viewModel.composerDraft, source: source) {
                            text = $0.text
                            attachments = $0.attachments
                        }
                    }
                    TextEditor(text: $text)
                        .font(.body)
                        .lineSpacing(3)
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
                                .buttonStyle(CloudexPressStyle())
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
                        Text(error).foregroundStyle(CloudexTheme.failure)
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
            .messageEditorForm()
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
                        viewModel.composerDraft.discardEdit(source)
                        Task {
                            let result = await viewModel.editUserMessage(context, replacement: text,
                                attachments: attachments, retryFork: retryFork)
                            switch result {
                            case .sent: dismiss()
                            case let .failed(message, fork, unknown):
                                isSubmitting = false
                                error = message
                                retryFork = fork
                                unconfirmed = unknown
                            }
                        }
                    } label: {
                        if isSubmitting { ProgressView().controlSize(.small) }
                        else { Text(cloudexLocalized("重新发送")) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend)
                    .accessibilityIdentifier("sent-message-edit-send")
                }
            }
            .interactiveDismissDisabled(isSubmitting || text != context.message.text || attachments != context.message.attachments)
            .onDisappear {
                // Once dispatched, the outgoing receipt owns recovery, including lost replies.
                if !isSubmitting, !unconfirmed, context.openGeneration != viewModel.conversationGeneration,
                   text != context.message.text || attachments != context.message.attachments {
                    viewModel.composerDraft.rememberEdit(source, text: text, attachments: attachments)
                }
            }
            .task { focused = true }
        }
    }
}
