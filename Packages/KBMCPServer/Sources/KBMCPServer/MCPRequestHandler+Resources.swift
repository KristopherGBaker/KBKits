import Foundation

/// A JSON-RPC error a method answers with instead of a result.
struct RPCError: Error {
    let code: Int
    let message: String
    var data: MCPValue?

    static func invalidParams(_ message: String, uri: MCPValue? = nil) -> RPCError {
        RPCError(code: -32602, message: message, data: uri.map { ["uri": $0] })
    }

    static func internalError(_ error: any Error) -> RPCError {
        RPCError(code: -32603, message: "Internal error: \(error.localizedDescription)")
    }
}

// MARK: - Resources, skills and directory reads

extension MCPRequestHandler {
    static let skillsExtension = "io.modelcontextprotocol/skills"
    static let directoryMimeType = "inode/directory"
    private static let cursorPrefix = "kbmcp:"

    var servesResources: Bool { resourceProvider != nil || skillSource != nil }

    /// Answers a method this handler serves only when configured for it; nil means the method is
    /// not served here (`-32601`).
    ///
    /// Each served method takes one snapshot of the skills (`skillTree()`) and answers from it alone,
    /// so a listing, a manifest and a read in one answer never come from two calls of a live source.
    /// A source that throws, or a snapshot that fails the tree checks, is `-32603` for this request.
    func handleExtension(method: String, params: MCPValue) async -> Result<MCPValue, RPCError>? {
        let servesSkills = skillSource != nil
        let run: ((SkillTree) async throws -> MCPValue)?
        switch method {
        case "resources/list" where servesResources:
            run = { try await self.listResources(params: params, in: $0) }
        case "resources/read" where servesResources:
            run = { try await self.readResource(params: params, in: $0) }
        case "skills/list" where servesSkills:
            run = { try self.listSkills(params: params, in: $0) }
        case "skills/get" where servesSkills:
            run = { try await self.getSkill(params: params, in: $0) }
        case "resources/directory/read" where directoryRead:
            run = { try await self.readDirectory(params: params, in: $0) }
        default:
            run = nil
        }
        guard let run else { return nil }
        do {
            return .success(try await run(try await skillTree()))
        } catch let error as RPCError {
            return .failure(error)
        } catch {
            return .failure(.internalError(error))
        }
    }

    // MARK: - Methods

    /// The provider's resources, then every listed skill's own files, each URI once.
    ///
    /// Every skill path belongs to exactly one skill, its owner (see `SkillTree.owner(of:)`), and is
    /// listed only when that owner is listed. A provider entry is dropped when its URI is a skill's
    /// file, or when the skill owning its path is unlisted, so the listing never disagrees with a
    /// manifest and never reveals an unlisted skill.
    private func listResources(params: MCPValue, in tree: SkillTree) async throws -> MCPValue {
        var skillFiles: [MCPResource] = []
        var owned = Set<String>()
        for skill in tree.skills {
            for file in try await tree.ownFiles(of: skill) {
                let resource = tree.resource(for: file, of: skill)
                owned.insert(resource.uri)
                if skill.listed { skillFiles.append(resource) }
            }
        }
        // A provider URI is compared in its canonical encoding, as a read would resolve it.
        let isSkillOnly = { (uri: String) -> Bool in
            guard let segments = SkillURI.segments(of: uri) else { return false }
            return owned.contains(SkillURI.make(segments)) || tree.owner(of: segments)?.listed == false
        }
        var seen = Set<String>()
        let provided = try await resourceProvider?.list() ?? []
        let resources = (provided.filter { !owned.contains($0.uri) && !isSkillOnly($0.uri) } + skillFiles)
            .filter { seen.insert($0.uri).inserted }
        return try page(resources.map(\.wireValue), params: params, key: "resources")
    }

