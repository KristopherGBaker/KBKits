import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// A token store whose saves of the tokens item can be held until released (a Keychain write that completes late).
final class HoldingTokenStore: MCPTokenStore, @unchecked Sendable {
    // Unchecked: every access holds `lock`.
    let inner = InMemoryMCPTokenStore()
    private let lock = NSLock()
    private var holding = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var pendingSaves: Int { lock.withLock { waiting.count } }

    func holdTokenSaves() {
        lock.withLock { holding = true }
    }

    func releaseTokenSaves() {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding = false
            defer { waiting = [] }
            return waiting
        }
        for continuation in resumed { continuation.resume() }
    }

    /// Items whose saves the store refuses (returns false, keeps nothing), as a Keychain write can fail.
    var refusing: Set<MCPAuthItem> {
        get { lock.withLock { refused } }
        set { lock.withLock { refused = newValue } }
    }

    private var refused: Set<MCPAuthItem> = []
    private var heldLoads: [CheckedContinuation<Void, Never>] = []
    private var loadHeld: MCPAuthItem?

    var pendingLoads: Int { lock.withLock { heldLoads.count } }

    /// Loads of `item` wait until `releaseLoads()`.
    func holdLoads(of item: MCPAuthItem) {
        lock.withLock { loadHeld = item }
    }

    func releaseLoads() {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            loadHeld = nil
            defer { heldLoads = [] }
            return heldLoads
        }
        for continuation in resumed { continuation.resume() }
    }

    func load(_ item: MCPAuthItem, server: String) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let wait = lock.withLock { () -> Bool in
                guard loadHeld == item else { return false }
                heldLoads.append(continuation)
                return true
            }
            if !wait { continuation.resume() }
        }
        return await inner.load(item, server: server)
    }

    @discardableResult
    func save(_ value: String, _ item: MCPAuthItem, server: String) async -> Bool {
        if refusing.contains(item) { return false }
        if item == .tokens {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let wait = lock.withLock { () -> Bool in
                    guard holding else { return false }
                    waiting.append(continuation)
                    return true
                }
                if !wait { continuation.resume() }
            }
        }
        return await inner.save(value, item, server: server)
    }

    func delete(_ item: MCPAuthItem, server: String) async {
        await inner.delete(item, server: server)
    }
}

/// The OAuth suites' common steps: a client and its `MCPAuthorization` over a `FakeOAuthFixture` (fake authorization server,
/// fake MCP server, fake receiver and opener), each test with its own fixture, store and log folder.
struct OAuthHarness {
    let fixture: FakeOAuthFixture
    let store: InMemoryMCPTokenStore
    let logs: URL
    let auth: MCPAuthorization
    let url: String

    init(
        _ fixture: FakeOAuthFixture = FakeOAuthFixture(), url: String? = nil, client: MCPServerConfig.OAuthClient? = nil,
        store: InMemoryMCPTokenStore = InMemoryMCPTokenStore(), now: @escaping @Sendable () -> Date = { Date() }, server: String = "docs",
        holding: HoldingTokenStore? = nil, receiver: (any MCPRedirectReceiver)? = nil, identity: MCPClientIdentity = .test
    ) throws {
        self.fixture = fixture
        self.store = holding?.inner ?? store
        self.url = url ?? fixture.mcp.options.url
        logs = try FakeMCPServer.temporaryFolder("oauth-logs")
        auth = MCPAuthorization(
            server: server, url: self.url, identity: identity, client: client, http: fixture.world, store: holding ?? store,
            opener: fixture.opener, receiver: receiver ?? fixture.receiver, logDirectory: logs, now: now
        )
    }

    func client(headers: [String: String] = [:], url: String? = nil) -> MCPClient {
        MCPClient(
            name: "docs", identity: auth.identity, transport: .http(url: url ?? self.url, headers: headers), logDirectory: logs,
            options: MCPClientOptions(connectTimeout: .seconds(10), requestTimeout: .seconds(10)), http: fixture.world, auth: auth
        )
    }

    /// Connect and list the tools.
    @discardableResult
    func connect() async throws -> [MCPToolInfo] {
        let client = client()
        try await client.connect()
        return try await client.listTools()
    }

    /// Connect expecting the server to ask for sign-in, then sign in, then connect again.
    @discardableResult
    func signIn() async throws -> [MCPToolInfo] {
        let error = await OAuthHarness.error { try await connect() }
        #expect(error == .authorizationRequired(server: "docs"), "got \(String(describing: error))")
        try await auth.signIn()
        return try await connect()
    }

    var tokens: MCPOAuthTokens? {
        get async { MCPOAuthTokens.decode(await store.load(.tokens, server: "docs")) }
    }

    var logText: String {
        (try? String(contentsOf: MCPServerLog.url(directory: logs, server: "docs"), encoding: .utf8)) ?? ""
    }

    /// The MCP client error `body` throws, nil when it does not throw one.
    static func error(_ body: () async throws -> Void) async -> MCPClientError? {
        do {
            try await body()
            return nil
        } catch let error as MCPClientError {
            return error
        } catch {
            Issue.record("expected an MCPClientError, got \(error)")
            return nil
        }
    }

    /// The reason of an `authorization` error.
    static func reason(_ error: MCPClientError?) -> String {
        if case let .authorization(_, reason)? = error { return reason }
        return "not an authorization error: \(String(describing: error))"
    }
}
