import Darwin
import Foundation
import Synchronization

/// The production redirect receiver: a `LoopbackRedirectListener` per sign-in, its page naming the sign-in's app.
public struct LoopbackRedirectReceiver: MCPRedirectReceiver {
    public init() {}

    public func start(_ policy: MCPRedirectPortPolicy, displayName: String) async throws -> any MCPRedirectListening {
        try LoopbackRedirectListener(policy: policy, displayName: displayName)
    }
}

/// The sign-in's redirect URI (RFC 8252 §7.3): a socket on 127.0.0.1 only, open for one sign-in. Another path is answered 404
/// and it goes on waiting; the first request to the callback path is answered with a page saying the window can be closed,
/// and the socket is closed. A timeout and `cancel()` close it too.
///
/// Why a loopback redirect, not `ASWebAuthenticationSession`: the port-flexible loopback redirect works with a Client ID
/// Metadata Document, a dynamic registration and a pre-registered client alike, needs no custom URL scheme registered at
/// each authorization server, and needs no AppKit in this module.
public final class LoopbackRedirectListener: MCPRedirectListening, @unchecked Sendable {
    // Unchecked: every access to `state` holds `lock`.
    public static let callbackPath = "/oauth/callback"

    public let redirectURI: String
    /// The port it listens on.
    public let port: UInt16
    /// The address its socket is bound to (always `127.0.0.1`).
    public let boundAddress: String
    private let path: String
    /// The page the callback is answered with, naming the app.
    private let donePage: String
    private let queue = DispatchQueue(label: "mcpclient.oauth.redirect")

    private struct State {
        var socket: Int32
        var source: (any DispatchSourceRead)?
        var result: Result<MCPRedirectCallback, MCPRedirectError>?
        var waiter: CheckedContinuation<MCPRedirectCallback, any Error>?
        var timer: DispatchWorkItem?
    }

    private let state: Locked<State>

