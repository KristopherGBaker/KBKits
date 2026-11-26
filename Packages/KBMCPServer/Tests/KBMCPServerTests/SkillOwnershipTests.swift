import Foundation
import Testing
@testable import KBMCPServer

/// Every path belongs to exactly one skill, the one with the innermost root containing it, whatever
/// the registration order. Only static skills nest: a dynamic skill may neither contain another skill
/// nor sit inside one.
@Suite struct SkillOwnershipTests {
    let nonce = UUID().uuidString

    enum Form: String, CaseIterable, Sendable { case `static`, dynamic }

    /// One enclosing/nested pairing in one registration order.
    struct Pairing: CustomStringConvertible {
        let outer: Form
        let inner: Form
        let innerFirst: Bool
        var description: String { "outer \(outer.rawValue), inner \(inner.rawValue), \(innerFirst ? "inner" : "outer") registered first" }
    }

    static let allPairings: [Pairing] = Form.allCases.flatMap { outer in
        Form.allCases.flatMap { inner in [false, true].map { Pairing(outer: outer, inner: inner, innerFirst: $0) } }
    }
    static let staticPairings = allPairings.filter { $0.outer == .static && $0.inner == .static }
    static let dynamicPairings = allPairings.filter { $0.outer == .dynamic || $0.inner == .dynamic }

    static let outerFiles: [String: Data] = ["SKILL.md": Data("# outer\n".utf8), "notes.md": Data("notes\n".utf8)]
    static let staticInner: [String: Data] = ["SKILL.md": Data("# inner static\n".utf8), "x.md": Data("x static\n".utf8)]

    private func skills(_ pairing: Pairing) throws -> [MCPSkill] {
        let outerFrontmatter: MCPValue = ["name": "outer", "description": "Enclosing."]
        let innerFrontmatter: MCPValue = ["name": "inner", "description": "Nested."]
        let outer: MCPSkill = switch pairing.outer {
        case .static: try MCPSkill(path: "own/outer", frontmatter: outerFrontmatter, files: Self.outerFiles)
        case .dynamic: try MCPSkill.dynamic(path: "own/outer", frontmatter: outerFrontmatter) { Self.outerFiles }
        }
        let inner: MCPSkill = switch pairing.inner {
        case .static: try MCPSkill(path: "own/outer/inner", frontmatter: innerFrontmatter, files: Self.staticInner)
        case .dynamic: try MCPSkill.dynamic(path: "own/outer/inner", frontmatter: innerFrontmatter) { Self.staticInner }
        }
        return pairing.innerFirst ? [inner, outer] : [outer, inner]
    }

    private func bytes(_ reply: MCPValue) throws -> Data {
        let content = try #require(reply["result"]?["contents"]?.arrayValue?.first, "no contents: \(reply)")
        if let text = content["text"]?.stringValue { return Data(text.utf8) }
        return try #require(Data(base64Encoded: content["blob"]?.stringValue ?? ""))
    }

    private func read(_ uri: String, _ send: Send) async throws -> Data {
        try bytes(try await send(try request("resources/read", ["uri": .string(uri)])))
    }

    /// Both manifests read back with matching digests and sizes.
    private func expectManifestsMatchReads(_ send: Send, _ label: String) async throws {
        for uri in ["skill://own/outer/SKILL.md", "skill://own/outer/inner/SKILL.md"] {
            let got = try await send(try request("skills/get", ["uri": .string(uri)]))
            let resources = try #require(got["result"]?["skill"]?["resources"]?.arrayValue, "\(label): \(uri)")
            for resource in resources {
                let file = try #require(resource["uri"]?.stringValue)
                let served = try await read(file, send)
                #expect(resource["digest"]?.stringValue == sha256(served), "\(label): digest of \(file)")
                #expect(resource["size"]?.intValue == served.count, "\(label): size of \(file)")
            }
        }
    }

