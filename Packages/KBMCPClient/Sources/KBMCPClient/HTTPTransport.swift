import Foundation
import KBMCPServer
import Synchronization

/// A server reached over streamable HTTP: each JSON-RPC message is a POST to the URL, answered with a JSON body or an SSE stream.
///
/// With `auth` (an OAuth server: no fixed `Authorization` header), each request carries the server's bearer token when it has
/// one for this resource, a 401 goes to `auth` (refresh once and retry, else Sign in required) and a 403 `insufficient_scope`
/// is a step-up. A redirect to another resource is never followed.
final class HTTPTransport: MCPTransport, Sendable {
    private let server: String
    private let url: URL
    private let headers: [String: String]
    private let http: any MCPAuthHTTP
    /// The session this transport made itself (none when `http` was injected), released on close.
    private let ownSession: URLSessionAuthHTTP?
    private let auth: MCPAuthorization?

    private struct State {
        var nextID = 1
        /// `Mcp-Session-Id`, when the server hands one out on initialize.
        var sessionID: String?
        var closed = false
    }

    private let state = Mutex(State())

    init(server: String, url: URL, headers: [String: String], http: (any MCPAuthHTTP)? = nil, auth: MCPAuthorization? = nil) {
        self.server = server
        self.url = url
        self.headers = headers
        if let http {
            self.http = http
            ownSession = nil
        } else {
            let session = URLSessionAuthHTTP()
            self.http = session
            ownSession = session
        }
        // A fixed Authorization header is the person's credential: such a server never enters OAuth.
        self.auth = headers.keys.contains { $0.lowercased() == "authorization" } ? nil : auth
    }

    var processID: Int32? { nil }

    func start() async throws {}

    func request(method: String, params: Data?, timeout: Duration) async throws -> MCPValue {
        let id = state.withLock { state -> Int in
            defer { state.nextID += 1 }
            return state.nextID
        }
        let body = MCPWire.envelope(id: id, method: method, params: params)
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let reply = try await withDeadline(timeout, timeout: MCPClientError.timedOut(server: server, method: method, seconds: seconds)) {
            try await self.post(body, timeoutSeconds: seconds + 1)
        }
        return try result(of: reply, id: id)
    }

    func notify(method: String, params: Data?) async throws {
        _ = try await post(MCPWire.envelope(id: nil, method: method, params: params), timeoutSeconds: 30)
    }

    func close() async {
        state.withLock { $0.closed = true }
        ownSession?.invalidate()
    }

    func terminateNow() {
        state.withLock { $0.closed = true }
        ownSession?.invalidate()
    }

    // MARK: - HTTP

    private struct Reply {
        var contentType: String
        var body: Data
    }

    private func post(_ body: Data, timeoutSeconds: Double) async throws -> Reply {
        var retried = false
        while true {
            let (sessionID, closed) = state.withLock { ($0.sessionID, $0.closed) }
            guard !closed else { throw MCPClientError.notConnected(server: server) }
            var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            // The token is bound to the server it was issued for: it goes only to a request whose own URL is that resource.
            let bound = auth?.isBound(to: url) ?? false
            let bearer = bound ? try await auth?.bearer(for: url) : nil
            if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
            let (data, response) = try await send(request, timeoutSeconds: timeoutSeconds)
            if let auth, !bound, [401, 403].contains(response.statusCode) {
                // Failing closed: an authorization for another resource is never asked to discover, refresh or step up here.
                throw MCPClientError.authorization(
                    server: server, reason: "\(url.absoluteString) is not the server its sign-in is for (\(auth.canonicalURI ?? "none"))"
                )
            }
            if let newSession = response.value(forHTTPHeaderField: "Mcp-Session-Id") {
                state.withLock { $0.sessionID = newSession }
            }
            let challenge = MCPBearerChallenge.parse(response.value(forHTTPHeaderField: "WWW-Authenticate"))
            switch response.statusCode {
            case 200..<300:
                return Reply(contentType: response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? "", body: data)
            case 300..<400:
                // Only a redirect the HTTP client refused to follow (to another resource) gets here.
                throw MCPClientError.httpStatus(
                    server: server, status: response.statusCode, body: "it redirected to another URL, which was not followed"
                )
            case 401:
                guard let auth else { throw MCPClientError.unauthorized(server: server, status: 401) }
                guard try await auth.unauthorized(challenge, sent: bearer, retried: retried) else {
                    throw MCPClientError.authorizationRequired(server: server)
                }
                retried = true
            case 403:
                guard let auth else { throw MCPClientError.unauthorized(server: server, status: 403) }
                try await auth.forbidden(challenge)
            default:
                let text = Data(data.prefix(300)).utf8Text.trimmingCharacters(in: .whitespacesAndNewlines)
                throw MCPClientError.httpStatus(server: server, status: response.statusCode, body: text)
            }
        }
    }

    private func send(_ request: URLRequest, timeoutSeconds: Double) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await http.send(request)
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw MCPClientError.timedOut(server: server, method: "the request", seconds: timeoutSeconds)
        } catch let error as URLError {
            throw MCPClientError.unreachable(server: server, reason: error.localizedDescription)
        }
    }

    /// The `result` of the response with `id` in a reply: its JSON body, or the matching event of its SSE stream.
    private func result(of reply: Reply, id: Int) throws -> MCPValue {
        let messages: [Data] = reply.contentType.contains("text/event-stream") ? Self.events(in: reply.body) : [reply.body]
        var problem = "the reply is empty"
        for message in messages {
            guard let value = MCPWire.decode(message) else {
                problem = "not JSON: \(Data(message.prefix(120)).utf8Text)"
                continue
            }
            let classified = MCPWire.classify(value)
            if case let .response(responseID, outcome)? = classified.message, responseID == id {
                switch outcome {
                case let .success(result): return result
                case let .failure(failure): throw MCPClientError.rpc(server: server, code: failure.code, message: failure.message)
                }
            }
            if classified.message == nil { problem = classified.problem ?? problem } else { problem = "no response with id \(id)" }
        }
        throw MCPClientError.malformedResponse(server: server, detail: problem)
    }

    /// The `data:` payload of each event of an SSE body (events end at a blank line; the last may end with the body).
    static func events(in body: Data) -> [Data] {
        let text = body.utf8Text.replacingOccurrences(of: "\r\n", with: "\n")
        var events: [Data] = []
        var lines: [String] = []
        func flush() {
            if !lines.isEmpty { events.append(Data(lines.joined(separator: "\n").utf8)) }
            lines = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty {
                flush()
            } else if line.hasPrefix("data:") {
                let payload = line.dropFirst(5)
                lines.append(String(payload.hasPrefix(" ") ? payload.dropFirst() : payload))
            }
        }
        flush()
        return events
    }
}

/// Run `body`, failing with `timeout` if it takes longer than `limit`. A wall-clock bound on top of the transport's own, so a
/// server that accepts a connection and goes quiet can never hold a call.
func withDeadline<T: Sendable>(
    _ limit: Duration, timeout: MCPClientError, _ body: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: limit)
            throw timeout
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw timeout }
        return first
    }
}
