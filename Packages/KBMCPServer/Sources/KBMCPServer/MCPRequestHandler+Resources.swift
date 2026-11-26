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

    var servesResources: Bool { resourceProvider != nil || skills != nil }

    /// Answers a method this handler serves only when configured for it; nil means the method is
    /// not served here (`-32601`).
    func handleExtension(method: String, params: MCPValue) async -> Result<MCPValue, RPCError>? {
        let run: (() async throws -> MCPValue)?
        switch method {
        case "resources/list" where servesResources:
            run = { try await self.listResources(params: params) }
        case "resources/read" where servesResources:
            run = { try await self.readResource(params: params) }
        case "skills/list" where skills != nil:
            run = { try await self.listSkills(params: params) }
        case "skills/get" where skills != nil:
            run = { try self.getSkill(params: params) }
        case "resources/directory/read" where directoryRead:
            run = { try await self.readDirectory(params: params) }
        default:
            run = nil
        }
        guard let run else { return nil }
        do {
            return .success(try await run())
        } catch let error as RPCError {
            return .failure(error)
        } catch {
            return .failure(.internalError(error))
        }
    }

    // MARK: - Methods

    /// The provider's resources, then every listed skill's files, each URI once. A URI that is a file
    /// of any served skill, listed or not, belongs to the skill: the provider's entry for it is
    /// dropped, so the listing never disagrees with a skill's manifest or reveals an unlisted skill.
    private func listResources(params: MCPValue) async throws -> MCPValue {
        var skillFiles: [MCPResource] = []
        var owned = Set<String>()
        for skill in servedSkills {
            for file in try await skill.currentFiles() {
                let resource = resource(for: file, of: skill)
                owned.insert(resource.uri)
                if skill.listed { skillFiles.append(resource) }
            }
        }
        var seen = Set<String>()
        let provided = try await resourceProvider?.list() ?? []
        // A provider URI is compared in its canonical encoding, as a read would resolve it.
        let isOwned = { (uri: String) in owned.contains(uri) || SkillURI.segments(of: uri).map { owned.contains(SkillURI.make($0)) } == true }
        let resources = (provided.filter { !isOwned($0.uri) } + skillFiles).filter { seen.insert($0.uri).inserted }
        return try page(resources.map(\.wireValue), params: params, key: "resources")
    }

    /// A skill's own files are always served from the skill, so a read matches its manifest's
    /// digest and size; any other URI goes to the provider.
    private func readResource(params: MCPValue) async throws -> MCPValue {
        let uri = try requiredURI(params)
        if let segments = SkillURI.segments(of: uri) {
            for skill in servedSkills {
                guard let relative = Self.relativePath(of: segments, below: skill), !relative.isEmpty else { continue }
                guard let file = try await skill.currentFiles().first(where: { $0.relativePath == relative }) else { continue }
                return ["contents": [contents(of: file, uri: skill.uri(forRelativePath: file.relativePath))]]
            }
        }
        if let contents = try await resourceProvider?.read(uri) {
            return ["contents": [contents.wireValue]]
        }
        throw RPCError.invalidParams("Resource not found", uri: .string(uri))
    }

    private func listSkills(params: MCPValue) async throws -> MCPValue {
        try page(servedSkills.filter(\.listed).map(\.entry), params: params, key: "skills")
    }

    private func getSkill(params: MCPValue) throws -> MCPValue {
        let uri = try requiredURI(params)
        let segments = SkillURI.segments(of: uri)
        guard let skill = servedSkills.first(where: { segments == $0.pathSegments + ["SKILL.md"] }) else {
            throw RPCError.invalidParams("Skill not found", uri: .string(uri))
        }
        return ["skill": skill.entry]
    }

    /// The direct children of a directory at or below a skill's root, merged across every served
    /// skill that contains it (an enclosing skill and the skills nested in it share directories). An
    /// empty directory answers an empty `resources` array.
    private func readDirectory(params: MCPValue) async throws -> MCPValue {
        let uri = try requiredURI(params)
        var children: [String: MCPResource] = [:]
        var isDirectory = false
        for skill in servedSkills {
            guard let segments = SkillURI.segments(of: uri),
                  let directory = Self.relativePath(of: segments, below: skill) else { continue }
            let files = try await skill.currentFiles()
            let directories = skill.directories(holding: files)
            guard directory.isEmpty || directories.contains(directory) else { continue }
            isDirectory = true
            for child in directories where Self.parent(of: child) == directory {
                let childURI = skill.uri(forRelativePath: child)
                let name = child.split(separator: "/").last.map(String.init) ?? child
                children[childURI] = children[childURI] ?? MCPResource(uri: childURI, name: name, mimeType: Self.directoryMimeType)
            }
            for file in files where Self.parent(of: file.relativePath) == directory {
                let resource = resource(for: file, of: skill)
                children[resource.uri] = children[resource.uri] ?? resource
            }
        }
        guard isDirectory else { throw RPCError.invalidParams("Directory not found", uri: .string(uri)) }
        let ordered = children.values.sorted { $0.uri < $1.uri }
        return try page(ordered.map(\.wireValue), params: params, key: "resources")
    }

    // MARK: - Helpers

    private var servedSkills: [MCPSkill] { skills ?? [] }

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

    /// A skill file's `Resource`. A `SKILL.md` that is some served skill's own carries that skill's
    /// `name` and `description`, whichever skill's files it was reached through.
    private func resource(for file: (relativePath: String, data: Data), of skill: MCPSkill) -> MCPResource {
        let uri = skill.uri(forRelativePath: file.relativePath)
        let mimeType = MCPSkill.mimeType(for: file.relativePath)
        if let owner = servedSkills.first(where: { $0.uri == uri }) {
            return MCPResource(
                uri: uri, name: owner.name, description: owner.description, mimeType: mimeType, size: file.data.count
            )
        }
        let name = file.relativePath.split(separator: "/").last.map(String.init) ?? file.relativePath
        return MCPResource(uri: uri, name: name, mimeType: mimeType, size: file.data.count)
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
