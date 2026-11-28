import Foundation
import KBMCPServer

/// A resource a server lists (`resources/list`, or a child in `resources/directory/read`).
public struct MCPResourceInfo: Sendable, Equatable {
    public var uri: String
    public var name: String
    public var description: String?
    public var mimeType: String?
    /// The size the server says the resource has, when it says one.
    public var size: Int?

    public init(uri: String, name: String, description: String? = nil, mimeType: String? = nil, size: Int? = nil) {
        self.uri = uri
        self.name = name
        self.description = description
        self.mimeType = mimeType
        self.size = size
    }

    /// A directory resource (SEP-2640): `inode/directory`.
    public var isDirectory: Bool { mimeType == MCPClient.directoryMIMEType }
}

/// What `resources/read` returned: one or more items, each text or decoded bytes.
public struct MCPResourceContents: Sendable, Equatable {
    public enum Item: Sendable, Equatable {
        case text(uri: String, mimeType: String?, text: String)
        case blob(uri: String, mimeType: String?, data: Data)
    }

    public var items: [Item]

    public init(items: [Item]) {
        self.items = items
    }

    /// The bytes the read carried: each text's UTF-8 bytes plus each blob's decoded bytes.
    public var byteCount: Int {
        items.reduce(0) { total, item in
            switch item {
            case let .text(_, _, text): total + text.utf8.count
            case let .blob(_, _, data): total + data.count
            }
        }
    }
}

/// One skill entry (`skills/list`, `skills/get`; SEP-2640): its `SKILL.md` URI, its front matter exactly as the server sent
/// it, and its files. Nothing here is checked beyond the shape: the host decides what it trusts.
public struct MCPSkillEntry: Sendable, Equatable {
    /// One file of a skill's `resources` manifest, its `digest` and `size` as sent (checked by the host).
    public struct File: Sendable, Equatable {
        public var uri: String
        public var digest: MCPValue?
        public var size: MCPValue?

        public init(uri: String, digest: MCPValue?, size: MCPValue?) {
            self.uri = uri
            self.digest = digest
            self.size = size
        }

        /// `size` when it is a non-negative integer.
        public var byteCount: Int? {
            guard let value = size?.intValue, value >= 0 else { return nil }
            return value
        }
    }

    public enum Resources: Sendable, Equatable {
        case files([File])
        /// `"dynamic"`: generated content, with no digests to verify against.
        case dynamic
        /// Missing, or neither an array nor `"dynamic"`: an invalid entry, never to be loaded.
        case invalid(String)
    }

    public var uri: String
    public var frontmatter: MCPValue
    public var resources: Resources

    public init(uri: String, frontmatter: MCPValue, resources: Resources) {
        self.uri = uri
        self.frontmatter = frontmatter
        self.resources = resources
    }

    public var name: String { frontmatter["name"]?.stringValue ?? "" }
    public var description: String { frontmatter["description"]?.stringValue ?? "" }
}

/// Resources and the skills extension (SEP-2640 over SEP-2133). Every request goes through the same transport as a tool call,
/// so an OAuth server's token, refresh and sign-in apply unchanged. `skills/*` is sent only to a server that declared the
/// extension and `resources/directory/read` only to one that declared `directoryRead: true`; otherwise the call throws
/// `notDeclared` before anything is sent.
public extension MCPClient {
    static let skillsExtension = "io.modelcontextprotocol/skills"
    static let directoryMIMEType = "inode/directory"

    /// What the server declared in `initialize` (nil before it has connected).
    var serverInfo: MCPServerInfo? { declared.withLock { $0 } }

    /// Every resource the server lists (following `nextCursor`).
    func listResources() async throws -> [MCPResourceInfo] {
        try await paged("resources/list", key: "resources", params: [:]).map(resourceInfo)
    }

    /// One resource's contents: text as sent, a blob decoded from base64 (a blob that is not base64 throws, no bytes kept).
    func readResource(_ uri: String) async throws -> MCPResourceContents {
        let result = try await request("resources/read", uri: uri, params: ["uri": .string(uri)], timeout: options.requestTimeout)
        guard let contents = result["contents"]?.arrayValue else {
            throw MCPClientError.malformedResponse(server: name, detail: "resources/read returned \(MCPWire.summary(result))")
        }
        var items: [MCPResourceContents.Item] = []
        for item in contents {
            let itemURI = item["uri"]?.stringValue ?? uri
            let mimeType = item["mimeType"]?.stringValue
            if let text = item["text"]?.stringValue {
                items.append(.text(uri: itemURI, mimeType: mimeType, text: text))
            } else if let encoded = item["blob"]?.stringValue {
                guard let data = Data(base64Encoded: encoded) else {
                    throw MCPClientError.malformedResponse(server: name, detail: "a blob of \"\(itemURI)\" that is not base64")
                }
                items.append(.blob(uri: itemURI, mimeType: mimeType, data: data))
            } else {
                throw MCPClientError.malformedResponse(server: name, detail: "a resource item with neither text nor blob")
            }
        }
        return MCPResourceContents(items: items)
    }

