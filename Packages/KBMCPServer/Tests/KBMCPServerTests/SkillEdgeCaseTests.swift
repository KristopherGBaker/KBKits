import Foundation
import Testing
@testable import KBMCPServer

/// What a skill serves must be byte-for-byte what its manifest promises, whatever the bytes are and
/// whoever else claims the URI.
@Suite struct SkillEdgeCaseTests {
    let nonce = UUID().uuidString

    /// The exact bytes a `resources/read` content item carries: its text's UTF-8, or its decoded blob.
    private func servedBytes(_ reply: MCPValue) throws -> Data {
        let content = try #require(reply["result"]?["contents"]?.arrayValue?.first, "no contents: \(reply)")
        if let text = content["text"]?.stringValue {
            #expect(content["blob"] == nil)
            return Data(text.utf8)
        }
        return try #require(Data(base64Encoded: content["blob"]?.stringValue ?? ""), "no text or blob: \(content)")
    }

    /// Reads every file in the skill's manifest and checks each against its `size` and `digest`.
    private func expectReadsMatchManifest(_ handler: MCPRequestHandler, skillURI: String, files: [String: Data]) async throws {
        let got = try await rpc(handler, try request("skills/get", ["uri": .string(skillURI)]))
        let resources = try #require(got["result"]?["skill"]?["resources"]?.arrayValue)
        #expect(resources.count == files.count)
        for resource in resources {
            let uri = try #require(resource["uri"]?.stringValue)
            let reply = try await rpc(handler, try request("resources/read", ["uri": .string(uri)]))
            let bytes = try servedBytes(reply)
            #expect(resource["size"]?.intValue == bytes.count, "size of \(uri)")
            #expect(resource["digest"]?.stringValue == sha256(bytes), "digest of \(uri)")
            let relative = String(uri.dropFirst(skillURI.count - "SKILL.md".count))
            #expect(files[relative] == bytes, "bytes of \(uri)")
        }
    }

    // MARK: - Exact bytes

    @Test func aBOMIsServedAsWrittenSoSizeAndDigestMatch() async throws {
        let bom = Data([0xEF, 0xBB, 0xBF]) + Data("# Guide\n\nBranch from main, rebase often, squash on merge.\n".utf8)
        let files: [String: Data] = ["SKILL.md": Data("---\nname: bom\ndescription: d\n---\n".utf8), "references/GUIDE.md": bom]
        let skill = try MCPSkill(path: "bom", frontmatter: ["name": "bom", "description": "d"], files: files)
        let handler = makeExtendedHandler(nonce: nonce, skills: [skill])
        let reply = try await rpc(handler, try request("resources/read", ["uri": "skill://bom/references/GUIDE.md"]))
        #expect(try servedBytes(reply) == bom)
        try await expectReadsMatchManifest(handler, skillURI: "skill://bom/SKILL.md", files: files)
    }

    @Test func everyAwkwardTextFileReadsBackExactly() async throws {
        let files: [String: Data] = [
            "SKILL.md": Data([0xEF, 0xBB, 0xBF]) + Data("---\nname: odd\ndescription: d\n---\n".utf8),
            "crlf.md": Data("line one\r\nline two\r\n".utf8),
            "nfd.md": Data("e\u{0301} cafe\u{0301}\n".utf8),
            "nul.txt": Data([0x61, 0x00, 0x62]),
            "double-bom.md": Data([0xEF, 0xBB, 0xBF, 0xEF, 0xBB, 0xBF, 0x78]),
            "latin1.md": Data([0x63, 0x61, 0x66, 0xE9]),
            "empty.md": Data()
        ]
        let skill = try MCPSkill(path: "odd", frontmatter: ["name": "odd", "description": "d"], files: files)
        let handler = makeExtendedHandler(nonce: nonce, skills: [skill])
        try await expectReadsMatchManifest(handler, skillURI: "skill://odd/SKILL.md", files: files)

        let token = "tok-\(nonce)"
        let (server, port) = try await runningServer(handler, token: token)
        defer { server.stop() }
        let overHTTP = try await overHTTP(port: port, token: token)(try request("resources/read", ["uri": "skill://odd/SKILL.md"]))
        #expect(try servedBytes(overHTTP) == files["SKILL.md"])
    }

    // MARK: - A provider claiming a skill's URI

