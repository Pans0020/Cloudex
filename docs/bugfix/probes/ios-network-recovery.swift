import Foundation

// Standalone transport check: no simulator, app install, server or credentials.
// swiftc -DDEBUG -parse-as-library apps/ios-native/CloudexNative/APIClient.swift apps/ios-native/CloudexNative/SSEClient.swift docs/bugfix/probes/ios-network-recovery.swift -o /tmp/cloudex-network-check
struct SSEEvent { let id: String?; let name: String; let data: Data }
struct RemoteFileEntry: Decodable { let name: String }
struct EmptyResponse: Decodable {}
func cloudexLocalized(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: key, arguments: arguments)
}
private struct ValueResponse: Decodable { let value: String }

private final class ProbeState: @unchecked Sendable {
    let lock = NSLock()
    var requests: [URLRequest] = []
    var cancellations = 0
    func record(_ request: URLRequest) -> Int {
        lock.withLock {
            requests.append(request)
            return requests.filter { $0.url?.host == request.url?.host }.count
        }
    }
}

private final class ProbeProtocol: URLProtocol, @unchecked Sendable {
    static let state = ProbeState()
    private var delivery: DispatchWorkItem?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".invalid") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let attempt = Self.state.record(request)
        let stream = request.value(forHTTPHeaderField: "Accept") == "text/event-stream"
        let paused = request.url?.path == "/archive"
        let upload = request.url?.path == "/api/uploads/image"
        let fail = request.url?.host == "fail.invalid" || paused
        let work = DispatchWorkItem { [self] in
            let response = HTTPURLResponse(url: request.url!, statusCode: fail ? 503 : (upload ? 201 : 200),
                httpVersion: "HTTP/1.1", headerFields: ["Content-Type": stream ? "text/event-stream" : "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let body = paused ? #"{"error":"Unknown archive outcome","queuePaused":true,"sendUnconfirmed":true}"#
                : upload ? #"{"name":"sample.jpg"}"#
                : stream ? "id: epoch:\(attempt + 6)\nevent: notification\ndata: \(attempt)\n\n"
                : #"{"value":""# + (request.url?.host == "fast.invalid" ? "fast" : "slow") + #""}"#
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            if !stream || attempt == 1 { client?.urlProtocolDidFinishLoading(self) }
        }
        delivery = work
        DispatchQueue.global().asyncAfter(deadline: .now() + (request.url?.host == "slow.invalid" ? 2 : 0.01), execute: work)
    }
    override func stopLoading() {
        delivery?.cancel()
        Self.state.lock.withLock { Self.state.cancellations += 1 }
    }
}

