import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// Discovery on a 401 (the MCP authorization spec, 2026-07-28): the challenge's `resource_metadata` (authoritative), else the
/// RFC 9728 well-known URLs, then the authorization server's metadata by RFC 8414 and OpenID Connect in the spec's order,
/// each document validated, and a 2xx document that is invalid never skipped over. All over the in-process fakes.
@Suite("MCP OAuth discovery")
struct MCPOAuthDiscoveryTests {
    private let wellKnownPath = "https://mcp.example/.well-known/oauth-protected-resource/tools/mcp"
    private let wellKnownRoot = "https://mcp.example/.well-known/oauth-protected-resource"

    @Test("a 401 naming resource_metadata reads that URL and never the well-known ones")
    func headerPath() async throws {
        var mcp = FakeOAuthMCPServer.Options()
        mcp.resourceMetadataURL = "https://mcp.example/meta/prm.json"
        let harness = try OAuthHarness(FakeOAuthFixture(mcp: mcp))
        try await harness.signIn()
        let urls = harness.fixture.world.requests.map(\.endpoint)
        #expect(urls.contains("https://mcp.example/meta/prm.json"))
        #expect(!urls.contains(wellKnownPath))
        #expect(!urls.contains(wellKnownRoot))
    }

    @Test("with no header the well-known URLs are read in order: path-inserted, then (on 404) the root")
    func wellKnownOrder() async throws {
        var mcp = FakeOAuthMCPServer.Options()
        mcp.prmURLs = [wellKnownRoot]
        let harness = try OAuthHarness(FakeOAuthFixture(mcp: mcp))
        let error = await OAuthHarness.error { try await harness.connect() }
        #expect(error == .authorizationRequired(server: "docs"))
        let prm = harness.fixture.world.requests.map(\.endpoint).filter { $0.contains("oauth-protected-resource") }
        #expect(prm == [wellKnownPath, wellKnownRoot])
    }