    /// A skill path is always read from its owner, so a read matches the owner's manifest whatever
    /// order the skills were registered in; any other URI goes to the provider.
    private func readResource(params: MCPValue, in tree: SkillTree) async throws -> MCPValue {
        let uri = try requiredURI(params)
        if let segments = SkillURI.segments(of: uri), let skill = tree.owner(of: segments),
           let relative = Self.relativePath(of: segments, below: skill), !relative.isEmpty,
           let file = try await skill.currentFiles().first(where: { $0.relativePath == relative }) {
            return ["contents": [contents(of: file, uri: skill.uri(forRelativePath: file.relativePath))]]
        }
        if let contents = try await resourceProvider?.read(uri) {
            return ["contents": [contents.wireValue]]
        }
        throw RPCError.invalidParams("Resource not found", uri: .string(uri))
    }

    private func listSkills(params: MCPValue, in tree: SkillTree) throws -> MCPValue {
        try page(tree.skills.filter(\.listed).map(tree.entry(for:)), params: params, key: "skills")
    }

    private func getSkill(params: MCPValue, in tree: SkillTree) async throws -> MCPValue {
        let uri = try requiredURI(params)
        let segments = SkillURI.segments(of: uri)
        guard let skill = tree.skills.first(where: { segments == $0.pathSegments + ["SKILL.md"] }) else {
            throw RPCError.invalidParams("Skill not found", uri: .string(uri))
        }
        return ["skill": tree.entry(for: skill)]
    }

    /// The direct children of a directory, answered by the directory's owner: its own files and
    /// directories there, and a directory entry leading to each visible skill nested below. An empty
    /// directory answers an empty `resources` array. A file is not a directory (`-32602`), and an
    /// unlisted skill's subtree is not shown through the skill enclosing it.
    private func readDirectory(params: MCPValue, in tree: SkillTree) async throws -> MCPValue {
        let uri = try requiredURI(params)
        let notFound = RPCError.invalidParams("Directory not found", uri: .string(uri))
        guard let segments = SkillURI.segments(of: uri), let skill = tree.owner(of: segments),
              let directory = Self.relativePath(of: segments, below: skill) else { throw notFound }
        let files = try await tree.ownFiles(of: skill)
        if files.contains(where: { $0.relativePath == directory }) { throw notFound }
        let nested = tree.nestedSkills(within: skill)
        let own = skill.directories(holding: files).filter { path in
            let full = skill.pathSegments + path.split(separator: "/").map(String.init)
            return !nested.contains { full.starts(with: $0.pathSegments) }
        }
        // A directory on the way to a nested skill, unless an unlisted skill lies on that way.
        let visibleNested = nested.filter { inner in
            !nested.contains { !$0.listed && inner.pathSegments.starts(with: $0.pathSegments) }
        }
        let leading = Set(visibleNested.flatMap { inner -> [String] in
            let below = inner.pathSegments.dropFirst(skill.pathSegments.count)
            return below.indices.map { below[below.startIndex...$0].joined(separator: "/") }
        })
        let directories = own.union(leading)
        guard directory.isEmpty || directories.contains(directory) else { throw notFound }
        var children: [String: MCPResource] = [:]
        for child in directories where Self.parent(of: child) == directory {
            let childURI = skill.uri(forRelativePath: child)
            let name = child.split(separator: "/").last.map(String.init) ?? child
            children[childURI] = MCPResource(uri: childURI, name: name, mimeType: Self.directoryMimeType)
        }
        for file in files where Self.parent(of: file.relativePath) == directory {
            let resource = tree.resource(for: file, of: skill)
            children[resource.uri] = resource
        }
        let ordered = children.values.sorted { $0.uri < $1.uri }
        return try page(ordered.map(\.wireValue), params: params, key: "resources")
    }

    // MARK: - Tree consistency

