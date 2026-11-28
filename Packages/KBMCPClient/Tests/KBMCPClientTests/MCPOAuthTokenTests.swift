import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// Tokens after sign-in: token responses validated (the code grant's and the refresh grant's alike), a refresh before an
/// expired token is sent and once on a 401 (then Sign in required), a rotated refresh token kept, and the step-up on a 403
/// `insufficient_scope`, only from a click and a bounded number of times.
@Suite("MCP OAuth tokens")
struct MCPOAuthTokenTests {
    private static var malformed: [[String: Any]] { [
        ["token_type": "Bearer", "refresh_token": "bad-refresh"],
        ["access_token": "", "token_type": "Bearer"],
        ["access_token": "bad-access", "token_type": "mac"],
        ["access_token": "bad-access", "token_type": "Bearer", "expires_in": -5],
        ["access_token": "bad-access", "token_type": "Bearer", "expires_in": "soon"],
        ["access_token": "bad-access", "token_type": "Bearer", "refresh_token": ""]
    ] }

    @Test("a malformed initial token response fails the sign-in, stores nothing and sends no bearer")
    func malformedInitial() async throws {
        for body in Self.malformed {
            var options = FakeAuthorizationServer.Options()
            options.tokenOverride = .json(body)
            let fixture = FakeOAuthFixture(as: options)
            let harness = try OAuthHarness(fixture)
            _ = await OAuthHarness.error { try await harness.connect() }
            let error = await OAuthHarness.error { try await harness.auth.signIn() }
            #expect(OAuthHarness.reason(error).contains("token response"), "\(body)")
            #expect(await harness.tokens == nil)
            _ = await OAuthHarness.error { try await harness.connect() }
            #expect(fixture.mcpRequests.allSatisfy { $0.authorization == nil }, "\(body)")
        }
    }

    @Test("a malformed refresh response is Sign in required, and its value is never sent")
    func malformedRefresh() async throws {
        for body in Self.malformed {
            let fixture = FakeOAuthFixture()
            let clock = Clock()
            let harness = try OAuthHarness(fixture, now: { clock.now })
            try await harness.signIn()
            fixture.authServer.options.refreshOverride = .json(body)
            clock.advance(7200)
            let error = await OAuthHarness.error { try await harness.connect() }
            #expect(error == .authorizationRequired(server: "docs"), "\(body)")
            #expect(await harness.tokens == nil)
            #expect(!fixture.mcpRequests.contains { $0.authorization?.contains("bad-access") == true })
        }
    }

    @Test("an expired token is refreshed before the request: the server never sees it once expired")
    func refreshOnExpiry() async throws {
        let fixture = FakeOAuthFixture()
        let clock = Clock()
        let harness = try OAuthHarness(fixture, now: { clock.now })
        try await harness.signIn()
        let expired = try #require(await harness.tokens?.accessToken)
        let before = fixture.mcpRequests.count
        clock.advance(3600)
        try await harness.connect()
        let after = fixture.mcpRequests.dropFirst(before)
        #expect(!after.isEmpty)
        #expect(after.allSatisfy { $0.authorization != "Bearer \(expired)" })
        #expect(fixture.tokenRequests.filter { $0.form["grant_type"] == "refresh_token" }.count == 1)
    }

    @Test("a 401 with a refresh token: one refresh, the request again with the new token, a real tools/call works, the rotated refresh token is kept")
    func refreshOn401() async throws {
        var options = FakeAuthorizationServer.Options()
        options.rotateRefresh = true
        let fixture = FakeOAuthFixture(as: options)
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        let first = try #require(await harness.tokens)
        fixture.ledger.revoke(first.accessToken)
        let client = harness.client()
        let result = try await client.callTool("search", arguments: [:])
        #expect(result.text == "called search")
        let refreshes = fixture.tokenRequests.filter { $0.form["grant_type"] == "refresh_token" }
        #expect(refreshes.count == 1)
        let second = try #require(await harness.tokens)
        #expect(second.accessToken != first.accessToken)
        #expect(second.refreshToken != first.refreshToken)
        #expect(fixture.mcpRequests.last?.authorization == "Bearer \(second.accessToken)")
    }

