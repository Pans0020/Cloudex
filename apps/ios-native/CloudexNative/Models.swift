import Foundation
import SwiftUI

private struct CloudexIPadWindowedKey: EnvironmentKey {
    static let defaultValue = false
}

private struct CloudexBottomSafeAreaKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var cloudexIsWindowedIPad: Bool {
        get { self[CloudexIPadWindowedKey.self] }
        set { self[CloudexIPadWindowedKey.self] = newValue }
    }

    var cloudexBottomSafeArea: CGFloat {
        get { self[CloudexBottomSafeAreaKey.self] }
        set { self[CloudexBottomSafeAreaKey.self] = newValue }
    }
}

struct MessageTextHighlight: Equatable {
    let messageID: String
    let query: String
}

func highlightedAttributedString(_ text: String, query: String?) -> AttributedString {
    highlightedAttributedString(AttributedString(text), query: query)
}

func highlightedAttributedString(_ source: AttributedString, query: String?) -> AttributedString {
    guard let query else { return source }
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return source }

    var result = source
    let plainText = String(result.characters)
    var searchStart = plainText.startIndex
    while searchStart < plainText.endIndex,
          let match = plainText.range(
              of: trimmed,
              options: [.caseInsensitive, .diacriticInsensitive],
              range: searchStart..<plainText.endIndex
          ) {
        guard let lower = AttributedString.Index(match.lowerBound, within: result),
              let upper = AttributedString.Index(match.upperBound, within: result) else { break }
        result[lower..<upper].foregroundColor = CloudexTheme.onAction
        result[lower..<upper].backgroundColor = CloudexTheme.accent
        searchStart = match.upperBound
    }
    return result
}

func markdownInlineCodeBackground(_ source: AttributedString) -> AttributedString {
    var result = source
    for run in result.runs {
        guard run.inlinePresentationIntent?.contains(.code) == true else { continue }
        result[run.range].backgroundColor = Color(.systemGray5)
    }
    return result
}

func cloudexLocalized(_ key: String) -> String {
    NSLocalizedString(key, bundle: .main, value: key, comment: "")
}

func cloudexLocalized(_ key: String, _ arguments: CVarArg...) -> String {
    let format = NSLocalizedString(key, bundle: .main, value: key, comment: "")
    return String(format: format, locale: Locale.current, arguments: arguments)
}

enum ConnectionMode: String, CaseIterable, Identifiable, Codable {
    case automatic
    case lan
    case tailscale

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return cloudexLocalized("自动")
        case .lan: return cloudexLocalized("局域网")
        case .tailscale: return "Tailscale"
        }
    }
}

enum CodexExecutionMode: String, CaseIterable, Identifiable, Codable {
    case requestApproval
    case approveForMe
    case fullAccess

    var id: String { rawValue }

    var title: String {
        switch self {
        case .requestApproval: return cloudexLocalized("请求批准")
        case .approveForMe: return cloudexLocalized("替我审批")
        case .fullAccess: return cloudexLocalized("完全访问")
        }
    }

    var systemImage: String {
        switch self {
        case .requestApproval: return "hand.raised"
        case .approveForMe: return "checkmark.shield"
        case .fullAccess: return "lock.open"
        }
    }

    var sandbox: String {
        switch self {
        case .requestApproval, .approveForMe: return "workspace-write"
        case .fullAccess: return "danger-full-access"
        }
    }

    var approvalPolicy: String {
        switch self {
        case .requestApproval, .approveForMe: return "on-request"
        case .fullAccess: return "never"
        }
    }

    var approvalsReviewer: String {
        switch self {
        case .approveForMe: return "auto_review"
        case .requestApproval, .fullAccess: return "user"
        }
    }

    var sandboxPolicyType: String {
        switch self {
        case .requestApproval, .approveForMe: return "workspaceWrite"
        case .fullAccess: return "dangerFullAccess"
        }
    }
}

enum ClaudeExecutionMode: String, CaseIterable, Identifiable, Codable {
    case manual
    case acceptEdits
    case plan
    case bypassPermissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: return cloudexLocalized("手动确认")
        case .acceptEdits: return cloudexLocalized("接受编辑")
        case .plan: return cloudexLocalized("计划")
        case .bypassPermissions: return cloudexLocalized("绕过权限")
        }
    }

    var systemImage: String {
        switch self {
        case .manual: return "hand.raised"
        case .acceptEdits: return "pencil.and.outline"
        case .plan: return "list.clipboard"
        case .bypassPermissions: return "lock.open"
        }
    }
}

enum AgentProvider: String, CaseIterable, Identifiable, Codable {
    case codex
    case qwen
    case claude

    // Match the controller's provider groups and default order. A missing or
    // unfamiliar group must not exclude providers discovered on older hosts.
    static func options(for group: String?) -> [AgentProvider]? {
        switch group {
        case "all": allCases
        case "both": [.codex, .qwen]
        case "codex-claude": [.codex, .claude]
        case "qwen-claude": [.qwen, .claude]
        default: group.flatMap { AgentProvider(rawValue: $0) }.map { [$0] }
        }
    }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .codex: return "Codex"
        case .qwen: return "Qwen"
        case .claude: return "Claude"
        }
    }
    var systemImage: String {
        switch self {
        case .codex: return "sparkles"
        case .qwen: return "q.circle"
        case .claude: return "c.circle"
        }
    }
}

struct HealthResponse: Codable {
    let ok: Bool
    let codexConnected: Bool?
    let pendingApprovalCount: Int?
    let pendingInputCount: Int?
    var threadRename: Bool? = nil
    var threadUnarchive: Bool? = nil
    var cliThreadUnarchive: Bool? = nil
    var historySource: String? = nil
    var threadGoal: Bool? = nil
    var threadReadState: Bool? = nil
    var compressedHistory: Bool? = nil
    var agentProvider: String? = nil

    var hasNoPendingRequests: Bool { pendingApprovalCount == 0 && pendingInputCount == 0 }
}

struct ThreadGoal: Decodable, Equatable, Sendable {
    let threadId: String
    let objective: String
    let status: String
    let tokenBudget: Int?
    let tokensUsed: Int
    let timeUsedSeconds: Int
    let updatedAt: Int

    var statusLabel: String {
        switch status {
        case "active": return cloudexLocalized("运行中")
        case "paused": return cloudexLocalized("已暂停")
        case "blocked": return cloudexLocalized("受阻")
        case "usageLimited": return cloudexLocalized("已达用量上限")
        case "budgetLimited": return cloudexLocalized("已达预算上限")
        case "complete": return cloudexLocalized("已完成")
        default: return cloudexLocalized("状态未知")
        }
    }

    var budgetFraction: Double? {
        guard let tokenBudget, tokenBudget > 0 else { return nil }
        return min(1, Double(tokensUsed) / Double(tokenBudget))
    }