@main
private struct NetworkRecoveryCheck {
    private static func checkDirectoryScope() async throws {
        let header = "X-Cloudex-Directory-Scope"
        let scope = UUID(uuidString: "AA795975-7F74-4708-9D46-6161314DD93B")!
        let server = "https://scoped.invalid"
        let legacy = APIClient(serverURL: server, token: "", profileID: "one")
        let scoped = APIClient(serverURL: server, token: "probe", profileID: "one", directoryScope: scope)
        let alternate = APIClient(serverURL: "https://other.invalid", token: "", profileID: "one", directoryScope: scope)
        let changed = APIClient(serverURL: server, token: "probe", profileID: "one", directoryScope: UUID())
        let otherProfile = APIClient(serverURL: server, token: "probe", profileID: "two", directoryScope: scope)
        precondition(legacy.cacheScope == "profile:one" && scoped.cacheScope == alternate.cacheScope)
        precondition(scoped.profileScope == legacy.cacheScope && scoped.profileScope == changed.profileScope)
        precondition(Set([legacy, scoped, changed, otherProfile].map(\.cacheScope)).count == 4,
                     "Different directories or profiles shared cached files")

        let previous = ProbeProtocol.state.lock.withLock { ProbeProtocol.state.requests }
        precondition(previous.allSatisfy { $0.value(forHTTPHeaderField: header) == nil },
                     "An unscoped request sent a directory header")
        let (route, _): (APIClient, ValueResponse) = try await APIClient.getFirstAvailable(
            "/api/threads", servers: ["https://fail.invalid", server], token: "probe", directoryScope: scope)
        let _: ValueResponse = try await route.post("/api/threads/one/rename")
        _ = try await scoped.download("/api/file", queryItems: [.init(name: "path", value: "/sample.jpg")])
        _ = try await scoped.uploadImage(Data([1]))
        let _: ValueResponse = try await scoped.get("/api/projects", queryItems: [.init(name: "view", value: "mobile")])
        let _: ValueResponse = try await scoped.get("/api/health")
        let requests = ProbeProtocol.state.lock.withLock { ProbeProtocol.state.requests.dropFirst(previous.count) }
        precondition(requests.map { $0.url?.path } == [
            "/api/threads", "/api/threads", "/api/threads/one/rename", "/api/file", "/api/uploads/image",
            "/api/projects", "/api/health",
        ])
        precondition(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer probe" })
        precondition(requests.dropLast(2).allSatisfy { $0.value(forHTTPHeaderField: header) == scope.uuidString.lowercased() },
                     "A route, write or file transfer omitted the directory precondition")
        precondition(requests.suffix(2).allSatisfy { $0.value(forHTTPHeaderField: header) == nil },
                     "Discovery was constrained to a stale directory")
        precondition(requests.map(\.timeoutInterval) == [15, 15, 45, 30, 30, 15, 15])

        let discovered = APIClient(serverURL: server, token: "probe", profileID: "one").scoped(to: scope)
        precondition(discovered.cacheScope == scoped.cacheScope && discovered.scoped(to: nil).cacheScope == legacy.cacheScope)
        let _: ValueResponse = try await discovered.get("/api/approvals", timeout: 3)
        let _: ValueResponse = try await discovered.get("/api/inputs", timeout: 3)
        let prompts = ProbeProtocol.state.lock.withLock { ProbeProtocol.state.requests.suffix(2) }
        precondition(prompts.map { $0.url?.path } == ["/api/approvals", "/api/inputs"])
        precondition(prompts.allSatisfy { $0.value(forHTTPHeaderField: header) == scope.uuidString.lowercased()
            && $0.value(forHTTPHeaderField: "Authorization") == "Bearer probe" && $0.timeoutInterval == 3 })
    }

    @MainActor static func main() async throws {
        URLProtocol.registerClass(ProbeProtocol.self)
        defer { URLProtocol.unregisterClass(ProbeProtocol.self) }
        let api = APIClient(serverURL: "https://example.invalid", token: "")
        let query = try api.makeURL(path: "/index", queryItems: [
            URLQueryItem(name: "q", value: "C++ A+B"), URLQueryItem(name: "path", value: "/docs/1+2&3"),
        ])
        precondition(query.absoluteString.contains("q=C%2B%2B%20A%2BB"))
        precondition(query.absoluteString.contains("1%2B2%263"))
        do {
            let _: EmptyResponse = try await api.post("/archive")
            preconditionFailure("An uncertain archive should not be treated as successful")
        } catch APIClientError.submission(let message, let unconfirmed) {
            precondition(unconfirmed && message.contains("Unknown archive outcome") && message.contains("队列已暂停"))
        }
        let start = ContinuousClock.now
        let (available, value): (APIClient, ValueResponse) = try await APIClient.getFirstAvailable(
            "/read", servers: ["http://slow.invalid", "http://fast.invalid"], token: "")
        precondition(available.serverURL == "http://fast.invalid" && value.value == "fast")
        precondition(start.duration(to: .now) < .seconds(1), "A stalled LAN delayed the usable route")
        precondition(ProbeProtocol.state.lock.withLock { ProbeProtocol.state.cancellations > 0 }, "Losing reads were left running")
        let failureStart = ContinuousClock.now
        let (_, fallback): (APIClient, ValueResponse) = try await APIClient.getFirstAvailable(
            "/read", servers: ["http://fail.invalid", "http://fast.invalid"], token: "")
        precondition(fallback.value == "fast", "The first route failure cancelled a usable fallback")
        let failover = failureStart.duration(to: .now)
        precondition(failover < .milliseconds(200), "A known failure should release the alternate route immediately")
        let (_, preferred): (APIClient, ValueResponse) = try await APIClient.getFirstAvailable(
            "/read", servers: ["http://fast.invalid", "http://unused.invalid"], token: "")
        precondition(preferred.value == "fast")
        precondition(!ProbeProtocol.state.lock.withLock { ProbeProtocol.state.requests.contains { $0.url?.host == "unused.invalid" } },
                     "A healthy primary should not duplicate requests on the fallback route")
        print("Simulated route failure through fallback response took \(failover)")
        do {
            let _: ValueResponse = try await APIClient(serverURL: "http://fail.invalid", token: "").post("/write")
            preconditionFailure("Expected the write failure")
        } catch APIClientError.server(let status, _) { precondition(status == 503) }
        let reads = ProbeProtocol.state.lock.withLock { ProbeProtocol.state.requests.filter { $0.httpMethod == "GET" } }
        precondition(reads.allSatisfy { $0.cachePolicy == .reloadIgnoringLocalCacheData }, "Live snapshots used an HTTP cache")
        let writes = ProbeProtocol.state.lock.withLock { ProbeProtocol.state.requests.filter { $0.httpMethod == "POST" } }
        precondition(writes.map { $0.url?.path } == ["/archive", "/write"] && writes.allSatisfy { $0.timeoutInterval == 45 }, "A side-effecting write was retried or timed out early")
        try await checkDirectoryScope()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProbeProtocol.self]
        let stream = SSEClient(configuration: configuration)
        let scope = UUID()
        let threadAPI = APIClient(serverURL: "https://stream.invalid", token: "probe", directoryScope: scope)
        let thread = try ThreadStreamLease(threadID: "one").request(using: threadAPI)
        await checkStream(stream, request: thread, scope: scope)
        let discovery = APIClient(serverURL: "https://global.invalid", token: "probe", directoryScope: scope)
        await checkStream(stream, request: try discovery.eventStreamRequest("/api/events"), scope: nil)
        SSEClient.checkReconnectIsolation()
        print("Transport recovery passed: stalled/failed routes, loser cancellation, fresh GETs, single-attempt POST, scoped requests and files, ordered thread and discovery SSE resume")
    }

