import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// The client a sign-in uses, in priority: the person's own (from the config), the app's Client ID Metadata Document, a
/// dynamic registration (as a native public client, kept per server and bound to the issuer and redirect), else a failure
/// naming the client ID field. And a pre-registered client's exact redirect URI, for servers that match it exactly.
@Suite("MCP OAuth registration")
struct MCPOAuthRegistrationTests {
    private func authorizationQuery(_ fixture: FakeOAuthFixture) -> [String: String] {
        fixture.openedURLs.last.map(FakeOAuthWorld.query) ?? [:]
    }

    @Test("the person's client ID wins over CIMD and registration; its Keychain secret goes to the token request per the auth method")
    func personsClientFirst() async throws {
        for methods in [nil, ["client_secret_post"]] as [[String]?] {
            var options = FakeAuthorizationServer.Options()
            options.cimd = true
            options.clients = ["mine": .init(secret: "s3cret")]
            options.tokenEndpointAuthMethods = methods
            let fixture = FakeOAuthFixture(as: options)
            let harness = try OAuthHarness(fixture, client: .init(clientID: "mine", clientSecretInKeychain: true))
            await harness.store.save("s3cret", .clientSecret, server: "docs")
            try await harness.signIn()
            #expect(authorizationQuery(fixture)["client_id"] == "mine")
            #expect(fixture.registrationRequests.isEmpty)
            let token = try #require(fixture.tokenRequests.first)
            if methods == nil {
                #expect(token.authorization == "Basic " + Data("mine:s3cret".utf8).base64EncodedString())
                #expect(token.form["client_secret"] == nil)
            } else {
                #expect(token.authorization == nil)
                #expect(token.form["client_id"] == "mine")
                #expect(token.form["client_secret"] == "s3cret")
            }
        }
    }

    @Test("with no client ID and CIMD support, the client_id is the app's metadata document URL, with no registration")
    func clientIDMetadataDocument() async throws {
        var options = FakeAuthorizationServer.Options()
        options.cimd = true
        let fixture = FakeOAuthFixture(as: options)
        try await OAuthHarness(fixture).signIn()
        #expect(authorizationQuery(fixture)["client_id"] == "https://client.test/oauth/client-metadata.json")
        #expect(fixture.registrationRequests.isEmpty)
    }

    @Test("with neither, one dynamic registration as a native client whose redirect_uris is the flow's redirect, and its client_id used")
    func dynamicRegistration() async throws {
        let fixture = FakeOAuthFixture()
        try await OAuthHarness(fixture).signIn()
        #expect(fixture.registrationRequests.count == 1)
        let body = try #require(FakeOAuthWorld.json(fixture.registrationRequests[0].body))
        let query = authorizationQuery(fixture)
        #expect(body["application_type"] as? String == "native")
        #expect(body["token_endpoint_auth_method"] as? String == "none")
        #expect(body["redirect_uris"] as? [String] == [query["redirect_uri"] ?? "?"])
        #expect(body["grant_types"] as? [String] == ["authorization_code", "refresh_token"])
        #expect(query["client_id"] == "dcr-1")
        #expect(fixture.tokenRequests.first?.form["client_id"] == "dcr-1")
    }

    @Test("with no way to register, sign-in fails naming the client ID field, and nothing is opened")
    func noWay() async throws {
        var options = FakeAuthorizationServer.Options()
        options.registration = false
        let fixture = FakeOAuthFixture(as: options)
        let harness = try OAuthHarness(fixture)
        _ = await OAuthHarness.error { try await harness.connect() }
        let reason = OAuthHarness.reason(await OAuthHarness.error { try await harness.auth.signIn() })
        #expect(reason.contains("OAuth client ID"), "\(reason)")
        #expect(fixture.openedURLs.isEmpty)
    }

