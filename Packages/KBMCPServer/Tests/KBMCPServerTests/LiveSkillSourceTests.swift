import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import KBMCPServer

/// A handler built with `skillSource:` takes one snapshot per skills request: what it lists, the
/// digests and sizes it publishes and the bytes it reads always agree with the source's current
/// skills, a bad snapshot fails only its own request, and the capability never depends on one.
@Suite struct LiveSkillSourceTests {
    let nonce = UUID().uuidString

    // MARK: - Fixtures

    /// A static skill whose `SKILL.md` begins with exactly its front matter: `---`, the `name` and
    /// `description` lines, `---`, then `body`. `files` are its other files, as text.
    static func skill(
        _ path: String,
        description: String,
        body: String,
        files: [String: String] = [:],
        listed: Bool = true
    ) throws -> MCPSkill {
        let name = try #require(path.split(separator: "/").last.map(String.init))
        var data = files.mapValues { Data($0.utf8) }
        data["SKILL.md"] = Data(skillMD(name: name, description: description, body: body).utf8)
        return try MCPSkill(
            path: path,
            frontmatter: ["name": .string(name), "description": .string(description)],
            files: data,
            listed: listed
        )
    }

    static func skillMD(name: String, description: String, body: String) -> String {
        "---\nname: \(name)\ndescription: \(description)\n---\n\(body)"
    }

    /// Revision `n` of `team/outer` and its nested `team/outer/inner`: every byte and length depends
    /// on `n`, and each description is `rev <n>`. The outer skill holds none of the inner's files.
    static func revision(_ n: Int) throws -> [MCPSkill] {
        [
            try skill("team/outer", description: "rev \(n)", body: outerBody(n)),
            try skill("team/outer/inner", description: "rev \(n)", body: innerBody(n))
        ]
    }

    static func outerBody(_ n: Int) -> String { "# Outer rev \(n)\n" + String(repeating: "o", count: n) + "\n" }
    static func innerBody(_ n: Int) -> String { "# Inner rev \(n)\n" + String(repeating: "i", count: 2 * n) + "\n" }
    static func outerMD(_ n: Int) -> Data { Data(skillMD(name: "outer", description: "rev \(n)", body: outerBody(n)).utf8) }
    static func innerMD(_ n: Int) -> Data { Data(skillMD(name: "inner", description: "rev \(n)", body: innerBody(n)).utf8) }

    struct SourceDown: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    /// A kind of bad snapshot and the text its `-32603` message must carry.
    struct BadKind {
        let name: String
        let snapshot: LiveSource.Snapshot
        let message: String
    }

    /// The four bad snapshots, the throwing source first. Every skill in them is built validly.
    func badKinds() throws -> [BadKind] {
        let downText = "source-down-\(nonce)"
        let sharedA = try Self.skill("dup", description: "One.", body: "one\n")
        let sharedB = try Self.skill("dup", description: "Two.", body: "two\n")
        let manyFiles = { (prefix: String) in
            Dictionary(uniqueKeysWithValues: (0..<299).map { (prefix + String(format: "%03d.md", $0), "file \($0)\n") })
        }
        let wideOuter = try Self.skill("wide/outer", description: "Outer.", body: "outer\n", files: manyFiles("o"))
        let wideInner = try Self.skill("wide/outer/inner", description: "Inner.", body: "inner\n", files: manyFiles("i"))
        let heavy = Data(repeating: 0x61, count: 8_500_000)
        let heavyOuter = try MCPSkill(
            path: "heavy/outer",
            frontmatter: ["name": "outer", "description": "Outer."],
            files: ["SKILL.md": Data(Self.skillMD(name: "outer", description: "Outer.", body: "").utf8), "outer.bin": heavy]
        )
        let heavyInner = try MCPSkill(
            path: "heavy/outer/inner",
            frontmatter: ["name": "inner", "description": "Inner."],
            files: ["SKILL.md": Data(Self.skillMD(name: "inner", description: "Inner.", body: "").utf8), "inner.bin": heavy]
        )
        return [
            BadKind(name: "throwing source", snapshot: { _ in throw SourceDown(text: downText) }, message: downText),
            BadKind(name: "shared root", snapshot: { _ in [sharedA, sharedB] }, message: "share the root"),
            BadKind(
                name: "too many files",
                snapshot: { _ in [wideOuter, wideInner] },
                message: "files with its nested skills; the limit is 512"
            ),
            BadKind(
                name: "too many bytes",
                snapshot: { _ in [heavyOuter, heavyInner] },
                message: "bytes with its nested skills; the limit is 16777216"
            )
        ]
    }

