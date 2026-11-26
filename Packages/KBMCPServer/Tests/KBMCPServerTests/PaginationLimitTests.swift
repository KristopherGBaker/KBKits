import Foundation
import Testing
@testable import KBMCPServer

/// Page sizes and cursors at the edges of `Int` never trap: the page size is clamped, and any cursor
/// the handler did not issue is `-32602`.
@Suite struct PaginationLimitTests {
    let nonce = UUID().uuidString

    private func cursor(_ text: String) -> MCPValue {
        .string(Data(text.utf8).base64EncodedString())
    }

    private func handlers(pageSize: Int) throws -> [(method: String, params: MCPValue, key: String, handler: MCPRequestHandler)] {
        let skills = try ["a", "b", "c"].map { name in
            try MCPSkill(path: name, frontmatter: ["name": .string(name), "description": "d"], files: [
                "SKILL.md": Data("# \(name)".utf8), "x.md": Data("x".utf8), "y.md": Data("y".utf8)
            ])
        }
        let resources = makeExtendedHandler(nonce: nonce, resources: memoryProvider(nonce: nonce, count: 3), pageSize: pageSize)
        let skillsHandler = makeExtendedHandler(nonce: nonce, skills: skills, directoryRead: true, pageSize: pageSize)
        return [
            ("resources/list", [:], "resources", resources),
            ("skills/list", [:], "skills", skillsHandler),
            ("resources/directory/read", ["uri": "skill://a"], "resources", skillsHandler)
        ]
    }

    @Test func aHugePageSizeWithACursorDoesNotTrap() async throws {
        for (method, params, key, handler) in try handlers(pageSize: .max) {
            #expect(handler.pageSize == MCPRequestHandler.maxPageSize)
            var withCursor = params.objectValue ?? [:]
            withCursor["cursor"] = "a2JtY3A6MQ=="
            let reply = try await rpc(handler, try request(method, .object(withCursor)))
            #expect(reply["result"]?[key]?.arrayValue?.count == 2, "\(method)")
            #expect(reply["result"]?["nextCursor"] == nil, "\(method)")
            let first = try await rpc(handler, try request(method, params))
            #expect(first["result"]?[key]?.arrayValue?.count == 3, "\(method)")
            #expect(first["result"]?["nextCursor"] == nil, "\(method)")
        }
    }

    @Test func aZeroOrNegativePageSizeIsOne() async throws {
        for size in [0, -1, Int.min] {
            for (method, params, key, handler) in try handlers(pageSize: size) {
                #expect(handler.pageSize == 1)
                let pages = try await allPages(method, params: params.objectValue ?? [:], send: direct(handler))
                #expect(pages.count == 3, "\(method) at \(size)")
                #expect(pages.allSatisfy { $0[key]?.arrayValue?.count == 1 })
            }
        }
    }

    @Test func malformedAndOutOfRangeCursorsAreInvalidParams() async throws {
        let bad: [MCPValue] = [
            "bogus", "", 3, true, [:], .null,
            cursor("kbmcp:"), cursor("kbmcp:0"), cursor("kbmcp:-1"), cursor("kbmcp:3"), cursor("kbmcp:1x"),
            cursor("kbmcp:\(Int.max)"), cursor("kbmcp:\(Int.min)"), cursor("kbmcp:99999999999999999999999999"),
            cursor("other:1"), "a2JtY3A6MQ"
        ]
        for (method, params, _, handler) in try handlers(pageSize: 2) {
            for value in bad {
                var current = params.objectValue ?? [:]
                current["cursor"] = value
                let reply = try await rpc(handler, try request(method, .object(current)))
                // An absent, null or empty cursor is the first page; everything else here is invalid.
                if value == .null || value == "" {
                    #expect(reply["result"] != nil, "\(method) cursor \(value)")
                } else {
                    #expect(reply["error"]?["code"]?.intValue == -32602, "\(method) cursor \(value)")
                    #expect(reply["result"] == nil)
                }
            }
        }
    }
}
