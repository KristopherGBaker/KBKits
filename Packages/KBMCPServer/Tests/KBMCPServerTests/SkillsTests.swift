import Foundation
import Synchronization
import Testing
@testable import KBMCPServer

@Suite struct SkillsTests {
    let nonce = UUID().uuidString

    private func handler(
        _ skills: [MCPSkill],
        directoryRead: Bool = false,
        pageSize: Int = MCPRequestHandler.defaultPageSize
    ) -> MCPRequestHandler {
        makeExtendedHandler(nonce: nonce, skills: skills, directoryRead: directoryRead, pageSize: pageSize)
    }

    private func listEntries(_ handler: MCPRequestHandler) async throws -> [MCPValue] {
        try await allPages("skills/list", send: direct(handler)).flatMap { $0["skills"]?.arrayValue ?? [] }
    }

    private func entry(_ entries: [MCPValue], _ uri: String) throws -> MCPValue {
        try #require(entries.first { $0["uri"]?.stringValue == uri }, "no entry for \(uri)")
    }

    private func digests(_ entry: MCPValue) -> [String: String] {
        var result: [String: String] = [:]
        for resource in entry["resources"]?.arrayValue ?? [] {
            if let uri = resource["uri"]?.stringValue { result[uri] = resource["digest"]?.stringValue }
        }
        return result
    }

    private func read(_ handler: MCPRequestHandler, _ uri: String) async throws -> MCPValue {
        try await rpc(handler, try request("resources/read", ["uri": .string(uri)]))
    }

    // MARK: - skills/list entries