    /// Every skill entry the server lists (following `nextCursor`). The listing may be partial (SEP-2640).
    func listSkills() async throws -> [MCPSkillEntry] {
        try requireSkills("skills/list")
        return try await paged("skills/list", key: "skills", params: [:]).map(skillEntry)
    }

    /// The entry for one skill by its `SKILL.md` URI, listed or not.
    func getSkill(_ uri: String) async throws -> MCPSkillEntry {
        try requireSkills("skills/get")
        let result = try await request("skills/get", uri: uri, params: ["uri": .string(uri)], timeout: options.connectTimeout)
        guard let skill = result["skill"], skill.objectValue != nil else {
            throw MCPClientError.malformedResponse(server: name, detail: "skills/get returned \(MCPWire.summary(result))")
        }
        return try skillEntry(skill)
    }

    /// The direct children of a directory resource (following `nextCursor`); only for a server that declared `directoryRead`.
    func readDirectory(_ uri: String) async throws -> [MCPResourceInfo] {
        let method = "resources/directory/read"
        guard serverInfo?.directoryRead == true else {
            throw MCPClientError.notDeclared(server: name, method: method, needs: "\(Self.skillsExtension) with directoryRead")
        }
        return try await paged(method, key: "resources", params: ["uri": .string(uri)], uri: uri).map(resourceInfo)
    }

    private func requireSkills(_ method: String) throws {
        guard serverInfo?.declaresSkills == true else {
            throw MCPClientError.notDeclared(server: name, method: method, needs: Self.skillsExtension)
        }
    }

    /// The items under `key` of every page of `method` (whole, or an error: see `pages`).
    private func paged(_ method: String, key: String, params: [String: MCPValue], uri: String? = nil) async throws -> [MCPValue] {
        try await pages(method, key: key, params: params) { page in
            try await self.request(method, uri: uri, params: page, timeout: self.options.connectTimeout)
        }
    }

    /// One request; a `-32602` (or `-32002`) for a URI becomes `notFound`.
    private func request(_ method: String, uri: String?, params: [String: MCPValue], timeout: Duration) async throws -> MCPValue {
        do {
            return try await transport.request(method: method, params: MCPWire.data(.object(params)), timeout: timeout)
        } catch let MCPClientError.rpc(server, code, message) where uri != nil && [-32_602, -32_002].contains(code) {
            throw MCPClientError.notFound(server: server, uri: uri ?? "", message: message)
        }
    }

    private func resourceInfo(_ value: MCPValue) throws -> MCPResourceInfo {
        guard let uri = value["uri"]?.stringValue, !uri.isEmpty else {
            throw MCPClientError.malformedResponse(server: name, detail: "a resource without a uri: \(MCPWire.summary(value))")
        }
        return MCPResourceInfo(
            uri: uri, name: value["name"]?.stringValue ?? uri, description: value["description"]?.stringValue,
            mimeType: value["mimeType"]?.stringValue, size: value["size"]?.intValue
        )
    }

    private func skillEntry(_ value: MCPValue) throws -> MCPSkillEntry {
        guard let uri = value["uri"]?.stringValue, !uri.isEmpty, let frontmatter = value["frontmatter"], frontmatter.objectValue != nil else {
            throw MCPClientError.malformedResponse(server: name, detail: "a skill entry without a uri or frontmatter: \(MCPWire.summary(value))")
        }
        let resources: MCPSkillEntry.Resources
        switch value["resources"] {
        case let .array(files)?:
            resources = .files(files.map { MCPSkillEntry.File(uri: $0["uri"]?.stringValue ?? "", digest: $0["digest"], size: $0["size"]) })
        case .string("dynamic")?:
            resources = .dynamic
        case nil:
            resources = .invalid("it has no resources")
        case let other?:
            resources = .invalid("its resources are \(MCPWire.summary(other, limit: 40)), neither a list nor \"dynamic\"")
        }
        return MCPSkillEntry(uri: uri, frontmatter: frontmatter, resources: resources)
    }
}
