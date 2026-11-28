import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// The never-pass-through rules, at the transport: a bearer only to the resource and issuer it was issued for, never across a
/// redirect, never to an authorization server, never in a URL; a refresh token only to its issuer's token endpoint; a fixed
/// Authorization header never enters OAuth. Two resources and two issuers in one fake world.
@Suite("MCP OAuth binding")
struct MCPOAuthBindingTests {
    private let resourceB = "https://b.example/mcp"

    @Test("after sign-in every request to A carries A's bearer")
    func bearerToA() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        let access = try #require(await harness.tokens?.accessToken)
        let client = harness.client()
        try await client.connect()
        _ = try await client.callTool("search", arguments: [:])
        let afterSignIn = fixture.mcpRequests.drop { $0.authorization == nil }
        #expect(afterSignIn.count >= 4)
        #expect(afterSignIn.allSatisfy { $0.authorization == "Bearer \(access)" })
    }

    @Test("a client for B, with A's tokens in its store, sends no Authorization")
    func noBearerToB() async throws {
        let fixture = FakeOAuthFixture()
        let a = try OAuthHarness(fixture)
        try await a.signIn()
        let serverB = FakeOAuthMCPServer(world: fixture.world, ledger: fixture.ledger, options: .init(url: resourceB))
        let b = try OAuthHarness(fixture, url: resourceB, store: a.store)
        let error = await OAuthHarness.error { try await b.connect() }
        #expect(error == .authorizationRequired(server: "docs"), "\(String(describing: error))")
        #expect(serverB.options.url == resourceB)
        let toB = fixture.world.requests(to: resourceB)
        #expect(!toB.isEmpty)
        #expect(toB.allSatisfy { $0.authorization == nil })
    }

    @Test("a transport for B handed A's authorization sends B no Authorization and fails closed, leaving A's tokens alone")
    func transportBoundToItsDestination() async throws {
        let fixture = FakeOAuthFixture()
        let a = try OAuthHarness(fixture)
        try await a.signIn()
        let tokens = try #require(await a.tokens)
        let serverB = FakeOAuthMCPServer(world: fixture.world, ledger: fixture.ledger, options: .init(url: resourceB))
        // B's fake would take A's token if it were sent: the test is the header, not B's answer.
        fixture.ledger.issue(tokens.accessToken, .init(resource: resourceB, scopes: [], issuer: "https://auth.example"))
        let before = fixture.world.requests.count
        let client = a.client(url: resourceB)
        let error = await OAuthHarness.error { try await client.connect() }
        let toB = fixture.world.requests(to: resourceB)
        #expect(!toB.isEmpty)
        #expect(toB.allSatisfy { $0.authorization == nil }, "\(toB.map { $0.authorization ?? "-" })")
        #expect(OAuthHarness.reason(error).contains("not the server"), "\(String(describing: error))")
        // Failing closed: no discovery, refresh or token request on B's answer, and A's tokens are kept.
        #expect(fixture.world.requests.dropFirst(before).allSatisfy { $0.endpoint == resourceB })
        #expect(await a.tokens == tokens)
        #expect(serverB.options.url == resourceB)
    }

    @Test("tokens whose issuer is not the server's current one are withheld, and dropped")
    func otherIssuerWithheld() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        #expect(await OAuthHarness.error { try await harness.connect() } == .authorizationRequired(server: "docs"))
        let foreign = MCPOAuthTokens(
            accessToken: "issuer-y-access", refreshToken: "issuer-y-refresh", expiresAt: nil, issuer: "https://login.other.example",
            resource: "https://mcp.example/tools/mcp", tokenEndpoint: "https://login.other.example/token", scopes: [], clientID: "y"
        )
        fixture.ledger.issue("issuer-y-access", .init(resource: "https://mcp.example/tools/mcp", scopes: [], issuer: "https://login.other.example"))
        await harness.store.save(foreign.encoded, .tokens, server: "docs")
        #expect(await OAuthHarness.error { try await harness.connect() } == .authorizationRequired(server: "docs"))
        #expect(!fixture.world.requests.contains { $0.authorization?.contains("issuer-y") == true || $0.text.contains("issuer-y") })
        #expect(await harness.tokens == nil)
    }

    @Test("a 307 from A to B is not followed with A's token, and the production client refuses a cross-resource redirect")
    func redirects() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        let serverB = FakeOAuthMCPServer(world: fixture.world, ledger: fixture.ledger, options: .init(url: resourceB))
        defer { withExtendedLifetime(serverB) {} }
        fixture.mcp.options.redirectTo = resourceB
        let error = await OAuthHarness.error { try await harness.connect() }
        guard case let .httpStatus(_, status, _)? = error else {
            Issue.record("expected an HTTP status error, got \(String(describing: error))")
            return
        }
        #expect(status == 307)
        #expect(fixture.world.requests(to: resourceB).isEmpty)

        var original = URLRequest(url: try #require(URL(string: "https://mcp.example/tools/mcp")))
        original.setValue("Bearer a-token", forHTTPHeaderField: "Authorization")
        var away = URLRequest(url: try #require(URL(string: resourceB)))
        away.setValue("Bearer a-token", forHTTPHeaderField: "Authorization")
        #expect(URLSessionAuthHTTP.redirect(from: original, to: away) == nil)
        let same = URLRequest(url: try #require(URL(string: "HTTPS://MCP.example:443/tools/mcp")))
        #expect(URLSessionAuthHTTP.redirect(from: original, to: same) == same)
    }

    @Test("no authorization server request carries a bearer; refreshes go only to the issuer's token endpoint; no URL holds a token")
    func neverPassedThrough() async throws {
        var options = FakeAuthorizationServer.Options()
        options.rotateRefresh = true
        let fixture = FakeOAuthFixture(as: options)
        let clock = Clock()
        let harness = try OAuthHarness(fixture, now: { clock.now })
        try await harness.signIn()
        clock.advance(7200)
        try await harness.connect()
        let tokens = try #require(await harness.tokens)
        #expect(fixture.authServerRequests.allSatisfy { !($0.authorization ?? "").hasPrefix("Bearer") })
        let refreshes = fixture.world.requests.filter { $0.form["grant_type"] == "refresh_token" }
        #expect(!refreshes.isEmpty)
        #expect(refreshes.allSatisfy { $0.endpoint == fixture.authServer.tokenEndpoint })
        let secrets = Set(harness.auth.knownSecrets + [tokens.accessToken, tokens.refreshToken ?? ""]).filter { !$0.isEmpty }
        #expect(secrets.count >= 4, "two access and two refresh tokens: \(secrets)")
        let urls = fixture.world.requests.map(\.url.absoluteString) + fixture.openedURLs.map(\.absoluteString)
        for secret in secrets { #expect(!urls.contains { $0.contains(secret) }, "\(secret)") }
        let metadata = fixture.world.requests.filter { $0.method == "GET" }
        #expect(metadata.allSatisfy { $0.authorization == nil })
    }

    @Test("a fixed Authorization header, plain in any case, never enters OAuth: 401 is unauthorized, nothing else is asked")
    func fixedHeader() async throws {
        for name in ["Authorization", "authorization", "AUTHORIZATION"] {
            let fixture = FakeOAuthFixture()
            let harness = try OAuthHarness(fixture)
            let client = harness.client(headers: [name: "Bearer fixed"])
            let error = await OAuthHarness.error { try await client.connect() }
            #expect(error == .unauthorized(server: "docs", status: 401), "\(name)")
            #expect(fixture.world.requests.allSatisfy { $0.endpoint == fixture.mcp.options.url })
            #expect(await harness.tokens == nil)
            #expect(fixture.openedURLs.isEmpty)
        }
    }
}
