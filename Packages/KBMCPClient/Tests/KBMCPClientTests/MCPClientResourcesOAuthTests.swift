import Foundation
import KBMCPServer
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// Resources and skills go through the same authorized transport as tool calls (BACKLOG 91 (b)): over the in-process HTTP
/// fake, never the network.
@Suite("MCP client resources over OAuth")
struct MCPClientResourcesOAuthTests {
    @Test("every resources and skills request carries the stored bearer token")
    func carriesTheToken() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        let token = try #require(await harness.tokens).accessToken
        let client = harness.client()
        let info = try await client.connect()
        #expect(info.declaresSkills && info.directoryRead)
        let before = fixture.mcpRequests.count
        _ = try await client.listResources()
        let read = try await client.readResource(FakeOAuthMCPServer.skillURI)
        #expect(read.items.first == .text(uri: FakeOAuthMCPServer.skillURI, mimeType: "text/markdown", text: FakeOAuthMCPServer.skillText))
        _ = try await client.listSkills()
        _ = try await client.getSkill(FakeOAuthMCPServer.skillURI)
        _ = try await client.readDirectory("skill://docs-guide")
        let sent = fixture.mcpRequests.dropFirst(before)
        let methods = sent.compactMap { FakeOAuthWorld.json($0.body)?["method"] as? String }
        #expect(methods == ["resources/list", "resources/read", "skills/list", "skills/get", "resources/directory/read"])
        #expect(sent.allSatisfy { $0.authorization == "Bearer \(token)" })
    }

    @Test("a 401 on resources/read refreshes the token as tools/call does, and the retried read returns the text")
    func refreshesOn401() async throws {
        var options = FakeAuthorizationServer.Options()
        options.rotateRefresh = true
        let fixture = FakeOAuthFixture(as: options)
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        let client = harness.client()
        try await client.connect()
        let first = try #require(await harness.tokens)
        fixture.ledger.revoke(first.accessToken)
        let read = try await client.readResource(FakeOAuthMCPServer.skillURI)
        #expect(read.items.first == .text(uri: FakeOAuthMCPServer.skillURI, mimeType: "text/markdown", text: FakeOAuthMCPServer.skillText))
        #expect(fixture.tokenRequests.filter { $0.form["grant_type"] == "refresh_token" }.count == 1)
        let second = try #require(await harness.tokens)
        #expect(fixture.mcpRequests.last?.authorization == "Bearer \(second.accessToken)")
    }

    @Test("with no token a resource read fails with the same sign-in-required error as a tool call")
    func signInRequired() async throws {
        var options = FakeAuthorizationServer.Options()
        options.issueRefresh = false
        let fixture = FakeOAuthFixture(as: options)
        let harness = try OAuthHarness(fixture)
        try await harness.signIn()
        let client = harness.client()
        try await client.connect()
        fixture.ledger.revokeAll()
        let read = await OAuthHarness.error { _ = try await client.readResource(FakeOAuthMCPServer.skillURI) }
        let call = await OAuthHarness.error { _ = try await client.callTool("search", arguments: [:]) }
        #expect(read == .authorizationRequired(server: "docs"))
        #expect(read == call)
    }
}