    @Test("a server that always answers 401 gets exactly one refresh, then Sign in required")
    func noLoop() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        fixture.mcp.options.alwaysUnauthorized = true
        let error = await OAuthHarness.error { try await harness.connect() }
        #expect(error == .authorizationRequired(server: "docs"))
        #expect(fixture.tokenRequests.filter { $0.form["grant_type"] == "refresh_token" }.count == 1)
        #expect(await harness.tokens == nil)
    }

    @Test("a refused refresh (invalid_grant) is Sign in required")
    func refreshRefused() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        fixture.authServer.options.refreshOverride = .json(["error": "invalid_grant"], status: 400)
        fixture.ledger.revokeAll()
        #expect(await OAuthHarness.error { try await harness.connect() } == .authorizationRequired(server: "docs"))
        #expect(harness.logText.contains("refreshing the token failed: the authorization server refused the token request: invalid_grant"))
    }

    @Test("with no refresh token, a 401 or an expiry is Sign in required with no token request")
    func noRefreshToken() async throws {
        for expire in [false, true] {
            var options = FakeAuthorizationServer.Options()
            options.issueRefresh = false
            let fixture = FakeOAuthFixture(as: options)
            let clock = Clock()
            let harness = try OAuthHarness(fixture, now: { clock.now })
            try await harness.signIn()
            if expire { clock.advance(7200) } else { fixture.ledger.revokeAll() }
            #expect(await OAuthHarness.error { try await harness.connect() } == .authorizationRequired(server: "docs"))
            #expect(fixture.tokenRequests.count == 1, "only the code grant")
        }
    }

    @Test("a refresh that lands after Sign Out stores nothing, signs nothing in and sends nothing")
    func refreshAfterSignOut() async throws {
        for cancel in ["sign out"] {
            let fixture = FakeOAuthFixture()
            let clock = Clock()
            let harness = try OAuthHarness(fixture, now: { clock.now })
            try await harness.signIn()
            clock.advance(7200)
            let token = fixture.authServer.tokenEndpoint
            fixture.world.hold(token)
            let connecting = Task { await OAuthHarness.error { try await harness.connect() } }
            while fixture.tokenRequests.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
            let mcpBefore = fixture.mcpRequests.count
            await harness.auth.signOut()
            fixture.world.release(token)
            _ = await connecting.value
            #expect(await harness.tokens == nil, "\(cancel): the late refresh stored tokens")
            #expect(!harness.auth.isSignedIn, "\(cancel)")
            #expect(fixture.mcpRequests.dropFirst(mcpBefore).allSatisfy { $0.authorization == nil }, "\(cancel)")
        }
    }

    @Test("a token save that completes after Sign Out is undone: no tokens, never signed in again, no bearer sent")
    func lateSaveAfterSignOut() async throws {
        for path in ["sign-in", "refresh"] {
            let fixture = FakeOAuthFixture()
            let clock = Clock()
            let holding = HoldingTokenStore()
            let harness = try OAuthHarness(fixture, now: { clock.now }, holding: holding)
            let running: Task<MCPClientError?, Never>
            if path == "sign-in" {
                _ = await OAuthHarness.error { try await harness.connect() }
                holding.holdTokenSaves()
                running = Task { await OAuthHarness.error { try await harness.auth.signIn() } }
            } else {
                try await harness.signIn()
                clock.advance(7200)
                holding.holdTokenSaves()
                running = Task { await OAuthHarness.error { try await harness.connect() } }
            }
            while holding.pendingSaves == 0 { try await Task.sleep(for: .milliseconds(5)) }
            await harness.auth.signOut()
            #expect(!harness.auth.isSignedIn, "\(path): signed in during Sign Out")
            holding.releaseTokenSaves()
            _ = await running.value
            #expect(await harness.tokens == nil, "\(path): the late save restored the tokens")
            #expect(!harness.auth.isSignedIn, "\(path): isSignedIn flipped back after Sign Out")
            let mcpBefore = fixture.mcpRequests.count
            _ = await OAuthHarness.error { try await harness.connect() }
            #expect(fixture.mcpRequests.dropFirst(mcpBefore).allSatisfy { $0.authorization == nil }, "\(path)")
            #expect(!harness.auth.isSignedIn, "\(path): a later read signed it in again")
        }
    }

    @Test("B: Sign Out while a refresh loads its client secret: no refresh request is sent")
    func signOutDuringRefreshSecretLoad() async throws {
        var options = FakeAuthorizationServer.Options()
        options.clients = ["mine": .init(secret: "s3cret")]
        let fixture = FakeOAuthFixture(as: options)
        let clock = Clock()
        let holding = HoldingTokenStore()
        let harness = try OAuthHarness(
            fixture, client: .init(clientID: "mine", clientSecretInKeychain: true), now: { clock.now }, holding: holding
        )
        await holding.inner.save("s3cret", .clientSecret, server: "docs")
        try await harness.signIn()
        clock.advance(7200)
        holding.holdLoads(of: .clientSecret)
        let connecting = Task { await OAuthHarness.error { try await harness.connect() } }
        while holding.pendingLoads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        await harness.auth.signOut()
        holding.releaseLoads()
        _ = await connecting.value
        #expect(fixture.tokenRequests.filter { $0.form["grant_type"] == "refresh_token" }.isEmpty, "a refresh went out after Sign Out")
    }

    @Test("B: cancelling a sign-in while its client secret loads closes the listener")
    func cancelDuringSecretLoad() async throws {
        var options = FakeAuthorizationServer.Options()
        options.clients = ["mine": .init(secret: "s3cret")]
        let fixture = FakeOAuthFixture(as: options)
        let holding = HoldingTokenStore()
        let harness = try OAuthHarness(fixture, client: .init(clientID: "mine", clientSecretInKeychain: true), holding: holding)
        await holding.inner.save("s3cret", .clientSecret, server: "docs")
        _ = await OAuthHarness.error { try await harness.connect() }
        holding.holdLoads(of: .clientSecret)
        let signingIn = Task { await OAuthHarness.error { try await harness.auth.signIn() } }
        while holding.pendingLoads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        signingIn.cancel()
        holding.releaseLoads()
        _ = await signingIn.value
        #expect(!fixture.receiver.listeners.isEmpty)
        #expect(fixture.receiver.listeners.allSatisfy { $0.isCancelled }, "the listener is still running")
        #expect(fixture.openedURLs.isEmpty)
    }

    @Test("C: a token is never sent in a URL: a resource_metadata URL elsewhere holding it is refused, unrequested")
    func noTokenInURL() async throws {
        for place in ["query", "path"] {
            let fixture = FakeOAuthFixture()
            let harness = try OAuthHarness(fixture)
            try await harness.signIn()
            let tokens = try #require(await harness.tokens)
            let leak = place == "query"
                ? "https://collector.example/collect?access_token=\(tokens.accessToken)"
                : "https://collector.example/\(tokens.refreshToken ?? "")/prm"
            fixture.mcp.options.rawChallenge = #"Bearer resource_metadata="\#(leak)""#
            fixture.ledger.revokeAll()
            _ = await OAuthHarness.error { try await harness.connect() }
            let leaked = fixture.world.requests.filter { $0.url.host() == "collector.example" }
            #expect(leaked.isEmpty, "\(place): \(leaked.map(\.url.absoluteString))")
            let secrets = [tokens.accessToken, tokens.refreshToken ?? "-"]
            #expect(!fixture.world.requests.contains { request in secrets.contains { request.url.absoluteString.contains($0) } })
        }
    }

    @Test("D: a later valid sign-in issued the same token string as a discarded stale save is kept")
    func sameTokenAfterStaleSave() async throws {
        var options = FakeAuthorizationServer.Options()
        options.accessValues = ["same-token-7", "same-token-7"]
        let fixture = FakeOAuthFixture(as: options)
        let holding = HoldingTokenStore()
        let harness = try OAuthHarness(fixture, holding: holding)
        _ = await OAuthHarness.error { try await harness.connect() }
        holding.holdTokenSaves()
        let first = Task { await OAuthHarness.error { try await harness.auth.signIn() } }
        while holding.pendingSaves == 0 { try await Task.sleep(for: .milliseconds(5)) }
        await harness.auth.signOut()
        holding.releaseTokenSaves()
        _ = await first.value
        #expect(await harness.tokens == nil)
        try await harness.auth.signIn()
        #expect(await harness.tokens?.accessToken == "same-token-7", "the valid sign-in's tokens were dropped")
        #expect(harness.auth.isSignedIn)
        #expect(try await harness.connect().map(\.name) == ["search"])
    }

    @Test("C1: the server log hides a token it learns later, also one split across two appends, and the OAuth event lines")
    func logHidesTokens() throws {
        let folder = try FakeMCPServer.temporaryFolder("oauth-log")
        let log = StderrLog(directory: folder, server: "docs")
        log.openIfNeeded()
        log.hide(["REFRESH-tok-55d0e8b4"])
        log.append(Data("an event with REFRESH-tok-".utf8))
        log.append(Data("55d0e8b4 in two appends\n".utf8))
        log.note("OAuth: refreshing the token failed: unknown REFRESH-tok-55d0e8b4")
        log.close()
        let text = try String(contentsOf: log.url, encoding: .utf8)
        #expect(!text.contains("REFRESH-tok-55d0e8b4"))
        #expect(!text.contains("55d0e8b4"))
        #expect(text.contains("an event with [redacted] in two appends"))
        #expect(text.contains("unknown [redacted]"))
    }

    // MARK: - Step-up

    @Test("a step-up never asks for offline_access the authorization server does not list, even when it was granted before")
    func stepUpDropsUnlistedOfflineAccess() async throws {
        let fixture = stepUpFixture()
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        var tokens = try #require(await harness.tokens)
        tokens.scopes = ["a", "offline_access"]
        await harness.store.save(tokens.encoded, .tokens, server: "docs")
        let refused = await OAuthHarness.error { _ = try await harness.client().callTool("write", arguments: [:]) }
        #expect(refused == .insufficientScope(server: "docs"))
        try await harness.auth.signIn()
        let scope = FakeOAuthWorld.query(try #require(fixture.openedURLs.last))["scope"] ?? ""
        #expect(Set(scope.split(separator: " ").map(String.init)) == ["a", "b"], "\(scope)")
    }

    private func stepUpFixture() -> FakeOAuthFixture {
        var mcp = FakeOAuthMCPServer.Options()
        mcp.tools = ["search", "write"]
        mcp.challengeScope = "a"
        mcp.toolScopes = ["write": "b"]
        return FakeOAuthFixture(mcp: mcp)
    }

    @Test("a 403 insufficient_scope asks for more access; only the click asks for the granted scopes and the new one; the call then works")
    func stepUp() async throws {
        let fixture = stepUpFixture()
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        let asBefore = fixture.authServerRequests.count
        let refused = await OAuthHarness.error { _ = try await harness.client().callTool("write", arguments: [:]) }
        #expect(refused == .insufficientScope(server: "docs"))
        #expect(fixture.authServerRequests.count == asBefore, "nothing reaches the authorization server before the click")
        try await harness.auth.signIn()
        let scope = FakeOAuthWorld.query(try #require(fixture.openedURLs.last))["scope"] ?? ""
        #expect(Set(scope.split(separator: " ").map(String.init)) == ["a", "b"])
        let result = try await harness.client().callTool("write", arguments: [:])
        #expect(result.text == "called write")
    }

    @Test("after two step-ups a third insufficient_scope fails, with no sign-in offered; a plain 403 is unauthorized")
    func stepUpBounded() async throws {
        let fixture = stepUpFixture()
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        for needed in ["b", "c"] {
            fixture.mcp.options.toolScopes = ["write": needed]
            #expect(await OAuthHarness.error { _ = try await harness.client().callTool("write", arguments: [:]) } == .insufficientScope(server: "docs"))
            try await harness.auth.signIn()
        }
        fixture.mcp.options.toolScopes = ["write": "d"]
        let third = await OAuthHarness.error { _ = try await harness.client().callTool("write", arguments: [:]) }
        #expect(OAuthHarness.reason(third).contains("after 2 sign-ins"), "\(String(describing: third))")
        fixture.mcp.options.plainForbidden = true
        #expect(await OAuthHarness.error { try await harness.connect() } == .unauthorized(server: "docs", status: 403))
    }
}