    @Test func twoFileSkillEntryMatchesTheSEP() async throws {
        let entries = try await listEntries(handler([try GitWorkflow.skill()]))
        #expect(entries.count == 1)
        let entry = try entry(entries, GitWorkflow.uri)
        #expect(keySet(entry) == ["uri", "frontmatter", "resources"])
        #expect(entry["frontmatter"] == GitWorkflow.frontmatter)
        #expect(entry["frontmatter"]?["count"] == .number(3))
        #expect(entry["frontmatter"]?["x-future"] == .bool(true))
        #expect(entry["frontmatter"]?["metadata"]?["tags"] == ["a", "b"])
        #expect(entry["frontmatter"]?["metadata"]?["depth"]?["n"] == .number(3))

        let resources = try #require(entry["resources"]?.arrayValue)
        #expect(resources.count == 2)
        #expect(resources.allSatisfy { keySet($0) == ["uri", "digest", "size"] })
        #expect(resources.contains([
            "uri": .string(GitWorkflow.uri), "digest": .string(GitWorkflow.skillMDDigest), "size": .number(263)
        ]))
        #expect(resources.contains([
            "uri": .string(GitWorkflow.guideURI), "digest": .string(GitWorkflow.guideDigest), "size": .number(58)
        ]))
        #expect(GitWorkflow.skillMDDigest != GitWorkflow.guideDigest)
        #expect(Data(GitWorkflow.skillMD.utf8).count == GitWorkflow.skillMDSize)
        #expect(Data(GitWorkflow.guide.utf8).count == GitWorkflow.guideSize)
        let pattern = /^sha256:[0-9a-f]{64}$/
        #expect(resources.allSatisfy { ($0["digest"]?.stringValue ?? "").wholeMatch(of: pattern) != nil })
    }

    @Test func frontmatterTypesSurviveOnTheWire() async throws {
        let reply = try #require(await handler([try GitWorkflow.skill()]).handle(body: Data(try request("skills/list").utf8)))
        let text = try utf8(reply)
        #expect(text.contains(#""count":3"#))
        #expect(!text.contains(#""count":"3""#) && !text.contains(#""count":3.0"#))
        #expect(text.contains(#""x-future":true"#))
        #expect(text.contains(#""tags":["a","b"]"#))
    }

    @Test func nestedSkillsAreFlatEntriesSharingDigests() async throws {
        let entries = try await listEntries(handler(try Layout.skills()))
        let outer = try entry(entries, "skill://acme/layout/SKILL.md")
        let inner = try entry(entries, "skill://acme/layout/grids/SKILL.md")
        #expect(outer["frontmatter"]?["name"] == "layout")
        #expect(inner["frontmatter"]?["name"] == "grids")
        let outerDigests = digests(outer)
        let innerDigests = digests(inner)
        #expect(Set(outerDigests.keys) == [
            "skill://acme/layout/SKILL.md", "skill://acme/layout/references/GUIDE.md",
            "skill://acme/layout/grids/SKILL.md", "skill://acme/layout/grids/cols.md"
        ])
        #expect(Set(innerDigests.keys) == ["skill://acme/layout/grids/SKILL.md", "skill://acme/layout/grids/cols.md"])
        for (uri, digest) in innerDigests {
            #expect(outerDigests[uri] == digest)
        }
        #expect(innerDigests["skill://acme/layout/grids/cols.md"] == sha256(Data(Layout.cols.utf8)))
    }

    @Test func listPaginatesWholeEntries() async throws {
        let names = ["alpha", "bravo", "charlie", "delta", "echo-skill"]
        let skills = try names.map { name in
            try MCPSkill(
                path: "team/\(name)",
                frontmatter: ["name": .string(name), "description": "d"],
                files: ["SKILL.md": Data("# \(name)".utf8), "a.md": Data("a-\(name)".utf8), "b/c.md": Data("c".utf8)]
            )
        }
        let pages = try await allPages("skills/list", send: direct(handler(skills, pageSize: 2)))
        #expect(pages.count == 3)
        #expect(pages.last?["nextCursor"] == nil)
        #expect(uris(pages, key: "skills") == names.map { "skill://team/\($0)/SKILL.md" })
        for entry in pages.flatMap({ $0["skills"]?.arrayValue ?? [] }) {
            #expect(entry["resources"]?.arrayValue?.count == 3)
        }
        let bogus = try await rpc(handler(skills, pageSize: 2), try request("skills/list", ["cursor": "bogus"]))
        #expect(bogus["error"]?["code"]?.intValue == -32602)
    }

    // MARK: - skills/get

    @Test func getAnswersListedAndUnlistedSkills() async throws {
        let handler = handler([try GitWorkflow.skill(), try Hidden.skill()])
        let entries = try await listEntries(handler)
        #expect(entries.map { $0["uri"] } == [.string(GitWorkflow.uri)])

        let listed = try await rpc(handler, try request("skills/get", ["uri": .string(GitWorkflow.uri)]))
        #expect(listed["result"] == ["skill": try entry(entries, GitWorkflow.uri)])

        let hidden = try await rpc(handler, try request("skills/get", ["uri": .string(Hidden.uri)]))
        let hiddenEntry = try #require(hidden["result"]?["skill"])
        #expect(hiddenEntry["uri"] == .string(Hidden.uri))
        #expect(hiddenEntry["frontmatter"]?["name"] == "hidden-tool")
        #expect(digests(hiddenEntry) == [Hidden.uri: sha256(Data(Hidden.skillMD.utf8))])

        let resources = uris(try await allPages("resources/list", send: direct(handler)), key: "resources")
        #expect(!resources.contains(Hidden.uri))
        #expect(resources.contains(GitWorkflow.uri))
        let hiddenRead = try await read(handler, Hidden.uri)
        #expect(hiddenRead["result"]?["contents"]?.arrayValue?.first?["text"] == .string(Hidden.skillMD))
    }

    @Test func getRejectsAnythingThatIsNotAServedSkill() async throws {
        let handler = handler([try GitWorkflow.skill()])
        let bad: [MCPValue] = [["uri": "skill://nope/SKILL.md"], ["uri": .string(GitWorkflow.guideURI)], [:], ["uri": 7]]
        for params in bad {
            let reply = try await rpc(handler, try request("skills/get", params))
            #expect(reply["error"]?["code"]?.intValue == -32602, "params \(params)")
            #expect(reply["result"] == nil)
        }
    }

    // MARK: - Files as resources

    @Test func skillFilesAreResources() async throws {
        let handler = handler([try GitWorkflow.skill()])
        let skillMD = try await read(handler, GitWorkflow.uri)
        let content = try #require(skillMD["result"]?["contents"]?.arrayValue?.first)
        #expect(content["uri"] == .string(GitWorkflow.uri))
        #expect(content["mimeType"] == "text/markdown")
        #expect(sha256(Data((content["text"]?.stringValue ?? "").utf8)) == GitWorkflow.skillMDDigest)
        let guide = try await read(handler, GitWorkflow.guideURI)
        let guideText = guide["result"]?["contents"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(sha256(Data(guideText.utf8)) == GitWorkflow.guideDigest)

        let listed = try await allPages("resources/list", send: direct(handler)).flatMap { $0["resources"]?.arrayValue ?? [] }
        let resource = try #require(listed.first { $0["uri"]?.stringValue == GitWorkflow.uri })
        #expect(resource["name"] == "git-workflow")
        #expect(resource["description"] == GitWorkflow.frontmatter["description"])
        #expect(resource["mimeType"] == "text/markdown")
        let unknown = try await read(handler, "skill://git-workflow/missing.md")
        #expect(unknown["error"]?["code"]?.intValue == -32602)
        #expect(unknown["error"]?["data"]?["uri"] == "skill://git-workflow/missing.md")
    }

    @Test func binaryFilesReadAsBlobs() async throws {
        let png = try pngFixture()
        let skill = try MCPSkill(
            path: "shots",
            frontmatter: ["name": "shots", "description": "d"],
            files: ["SKILL.md": Data("# Shots".utf8), "assets/a.png": png]
        )
        let reply = try await read(handler([skill]), "skill://shots/assets/a.png")
        let content = try #require(reply["result"]?["contents"]?.arrayValue?.first)
        #expect(content["mimeType"] == "image/png")
        #expect(content["text"] == nil)
        #expect(Data(base64Encoded: content["blob"]?.stringValue ?? "") == png)
    }

    @Test func aDirectorySkillMatchesTheSameFilesInMemory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kbmcp-\(nonce)/git-workflow")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("references"), withIntermediateDirectories: true)
        try Data(GitWorkflow.skillMD.utf8).write(to: root.appendingPathComponent("SKILL.md"))
        try Data(GitWorkflow.guide.utf8).write(to: root.appendingPathComponent("references/GUIDE.md"))
        try Data("ignored".utf8).write(to: root.appendingPathComponent(".DS_Store"))
        let skill = try MCPSkill(path: "git-workflow", frontmatter: GitWorkflow.frontmatter, directory: root)
        let fromDisk = try await listEntries(handler([skill]))
        let inMemory = try await listEntries(handler([try GitWorkflow.skill()]))
        #expect(fromDisk == inMemory)
        #expect(throws: MCPSkillError.self) {
            try MCPSkill(path: "git-workflow", frontmatter: GitWorkflow.frontmatter, directory: root.appendingPathComponent("nope"))
        }
    }

    // MARK: - Dynamic skills

    @Test func dynamicSkillsAreReadLive() async throws {
        let value = Mutex("v1-\(nonce)")
        let skill = try MCPSkill.dynamic(path: "live", frontmatter: ["name": "live", "description": "Generated."]) {
            ["SKILL.md": Data("---\nname: live\ndescription: Generated.\n---\n\(value.withLock { $0 })\n".utf8)]
        }
        let handler = handler([skill])
        let listed = try entry(try await listEntries(handler), "skill://live/SKILL.md")
        #expect(listed["resources"] == .string("dynamic"))
        let got = try await rpc(handler, try request("skills/get", ["uri": "skill://live/SKILL.md"]))
        #expect(got["result"]?["skill"]?["resources"] == .string("dynamic"))

        let first = try await read(handler, "skill://live/SKILL.md")
        let firstText = first["result"]?["contents"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(firstText.contains("v1-\(nonce)"))
        value.withLock { $0 = "v2-\(nonce)" }
        let second = try await read(handler, "skill://live/SKILL.md")
        let secondText = second["result"]?["contents"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(secondText.contains("v2-\(nonce)"))
        #expect(!secondText.contains("v1-\(nonce)"))

        let resources = uris(try await allPages("resources/list", send: direct(handler)), key: "resources")
        #expect(resources == ["skill://live/SKILL.md"])
        let directory = makeExtendedHandler(nonce: nonce, skills: [skill], directoryRead: true)
        let children = try await allPages("resources/directory/read", params: ["uri": "skill://live"], send: direct(directory))
        #expect(uris(children, key: "resources") == ["skill://live/SKILL.md"])
    }

    @Test func theProviderIsAskedFirstAndURIsAreListedOnce() async throws {
        let shadow = MCPResourceProvider([
            (MCPResource(uri: GitWorkflow.guideURI, name: "shadow", mimeType: "text/plain"), .text("shadow-\(nonce)"))
        ])
        let handler = makeExtendedHandler(nonce: nonce, resources: shadow, skills: [try GitWorkflow.skill()])
        let listed = uris(try await allPages("resources/list", send: direct(handler)), key: "resources")
        #expect(listed == [GitWorkflow.guideURI, GitWorkflow.uri])
        let read = try await read(handler, GitWorkflow.guideURI)
        #expect(read["result"]?["contents"]?.arrayValue?.first?["text"] == .string("shadow-\(nonce)"))
    }

    // MARK: - Registration rules

    @Test func registrationRejectsBrokenSkills() throws {
        let skillMD = Data("# s".utf8)
        let cases: [(String, () throws -> MCPSkill)] = [
            ("non-object frontmatter", { try MCPSkill(path: "s", frontmatter: "name: s", files: ["SKILL.md": skillMD]) }),
            ("missing name", { try MCPSkill(path: "s", frontmatter: ["description": "d"], files: ["SKILL.md": skillMD]) }),
            ("missing description", { try MCPSkill(path: "s", frontmatter: ["name": "s"], files: ["SKILL.md": skillMD]) }),
            ("name not the final segment", {
                try MCPSkill(path: "acme/other", frontmatter: ["name": "s", "description": "d"], files: ["SKILL.md": skillMD])
            }),
            ("invalid name", {
                try MCPSkill(path: "Git_Workflow", frontmatter: ["name": "Git_Workflow", "description": "d"], files: ["SKILL.md": skillMD])
            }),
            ("no SKILL.md", { try MCPSkill(path: "s", frontmatter: ["name": "s", "description": "d"], files: ["README.md": skillMD]) }),
            ("513 files", { try MCPSkill(path: "s", frontmatter: ["name": "s", "description": "d"], files: Self.files(count: 513)) }),
            ("16,777,217 bytes", {
                try MCPSkill(path: "s", frontmatter: ["name": "s", "description": "d"], files: Self.files(totalSize: 16_777_217))
            }),
            ("dynamic with a bad name", {
                try MCPSkill.dynamic(path: "s", frontmatter: ["name": "S", "description": "d"]) { [:] }
            })
        ]
        for (label, make) in cases {
            #expect(throws: MCPSkillError.self, "\(label)") { _ = try make() }
        }
        for bad in ["-lead", "trail-", "two--hyphens", String(repeating: "a", count: 65), ""] {
            #expect(!MCPSkill.isValidName(bad), "\(bad)")
        }
        #expect(MCPSkill.isValidName(String(repeating: "a", count: 64)))
        #expect(MCPSkill.isValidName("pdf-processing-2"))
    }

    @Test func registrationAcceptsTheExactLimits() throws {
        let frontmatter: MCPValue = ["name": "s", "description": "d"]
        let atCount = try MCPSkill(path: "s", frontmatter: frontmatter, files: Self.files(count: 512))
        #expect(atCount.entry["resources"]?.arrayValue?.count == 512)
        let atSize = try MCPSkill(path: "s", frontmatter: frontmatter, files: Self.files(totalSize: 16_777_216))
        let sizes = atSize.entry["resources"]?.arrayValue?.compactMap { $0["size"]?.intValue } ?? []
        #expect(sizes.reduce(0, +) == 16_777_216)
    }

    /// `SKILL.md` plus `count - 1` one-byte files.
    private static func files(count: Int) -> [String: Data] {
        var files: [String: Data] = ["SKILL.md": Data("#".utf8)]
        for index in 1..<count { files["f\(index).txt"] = Data([0x61]) }
        return files
    }

    /// `SKILL.md` plus one file padding the skill to exactly `totalSize` bytes.
    private static func files(totalSize: Int) -> [String: Data] {
        let skillMD = Data("# big".utf8)
        return ["SKILL.md": skillMD, "big.bin": Data(count: totalSize - skillMD.count)]
    }

    // MARK: - resources/directory/read

    @Test func directoryReadListsDirectChildren() async throws {
        let handler = handler(try Layout.skills(), directoryRead: true)
        let root = try await allPages("resources/directory/read", params: ["uri": "skill://acme/layout"], send: direct(handler))
        let children = root.flatMap { $0["resources"]?.arrayValue ?? [] }
        #expect(Set(children.compactMap { $0["uri"]?.stringValue }) == [
            "skill://acme/layout/SKILL.md", "skill://acme/layout/references", "skill://acme/layout/grids"
        ])
        #expect(children.count == 3)
        let byURI = Dictionary(uniqueKeysWithValues: children.compactMap { child in child["uri"]?.stringValue.map { ($0, child) } })
        #expect(byURI["skill://acme/layout/SKILL.md"]?["mimeType"] == "text/markdown")
        #expect(byURI["skill://acme/layout/references"]?["mimeType"] == "inode/directory")
        #expect(byURI["skill://acme/layout/grids"]?["mimeType"] == "inode/directory")
        #expect(byURI["skill://acme/layout/grids"]?["name"] == "grids")

        let grids = try await allPages("resources/directory/read", params: ["uri": "skill://acme/layout/grids"], send: direct(handler))
        #expect(Set(uris(grids, key: "resources")) == ["skill://acme/layout/grids/SKILL.md", "skill://acme/layout/grids/cols.md"])
        #expect(uris(grids, key: "resources").count == 2)
        let references = try await allPages(
            "resources/directory/read", params: ["uri": "skill://acme/layout/references"], send: direct(handler)
        )
        #expect(uris(references, key: "resources") == ["skill://acme/layout/references/GUIDE.md"])
    }

    @Test func directoryReadPaginates() async throws {
        let handler = handler(try Layout.skills(), directoryRead: true, pageSize: 2)
        let pages = try await allPages("resources/directory/read", params: ["uri": "skill://acme/layout"], send: direct(handler))
        let all = uris(pages, key: "resources")
        #expect(pages.count == 2)
        #expect(all.count == 3 && Set(all).count == 3)
        #expect(uris([pages[0]], key: "resources").count < 3)
        #expect(pages.last?["nextCursor"] == nil)
    }

    @Test func directoryReadRejectsFilesAndUnknownURIs() async throws {
        let handler = handler(try Layout.skills(), directoryRead: true)
        for params: MCPValue in [
            ["uri": "skill://acme/layout/SKILL.md"], ["uri": "skill://acme/layout/nope"], ["uri": "skill://acme/layout/"],
            ["uri": "skill://acme/layout/references/GUIDE.md"], ["uri": "skill://acme"], ["uri": "skill://acme/lay"],
            ["uri": 7], [:]
        ] {
            let reply = try await rpc(handler, try request("resources/directory/read", params))
            #expect(reply["error"]?["code"]?.intValue == -32602, "params \(params)")
            #expect(reply["result"] == nil)
        }
    }

    @Test func directoryReadNeedsDirectoryRead() async throws {
        let reply = try await rpc(handler(try Layout.skills()), try request("resources/directory/read", ["uri": "skill://acme/layout"]))
        #expect(reply["error"]?["code"]?.intValue == -32601)
    }

    @Test func emptySkillsStillDeclareTheExtension() async throws {
        let handler = handler([])
        let reply = try await rpc(handler, try request("skills/list"))
        #expect(reply["result"] == ["skills": []])
    }

    // MARK: - Loopback HTTP

    @Test func skillsOverLoopbackHTTP() async throws {
        let token = "tok-\(nonce)"
        let (plain, plainPort) = try await runningServer(handler(try Layout.skills() + [try GitWorkflow.skill()]), token: token)
        defer { plain.stop() }
        let send = overHTTP(port: plainPort, token: token)
        let entries = try await allPages("skills/list", send: send).flatMap { $0["skills"]?.arrayValue ?? [] }
        let got = try await send(try request("skills/get", ["uri": .string(GitWorkflow.uri)]))
        #expect(got["result"] == ["skill": try entry(entries, GitWorkflow.uri)])
        let refused = try await send(try request("resources/directory/read", ["uri": "skill://acme/layout"]))
        #expect(refused["error"]?["code"]?.intValue == -32601)

        let (directory, directoryPort) = try await runningServer(handler(try Layout.skills(), directoryRead: true), token: token)
        defer { directory.stop() }
        let children = try await allPages(
            "resources/directory/read", params: ["uri": "skill://acme/layout"], send: overHTTP(port: directoryPort, token: token)
        )
        #expect(Set(uris(children, key: "resources")) == [
            "skill://acme/layout/SKILL.md", "skill://acme/layout/references", "skill://acme/layout/grids"
        ])
    }
}