    func valid(for id: String) -> Bool {
        threadId == id && tokensUsed >= 0 && (tokenBudget ?? 0) >= 0 && updatedAt >= 0
            && timeUsedSeconds >= 0 && Double(timeUsedSeconds) < Double(Int.max)
    }
}

struct ThreadGoalResponse: Decodable, Sendable {
    let goal: ThreadGoal?
}

enum ThreadGoalEvent {
    case changed(ThreadGoal?)
    case refresh
}

struct CollaborationModesResponse: Decodable {
    struct Mode: Decodable { let name: String; let mode: String? }
    let data: [Mode]
}

struct QueuedMessage: Codable, Identifiable, Equatable {
    struct Body: Codable, Equatable {
        struct File: Codable, Equatable { let path: String }
        let message: String
        var files: [File]?
        var model: String?
        var effort: String?
        var collaborationMode: String?
    }
    let id: String
    var body: Body
    var status: String
    var error: String?
    var turnId: String?
    var statusTitle: String {
        switch status {
        case "pending": return "排队中"
        case "dispatching": return "正在发送"
        case "running": return "执行中"
        case "blocked": return "等待写入权"
        case "unconfirmed": return "发送结果待确认"
        case "failed": return "执行失败"
        case "uploading": return "待上传"
        default: return status
        }
    }
}
struct MessageQueueSnapshot: Codable { let paused: Bool; let items: [QueuedMessage]; var revision: Int? = nil }
struct LocalQueueDraft: Codable {
    let id: String
    let payload: Data
    var directoryScope: UUID?
}

struct ConnectionHistoryItem: Codable, Identifiable, Equatable {
    let id: String
    let serverURL: String
    let token: String
    let connectionMode: ConnectionMode
    var lastUsedAt: Double

    init(serverURL: String, token: String, connectionMode: ConnectionMode, lastUsedAt: Double = Date().timeIntervalSince1970) {
        self.id = "\(serverURL)|\(token)"
        self.serverURL = serverURL
        self.token = token
        self.connectionMode = connectionMode
        self.lastUsedAt = lastUsedAt
    }

    var maskedToken: String {
        let characters = Array(token)
        guard characters.count > 8 else {
            guard characters.count > 4 else { return String(repeating: "•", count: max(4, characters.count)) }
            return "\(String(characters.prefix(4)))••••\(String(characters.suffix(4)))"
        }
        return "\(token.prefix(4))••••\(token.suffix(4))"
    }
}

struct ServerProfile: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var lanURL: String
    var tailscaleURL: String
    var token: String
    var connectionMode: ConnectionMode
    var lastUsedAt: Double

    var preferredURL: String {
        switch connectionMode {
        case .tailscale: return tailscaleURL
        case .lan, .automatic: return lanURL.isEmpty ? tailscaleURL : lanURL
        }
    }

    var activeURL: String {
        switch connectionMode {
        case .automatic: return preferredURL
        case .lan: return lanURL
        case .tailscale: return tailscaleURL
        }
    }

    func matchesHost(addresses: [String], token: String) -> Bool {
        guard self.token == token else { return false }
        return addresses.contains { !$0.isEmpty && ($0 == lanURL || $0 == tailscaleURL) }
    }

    var maskedToken: String {
        let characters = Array(token)
        guard characters.count > 8 else {
            guard characters.count > 4 else { return String(repeating: "•", count: max(4, characters.count)) }
            return "\(String(characters.prefix(4)))••••\(String(characters.suffix(4)))"
        }
        return "\(token.prefix(4))••••\(token.suffix(4))"
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        lanURL: String,
        tailscaleURL: String,
        token: String,
        connectionMode: ConnectionMode,
        lastUsedAt: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.name = name
        self.lanURL = lanURL
        self.tailscaleURL = tailscaleURL
        self.token = token
        self.connectionMode = connectionMode
        self.lastUsedAt = lastUsedAt
    }
}

struct ServerOverview: Identifiable, Equatable {
    let id: String
    let isOnline: Bool
    let work: CurrentWork
    let projects: [CloudexProject]
}

struct ProjectsResponse: Codable {
    let data: [CloudexProject]
    let total: Int?
    var directoryScope: UUID? = nil
}

struct ProjectSnapshot: Codable {
    let projects: [CloudexProject]
    var reason: String? = nil
    var directoryScope: UUID? = nil
}

struct ApprovalsResponse: Codable {
    let data: [ApprovalRequest]
}

struct InputsResponse: Codable {
    let data: [InputRequest]
}

struct InputRequest: Codable, Identifiable, Equatable {
    let id: String
    let method: String
    let threadId: String?
    let serverName: String?
    let mode: String?
    let title: String?
    let message: String?
    let description: String?
    let challenge: String?
    let url: String?
    let questions: [InputQuestion]?
    let fields: [InputField]?
    var requestKey: String? = nil
    var isBlocking: Bool? = nil

    // Elicitation requests and older Codex hosts omit this flag.
    var blocksTask: Bool { isBlocking != false }
    var waitingThreadID: String? { blocksTask ? threadId : nil }
    var summary: String? { questions?.first?.question ?? title ?? message }
    var isQuestion: Bool { method == "item/tool/requestUserInput" || method == "tool/requestUserInput" }
    var canRespond: Bool {
        guard requestKey?.isEmpty == false else { return false }
        guard isQuestion else { return true }
        // The answer dictionary must never bind a private and a public field to the same value.
        guard let questions, !questions.isEmpty else { return false }
        var ids = Set<String>()
        return questions.allSatisfy { !$0.id.isEmpty && ids.insert($0.id).inserted }
    }
}

struct InputQuestion: Codable, Equatable, Identifiable {
    let id: String
    let header: String
    let question: String
    let options: [InputOption]?
    let isSecret: Bool?
    var isOther: Bool? = nil
}

struct InputOption: Codable, Equatable {
    let label: String
    let description: String
}

struct InputField: Codable, Equatable, Identifiable {
    let key: String
    let title: String
    let description: String?
    let type: String
    let options: [String]?
    let required: Bool
    var id: String { key }
}

struct ApprovalResolvedEvent: Codable {
    var id: String
    let threadId: String?
    let decision: String?
    let approval: ApprovalRequest?
    var requestKey: String? = nil
}

enum ApprovalDecision: String, CaseIterable {
    case accept
    case acceptForSession
    case decline
    case cancel

    var systemTitle: String {
        switch self {
        case .accept: return cloudexLocalized("用户已允许操作")
        case .acceptForSession: return cloudexLocalized("用户已允许本会话中的同类操作")
        case .decline: return cloudexLocalized("用户已禁止操作")
        case .cancel: return cloudexLocalized("用户已取消任务")
        }
    }
}

struct ApprovalPermission: Codable, Equatable {
    let access: String
    var targets: [String]? = nil

    var title: String? {
        switch access {
        case "network": return "访问网络"
        case "offline": return "禁止网络访问"
        case "read": return "读取"
        case "write": return "写入"
        case "deny": return "禁止访问"
        case "depth": return "最大扫描深度"
        default: return nil
        }
    }