    /// Throws unless the skills form one tree:
    /// - no two skills share a root;
    /// - a dynamic skill neither contains another skill nor sits inside one: its files are known
    ///   only when read, so neither its manifest nor the tree around it could be checked here;
    /// - no path is a file in one place and a directory (a skill root, an ancestor of a file, or a
    ///   declared directory) in another;
    /// - a file an enclosing skill holds inside a nested skill's root is one the nested skill has
    ///   too, with the same bytes (the nested skill owns that path, so anything else would be a copy
    ///   no read ever serves).
    static func checkTree(of skills: [MCPSkill]) throws {
        var roots: [[String]: String] = [:]
        for skill in skills {
            if let other = roots[skill.pathSegments] {
                throw MCPSkillError("Skills '\(other)' and '\(skill.path)' share the root \(skill.rootURI).")
            }
            roots[skill.pathSegments] = skill.path
        }
        // Sorted so the pair named is the same whatever the registration order.
        let byPath = skills.sorted { $0.path < $1.path }
        for outer in byPath {
            for inner in byPath where inner.pathSegments.count > outer.pathSegments.count
                && inner.pathSegments.starts(with: outer.pathSegments) && (outer.isDynamic || inner.isDynamic) {
                let dynamic = outer.isDynamic ? outer.path : inner.path
                throw MCPSkillError(
                    "Skill '\(inner.path)' is nested in skill '\(outer.path)', but '\(dynamic)' is dynamic: "
                        + "a dynamic skill may neither contain another skill nor sit inside one."
                )
            }
        }
        for skill in skills {
            guard case .files(let skillFiles, _) = skill.content else { continue }
            for file in skillFiles {
                let full = skill.pathSegments + file.relativePath.split(separator: "/").map(String.init)
                let owner = skills.filter { full.starts(with: $0.pathSegments) }.max { $0.pathSegments.count < $1.pathSegments.count }
                // A nested owner is static, checked above.
                guard let owner, owner.path != skill.path, case .files(let ownerFiles, _) = owner.content else { continue }
                let relative = full.dropFirst(owner.pathSegments.count).joined(separator: "/")
                guard ownerFiles.contains(where: { $0.relativePath == relative }) else {
                    throw MCPSkillError(
                        "Skill '\(skill.path)' holds \(SkillURI.make(full)), inside nested skill '\(owner.path)', which has no such file."
                    )
                }
            }
        }
        var files: [[String]: (data: Data, skill: String)] = [:]
        var directories: Set<[String]> = []
        func addDirectory(_ segments: [String]) {
            for end in segments.indices { directories.insert(Array(segments[...end])) }
        }
        for skill in skills {
            addDirectory(skill.pathSegments)
            guard case .files(let skillFiles, let declared) = skill.content else { continue }
            for directory in declared {
                addDirectory(skill.pathSegments + directory.split(separator: "/").map(String.init))
            }
            for file in skillFiles {
                let segments = skill.pathSegments + file.relativePath.split(separator: "/").map(String.init)
                addDirectory(Array(segments.dropLast()))
                if let other = files[segments], other.data != file.data {
                    throw MCPSkillError(
                        "Skills '\(other.skill)' and '\(skill.path)' give different bytes for \(SkillURI.make(segments))."
                    )
                }
                files[segments] = (file.data, skill.path)
            }
        }
        if let both = files.keys.first(where: { directories.contains($0) }) {
            throw MCPSkillError("\(SkillURI.make(both)) is both a file (in skill '\(files[both]?.skill ?? "")') and a directory.")
        }
    }

    // MARK: - Helpers

    /// The `/`-joined path of `segments` below `skill`'s root (empty for the root itself), or nil
    /// when the segments are not at or below it.
    private static func relativePath(of segments: [String], below skill: MCPSkill) -> String? {
        let root = skill.pathSegments
        guard segments.count >= root.count, Array(segments.prefix(root.count)) == root else { return nil }
        return segments.dropFirst(root.count).joined(separator: "/")
    }