    /// Bind 127.0.0.1 by `policy`. `.exact` binds exactly its port (throwing `portInUse` when it is taken, never another
    /// port) and serves exactly its path; the others serve `callbackPath`. The page the browser is shown names `displayName`
    /// (the app's, `MCPClientIdentity.displayName`).
    public init(policy: MCPRedirectPortPolicy, displayName: String) throws {
        donePage = Self.donePage(displayName)
        let socket: Int32
        switch policy {
        case .any:
            socket = try Self.listen(port: 0)
            path = Self.callbackPath
        case let .preferred(port):
            if let preferred = try? Self.listen(port: port) {
                socket = preferred
            } else {
                socket = try Self.listen(port: 0)
            }
            path = Self.callbackPath
        case let .exact(uri):
            guard MCPServerConfig.OAuthClient.redirectProblem(uri) == nil, let components = URLComponents(string: uri),
                  let wanted = components.port.flatMap({ UInt16(exactly: $0) }) else {
                throw MCPRedirectError.invalidRedirect(uri)
            }
            do {
                socket = try Self.listen(port: wanted)
            } catch let error as MCPRedirectError where error == .couldNotListen("EADDRINUSE") {
                throw MCPRedirectError.portInUse(wanted)
            }
            path = components.percentEncodedPath
        }
        (boundAddress, port) = Self.bound(socket)
        if case let .exact(uri) = policy { redirectURI = uri } else { redirectURI = "http://127.0.0.1:\(port)\(path)" }
        state = Locked(State(socket: socket))
        let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptWaiting() }
        // The socket is closed once the source is done with it (`finish` cancels the source).
        source.setCancelHandler { Darwin.close(socket) }
        state.withLock { $0.source = source }
        source.resume()
    }

    deinit {
        finish(.failure(.cancelled))
    }

    public func callback(timeout: Duration) async throws -> MCPRedirectCallback {
        let timer = DispatchWorkItem { [weak self] in self?.finish(.failure(.timedOut)) }
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        queue.asyncAfter(deadline: .now() + seconds, execute: timer)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = state.withLock { state -> Result<MCPRedirectCallback, MCPRedirectError>? in
                    state.timer = timer
                    if state.result == nil { state.waiter = continuation }
                    return state.result
                }
                if let ready { continuation.resume(with: ready.mapError { $0 as any Error }) }
            }
        } onCancel: {
            finish(.failure(.cancelled))
        }
    }

    public func cancel() {
        finish(.failure(.cancelled))
    }

    /// Close the socket (once) and hand `result` to the waiter, or keep it for one.
    private func finish(_ result: Result<MCPRedirectCallback, MCPRedirectError>) {
        let waiter = state.withLock { state -> CheckedContinuation<MCPRedirectCallback, any Error>? in
            guard state.result == nil else { return nil }
            state.result = result
            state.timer?.cancel()
            if let source = state.source {
                source.cancel()
            } else if state.socket >= 0 {
                Darwin.close(state.socket)
            }
            state.source = nil
            state.socket = -1
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(with: result.mapError { $0 as any Error })
    }

    // MARK: - Serving

    private func acceptWaiting() {
        while true {
            let listening = state.withLock { $0.result == nil ? $0.socket : -1 }
            guard listening >= 0 else { return }
            let client = Darwin.accept(listening, nil, nil)
            guard client >= 0 else { return }
            serve(client)
        }
    }

    /// Answer one connection: the callback (which ends the listener), or 404 for another path.
    private func serve(_ client: Int32) {
        defer { Darwin.close(client) }
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let flags = fcntl(client, F_GETFL)
        _ = fcntl(client, F_SETFL, flags & ~O_NONBLOCK)
        var head = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while head.count < 16_384, head.range(of: Data("\r\n\r\n".utf8)) == nil {
            let count = Darwin.read(client, &buffer, buffer.count)
            guard count > 0 else { break }
            head.append(contentsOf: buffer[0..<count])
        }
        let line = head.utf8Text.components(separatedBy: "\r\n").first ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET", let url = URL(string: "http://127.0.0.1\(parts[1])"),
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath == path else {
            Self.reply(client, status: "404 Not Found", body: "Not found.")
            return
        }
        Self.reply(client, status: "200 OK", body: donePage)
        finish(.success(MCPRedirectCallback(url: url)))
    }

    /// The page saying the window can be closed, naming the app (escaped for HTML).
    private static func donePage(_ displayName: String) -> String {
        let name = displayName.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        return """
            <!doctype html><html><head><meta charset="utf-8"><title>\(name)</title></head>
            <body style="font-family: -apple-system, sans-serif; margin: 4em; text-align: center">
            <h1>\(name)</h1><p>Sign-in finished. You can close this window and go back to \(name).</p></body></html>
            """
    }

    private static func reply(_ client: Int32, status: String, body: String) {
        let content = Data(body.utf8)
        let contentType = body.hasPrefix("<!doctype") ? "text/html; charset=utf-8" : "text/plain; charset=utf-8"
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(content.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        let message = Data(head.utf8) + content
        message.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.write(client, bytes.baseAddress!.advanced(by: sent), bytes.count - sent)
                guard count > 0 else { return }
                sent += count
            }
        }
    }

    // MARK: - Sockets

    /// A non-blocking socket listening on 127.0.0.1:`port` (0: any free port).
    private static func listen(port: UInt16) throws -> Int32 {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw MCPRedirectError.couldNotListen(String(cString: strerror(errno))) }
        var reuse: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(socket, 8) == 0 else {
            let code = errno
            Darwin.close(socket)
            throw MCPRedirectError.couldNotListen(code == EADDRINUSE ? "EADDRINUSE" : String(cString: strerror(code)))
        }
        _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) | O_NONBLOCK)
        return socket
    }

    /// A value behind an `NSLock` (the state holds a continuation and dispatch objects, which `Mutex`'s regions refuse).
    private final class Locked<Value> {
        private var value: Value
        private let lock = NSLock()

        init(_ value: Value) {
            self.value = value
        }

        func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
            lock.withLock { body(&value) }
        }
    }

    /// The address and port a socket is bound to.
    private static func bound(_ socket: Int32) -> (String, UInt16) {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        return (String(cString: inet_ntoa(address.sin_addr)), UInt16(bigEndian: address.sin_port))
    }
}