    var description: String {
        let label = cloudexLocalized(title ?? "无法完整显示请求的权限")
        guard let targets, !targets.isEmpty else { return label }
        return targets.map { label + "  " + $0 }.joined(separator: "\n")
    }
}

struct ApprovalRequest: Codable, Identifiable, Equatable {
    let id: String
    let method: String
    let threadId: String?
    let turnId: String?
    let itemId: String?
    let reason: String?
    let command: String?
    let cwd: String?
    let grantRoot: String?
    let networkApprovalContext: NetworkApprovalContext?
    let availableDecisions: [String]?
    let permissionSummary: String?
    let requestedAt: Double?
    var requestKey: String? = nil
    var kind: String? = nil
    var receiptId: String? = nil
    var redactedCommand: String? = nil
    var permissionDetails: [ApprovalPermission]? = nil

    var isFileChange: Bool { method == "item/fileChange/requestApproval" }
    var isPermissionRequest: Bool { method == "item/permissions/requestApproval" }
    var isHumanCheckpoint: Bool { kind == "humanCommand" }
    var isTerminalInput: Bool { kind == "writeStdin" }

    var displayedPermissions: String? {
        guard let permissionDetails, !permissionDetails.isEmpty else { return permissionSummary }
        return permissionDetails.map(\.description).joined(separator: "\n")
    }

    var allowsQuickResponse: Bool {
        requestKey != nil && method == "item/commandExecution/requestApproval"
            && (kind == nil || kind == "command") && redactedCommand == nil
            && displayedPermissions == nil && networkApprovalContext == nil && grantRoot == nil
            && decisions == [.accept, .acceptForSession, .decline]
    }

    func supports(_ decision: ApprovalDecision) -> Bool {
        decisions.contains(decision)
    }

    var decisions: [ApprovalDecision] {
        // The numeric RPC id alone can refer to a new request after a reconnect.
        guard requestKey?.isEmpty == false else { return [] }
        let defaults: [ApprovalDecision] = isHumanCheckpoint ? [.accept, .decline, .cancel] : [.accept, .acceptForSession, .decline]
        let choices = availableDecisions?.compactMap(ApprovalDecision.init(rawValue:)) ?? defaults
        let unknown = permissionDetails?.contains { $0.title == nil } == true
        var seen = Set<ApprovalDecision>()
        return choices.filter { decision in
            if isHumanCheckpoint && decision == .acceptForSession { return false }
            if isPermissionRequest && decision == .cancel { return false }
            if unknown && (decision == .accept || decision == .acceptForSession) { return false }
            return seen.insert(decision).inserted
        }
    }
}

struct NetworkApprovalContext: Codable, Equatable {
    let host: String?
    let protocolName: String?
    let port: Int?

    private enum CodingKeys: String, CodingKey {
        case host
        case protocolName = "protocol"
        case port
    }
}

struct CloudexProject: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let cwd: String
    let threads: [CloudexThread]
    let updatedAt: Double?

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let components = cwd.split(separator: "/").map(String.init)
        if let last = components.last { return last }
        if components.count >= 2 {
            return "\(components[components.count - 2]) / \(components[components.count - 1])"
        }
        return trimmed.isEmpty ? cloudexLocalized("未命名项目") : trimmed
    }

    var isNoProjectLike: Bool {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "未指定项目目录" { return true }
        if trimmed.contains("/Documents/Codex/") || trimmed.hasSuffix("/Documents/Codex") { return true }
        if trimmed.contains("/.codex/") { return true }
        return false
    }
}

struct CloudexThread: Codable, Identifiable, Equatable {
    let id: String
    var name: String?
    let preview: String?
    let cwd: String?
    let status: ThreadStatus?
    let model: String?
    let createdAt: Double?
    let updatedAt: Double?
    let usage: CloudexUsage?
    let provider: String?
    var reasoningEffort: String? = nil
    var syncRevision: String? = nil
    var inheritedRevision: String? = nil
    var parentThreadId: String? = nil
    var agentNickname: String? = nil
    var agentRole: String? = nil
    var agentPath: String? = nil
    var agentStatus: String? = nil
    var threadSource: String? = nil
    var canAcceptDirectInput: Bool? = nil
    var subagents: [CloudexThread]? = nil
    var archiveScope: String? = nil
    var forkedFromId: String? = nil

    var title: String {
        let value = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value, !value.isEmpty { return value }
        let fallback = preview?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let fallback, !fallback.isEmpty { return fallback }
        return cloudexLocalized("未命名对话")
    }

    var isActive: Bool { status?.type == "active" }
    var awaitingAction: Bool {
        status?.activeFlags?.contains { $0 == "waitingOnApproval" || $0 == "waitingOnUserInput" } == true
    }

    var isSubagent: Bool { parentThreadId != nil || threadSource == "subagent" }
    var agentTitle: String {
        for value in [agentNickname, agentPath, name, agentRole] {
            if let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty { return value }
        }
        return title
    }
    var agentActivity: String {
        switch agentStatus {
        case "running": return "active"
        case "pendingInit": return "pending"
        case "errored": return "failed"
        case "shutdown": return "closed"
        case "notFound": return "unknown"
        default: break
        }
        if let agentStatus {
            return ["active", "completed", "failed", "interrupted", "waiting", "pending", "closed", "unknown"].contains(agentStatus) ? agentStatus : "unknown"
        }
        return isActive ? "active" : "unknown"
    }
    static let activityOrder = ["active", "waiting", "pending", "completed", "failed", "interrupted", "closed", "unknown"]
    var agentActivityTitle: String { Self.activityTitle(for: agentActivity) }
    static func activityTitle(for status: String) -> String {
        switch status {
        case "active": return cloudexLocalized("运行中")
        case "completed": return cloudexLocalized("已完成")
        case "failed": return cloudexLocalized("失败")
        case "interrupted": return cloudexLocalized("已中断")
        case "waiting": return cloudexLocalized("等待中")
        case "pending": return cloudexLocalized("准备中")
        case "closed": return cloudexLocalized("已关闭")
        default: return cloudexLocalized("状态未知")
        }
    }

    enum WorkStatus { case pending, running }

    // A root counts once. A request at any depth outranks ongoing work.
    func workStatus(requests: Set<String>) -> WorkStatus? {
        if requests.contains(id) || awaitingAction || agentActivity == "waiting" { return .pending }
        var running = isActive || agentActivity == "active"
        for child in subagents ?? [] {
            switch child.workStatus(requests: requests) {
            case .pending: return .pending
            case .running: running = true
            case nil: break
            }
        }
        return running ? .running : nil
    }

    var descendants: [CloudexThread] {
        (subagents ?? []).flatMap { [$0] + $0.descendants }
    }

    func descendant(withID threadID: String) -> CloudexThread? {
        if id == threadID { return self }
        for child in subagents ?? [] {
            if let found = child.descendant(withID: threadID) { return found }
        }
        return nil
    }

