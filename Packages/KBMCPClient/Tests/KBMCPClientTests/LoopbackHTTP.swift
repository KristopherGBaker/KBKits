import Foundation
import Network
import Synchronization

/// A tiny HTTP server on the loopback interface that answers each request as a closure says, or never (to test timeouts).
/// Test-only; it listens on 127.0.0.1 and nothing else.
final class LoopbackHTTP: Sendable {
    struct Request: Sendable {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data

        /// The JSON-RPC `id` of the body, when it has one.
        var rpcID: Int? {
            (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["id"] as? Int
        }

        var rpcMethod: String? {
            (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["method"] as? String
        }
    }

    struct Response: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback-http")
    private let respond: @Sendable (Request) -> Response?
    private let held = Mutex<[NWConnection]>([])
    private let received = Mutex<[Request]>([])

    /// Every request received so far.
    var requests: [Request] { received.withLock { $0 } }

    /// Start listening; `respond` returning nil leaves the connection open without answering.
    init(respond: @escaping @Sendable (Request) -> Response?) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        self.respond = respond
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let finish: (Result<Void, any Error>) -> Void = { result in
                    guard resumed.withLock({ let was = $0; $0 = true; return !was }) else { return }
                    continuation.resume(with: result)
                }
                switch state {
                case .ready: finish(.success(()))
                case let .failed(error): finish(.failure(error))
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    var url: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/mcp" }

    func stop() {
        listener.cancel()
        held.withLock { connections in
            connections.forEach { $0.cancel() }
            connections = []
        }
    }

    private func accept(_ connection: NWConnection) {
        held.withLock { $0.append(connection) }
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                received.withLock { $0.append(request) }
                guard let response = respond(request) else { return }
                send(response, on: connection)
            } else if error == nil, !isComplete {
                read(connection, buffer: buffer)
            }
        }
    }

    private func send(_ response: Response, on connection: NWConnection) {
        var head = "HTTP/1.1 \(response.status) Test\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        connection.send(content: Data(head.utf8) + response.body, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    }

    /// The request in `data` once all of it (headers and the body its Content-Length promises) has arrived.
    private static func parse(_ data: Data) -> Request? {
        guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = head[0].split(separator: " ")
        guard start.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in head.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[split.upperBound...]
        guard body.count >= length else { return nil }
        return Request(method: String(start[0]), path: String(start[1]), headers: headers, body: Data(body.prefix(length)))
    }
}
