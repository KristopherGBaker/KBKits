import Foundation

/// Why talking to one MCP server failed. Every case names the server, so a message is useful on its own.
public enum MCPClientError: Error, Equatable, Sendable, LocalizedError {
    /// The command could not be found or launched.
    case failedToStart(server: String, command: String, reason: String)
    /// The server's process ended (or its stdout closed) before answering. `detail` is the end of its stderr.
    case exited(server: String, status: Int32?, detail: String)
    /// No answer within the timeout.
    case timedOut(server: String, method: String, seconds: Double)
    /// The server answered with something that is not a JSON-RPC response.
    case malformedResponse(server: String, detail: String)
    /// The server answered with a JSON-RPC error.
    case rpc(server: String, code: Int, message: String)
    /// An HTTP server refused the credentials (401 or 403).
    case unauthorized(server: String, status: Int)
    /// An HTTP server answered with another failing status.
    case httpStatus(server: String, status: Int, body: String)
    /// An HTTP server could not be reached.
    case unreachable(server: String, reason: String)
    /// The call needs a connection and there is none (never connected, or already closed).
    case notConnected(server: String)
    /// The arguments are not a JSON object.
    case invalidArguments(server: String, reason: String)
    /// An OAuth server needs the person to sign in (it has no valid token); nothing more happens until they click Sign In.
    case authorizationRequired(server: String)
    /// An OAuth server needs more access than the token has (403 `insufficient_scope`): signing in again asks for it.
    case insufficientScope(server: String)
    /// Signing in to an OAuth server, or keeping its token, failed; `reason` says where.
    case authorization(server: String, reason: String)
    /// The request needs something the server did not declare in `initialize` (the skills extension for `skills/*`, its
    /// `directoryRead` for `resources/directory/read`): refused before anything is sent.
    case notDeclared(server: String, method: String, needs: String)
    /// The server does not serve this URI as a resource, a skill or a directory (JSON-RPC `-32602`, or the older `-32002`).
    case notFound(server: String, uri: String, message: String)

    public var server: String {
        switch self {
        case let .failedToStart(server, _, _), let .exited(server, _, _), let .timedOut(server, _, _), let .malformedResponse(server, _),
             let .rpc(server, _, _), let .unauthorized(server, _), let .httpStatus(server, _, _), let .unreachable(server, _),
             let .notConnected(server), let .invalidArguments(server, _), let .authorizationRequired(server),
             let .insufficientScope(server), let .authorization(server, _), let .notDeclared(server, _, _),
             let .notFound(server, _, _):
            server
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .failedToStart(server, command, reason):
            "Server \"\(server)\" could not start `\(command)`: \(reason)"
        case let .exited(server, status, detail):
            "Server \"\(server)\" exited" + (status.map { " (status \($0))" } ?? "") + (detail.isEmpty ? "." : ": \(detail)")
        case let .timedOut(server, method, seconds):
            "Server \"\(server)\" did not answer \(method) within \(Self.format(seconds)) s."
        case let .malformedResponse(server, detail):
            "Server \"\(server)\" sent a response that is not valid MCP: \(detail)"
        case let .rpc(server, code, message):
            "Server \"\(server)\" returned an error (\(code)): \(message)"
        case let .unauthorized(server, status):
            "Server \"\(server)\" refused the credentials (HTTP \(status)). Check the Authorization header."
        case let .httpStatus(server, status, body):
            "Server \"\(server)\" answered HTTP \(status)" + (body.isEmpty ? "." : ": \(body)")
        case let .unreachable(server, reason):
            "Server \"\(server)\" could not be reached: \(reason)"
        case let .notConnected(server):
            "Server \"\(server)\" is not connected."
        case let .invalidArguments(server, reason):
            "Arguments for server \"\(server)\" are not a JSON object: \(reason)"
        case let .authorizationRequired(server):
            "Server \"\(server)\" needs you to sign in. Click Sign In in Settings ▸ MCP."
        case let .insufficientScope(server):
            "Server \"\(server)\" needs more access than you granted. Click Sign In to grant it."
        case let .authorization(server, reason):
            "Signing in to server \"\(server)\" failed: \(reason)"
        case let .notDeclared(server, method, needs):
            "Server \"\(server)\" did not declare \(needs), so \(method) was not sent."
        case let .notFound(server, uri, message):
            "Server \"\(server)\" does not serve \"\(uri)\"" + (message.isEmpty ? "." : ": \(message)")
        }
    }

    private static func format(_ seconds: Double) -> String {
        seconds == seconds.rounded() ? String(Int(seconds)) : String(format: "%.1f", seconds)
    }
}