    @Test("authorization server metadata for an issuer with a path: each of the three URLs, in order, stopping at the first that answers")
    func asOrderWithPath() async throws {
        let issuer = "https://auth.example/t1"
        let candidates = FakeAuthorizationServer.candidates(issuer)
        #expect(candidates == [
            "https://auth.example/.well-known/oauth-authorization-server/t1", "https://auth.example/.well-known/openid-configuration/t1",
            "https://auth.example/t1/.well-known/openid-configuration"
        ])
        for (index, answering) in candidates.enumerated() {
            var options = FakeAuthorizationServer.Options(issuer: issuer)
            options.metadataURLs = [answering]
            let harness = try OAuthHarness(FakeOAuthFixture(as: options, mcp: .init(authorizationServers: [issuer])))
            try await harness.signIn()
            let tried = harness.fixture.world.requests.map(\.endpoint).filter(candidates.contains)
            #expect(tried == Array(candidates[...index]), "answering at \(answering)")
        }
    }

    @Test("a pathless issuer: RFC 8414, then OpenID Connect, each proven by a fixture where only it answers")
    func asOrderPathless() async throws {
        let candidates = FakeAuthorizationServer.candidates("https://auth.example")
        #expect(candidates == ["https://auth.example/.well-known/oauth-authorization-server", "https://auth.example/.well-known/openid-configuration"])
        for (index, answering) in candidates.enumerated() {
            var options = FakeAuthorizationServer.Options()
            options.metadataURLs = [answering]
            let harness = try OAuthHarness(FakeOAuthFixture(as: options))
            try await harness.signIn()
            #expect(harness.fixture.world.requests.map(\.endpoint).filter(candidates.contains) == Array(candidates[...index]))
        }
    }

    /// Sign in over `fixture` (after the 401), expecting a failed sign-in with nothing opened and nothing sent to the
    /// authorization server but its metadata; the failure's reason.
    private func failedSignIn(_ fixture: FakeOAuthFixture) async throws -> String {
        let harness = try OAuthHarness(fixture)
        let first = await OAuthHarness.error { try await harness.connect() }
        let error: MCPClientError?
        if first == .authorizationRequired(server: "docs") {
            error = await OAuthHarness.error { try await harness.auth.signIn() }
        } else {
            error = first
        }
        #expect(fixture.openedURLs.isEmpty)
        #expect(fixture.tokenRequests.isEmpty)
        #expect(fixture.registrationRequests.isEmpty)
        #expect(await harness.tokens == nil)
        return OAuthHarness.reason(error)
    }

    @Test("metadata naming another issuer fails, a trailing slash included")
    func issuerMismatch() async throws {
        for stated in ["https://other.example", "https://auth.example/"] {
            var options = FakeAuthorizationServer.Options()
            options.metadataOverrides = ["issuer": stated]
            let reason = try await failedSignIn(FakeOAuthFixture(as: options))
            #expect(reason.contains("names the issuer \(stated)"), "\(reason)")
        }
    }

    @Test("protected resource metadata for another resource, or with no usable authorization server, fails before any authorization server request")
    func resourceNegatives() async throws {
        let cases: [(String, [String: Any])] = [
            ("is for", ["resource": "https://mcp.example/other", "authorization_servers": ["https://auth.example"]]),
            ("lists no authorization_servers", ["resource": "https://mcp.example/tools/mcp"]),
            ("lists no authorization_servers", ["resource": "https://mcp.example/tools/mcp", "authorization_servers": []]),
            ("not an https URL", ["resource": "https://mcp.example/tools/mcp", "authorization_servers": ["http://auth.example"]])
        ]
        for (expected, document) in cases {
            let fixture = FakeOAuthFixture()
            let body = FakeOAuthWorld.Response.json(document)
            fixture.world.route(wellKnownPath) { _ in body }
            let reason = try await failedSignIn(fixture)
            #expect(reason.contains(expected), "\(reason)")
            #expect(fixture.authServerRequests.isEmpty, "\(document)")
        }
    }

    @Test("authorization server metadata missing an endpoint, with a non-https one, or without S256 fails")
    func metadataNegatives() async throws {
        let cases: [(String, [String: Any])] = [
            ("has no authorization_endpoint", ["authorization_endpoint": NSNull()]),
            ("has no token_endpoint", ["token_endpoint": NSNull()]),
            ("authorization_endpoint that is not an https URL", ["authorization_endpoint": "http://auth.example/authorize"]),
            ("token_endpoint that is not an https URL", ["token_endpoint": "http://auth.example/token"]),
            ("S256", ["code_challenge_methods_supported": ["plain"]]),
            ("S256", ["code_challenge_methods_supported": NSNull()])
        ]
        for (expected, overrides) in cases {
            var options = FakeAuthorizationServer.Options()
            options.metadataOverrides = overrides
            let reason = try await failedSignIn(FakeOAuthFixture(as: options))
            #expect(reason.contains(expected), "\(reason)")
        }
    }

    @Test("a server URL with a fragment, or not http(s), fails with no request at all")
    func invalidURL() async throws {
        for url in ["https://mcp.example/tools/mcp#frag", "ftp://mcp.example/tools/mcp", "/tools/mcp"] {
            let harness = try OAuthHarness(url: url)
            let connect = await OAuthHarness.error { try await harness.connect() }
            guard case let .unreachable(_, reason)? = connect else {
                Issue.record("\(url): \(String(describing: connect))")
                continue
            }
            #expect(!reason.isEmpty)
            let signIn = await OAuthHarness.error { try await harness.auth.signIn() }
            #expect(OAuthHarness.reason(signIn).contains("\(url)") || OAuthHarness.reason(signIn).contains("URL"))
            #expect(harness.fixture.world.requests.isEmpty, "\(url)")
            #expect(harness.fixture.openedURLs.isEmpty)
        }
    }

    @Test("a 2xx that is not valid metadata ends discovery: the next well-known URL and the next metadata URL are never read")
    func invalidNeverFallsThrough() async throws {
        let fixture = FakeOAuthFixture(mcp: { var mcp = FakeOAuthMCPServer.Options(); mcp.prmURLs = [wellKnownRoot]; return mcp }())
        fixture.world.route(wellKnownPath) { _ in .text("<html>not json</html>") }
        let reason = try await failedSignIn(fixture)
        #expect(reason.contains("not a JSON object"), "\(reason)")
        #expect(fixture.world.requests(to: wellKnownRoot).isEmpty)

        var options = FakeAuthorizationServer.Options()
        let candidates = FakeAuthorizationServer.candidates(options.issuer)
        options.metadataURLs = [candidates[1]]
        let second = FakeOAuthFixture(as: options)
        second.world.route(candidates[0]) { _ in .json([String: Any]()) }
        let asReason = try await failedSignIn(second)
        #expect(asReason.contains("has no issuer"), "\(asReason)")
        #expect(second.world.requests(to: candidates[1]).isEmpty)
    }

    @Test("a resource_metadata URL that answers 404 fails, with no well-known request")
    func headerAuthoritative() async throws {
        var mcp = FakeOAuthMCPServer.Options()
        mcp.resourceMetadataURL = "https://mcp.example/meta/prm.json"
        mcp.prmURLs = [wellKnownPath, wellKnownRoot]
        let fixture = FakeOAuthFixture(mcp: mcp)
        let reason = try await failedSignIn(fixture)
        #expect(reason.contains("answered HTTP 404"), "\(reason)")
        #expect(fixture.world.requests(to: wellKnownPath).isEmpty)
        #expect(fixture.world.requests(to: wellKnownRoot).isEmpty)
    }

    @Test("WWW-Authenticate auth-params per RFC 9110: whitespace around =, quoted strings with escapes, any letter case, other schemes")
    func challengeParsing() {
        let metadata = "https://mcp.example/meta/prm.json"
        let cases: [(String, MCPBearerChallenge?)] = [
            (#"Bearer resource_metadata = "\#(metadata)" , scope = "a b""#, .init(resourceMetadata: metadata, scope: "a b")),
            (#"Bearer   resource_metadata="\#(metadata)",scope="a b""#, .init(resourceMetadata: metadata, scope: "a b")),
            (#"BEARER Resource_Metadata="\#(metadata)", SCOPE=read"#, .init(resourceMetadata: metadata, scope: "read")),
            (#"Bearer error="insufficient_scope", scope="a \"b\"", error_description="x, y""#,
             .init(scope: #"a "b""#, error: "insufficient_scope")),
            (#"Basic realm="r", charset="UTF-8", Bearer scope="x""#, .init(scope: "x")),
            (#"Basic YWxhZGRpbjpvcGVuc2VzYW1l==, Bearer resource_metadata="\#(metadata)""#, .init(resourceMetadata: metadata)),
            (#"Bearer resource_metadata="""#, .init(resourceMetadata: "")),
            (#"Bearer"#, .init()),
            (#"Basic realm="r""#, nil)
        ]
        for (header, expected) in cases {
            #expect(MCPBearerChallenge.parse(header) == expected, "\(header)")
        }
    }

    @Test("an explicit resource_metadata, empty or not a URL, is authoritative: discovery fails with no well-known request")
    func explicitResourceMetadataAuthoritative() async throws {
        for raw in [#"Bearer resource_metadata="""#, #"Bearer resource_metadata = "not a url""#, #"Bearer resource_metadata=ftp://x/prm"#] {
            var mcp = FakeOAuthMCPServer.Options()
            mcp.rawChallenge = raw
            mcp.prmURLs = [wellKnownPath, wellKnownRoot]
            let fixture = FakeOAuthFixture(mcp: mcp)
            let reason = try await failedSignIn(fixture)
            #expect(reason.contains("resource_metadata"), "\(raw): \(reason)")
            #expect(fixture.world.requests(to: wellKnownPath).isEmpty, "\(raw)")
            #expect(fixture.world.requests(to: wellKnownRoot).isEmpty, "\(raw)")
        }
        // Whitespace around `=` still names the header's URL, and its scope is asked for.
        var mcp = FakeOAuthMCPServer.Options()
        mcp.resourceMetadataURL = "https://mcp.example/meta/prm.json"
        mcp.rawChallenge = #"Bearer resource_metadata = "https://mcp.example/meta/prm.json" , scope = "a b""#
        let fixture = FakeOAuthFixture(mcp: mcp)
        try await OAuthHarness(fixture).signIn()
        #expect(!fixture.world.requests(to: "https://mcp.example/meta/prm.json").isEmpty)
        #expect(fixture.world.requests(to: wellKnownPath).isEmpty)
        #expect(FakeOAuthWorld.query(try #require(fixture.openedURLs.first))["scope"] == "a b")
    }

    @Test("the canonical URI lowercases the scheme and host, drops a default port and keeps the path")
    func canonical() throws {
        #expect(try MCPCanonicalURI.canonical("HTTPS://MCP.Example:443/Tools/MCP") == "https://mcp.example/Tools/MCP")
        #expect(try MCPCanonicalURI.canonical("http://mcp.example:80/") == "http://mcp.example/")
        #expect(try MCPCanonicalURI.canonical("https://mcp.example:8443/mcp") == "https://mcp.example:8443/mcp")
        #expect(throws: MCPCanonicalURI.Invalid.self) { try MCPCanonicalURI.canonical("https://mcp.example/mcp#x") }
        #expect(throws: MCPCanonicalURI.Invalid.self) { try MCPCanonicalURI.canonical("mailto:a@b.c") }
    }
}
