import AVFoundation
import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @Binding var isPresented: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var editingProfile: ServerProfile?
    @State private var showingNewProfile = false
    @State private var showingQRCodeScanner = false
    @State private var isConnecting = false

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                if let error = viewModel.profileStorageError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(CloudexTheme.failure)
                }
                Section {
                    Toggle("历史过程入口", isOn: $viewModel.chatDetails.process)
                        .accessibilityLabel("显示历史过程入口")
                    Toggle("思考摘要", isOn: $viewModel.chatDetails.thinking)
                        .accessibilityLabel("显示思考摘要")
                    Toggle("对话中的工具与改动", isOn: $viewModel.chatDetails.tools)
                        .accessibilityLabel("显示工具调用与文件改动")
                    Toggle("对话中的中间进展", isOn: $viewModel.chatDetails.progress)
                        .accessibilityLabel("显示中间进展")
                    Toggle("时间与 Token 用量", isOn: $viewModel.chatDetails.statistics)
                        .accessibilityLabel("显示时间与 Token 用量")
                } header: {
                    Text("对话显示").foregroundStyle(CloudexTheme.secondary)
                } footer: {
                    Text("开启历史过程入口后，点开过程或子智能体即可看到工具和进展。关闭后，子智能体沿用主对话的显示设置。")
                        .foregroundStyle(CloudexTheme.secondary)
                }
                .listRowInsets(toggleInsets)
                .listRowBackground(CloudexTheme.surface)

                Section {
                    Toggle("需要确认", isOn: Binding(get: { viewModel.notifyApprovals }, set: {
                        viewModel.updateNotificationSettings(approvals: $0, taskSuccess: viewModel.notifyTaskSuccess,
                                                             taskFailure: viewModel.notifyTaskFailure)
                    }))
                    Toggle("任务成功", isOn: Binding(get: { viewModel.notifyTaskSuccess }, set: {
                        viewModel.updateNotificationSettings(approvals: viewModel.notifyApprovals, taskSuccess: $0,
                                                             taskFailure: viewModel.notifyTaskFailure)
                    }))
                    Toggle("任务失败", isOn: Binding(get: { viewModel.notifyTaskFailure }, set: {
                        viewModel.updateNotificationSettings(approvals: viewModel.notifyApprovals,
                                                             taskSuccess: viewModel.notifyTaskSuccess, taskFailure: $0)
                    }))
                } header: {
                    Text("通知").foregroundStyle(CloudexTheme.secondary)
                } footer: {
                    Text("关闭通知后，仍可在应用内查看任务进展和确认请求。")
                        .foregroundStyle(CloudexTheme.secondary)
                }
                .listRowInsets(toggleInsets)
                .listRowBackground(CloudexTheme.surface)

                Section {
                    DisclosureGroup {
                        LabeledContent("服务器", value: viewModel.serverProfileTitle)
                        LabeledContent("地址", value: viewModel.serverURL).textSelection(.enabled)
                        LabeledContent("状态", value: viewModel.status)
                        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
                        LabeledContent("App 构建", value: "\(version) (\(build))")
                        LabeledContent("代码版本", value: Bundle.main.object(forInfoDictionaryKey: "CloudexSourceRevision") as? String ?? "development")
                    } label: {
                        Label("连接与版本信息", systemImage: "info.circle")
                    }
                }
                .listRowBackground(CloudexTheme.surface)
            }
            .listSectionSpacing(12)
            .scrollContentBackground(.hidden)
            .background(CloudexTheme.homeCanvas)
            .tint(CloudexTheme.accent)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { isPresented = false }
                        .fontWeight(.semibold)
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isConnecting = true
                        Task {
                            await viewModel.reconnect()
                            isConnecting = false
                        }
                    } label: {
                        if isConnecting {
                            ProgressView()
                        } else if !viewModel.isConnected && viewModel.activeServerProfile != nil {
                            Text("重新连接")
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(isConnecting || (viewModel.activeServerProfile == nil && viewModel.profileStorageError == nil))
                    .accessibilityLabel("重新连接")
                }
            }
            .sheet(item: $editingProfile) { profile in
                ServerProfileEditorView(profile: profile, isConnecting: $isConnecting)
                    .environmentObject(viewModel)
            }
            .modifier(ServerPairingSheets(showingNewProfile: $showingNewProfile,
                                          showingQRCodeScanner: $showingQRCodeScanner, isConnecting: $isConnecting))
        }
    }

    private let toggleInsets = EdgeInsets(top: 8, leading: CloudexTheme.inset, bottom: 8, trailing: CloudexTheme.inset)

    private func connectionIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.title3.weight(.medium))
            .foregroundStyle(CloudexTheme.accent)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .frame(width: CloudexTheme.iconSize, height: CloudexTheme.iconSize)
            .accessibilityHidden(true)
    }

    private var connectionSection: some View {
        let others = viewModel.serverProfiles.filter { $0.id != viewModel.selectedServerProfileID }
        return Section {
            if viewModel.activeServerProfile != nil || viewModel.isConnected {
                NavigationLink {
                    SyncStatusView(diagnostics: viewModel.syncDiagnostics)
                } label: {
                    HStack(spacing: 12) {
                        connectionIcon("waveform.path.ecg")
                        Text("同步状态")
                    }
                }
                .accessibilityIdentifier("sync-diagnostics")
            }
            Button {
                showingQRCodeScanner = true
            } label: {
                HStack(spacing: 12) {
                    connectionIcon("qrcode.viewfinder")
                    VStack(alignment: .leading, spacing: 4) {
                        Text("扫描服务器二维码")
                        Text("在电脑终端运行 cloudex pair")
                            .font(.footnote)
                            .foregroundStyle(CloudexTheme.secondary)
                    }
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: CloudexTheme.actionSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(CloudexPressStyle())
            .disabled(isConnecting)
            Button {
                showingNewProfile = true
            } label: {
                HStack(spacing: 12) {
                    connectionIcon("plus")
                    Text("手动添加服务器")
                }
            }
            .accessibilityLabel("新建服务器")
            .disabled(isConnecting)
            if !others.isEmpty {
                DisclosureGroup {
                    ForEach(others) { profile in
                        Button {
                            editingProfile = profile
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(profile.name).fontWeight(.medium)
                                    Text(profile.preferredURL)
                                        .font(.footnote)
                                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                        .truncationMode(.middle)
                                        .foregroundStyle(CloudexTheme.secondary)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "pencil").foregroundStyle(.secondary).accessibilityHidden(true)
                            }
                            .multilineTextAlignment(.leading)
                            .frame(minHeight: CloudexTheme.actionSize)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(CloudexPressStyle())
                        .disabled(isConnecting)
                        .accessibilityHint("编辑服务器")
                    }
                } label: {
                    HStack(spacing: 12) {
                        connectionIcon("server.rack")
                        Text("其他服务器")
                    }
                }
            }
        } header: {
            if let profile = viewModel.activeServerProfile {
                Button {
                    editingProfile = profile
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(profile.name)
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                .truncationMode(.middle)
                            connectionStatus
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "square.and.pencil")
                            .font(.title3)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .foregroundStyle(CloudexTheme.accent)
                            .frame(width: CloudexTheme.actionSize, height: CloudexTheme.actionSize)
                            .background(CloudexTheme.surface, in: Circle())
                            .accessibilityHidden(true)
                    }
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(CloudexPressStyle())
                .textCase(nil)
                .disabled(isConnecting)
                .accessibilityHint("编辑服务器")
            } else {
                let title = Text("连接与服务器").font(.headline).foregroundStyle(CloudexTheme.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack {
                        title.fixedSize()
                        Spacer(minLength: 10)
                        connectionStatus.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        title
                        connectionStatus
                    }
                }
                .textCase(nil)
            }
        }
        .listRowBackground(CloudexTheme.surface)
    }

    private var connectionStatus: some View {
        Group {
            if isConnecting || (!viewModel.isConnected && viewModel.isRefreshing) {
                Label("正在连接…", systemImage: "clock").foregroundStyle(CloudexTheme.secondary)
            } else if viewModel.isConnected {
                Label(cloudexLocalized("主机可达 · %@", viewModel.activeConnectionTitle), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(CloudexTheme.accent)
            } else {
                Label("未连接", systemImage: "exclamationmark.circle").foregroundStyle(CloudexTheme.attention)
            }
        }
        .font(.subheadline.weight(.medium))
    }
}

