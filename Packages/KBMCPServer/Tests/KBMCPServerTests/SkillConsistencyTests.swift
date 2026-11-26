import Foundation
import Testing
@testable import KBMCPServer

/// Skills that overlap (one nested in another) form one tree: an unlisted skill stays unlisted
/// through every other skill and the provider, and no path is both a file and a directory.
@Suite struct SkillConsistencyTests {
    let nonce = UUID().uuidString

    // MARK: - Fixtures

    static let hiddenSkillMD = Data("---\nname: hidden\ndescription: Unlisted.\n---\n".utf8)
    static let secret = Data("secret\n".utf8)
    static let more = Data("more\n".utf8)

    /// A listed `team/parent` holding an unlisted `team/parent/hidden`.
    private func hiddenInsideListed() throws -> [MCPSkill] {
        let parent = try MCPSkill(
            path: "team/parent",
            frontmatter: ["name": "parent", "description": "Listed."],
            files: [
                "SKILL.md": Data("# parent\n".utf8),
                "guide.md": Data("guide\n".utf8),
                "hidden/SKILL.md": Self.hiddenSkillMD,
                "hidden/secret.md": Self.secret,
                "hidden/deep/more.md": Self.more
            ]
        )
        let hidden = try MCPSkill(
            path: "team/parent/hidden",
            frontmatter: ["name": "hidden", "description": "Unlisted."],
            files: ["SKILL.md": Self.hiddenSkillMD, "secret.md": Self.secret, "deep/more.md": Self.more],
            listed: false
        )
        return [parent, hidden]
    }

    private func manifest(_ entry: MCPValue?) -> [String: String] {
        var result: [String: String] = [:]
        for resource in entry?["resources"]?.arrayValue ?? [] {
            if let uri = resource["uri"]?.stringValue { result[uri] = resource["digest"]?.stringValue }
        }
        return result
    }

    private func bytes(_ reply: MCPValue) throws -> Data {
        let content = try #require(reply["result"]?["contents"]?.arrayValue?.first, "no contents: \(reply)")
        if let text = content["text"]?.stringValue { return Data(text.utf8) }
        return try #require(Data(base64Encoded: content["blob"]?.stringValue ?? ""))
    }

    // MARK: - Unlisted skills nested in listed ones

