import CryptoKit
import Foundation
import Testing
@testable import KBMCPServer

@Suite struct ResourceTests {
    let nonce = UUID().uuidString

    private func handler(count: Int = 7, pageSize: Int = 3) -> MCPRequestHandler {
        makeExtendedHandler(nonce: nonce, resources: memoryProvider(nonce: nonce, count: count), pageSize: pageSize)
    }

    // MARK: - resources/list

    @Test func listPaginatesEveryResourceOnceInOrder() async throws {
        let handler = handler()
        let pages = try await allPages("resources/list", send: direct(handler))
        let expected = (0..<7).map { "mem://\(nonce)/r\($0)" }
        #expect(uris(pages, key: "resources") == expected)
        #expect(pages.count == 3)
        let first = Set(uris([pages[0]], key: "resources"))
        #expect(first.count < expected.count)
        #expect(!Set(expected).isSubset(of: first))
        #expect(pages.dropLast().allSatisfy { $0["nextCursor"]?.stringValue != nil })
        #expect(pages.last?["nextCursor"] == nil)
        let entry = try #require(pages[0]["resources"]?.arrayValue?.first)
        #expect(entry == ["uri": .string("mem://\(nonce)/r0"), "name": "r0", "mimeType": "text/plain"])
    }

    @Test func listRejectsABogusCursor() async throws {
        let handler = handler()
        for cursor: MCPValue in ["bogus", 5, "a2JtY3A6OTk5"] {
            let reply = try await rpc(handler, try request("resources/list", ["cursor": cursor]))
            #expect(reply["error"]?["code"]?.intValue == -32602, "cursor \(cursor)")
            #expect(reply["result"] == nil)
        }
    }

    @Test func aSmallCatalogIsOnePageWithoutACursor() async throws {
        let reply = try await rpc(handler(count: 2, pageSize: 3), try request("resources/list"))
        #expect(reply["result"]?["resources"]?.arrayValue?.count == 2)
        #expect(reply["result"]?["nextCursor"] == nil)
    }

    // MARK: - resources/read

    @Test func readReturnsTextContents() async throws {
        let uri = "mem://\(nonce)/r2"
        let reply = try await rpc(handler(), try request("resources/read", ["uri": .string(uri)]))
        let contents = try #require(reply["result"]?["contents"]?.arrayValue)
        #expect(contents.count == 1)
        #expect(contents[0] == ["uri": .string(uri), "mimeType": "text/plain", "text": .string("text-2-\(nonce)")])
    }

    @Test func readReturnsBlobContents() async throws {
        let uri = "mem://\(nonce)/r3"
        let reply = try await rpc(handler(), try request("resources/read", ["uri": .string(uri)]))
        let content = try #require(reply["result"]?["contents"]?.arrayValue?.first?.objectValue)
        #expect(content["text"] == nil)
        #expect(content["uri"] == .string(uri))
        #expect(content["mimeType"] == "application/octet-stream")
        let blob = try #require(content["blob"]?.stringValue)
        #expect(Data(base64Encoded: blob) == blobBytes(3))
        #expect(String(data: blobBytes(3), encoding: .utf8) == nil)
        #expect(blobBytes(3) != blobBytes(1))
    }

    @Test func readOfAnUnknownURIIsInvalidParams() async throws {
        let uri = "mem://\(nonce)/nope"
        let reply = try await rpc(handler(), try request("resources/read", ["uri": .string(uri)]))
        #expect(reply["error"]?["code"]?.intValue == -32602)
        #expect(reply["error"]?["message"]?.stringValue == "Resource not found")
        #expect(reply["error"]?["data"]?["uri"] == .string(uri))
        #expect(reply["result"] == nil)
    }

    @Test func readWithoutAStringURIIsInvalidParams() async throws {
        let handler = handler()
        for params: MCPValue in [[:], ["uri": 7]] {
            let reply = try await rpc(handler, try request("resources/read", params))
            #expect(reply["error"]?["code"]?.intValue == -32602, "params \(params)")
            #expect(reply["result"] == nil)
        }
    }

    @Test func subscriptionsAndTemplatesAreNotImplemented() async throws {
        let handler = handler()
        for method in ["resources/subscribe", "resources/unsubscribe", "resources/templates/list"] {
            let reply = try await rpc(handler, try request(method, ["uri": "mem://x"]))
            #expect(reply["error"]?["code"]?.intValue == -32601, "\(method)")
        }
    }

    @Test func aThrowingProviderIsAnInternalError() async throws {
        let failing = MCPResourceProvider(list: { throw MCPToolError("list down") }, read: { _ in throw MCPToolError("read down") })
        let handler = makeExtendedHandler(nonce: nonce, resources: failing)
        let list = try await rpc(handler, try request("resources/list"))
        #expect(list["error"]?["code"]?.intValue == -32603)
        let read = try await rpc(handler, try request("resources/read", ["uri": "mem://a"]))
        #expect(read["error"]?["code"]?.intValue == -32603)
    }

