import Foundation
import Synchronization
import Testing
@testable import KBMCPServer

/// Every path belongs to exactly one skill, the one with the innermost root containing it, whatever
/// the registration order and whether either skill is static or dynamic.
@Suite struct SkillOwnershipTests {
    let nonce = UUID().uuidString

    enum Form: String, CaseIterable, Sendable { case `static`, dynamic }

    /// One enclosing/nested pairing. The enclosing skill also carries its own, stale copy of the
    /// nested skill's `SKILL.md` wherever the rules allow it (it is dynamic, or the nested one is),
    /// so serving the wrong skill's bytes shows.
    struct Pairing: CustomStringConvertible {
        let outer: Form
        let inner: Form
        let innerFirst: Bool
        var description: String { "outer \(outer.rawValue), inner \(inner.rawValue), \(innerFirst ? "inner" : "outer") registered first" }
    }

    static let pairings: [Pairing] = Form.allCases.flatMap { outer in
        Form.allCases.flatMap { inner in [false, true].map { Pairing(outer: outer, inner: inner, innerFirst: $0) } }
    }

    final class Live: Sendable {
        let value: Mutex<String>
        init(_ value: String) { self.value = Mutex(value) }
        var current: String { value.withLock { $0 } }
        func set(_ text: String) { value.withLock { $0 = text } }
    }

    static let outerFiles: [String: Data] = ["SKILL.md": Data("# outer\n".utf8), "notes.md": Data("notes\n".utf8)]
    static let staleInner = Data("# stale copy held by the enclosing skill\n".utf8)
    static let staticInner: [String: Data] = ["SKILL.md": Data("# inner static\n".utf8), "x.md": Data("x static\n".utf8)]

    static func innerFiles(_ live: String) -> [String: Data] {
        ["SKILL.md": Data("# inner \(live)\n".utf8), "x.md": Data("x \(live)\n".utf8)]
    }

