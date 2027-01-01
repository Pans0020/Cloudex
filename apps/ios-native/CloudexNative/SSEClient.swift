import Foundation

// Each connection owns its parser; chunks can split UTF-8 characters or CRLF.
final class SSEParser {
    private var lineBytes: [UInt8] = []
    private var previousWasCR = false
    private var firstLine = true
    private var eventID: String?
    private var eventName = "message"
    private var dataLines: [String] = []

    func append(_ data: Data) -> [SSEEvent] {
        var events: [SSEEvent] = []
        for byte in data {
            if byte == 0x0A && previousWasCR { previousWasCR = false; continue }
            previousWasCR = byte == 0x0D
            guard byte == 0x0A || byte == 0x0D else { lineBytes.append(byte); continue }
            var line = String(decoding: lineBytes, as: UTF8.self)
            lineBytes.removeAll(keepingCapacity: true)
            if firstLine { firstLine = false; if line.hasPrefix("\u{FEFF}") { line.removeFirst() } }
            if line.isEmpty {
                if !dataLines.isEmpty {
                    events.append(SSEEvent(id: eventID, name: eventName.isEmpty ? "message" : eventName,
                                           data: Data(dataLines.joined(separator: "\n").utf8)))
                }
                eventID = nil; eventName = "message"; dataLines.removeAll(keepingCapacity: true)
                continue
            }
            guard !line.hasPrefix(":") else { continue }
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            var value = parts.count > 1 ? String(parts[1]) : ""
            if value.hasPrefix(" ") { value.removeFirst() }
            switch parts[0] {
            case "id": if !value.contains("\0") { eventID = value }
            case "event": eventName = value
            case "data": dataLines.append(value)
            default: break
            }
        }
        return events
    }
}

final class SSEClient: NSObject, URLSessionDataDelegate {
    var onOpen: (() -> Void)?
    var onEvent: ((SSEEvent) -> Void)?
    var onDisconnect: ((String) -> Void)?

    private var session: URLSession?
    private let configuration: URLSessionConfiguration
    private var task: URLSessionDataTask?
    private let parsingQueue = DispatchQueue(label: "cloudex.sse-parser", qos: .userInitiated)
    private var parser = SSEParser()
    private var streamRequest: URLRequest?
    private var intentionallyStopped = true
    private var reconnectScheduled = false
    private var reportedStatusError: String?
    private var connectionGeneration = 0
    private var reconnectAttempt = 0
    private(set) var lastEventID: String?
    private(set) var isOpen = false

    func resume(after eventID: String) { lastEventID = eventID }

    init(configuration: URLSessionConfiguration = .default) {
        self.configuration = configuration
        super.init()
    }

    func start(_ request: URLRequest) {
        stop()
        streamRequest = request
        intentionallyStopped = false
        reconnectAttempt = 0
        lastEventID = nil
        connect()
    }

    func stop() {
        intentionallyStopped = true
        isOpen = false
        connectionGeneration += 1
        reconnectScheduled = false
        task?.cancel()
        session?.invalidateAndCancel()
        task = nil
        session = nil
        streamRequest = nil
        parser = SSEParser()
    }