    // MARK: - Capabilities

    private func capabilities(_ handler: MCPRequestHandler) async throws -> MCPValue {
        let reply = try await rpc(handler, try request("initialize", ["protocolVersion": "2025-06-18"]))
        return try #require(reply["result"]?["capabilities"])
    }

    @Test func capabilitiesDeclareExactlyWhatWasGiven() async throws {
        let toolsOnly = try await capabilities(makeExtendedHandler(nonce: nonce))
        #expect(toolsOnly == ["tools": ["listChanged": false]])

        let withProvider = try await capabilities(handler())
        #expect(keySet(withProvider) == ["tools", "resources"])
        #expect(withProvider["resources"]?["listChanged"] == .bool(false))
        #expect(withProvider["resources"]?["subscribe"] == .bool(false))
        #expect(withProvider["extensions"] == nil)

        let skills = try await capabilities(makeExtendedHandler(nonce: nonce, skills: [try GitWorkflow.skill()]))
        #expect(keySet(skills) == ["tools", "resources", "extensions"])
        #expect(skills["resources"]?["listChanged"] == .bool(false))
        #expect(skills["extensions"] == ["io.modelcontextprotocol/skills": [:]])

        let directory = try await capabilities(
            makeExtendedHandler(nonce: nonce, skills: [try GitWorkflow.skill()], directoryRead: true)
        )
        #expect(keySet(directory) == ["tools", "resources", "extensions"])
        #expect(directory["extensions"] == ["io.modelcontextprotocol/skills": ["directoryRead": true]])

        let directoryWithoutSkills = try await capabilities(makeExtendedHandler(nonce: nonce, directoryRead: true))
        #expect(directoryWithoutSkills == ["tools": ["listChanged": false]])
    }

    // MARK: - Provider and skills together

    @Test func providerAndSkillsCombine() async throws {
        let provider = MCPResourceProvider([
            (MCPResource(uri: "mem://\(nonce)/a", name: "a", mimeType: "text/plain"), .text("alpha-\(nonce)")),
            (MCPResource(uri: "mem://\(nonce)/b", name: "b", mimeType: "text/plain"), .text("beta-\(nonce)"))
        ])
        let handler = makeExtendedHandler(nonce: nonce, resources: provider, skills: [try GitWorkflow.skill()], pageSize: 1)
        let listed = uris(try await allPages("resources/list", send: direct(handler)), key: "resources")
        let expected = ["mem://\(nonce)/a", "mem://\(nonce)/b", GitWorkflow.uri, GitWorkflow.guideURI]
        #expect(listed.sorted() == expected.sorted())
        #expect(Set(listed).count == listed.count)

        let alpha = try await rpc(handler, try request("resources/read", ["uri": .string("mem://\(nonce)/b")]))
        #expect(alpha["result"]?["contents"]?.arrayValue?.first?["text"] == .string("beta-\(nonce)"))
        let guide = try await rpc(handler, try request("resources/read", ["uri": .string(GitWorkflow.guideURI)]))
        let text = try #require(guide["result"]?["contents"]?.arrayValue?.first?["text"]?.stringValue)
        #expect(sha256(Data(text.utf8)) == GitWorkflow.guideDigest)
        let neither = try await rpc(handler, try request("resources/read", ["uri": "mem://neither"]))
        #expect(neither["error"]?["code"]?.intValue == -32602)
        #expect(neither["result"] == nil)
    }

    // MARK: - Loopback HTTP

    @Test func resourcesOverLoopbackHTTP() async throws {
        let token = "tok-\(nonce)"
        let (server, port) = try await runningServer(handler(), token: token)
        defer { server.stop() }
        let send = overHTTP(port: port, token: token)
        let pages = try await allPages("resources/list", send: send)
        #expect(pages.count > 1)
        #expect(uris(pages, key: "resources") == (0..<7).map { "mem://\(nonce)/r\($0)" })

        let text = try await send(try request("resources/read", ["uri": .string("mem://\(nonce)/r4")]))
        #expect(text["result"]?["contents"]?.arrayValue?.first?["text"] == .string("text-4-\(nonce)"))
        let blob = try await send(try request("resources/read", ["uri": .string("mem://\(nonce)/r5")]))
        let encoded = try #require(blob["result"]?["contents"]?.arrayValue?.first?["blob"]?.stringValue)
        #expect(Data(base64Encoded: encoded) == blobBytes(5))
        let unknown = try await send(try request("resources/read", ["uri": "mem://unknown"]))
        #expect(unknown["error"]?["code"]?.intValue == -32602)
    }
}

/// `sha256:<hex>` computed in the test, independently of the library.
func sha256(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