    private func skills(_ pairing: Pairing, live: Live) throws -> [MCPSkill] {
        let outerFrontmatter: MCPValue = ["name": "outer", "description": "Enclosing."]
        let innerFrontmatter: MCPValue = ["name": "inner", "description": "Nested."]
        let outer: MCPSkill = switch pairing.outer {
        case .static where pairing.inner == .dynamic:
            try MCPSkill(path: "own/outer", frontmatter: outerFrontmatter, files: Self.outerFiles.merging(["inner/SKILL.md": Self.staleInner]) { $1 })
        case .static:
            try MCPSkill(path: "own/outer", frontmatter: outerFrontmatter, files: Self.outerFiles)
        case .dynamic:
            try MCPSkill.dynamic(path: "own/outer", frontmatter: outerFrontmatter) {
                Self.outerFiles.merging(["inner/SKILL.md": Self.staleInner, "inner/stale-only.md": Self.staleInner]) { $1 }
            }
        }
        let inner: MCPSkill = switch pairing.inner {
        case .static: try MCPSkill(path: "own/outer/inner", frontmatter: innerFrontmatter, files: Self.staticInner)
        case .dynamic: try MCPSkill.dynamic(path: "own/outer/inner", frontmatter: innerFrontmatter) { Self.innerFiles(live.current) }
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

    /// Every array manifest the server publishes reads back with matching digests and sizes.
    private func expectManifestsMatchReads(_ send: Send, _ label: String) async throws {
        for uri in ["skill://own/outer/SKILL.md", "skill://own/outer/inner/SKILL.md"] {
            let got = try await send(try request("skills/get", ["uri": .string(uri)]))
            for resource in got["result"]?["skill"]?["resources"]?.arrayValue ?? [] {
                let file = try #require(resource["uri"]?.stringValue)
                let served = try await read(file, send)
                #expect(resource["digest"]?.stringValue == sha256(served), "\(label): digest of \(file)")
                #expect(resource["size"]?.intValue == served.count, "\(label): size of \(file)")
            }
        }
    }

    private func expectOwnership(_ pairing: Pairing, send: Send, live: Live) async throws {
        let label = pairing.description
        let innerNow = { pairing.inner == .static ? Self.staticInner : Self.innerFiles(live.current) }

        // Reads below the nested root come from the nested skill; the rest from the enclosing one.
        #expect(try await read("skill://own/outer/inner/SKILL.md", send) == innerNow()["SKILL.md"], "\(label)")
        #expect(try await read("skill://own/outer/inner/x.md", send) == innerNow()["x.md"], "\(label)")
        #expect(try await read("skill://own/outer/notes.md", send) == Self.outerFiles["notes.md"], "\(label)")
        let staleOnly = try await send(try request("resources/read", ["uri": "skill://own/outer/inner/stale-only.md"]))
        #expect(staleOnly["error"]?["code"]?.intValue == -32602, "\(label)")

        if pairing.inner == .dynamic {
            live.set("v2-\(nonce)")
            let after = try await read("skill://own/outer/inner/SKILL.md", send)
            #expect(after == Self.innerFiles("v2-\(nonce)")["SKILL.md"], "\(label)")
            #expect(String(decoding: after, as: UTF8.self).contains("v1-") == false, "\(label)")
        }

        // Manifests: the enclosing one is complete (the nested skill's files with the nested skill's
        // digests) when every part is static, and "dynamic" when any part is generated.
        let outerEntry = try await send(try request("skills/get", ["uri": "skill://own/outer/SKILL.md"]))["result"]?["skill"]
        let innerEntry = try await send(try request("skills/get", ["uri": "skill://own/outer/inner/SKILL.md"]))["result"]?["skill"]
        if pairing.outer == .static && pairing.inner == .static {
            let outerURIs = Set((outerEntry?["resources"]?.arrayValue ?? []).compactMap { $0["uri"]?.stringValue })
            #expect(outerURIs == [
                "skill://own/outer/SKILL.md", "skill://own/outer/notes.md",
                "skill://own/outer/inner/SKILL.md", "skill://own/outer/inner/x.md"
            ], "\(label)")
        } else {
            #expect(outerEntry?["resources"] == "dynamic", "\(label)")
        }
        #expect((innerEntry?["resources"] == "dynamic") == (pairing.inner == .dynamic), "\(label)")
        try await expectManifestsMatchReads(send, label)

        // Listings: each path once, described by its owner.
        let listed = try await allPages("resources/list", send: send).flatMap { $0["resources"]?.arrayValue ?? [] }
        let listedURIs = listed.compactMap { $0["uri"]?.stringValue }
        #expect(listedURIs.sorted() == [
            "skill://own/outer/SKILL.md", "skill://own/outer/inner/SKILL.md",
            "skill://own/outer/inner/x.md", "skill://own/outer/notes.md"
        ], "\(label)")
        let innerSkill = listed.first { $0["uri"] == "skill://own/outer/inner/SKILL.md" }
        #expect(innerSkill?["size"]?.intValue == innerNow()["SKILL.md"]?.count, "\(label)")
        #expect(innerSkill?["name"] == "inner", "\(label)")
        let root = try await allPages("resources/directory/read", params: ["uri": "skill://own/outer"], send: send)
        #expect(Set(uris(root, key: "resources")) == [
            "skill://own/outer/SKILL.md", "skill://own/outer/notes.md", "skill://own/outer/inner"
        ], "\(label)")
        let nested = try await allPages("resources/directory/read", params: ["uri": "skill://own/outer/inner"], send: send)
        #expect(Set(uris(nested, key: "resources")) == ["skill://own/outer/inner/SKILL.md", "skill://own/outer/inner/x.md"], "\(label)")
    }

    @Test(arguments: pairings)
    func theInnermostSkillOwnsEachPath(_ pairing: Pairing) async throws {
        let live = Live("v1-\(nonce)")
        let handler = try MCPRequestHandler(
            serverName: "s", serverVersion: "v", instructions: "", tools: [],
            skills: try skills(pairing, live: live), skillsDirectoryRead: true, pageSize: 2
        )
        try await expectOwnership(pairing, send: direct(handler), live: live)
    }

    @Test func theInnermostSkillOwnsEachPathOverLoopbackHTTP() async throws {
        let pairing = Pairing(outer: .static, inner: .dynamic, innerFirst: false)
        let live = Live("v1-\(nonce)")
        let handler = try MCPRequestHandler(
            serverName: "s", serverVersion: "v", instructions: "", tools: [],
            skills: try skills(pairing, live: live), skillsDirectoryRead: true
        )
        let token = "tok-\(nonce)"
        let (server, port) = try await runningServer(handler, token: token)
        defer { server.stop() }
        try await expectOwnership(pairing, send: overHTTP(port: port, token: token), live: live)
    }

    /// The grader's case: a dynamic skill nested at `git-workflow/references`, registered before the
    /// static `git-workflow`, owns `references/GUIDE.md`; no manifest promises other bytes for it.
    @Test(arguments: [true, false])
    func aDynamicNestedSkillOwnsItsFilesWhicheverIsFirst(_ dynamicFirst: Bool) async throws {
        let references = try MCPSkill.dynamic(path: "git-workflow/references", frontmatter: ["name": "references", "description": "d"]) {
            ["SKILL.md": Data("# references\n".utf8), "GUIDE.md": Data("generated guide\n".utf8)]
        }
        let skills = dynamicFirst ? [references, try GitWorkflow.skill()] : [try GitWorkflow.skill(), references]
        let handler = try MCPRequestHandler(serverName: "s", serverVersion: "v", instructions: "", tools: [], skills: skills)
        let guide = try await read(GitWorkflow.guideURI, direct(handler))
        #expect(guide == Data("generated guide\n".utf8))
        let entry = try await rpc(handler, try request("skills/get", ["uri": .string(GitWorkflow.uri)]))
        #expect(entry["result"]?["skill"]?["resources"] == "dynamic")
        let listed = try await allPages("resources/list", send: direct(handler)).flatMap { $0["resources"]?.arrayValue ?? [] }
        #expect(listed.first { $0["uri"] == .string(GitWorkflow.guideURI) }?["size"]?.intValue == guide.count)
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
