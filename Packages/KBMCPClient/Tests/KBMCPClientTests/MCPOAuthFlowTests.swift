import CryptoKit
import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// The authorization request and its redirect: PKCE S256 with a fresh random verifier, a fresh random `state`, `resource` on
/// every request, the scope strategy, and the redirect's checks in order (`state`, RFC 9207 `iss`, then its error) before any
/// token request.
@Suite("MCP OAuth flow")
struct MCPOAuthFlowTests {
    private static let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    @Test("the challenge is S256 of the verifier the token request sends; the verifier is 43–128 unreserved characters; state is 16+ bytes")
    func pkce() async throws {
        let fixture = FakeOAuthFixture()
        try await OAuthHarness(fixture).signIn()
        let query = FakeOAuthWorld.query(try #require(fixture.openedURLs.first))
        let verifier = try #require(fixture.tokenRequests.first?.form["code_verifier"])
        #expect(query["code_challenge_method"] == "S256")
        #expect(query["code_challenge"] == base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))))
        #expect(!(query["code_challenge"] ?? "=").contains("="))
        #expect((43...128).contains(verifier.count))
        #expect(verifier.allSatisfy(Self.unreserved.contains))
        let state = try #require(query["state"])
        let padded = state.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - state.count % 4) % 4)
        #expect((Data(base64Encoded: padded)?.count ?? 0) >= 16)
    }

    @Test("twenty sign-ins give twenty distinct verifiers and twenty distinct states")
    func freshEachFlow() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        _ = await OAuthHarness.error { try await harness.connect() }
        for _ in 0..<20 { try await harness.auth.signIn() }
        let verifiers = Set(fixture.tokenRequests.compactMap { $0.form["code_verifier"] })
        let states = Set(fixture.openedURLs.compactMap { FakeOAuthWorld.query($0)["state"] })
        #expect(verifiers.count == 20)
        #expect(states.count == 20)
    }

    @Test("a token request with the wrong verifier is refused by the fake, and nothing is stored")
    func wrongVerifier() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        _ = await OAuthHarness.error { try await harness.connect() }
        let token = fixture.authServer.tokenEndpoint
        let world = fixture.world
        // Tamper with the verifier on its way to the authorization server: the fake's PKCE check refuses it.
        let tampering = TamperingHTTP(world) { request in
            guard request.url.map(FakeOAuthWorld.endpoint) == token, var body = request.httpBody.map({ String(decoding: $0, as: UTF8.self) })
            else { return request }
            body = body.replacingOccurrences(of: "code_verifier=", with: "code_verifier=x")
            var changed = request
            changed.httpBody = Data(body.utf8)
            return changed
        }
        let auth = MCPAuthorization(
            server: "docs", url: harness.url, identity: .test, http: tampering, store: harness.store, opener: fixture.opener, receiver: fixture.receiver,
            logDirectory: harness.logs
        )
        _ = await OAuthHarness.error { try await MCPClient(name: "docs", identity: .test, transport: .http(url: harness.url, headers: [:]),
                                                          logDirectory: harness.logs, http: tampering, auth: auth).connect() }
        let reason = OAuthHarness.reason(await OAuthHarness.error { try await auth.signIn() })
        #expect(reason.contains("invalid_grant"), "\(reason)")
        #expect(await harness.tokens == nil)
    }

    @Test("resource is the canonical URI on the authorization, code and refresh requests; redirect_uri is identical in both")
    func resourceEverywhere() async throws {
        var mcp = FakeOAuthMCPServer.Options(url: "https://mcp.example/tools/mcp")
        mcp.tools = ["search"]
        let fixture = FakeOAuthFixture(mcp: mcp)
        let clock = Clock()
        let harness = try OAuthHarness(fixture, url: "HTTPS://MCP.EXAMPLE:443/tools/mcp", now: { clock.now })
        try await harness.signIn()
        clock.advance(7200)
        _ = try await harness.client().listTools()
        let authorization = FakeOAuthWorld.query(try #require(fixture.openedURLs.first))
        #expect(authorization["resource"] == "https://mcp.example/tools/mcp")
        let grants = fixture.tokenRequests.map(\.form)
        #expect(grants.map { $0["grant_type"] } == ["authorization_code", "refresh_token"])
        #expect(grants.allSatisfy { $0["resource"] == "https://mcp.example/tools/mcp" })
        #expect(grants[0]["redirect_uri"] == authorization["redirect_uri"])
    }

    @Test("the scope: the challenge's, else the resource's scopes_supported, else none; offline_access only when the server lists it")
    func scopes() async throws {
        func scope(challenge: String?, supported: [String], asScopes: [String]) async throws -> String? {
            var mcp = FakeOAuthMCPServer.Options()
            mcp.challengeScope = challenge
            mcp.scopesSupported = supported
            var options = FakeAuthorizationServer.Options()
            options.scopesSupported = asScopes
            let fixture = FakeOAuthFixture(as: options, mcp: mcp)
            try await OAuthHarness(fixture).signIn()
            return FakeOAuthWorld.query(try #require(fixture.openedURLs.first))["scope"]
        }
        #expect(try await scope(challenge: "a b", supported: ["x"], asScopes: []) == "a b")
        #expect(try await scope(challenge: nil, supported: ["x"], asScopes: []) == "x")
        #expect(try await scope(challenge: nil, supported: [], asScopes: []) == nil)
        #expect(try await scope(challenge: "a", supported: [], asScopes: ["a", "offline_access"]) == "a offline_access")
        #expect(try await scope(challenge: nil, supported: [], asScopes: ["offline_access"]) == "offline_access")
    }

    @Test("offline_access the authorization server does not list is dropped, from the challenge or the resource's scopes_supported")
    func unlistedOfflineAccessDropped() async throws {
        func scope(challenge: String?, supported: [String], asScopes: [String]) async throws -> String? {
            var mcp = FakeOAuthMCPServer.Options()
            mcp.challengeScope = challenge
            mcp.scopesSupported = supported
            var options = FakeAuthorizationServer.Options()
            options.scopesSupported = asScopes
            let fixture = FakeOAuthFixture(as: options, mcp: mcp)
            try await OAuthHarness(fixture).signIn()
            return FakeOAuthWorld.query(try #require(fixture.openedURLs.first))["scope"]
        }
        #expect(try await scope(challenge: "a offline_access", supported: [], asScopes: []) == "a")
        #expect(try await scope(challenge: "a offline_access", supported: [], asScopes: ["a"]) == "a")
        #expect(try await scope(challenge: nil, supported: ["x", "offline_access"], asScopes: []) == "x")
        #expect(try await scope(challenge: "offline_access", supported: [], asScopes: []) == nil)
        #expect(try await scope(challenge: "a offline_access", supported: [], asScopes: ["offline_access"]) == "a offline_access")
    }

    // MARK: - The redirect's checks

    /// Sign in with the fake authorization server's `iss` behavior; whether a token request was made and the result.
    private func signIn(issSupported: Bool?, mode: FakeAuthorizationServer.IssMode) async throws -> (tokenRequested: Bool, error: MCPClientError?) {
        var options = FakeAuthorizationServer.Options()
        options.issMode = mode
        if let issSupported { options.metadataOverrides = ["authorization_response_iss_parameter_supported": issSupported] }
        let fixture = FakeOAuthFixture(as: options)
        let harness = try OAuthHarness(fixture)
        _ = await OAuthHarness.error { try await harness.connect() }
        let error = await OAuthHarness.error { try await harness.auth.signIn() }
        if error == nil { #expect(try await harness.connect().map(\.name) == ["search"]) }
        return (!fixture.tokenRequests.isEmpty, error)
    }

    @Test("iss with the server supporting it: match proceeds, a mismatch or none is refused before any token request")
    func issSupported() async throws {
        let match = try await signIn(issSupported: true, mode: .match)
        #expect(match.tokenRequested && match.error == nil)
        let mismatch = try await signIn(issSupported: true, mode: .value("https://evil.example"))
        #expect(!mismatch.tokenRequested)
        #expect(OAuthHarness.reason(mismatch.error).contains("iss mismatch"))
        let absent = try await signIn(issSupported: true, mode: .absent)
        #expect(!absent.tokenRequested)
        #expect(OAuthHarness.reason(absent.error).contains("has no iss"))
    }

    @Test("iss with the server not supporting it (false or unsaid): match and none proceed, a mismatch is refused")
    func issNotSupported() async throws {
        for supported in [false, nil] as [Bool?] {
            let match = try await signIn(issSupported: supported, mode: .match)
            #expect(match.tokenRequested && match.error == nil)
            let mismatch = try await signIn(issSupported: supported, mode: .value("https://evil.example"))
            #expect(!mismatch.tokenRequested)
            #expect(OAuthHarness.reason(mismatch.error).contains("iss mismatch"))
            let absent = try await signIn(issSupported: supported, mode: .absent)
            #expect(absent.tokenRequested && absent.error == nil)
        }
    }

    @Test("an iss differing only by case or a trailing slash is refused (an exact comparison)")
    func issExact() async throws {
        for value in ["https://AUTH.example", "https://auth.example/"] {
            let outcome = try await signIn(issSupported: true, mode: .value(value))
            #expect(!outcome.tokenRequested, "\(value)")
        }
    }

    /// Sign in delivering `query` (built from the real authorization request's state) as the callback.
    private func callback(
        _ build: @escaping @Sendable (_ state: String) -> [String: String], issSupported: Bool = true
    ) async throws -> (FakeOAuthFixture, MCPClientError?) {
        var options = FakeAuthorizationServer.Options()
        options.issSupported = issSupported
        let fixture = FakeOAuthFixture(as: options)
        fixture.holdCallbacks = true
        let harness = try OAuthHarness(fixture)
        _ = await OAuthHarness.error { try await harness.connect() }
        let task = Task { await OAuthHarness.error { try await harness.auth.signIn() } }
        while fixture.openedURLs.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let state = FakeOAuthWorld.query(fixture.openedURLs[0])["state"] ?? ""
        fixture.receiver.latest?.deliver(build(state))
        return (fixture, await task.value)
    }

    @Test("a missing or wrong state means no token request")
    func stateChecked() async throws {
        let (missing, missingError) = try await callback { _ in ["code": "code-1", "iss": "https://auth.example"] }
        #expect(missing.tokenRequests.isEmpty)
        #expect(OAuthHarness.reason(missingError).contains("state"))
        let (wrong, wrongError) = try await callback { _ in ["code": "code-1", "state": "nope", "iss": "https://auth.example"] }
        #expect(wrong.tokenRequests.isEmpty)
        #expect(OAuthHarness.reason(wrongError).contains("state"))
    }

    @Test("an error callback with a mismatched iss says iss mismatch and never shows its text; with the right iss it shows the error")
    func errorCallbacks() async throws {
        let (_, forged) = try await callback { state in
            ["error": "access_denied", "error_description": "Nope", "state": state, "iss": "https://evil.example"]
        }
        let forgedText = forged?.localizedDescription ?? ""
        #expect(forgedText.contains("iss mismatch"))
        #expect(!forgedText.contains("Nope"))
        #expect(!forgedText.contains("access_denied"))
        let (fixture, real) = try await callback { state in
            ["error": "access_denied", "error_description": "Nope", "state": state, "iss": "https://auth.example"]
        }
        #expect(real?.localizedDescription.contains("access_denied") == true)
        #expect(fixture.tokenRequests.isEmpty)
    }
}

/// An `MCPAuthHTTP` that changes each request before the fake world sees it.
struct TamperingHTTP: MCPAuthHTTP {
    let world: FakeOAuthWorld
    let change: @Sendable (URLRequest) -> URLRequest

    init(_ world: FakeOAuthWorld, change: @escaping @Sendable (URLRequest) -> URLRequest) {
        self.world = world
        self.change = change
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await world.send(change(request))
    }
}

/// A clock a test moves on.
final class Clock: @unchecked Sendable {
    // Unchecked: every access holds `lock`.
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date { lock.withLock { current } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { current += seconds }
    }
}