    private func connect() {
        // Keep the original scope and lease on every reconnect. Only the cursor advances.
        guard !intentionallyStopped, var request = streamRequest else { return }
        parser = SSEParser()
        reportedStatusError = nil
        let configuration = configuration
        // Both server streams send a heartbeat every 15 seconds.
        configuration.timeoutIntervalForRequest = 45
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        self.session = session
        if let lastEventID, !lastEventID.isEmpty {
            request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID")
        }
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(task === self.task ? CloudexRedirectPolicy.destination(for: task, redirect: request) : nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard dataTask === task else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            reportedStatusError = cloudexLocalized("实时连接响应无效")
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            reportedStatusError = http.statusCode == 401
                ? cloudexLocalized("连接凭据无效，请在设置中检查访问令牌。")
                : cloudexLocalized("实时连接已关闭 (%lld)", Int64(http.statusCode))
            completionHandler(.cancel)
            return
        }
        guard http.mimeType?.lowercased() == "text/event-stream" else {
            reportedStatusError = cloudexLocalized("实时连接返回了非事件流响应")
            completionHandler(.cancel)
            return
        }
        reconnectAttempt = 0
        isOpen = true
        onOpen?()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard dataTask === task else { return }
        let parser = parser
        parsingQueue.async { [weak self] in
            let events = parser.append(data)
            guard !events.isEmpty else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, dataTask === self.task, !self.intentionallyStopped else { return }
                for event in events {
                    guard dataTask === self.task, !self.intentionallyStopped else { return }
                    if let id = event.id { self.lastEventID = id }
                    self.onEvent?(event)
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Cancelling an old stream is asynchronous. Its completion callback
        // can arrive after start() has already installed a replacement task.
        // Ignore that stale callback so it cannot report or reconnect over
        // the healthy replacement stream.
        guard task === self.task else { return }
        guard !intentionallyStopped else { return }
        let message = reportedStatusError ?? error?.localizedDescription ?? cloudexLocalized("实时连接已关闭")
        // Deliver the last parsed event (and its cursor) before reconnecting.
        parsingQueue.async { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, task === self.task, !self.intentionallyStopped else { return }
                self.isOpen = false
                self.onDisconnect?(message)
                if task === self.task { self.scheduleReconnect() }
            }
        }
    }

    private func scheduleReconnect() {
        guard !intentionallyStopped, !reconnectScheduled else { return }
        reconnectScheduled = true
        let generation = connectionGeneration
        let delay = min(0.5 * pow(2, Double(reconnectAttempt)), 30)
        reconnectAttempt = min(reconnectAttempt + 1, 6)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.reconnect(ifCurrent: generation)
        }
    }

    // HTTP recovered while this stream may still be backing off or waiting for a heartbeat.
    func networkRecovered() {
        guard !intentionallyStopped else { return }
        connectionGeneration += 1
        reconnectAttempt = 0
        reconnect(ifCurrent: connectionGeneration)
    }

    private func reconnect(ifCurrent generation: Int) {
        guard !intentionallyStopped, connectionGeneration == generation else { return }
        reconnectScheduled = false
        isOpen = false
        session?.invalidateAndCancel()
        session = nil
        task = nil
        connect()
    }

    #if DEBUG
    static func checkReconnectIsolation() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RouteHandoffFixture.self]
        let client = SSEClient(configuration: configuration)
        let oldGeneration = client.connectionGeneration
        client.stop()
        client.intentionallyStopped = false
        let api = APIClient(serverURL: "https://alternate.invalid", token: "test", directoryScope: RouteHandoffFixture.directoryScope)
        client.streamRequest = try! ThreadStreamLease(threadID: "one").request(using: api)
        client.reconnect(ifCurrent: oldGeneration)
        precondition(client.task == nil, "A stale retry replaced a newer connection")
        client.resume(after: "cursor:23")
        let interrupted = client.connectionGeneration
        client.networkRecovered()
        let replacement = client.task
        precondition(replacement?.originalRequest?.value(forHTTPHeaderField: "Last-Event-ID") == "cursor:23")
        precondition(replacement?.originalRequest?.value(forHTTPHeaderField: "X-Cloudex-Directory-Scope")
                     == RouteHandoffFixture.directoryScope.uuidString.lowercased())
        client.reconnect(ifCurrent: interrupted)
        precondition(replacement === client.task, "An old backoff reset a recovered stream")
        client.start(try! api.eventStreamRequest("/api/events"))
        precondition(client.task?.originalRequest?.value(forHTTPHeaderField: "Last-Event-ID") == nil
                     && client.task?.originalRequest?.value(forHTTPHeaderField: "X-Cloudex-Directory-Scope") == nil)
        client.stop()
        client.networkRecovered()
        precondition(client.task == nil, "A background stream reopened while stopped")
    }
    #endif

    deinit { stop() }
}
