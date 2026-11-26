import Foundation
import Testing
@testable import KBMCPServer

/// The URIs a skill publishes are valid RFC 3986 URIs that always read back, and its directory tree
/// (empty directories included) is what `resources/directory/read` walks.
@Suite struct SkillTreeTests {
    let nonce = UUID().uuidString

    // MARK: - Fixtures

    /// Relative path → the percent-encoded URI suffix it must be published under.
    static let encodedFiles: [(relative: String, encoded: String)] = [
        ("SKILL.md", "SKILL.md"),
        ("references/space name.md", "references/space%20name.md"),
        ("references/a#b.md", "references/a%23b.md"),
        ("references/what?.md", "references/what%3F.md"),
        ("references/100%.md", "references/100%25.md"),
        ("references/r\u{E9}sum\u{E9}.md", "references/r%C3%A9sum%C3%A9.md"),
        ("\u{65E5}\u{672C}/\u{30E1}\u{30E2}.md", "%E6%97%A5%E6%9C%AC/%E3%83%A1%E3%83%A2.md")
    ]
    static let encodedRoot = "skill://acme%20corp/caf%C3%A9/enc"

    private func encodedSkill() throws -> (MCPSkill, [String: Data]) {
        var files: [String: Data] = [:]
        for (index, file) in Self.encodedFiles.enumerated() {
            files[file.relative] = Data("file-\(index)-\(file.relative)\n".utf8)
        }
        let skill = try MCPSkill(path: "acme corp/caf\u{E9}/enc", frontmatter: ["name": "enc", "description": "d"], files: files)
        return (skill, files)
    }

    private func bytes(_ reply: MCPValue) throws -> Data {
        let content = try #require(reply["result"]?["contents"]?.arrayValue?.first, "no contents: \(reply)")
        if let text = content["text"]?.stringValue { return Data(text.utf8) }
        return try #require(Data(base64Encoded: content["blob"]?.stringValue ?? ""))
    }

    // MARK: - Percent-encoding

    @Test func publishedURIsArePercentEncodedAndReadBack() async throws {
        let (skill, files) = try encodedSkill()
        let handler = makeExtendedHandler(nonce: nonce, skills: [skill, try GitWorkflow.skill()], directoryRead: true)
        let expected = Set(Self.encodedFiles.map { "\(Self.encodedRoot)/\($0.encoded)" })

        let entries = try await allPages("skills/list", send: direct(handler)).flatMap { $0["skills"]?.arrayValue ?? [] }
        let entry = try #require(entries.first { $0["uri"]?.stringValue == "\(Self.encodedRoot)/SKILL.md" }, "\(entries)")
        let manifest = Set((entry["resources"]?.arrayValue ?? []).compactMap { $0["uri"]?.stringValue })
        #expect(manifest == expected)
        let listed = Set(uris(try await allPages("resources/list", send: direct(handler)), key: "resources"))
        #expect(expected.isSubset(of: listed))
        #expect(listed.contains(GitWorkflow.uri) && listed.contains(GitWorkflow.guideURI))

        for file in Self.encodedFiles {
            let uri = "\(Self.encodedRoot)/\(file.encoded)"
            let parsed = try #require(URL(string: uri), "not a valid URI: \(uri)")
            #expect(parsed.scheme == "skill" && parsed.fragment == nil && parsed.query == nil, "\(uri)")
            let reply = try await rpc(handler, try request("resources/read", ["uri": .string(uri)]))
            #expect(try bytes(reply) == files[file.relative], "\(uri)")
            #expect(reply["result"]?["contents"]?.arrayValue?.first?["uri"] == .string(uri))
        }
        let got = try await rpc(handler, try request("skills/get", ["uri": .string("\(Self.encodedRoot)/SKILL.md")]))
        #expect(got["result"]?["skill"] == entry)
    }

