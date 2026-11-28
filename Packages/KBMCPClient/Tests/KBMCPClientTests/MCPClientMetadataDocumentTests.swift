import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// The app's Client ID Metadata Document, as `MCPClientMetadataDocument.json(for:)` renders it for the app to host at its
/// identity's `clientIDMetadataDocumentURL`, against the client the code builds. (The app owns the hosted file; KBKits has
/// none, so the rendered document stands in for it.)
@Suite("MCP client metadata document")
struct MCPClientMetadataDocumentTests {
    private var document: [String: Any] {
        get throws {
            let data = MCPClientMetadataDocument.json(for: .test)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    @Test("its client_id is the URL the code sends, and its fields are what the CIMD client uses")
    func fields() throws {
        let document = try document
        #expect(document["client_id"] as? String == MCPClientIdentity.test.clientIDMetadataDocumentURL)
        #expect(document["client_id"] as? String == "https://client.test/oauth/client-metadata.json")
        #expect(document["token_endpoint_auth_method"] as? String == MCPClientMetadataDocument.tokenEndpointAuthMethod)
        #expect(document["grant_types"] as? [String] == MCPClientMetadataDocument.grantTypes)
        #expect(document["response_types"] as? [String] == MCPClientMetadataDocument.responseTypes)
        #expect(document["application_type"] as? String == MCPClientMetadataDocument.applicationType)
        #expect(document["client_name"] as? String == MCPClientIdentity.test.metadataDocumentClientName)
    }

    @Test("each redirect URI is the loopback listener's redirect without its port")
    func redirects() throws {
        // The listener's redirect is http://127.0.0.1:<port> and its callback path (no socket here: the listener's own suite
        // binds one).
        let portless = try #require(URLComponents(string: "http://127.0.0.1" + LoopbackRedirectListener.callbackPath))
        let uris = try #require(try document["redirect_uris"] as? [String])
        #expect(uris == [MCPClientMetadataDocument.redirectURI])
        for uri in uris {
            let components = try #require(URLComponents(string: uri))
            #expect(components.scheme == "http")
            #expect(components.host == "127.0.0.1")
            #expect(components.port == nil)
            #expect(components.path == "/oauth/callback")
            #expect(uri == portless.string)
        }
    }

    @Test("a CIMD sign-in sends that client_id, and a redirect on the same host and path")
    func usedBySignIn() async throws {
        var options = FakeAuthorizationServer.Options()
        options.cimd = true
        let fixture = FakeOAuthFixture(as: options)
        try await OAuthHarness(fixture).signIn()
        let query = FakeOAuthWorld.query(try #require(fixture.openedURLs.first))
        #expect(query["client_id"] == MCPClientIdentity.test.clientIDMetadataDocumentURL)
        var redirect = try #require(URLComponents(string: query["redirect_uri"] ?? ""))
        redirect.port = nil
        #expect(redirect.string == MCPClientMetadataDocument.redirectURI)
    }
}