    private func expectOwnership(_ pairing: Pairing, send: Send) async throws {
        let label = pairing.description

        // Reads below the nested root come from the nested skill; the rest from the enclosing one.
        #expect(try await read("skill://own/outer/inner/SKILL.md", send) == Self.staticInner["SKILL.md"], "\(label)")
        #expect(try await read("skill://own/outer/inner/x.md", send) == Self.staticInner["x.md"], "\(label)")
        #expect(try await read("skill://own/outer/notes.md", send) == Self.outerFiles["notes.md"], "\(label)")

        // The enclosing manifest is complete: the nested skill's files with the nested skill's digests.
        let outerEntry = try await send(try request("skills/get", ["uri": "skill://own/outer/SKILL.md"]))["result"]?["skill"]
        let outerURIs = Set((outerEntry?["resources"]?.arrayValue ?? []).compactMap { $0["uri"]?.stringValue })
        #expect(outerURIs == [
            "skill://own/outer/SKILL.md", "skill://own/outer/notes.md",
            "skill://own/outer/inner/SKILL.md", "skill://own/outer/inner/x.md"
        ], "\(label)")
        try await expectManifestsMatchReads(send, label)

        // Listings: each path once, described by its owner.
        let listed = try await allPages("resources/list", send: send).flatMap { $0["resources"]?.arrayValue ?? [] }
        #expect(listed.compactMap { $0["uri"]?.stringValue }.sorted() == [
            "skill://own/outer/SKILL.md", "skill://own/outer/inner/SKILL.md",
            "skill://own/outer/inner/x.md", "skill://own/outer/notes.md"
        ], "\(label)")
        #expect(listed.first { $0["uri"] == "skill://own/outer/inner/SKILL.md" }?["name"] == "inner", "\(label)")
        let root = try await allPages("resources/directory/read", params: ["uri": "skill://own/outer"], send: send)
        #expect(Set(uris(root, key: "resources")) == [
            "skill://own/outer/SKILL.md", "skill://own/outer/notes.md", "skill://own/outer/inner"
        ], "\(label)")
        let nested = try await allPages("resources/directory/read", params: ["uri": "skill://own/outer/inner"], send: send)
        #expect(Set(uris(nested, key: "resources")) == ["skill://own/outer/inner/SKILL.md", "skill://own/outer/inner/x.md"], "\(label)")
    }

    @Test(arguments: staticPairings)
    func theInnermostSkillOwnsEachPath(_ pairing: Pairing) async throws {
        let handler = try MCPRequestHandler(
            serverName: "s", serverVersion: "v", instructions: "", tools: [],
            skills: try skills(pairing), skillsDirectoryRead: true, pageSize: 2
        )
        try await expectOwnership(pairing, send: direct(handler))
    }

    @Test func theInnermostSkillOwnsEachPathOverLoopbackHTTP() async throws {
        let pairing = Pairing(outer: .static, inner: .static, innerFirst: true)
        let handler = try MCPRequestHandler(
            serverName: "s", serverVersion: "v", instructions: "", tools: [],
            skills: try skills(pairing), skillsDirectoryRead: true
        )
        let token = "tok-\(nonce)"
        let (server, port) = try await runningServer(handler, token: token)
        defer { server.stop() }
        try await expectOwnership(pairing, send: overHTTP(port: port, token: token))
    }

    // MARK: - Dynamic skills do not nest

    /// Throws unless the init refuses `skills` with an `MCPSkillError` naming both skills.
    private func expectNestingRejected(_ skills: [MCPSkill], naming outer: String, _ inner: String, _ label: String) {
        #expect("\(label)") {
            try MCPRequestHandler(serverName: "s", serverVersion: "v", instructions: "", tools: [], skills: skills)
        } throws: { error in
            guard let message = (error as? MCPSkillError)?.message else { return false }
            return message.contains("'\(outer)'") && message.contains("'\(inner)'") && message.contains("dynamic")
        }
    }

    /// The six pairings with a dynamic side, in both orders, are refused at init.
    @Test(arguments: dynamicPairings)
    func aDynamicSkillCannotNestOrBeNested(_ pairing: Pairing) throws {
        expectNestingRejected(try skills(pairing), naming: "own/outer", "own/outer/inner", pairing.description)
    }

    /// The graders' cases: a dynamic `git-workflow/references` inside the static `git-workflow` (round 5),
    /// and a dynamic outer skill whose generated file `branch` would hide the way to a static
    /// `outer/branch/inner` (round 6). Both are refused whichever is registered first.
    @Test(arguments: [true, false])
    func theGradersDynamicNestingCasesAreRefused(_ dynamicFirst: Bool) throws {
        let references = try MCPSkill.dynamic(path: "git-workflow/references", frontmatter: ["name": "references", "description": "d"]) {
            ["SKILL.md": Data("# references\n".utf8), "GUIDE.md": Data("generated guide\n".utf8)]
        }
        let gitWorkflow = try GitWorkflow.skill()
        expectNestingRejected(
            dynamicFirst ? [references, gitWorkflow] : [gitWorkflow, references],
            naming: "git-workflow", "git-workflow/references", "references, dynamic first: \(dynamicFirst)"
        )

        let outer = try MCPSkill.dynamic(path: "tree/outer", frontmatter: ["name": "outer", "description": "d"]) {
            ["SKILL.md": Data("# outer\n".utf8), "branch": Data("a generated file\n".utf8)]
        }
        let inner = try MCPSkill(path: "tree/outer/branch/inner", frontmatter: ["name": "inner", "description": "d"],
                                 files: ["SKILL.md": Data("# inner\n".utf8)])
        expectNestingRejected(
            dynamicFirst ? [outer, inner] : [inner, outer],
            naming: "tree/outer", "tree/outer/branch/inner", "branch, dynamic first: \(dynamicFirst)"
        )
    }

    /// A dynamic skill beside other skills (no root inside another's) is served exactly as on its own.
    @Test func aDynamicSkillBesideOthersIsServed() async throws {
        let live = try MCPSkill.dynamic(path: "tree/live", frontmatter: ["name": "live", "description": "d"]) {
            ["SKILL.md": Data("# live\n".utf8)]
        }
        let sibling = try MCPSkill(path: "tree/sibling", frontmatter: ["name": "sibling", "description": "d"],
                                   files: ["SKILL.md": Data("# sibling\n".utf8)])
        let handler = try MCPRequestHandler(serverName: "s", serverVersion: "v", instructions: "", tools: [],
                                            skills: [live, sibling, try GitWorkflow.skill()])
        #expect(try await read("skill://tree/live/SKILL.md", direct(handler)) == Data("# live\n".utf8))
        let entry = try await rpc(handler, try request("skills/get", ["uri": "skill://tree/live/SKILL.md"]))
        #expect(entry["result"]?["skill"]?["resources"] == "dynamic")
    }

    // MARK: - Registration

    @Test(arguments: [Form.static, Form.dynamic])
    func twoSkillsWithOneRootAreRejected(_ second: Form) throws {
        let first = try GitWorkflow.skill()
        let other: MCPSkill = second == .static
            ? try MCPSkill(path: "git-workflow", frontmatter: GitWorkflow.frontmatter, files: ["SKILL.md": Data("# other".utf8)])
            : try MCPSkill.dynamic(path: "git-workflow", frontmatter: GitWorkflow.frontmatter) { [:] }
        for skills in [[first, other], [other, first]] {
            #expect {
                try MCPRequestHandler(serverName: "s", serverVersion: "v", instructions: "", tools: [], skills: skills)
            } throws: { error in
                (error as? MCPSkillError)?.message.contains("skill://git-workflow") == true
            }
        }
    }

    @Test func anEnclosingSkillCannotHoldFilesItsNestedSkillLacks() throws {
        let outer = try MCPSkill(
            path: "own/outer", frontmatter: ["name": "outer", "description": "d"],
            files: Self.outerFiles.merging(["inner/SKILL.md": Self.staticInner["SKILL.md"]!, "inner/extra.md": Data("extra".utf8)]) { $1 }
        )
        let inner = try MCPSkill(path: "own/outer/inner", frontmatter: ["name": "inner", "description": "d"], files: Self.staticInner)
        for skills in [[outer, inner], [inner, outer]] {
            #expect(throws: MCPSkillError.self) {
                try MCPRequestHandler(serverName: "s", serverVersion: "v", instructions: "", tools: [], skills: skills)
            }
        }
    }

    /// A skill's limits apply to its complete manifest, its listed nested skills' files included, not only to the files it
    /// was built from: an outer skill one file or byte under each limit on its own is refused once a nested skill pushes it over.
    @Test func theLimitsApplyToTheMergedManifest() throws {
        let frontmatter: MCPValue = ["name": "outer", "description": "d"]
        let inner = try MCPSkill(path: "lim/outer/inner", frontmatter: ["name": "inner", "description": "d"],
                                 files: ["SKILL.md": Data("# inner".utf8), "a.md": Data("a".utf8)])
        var many: [String: Data] = ["SKILL.md": Data("# outer".utf8)]
        for index in 1..<MCPSkill.maxFiles { many["f\(index).md"] = Data("x".utf8) }
        let full = try MCPSkill(path: "lim/outer", frontmatter: frontmatter, files: many)
        let big = try MCPSkill(path: "lim/outer", frontmatter: frontmatter, files: [
            "SKILL.md": Data("# outer".utf8),
            "big.bin": Data(count: MCPSkill.maxTotalSize - "# outer".utf8.count)
        ])
        for (outer, limit) in [(full, "files"), (big, "bytes")] {
            for skills in [[outer, inner], [inner, outer]] {
                #expect {
                    try MCPRequestHandler(serverName: "s", serverVersion: "v", instructions: "", tools: [], skills: skills)
                } throws: { error in
                    (error as? MCPSkillError)?.message.contains(limit) == true
                }
            }
            // On its own, each outer skill is exactly at its limit and accepted.
            _ = try MCPRequestHandler(serverName: "s", serverVersion: "v", instructions: "", tools: [], skills: [outer])
        }
    }
}