    @MainActor private static func checkStream(_ stream: SSEClient, request: URLRequest, scope: UUID?) async {
        var values: [String] = []
        var resolved = false
        let resumed = await withCheckedContinuation { continuation in
            let deadline = Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, !resolved else { return }
                resolved = true
                continuation.resume(returning: false)
            }
            stream.onEvent = { event in
                MainActor.assumeIsolated {
                    values.append(String(decoding: event.data, as: UTF8.self))
                    if values.count == 2 && !resolved {
                        resolved = true
                        deadline.cancel()
                        continuation.resume(returning: true)
                    }
                }
            }
            stream.start(request)
        }
        stream.stop()
        precondition(resumed && values == ["1", "2"], "SSE EOF did not reconnect promptly and preserve event order")
        let subscriptions = ProbeProtocol.state.lock.withLock { ProbeProtocol.state.requests.filter { $0.url?.host == request.url?.host } }
        precondition(subscriptions.count == 2 && subscriptions[0].value(forHTTPHeaderField: "Last-Event-ID") == nil
            && subscriptions[1].value(forHTTPHeaderField: "Last-Event-ID") == "epoch:7", "SSE reconnect lost its cursor")
        precondition(subscriptions.allSatisfy { $0.url == request.url
            && $0.value(forHTTPHeaderField: "Authorization") == "Bearer probe"
            && $0.value(forHTTPHeaderField: "X-Cloudex-Directory-Scope") == scope?.uuidString.lowercased() },
            "SSE reconnect changed its lease, authorization or directory")
    }
}