    // Older hosts and compact indexes may only version the whole conversation.
    func hasSameHistoryVersion(as other: Self) -> Bool {
        if syncRevision != other.syncRevision { return false }
        return syncRevision?.isEmpty == false || updatedAt == other.updatedAt
    }

    var agentProvider: AgentProvider {
        AgentProvider(rawValue: provider ?? "") ?? .codex
    }

}

// Search only the selected conversation's metadata. A match never loads
// the child transcript or promotes it into the main conversation list.
struct SubagentDirectory {
    enum Filter: Equatable {
        case direct
        case all
        case status(String)
    }

    struct Entry: Identifiable {
        let agent: CloudexThread
        let path: String?
        var id: String { agent.id }
    }

    let entries: [Entry]
    let counts: [String: Int]

    init(_ agents: [CloudexThread]) {
        var rows = [Entry](), totals = [String: Int]()
        var visited = Set<String>()
        func append(_ list: [CloudexThread], path: String?) {
            for agent in list where visited.insert(agent.id).inserted {
                rows.append(Entry(agent: agent, path: path))
                totals[agent.agentActivity, default: 0] += 1
                if let children = agent.subagents, !children.isEmpty {
                    append(children, path: path.map { $0 + " › " + agent.agentTitle } ?? agent.agentTitle)
                }
            }
        }
        append(agents, path: nil)
        entries = rows
        counts = totals
    }

    func results(_ filter: Filter, query: String) -> [Entry] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return entries.filter { row in
            let agent = row.agent
            if case let .status(value) = filter, value != agent.agentActivity { return false }
            if terms.isEmpty { return filter != .direct || row.path == nil }
            let fields = [agent.agentNickname, agent.name, agent.agentRole, agent.agentPath, agent.preview, row.path]
            return terms.allSatisfy { term in fields.contains { $0?.localizedStandardContains(term) == true } }
        }
    }
}

struct CloudexUsage: Codable, Equatable {
    let total: TokenUsage?
    let last: TokenUsage?
    let modelContextWindow: Int?
    let updatedAt: Double?

    var contextRemaining: Int? {
        guard let window = modelContextWindow, window > 0, let used = last?.totalTokens, used >= 0 else { return nil }
        return max(0, window - used)
    }

    private enum CodingKeys: String, CodingKey {
        case total
        case last
        case modelContextWindow
        case modelContextWindowSnake = "model_context_window"
        case updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        total = try container.decodeIfPresent(TokenUsage.self, forKey: .total)
        last = try container.decodeIfPresent(TokenUsage.self, forKey: .last)
        let camelContextWindow = try container.decodeIfPresent(Int.self, forKey: .modelContextWindow)
        let snakeContextWindow = try container.decodeIfPresent(Int.self, forKey: .modelContextWindowSnake)
        modelContextWindow = camelContextWindow ?? snakeContextWindow
        updatedAt = try container.decodeIfPresent(Double.self, forKey: .updatedAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(total, forKey: .total)
        try container.encodeIfPresent(last, forKey: .last)
        try container.encodeIfPresent(modelContextWindow, forKey: .modelContextWindow)
        try container.encodeIfPresent(updatedAt, forKey: .updatedAt)
    }
}

struct TokenUsage: Codable, Equatable {
    let inputTokens: Int?
    let cachedInputTokens: Int?
    let outputTokens: Int?
    let reasoningOutputTokens: Int?
    let totalTokens: Int?

    private enum CodingKeys: String, CodingKey {
        case inputTokens
        case cachedInputTokens
        case outputTokens
        case reasoningOutputTokens
        case totalTokens
        case inputTokensSnake = "input_tokens"
        case cachedInputTokensSnake = "cached_input_tokens"
        case outputTokensSnake = "output_tokens"
        case reasoningOutputTokensSnake = "reasoning_output_tokens"
        case totalTokensSnake = "total_tokens"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let camelInput = try container.decodeIfPresent(Int.self, forKey: .inputTokens)
        let snakeInput = try container.decodeIfPresent(Int.self, forKey: .inputTokensSnake)
        inputTokens = camelInput ?? snakeInput
        let camelCachedInput = try container.decodeIfPresent(Int.self, forKey: .cachedInputTokens)
        let snakeCachedInput = try container.decodeIfPresent(Int.self, forKey: .cachedInputTokensSnake)
        cachedInputTokens = camelCachedInput ?? snakeCachedInput
        let camelOutput = try container.decodeIfPresent(Int.self, forKey: .outputTokens)
        let snakeOutput = try container.decodeIfPresent(Int.self, forKey: .outputTokensSnake)
        outputTokens = camelOutput ?? snakeOutput
        let camelReasoningOutput = try container.decodeIfPresent(Int.self, forKey: .reasoningOutputTokens)
        let snakeReasoningOutput = try container.decodeIfPresent(Int.self, forKey: .reasoningOutputTokensSnake)
        reasoningOutputTokens = camelReasoningOutput ?? snakeReasoningOutput
        let camelTotal = try container.decodeIfPresent(Int.self, forKey: .totalTokens)
        let snakeTotal = try container.decodeIfPresent(Int.self, forKey: .totalTokensSnake)
        totalTokens = camelTotal ?? snakeTotal
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(inputTokens, forKey: .inputTokens)
        try container.encodeIfPresent(cachedInputTokens, forKey: .cachedInputTokens)
        try container.encodeIfPresent(outputTokens, forKey: .outputTokens)
        try container.encodeIfPresent(reasoningOutputTokens, forKey: .reasoningOutputTokens)
        try container.encodeIfPresent(totalTokens, forKey: .totalTokens)
    }
}

struct ThreadStatus: Codable, Equatable {
    let type: String?
    let activeFlags: [String]?
}

struct ThreadDetail: Codable, Equatable {
    var thread: CloudexThread
    var turns: [CloudexTurn]
    var hasMoreBefore: Bool? = nil
    var nextBefore: String? = nil
}

// A mobile refresh can omit exact prefixes of the last wire page. Only
// that page can restore them. Disk snapshots and expanded UI rows cannot.
struct MobileHistoryPage: Decodable {
    private enum CodingKeys: String, CodingKey { case syncToken, baseToken, retained }
    let syncToken: String?
    private let baseToken: String?
    private let retained: [String: Int]
    var detail: ThreadDetail

    init(from decoder: Decoder) throws {
        detail = try ThreadDetail(from: decoder)
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        syncToken = try keys.decodeIfPresent(String.self, forKey: .syncToken)
        baseToken = try keys.decodeIfPresent(String.self, forKey: .baseToken)
        retained = try keys.decodeIfPresent([String: Int].self, forKey: .retained) ?? [:]
    }

