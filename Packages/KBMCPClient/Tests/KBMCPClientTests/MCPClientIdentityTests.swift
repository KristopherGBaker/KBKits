import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// The app's identity reaches every place the module names an app: `initialize`'s `clientInfo`, the CIMD `client_id` and its
/// document, the registration's `client_name`, the OAuth messages and the page the browser shows after sign-in. Two
/// identities that differ in every field, with all six fields distinct within each, so a value dropped back to a fixed one or
/// wired to another field fails.
@Suite("MCP client identity")
struct MCPClientIdentityTests {
    static let alpha = MCPClientIdentity(
        clientInfoName: "AlphaInfo", clientInfoVersion: "7.1", clientIDMetadataDocumentURL: "https://alpha.example/cimd.json",
        metadataDocumentClientName: "AlphaCIMD", registrationClientName: "AlphaReg", displayName: "Alpha Display"
    )
    static let beta = MCPClientIdentity(
        clientInfoName: "BetaInfo", clientInfoVersion: "8.2", clientIDMetadataDocumentURL: "https://beta.example/cimd.json",
        metadataDocumentClientName: "BetaCIMD", registrationClientName: "BetaReg", displayName: "Beta Display"
    )
    static let identities = [alpha, beta]

    private static func fields(_ identity: MCPClientIdentity) -> [String] {
        [
            identity.clientInfoName, identity.clientInfoVersion, identity.clientIDMetadataDocumentURL,
            identity.metadataDocumentClientName, identity.registrationClientName, identity.displayName
        ]
    }

    @Test("the two identities differ in every field, and each one's fields are distinct")
    func distinct() {
        for (a, b) in zip(Self.fields(Self.alpha), Self.fields(Self.beta)) { #expect(a != b) }
        for identity in Self.identities { #expect(Set(Self.fields(identity)).count == 6) }
    }

    // MARK: - a. initialize

    @Test("initialize sends the identity's clientInfo name and version", arguments: identities)
    func clientInfo(_ identity: MCPClientIdentity) async throws {
        let folder = try FakeMCPServer.temporaryFolder("identity")
        let requestLog = folder.appendingPathComponent("requests.log")
        let client = MCPClient(
            name: "id", identity: identity, transport: try FakeMCPServer.transport(["--id", "id", "--request-log", requestLog.path]),
            logDirectory: folder.appendingPathComponent("logs"),
            options: MCPClientOptions(connectTimeout: .seconds(20), requestTimeout: .seconds(20))
        )
        try await client.connect()
        await client.close()
        let line = try #require(FakeMCPServer.requests(requestLog).first { $0.hasPrefix("initialize ") })
        let params = try #require(FakeOAuthWorld.json(Data(line.dropFirst("initialize ".count).utf8)))
        let info = try #require(params["clientInfo"] as? [String: Any])
        #expect(info["name"] as? String == identity.clientInfoName)
        #expect(info["version"] as? String == identity.clientInfoVersion)
    }

    // MARK: - b, c. The Client ID Metadata Document

    @Test("a CIMD sign-in's authorization request sends the identity's metadata document URL as client_id", arguments: identities)
    func metadataDocumentClientID(_ identity: MCPClientIdentity) async throws {
        var options = FakeAuthorizationServer.Options()
        options.cimd = true
        options.cimdClientID = identity.clientIDMetadataDocumentURL
        let fixture = FakeOAuthFixture(as: options)
        let harness = try OAuthHarness(fixture, identity: identity)
        _ = await OAuthHarness.error { try await harness.connect() }
        let error = await OAuthHarness.error { try await harness.auth.signIn() }
        let opened = try #require(fixture.openedURLs.first)
        #expect(FakeOAuthWorld.query(opened)["client_id"] == identity.clientIDMetadataDocumentURL)
        #expect(error == nil, "\(String(describing: error))")
        #expect(fixture.registrationRequests.isEmpty)
    }

    @Test("the rendered metadata document's client_name is the identity's CIMD client name", arguments: identities)
    func metadataDocumentClientName(_ identity: MCPClientIdentity) throws {
        let document = try #require(try JSONSerialization.jsonObject(with: MCPClientMetadataDocument.json(for: identity)) as? [String: Any])
        #expect(document["client_name"] as? String == identity.metadataDocumentClientName)
    }

    @Test("the rendered metadata document's client_id is the identity's metadata document URL", arguments: identities)
    func metadataDocumentID(_ identity: MCPClientIdentity) throws {
        let document = try #require(try JSONSerialization.jsonObject(with: MCPClientMetadataDocument.json(for: identity)) as? [String: Any])
        #expect(document["client_id"] as? String == identity.clientIDMetadataDocumentURL)
    }

    // MARK: - d, e, f, g. Registration and the OAuth messages

    @Test("a dynamic registration's client_name is the identity's registration name, not its CIMD name", arguments: identities)
    func registrationName(_ identity: MCPClientIdentity) async throws {
        let fixture = FakeOAuthFixture()
        try await OAuthHarness(fixture, identity: identity).signIn()
        let request = try #require(fixture.registrationRequests.first)
        let body = try #require(FakeOAuthWorld.json(request.body))
        #expect(body["client_name"] as? String == identity.registrationClientName)
        #expect(body["client_name"] as? String != identity.metadataDocumentClientName)
    }

    @Test("the server's log says it is registering the identity's display name", arguments: identities)
    func registeringLogLine(_ identity: MCPClientIdentity) async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture, identity: identity)
        try await harness.signIn()
        let log = harness.logText
        let expected = "registering \(identity.displayName) at"
        #expect(log.contains(expected))
    }

