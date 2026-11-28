import Foundation
import KBMCPClient

/// What a fake authorization server issued, which the fake MCP server checks a bearer against.
public final class FakeTokenLedger: @unchecked Sendable {
    // Unchecked: every access holds `lock`.
    public struct Grant: Sendable {
        public var resource: String
        public var scopes: [String]
        public var issuer: String

        public init(resource: String, scopes: [String], issuer: String) {
            self.resource = resource
            self.scopes = scopes
            self.issuer = issuer
        }
    }

    private let lock = NSLock()
    private var grants: [String: Grant] = [:]

    public init() {}

    public func issue(_ access: String, _ grant: Grant) {
        lock.withLock { grants[access] = grant }
    }

    public func revoke(_ access: String) {
        lock.withLock { grants[access] = nil }
    }

    public func revokeAll() {
        lock.withLock { grants = [:] }
    }

    public func grant(_ access: String) -> Grant? {
        lock.withLock { grants[access] }
    }
}

/// A redirect receiver that records the port policy it was given, can be told ports are taken, and hands each listener the
/// callback in-process.
public final class FakeRedirectReceiver: MCPRedirectReceiver, @unchecked Sendable {
    // Unchecked: every access holds `lock`.
    private let lock = NSLock()
    private var recordedPolicies: [MCPRedirectPortPolicy] = []
    private var recordedNames: [String] = []
    private var taken: Set<UInt16> = []
    private var nextPort: UInt16 = 50_000
    private var started: [FakeRedirectListening] = []
    /// A listener that goes on delivering after it was cancelled (to prove the flow ignores a late callback itself).
    public var ignoresCancel = false

    public init() {}

    public var policies: [MCPRedirectPortPolicy] { lock.withLock { recordedPolicies } }
    public var listeners: [FakeRedirectListening] { lock.withLock { started } }
    public var latest: FakeRedirectListening? { listeners.last }

    /// Ports that cannot be bound.
    public func take(_ port: UInt16) {
        lock.withLock { _ = taken.insert(port) }
    }

    public func free(_ port: UInt16) {
        lock.withLock { _ = taken.remove(port) }
    }

    /// The display names the sign-ins started with, in order.
    public var displayNames: [String] { lock.withLock { recordedNames } }

    public func start(_ policy: MCPRedirectPortPolicy, displayName: String) async throws -> any MCPRedirectListening {
        let uri = try lock.withLock { () throws -> String in
            recordedPolicies.append(policy)
            recordedNames.append(displayName)
            func fresh() -> UInt16 {
                repeat { nextPort += 1 } while taken.contains(nextPort)
                return nextPort
            }
            switch policy {
            case .any:
                return "http://127.0.0.1:\(fresh())/oauth/callback"
            case let .preferred(port):
                return "http://127.0.0.1:\(taken.contains(port) ? fresh() : port)/oauth/callback"
            case let .exact(uri):
                let port = URLComponents(string: uri)?.port.flatMap { UInt16(exactly: $0) } ?? 0
                if taken.contains(port) { throw MCPRedirectError.portInUse(port) }
                return uri
            }
        }
        let listening = FakeRedirectListening(redirectURI: uri, ignoresCancel: ignoresCancel)
        lock.withLock { started.append(listening) }
        return listening
    }
}

/// One fake listener: `deliver` hands it the callback; `cancel` ends it (unless it was told to ignore that).
public final class FakeRedirectListening: MCPRedirectListening, @unchecked Sendable {
    // Unchecked: every access holds `lock`.
    public let redirectURI: String
    private let ignoresCancel: Bool
    private let lock = NSLock()
    private var result: Result<MCPRedirectCallback, MCPRedirectError>?
    private var waiter: CheckedContinuation<MCPRedirectCallback, any Error>?
    private var cancelled = false

    public var isCancelled: Bool { lock.withLock { cancelled } }

    init(redirectURI: String, ignoresCancel: Bool) {
        self.redirectURI = redirectURI
        self.ignoresCancel = ignoresCancel
    }

    public func deliver(_ query: [String: String]) {
        finish(.success(MCPRedirectCallback(query: query)), force: ignoresCancel)
    }

    public func callback(timeout: Duration) async throws -> MCPRedirectCallback {
        try await withCheckedThrowingContinuation { continuation in
            let ready = lock.withLock { () -> Result<MCPRedirectCallback, MCPRedirectError>? in
                if result == nil { waiter = continuation }
                return result
            }
            if let ready { continuation.resume(with: ready.mapError { $0 as any Error }) }
        }
    }

    public func cancel() {
        lock.withLock { cancelled = true }
        if !ignoresCancel { finish(.failure(.cancelled), force: false) }
    }

    private func finish(_ outcome: Result<MCPRedirectCallback, MCPRedirectError>, force: Bool) {
        let waiting = lock.withLock { () -> CheckedContinuation<MCPRedirectCallback, any Error>? in
            guard result == nil || force else { return nil }
            result = outcome
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(with: outcome.mapError { $0 as any Error })
    }
}

/// A refresh token the fake authorization server issued: to which client, for which resource and scopes.
struct FakeRefreshGrant {
    var clientID: String
    var resource: String
    var scopes: [String]
}