    func restoring(from base: Self?) -> Self? {
        guard !retained.isEmpty else { return self }
        guard let base, let baseToken, base.syncToken == baseToken,
              base.detail.thread.id == detail.thread.id else { return nil }
        var page = self
        for (id, count) in retained {
            guard count > 0, let index = page.detail.turns.firstIndex(where: { $0.id == id }),
                  let old = base.detail.turns.first(where: { $0.id == id })?.items,
                  count <= old.count, let suffix = page.detail.turns[index].items else { return nil }
            page.detail.turns[index].items = count == old.count && suffix.isEmpty ? old : Array(old.prefix(count)) + suffix
        }
        return page
    }
}

struct MessageIndexResponse: Codable {
    let data: [MessageIndexItem]
    var query: String? = nil
}

struct MessageIndexItem: Codable, Identifiable, Equatable {
    let id: String
    let turnId: String
    let role: String
    let text: String
    let createdAt: Double?
}

struct ConversationSearchResponse: Codable {
    let data: [ConversationSearchMatch]
}

struct ConversationSearchMatch: Codable, Identifiable, Equatable {
    let id: String
    let threadId: String
    let messageId: String
    let turnId: String
    let role: String
    let text: String
    let snippet: String
    let createdAt: Double?
    var rowID: [String] { [threadId, turnId, messageId] }
}

struct PendingMessageJump: Equatable {
    let id = UUID()
    let threadID: String
    let messageID: String? // A nil ID targets the first unread turn, not a specific indexed item.
    let turnID: String
    let query: String
}

struct ThreadNavigationRequest: Equatable {
    let id = UUID()
    let threadID: String
    var showLatest = false
}

struct CloudexTurn: Codable, Equatable {
    let id: String
    var items: [TurnItem]?
    let status: String?
    let error: TurnErrorPayload?
    let startedAt: Double?
    let completedAt: Double?
    let durationMs: Double?
    let compressed: Bool?
    let itemsView: String?
    var processItemCount: Int? = nil
    var detailsLoaded: Bool? = nil
    var processRevision: String? = nil

    var failureDescription: String? { Self.failureDescription(for: status) }

    static func failureDescription(for status: String?) -> String? {
        switch status {
        case "failed": return cloudexLocalized("任务失败")
        case "interrupted", "aborted": return cloudexLocalized("任务已中断")
        case "cancelled", "canceled": return cloudexLocalized("任务已取消")
        default: return nil
        }
    }

    var finalAnswerIndex: Int? {
        guard let items else { return nil }
        if let index = items.lastIndex(where: { $0.type == "agentMessage" && $0.phase == "final_answer" }) {
            return index
        }
        // Older completed rollouts may not label their final answer.
        let stopped = failureDescription != nil
        return items.lastIndex { $0.type == "agentMessage" && (!stopped || $0.phase != "commentary") }
    }

    var directoryMessages: [MessageIndexItem] {
        let last = finalAnswerIndex
        return (items ?? []).enumerated().compactMap { position, item in
            guard item.type == "userMessage" || position == last else { return nil }
            let text = item.renderedText
            guard !text.isEmpty else { return nil }
            return MessageIndexItem(id: item.id ?? "\(id)-\(item.type)-\(position)", turnId: id,
                role: item.type == "userMessage" ? "user" : "assistant", text: text,
                createdAt: item.createdAt ?? startedAt)
        }
    }

    var processDetailsAreLoaded: Bool {
        if let detailsLoaded { return detailsLoaded }
        switch itemsView?.lowercased() {
        case "full": return true
        case "compact": return false
        default: return (processItemCount ?? 0) == 0
        }
    }
}

struct TurnDetailResponse: Codable {
    let turn: CloudexTurn
}

struct TurnItem: Codable, Equatable {
    var attachments: [MessageAttachment]? = nil
    var summary: [String]? = nil
    var clientId: String? = nil
    let type: String
    let id: String?
    let text: String?
    let content: [TurnContent]?
    let command: String?
    let activity: String?
    let status: String?
    let exitCode: Int?
    let duration: String?
    let phase: String?
    let createdAt: Double?
    let compressed: Bool?
    let diff: [EditDiffPayload]?

    // Older app-server snapshots gave images their tool ID, while SSE
    // and local rollouts used the corresponding suffixed ID.
    func matchesArtifact(_ liveID: String) -> Bool {
        guard type == "imageArtifact", let id, attachments?.isEmpty == false else { return false }
        return liveID == id || liveID == id + "-images"
    }

    private enum CodingKeys: String, CodingKey {
        case attachments, summary, clientId, type, id, text, content, command, activity, status
        case exitCode, duration, phase, createdAt, compressed, diff
    }

    var renderedText: String {
        if type == "reasoning", let summary, !summary.isEmpty { return summary.joined(separator: "\n\n") }
        if type == "userMessage" {
            return (content ?? []).compactMap { $0.text ?? $0.value }.joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let textValue = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !textValue.isEmpty { return textValue }
        return (content ?? []).compactMap { $0.text ?? $0.value }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isCompressed: Bool {
        if compressed == true { return true }
        let normalized = type.lowercased()
        return normalized.contains("compressed") || normalized.contains("compaction") || normalized.contains("compact")
    }
}

extension TurnItem {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let rawType = try values.decode(String.self, forKey: .type)
        clientId = try? values.decode(String.self, forKey: .clientId)
        // Native plans share the existing answer, reconciliation and cache path.
        type = rawType == "plan" ? "agentMessage" : rawType
        phase = (try? values.decode(String.self, forKey: .phase)) ?? (rawType == "plan" ? "final_answer" : nil)
        id = try? values.decode(String.self, forKey: .id)
        text = try? values.decode(String.self, forKey: .text)
        content = try? values.decode([TurnContent].self, forKey: .content)
        summary = try? values.decode([String].self, forKey: .summary)
        attachments = try? values.decode([MessageAttachment].self, forKey: .attachments)
        command = try? values.decode(String.self, forKey: .command)
        activity = try? values.decode(String.self, forKey: .activity)
        status = try? values.decode(String.self, forKey: .status)
        exitCode = try? values.decode(Int.self, forKey: .exitCode)
        duration = try? values.decode(String.self, forKey: .duration)
        createdAt = try? values.decode(Double.self, forKey: .createdAt)
        compressed = try? values.decode(Bool.self, forKey: .compressed)
        diff = try? values.decode([EditDiffPayload].self, forKey: .diff)
    }
}

struct EditDiffPayload: Codable, Equatable, Sendable {
    let name: String
    let additions: Int?
    let deletions: Int?
    let lines: [EditDiffLinePayload]?
}

struct EditDiffLinePayload: Codable, Equatable, Identifiable, Sendable {
    let kind: String
    let text: String
    let lineNumber: Int?

    var id: String { "\(kind)-\(lineNumber ?? -1)-\(text)" }
}

struct TurnContent: Codable, Equatable {
    let type: String?
    let text: String?
    let value: String?
    let path: String?
    let name: String?
    let filename: String?
    let mimeType: String?
    let url: String?
    var hasUnsupportedInput: Bool = false

