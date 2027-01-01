import SwiftUI

/// A live change supersedes a read already in flight, including a clear while
/// the HTTP response still contains the old objective. Only the sheet owns it.
struct GoalDisplay {
    private(set) var goal: ThreadGoal?
    private(set) var revision = 0
    private(set) var failed = false
    private(set) var loading = false

    mutating func beginRead() -> Int {
        revision += 1
        loading = true
        failed = false
        return revision
    }

    mutating func accept(_ next: ThreadGoal?, request: Int? = nil) {
        if let request, request != revision { return }
        loading = false
        failed = false
        if let goal, let next, next.updatedAt < goal.updatedAt { return }
        revision += 1
        goal = next
    }

    mutating func fail(_ request: Int) {
        guard request == revision else { return }
        loading = false
        failed = true
    }
}

struct ConversationInfoSheet: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var display = GoalDisplay()
    @State private var reload = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private enum CopiedItem { case id, resume }
    @State private var copied: CopiedItem?

    private struct ReadKey: Equatable {
        let id: String?
        let reload: Int
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let id = viewModel.goalThreadID {
                        if let goal = display.goal, goal.threadId == id {
                            goalCard(goal)
                        } else if display.loading {
                            ProgressView(cloudexLocalized("正在读取目标…"))
                                .frame(maxWidth: .infinity)
                        }
                        if display.failed {
                            Button { reload += 1 } label: {
                                Label("目标读取失败，重试", systemImage: "arrow.clockwise")
                                    .frame(maxWidth: .infinity, minHeight: CloudexTheme.actionSize)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(CloudexPressStyle())
                            .foregroundStyle(CloudexTheme.accent)
                            .accessibilityIdentifier("retry-goal")
                        }
                    }
                    conversationCard
                    if let usage = viewModel.displayedUsage {
                        usageCards(usage)
                    }
                    if let thread = viewModel.selectedThread, !thread.id.isEmpty {
                        handoffCard(thread)
                    }
                }
                .frame(maxWidth: 600)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, CloudexTheme.edge)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(CloudexTheme.homeCanvas.ignoresSafeArea())
            .navigationTitle("对话信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("close-conversation-info")
                }
            }
            .tint(CloudexTheme.accent)
            .refreshable { await refreshGoal() }
            .task(id: ReadKey(id: viewModel.goalThreadID, reload: reload)) { await refreshGoal() }
            .onReceive(viewModel.threadGoalEvents) { event in
                guard let id = viewModel.goalThreadID else { return }
                switch event {
                case .refresh: reload += 1
                case let .changed(goal):
                    if goal?.threadId == id || goal == nil { display.accept(goal) }
                }
            }
        }
        .presentationDetents(display.goal != nil || viewModel.displayedUsage != nil || dynamicTypeSize.isAccessibilitySize
                             ? [.large] : [.medium, .large])
    }

    private func refreshGoal() async {
        guard let id = viewModel.goalThreadID else { display = GoalDisplay(); return }
        let request = display.beginRead()
        do {
            let goal = try await viewModel.readGoal(id)
            guard !Task.isCancelled, id == viewModel.goalThreadID else { return }
            display.accept(goal, request: request)
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, id == viewModel.goalThreadID else { return }
            display.fail(request)
        }
    }

    private func goalCard(_ goal: ThreadGoal) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    goalHeading.fixedSize()
                    Spacer(minLength: 12)
                    goalStatus(goal).fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) { goalHeading; goalStatus(goal) }
            }
            Text(goal.objective)
                .font(.body.weight(.medium))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier("goal-objective")
            Divider()
            if let budget = goal.tokenBudget {
                VStack(spacing: 8) {
                    infoRow("Token 预算", "\(goal.tokensUsed.formatted()) / \(budget.formatted())")
                    if let fraction = goal.budgetFraction {
                        ProgressView(value: fraction)
                            .tint(goal.status == "budgetLimited" ? CloudexTheme.attention : CloudexTheme.accent)
                            .accessibilityHidden(true)
                    }
                }
            } else {
                usageRow("已用 Token", value: goal.tokensUsed)
            }
            infoRow("运行时间", DateFormatting.duration(fromSeconds: Double(goal.timeUsedSeconds)))
        }
        .font(.subheadline)
        .padding(CloudexTheme.inset)
        .cloudexSurface(selected: true)
    }

    private var goalHeading: some View {
        Label("对话目标", systemImage: "scope")
            .font(.headline)
            .foregroundStyle(CloudexTheme.accent)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private func goalStatus(_ goal: ThreadGoal) -> some View {
        let symbol = switch goal.status {
        case "active": "play.circle.fill"
        case "paused": "pause.circle.fill"
        case "complete": "checkmark.circle.fill"
        case "blocked", "usageLimited", "budgetLimited": "exclamationmark.circle.fill"
        default: "questionmark.circle"
        }
        return HStack(spacing: 6) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(goal.statusLabel)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("goal-status")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(["complete", "active"].contains(goal.status) ? CloudexTheme.accent : CloudexTheme.attention)
    }

    private var conversationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(viewModel.navigationTitle)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .textSelection(.enabled)
            if let model = viewModel.selectedThread?.model?.nilIfEmpty {
                infoRow("模型", model).textSelection(.enabled)
            }
            if let cwd = viewModel.selectedThread?.cwd?.nilIfEmpty {
                Label {
                    Text(cwd).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "folder")
                }
                .foregroundStyle(CloudexTheme.secondary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(cloudexLocalized("工作目录，%@", cwd))
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(CloudexTheme.inset)
        .cloudexSurface()
    }

    private func handoffCard(_ thread: CloudexThread) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                UIPasteboard.general.string = thread.id
                copied = .id
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    copyLabel("对话 ID", item: .id)
                    Text(thread.id)
                        .font(.footnote.monospaced())
                        .foregroundStyle(CloudexTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minHeight: CloudexTheme.actionSize)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("copy-conversation-id")
            .accessibilityLabel(cloudexLocalized(copied == .id ? "已复制" : "复制对话 ID"))
            .accessibilityValue(thread.id)
            if !viewModel.isReadOnlyConversation, let command = thread.resumeCommand {
                Divider()
                Button {
                    UIPasteboard.general.string = command
                    copied = .resume
                } label: {
                    copyLabel("复制终端继续命令", item: .resume)
                        .frame(minHeight: CloudexTheme.actionSize)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("copy-resume-command")
                .accessibilityValue(command)
            }
        }
        .buttonStyle(CloudexPressStyle())
        .multilineTextAlignment(.leading)
        .foregroundStyle(CloudexTheme.accent)
        .padding(.horizontal, CloudexTheme.inset)
        .padding(.vertical, 12)
        .cloudexSurface()
        .sensoryFeedback(.success, trigger: copied) { _, new in new != nil }
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(2)); copied = nil }
            catch { return }
        }
    }

    private func copyLabel(_ title: String, item: CopiedItem) -> some View {
        HStack(spacing: 12) {
            Text(cloudexLocalized(copied == item ? "已复制" : title))
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: copied == item ? "checkmark" : "doc.on.doc")
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func usageCards(_ usage: CloudexUsage) -> some View {
        if let window = usage.modelContextWindow, window > 0 {
            VStack(alignment: .leading, spacing: 10) {
                Label("上下文窗口", systemImage: "chart.bar").font(.headline).accessibilityAddTraits(.isHeader)
                usageRow("窗口大小", value: window)
                usageRow("本轮剩余", value: usage.contextRemaining)
            }
            .padding(CloudexTheme.inset)
            .cloudexSurface()
        }
        if usage.last != nil || usage.total != nil {
            VStack(alignment: .leading, spacing: CloudexTheme.inset) {
                if let last = usage.last { usageRows("本轮对话", usage: last) }
                if let total = usage.total { usageRows("整段对话累计", usage: total) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(CloudexTheme.inset)
            .cloudexSurface()
        }
    }

    private func usageRows(_ title: String, usage: TokenUsage) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(cloudexLocalized(title)).font(.headline).accessibilityAddTraits(.isHeader)
            usageRow("输入 Token", value: usage.inputTokens)
            usageRow("缓存输入", value: usage.cachedInputTokens)
            usageRow("输出 Token", value: usage.outputTokens)
            usageRow("推理输出", value: usage.reasoningOutputTokens)
            if let total = usage.totalTokens, total >= 0 {
                Divider()
                infoRow("合计", total.formatted()).fontWeight(.semibold)
            }
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        LabeledContent {
            Text(value).foregroundStyle(Color.primary).monospacedDigit()
        } label: {
            Text(cloudexLocalized(title)).foregroundStyle(CloudexTheme.secondary)
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(cloudexLocalized(title))
        .accessibilityValue(value)
    }

    @ViewBuilder
    private func usageRow(_ title: String, value: Int?) -> some View {
        if let value, value >= 0 {
            infoRow(title, value.formatted())
        }
    }
}