    // MARK: - Helpers

    private func liveHandler(
        _ source: LiveSource,
        directoryRead: Bool = true,
        pageSize: Int = MCPRequestHandler.defaultPageSize
    ) -> MCPRequestHandler {
        MCPRequestHandler(
            serverName: "srv-\(nonce)",
            serverVersion: "v-\(nonce)",
            instructions: "ins-\(nonce)",
            tools: [echoTool(nonce: nonce)],
            skillSource: { try source() },
            skillsDirectoryRead: directoryRead,
            pageSize: pageSize
        )
    }

    /// `sha256:` and lowercase hex, computed here, independently of the code under test.
    private func digest(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func call(_ handler: MCPRequestHandler, _ method: String, _ params: MCPValue = [:]) async throws -> MCPValue {
        try await rpc(handler, try request(method, params))
    }

    private func result(_ handler: MCPRequestHandler, _ method: String, _ params: MCPValue = [:]) async throws -> MCPValue {
        let reply = try await call(handler, method, params)
        return try #require(reply["result"], "\(method) answered no result: \(reply)")
    }

    /// The bytes `resources/read` returns for `uri`.
    private func readBytes(_ handler: MCPRequestHandler, _ uri: String) async throws -> Data {
        let reply = try await call(handler, "resources/read", ["uri": .string(uri)])
        let content = try #require(reply["result"]?["contents"]?.arrayValue?.first, "no contents for \(uri): \(reply)")
        if let text = content["text"]?.stringValue { return Data(text.utf8) }
        return try #require(Data(base64Encoded: content["blob"]?.stringValue ?? ""), "no body for \(uri)")
    }

    /// The `key: value` lines between a `SKILL.md`'s opening `---` and the next `---`.
    private func frontmatter(of data: Data) throws -> MCPValue {
        let text = try utf8(data)
        #expect(text.hasPrefix("---\n"))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
        var result: [String: MCPValue] = [:]
        for line in lines {
            if line == "---" { return .object(result) }
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else {
                Issue.record("not a key: value line: \(line)")
                continue
            }
            result[parts[0]] = .string(parts[1].trimmingCharacters(in: .whitespaces))
        }
        Issue.record("front matter does not end")
        return .object(result)
    }

    /// Every manifest entry's `digest` and `size` describe the bytes `resources/read` returns for its
    /// `uri`; answers the manifest as uri → digest.
    @discardableResult
    private func expectManifestMatchesReads(
        _ entry: MCPValue?,
        _ handler: MCPRequestHandler,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> [String: String] {
        let resources = try #require(entry?["resources"]?.arrayValue, "no manifest: \(String(describing: entry))")
        var manifest: [String: String] = [:]
        for resource in resources {
            let uri = try #require(resource["uri"]?.stringValue)
            let bytes = try await readBytes(handler, uri)
            #expect(resource["digest"]?.stringValue == digest(bytes), "\(uri)", sourceLocation: sourceLocation)
            #expect(resource["size"]?.intValue == bytes.count, "\(uri)", sourceLocation: sourceLocation)
            manifest[uri] = resource["digest"]?.stringValue
        }
        return manifest
    }

    private func skillEntries(_ handler: MCPRequestHandler) async throws -> [MCPValue] {
        try await allPages("skills/list", send: direct(handler)).flatMap { $0["skills"]?.arrayValue ?? [] }
    }

    private func listedResources(_ handler: MCPRequestHandler) async throws -> [MCPValue] {
        try await allPages("resources/list", send: direct(handler)).flatMap { $0["resources"]?.arrayValue ?? [] }
    }

    private func expectError(
        _ reply: MCPValue,
        code: Int,
        containing text: String? = nil,
        _ comment: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(reply["error"]?["code"]?.intValue == code, "\(comment): \(reply)", sourceLocation: sourceLocation)
        #expect(reply["result"] == nil, "\(comment): \(reply)", sourceLocation: sourceLocation)
        if let text {
            let message = reply["error"]?["message"]?.stringValue ?? ""
            #expect(message.contains(text), "\(comment): \(message)", sourceLocation: sourceLocation)
        }
    }

    /// The five methods a skills request can be, each with params that resolve in `GitWorkflow`.
    static let skillsMethods: [(String, MCPValue)] = [
        ("skills/list", [:]),
        ("skills/get", ["uri": .string(GitWorkflow.uri)]),
        ("resources/list", [:]),
        ("resources/read", ["uri": .string(GitWorkflow.uri)]),
        ("resources/directory/read", ["uri": "skill://git-workflow"])
    ]

    // MARK: - Edits

    @Test func anEditedSkillIsServedWithMatchingDigests() async throws {
        let v1 = try Self.skill("s", description: "Version one.", body: "# S\nOld body.\n", files: ["old.md": "old\n"])
        let v2 = try Self.skill(
            "s", description: "Version two, after the edit.", body: "# S\nThe new body, longer than the old one.\n",
            files: ["new.md": "new file\n"]
        )
        let source = LiveSource { _ in [v1] }
        let handler = liveHandler(source)

        let before = try await result(handler, "skills/get", ["uri": "skill://s/SKILL.md"])
        let oldDigests = try await expectManifestMatchesReads(before["skill"], handler)
        let oldSkillMD = try await readBytes(handler, "skill://s/SKILL.md")

        source.set([v2])
        let newSkillMD = try await readBytes(handler, "skill://s/SKILL.md")
        #expect(newSkillMD.count != oldSkillMD.count)
        let v2Frontmatter: MCPValue = ["name": "s", "description": "Version two, after the edit."]
        let readFrontmatter = try frontmatter(of: newSkillMD)
        #expect(readFrontmatter == v2Frontmatter)

        let listed = try await skillEntries(handler)
        #expect(listed.compactMap { $0["uri"]?.stringValue } == ["skill://s/SKILL.md"])
        let got = try await result(handler, "skills/get", ["uri": "skill://s/SKILL.md"])["skill"]
        for (label, entry) in [("skills/list", listed.first), ("skills/get", got)] {
            #expect(entry?["frontmatter"] == v2Frontmatter, "\(label)")
            #expect(entry?["frontmatter"] == readFrontmatter, "\(label)")
            let manifest = try await expectManifestMatchesReads(entry, handler)
            #expect(Set(manifest.keys) == ["skill://s/SKILL.md", "skill://s/new.md"], "\(label)")
            #expect(manifest["skill://s/SKILL.md"] == digest(newSkillMD), "\(label)")
            #expect(manifest["skill://s/SKILL.md"] != oldDigests["skill://s/SKILL.md"], "\(label)")
        }

        let resources = try await listedResources(handler)
        #expect(Set(resources.compactMap { $0["uri"]?.stringValue }) == ["skill://s/SKILL.md", "skill://s/new.md"])
        let skillResource = resources.first(where: { $0["uri"]?.stringValue == "skill://s/SKILL.md" })
        #expect(skillResource?["description"]?.stringValue == "Version two, after the edit.")
        for resource in resources {
            let uri = try #require(resource["uri"]?.stringValue)
            let bytes = try await readBytes(handler, uri)
            #expect(resource["size"]?.intValue == bytes.count, "\(uri)")
        }

        let children = try await allPages("resources/directory/read", params: ["uri": "skill://s"], send: direct(handler))
            .flatMap { $0["resources"]?.arrayValue ?? [] }
        #expect(Set(children.compactMap { $0["uri"]?.stringValue }) == ["skill://s/SKILL.md", "skill://s/new.md"])
        for child in children {
            let uri = try #require(child["uri"]?.stringValue)
            let bytes = try await readBytes(handler, uri)
            #expect(child["size"]?.intValue == bytes.count, "\(uri)")
        }
    }

    @Test func addedRemovedAndUnlistedSkillsFollowTheSource() async throws {
        let a = try Self.skill("a", description: "First.", body: "a\n")
        let b = try Self.skill("b", description: "Added.", body: "b\n", files: ["ref/b.md": "b ref\n"])
        let c = try Self.skill("c", description: "Unlisted.", body: "c\n", listed: false)
        let source = LiveSource { _ in [a] }
        let handler = liveHandler(source)
        #expect(try await skillEntries(handler).compactMap { $0["uri"]?.stringValue } == ["skill://a/SKILL.md"])

        source.set([b, c])
        #expect(try await skillEntries(handler).compactMap { $0["uri"]?.stringValue } == ["skill://b/SKILL.md"])
        let resources = Set(try await listedResources(handler).compactMap { $0["uri"]?.stringValue })
        #expect(resources == ["skill://b/SKILL.md", "skill://b/ref/b.md"])
        #expect(!resources.contains { $0.hasPrefix("skill://a/") || $0.hasPrefix("skill://c/") })

        expectError(try await call(handler, "skills/get", ["uri": "skill://a/SKILL.md"]), code: -32602, "removed skills/get")
        expectError(try await call(handler, "resources/read", ["uri": "skill://a/SKILL.md"]), code: -32602, "removed read")
        expectError(
            try await call(handler, "resources/directory/read", ["uri": "skill://a"]), code: -32602, "removed directory"
        )

        let bChildren = try await result(handler, "resources/directory/read", ["uri": "skill://b"])
        #expect(Set(uris([bChildren], key: "resources")) == ["skill://b/SKILL.md", "skill://b/ref"])

        let cEntry = try await result(handler, "skills/get", ["uri": "skill://c/SKILL.md"])["skill"]
        #expect(cEntry?["uri"]?.stringValue == "skill://c/SKILL.md")
        #expect(cEntry?["frontmatter"] == ["name": "c", "description": "Unlisted."])
    }

    // MARK: - One snapshot per request

    @Test func oneRequestSeesOneSnapshot() async throws {
        let source = LiveSource { n in try Self.revision(n) }
        let handler = liveHandler(source)
        var previous: Int?
        func expectNext(_ n: Int, _ label: String) {
            if let previous { #expect(n == previous + 1, "\(label): revision \(n) after \(previous)") }
            previous = n
        }
        for round in 0..<3 {
            let entry = try await result(handler, "skills/get", ["uri": "skill://team/outer/SKILL.md"])["skill"]
            let description = try #require(entry?["frontmatter"]?["description"]?.stringValue)
            let n = try #require(Int(description.dropFirst("rev ".count)), "\(description)")
            expectNext(n, "skills/get \(round)")
            var manifest: [String: String] = [:]
            for resource in entry?["resources"]?.arrayValue ?? [] {
                if let uri = resource["uri"]?.stringValue { manifest[uri] = resource["digest"]?.stringValue }
            }
            #expect(manifest["skill://team/outer/SKILL.md"] == digest(Self.outerMD(n)), "outer, revision \(n)")
            #expect(manifest["skill://team/outer/inner/SKILL.md"] == digest(Self.innerMD(n)), "inner, revision \(n)")

            let resources = try await result(handler, "resources/list")["resources"]?.arrayValue ?? []
            let outerResource = resources.first(where: { $0["uri"]?.stringValue == "skill://team/outer/SKILL.md" })
            let innerResource = resources.first(where: { $0["uri"]?.stringValue == "skill://team/outer/inner/SKILL.md" })
            let outer = try #require(outerResource, "no outer SKILL.md resource")
            let inner = try #require(innerResource, "no inner SKILL.md resource")
            let listedDescription = try #require(outer["description"]?.stringValue)
            let m = try #require(Int(listedDescription.dropFirst("rev ".count)), "\(listedDescription)")
            expectNext(m, "resources/list \(round)")
            #expect(inner["description"]?.stringValue == "rev \(m)")
            #expect(outer["size"]?.intValue == Self.outerMD(m).count, "outer size, revision \(m)")
            #expect(inner["size"]?.intValue == Self.innerMD(m).count, "inner size, revision \(m)")
        }
        #expect(source.calls == 6)
    }

    @Test func theSourceIsCalledOncePerSkillsRequestAndNeverOtherwise() async throws {
        let source = LiveSource { _ in try Layout.skills() }
        let handler = liveHandler(source)
        let skillsRequests: [(String, MCPValue)] = [
            ("skills/list", [:]),
            ("skills/get", ["uri": "skill://acme/layout/SKILL.md"]),
            ("resources/list", [:]),
            ("resources/read", ["uri": "skill://acme/layout/grids/cols.md"]),
            ("resources/directory/read", ["uri": "skill://acme/layout"])
        ]
        for (method, params) in skillsRequests {
            let before = source.calls
            let reply = try await call(handler, method, params)
            #expect(reply["result"] != nil, "\(method): \(reply)")
            #expect(source.calls == before + 1, "\(method) called the source \(source.calls - before) times")
        }

        let others: [(String, String)] = [
            ("initialize", try request("initialize", ["protocolVersion": "2025-06-18"])),
            ("ping", try request("ping")),
            ("tools/list", try request("tools/list")),
            ("tools/call", try callBody("echo", msg: "hi")),
            ("unknown", try request("nope/never"))
        ]
        for (label, body) in others {
            let before = source.calls
            let reply = try await rpc(handler, body)
            let expectedCode: Int? = label == "unknown" ? -32601 : nil
            #expect(reply["error"]?["code"]?.intValue == expectedCode, "\(label): \(reply)")
            #expect(source.calls == before, "\(label) called the source")
        }
        let beforeNotification = source.calls
        #expect(await handler.handle(body: Data(notificationBody.utf8)) == nil)
        #expect(source.calls == beforeNotification, "notifications/initialized called the source")
    }

    // MARK: - Bad snapshots

    @Test func aBadSnapshotAnswersInternalErrorOnEveryMethod() async throws {
        let kinds = try badKinds()
        for kind in kinds {
            let source = LiveSource(kind.snapshot)
            let handler = liveHandler(source)
            for (method, params) in Self.skillsMethods {
                let reply = try await call(handler, method, params)
                expectError(reply, code: -32603, containing: kind.message, "\(kind.name), \(method)")
            }
        }
    }

    @Test func theNextGoodSnapshotIsServedAfterEachFailure() async throws {
        let git = try GitWorkflow.skill()
        let kinds = try badKinds()
        let source = LiveSource { _ in [] }
        let handler = liveHandler(source)
        for kind in kinds {
            source.set(kind.snapshot)
            expectError(try await call(handler, "skills/list"), code: -32603, containing: kind.message, "\(kind.name) first")

            source.set([git])
            let listed = try await skillEntries(handler)
            #expect(listed.compactMap { $0["uri"]?.stringValue } == [GitWorkflow.uri], "after \(kind.name)")
            let entry = try await result(handler, "skills/get", ["uri": .string(GitWorkflow.uri)])["skill"]
            var manifest: [String: String] = [:]
            for resource in entry?["resources"]?.arrayValue ?? [] {
                if let uri = resource["uri"]?.stringValue { manifest[uri] = resource["digest"]?.stringValue }
            }
            #expect(manifest == [GitWorkflow.uri: GitWorkflow.skillMDDigest, GitWorkflow.guideURI: GitWorkflow.guideDigest])
            var sizes: [String: Int] = [:]
            for resource in try await listedResources(handler) {
                if let uri = resource["uri"]?.stringValue { sizes[uri] = resource["size"]?.intValue }
            }
            #expect(sizes == [GitWorkflow.uri: 263, GitWorkflow.guideURI: 58], "after \(kind.name)")
            #expect(try await readBytes(handler, GitWorkflow.uri) == Data(GitWorkflow.skillMD.utf8), "after \(kind.name)")
            let root = try await result(handler, "resources/directory/read", ["uri": "skill://git-workflow"])
            #expect(
                Set(uris([root], key: "resources")) == [GitWorkflow.uri, "skill://git-workflow/references"],
                "after \(kind.name)"
            )

            source.set(kind.snapshot)
            expectError(try await call(handler, "skills/list"), code: -32603, containing: kind.message, "\(kind.name) again")
        }
    }

    // MARK: - Capability and shape

    @Test func anEmptySnapshotKeepsTheCapability() async throws {
        let handler = liveHandler(LiveSource { _ in [] })
        let initialized = try await result(handler, "initialize", ["protocolVersion": "2025-06-18"])
        #expect(initialized["capabilities"]?["resources"] != nil)
        let skillsExtension = initialized["capabilities"]?["extensions"]?["io.modelcontextprotocol/skills"]
        #expect(skillsExtension?["directoryRead"]?.boolValue == true)
        #expect(try await result(handler, "skills/list") == ["skills": []])
        #expect(try await result(handler, "resources/list") == ["resources": []])

        let downText = "source-down-\(nonce)"
        let throwing = liveHandler(LiveSource { _ in throw SourceDown(text: downText) })
        let declared = try await result(throwing, "initialize", ["protocolVersion": "2025-06-18"])
        #expect(declared["capabilities"]?["extensions"]?["io.modelcontextprotocol/skills"] != nil)
        #expect(declared["capabilities"]?["resources"] != nil)
    }

    @Test func liveStaticSkillsCarryDigestsAndPage() async throws {
        let one = try Self.skill("one", description: "First page.", body: "one\n", files: ["notes.md": "notes\n"])
        let two = try Self.skill("two", description: "Second page.", body: "two\n")
        let handler = liveHandler(LiveSource { _ in [one, two] }, pageSize: 1)
        let pages = try await allPages("skills/list", send: direct(handler))
        #expect(pages.count == 2)
        #expect(pages.compactMap { $0["nextCursor"] }.count == 1)
        let entries = pages.flatMap { $0["skills"]?.arrayValue ?? [] }
        #expect(entries.compactMap { $0["uri"]?.stringValue } == ["skill://one/SKILL.md", "skill://two/SKILL.md"])
        for entry in entries {
            #expect(entry["resources"]?.stringValue == nil, "a static skill is never \"dynamic\"")
            for resource in entry["resources"]?.arrayValue ?? [] {
                #expect(keySet(resource) == ["uri", "digest", "size"])
            }
            try await expectManifestMatchesReads(entry, handler)
        }
    }

    // MARK: - Source compatibility

    @Test func legacyInitializersStillCompile() async throws {
        let tools = [echoTool(nonce: nonce)]
        let git = try GitWorkflow.skill()
        let provider = memoryProvider(nonce: nonce, count: 2)
        let plain = MCPRequestHandler(serverName: "a", serverVersion: "1", instructions: "i", tools: tools)
        let skills = try MCPRequestHandler(serverName: "a", serverVersion: "1", instructions: "i", tools: tools, skills: [git])
        let resources = try MCPRequestHandler(
            serverName: "a", serverVersion: "1", instructions: "i", tools: tools, resources: provider
        )
        let paged = try MCPRequestHandler(
            serverName: "a", serverVersion: "1", instructions: "i", tools: tools,
            skills: [git], skillsDirectoryRead: true, pageSize: 1
        )
        let full = try MCPRequestHandler(
            serverName: "a", serverVersion: "1", instructions: "i", tools: tools,
            resources: provider, skills: [git], skillsDirectoryRead: true, pageSize: 1
        )

        let extensionKey = "io.modelcontextprotocol/skills"
        func capabilities(_ handler: MCPRequestHandler) async throws -> MCPValue? {
            try await result(handler, "initialize", ["protocolVersion": "2025-06-18"])["capabilities"]
        }
        #expect(try await capabilities(plain)?["extensions"] == nil)
        #expect(try await capabilities(plain)?["resources"] == nil)
        #expect(try await capabilities(skills)?["extensions"]?[extensionKey] == MCPValue.object([:]))
        #expect(try await capabilities(resources)?["extensions"] == nil)
        #expect(try await capabilities(resources)?["resources"] != nil)
        #expect(try await capabilities(paged)?["extensions"]?[extensionKey]?["directoryRead"]?.boolValue == true)
        #expect(paged.pageSize == 1 && full.pageSize == 1)
        #expect(try await skillEntries(skills).compactMap { $0["uri"]?.stringValue } == [GitWorkflow.uri])
        #expect(try await listedResources(full).count == 4)

        // The array path still checks the tree at init.
        let sharedA = try Self.skill("dup", description: "One.", body: "one\n")
        let sharedB = try Self.skill("dup", description: "Two.", body: "two\n")
        #expect(throws: MCPSkillError.self) {
            try MCPRequestHandler(serverName: "a", serverVersion: "1", instructions: "i", tools: tools, skills: [sharedA, sharedB])
        }
    }
}

/// A skill source a test drives. Each call is numbered from 1 and answered by the current
/// `snapshot`, which the test can swap between requests.
final class LiveSource: Sendable {
    typealias Snapshot = @Sendable (_ call: Int) throws -> [MCPSkill]

    private let state: Mutex<(calls: Int, snapshot: Snapshot)>

    init(_ snapshot: @escaping Snapshot) {
        state = Mutex((calls: 0, snapshot: snapshot))
    }

    /// How many times the handler has called the source.
    var calls: Int { state.withLock { $0.calls } }

    func set(_ snapshot: @escaping Snapshot) {
        state.withLock { $0.snapshot = snapshot }
    }

    func set(_ skills: [MCPSkill]) {
        set { _ in skills }
    }

    func callAsFunction() throws -> [MCPSkill] {
        let (call, snapshot) = state.withLock { state -> (Int, Snapshot) in
            state.calls += 1
            return (state.calls, state.snapshot)
        }
        return try snapshot(call)
    }
}