    private enum CodingKeys: String, CodingKey {
        case type, text, value, path, name, filename, mimeType, url, hasUnsupportedInput
        case textElements = "text_elements"
    }

    var canResend: Bool {
        guard !hasUnsupportedInput else { return false }
        switch type?.lowercased() ?? "text" {
        case "text", "input_text": return true
        case "image", "input_image", "localimage", "file", "input_file", "document":
            return !(path ?? url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: return false
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(type, forKey: .type)
        try values.encodeIfPresent(text, forKey: .text)
        try values.encodeIfPresent(value, forKey: .value)
        try values.encodeIfPresent(path, forKey: .path)
        try values.encodeIfPresent(name, forKey: .name)
        try values.encodeIfPresent(filename, forKey: .filename)
        try values.encodeIfPresent(mimeType, forKey: .mimeType)
        try values.encodeIfPresent(url, forKey: .url)
        if hasUnsupportedInput { try values.encode(true, forKey: .hasUnsupportedInput) }
    }
}

extension TurnContent {
    init(from decoder: Decoder) throws {
        if let text = try? decoder.singleValueContainer().decode(String.self) {
            self.init(type: "text", text: text, value: nil, path: nil, name: nil, filename: nil, mimeType: nil, url: nil)
            return
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(type: try? values.decode(String.self, forKey: .type),
                  text: try? values.decode(String.self, forKey: .text),
                  value: try? values.decode(String.self, forKey: .value),
                  path: try? values.decode(String.self, forKey: .path),
                  name: try? values.decode(String.self, forKey: .name),
                  filename: try? values.decode(String.self, forKey: .filename),
                  mimeType: try? values.decode(String.self, forKey: .mimeType),
                  url: try? values.decode(String.self, forKey: .url))
        hasUnsupportedInput = (try? values.decode(Bool.self, forKey: .hasUnsupportedInput)) == true
            || !((try? values.decode([EmptyResponse].self, forKey: .textElements)) ?? []).isEmpty
    }
}

struct TurnErrorPayload: Codable, Equatable {
    let message: String
    let code: String?

    private enum CodingKeys: String, CodingKey {
        case message
        case codexErrorInfo
        case codexErrorInfoSnake = "codex_error_info"
        case code
        case type
    }

    init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer(),
           let value = try? container.decode(String.self) {
            message = value
            code = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        message = (try? container.decode(String.self, forKey: .message)) ?? cloudexLocalized("任务执行失败")
        code = (try? container.decode(String.self, forKey: .codexErrorInfo))
            ?? (try? container.decode(String.self, forKey: .codexErrorInfoSnake))
            ?? (try? container.decode(String.self, forKey: .code))
            ?? (try? container.decode(String.self, forKey: .type))
    }

    var displayText: String {
        [message, code.map { cloudexLocalized("错误代码：%@", $0) }].compactMap { $0 }.joined(separator: "\n")
    }

    private enum EncodingKeys: String, CodingKey {
        case message
        case codexErrorInfo = "codexErrorInfo"
        case codexErrorInfoSnake = "codex_error_info"
        case code
        case type
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: EncodingKeys.self)
        try container.encode(message, forKey: .message)
        try container.encodeIfPresent(code, forKey: .codexErrorInfo)
    }
}

struct ModelsResponse: Codable {
    let data: [CodexModel]
}

struct ModelServiceTier: Codable, Equatable, Identifiable {
    let id: String
    let name: String?
    let description: String?

    var title: String {
        if id == "priority" { return cloudexLocalized("优先加速") }
        if let name, !name.isEmpty { return name }
        return id
    }
}

struct CodexModel: Codable, Equatable {
    let rawID: String?
    let model: String?
    let displayName: String?
    let hidden: Bool?
    let isDefault: Bool?
    let supportedReasoningEfforts: [ReasoningEffortOption]?
    let defaultReasoningEffort: String?
    let serviceTiers: [ModelServiceTier]
    let provider: String?

    private enum CodingKeys: String, CodingKey {
        case rawID = "id"
        case model
        case displayName
        case hidden
        case isDefault
        case supportedReasoningEfforts
        case supportedReasoningLevels
        case supportedReasoningLevelsSnake = "supported_reasoning_levels"
        case defaultReasoningEffort
        case defaultReasoningLevel
        case defaultReasoningLevelSnake = "default_reasoning_level"
        case serviceTiers
        case provider
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rawID = try container.decodeIfPresent(String.self, forKey: .rawID)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        hidden = try container.decodeIfPresent(Bool.self, forKey: .hidden)
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault)
        let nativeEfforts = try container.decodeIfPresent([ReasoningEffortOption].self, forKey: .supportedReasoningEfforts)
        let camelLevels = try container.decodeIfPresent([ReasoningEffortOption].self, forKey: .supportedReasoningLevels)
        let snakeLevels = try container.decodeIfPresent([ReasoningEffortOption].self, forKey: .supportedReasoningLevelsSnake)
        var efforts = Set<String>()
        supportedReasoningEfforts = (nativeEfforts ?? camelLevels ?? snakeLevels)?.filter {
            !$0.id.isEmpty && efforts.insert($0.id).inserted
        }
        let nativeDefault = try container.decodeIfPresent(String.self, forKey: .defaultReasoningEffort)
        let camelDefault = try container.decodeIfPresent(String.self, forKey: .defaultReasoningLevel)
        let snakeDefault = try container.decodeIfPresent(String.self, forKey: .defaultReasoningLevelSnake)
        defaultReasoningEffort = nativeDefault ?? camelDefault ?? snakeDefault
        var tiers: Set<String> = ["", "default"]
        serviceTiers = try container.decodeIfPresent([ModelServiceTier].self, forKey: .serviceTiers)?.filter {
            tiers.insert($0.id).inserted
        } ?? []
        provider = try container.decodeIfPresent(String.self, forKey: .provider)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(rawID, forKey: .rawID)
        try container.encodeIfPresent(model, forKey: .model)
        try container.encodeIfPresent(displayName, forKey: .displayName)
        try container.encodeIfPresent(hidden, forKey: .hidden)
        try container.encodeIfPresent(isDefault, forKey: .isDefault)
        try container.encodeIfPresent(supportedReasoningEfforts, forKey: .supportedReasoningEfforts)
        try container.encodeIfPresent(defaultReasoningEffort, forKey: .defaultReasoningEffort)
        try container.encode(serviceTiers, forKey: .serviceTiers)
        try container.encodeIfPresent(provider, forKey: .provider)
    }

    var identifier: String { rawID ?? model ?? displayName ?? "unknown" }
    var title: String { displayName ?? model ?? rawID ?? cloudexLocalized("未知模型") }
    var agentProvider: AgentProvider { AgentProvider(rawValue: provider ?? "") ?? .codex }
}

struct ReasoningEffortOption: Codable, Equatable, Identifiable {
    let reasoningEffort: String
    let description: String?

