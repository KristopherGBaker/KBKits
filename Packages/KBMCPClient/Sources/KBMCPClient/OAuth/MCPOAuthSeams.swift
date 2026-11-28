import Foundation
import Synchronization

// The seams the OAuth client is injected through, so tests never reach the network, a browser or the Keychain: an HTTP client,
// a store for each server's tokens and registration, a URL opener (the browser) and a receiver for the redirect back.

/// Sends one HTTP request and returns the response, whatever its status. A transport failure throws (a `URLError` from the
/// production one); a status is never an error here.
public protocol MCPAuthHTTP: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// The production HTTP client: an ephemeral `URLSession` with no cookies that never follows a redirect to another resource
/// (`redirect(from:to:)`), so a bearer token is never carried to a URL it was not issued for. The refused redirect's 3xx
/// response is what the caller gets.
public final class URLSessionAuthHTTP: MCPAuthHTTP {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    /// Cancel every request and release the session.
    public func invalidate() {
        session.invalidateAndCancel()
    }

    /// The redirect to follow from `original` to `proposed`: the proposed request when it stays on the same canonical resource
    /// (`MCPCanonicalURI`), nil (not followed) when it goes anywhere else or either URL is not a valid resource.
    public static func redirect(from original: URLRequest, to proposed: URLRequest) -> URLRequest? {
        guard let from = original.url.flatMap({ try? MCPCanonicalURI.canonical($0.absoluteString) }),
              let to = proposed.url.flatMap({ try? MCPCanonicalURI.canonical($0.absoluteString) }), from == to else { return nil }
        return proposed
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            guard let original = task.originalRequest else { return nil }
            return URLSessionAuthHTTP.redirect(from: original, to: request)
        }
    }
}

/// One of the items the OAuth client keeps per server.
public enum MCPAuthItem: String, Sendable, CaseIterable {
    /// The access and refresh tokens, with what they are bound to (`MCPOAuthTokens`).
    case tokens
    /// A dynamic client registration, or the issuer the person's own client was first used with (`MCPOAuthRegistration`).
    case registration
    /// The person's own client's secret.
    case clientSecret = "client-secret"
}

/// Where each server's OAuth items are kept: the app's Keychain (an adapter the app writes over its own secret store), memory
/// in library code and tests. Values are text (JSON for the records).
public protocol MCPTokenStore: Sendable {
    func load(_ item: MCPAuthItem, server: String) async -> String?
    @discardableResult
    func save(_ value: String, _ item: MCPAuthItem, server: String) async -> Bool
    func delete(_ item: MCPAuthItem, server: String) async
}

/// Items held in memory: library code's default and the tests' store.
public final class InMemoryMCPTokenStore: MCPTokenStore {
    private let items = Mutex<[String: String]>([:])

    public init() {}

    private static func key(_ item: MCPAuthItem, _ server: String) -> String { "\(server)\u{0}\(item.rawValue)" }

    public func load(_ item: MCPAuthItem, server: String) async -> String? {
        items.withLock { $0[Self.key(item, server)] }
    }

    @discardableResult
    public func save(_ value: String, _ item: MCPAuthItem, server: String) async -> Bool {
        items.withLock { $0[Self.key(item, server)] = value }
        return true
    }

    public func delete(_ item: MCPAuthItem, server: String) async {
        _ = items.withLock { $0.removeValue(forKey: Self.key(item, server)) }
    }
}

/// Opens a URL in the person's browser; false when it could not. Only the app makes the real one (`NSWorkspace`).
public typealias MCPURLOpener = @Sendable (URL) async -> Bool

/// Which port the redirect listener binds.
public enum MCPRedirectPortPolicy: Sendable, Equatable {
    /// Any free port (RFC 8252 port variance).
    case any
    /// This port when it is free, else any free port (a dynamic registration's registered redirect).
    case preferred(UInt16)
    /// Exactly this redirect URI's host, port and path, or `MCPRedirectError.portInUse` (a pre-registered client's redirect).
    case exact(String)
}

/// Why the redirect listener could not start or deliver.
public enum MCPRedirectError: Error, Equatable, Sendable, LocalizedError {
    case portInUse(UInt16)
    case invalidRedirect(String)
    case couldNotListen(String)
    case timedOut
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .portInUse(port): "Port \(port) is in use; close what is using it or change the redirect URI."
        case let .invalidRedirect(uri): "\"\(uri)\" is not a loopback redirect URI."
        case let .couldNotListen(reason): "Could not listen for the sign-in redirect: \(reason)"
        case .timedOut: "The sign-in was not finished within 5 minutes."
        case .cancelled: "The sign-in was cancelled."
        }
    }
}

/// The query of the one request the browser sent to the redirect URI.
public struct MCPRedirectCallback: Sendable, Equatable {
    public var query: [String: String]

    public init(query: [String: String]) {
        self.query = query
    }

    /// The query of `url` (the first value of a repeated name).
    public init(url: URL) {
        var query: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] where query[item.name] == nil {
            query[item.name] = item.value ?? ""
        }
        self.query = query
    }

    public var code: String? { query["code"] }
    public var state: String? { query["state"] }
    public var iss: String? { query["iss"] }
    public var error: String? { query["error"] }
    public var errorDescription: String? { query["error_description"] }
}

/// A started redirect listener: the redirect URI it serves, the one callback, and cancelling it.
public protocol MCPRedirectListening: Sendable {
    var redirectURI: String { get }
    /// Wait for the callback; throws `MCPRedirectError.timedOut` after `timeout`, `.cancelled` after `cancel()`.
    func callback(timeout: Duration) async throws -> MCPRedirectCallback
    /// Stop listening; a waiting `callback` throws `.cancelled`.
    func cancel()
}

/// Starts a redirect listener for one sign-in. The production one is `LoopbackRedirectReceiver`; tests deliver callbacks
/// in-process.
public protocol MCPRedirectReceiver: Sendable {
    /// Start listening by `policy`. `displayName` is the app's (`MCPClientIdentity.displayName`), for the page the browser
    /// shows once it has come back.
    func start(_ policy: MCPRedirectPortPolicy, displayName: String) async throws -> any MCPRedirectListening
}