    @Test("a refused registration's error names the identity's display name", arguments: identities)
    func refusedRegistration(_ identity: MCPClientIdentity) async throws {
        var options = FakeAuthorizationServer.Options()
        options.registrationError = .json(["error": "invalid_client_metadata"], status: 400)
        let harness = try OAuthHarness(FakeOAuthFixture(as: options), identity: identity)
        _ = await OAuthHarness.error { try await harness.connect() }
        let reason = OAuthHarness.reason(await OAuthHarness.error { try await harness.auth.signIn() })
        let expected = "refused to register \(identity.displayName)"
        #expect(reason.contains(expected))
    }

    @Test("with no metadata document and no registration endpoint, the error names the identity's display name", arguments: identities)
    func noWayToRegister(_ identity: MCPClientIdentity) async throws {
        var options = FakeAuthorizationServer.Options()
        options.registration = false
        let harness = try OAuthHarness(FakeOAuthFixture(as: options), identity: identity)
        _ = await OAuthHarness.error { try await harness.connect() }
        let reason = OAuthHarness.reason(await OAuthHarness.error { try await harness.auth.signIn() })
        let expected = "no way for \(identity.displayName) to register"
        #expect(reason.contains(expected))
    }

    // MARK: - h. The page after sign-in

    /// The page the real loopback listener answered the browser's redirect with, during an `MCPAuthorization` sign-in.
    private func redirectPage(_ identity: MCPClientIdentity) async throws -> String {
        let fixture = FakeOAuthFixture()
        let page = PageCapture()
        fixture.deliverOverHTTP = { url in
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            if let (data, _) = try? await session.data(from: url) { await page.keep(String(decoding: data, as: UTF8.self)) }
        }
        try await OAuthHarness(fixture, receiver: LoopbackRedirectReceiver(), identity: identity).signIn()
        return try #require(await page.text)
    }

    /// The text of the first `<tag>…</tag>` in `html`.
    private func element(_ tag: String, in html: String) -> String? {
        guard let open = html.range(of: "<\(tag)>"), let close = html.range(of: "</\(tag)>", range: open.upperBound..<html.endIndex) else {
            return nil
        }
        return String(html[open.upperBound..<close.lowerBound])
    }

    @Test("the redirect page's title is the identity's display name", arguments: identities)
    func redirectPageTitle(_ identity: MCPClientIdentity) async throws {
        let title = try #require(element("title", in: try await redirectPage(identity)))
        #expect(title.contains(identity.displayName))
    }

    @Test("the redirect page's heading is the identity's display name", arguments: identities)
    func redirectPageHeading(_ identity: MCPClientIdentity) async throws {
        let heading = try #require(element("h1", in: try await redirectPage(identity)))
        #expect(heading.contains(identity.displayName))
    }

    @Test("the redirect page's text says to go back to the identity's display name", arguments: identities)
    func redirectPageBody(_ identity: MCPClientIdentity) async throws {
        let text = try #require(element("p", in: try await redirectPage(identity)))
        let expected = "go back to \(identity.displayName)."
        #expect(text.contains(expected))
    }

    @Test("a sign-in starts its redirect receiver with the identity's display name", arguments: identities)
    func receiverDisplayName(_ identity: MCPClientIdentity) async throws {
        let fixture = FakeOAuthFixture()
        try await OAuthHarness(fixture, identity: identity).signIn()
        #expect(fixture.receiver.displayNames == [identity.displayName])
    }

    @Test("a display name is escaped on the redirect page")
    func escapedDisplayName() async throws {
        var identity = Self.alpha
        identity.displayName = "A & <B>"
        let html = try await redirectPage(identity)
        #expect(element("title", in: html) == "A &amp; &lt;B&gt;")
        #expect(!html.contains("<B>"))
    }
}

extension MCPClientIdentity: CustomTestStringConvertible {
    public var testDescription: String { displayName }
}

/// The page one delivery fetched.
private actor PageCapture {
    private(set) var text: String?

    func keep(_ text: String) {
        self.text = text
    }
}