private struct SyncStatusView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @ObservedObject var diagnostics: SyncDiagnostics

    var body: some View {
        Form {
            Section {
                status("当前连接", viewModel.isConnected, yes: "已连接", no: "未连接", id: "sync-connection")
                status("最近一次健康检查", diagnostics.reachability, yes: "可达", no: "检查失败",
                       unknown: "尚未检查", id: "sync-host")
                row("当前线路", viewModel.activeConnectionTitle, id: "sync-route")
                if diagnostics.checkedAt != nil { row("上次检查", checkedAt, id: "sync-checked-at") }
                if let elapsed = diagnostics.elapsedMs {
                    row("检查耗时", cloudexLocalized("%lld 毫秒", Int64(elapsed)), id: "sync-elapsed")
                }
            } header: {
                if viewModel.activeServerProfile != nil {
                    Text(viewModel.serverProfileTitle).textCase(nil).foregroundStyle(CloudexTheme.secondary)
                }
            } footer: {
                if diagnostics.elapsedMs != nil {
                    Text("检查耗时包括网络请求和切换线路的时间。").foregroundStyle(CloudexTheme.secondary)
                }
            }
            .listRowBackground(CloudexTheme.surface)

            Section {
                status("全局事件", viewModel.globalStreamOpen, yes: "已订阅", no: "未订阅", id: "sync-global-stream")
                status("当前对话", viewModel.selectedThreadStreamOpen, yes: "已订阅", no: "未订阅",
                       unknown: "未选择对话", id: "sync-thread-stream")
            } header: {
                Text("事件订阅").foregroundStyle(CloudexTheme.secondary)
            } footer: {
                Text("主机收到新内容后才会推送。桌面版和 CLI 的回复可能分批显示。")
                    .foregroundStyle(CloudexTheme.secondary)
            }
            .listRowBackground(CloudexTheme.surface)

            if viewModel.selectedAgentProvider == .codex {
                Section {
                    status("控制通道", diagnostics.codexConnected, yes: "已连接", no: "未连接", id: "sync-codex")
                    row("历史来源", historySource, id: "sync-history")
                    if diagnostics.historySource == "cli-local" {
                        status("读取压缩记录", diagnostics.compressedHistory, yes: "支持", no: "不支持",
                               id: "sync-compressed")
                    }
                } header: {
                    Text(verbatim: "Codex").textCase(nil).foregroundStyle(CloudexTheme.secondary)
                } footer: {
                    if diagnostics.historySource == "cli-local" {
                        Text("读取主机本地记录不依赖 Codex 控制通道。").foregroundStyle(CloudexTheme.secondary)
                    }
                }
                .listRowBackground(CloudexTheme.surface)
            }
        }
        .listSectionSpacing(12)
        .scrollContentBackground(.hidden)
        .background(CloudexTheme.homeCanvas)
        .navigationTitle("同步状态")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var checkedAt: String {
        guard let date = diagnostics.checkedAt else { return cloudexLocalized("尚未检查") }
        return date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .standard)
    }

    private var historySource: String {
        switch diagnostics.historySource {
        case "cli-local": cloudexLocalized("主机本地记录")
        case "api-only": "Codex app-server"
        default: cloudexLocalized("未知")
        }
    }

    private func status(_ title: String, _ state: Bool?, yes: String, no: String,
                        unknown: String = "未知", id: String) -> some View {
        let value = state.map { $0 ? yes : no } ?? unknown
        return row(title, cloudexLocalized(value), state: state, id: id)
    }

    private func row(_ title: String, _ value: String, state: Bool? = nil, id: String) -> some View {
        let label = cloudexLocalized(title)
        return LabeledContent {
            if let state {
                HStack(spacing: 6) {
                    Image(systemName: state ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .accessibilityHidden(true)
                    Text(value).fontWeight(.medium)
                }
                .foregroundStyle(state ? CloudexTheme.accent : CloudexTheme.attention)
            } else {
                Text(value).monospacedDigit().foregroundStyle(CloudexTheme.secondary)
            }
        } label: {
            Text(label)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier(id)
    }
}

// First launch and Settings share the scanner, address validation and credential flow.
private struct ServerPairingSheets: ViewModifier {
    @EnvironmentObject private var viewModel: AppViewModel
    @Binding var showingNewProfile: Bool
    @Binding var showingQRCodeScanner: Bool
    @Binding var isConnecting: Bool
    @State private var showingScannerError = false
    @State private var scannerErrorMessage = ""

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingNewProfile) {
                ServerProfileEditorView(profile: nil, isConnecting: $isConnecting)
                    .environmentObject(viewModel)
            }
            .sheet(isPresented: $showingQRCodeScanner, onDismiss: {
                showingScannerError = !scannerErrorMessage.isEmpty
            }) {
                NavigationStack {
                    QRCodeScannerView { code in
                        if showingQRCodeScanner { connect(using: code) }
                    } onFailure: { message in
                        guard showingQRCodeScanner else { return }
                        showingQRCodeScanner = false
                        scannerErrorMessage = cloudexLocalized(message)
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle("扫描连接二维码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showingQRCodeScanner = false }
                        }
                    }
                }
            }
            .alert("无法扫描二维码", isPresented: $showingScannerError) {
                Button("好", role: .cancel) { scannerErrorMessage = "" }
            } message: {
                Text(scannerErrorMessage)
            }
    }

    private func connect(using code: String) {
        guard let payload = CloudexConnectionPayload(code: code) else {
            showingQRCodeScanner = false
            scannerErrorMessage = cloudexLocalized("这不是有效的 Cloudex 服务器连接二维码。")
            return
        }

        showingQRCodeScanner = false
        isConnecting = true
        Task {
            defer { isConnecting = false }
            let mode = payload.preferredConnectionMode
            await viewModel.saveServerProfile(
                id: nil,
                name: "",
                lanURL: mode == .lan ? payload.serverURL : "",
                tailscaleURL: mode == .tailscale ? payload.serverURL : "",
                connectionMode: mode,
                token: payload.token
            )
        }
    }
}

