import Foundation

enum APIClientError: LocalizedError {
    case invalidServerURL
    case invalidResponse
    case server(status: Int, message: String)
    case submission(message: String, unconfirmed: Bool)

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return cloudexLocalized("服务器地址无效")
        case .invalidResponse:
            return cloudexLocalized("服务器返回了无法识别的响应")
        case let .server(status, message):
            if status == 401 { return cloudexLocalized("连接凭据无效，请在设置中检查访问令牌。") }
            return message.isEmpty ? "HTTP \(status)" : message
        case let .submission(message, _):
            return message
        }
    }
}

// A redirect can forward a POST body even when URLSession strips Authorization.
// Only follow read-only redirects within the exact origin the user configured.
final class CloudexRedirectPolicy: NSObject, URLSessionTaskDelegate {
    static let shared = CloudexRedirectPolicy()

    static func destination(for task: URLSessionTask, redirect: URLRequest) -> URLRequest? {
        guard task.originalRequest?.httpMethod == "GET",
              let origin = task.originalRequest?.url, let target = redirect.url,
              target.user == nil, target.password == nil,
              target.scheme?.lowercased() == origin.scheme?.lowercased(),
              target.host?.lowercased() == origin.host?.lowercased(), target.port == origin.port else { return nil }
        return redirect
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.destination(for: task, redirect: request))
    }
}

struct APIClient {
    let serverURL: String
    let token: String
    private let profileID: String
    var profileScope: String { "profile:" + profileID }
    let cacheScope: String
    private let directoryScope: UUID?
    private let session: URLSession

    init(serverURL: String, token: String, profileID: String? = nil, directoryScope: UUID? = nil,
         session: URLSession = .shared) {
        self.serverURL = serverURL
        self.token = token
        self.directoryScope = directoryScope
        // Never key cached files by a shared URL or include a credential in the key.
        let id = profileID ?? UUID().uuidString
        self.profileID = id
        let profile = "profile:" + id
        cacheScope = directoryScope.map { "directory:\($0.uuidString.lowercased())|\(profile)" } ?? profile
        self.session = session
    }

    func scoped(to scope: UUID?) -> APIClient {
        if directoryScope == scope { return self }
        return APIClient(serverURL: serverURL, token: token, profileID: profileID, directoryScope: scope, session: session)
    }

    private var normalizedBaseURL: String {
        serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    func makeURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard path.hasPrefix("/"), !path.hasPrefix("//"),
              let base = URLComponents(string: normalizedBaseURL), base.user == nil, base.password == nil,
              ["http", "https"].contains(base.scheme?.lowercased() ?? ""),
              let host = base.host, !host.isEmpty, base.query == nil, base.fragment == nil,
              base.port.map({ (1...65535).contains($0) }) ?? true,
              var components = URLComponents(string: normalizedBaseURL + path) else {
            throw APIClientError.invalidServerURL
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
            // URLSearchParams on the controller treats a literal '+' as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw APIClientError.invalidServerURL }
        return url
    }

    func threadPath(_ threadID: String, action: String? = nil) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        let encoded = threadID.addingPercentEncoding(withAllowedCharacters: allowed) ?? threadID
        return "/api/threads/\(encoded)" + (action.map { "/\($0)" } ?? "")
    }

    func threadTurnPath(_ threadID: String, turnID: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        let encodedTurnID = turnID.addingPercentEncoding(withAllowedCharacters: allowed) ?? turnID
        return threadPath(threadID, action: "turns/\(encodedTurnID)")
    }

    func approvalPath(_ approvalID: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        let encoded = approvalID.addingPercentEncoding(withAllowedCharacters: allowed) ?? approvalID
        return "/api/approvals/\(encoded)/respond"
    }

    private func makeRequest(_ path: String, method: String, queryItems: [URLQueryItem] = []) throws -> URLRequest {
        var request = URLRequest(url: try makeURL(path: path, queryItems: queryItems))
        request.httpMethod = method
        if method == "GET" { request.cachePolicy = .reloadIgnoringLocalCacheData }
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        // Discovery must still work after the server switches directories.
        let discovery = method == "GET" && (path == "/api/projects" || path == "/api/health" || path == "/api/events")
        if let directoryScope, !discovery {
            request.setValue(directoryScope.uuidString.lowercased(), forHTTPHeaderField: "X-Cloudex-Directory-Scope")
        }
        return request
    }

    func eventStreamRequest(_ path: String, queryItems: [URLQueryItem] = []) throws -> URLRequest {
        var request = try makeRequest(path, method: "GET", queryItems: queryItems)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }

    func get<T: Decodable>(_ path: String, queryItems: [URLQueryItem] = [], timeout: TimeInterval = 15) async throws -> T {
        let request = try makeRequest(path, method: "GET", queryItems: queryItems)
        return try await send(request, timeout: timeout)
    }

    // Reads can race routes safely; a dead LAN must not delay a working VPN.
    static func getFirstAvailable<T: Decodable>(_ path: String, servers: [String], token: String,
                                                directoryScope: UUID? = nil,
                                                queryItems: [URLQueryItem] = [],
                                                timeout: TimeInterval = 15, session: URLSession = .shared) async throws -> (APIClient, T) {
        try await withThrowingTaskGroup(of: (APIClient, Result<T, Error>).self) { group in
            // Stagger reads only while the preferred route is undecided.
            let headStart = servers.count > 1 ? Task { try await Task.sleep(for: .milliseconds(250)) } : nil
            defer { headStart?.cancel() }
            for (index, server) in servers.enumerated() {
                group.addTask {
                    let client = APIClient(serverURL: server, token: token, directoryScope: directoryScope, session: session)
                    do {
                        if index > 0 { try? await headStart?.value }
                        try Task.checkCancellation()
                        return (client, .success(try await client.get(path, queryItems: queryItems, timeout: timeout)))
                    }
                    catch {
                        if index == 0 { headStart?.cancel() }
                        return (client, .failure(error))
                    }
                }
            }
            var lastError: Error = APIClientError.invalidServerURL
            for try await (client, result) in group {
                switch result {
                case .success(let value):
                    group.cancelAll()
                    return (client, value)
                case .failure(let error): lastError = error
                }
            }
            throw lastError
        }
    }