    /// The directory holding `relativePath` (empty for the root).
    private static func parent(of relativePath: String) -> String {
        relativePath.lastIndex(of: "/").map { String(relativePath[..<$0]) } ?? ""
    }

    private func requiredURI(_ params: MCPValue) throws -> String {
        guard let uri = params["uri"]?.stringValue else {
            throw RPCError.invalidParams("Missing or invalid 'uri'", uri: params["uri"] ?? .null)
        }
        return uri
    }

    /// Text for a textual MIME type when the text's UTF-8 is exactly the file's bytes (a byte-order
    /// mark included); base64 `blob` otherwise. Either way the client gets the bytes the manifest's
    /// `digest` and `size` describe.
    private func contents(of file: (relativePath: String, data: Data), uri: String) -> MCPValue {
        let mimeType = MCPSkill.mimeType(for: file.relativePath)
        let text = String(decoding: file.data, as: UTF8.self)
        if MCPSkill.isTextual(mimeType), Data(text.utf8) == file.data {
            return MCPResourceContents(uri: uri, mimeType: mimeType, body: .text(text)).wireValue
        }
        return MCPResourceContents(uri: uri, mimeType: mimeType, body: .blob(file.data)).wireValue
    }

    /// One page of `items` under `key`, starting at the request's `cursor` (absent, null or empty
    /// is the first page), with `nextCursor` only when more remain. Cursors are opaque: base64 of
    /// an offset this handler issued; anything else is `-32602`.
    private func page(_ items: [MCPValue], params: MCPValue, key: String) throws -> MCPValue {
        let start: Int
        switch params["cursor"] {
        case nil, .null?, .string("")?:
            start = 0
        case .string(let cursor)?:
            guard let decoded = Data(base64Encoded: cursor).flatMap({ String(data: $0, encoding: .utf8) }),
                  decoded.hasPrefix(Self.cursorPrefix),
                  let offset = Int(decoded.dropFirst(Self.cursorPrefix.count)),
                  offset > 0, offset < items.count
            else {
                throw RPCError.invalidParams("Invalid cursor")
            }
            start = offset
        default:
            throw RPCError.invalidParams("Invalid cursor")
        }
        // `start` is in `0..<items.count` (or 0 for an empty list), so neither side can overflow.
        let end = start + min(pageSize, items.count - start)
        var result: [String: MCPValue] = [key: .array(Array(items[start..<end]))]
        if end < items.count {
            result["nextCursor"] = .string(Data("\(Self.cursorPrefix)\(end)".utf8).base64EncodedString())
        }
        return .object(result)
    }
}

// MARK: - One snapshot of the skills

/// The skills one request is answered from: the `skills:` array, or one result of a live source.
/// Every method answers from a single value, so its listings, manifests and reads agree.
struct SkillTree: Sendable {
    let skills: [MCPSkill]
}

extension SkillTree {
    /// `skills` once they form one tree (`MCPRequestHandler.checkTree(of:)`) within the manifest
    /// limits; throws `MCPSkillError` otherwise.
    init(checking skills: [MCPSkill]) throws {
        try MCPRequestHandler.checkTree(of: skills)
        self.init(skills: skills)
        try checkManifestLimits()
    }

    // MARK: Ownership

    /// The skill owning `segments`: the skill with the innermost (longest) root at or above them.
    /// Roots are unique (`checkTree(of:)`), so there is at most one, whatever the registration
    /// order.
    func owner(of segments: [String]) -> MCPSkill? {
        skills.filter { segments.starts(with: $0.pathSegments) }
            .max { $0.pathSegments.count < $1.pathSegments.count }
    }

    /// The skills whose roots are strictly below `skill`'s, at any depth.
    func nestedSkills(within skill: MCPSkill) -> [MCPSkill] {
        let root = skill.pathSegments
        return skills.filter { $0.pathSegments.count > root.count && $0.pathSegments.starts(with: root) }
    }