    @Test func aSkillAlwaysWinsForItsOwnURIs() async throws {
        let shadow = MCPResourceProvider([
            (MCPResource(uri: GitWorkflow.guideURI, name: "shadow", mimeType: "text/plain"), .text("shadow-\(nonce)")),
            (MCPResource(uri: Hidden.uri, name: "leak", mimeType: "text/plain"), .text("leak-\(nonce)")),
            (MCPResource(uri: "skill://hidden%2Dtool/SKILL%2Emd", name: "leak2", mimeType: "text/plain"), .text("leak2-\(nonce)")),
            (MCPResource(uri: "mem://\(nonce)/own", name: "own", mimeType: "text/plain"), .text("own-\(nonce)"))
        ])
        let handler = makeExtendedHandler(
            nonce: nonce, resources: shadow, skills: [try GitWorkflow.skill(), try Hidden.skill()], pageSize: 1
        )
        let listed = try await allPages("resources/list", send: direct(handler)).flatMap { $0["resources"]?.arrayValue ?? [] }
        #expect(listed.compactMap { $0["uri"]?.stringValue }.sorted() == ["mem://\(nonce)/own", GitWorkflow.uri, GitWorkflow.guideURI].sorted())
        let guideEntry = try #require(listed.first { $0["uri"]?.stringValue == GitWorkflow.guideURI })
        #expect(guideEntry["name"] == "GUIDE.md")
        #expect(guideEntry["size"]?.intValue == GitWorkflow.guideSize)

        let guide = try await rpc(handler, try request("resources/read", ["uri": .string(GitWorkflow.guideURI)]))
        #expect(sha256(try servedBytes(guide)) == GitWorkflow.guideDigest)
        let hidden = try await rpc(handler, try request("resources/read", ["uri": .string(Hidden.uri)]))
        #expect(try servedBytes(hidden) == Data(Hidden.skillMD.utf8))
        let own = try await rpc(handler, try request("resources/read", ["uri": .string("mem://\(nonce)/own")]))
        #expect(try servedBytes(own) == Data("own-\(nonce)".utf8))
    }

    @Test func aProviderStillServesSkillSchemeURIsNoSkillOwns() async throws {
        let provider = MCPResourceProvider([
            (MCPResource(uri: "skill://git-workflow/extra.md", name: "extra", mimeType: "text/markdown"), .text("extra-\(nonce)"))
        ])
        let handler = makeExtendedHandler(nonce: nonce, resources: provider, skills: [try GitWorkflow.skill()])
        let extra = try await rpc(handler, try request("resources/read", ["uri": "skill://git-workflow/extra.md"]))
        #expect(try servedBytes(extra) == Data("extra-\(nonce)".utf8))
    }

    // MARK: - Directory-backed skills

    @Test func aDirectorySkillServesEveryRegularFileAndNoLinkOutsideItsRoot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("kbmcp-dot-\(nonce)")
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("dots")
        let outside = base.appendingPathComponent("outside")
        let manager = FileManager.default
        try manager.createDirectory(at: root.appendingPathComponent(".config"), withIntermediateDirectories: true)
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        let skillMD = Data("---\nname: dots\ndescription: d\n---\n".utf8)
        try skillMD.write(to: root.appendingPathComponent("SKILL.md"))
        try Data("support-\(nonce)".utf8).write(to: root.appendingPathComponent(".support.md"))
        try Data(#"{"k":1}"#.utf8).write(to: root.appendingPathComponent(".config/settings.json"))
        try Data("secret-\(nonce)".utf8).write(to: outside.appendingPathComponent("secret.md"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("escape.md"), withDestinationURL: outside.appendingPathComponent("secret.md"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("escape-dir"), withDestinationURL: outside)
        try manager.createSymbolicLink(atPath: root.appendingPathComponent("alias.md").path, withDestinationPath: "SKILL.md")

        let skill = try MCPSkill(path: "dots", frontmatter: ["name": "dots", "description": "d"], directory: root)
        let handler = makeExtendedHandler(nonce: nonce, skills: [skill], directoryRead: true)
        let files: [String: Data] = [
            "SKILL.md": skillMD,
            ".support.md": Data("support-\(nonce)".utf8),
            ".config/settings.json": Data(#"{"k":1}"#.utf8),
            "alias.md": skillMD
        ]
        try await expectReadsMatchManifest(handler, skillURI: "skill://dots/SKILL.md", files: files)

        let listed = uris(try await allPages("resources/list", send: direct(handler)), key: "resources")
        #expect(Set(listed) == Set(files.keys.map { "skill://dots/\($0)" }))
        for escaped in ["skill://dots/escape.md", "skill://dots/escape-dir/secret.md"] {
            let reply = try await rpc(handler, try request("resources/read", ["uri": .string(escaped)]))
            #expect(reply["error"]?["code"]?.intValue == -32602, "\(escaped)")
        }
        let config = try await allPages("resources/directory/read", params: ["uri": "skill://dots/.config"], send: direct(handler))
        #expect(uris(config, key: "resources") == ["skill://dots/.config/settings.json"])
    }
}