    @Test("a dynamic registration is reused for the same issuer on its preferred port, and registered again when that port is taken")
    func dynamicReuse() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        let firstRedirect = authorizationQuery(fixture)["redirect_uri"]
        await harness.auth.signOut()
        try await harness.signIn()
        #expect(fixture.registrationRequests.count == 1)
        #expect(authorizationQuery(fixture)["redirect_uri"] == firstRedirect)
        let port = try #require(URLComponents(string: firstRedirect ?? "")?.port)
        #expect(fixture.receiver.policies.last == .preferred(UInt16(port)))

        fixture.receiver.take(UInt16(port))
        await harness.auth.signOut()
        try await harness.signIn()
        #expect(fixture.registrationRequests.count == 2)
        let newRedirect = authorizationQuery(fixture)["redirect_uri"]
        #expect(newRedirect != firstRedirect)
        let body = try #require(FakeOAuthWorld.json(fixture.registrationRequests[1].body))
        #expect(body["redirect_uris"] as? [String] == [newRedirect ?? "?"])
    }

    @Test("a new issuer gets a new registration, and nothing sent to it carries the old issuer's client_id")
    func dynamicIssuerChange() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        let oldClient = authorizationQuery(fixture)["client_id"] ?? "?"
        var otherOptions = FakeAuthorizationServer.Options(issuer: "https://login.other.example")
        otherOptions.registrationPrefix = "other"
        let other = fixture.addAuthorizationServer(otherOptions)
        fixture.mcp.options.authorizationServers = [other.issuer]
        fixture.ledger.revokeAll()
        // The server's 401 now names the other issuer: the tokens are dropped and the next sign-in registers there.
        let error = await OAuthHarness.error { try await harness.connect() }
        #expect(error == .authorizationRequired(server: "docs"))
        #expect(await harness.tokens == nil)
        try await harness.auth.signIn()
        let toOther = fixture.world.requests.filter { $0.url.host() == "login.other.example" }
        #expect(toOther.contains { $0.endpoint == other.registrationEndpoint })
        #expect(!toOther.contains { $0.text.contains(oldClient) || $0.url.absoluteString.contains(oldClient) })
        #expect(fixture.openedURLs.last.map(FakeOAuthWorld.query)?["client_id"] != oldClient)
    }

    @Test("the person's client is pinned to its first issuer: a new issuer fails naming the change, with nothing sent to its endpoints, until the pin is cleared")
    func pinnedIssuerChange() async throws {
        var options = FakeAuthorizationServer.Options()
        options.clients = ["mine": .init(secret: "s3cret")]
        let fixture = FakeOAuthFixture(as: options)
        let harness = try OAuthHarness(fixture, client: .init(clientID: "mine", clientSecretInKeychain: true))
        await harness.store.save("s3cret", .clientSecret, server: "docs")
        try await harness.signIn()
        #expect(MCPOAuthRegistration.decode(await harness.store.load(.registration, server: "docs"))?.issuer == "https://auth.example")

        var otherOptions = FakeAuthorizationServer.Options(issuer: "https://login.other.example")
        otherOptions.clients = ["mine": .init(secret: "s3cret")]
        let other = fixture.addAuthorizationServer(otherOptions)
        fixture.mcp.options.authorizationServers = [other.issuer]
        fixture.ledger.revokeAll()
        _ = await OAuthHarness.error { try await harness.connect() }
        let opened = fixture.openedURLs.count
        let reason = OAuthHarness.reason(await OAuthHarness.error { try await harness.auth.signIn() })
        #expect(reason.contains("changed from https://auth.example to https://login.other.example"), "\(reason)")
        #expect(fixture.world.requests(to: other.tokenEndpoint).isEmpty)
        #expect(fixture.openedURLs.count == opened)
        #expect(harness.auth.hasIssuerConflict)
        // Re-saving the client clears the pin (the manager deletes the registration item): the next sign-in goes ahead.
        await harness.store.delete(.registration, server: "docs")
        try await harness.auth.signIn()
        #expect(fixture.world.requests(to: other.tokenEndpoint).count == 1)
    }

    @Test("an issuer change while a sign-in waits cancels it: its late callback makes no token request and stores nothing")
    func issuerChangeCancelsPendingSignIn() async throws {
        for ignoresCancel in [false, true] {
            let fixture = FakeOAuthFixture()
            fixture.holdCallbacks = true
            fixture.receiver.ignoresCancel = ignoresCancel
            let harness = try OAuthHarness(fixture)
            #expect(await OAuthHarness.error { try await harness.connect() } == .authorizationRequired(server: "docs"))
            let signingIn = Task { await OAuthHarness.error { try await harness.auth.signIn() } }
            while fixture.openedURLs.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            let other = fixture.addAuthorizationServer(.init(issuer: "https://login.other.example"))
            fixture.mcp.options.authorizationServers = [other.issuer]
            // The server's next 401 names the other issuer.
            #expect(await OAuthHarness.error { try await harness.connect() } == .authorizationRequired(server: "docs"))
            fixture.releaseCallback()
            let error = await signingIn.value
            #expect(fixture.tokenRequests.isEmpty, "ignores cancel \(ignoresCancel): a token request went to the old issuer")
            #expect(await harness.tokens == nil, "ignores cancel \(ignoresCancel)")
            #expect(error != nil)
            if !ignoresCancel { #expect(fixture.receiver.latest?.isCancelled == true, "the listener was not cancelled") }
        }
    }

    @Test("a dynamic registration that answers after Sign Out is not kept, and the browser is not opened")
    func registrationAfterSignOut() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        _ = await OAuthHarness.error { try await harness.connect() }
        let endpoint = fixture.authServer.registrationEndpoint
        fixture.world.hold(endpoint)
        let signingIn = Task { await OAuthHarness.error { try await harness.auth.signIn() } }
        while fixture.registrationRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await harness.auth.signOut()
        fixture.world.release(endpoint)
        _ = await signingIn.value
        #expect(await harness.store.load(.registration, server: "docs") == nil, "the late registration was kept")
        #expect(fixture.openedURLs.isEmpty)
        #expect(fixture.tokenRequests.isEmpty)
    }

    @Test("a token, registration or pin save the store refuses fails the sign-in plainly; nothing is signed in, and no client credential goes to an unpinned issuer")
    func refusedSaves() async throws {
        for (refused, personsClient) in [(MCPAuthItem.tokens, false), (.registration, false), (.registration, true)] {
            var options = FakeAuthorizationServer.Options()
            options.clients = ["mine": .init(secret: "s3cret-basic")]
            let fixture = FakeOAuthFixture(as: options)
            let holding = HoldingTokenStore()
            let client = personsClient ? MCPServerConfig.OAuthClient(clientID: "mine", clientSecretInKeychain: true) : nil
            let harness = try OAuthHarness(fixture, client: client, holding: holding)
            await holding.inner.save("s3cret-basic", .clientSecret, server: "docs")
            holding.refusing = [refused]
            _ = await OAuthHarness.error { try await harness.connect() }
            let label = "\(refused) refused, person's client \(personsClient)"
            let error = await OAuthHarness.error { try await harness.auth.signIn() }
            #expect(OAuthHarness.reason(error).contains("did not save"), "\(label): \(String(describing: error))")
            let message = error?.localizedDescription ?? ""
            #expect(!message.contains("s3cret-basic"), "\(label)")
            #expect(!harness.auth.isSignedIn, "\(label): signed in with nothing saved")
            #expect(await harness.tokens == nil, "\(label)")
            if refused == .registration {
                #expect(fixture.openedURLs.isEmpty, "\(label): the browser opened")
                #expect(fixture.tokenRequests.isEmpty, "\(label): a client credential went to an issuer that is not pinned")
            }
        }
    }

    @Test("Sign Out while the client secret is loading: the browser is never opened and nothing is sent")
    func signOutDuringSecretLoad() async throws {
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
        await harness.auth.signOut()
        holding.releaseLoads()
        let error = await signingIn.value
        #expect(error != nil)
        #expect(fixture.openedURLs.isEmpty, "the browser opened after Sign Out")
        #expect(fixture.tokenRequests.isEmpty)
        #expect(fixture.receiver.listeners.allSatisfy { $0.isCancelled })
    }

    @Test("a refused dynamic registration fails with the server's error, and the browser is not opened")
    func registrationRefused() async throws {
        var options = FakeAuthorizationServer.Options()
        options.registrationError = .json(["error": "invalid_client_metadata", "error_description": "no"], status: 400)
        let fixture = FakeOAuthFixture(as: options)
        let harness = try OAuthHarness(fixture)
        _ = await OAuthHarness.error { try await harness.connect() }
        let reason = OAuthHarness.reason(await OAuthHarness.error { try await harness.auth.signIn() })
        #expect(reason.contains("invalid_client_metadata"), "\(reason)")
        #expect(fixture.openedURLs.isEmpty)
        var empty = FakeAuthorizationServer.Options()
        empty.registrationError = .json(["redirect_uris": ["x"]], status: 201)
        let second = FakeOAuthFixture(as: empty)
        let other = try OAuthHarness(second)
        _ = await OAuthHarness.error { try await other.connect() }
        #expect(OAuthHarness.reason(await OAuthHarness.error { try await other.auth.signIn() }).contains("refused to register"))
        #expect(second.openedURLs.isEmpty)
    }

    // MARK: - Exact redirect URIs

    private let exactURI = "http://127.0.0.1:47123/oauth/callback"

    private func exactFixture() -> FakeOAuthFixture {
        var options = FakeAuthorizationServer.Options()
        options.exactRedirect = true
        options.cimd = true
        options.registration = false
        options.clients = ["mine": .init(redirectURIs: [exactURI])]
        return FakeOAuthFixture(as: options)
    }

    @Test("a pre-registered client with its redirect URI listens exactly there and an exact-matching server accepts it")
    func exactPort() async throws {
        let fixture = exactFixture()
        let harness = try OAuthHarness(fixture, client: .init(clientID: "mine", redirectURI: exactURI))
        let tools = try await harness.signIn()
        #expect(tools.map(\.name) == ["search"])
        #expect(fixture.receiver.policies == [.exact(exactURI)])
        #expect(authorizationQuery(fixture)["redirect_uri"] == exactURI)
        #expect(fixture.tokenRequests.first?.form["redirect_uri"] == exactURI)
    }

    @Test("on the same exact-matching server, the portless CIMD redirect and an ephemeral port are both refused, and nothing is stored")
    func exactPortContrast() async throws {
        for client in [nil, MCPServerConfig.OAuthClient(clientID: "mine")] {
            let fixture = exactFixture()
            let harness = try OAuthHarness(fixture, client: client)
            _ = await OAuthHarness.error { try await harness.connect() }
            let reason = OAuthHarness.reason(await OAuthHarness.error { try await harness.auth.signIn() })
            #expect(reason.contains("invalid_request"), "\(reason)")
            #expect(fixture.tokenRequests.isEmpty)
            #expect(await harness.tokens == nil)
            #expect(fixture.receiver.policies == [.any])
        }
    }

    @Test("when the exact port is taken, sign-in fails naming it, the browser is not opened and no other port is tried")
    func exactPortTaken() async throws {
        let fixture = exactFixture()
        fixture.receiver.take(47123)
        let harness = try OAuthHarness(fixture, client: .init(clientID: "mine", redirectURI: exactURI))
        _ = await OAuthHarness.error { try await harness.connect() }
        let reason = OAuthHarness.reason(await OAuthHarness.error { try await harness.auth.signIn() })
        #expect(reason.contains("Port 47123 is in use"), "\(reason)")
        #expect(fixture.openedURLs.isEmpty)
        #expect(fixture.receiver.policies == [.exact(exactURI)])
    }
}