struct FirstConnectionView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingNewProfile = false
    @State private var showingQRCodeScanner = false
    @State private var isConnecting = false
    @State private var copiedCommand = false

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 48, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(CloudexTheme.accent)
                .frame(width: 104, height: 104)
                .background(CloudexTheme.selectedFill, in: Circle())
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text("连接电脑")
                    .font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("在电脑终端运行以下命令，然后扫描显示的二维码。")
                    .font(.body)
                    .foregroundStyle(CloudexTheme.secondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            Button {
                UIPasteboard.general.string = "cloudex pair"
                copiedCommand = true
            } label: {
                HStack(spacing: 10) {
                    if !dynamicTypeSize.isAccessibilitySize {
                        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(CloudexTheme.accent)
                    }
                    Text(verbatim: "cloudex pair")
                        .font(.body.monospaced().weight(.medium))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: copiedCommand ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(CloudexTheme.accent)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
                .padding(CloudexTheme.inset)
                .cloudexSurface(radius: CloudexTheme.inset)
                .contentShape(Rectangle())
            }
            .buttonStyle(CloudexPressStyle())
            .accessibilityLabel(cloudexLocalized(copiedCommand ? "已复制" : "复制命令"))
            .accessibilityValue("cloudex pair")
            .sensoryFeedback(.success, trigger: copiedCommand) { _, new in new }
            .task(id: copiedCommand) {
                guard copiedCommand else { return }
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { copiedCommand = false }
            }

            VStack(spacing: 8) {
                Button {
                    showingQRCodeScanner = true
                } label: {
                    Group {
                        if isConnecting {
                            HStack {
                                ProgressView().tint(CloudexTheme.onAction)
                                Text("正在连接…")
                            }
                        } else {
                            Label("扫描服务器二维码", systemImage: "qrcode.viewfinder")
                        }
                    }
                    .font(.headline)
                    .foregroundStyle(CloudexTheme.onAction)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(CloudexTheme.inset)
                    .frame(maxWidth: .infinity)
                    .background(CloudexTheme.accent, in: RoundedRectangle(cornerRadius: CloudexTheme.panelRadius))
                    .contentShape(Rectangle())
                }
                .buttonStyle(CloudexPressStyle())
                Button { showingNewProfile = true } label: {
                    Text("手动添加服务器")
                        .font(.body.weight(.medium))
                        .foregroundStyle(CloudexTheme.accent)
                        .frame(maxWidth: .infinity, minHeight: CloudexTheme.actionSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(CloudexPressStyle())
            }
            .disabled(isConnecting)
        }
        .frame(maxWidth: 350)
        .padding(.vertical, 32)
        .modifier(ServerPairingSheets(showingNewProfile: $showingNewProfile,
                                      showingQRCodeScanner: $showingQRCodeScanner, isConnecting: $isConnecting))
    }
}

private func isValidServerURL(_ address: String) -> Bool {
    (try? APIClient(serverURL: address, token: "").makeURL(path: "/api/health")) != nil
}

private struct ServerProfileEditorView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @Environment(\.dismiss) private var dismiss
    let profile: ServerProfile?
    @Binding var isConnecting: Bool
    @State private var name = ""
    @State private var lanURL = ""
    @State private var tailscaleURL = ""
    @State private var token = ""
    @State private var mode: ConnectionMode = .automatic
    @State private var showingDeleteConfirmation = false
    @State private var writeFailed = false

    private var changesHost: Bool {
        guard let profile else { return false }
        let addresses = [lanURL, tailscaleURL].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return !profile.matchesHost(addresses: addresses, token: token.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var addressError: String? {
        let lan = lanURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let tailscale = tailscaleURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lan.isEmpty && !isValidServerURL(lan) { return cloudexLocalized("请检查局域网地址，需以 http:// 或 https:// 开头。") }
        if !tailscale.isEmpty && !isValidServerURL(tailscale) { return cloudexLocalized("请检查 Tailscale 地址，需以 http:// 或 https:// 开头。") }
        if mode == .lan && lan.isEmpty { return cloudexLocalized("请填写局域网地址。") }
        if mode == .tailscale && tailscale.isEmpty { return cloudexLocalized("请填写 Tailscale 地址。") }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("主机名称").font(.subheadline.weight(.medium)).foregroundStyle(CloudexTheme.secondary)
                            .accessibilityHidden(true)
                        TextField("主机名称", text: $name, prompt: Text("留空时使用主机地址").foregroundStyle(CloudexTheme.secondary))
                            .autocorrectionDisabled()
                            .frame(minHeight: CloudexTheme.actionSize)
                    }
                    .listRowInsets(fieldInsets)
                    Picker("连接方式", selection: $mode) {
                        ForEach(ConnectionMode.allCases) { Text($0.title).tag($0) }
                    }
                }
                .listRowBackground(CloudexTheme.surface)

                Section {
                    addressField("局域网地址", value: $lanURL, example: "http://192.168.1.10:8890")
                    addressField("Tailscale 地址", value: $tailscaleURL, example: "http://100.64.0.1:8890")
                } header: {
                    Text("服务器地址").foregroundStyle(CloudexTheme.secondary)
                } footer: {
                    if let addressError {
                        Label(addressError, systemImage: "exclamationmark.circle").foregroundStyle(CloudexTheme.failure)
                    } else if mode == .automatic {
                        Text("至少填写一个地址。自动模式优先尝试局域网，也可通过 Tailscale 连接。")
                            .foregroundStyle(CloudexTheme.secondary)
                    }
                }
                .listRowBackground(CloudexTheme.surface)

                Section {
                    SecureField("AUTH_TOKEN", text: $token, prompt: Text(verbatim: "AUTH_TOKEN").foregroundStyle(CloudexTheme.secondary))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                        .accessibilityLabel("访问令牌")
                } header: {
                    Text("访问令牌").foregroundStyle(CloudexTheme.secondary)
                } footer: {
                    if changesHost {
                        Text("更换主机或令牌后，将重新读取对话。草稿与待发送消息保留在原连接中。")
                            .foregroundStyle(CloudexTheme.attention)
                    } else {
                        Text("保存后会连接这台服务器。").foregroundStyle(CloudexTheme.secondary)
                    }
                }
                .listRowBackground(CloudexTheme.surface)

                if profile != nil {
                    Section {
                        Button("删除服务器", role: .destructive) { showingDeleteConfirmation = true }
                    }
                    .listRowBackground(CloudexTheme.surface)
                }
            }
            .listSectionSpacing(CloudexTheme.inset)
            .contentMargins(.top, 16, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(CloudexTheme.homeCanvas)
            .tint(CloudexTheme.accent)
            .navigationTitle(cloudexLocalized(profile == nil ? "新建服务器" : "编辑服务器"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        isConnecting = true
                        Task { [viewModel, name, lanURL, tailscaleURL, mode, token] in
                            defer { isConnecting = false }
                            let saved = await viewModel.saveServerProfile(id: profile?.id, name: name, lanURL: lanURL,
                                tailscaleURL: tailscaleURL, connectionMode: mode, token: token)
                            if saved { dismiss() } else { writeFailed = true }
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(isConnecting || addressError != nil ||
                              (lanURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                               tailscaleURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
            .onAppear {
                guard let profile else { return }
                name = profile.name
                lanURL = profile.lanURL
                tailscaleURL = profile.tailscaleURL
                token = profile.token
                mode = profile.connectionMode
            }
            .confirmationDialog("删除这个服务器？", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    guard let profile else { return }
                    isConnecting = true
                    Task {
                        defer { isConnecting = false }
                        if await viewModel.deleteServerProfile(profile) { dismiss() } else { writeFailed = true }
                    }
                }
            } message: {
                Text(profile?.name ?? "")
            }
            .interactiveDismissDisabled(isConnecting)
            .alert(viewModel.profileStorageError ?? cloudexLocalized("无法保存连接信息，请解锁设备后重试。"), isPresented: $writeFailed) {
                Button("好", role: .cancel) {}
            }
        }
    }

    private let fieldInsets = EdgeInsets(top: 12, leading: CloudexTheme.inset, bottom: 4, trailing: CloudexTheme.inset)

    private func addressField(_ title: LocalizedStringKey, value: Binding<String>, example: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(CloudexTheme.secondary)
                .accessibilityHidden(true)
            TextField(title, text: value, prompt: Text(verbatim: example).foregroundStyle(CloudexTheme.secondary))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .frame(minHeight: CloudexTheme.actionSize)
        }
        .listRowInsets(fieldInsets)
    }
}

struct CloudexConnectionPayload {
    let serverURL: String
    let token: String

    init?(code: String) {
        guard let components = URLComponents(string: code),
              components.scheme?.lowercased() == "cloudex",
              components.host?.lowercased() == "connect",
              let serverURL = components.queryItems?.first(where: { $0.name == "url" })?.value,
              isValidServerURL(serverURL) else { return nil }

        self.serverURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        token = components.queryItems?.first(where: { $0.name == "token" })?.value ?? ""
    }

    var preferredConnectionMode: ConnectionMode {
        guard let host = URL(string: serverURL)?.host?.lowercased() else { return .lan }
        if host.hasSuffix(".ts.net") { return .tailscale }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4, parts[0] == 100, (64...127).contains(parts[1]) { return .tailscale }
        return .lan
    }
}

struct QRCodeScannerView: UIViewControllerRepresentable {
    let onScan: (String) -> Void
    let onFailure: (String) -> Void

    func makeUIViewController(context: Context) -> QRCodeScannerViewController {
        let controller = QRCodeScannerViewController()
        controller.onScan = onScan
        controller.onFailure = onFailure
        return controller
    }

    func updateUIViewController(_ uiViewController: QRCodeScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: QRCodeScannerViewController, coordinator: ()) {
        uiViewController.stopScanning()
    }
}

final class QRCodeScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScan: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    private let captureSession = AVCaptureSession()
    private let captureQueue = DispatchQueue(label: "cloudex.qr.capture", qos: .userInitiated)
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var isConfigured = false
    private var didFinish = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        requestAccessAndStart()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        updateVideoOrientation()
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.updateVideoOrientation()
        }
    }

    func stopScanning() {
        didFinish = true
        captureQueue.async { [captureSession] in
            if captureSession.isRunning { captureSession.stopRunning() }
        }
    }

    private func requestAccessAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureAndStart()
                    } else {
                        self?.fail("请在系统设置中允许 Cloudex 使用相机。")
                    }
                }
            }
        case .denied, .restricted:
            fail("请在系统设置中允许 Cloudex 使用相机。")
        @unknown default:
            fail("当前设备无法使用相机扫描二维码。")
        }
    }

    private func configureAndStart() {
        guard !didFinish else { return }
        if !isConfigured {
            guard let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  captureSession.canAddInput(input) else {
                fail("当前设备没有可用的相机。")
                return
            }
            captureSession.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard captureSession.canAddOutput(output) else {
                fail("无法启动二维码扫描。")
                return
            }
            captureSession.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]

            let layer = AVCaptureVideoPreviewLayer(session: captureSession)
            layer.videoGravity = .resizeAspectFill
            view.layer.insertSublayer(layer, at: 0)
            previewLayer = layer
            isConfigured = true
            view.setNeedsLayout()
        }

        updateVideoOrientation()
        captureQueue.async { [captureSession] in
            if !captureSession.isRunning { captureSession.startRunning() }
        }
    }

    private func updateVideoOrientation() {
        guard isConfigured, !didFinish, let interfaceOrientation = view.window?.windowScene?.interfaceOrientation else { return }
        let angle: CGFloat
        switch interfaceOrientation {
        case .portrait:
            angle = 90
        case .portraitUpsideDown:
            angle = 270
        case .landscapeLeft:
            angle = 180
        case .landscapeRight:
            angle = 0
        default:
            return
        }

        if let connection = previewLayer?.connection,
           connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        captureQueue.async { [captureSession] in
            for connection in captureSession.connections where connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }
    }

    private func fail(_ message: String) {
        guard !didFinish else { return }
        didFinish = true
        onFailure?(message)
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didFinish,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = object.stringValue else { return }
        stopScanning()
        onScan?(value)
    }
}