    private func expectHiddenStaysHidden(_ send: Send) async throws {
        let listed = Set(uris(try await allPages("resources/list", send: send), key: "resources"))
        #expect(listed == ["mem://\(nonce)/own", "skill://team/parent/SKILL.md", "skill://team/parent/guide.md"])

        let skills = try await allPages("skills/list", send: send).flatMap { $0["skills"]?.arrayValue ?? [] }
        #expect(skills.compactMap { $0["uri"]?.stringValue } == ["skill://team/parent/SKILL.md"])
        let parentEntry = skills.first
        #expect(Set(manifest(parentEntry).keys) == ["skill://team/parent/SKILL.md", "skill://team/parent/guide.md"])
        let parentGet = try await send(try request("skills/get", ["uri": "skill://team/parent/SKILL.md"]))
        #expect(parentGet["result"]?["skill"] == parentEntry)

        let root = try await allPages("resources/directory/read", params: ["uri": "skill://team/parent"], send: send)
        #expect(Set(uris(root, key: "resources")) == ["skill://team/parent/SKILL.md", "skill://team/parent/guide.md"])

        // Still served to a client that knows the URI.
        let hiddenGet = try await send(try request("skills/get", ["uri": "skill://team/parent/hidden/SKILL.md"]))
        let hiddenManifest = manifest(hiddenGet["result"]?["skill"])
        #expect(hiddenManifest == [
            "skill://team/parent/hidden/SKILL.md": sha256(Self.hiddenSkillMD),
            "skill://team/parent/hidden/secret.md": sha256(Self.secret),
            "skill://team/parent/hidden/deep/more.md": sha256(Self.more)
        ])
        for (uri, digest) in hiddenManifest {
            let read = try await send(try request("resources/read", ["uri": .string(uri)]))
            #expect(sha256(try bytes(read)) == digest, "\(uri)")
        }
        let hiddenRoot = try await allPages("resources/directory/read", params: ["uri": "skill://team/parent/hidden"], send: send)
        #expect(Set(uris(hiddenRoot, key: "resources")) == [
            "skill://team/parent/hidden/SKILL.md", "skill://team/parent/hidden/secret.md", "skill://team/parent/hidden/deep"
        ])
        let deep = try await allPages("resources/directory/read", params: ["uri": "skill://team/parent/hidden/deep"], send: send)
        #expect(uris(deep, key: "resources") == ["skill://team/parent/hidden/deep/more.md"])
    }

    private func hiddenHandler() throws -> MCPRequestHandler {
        let provider = MCPResourceProvider([
            (MCPResource(uri: "mem://\(nonce)/own", name: "own"), .text("own")),
            (MCPResource(uri: "skill://team/parent/hidden/secret.md", name: "leak"), .text("leak")),
            (MCPResource(uri: "skill://team/parent/hidden", name: "leak-root"), .text("leak")),
            (MCPResource(uri: "skill://team/parent/hidden/extra.md", name: "leak-extra"), .text("leak"))
        ])
        return makeExtendedHandler(nonce: nonce, resources: provider, skills: try hiddenInsideListed(), directoryRead: true, pageSize: 2)
    }

    @Test func anUnlistedSkillInsideAListedOneIsNeverListed() async throws {
        try await expectHiddenStaysHidden(direct(try hiddenHandler()))
    }

    @Test func anUnlistedSkillInsideAListedOneIsNeverListedOverLoopbackHTTP() async throws {
        let token = "tok-\(nonce)"
        let (server, port) = try await runningServer(try hiddenHandler(), token: token)
        defer { server.stop() }
        try await expectHiddenStaysHidden(overHTTP(port: port, token: token))
    }

    @Test func aListedSkillInsideAnUnlistedOneIsListedAlone() async throws {
        let outer = try MCPSkill(
            path: "team/outer",
            frontmatter: ["name": "outer", "description": "Unlisted."],
            files: [
                "SKILL.md": Data("# outer\n".utf8), "notes.md": Data("notes\n".utf8),
                "inner/SKILL.md": Data("# inner\n".utf8), "inner/x.md": Data("x\n".utf8)
            ],
            listed: false
        )
        let inner = try MCPSkill(
            path: "team/outer/inner",
            frontmatter: ["name": "inner", "description": "Listed."],
            files: ["SKILL.md": Data("# inner\n".utf8), "x.md": Data("x\n".utf8)]
        )
        let handler = makeExtendedHandler(nonce: nonce, skills: [outer, inner], directoryRead: true)
        let listed = Set(uris(try await allPages("resources/list", send: direct(handler)), key: "resources"))
        #expect(listed == ["skill://team/outer/inner/SKILL.md", "skill://team/outer/inner/x.md"])
        let skills = uris(try await allPages("skills/list", send: direct(handler)), key: "skills")
        #expect(skills == ["skill://team/outer/inner/SKILL.md"])
        let outerGet = try await rpc(handler, try request("skills/get", ["uri": "skill://team/outer/SKILL.md"]))
        #expect(manifest(outerGet["result"]?["skill"]).count == 4)
    }

    // MARK: - A path is a file or a directory, never both

    @Test func aSkillCannotHoldAFileAndADirectoryAtOnePath() throws {
        let frontmatter: MCPValue = ["name": "s", "description": "d"]
        for files in [
            ["SKILL.md": Data("#".utf8), "a": Data("a".utf8), "a/b.txt": Data("b".utf8)],
            ["SKILL.md": Data("#".utf8), "x/y": Data("y".utf8), "x/y/z/w.md": Data("w".utf8)],
            ["SKILL.md": Data("#".utf8), "SKILL.md/inside.md": Data("i".utf8)]
        ] {
            #expect {
                try MCPSkill(path: "s", frontmatter: frontmatter, files: files)
            } throws: { error in
                (error as? MCPSkillError)?.message.contains("both a file and a directory") == true
            }
        }
    }

    @Test func skillsCannotDisagreeAboutOneTree() throws {
        let fileWhereASkillIs = try MCPSkill(
            path: "p", frontmatter: ["name": "p", "description": "d"],
            files: ["SKILL.md": Data("# p".utf8), "grids": Data("a file".utf8)]
        )
        let nestedAtThatFile = try MCPSkill(
            path: "p/grids", frontmatter: ["name": "grids", "description": "d"], files: ["SKILL.md": Data("# g".utf8)]
        )
        let differentBytes = try MCPSkill(
            path: "acme/layout/grids", frontmatter: ["name": "grids", "description": "Column grids."],
            files: ["SKILL.md": Data(Layout.gridsSkillMD.utf8), "cols.md": Data("other bytes\n".utf8)]
        )
        let enclosing = try #require(try Layout.skills().first)
        for skills in [[fileWhereASkillIs, nestedAtThatFile], [nestedAtThatFile, fileWhereASkillIs], [enclosing, differentBytes]] {
            #expect(throws: MCPSkillError.self) {
                try MCPRequestHandler(serverName: "s", serverVersion: "v", instructions: "", tools: [], skills: skills)
            }
        }
        _ = try MCPRequestHandler(serverName: "s", serverVersion: "v", instructions: "", tools: [], skills: try Layout.skills())
    }

    @Test func aDirectoryReadOfAnyFileIsInvalidParams() async throws {
        let handler = makeExtendedHandler(nonce: nonce, skills: try Layout.skills() + [try GitWorkflow.skill()], directoryRead: true)
        let entries = try await allPages("skills/list", send: direct(handler)).flatMap { $0["skills"]?.arrayValue ?? [] }
        let files = entries.flatMap { manifest($0).keys }
        #expect(files.count == 8)
        for uri in files {
            let reply = try await rpc(handler, try request("resources/directory/read", ["uri": .string(uri)]))
            #expect(reply["error"]?["code"]?.intValue == -32602, "\(uri)")
        }
    }

    @Test func aDynamicSkillsFileShadowsAnythingBelowIt() async throws {
        let skill = try MCPSkill.dynamic(path: "dyn", frontmatter: ["name": "dyn", "description": "d"]) {
            ["SKILL.md": Data("# dyn".utf8), "a": Data("a-file".utf8), "a/b.txt": Data("b".utf8)]
        }
        let handler = makeExtendedHandler(nonce: nonce, skills: [skill], directoryRead: true)
        let file = try await rpc(handler, try request("resources/read", ["uri": "skill://dyn/a"]))
        #expect(try bytes(file) == Data("a-file".utf8))
        let asDirectory = try await rpc(handler, try request("resources/directory/read", ["uri": "skill://dyn/a"]))
        #expect(asDirectory["error"]?["code"]?.intValue == -32602)
        let below = try await rpc(handler, try request("resources/read", ["uri": "skill://dyn/a/b.txt"]))
        #expect(below["error"]?["code"]?.intValue == -32602)
        let root = try await allPages("resources/directory/read", params: ["uri": "skill://dyn"], send: direct(handler))
        let children = root.flatMap { $0["resources"]?.arrayValue ?? [] }
        #expect(Set(children.compactMap { $0["uri"]?.stringValue }) == ["skill://dyn/SKILL.md", "skill://dyn/a"])
        #expect(children.first { $0["uri"] == "skill://dyn/a" }?["mimeType"] == "application/octet-stream")
    }
}