    @Test func aSkillThatNeedsNoEncodingKeepsItsURIs() async throws {
        let handler = makeExtendedHandler(nonce: nonce, skills: [try GitWorkflow.skill()])
        let entries = try await allPages("skills/list", send: direct(handler)).flatMap { $0["skills"]?.arrayValue ?? [] }
        #expect(entries.first?["uri"] == .string("skill://git-workflow/SKILL.md"))
        #expect(Set((entries.first?["resources"]?.arrayValue ?? []).compactMap { $0["uri"]?.stringValue })
            == ["skill://git-workflow/SKILL.md", "skill://git-workflow/references/GUIDE.md"])
    }

    @Test func encodedDirectoriesListEncodedChildren() async throws {
        let (skill, _) = try encodedSkill()
        let handler = makeExtendedHandler(nonce: nonce, skills: [skill], directoryRead: true)
        let root = try await allPages("resources/directory/read", params: ["uri": .string(Self.encodedRoot)], send: direct(handler))
        let children = root.flatMap { $0["resources"]?.arrayValue ?? [] }
        #expect(Set(children.compactMap { $0["uri"]?.stringValue }) == [
            "\(Self.encodedRoot)/SKILL.md", "\(Self.encodedRoot)/references", "\(Self.encodedRoot)/%E6%97%A5%E6%9C%AC"
        ])
        let japanese = try #require(children.first { $0["uri"]?.stringValue == "\(Self.encodedRoot)/%E6%97%A5%E6%9C%AC" })
        #expect(japanese["name"] == "\u{65E5}\u{672C}")
        #expect(japanese["mimeType"] == "inode/directory")

        let references = try await allPages(
            "resources/directory/read", params: ["uri": .string("\(Self.encodedRoot)/references")], send: direct(handler)
        )
        #expect(Set(uris(references, key: "resources")) == Set(Self.encodedFiles.filter { $0.relative.hasPrefix("references/") }
            .map { "\(Self.encodedRoot)/\($0.encoded)" }))
        let names = Set(references.flatMap { $0["resources"]?.arrayValue ?? [] }.compactMap { $0["name"]?.stringValue })
        #expect(names.contains("space name.md") && names.contains("a#b.md"))
    }

    @Test func dotSegmentsEmptySegmentsAndBadEncodingsAreRejected() async throws {
        let handler = makeExtendedHandler(nonce: nonce, skills: [try GitWorkflow.skill()], directoryRead: true)
        let bad = [
            "skill://git-workflow/references/%2E%2E/SKILL.md",
            "skill://git-workflow/references/../SKILL.md",
            "skill://git-workflow/./SKILL.md",
            "skill://git-workflow//SKILL.md",
            "skill://git-workflow/references%2FGUIDE.md",
            "skill://git-workflow/%ZZ",
            "skill://git-workflow/SKILL.md%"
        ]
        for uri in bad {
            for method in ["resources/read", "resources/directory/read", "skills/get"] {
                let reply = try await rpc(handler, try request(method, ["uri": .string(uri)]))
                #expect(reply["error"]?["code"]?.intValue == -32602, "\(method) \(uri)")
                #expect(reply["result"] == nil)
            }
        }
    }

    @Test func encodedURIsReadBackOverLoopbackHTTP() async throws {
        let (skill, files) = try encodedSkill()
        let token = "tok-\(nonce)"
        let (server, port) = try await runningServer(makeExtendedHandler(nonce: nonce, skills: [skill], directoryRead: true), token: token)
        defer { server.stop() }
        let send = overHTTP(port: port, token: token)
        let got = try await send(try request("skills/get", ["uri": .string("\(Self.encodedRoot)/SKILL.md")]))
        let manifest = (got["result"]?["skill"]?["resources"]?.arrayValue ?? []).compactMap { $0["uri"]?.stringValue }
        #expect(Set(manifest) == Set(Self.encodedFiles.map { "\(Self.encodedRoot)/\($0.encoded)" }))
        for file in Self.encodedFiles {
            let reply = try await send(try request("resources/read", ["uri": .string("\(Self.encodedRoot)/\(file.encoded)")]))
            #expect(try bytes(reply) == files[file.relative], "\(file.relative)")
        }
        let references = try await allPages(
            "resources/directory/read", params: ["uri": .string("\(Self.encodedRoot)/references")], send: send
        )
        #expect(uris(references, key: "resources").count == 5)
    }

    // MARK: - Empty directories

    private func expectEmptyDirectories(_ handler: MCPRequestHandler, root: String, send: Send? = nil) async throws {
        let send = send ?? direct(handler)
        let top = try await allPages("resources/directory/read", params: ["uri": .string(root)], send: send)
        let children = top.flatMap { $0["resources"]?.arrayValue ?? [] }
        #expect(Set(children.compactMap { $0["uri"]?.stringValue }) == [
            "\(root)/SKILL.md", "\(root)/templates", "\(root)/assets", "\(root)/references"
        ])
        let templates = try #require(children.first { $0["uri"]?.stringValue == "\(root)/templates" })
        #expect(templates["mimeType"] == "inode/directory")

        let empty = try await send(try request("resources/directory/read", ["uri": .string("\(root)/templates")]))
        #expect(empty["result"] == ["resources": []])
        let assets = try await allPages("resources/directory/read", params: ["uri": .string("\(root)/assets")], send: send)
        let nested = assets.flatMap { $0["resources"]?.arrayValue ?? [] }
        #expect(nested.count == 1)
        #expect(nested.first?["uri"] == .string("\(root)/assets/empty-nested"))
        #expect(nested.first?["mimeType"] == "inode/directory")
        let deepest = try await send(try request("resources/directory/read", ["uri": .string("\(root)/assets/empty-nested")]))
        #expect(deepest["result"] == ["resources": []])
        let read = try await send(try request("resources/read", ["uri": .string("\(root)/templates")]))
        #expect(read["error"]?["code"]?.intValue == -32602)
        let resources = uris(try await allPages("resources/list", send: send), key: "resources")
        #expect(!resources.contains("\(root)/templates"))
    }

    @Test func aDirectorySkillKeepsItsEmptyDirectories() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("kbmcp-tree-\(nonce)")
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("tree")
        let manager = FileManager.default
        try manager.createDirectory(at: root.appendingPathComponent("templates"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appendingPathComponent("assets/empty-nested"), withIntermediateDirectories: true)
        try manager.createDirectory(at: root.appendingPathComponent("references"), withIntermediateDirectories: true)
        try manager.createDirectory(at: base.appendingPathComponent("outside/sub"), withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: base.appendingPathComponent("outside/sub/x.md"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("inner-link"), withDestinationURL: root.appendingPathComponent("references"))
        try Data("---\nname: tree\ndescription: d\n---\n".utf8).write(to: root.appendingPathComponent("SKILL.md"))
        try Data("guide".utf8).write(to: root.appendingPathComponent("references/GUIDE.md"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("references/linked-dir"), withDestinationURL: base.appendingPathComponent("outside"))

        let skill = try MCPSkill(path: "tree", frontmatter: ["name": "tree", "description": "d"], directory: root)
        let handler = makeExtendedHandler(nonce: nonce, skills: [skill], directoryRead: true)
        try await expectEmptyDirectories(handler, root: "skill://tree")
        let references = try await allPages("resources/directory/read", params: ["uri": "skill://tree/references"], send: direct(handler))
        #expect(uris(references, key: "resources") == ["skill://tree/references/GUIDE.md"])
        for linked in ["skill://tree/references/linked-dir", "skill://tree/references/linked-dir/sub", "skill://tree/inner-link"] {
            let reply = try await rpc(handler, try request("resources/directory/read", ["uri": .string(linked)]))
            #expect(reply["error"]?["code"]?.intValue == -32602, "\(linked)")
        }
        #expect(skill.entry["resources"]?.arrayValue?.count == 2)

        let token = "tok-\(nonce)"
        let (server, port) = try await runningServer(handler, token: token)
        defer { server.stop() }
        try await expectEmptyDirectories(handler, root: "skill://tree", send: overHTTP(port: port, token: token))
    }

    @Test func anInMemorySkillCanDeclareEmptyDirectories() async throws {
        let skill = try MCPSkill(
            path: "tree",
            frontmatter: ["name": "tree", "description": "d"],
            files: ["SKILL.md": Data("# tree".utf8), "references/GUIDE.md": Data("guide".utf8)],
            directories: ["templates", "assets/empty-nested", "references"]
        )
        #expect(skill.entry["resources"]?.arrayValue?.count == 2)
        try await expectEmptyDirectories(makeExtendedHandler(nonce: nonce, skills: [skill], directoryRead: true), root: "skill://tree")
        let frontmatter: MCPValue = ["name": "tree", "description": "d"]
        for bad in ["", "../up", "a//b", "SKILL.md", "references/GUIDE.md"] {
            #expect(throws: MCPSkillError.self, "\(bad)") {
                try MCPSkill(
                    path: "tree", frontmatter: frontmatter,
                    files: ["SKILL.md": Data("# tree".utf8), "references/GUIDE.md": Data("g".utf8)], directories: [bad]
                )
            }
        }
    }
}