    func post<T: Decodable>(_ path: String, json: [String: Any] = [:],
                            queryItems: [URLQueryItem] = []) async throws -> T {
        var request = try makeRequest(path, method: "POST", queryItems: queryItems)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try await send(request)
    }

    func download(_ path: String, queryItems: [URLQueryItem] = []) async throws -> Data {
        var request = try makeRequest(path, method: "GET", queryItems: queryItems)
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request, delegate: CloudexRedirectPolicy.shared)
        guard let http = response as? HTTPURLResponse else { throw APIClientError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = object?["error"] as? String ?? String(data: data, encoding: .utf8) ?? ""
            throw APIClientError.server(status: http.statusCode, message: message)
        }
        return data
    }

    func uploadImage(_ data: Data) async throws -> RemoteFileEntry {
        var request = try makeRequest("/api/uploads/image", method: "POST")
        request.timeoutInterval = 30
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        let (responseData, response) = try await session.upload(for: request, from: data, delegate: CloudexRedirectPolicy.shared)
        guard let http = response as? HTTPURLResponse else { throw APIClientError.invalidResponse }
        guard http.statusCode == 201 else {
            let object = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any]
            throw APIClientError.server(status: http.statusCode, message: object?["error"] as? String ?? cloudexLocalized("上传失败"))
        }
        return try JSONDecoder().decode(RemoteFileEntry.self, from: responseData)
    }

    private func send<T: Decodable>(_ requestValue: URLRequest, timeout: TimeInterval? = nil) async throws -> T {
        var request = requestValue
        // A cold history read and the server's 30-second write RPC can exceed 6s.
        request.timeoutInterval = timeout ?? (request.httpMethod == "GET" ? 15 : 45)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request, delegate: CloudexRedirectPolicy.shared)
        guard let http = response as? HTTPURLResponse else { throw APIClientError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            var message = object?["error"] as? String ?? String(data: data, encoding: .utf8) ?? ""
            if object?["queuePaused"] as? Bool == true {
                message += "\n" + cloudexLocalized("队列已暂停，请刷新核对归档结果，确认后再继续队列。")
            }
            if let unconfirmed = object?["sendUnconfirmed"] as? Bool {
                throw APIClientError.submission(message: message, unconfirmed: unconfirmed)
            }
            throw APIClientError.server(status: http.statusCode, message: message)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIClientError.invalidResponse
        }
    }
}

// A fresh identity for each viewing session. Automatic SSE reconnects keep it.
struct ThreadStreamLease {
    let threadID: String
    private let id = UUID().uuidString
    private var queryItem: URLQueryItem { URLQueryItem(name: "leaseId", value: id) }

    func request(using client: APIClient) throws -> URLRequest {
        try client.eventStreamRequest(client.threadPath(threadID, action: "stream"),
            queryItems: [URLQueryItem(name: "lease", value: "1"), queryItem, URLQueryItem(name: "view", value: "mobile")])
    }

    func renew(using client: APIClient) async {
        let _: EmptyResponse? = try? await client.post(client.threadPath(threadID, action: "lease"), queryItems: [queryItem])
    }
}

#if DEBUG
// Local-only transport for the profile handoff test. No DNS or sockets.
final class RouteHandoffFixture: URLProtocol {
    static let directoryScope = UUID()
    static let events = AsyncStream.makeStream(of: URLRequest.self)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.events.continuation.yield(request)
        if request.url?.host == "sleeping.invalid" { return } // Hangs until the page cancels it.
        guard let url = request.url, url.host == "alternate.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let scoped = ["Bearer cold-route", "Bearer fast-test"].contains(request.value(forHTTPHeaderField: "Authorization") ?? "")
        let scope = request.value(forHTTPHeaderField: "X-Cloudex-Directory-Scope")
        let mismatch = scoped && ["/api/inputs", "/api/approvals"].contains(url.path)
            && scope != Self.directoryScope.uuidString.lowercased()
        let reply = HTTPURLResponse(url: url, statusCode: mismatch ? 409 : 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        let body: String
        switch url.path {
        case "/api/threads/route-thread":
            body = #"{"thread":{"id":"route-thread"},"turns":[],"syncToken":"home"}"#
        case "/api/health":
            body = #"{"ok":true,"pendingApprovalCount":1,"pendingInputCount":1}"#
        case "/api/projects":
            let scope = scoped ? #""directoryScope":"\#(Self.directoryScope)","# : ""
            body = #"{\#(scope)"data":[{"id":"one","name":"First","cwd":"/sample","threads":[{"id":"route-thread","subagents":[{"id":"worker","parentThreadId":"route-thread"}]},{"id":"question-thread","subagents":[{"id":"helper","parentThreadId":"question-thread"}]}]}]}"#
        case "/api/inputs":
            body = #"{"data":[{"id":"question","method":"item/tool/requestUserInput","threadId":"helper"}]}"#
        case "/api/approvals":
            body = #"{"data":[{"id":"approval","method":"item/commandExecution/requestApproval","kind":"humanCommand","threadId":"worker","requestKey":"new-key"}]}"#
        default: body = #"{"data":[]}"#
        }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
#endif