    private enum CodingKeys: String, CodingKey {
        case reasoningEffort
        case effort
        case reasoningLevel = "reasoning_level"
        case level
        case description
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let value = try? single.decode(String.self) {
            reasoningEffort = value
            description = nil
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let native = try container.decodeIfPresent(String.self, forKey: .reasoningEffort)
        let effort = try container.decodeIfPresent(String.self, forKey: .effort)
        let snakeLevel = try container.decodeIfPresent(String.self, forKey: .reasoningLevel)
        let level = try container.decodeIfPresent(String.self, forKey: .level)
        guard let reasoningEffort = native ?? effort ?? snakeLevel ?? level else {
            throw DecodingError.dataCorruptedError(forKey: .reasoningEffort, in: container,
                                                   debugDescription: "Missing reasoning effort")
        }
        self.reasoningEffort = reasoningEffort
        description = try container.decodeIfPresent(String.self, forKey: .description)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(reasoningEffort, forKey: .reasoningEffort)
        try container.encodeIfPresent(description, forKey: .description)
    }

    var id: String { reasoningEffort }

    var title: String {
        switch reasoningEffort {
        case "none": return cloudexLocalized("无")
        case "minimal": return cloudexLocalized("极低")
        case "auto": return cloudexLocalized("自动")
        case "low": return cloudexLocalized("低")
        case "medium": return cloudexLocalized("中")
        case "high": return cloudexLocalized("高")
        case "xhigh": return cloudexLocalized("超高")
        case "max": return cloudexLocalized("最大")
        case "ultra": return cloudexLocalized("极限")
        case "persistent": return cloudexLocalized("持续")
        default: return reasoningEffort
        }
    }
}

struct CreateThreadResponse: Codable {
    let thread: CloudexThread
    let turn: SubmittedTurn?
    var sendError: String? = nil
    var sendUnconfirmed: Bool? = nil
}

struct SendMessageResponse: Decodable {
    let turn: SubmittedTurn

    init(from decoder: Decoder) throws {
        struct Receipt: Decodable { let turn: SubmittedTurn }
        turn = try Receipt(from: decoder).turn
        guard turn.id?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw APIClientError.invalidResponse
        }
    }
}

struct SteerResponse: Decodable {
    let turnId: String
}

struct SubmittedTurn: Codable {
    let id: String?
}

struct ForkThreadResponse: Codable {
    let thread: CloudexThread
    var turn: SubmittedTurn? = nil
    var sendError: String? = nil
    var sendUnconfirmed: Bool? = nil
}

struct SentMessageEditContext: Identifiable {
    let id = UUID()
    let sourceThreadID: String
    let turnID: String
    let connectionGeneration: Int
    let openGeneration: Int
    let client: APIClient
    let projectCWD: String?
    let message: ChatMessage
}

enum SentMessageEditResult {
    case sent
    case failed(message: String, fork: CloudexThread?, unconfirmed: Bool)
}

struct EmptyResponse: Codable {}

struct DecisionResponse: Codable {
    let ok: Bool
}

struct RemoteFilesResponse: Codable {
    let path: String
    let entries: [RemoteFileEntry]
}

struct ProjectReviewResponse: Codable {
    let path: String
    let base: String
    let files: [ProjectReviewFile]
    let generatedAt: Double
}

struct ProjectReviewFile: Codable, Identifiable, Equatable {
    let path: String
    let status: String
    let additions: Int
    let deletions: Int
    let binary: Bool
    let oldLineCount: Int?
    let newLineCount: Int?
    let newContentSHA256: String?
    let lines: [ProjectReviewLine]

    var id: String { path }

    var displayName: String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }
}

struct ProjectReviewLine: Codable, Equatable, Identifiable {
    let kind: String
    let text: String
    let lineNumber: Int

    var id: String { "\(kind)-\(lineNumber)-\(text)" }
}

extension ProjectReviewResponse {
    var displayableFiles: [ProjectReviewFile] {
        files.filter { !$0.binary }
    }
}

struct RemoteFileEntry: Codable, Identifiable, Hashable {
    let name: String
    let path: String
    let type: String
    let size: Double?
    let modifiedAt: String?
    let selectable: Bool?

    var id: String { path }
    var isDirectory: Bool { type == "directory" }
    var isImage: Bool {
        ["jpg", "jpeg", "png", "gif", "heic", "heif", "webp"].contains(
            (path as NSString).pathExtension.lowercased()
        )
    }
}

struct MessageAttachment: Identifiable, Equatable, Codable {
    enum Kind: String, Equatable, Codable {
        case image
        case file

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: value) ?? .file
        }
    }

    let name: String
    let path: String?
    let kind: Kind

    var id: String {
        // Inline images can have identical names. Keep their data out of UI identifiers.
        if let path, path.hasPrefix("data:") { return "inline:\(path.hashValue)" }
        return "\(kind.rawValue):\(path ?? name)"
    }
    var systemImage: String { kind == .image ? "photo" : "doc" }
}

struct ChatDetailPreferences: Codable, Equatable {
    var process = true
    var thinking = false
    var tools = false
    var progress = false
    var statistics = false

    static let storageKey = "cloudex.chatDetailPreferences"
    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: storageKey),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    // Opening activity is an explicit request. Keep the main timeline and optional summaries unchanged.
    var inspectingActivity: Self {
        guard process else { return self }
        var details = self
        details.tools = true
        details.progress = true
        return details
    }

    func includes(_ message: ChatMessage) -> Bool {
        // Artifacts and failures remain accessible even in the quietest display.
        if !message.attachments.isEmpty || mustKeep(message) { return true }
        switch message.role {
        case .execution: return message.executionKind == "thinking" ? thinking : tools
        case .assistant: return message.phase != "commentary" || progress
        case .taskSummary: return statistics
        default: return true
        }
    }

    func mustKeep(_ message: ChatMessage) -> Bool {
        // Conservatively retain link-bearing commentary, including unloaded Markdown.
        message.role == .error || message.executionKind == "approval"
            || ["failed", "declined"].contains(message.executionStatus ?? "")
            || (message.executionExitCode ?? 0) != 0
            || (message.role == .assistant && (message.text.contains("](") || message.text.contains("]:")))
    }

    func visibleMessages(_ messages: [ChatMessage]) -> [ChatMessage] {
        if process { return messages.filter(includes) }
        let visible = messages.flatMap { message -> [ChatMessage] in
            guard message.role == .processSummary else {
                return includes(message) ? [message] : []
            }
            // Keep the original row identity for artifacts; never change cached history.
            var rows: [ChatMessage] = []
            if !message.attachments.isEmpty {
                rows.append(ChatMessage(id: message.id, role: .assistant, text: "",
                    sourceTurnID: message.sourceTurnID, attachments: message.attachments))
            }
            rows += (message.processItems ?? []).filter { mustKeep($0) }
            return rows
        }
        // Flattening can bring identical item IDs from different turns into one section.
        return ChatMessage.uniquelyIdentified(visible)
    }
}