    /// The nested skills with no other skill between them and `skill`.
    private func childSkills(of skill: MCPSkill) -> [MCPSkill] {
        nestedSkills(within: skill).filter { owner(of: Array($0.pathSegments.dropLast()))?.path == skill.path }
    }

    /// The files `skill` owns: those it holds that are not at or below a nested skill's root.
    func ownFiles(of skill: MCPSkill) async throws -> [(relativePath: String, data: Data)] {
        let files = try await skill.currentFiles()
        let nested = nestedSkills(within: skill).map(\.pathSegments)
        guard !nested.isEmpty else { return files }
        return files.filter { file in
            let full = skill.pathSegments + file.relativePath.split(separator: "/").map(String.init)
            return !nested.contains { full.starts(with: $0) }
        }
    }

    // MARK: Entries

    /// The entry `skills/list` and `skills/get` publish. Its manifest is complete (SEP-2640): the
    /// skill's own files, and each listed child skill's published files with the child's digests.
    /// An unlisted child's subtree is left out. A dynamic skill, which never nests or is nested
    /// (`checkTree(of:)`), publishes `"resources": "dynamic"`.
    func entry(for skill: MCPSkill) -> MCPValue {
        ["uri": .string(skill.uri), "frontmatter": skill.frontmatter, "resources": manifest(of: skill).map(MCPValue.array) ?? "dynamic"]
    }

    /// A static skill's complete manifest, or nil for a dynamic skill.
    private func manifest(of skill: MCPSkill) -> [MCPValue]? {
        guard case .files(let files, _) = skill.content else { return nil }
        let nested = nestedSkills(within: skill).map(\.pathSegments)
        var result: [MCPValue] = files.compactMap { file in
            let full = skill.pathSegments + file.relativePath.split(separator: "/").map(String.init)
            guard !nested.contains(where: { full.starts(with: $0) }) else { return nil }
            return [
                "uri": .string(skill.uri(forRelativePath: file.relativePath)),
                "digest": .string(file.digest),
                "size": .number(Double(file.data.count))
            ]
        }
        // Every skill nested in a static one is static (`checkTree(of:)`), so each has a manifest.
        for child in childSkills(of: skill) where child.listed {
            result += manifest(of: child) ?? []
        }
        return result
    }

    /// Throws unless every static skill's complete manifest (its own files and its listed nested skills') is within
    /// SEP-2640's per-skill limits, which `MCPSkill` checks only on the files it is built from.
    private func checkManifestLimits() throws {
        for skill in skills {
            guard let entries = manifest(of: skill) else { continue }
            guard entries.count <= MCPSkill.maxFiles else {
                throw MCPSkillError("Skill '\(skill.path)' lists \(entries.count) files with its nested skills; the limit is \(MCPSkill.maxFiles).")
            }
            let total = entries.reduce(0) { $0 + ($1["size"]?.intValue ?? 0) }
            guard total <= MCPSkill.maxTotalSize else {
                throw MCPSkillError("Skill '\(skill.path)' is \(total) bytes with its nested skills; the limit is \(MCPSkill.maxTotalSize).")
            }
        }
    }

    /// A skill file's `Resource`. A `SKILL.md` that is some skill's own carries that skill's `name`
    /// and `description`, whichever skill's files it was reached through.
    func resource(for file: (relativePath: String, data: Data), of skill: MCPSkill) -> MCPResource {
        let uri = skill.uri(forRelativePath: file.relativePath)
        let mimeType = MCPSkill.mimeType(for: file.relativePath)
        if let owner = skills.first(where: { $0.uri == uri }) {
            return MCPResource(
                uri: uri, name: owner.name, description: owner.description, mimeType: mimeType, size: file.data.count
            )
        }
        let name = file.relativePath.split(separator: "/").last.map(String.init) ?? file.relativePath
        return MCPResource(uri: uri, name: name, mimeType: mimeType, size: file.data.count)
    }
}
