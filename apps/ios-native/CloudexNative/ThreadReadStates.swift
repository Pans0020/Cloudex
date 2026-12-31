import Combine
import Foundation

struct ThreadReadState: Decodable, Equatable, Sendable {
    struct Position: Decodable, Equatable, Sendable {
        enum Kind: String, Decodable, Sendable { case threadStart, turn }
        let type: Kind
        let turnId: String?
    }
    let revision: String
    let firstUnread: Position?

    var isUnread: Bool { firstUnread != nil }
    var firstTurnID: String? { firstUnread?.type == .turn ? firstUnread?.turnId : nil }
    var valid: Bool {
        guard !revision.isEmpty, revision.utf8.count <= 8192 else { return false }
        if firstUnread?.type == .turn { return firstTurnID?.isEmpty == false }
        return firstUnread?.turnId == nil
    }
}

// Keep account-scoped markers in memory and outside conversation snapshots.
// Only the visible directory subscribes. A stale notification never supplies
// a revision to use for a write.
@MainActor
final class DirectoryReadStates: ObservableObject {
    @Published private(set) var available = false
    @Published private(set) var rows: [String: ThreadReadState] = [:]
    @Published private(set) var saving = Set<String>()
    @Published private(set) var isStale = false
    @Published private(set) var awaitingSnapshot = false
    @Published var notice: String?

    private(set) var menuGeneration = 0
    private var account = 0
    private var writes = 0
    private var version = 0
    private var retryAfter = ContinuousClock.now
    private var reader: AsyncStream<Void>.Continuation?
    private var observer: UUID?

    var monitoring: Bool { reader != nil }

    func setAvailable(_ enabled: Bool) {
        guard enabled != available else { return }
        available = enabled
        invalidate(reset: true)
    }

    func invalidate(reset: Bool = false, immediate: Bool = false) {
        if reset {
            clearAccount()
            if awaitingSnapshot != available { awaitingSnapshot = available }
        }
        if reset || immediate { retryAfter = .now }
        version += 1
        reader?.yield(())
    }

    private func clearAccount() {
        account += 1
        menuGeneration += 1
        if !rows.isEmpty { rows = [:] }
        if !saving.isEmpty { saving.removeAll() }
        if notice != nil { notice = nil }
        if isStale { isStale = false }
    }

    private func setStale(_ value: Bool) {
        guard isStale != value else { return }
        menuGeneration += 1
        isStale = value
    }

    private func accessRevoked(_ error: Error) -> Bool {
        guard case let APIClientError.server(status, _) = error else { return false }
        return [401, 403, 404, 501].contains(status)
    }

    func monitor(_ model: AppViewModel, generation: Int) async {
        guard available, generation == model.directoryGeneration else { return }
        let id = UUID()
        let (changes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        reader?.finish()
        reader = wake
        observer = id
        func current() -> Bool {
            !Task.isCancelled && observer == id && generation == model.directoryGeneration && available
        }
        var refresh: Task<Void, Never>?
        defer {
            refresh?.cancel()
            wake.finish()
            if observer == id { observer = nil; reader = nil }
        }
        wake.yield(())
        var lastRequest: Int?
        var retryDelay = 1
        for await _ in changes {
            guard current() else { return }
            if lastRequest == version || (lastRequest != nil && ContinuousClock.now < retryAfter) { continue }
            refresh?.cancel()
            // Coalesce a completion, its directory update and the receipt event.
            try? await Task.sleep(for: .milliseconds(100))
            guard current() else { return }
            lastRequest = version
            // Soft notifications queue one follow-up. Only an account change
            // or a completed write can invalidate a slow successful response.
            let session = account, committed = writes
            var delay = 15
            do {
                let snapshot = try await model.fetchReadStates(generation: generation)
                guard current() else { return }
                guard session == account, committed == writes else { continue }
                if rows != snapshot { rows = snapshot }
                setStale(false)
                retryAfter = .now
            } catch {
                guard current() else { return }
                guard session == account, committed == writes else { continue }
                if accessRevoked(error) {
                    clearAccount()
                } else {
                    if !isStale { retryDelay = 1 }
                    setStale(true)
                    delay = retryDelay
                    retryDelay = min(15, retryDelay * 2)
                }
                retryAfter = ContinuousClock.now.advanced(by: .seconds(delay))
            }
            // Keep the filter on a transient failure. A successful empty
            // snapshot or revoked access can retire it.
            if awaitingSnapshot && !isStale { awaitingSnapshot = false }
            // Other app-server processes share durable state but not notifications.
            // Start the fallback clock after completion, never during a request.
            refresh = Task { [weak self, delay] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard self?.observer == id else { return }
                self?.invalidate()
            }
        }
    }

    func toggle(_ thread: CloudexThread, observed: ThreadReadState, on model: AppViewModel,
                generation: Int, menuGeneration: Int) async {
        let id = thread.id
        guard available, !isStale, self.menuGeneration == menuGeneration, generation == model.directoryGeneration,
              !saving.contains(id), thread.isCodexMain else { return }
        let changed = cloudexLocalized("对话有新变化。请核对最新的未读标记，再决定是否更改。")
        guard rows[id] == observed else { notice = changed; invalidate(); return }
        let session = account
        saving.insert(id)
        defer {
            if session == account {
                writes += 1
                saving.remove(id)
                invalidate(immediate: true)
            }
        }
        do {
            let result = try await model.markReadState(thread, observed: observed, generation: generation)
            guard account == session, generation == model.directoryGeneration else { return }
            // A newer notification may already have reconciled another change.
            if rows[id] == observed { rows[id] = result }
        } catch {
            guard account == session, generation == model.directoryGeneration, !(error is CancellationError) else { return }
            if accessRevoked(error) {
                invalidate(reset: true)
            } else if case APIClientError.server(status: 409, message: _) = error {
                setStale(true)
                notice = changed
            } else {
                setStale(true)
                notice = cloudexLocalized("未能确认更改。请刷新列表核对未读标记。")
            }
        }
    }
}