enum ChatExecutionState {
    case running, completed, failed, declined, interrupted, unknown
}

struct ChatMessage: Identifiable, Equatable, Codable, Sendable {
    enum Role: String, Codable {
        case user
        case assistant
        case error
        case system
        case execution
        case processSummary
        case compressed
        case taskSummary
    }

    var id: String
    // A repeated wire ID only needs a unique suffix in the rendered list.
    var originalItemID: String? = nil
    var itemID: String { originalItemID ?? id }
    let role: Role
    let text: String
    var executionStatus: String? = nil
    var executionDuration: String? = nil
    var executionExitCode: Int? = nil
    var executionKind: String? = nil
    var executionCommand: String? = nil
    var editDiff: [EditDiffPayload]? = nil
    var processItems: [ChatMessage]? = nil
    var createdAt: Double? = nil
    var isCompressed: Bool = false
    var threadID: String? = nil
    var sourceTurnID: String? = nil
    var phase: String? = nil
    var processItemCount: Int? = nil
    var processDetailsLoaded: Bool = true
    // Presentation only, never restored from disk.
    var processExpanded = false
    var sharesTurnWithAnotherInput = false
    var attachments: [MessageAttachment] = []
    var isImageArtifact: Bool? = nil // Older cached live rows did not record their item type.
    var markdown: PreparedMarkdown? = nil

    var isLiveArtifact: Bool { isImageArtifact ?? (role == .assistant && !attachments.isEmpty) }

    var executionState: ChatExecutionState {
        if executionStatus == "declined" { return .declined }
        if let executionExitCode, executionExitCode != 0 { return .failed }
        switch executionStatus {
        case "inProgress", "in_progress", "running": return .running
        case "completed", "success", "succeeded": return .completed
        case "failed", "error": return .failed
        case "cancelled", "canceled", "interrupted", "aborted": return .interrupted
        default: return executionExitCode == 0 ? .completed : .unknown
        }
    }

    static func uniquelyIdentified(_ rows: [Self]) -> [Self] {
        // Keep both rows if an older host reuses an item ID across turns.
        var result = rows
        var ids = Set<String>(minimumCapacity: rows.count)
        for (index, message) in rows.enumerated() where !ids.insert(message.id).inserted {
            var suffix = index
            while !ids.insert("\(message.id)-duplicate-\(suffix)").inserted { suffix += 1 }
            result[index].originalItemID = message.itemID
            result[index].id = "\(message.id)-duplicate-\(suffix)"
        }
        return result
    }

    // Persist content, never the in-memory Markdown rendering cache.
    private enum CodingKeys: String, CodingKey {
        case id, role, text, executionStatus, executionDuration, executionExitCode, executionKind, executionCommand
        case editDiff, processItems, createdAt, isCompressed, threadID, sourceTurnID
        case phase, processItemCount, processDetailsLoaded, attachments, isImageArtifact
    }
}

struct SSEEvent {
    let id: String?
    let name: String
    let data: Data
}

enum DateFormatting {
    private static let monthDay: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter
    }()

    static func compact(from timestamp: Double?) -> String {
        guard let timestamp, timestamp > 0 else { return "" }
        let date = Date(timeIntervalSince1970: timestamp)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return messageFormatter.string(from: date) }
        if calendar.isDate(date, equalTo: Date(), toGranularity: .year) { return monthDay.string(from: date) }
        return date.formatted(date: .numeric, time: .omitted)
    }

    static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    static let messageFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    static func string(from timestamp: Double?) -> String {
        guard let timestamp, timestamp > 0 else { return "" }
        return formatter.string(from: Date(timeIntervalSince1970: timestamp))
    }

    static func messageTime(from timestamp: Double?) -> String {
        guard let timestamp, timestamp > 0 else { return "" }
        return messageFormatter.string(from: Date(timeIntervalSince1970: timestamp))
    }

    static func duration(fromMilliseconds milliseconds: Double?) -> String {
        guard let milliseconds, milliseconds >= 0 else { return "" }
        return duration(fromSeconds: milliseconds / 1000)
    }

    static func duration(fromSeconds seconds: Double?) -> String {
        guard let seconds, seconds >= 0 else { return "" }
        let rounded = Int(seconds.rounded())
        if rounded < 60 { return cloudexLocalized("%lld秒", Int64(rounded)) }
        let minutes = rounded / 60
        let remainingSeconds = rounded % 60
        if minutes < 60 {
            return remainingSeconds == 0
                ? cloudexLocalized("%lld分", Int64(minutes))
                : cloudexLocalized("%lld分%lld秒", Int64(minutes), Int64(remainingSeconds))
        }
        let hours = minutes / 60
        let remainingMinutes = minutes % 60
        if remainingMinutes == 0 { return cloudexLocalized("%lld小时", Int64(hours)) }
        return cloudexLocalized("%lld小时%lld分", Int64(hours), Int64(remainingMinutes))
    }

    static func wholeSecondDuration(from value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let compact = trimmed
            .lowercased()
            .replacingOccurrences(of: " ", with: "")

        if let seconds = Double(compact) {
            return duration(fromSeconds: seconds).nilIfEmpty
        }
        if compact.hasSuffix("ms"),
           let milliseconds = Double(compact.dropLast(2)) {
            return duration(fromMilliseconds: milliseconds).nilIfEmpty
        }
        if compact.hasSuffix("s"),
           let seconds = Double(compact.dropLast()) {
            return duration(fromSeconds: seconds).nilIfEmpty
        }
        return trimmed
    }
}

extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

extension CloudexThread {
    var isCodexMain: Bool {
        (provider == nil || provider == AgentProvider.codex.rawValue) && !isSubagent && canAcceptDirectInput != false
    }

    var resumeCommand: String? {
        guard isCodexMain, let session = UUID(uuidString: id) else { return nil }
        return "codex resume " + session.uuidString.lowercased()
    }

    var isRestorable: Bool {
        if isCodexMain { return archiveScope == "cloudex" || archiveScope == "codex" }
        return (provider == AgentProvider.claude.rawValue || provider == AgentProvider.qwen.rawValue)
            && archiveScope == "cloudex" && canArchive
    }

    var canArchive: Bool {
        !isSubagent && canAcceptDirectInput != false && !hasUnfinishedWork
    }

    private var hasUnfinishedWork: Bool {
        isActive || awaitingAction || ["active", "waiting", "pending"].contains(agentActivity)
            || subagents?.contains(where: \.hasUnfinishedWork) == true
    }

    static func validName(_ name: String) -> Bool {
        (1...200).contains(name.unicodeScalars.count) && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && name.unicodeScalars.contains { !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint }
            && !name.unicodeScalars.contains { scalar in
                scalar.properties.generalCategory == .control || CharacterSet.newlines.contains(scalar)
                    || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
            }
    }
}
