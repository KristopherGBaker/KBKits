import Foundation
import Testing
@testable import KBMCPServer

@Suite struct ToolContentTests {
    let nonce = UUID().uuidString

    private struct Boom: LocalizedError {
        var errorDescription: String? { "boom-content" }
    }

    private func imageTool(_ png: Data) -> MCPTool {
        MCPTool(name: "shot", title: "Shot", description: "Text and an image.", inputSchema: [:], readOnly: true) { _ in
            [.text("t-\(nonce)"), .image(data: png, mimeType: "image/png")]
        }
    }

    /// Checks a `tools/call` reply carries exactly the text block and the PNG block.
    static func expectImageReply(_ reply: MCPValue, nonce: String, png: Data) throws {
        let result = try #require(reply["result"])
        #expect(result["isError"] == .bool(false))
        let content = try #require(result["content"]?.arrayValue)
        try #require(content.count == 2)
        #expect(content[0] == ["type": "text", "text": .string("t-\(nonce)")])
        let image = try #require(content[1].objectValue)
        #expect(Set(image.keys) == ["type", "data", "mimeType"])
        #expect(image["type"] == "image")
        #expect(image["mimeType"] == "image/png")
        let data = try #require(image["data"]?.stringValue)
        #expect(Data(base64Encoded: data) == png)
    }

    @Test func pngFixtureIsARealPNGWithHighBytes() throws {
        let png = try pngFixture()
        #expect(png.count >= 64)
        #expect(png.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(png.contains { $0 >= 0x80 })
    }

    @Test func imageBlocksRoundTripThroughTheHandler() async throws {
        let png = try pngFixture()
        let handler = makeHandler(nonce: nonce, tools: [imageTool(png)])
        let reply = try await rpc(handler, try request("tools/call", ["name": "shot"]))
        try Self.expectImageReply(reply, nonce: nonce, png: png)
    }

    @Test func textOnlyResultIsUnchanged() async throws {
        let msg = "m-\(UUID().uuidString)"
        let reply = try await rpc(
            makeHandler(nonce: nonce),
            try request("tools/call", ["name": "echo", "arguments": ["msg": .string(msg)]])
        )
        let result = try #require(reply["result"])
        #expect(try sortedJSON(result) == #"{"content":[{"text":""# + "\(nonce):\(msg)" + #"","type":"text"}],"isError":false}"#)
    }

    @Test func contentToolErrorsAreTextResults() async throws {
        let handler = makeHandler(nonce: nonce, tools: [
            MCPTool(name: "typed", title: "T", description: "d", inputSchema: [:]) { (_: MCPValue) -> [MCPContent] in
                throw MCPToolError("x")
            },
            MCPTool(name: "other", title: "O", description: "d", inputSchema: [:]) { (_: MCPValue) -> [MCPContent] in
                throw Boom()
            }
        ])
        let typed = try await rpc(handler, try request("tools/call", ["name": "typed"]))
        #expect(typed["result"]?["content"] == [["type": "text", "text": "x"]])
        #expect(typed["result"]?["isError"] == .bool(true))
        #expect(typed["error"] == nil)
        let other = try await rpc(handler, try request("tools/call", ["name": "other"]))
        #expect(other["result"]?["content"] == [["type": "text", "text": "Tool failed: boom-content"]])
        #expect(other["result"]?["isError"] == .bool(true))
    }

    @Test func handlerPropertyKeepsItsTypeForBothForms() async throws {
        let png = try pngFixture()
        let legacy: @Sendable (MCPValue) async throws -> MCPValue = echoTool(nonce: nonce).handler
        #expect(try await legacy(["msg": "hi"]) == .string("\(nonce):hi"))
        #expect(try await echoTool(nonce: nonce).contentHandler(["msg": "hi"]) == [.text("\(nonce):hi")])
        let blocks = try await imageTool(png).handler([:])
        #expect(blocks == [
            ["type": "text", "text": .string("t-\(nonce)")],
            ["type": "image", "data": .string(png.base64EncodedString()), "mimeType": "image/png"]
        ])
    }

    @Test func imageBlocksRoundTripOverLoopbackHTTP() async throws {
        let png = try pngFixture()
        let token = "tok-\(nonce)"
        let (server, port) = try await runningServer(makeHandler(nonce: nonce, tools: [imageTool(png)]), token: token)
        defer { server.stop() }
        let reply = try await overHTTP(port: port, token: token)(try request("tools/call", ["name": "shot"]))
        try Self.expectImageReply(reply, nonce: nonce, png: png)
    }
}
