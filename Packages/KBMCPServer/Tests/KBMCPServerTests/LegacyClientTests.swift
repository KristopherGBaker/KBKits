import Foundation
import Testing
@testable import KBMCPServer

/// A client that negotiates `2025-06-18` (or older) sees what it saw before resources and skills.
@Suite struct LegacyClientTests {
    let nonce = UUID().uuidString
    var token: String { "tok-\(nonce)" }

    static let newMethods = ["resources/list", "resources/read", "skills/list", "skills/get", "resources/directory/read"]

    private func expectLegacyServer(_ send: Send) async throws {
        for version in ["2025-06-18", "2025-03-26", "2024-11-05"] {
            let reply = try await send(try request("initialize", ["protocolVersion": .string(version)]))
            let result = try #require(reply["result"])
            #expect(keySet(result) == ["protocolVersion", "capabilities", "serverInfo", "instructions"])
            #expect(result["protocolVersion"] == .string(version))
            #expect(result["capabilities"] == ["tools": ["listChanged": false]])
            #expect(result["serverInfo"] == ["name": .string("srv-\(nonce)"), "version": .string("v-\(nonce)")])
            #expect(result["instructions"] == .string("ins-\(nonce)"))
        }
        for method in Self.newMethods {
            let reply = try await send(try request(method, ["uri": "skill://git-workflow/SKILL.md"]))
            #expect(reply["error"]?["code"]?.intValue == -32601, "\(method)")
            #expect(reply["error"]?["message"]?.stringValue == "Method not found: \(method)")
        }
    }

    @Test func versionsAreUnchanged() {
        #expect(MCPRequestHandler.supportedProtocolVersions == ["2025-06-18", "2025-03-26", "2024-11-05"])
    }

    @Test func aToolOnlyServerAnswersAsBefore() async throws {
        try await expectLegacyServer(direct(makeHandler(nonce: nonce)))
        try await expectLegacyServer(direct(makeExtendedHandler(nonce: nonce)))
    }

    @Test func aToolOnlyServerAnswersAsBeforeOverLoopbackHTTP() async throws {
        let (server, port) = try await runningServer(makeHandler(nonce: nonce), token: token)
        defer { server.stop() }
        try await expectLegacyServer(overHTTP(port: port, token: token))
    }

    @Test func aSkillsServerStillNegotiatesTheLegacyVersionOverLoopbackHTTP() async throws {
        let handler = makeExtendedHandler(nonce: nonce, skills: [try GitWorkflow.skill()])
        let (server, port) = try await runningServer(handler, token: token)
        defer { server.stop() }
        let send = overHTTP(port: port, token: token)
        let initialize = try await send(try request("initialize", ["protocolVersion": "2025-06-18"]))
        #expect(initialize["result"]?["protocolVersion"] == "2025-06-18")
        #expect(initialize["result"]?["capabilities"]?["tools"] == ["listChanged": false])
        #expect(initialize["result"]?["resultType"] == nil)
        let list = try await send(try request("skills/list", id: 2))
        #expect(uris([try #require(list["result"])], key: "skills") == [GitWorkflow.uri])
        #expect(list["result"]?["resultType"] == nil)
        let tools = try await send(try request("tools/list", id: 3))
        #expect(tools["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } == ["echo"])
    }
}
