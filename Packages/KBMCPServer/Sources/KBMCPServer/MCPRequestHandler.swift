import Foundation

/// Transport-independent MCP (Model Context Protocol) server core.
///
/// Speaks JSON-RPC 2.0 and implements `initialize`, `ping`, `tools/list`, `tools/call` and the
/// `notifications/initialized` no-op; with a resource provider or skills, `resources/list` and
/// `resources/read`; with skills (a fixed array or a live source), the Skills extension's
/// `skills/list` and `skills/get` (SEP-2640), and `resources/directory/read` when `directoryRead` is
/// declared. It is stateless per request (no session id), so the HTTP transport can serve any
/// request independently.
public final class MCPRequestHandler: Sendable {
    /// Newest first; an unknown or missing requested version negotiates to the first.
    public static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    /// The page size `resources/list`, `skills/list` and `resources/directory/read` use by default.
    public static let defaultPageSize = 100
    /// The largest page size a handler uses; a larger `pageSize` is clamped to it.
    public static let maxPageSize = 10_000

    private let serverName: String
    private let serverVersion: String
    private let instructions: String
    private let tools: [String: MCPTool]
    private let orderedTools: [MCPTool]
    let resourceProvider: MCPResourceProvider?
    /// Where each skills request takes its snapshot from; nil when the Skills extension is not
    /// declared.
    let skillSource: SkillSource?
    let directoryRead: Bool
    let pageSize: Int

    /// The skills a handler serves.
    enum SkillSource: Sendable {
        /// The `skills:` array, checked once, at init.
        case fixed(SkillTree)
        /// The `skillSource:` closure, called once per skills request; each result is checked then.
        case live(@Sendable () async throws -> [MCPSkill])
    }

    /// Tools are listed in the order given. When two share a name, the first one handles calls.
    public convenience init(serverName: String, serverVersion: String, instructions: String, tools: [MCPTool]) {
        self.init(
            checkedServerName: serverName,
            serverVersion: serverVersion,
            instructions: instructions,
            tools: tools,
            resources: nil,
            skillSource: nil,
            skillsDirectoryRead: false,
            pageSize: Self.defaultPageSize
        )
    }

    /// A server with tools and, optionally, resources and a fixed array of skills. For skills that
    /// change while the server runs, use the `skillSource:` initializer instead.
    ///
    /// - `resources`: serves `resources/list` and `resources/read` and declares the `resources`
    ///   capability.
    /// - `skills`: declares the `io.modelcontextprotocol/skills` extension (and `resources`), serves
    ///   `skills/list` and `skills/get`, and serves each skill's files as `skill://` resources. An
    ///   empty array declares the extension with an empty catalog; nil declares nothing. Each path
    ///   belongs to the skill with the innermost root containing it, whatever the order given.
    /// - `skillsDirectoryRead`: also declares `directoryRead` and serves `resources/directory/read`.
    ///   It has no effect without `skills`.
    /// - `pageSize`: the most items one page of `resources/list`, `skills/list` or
    ///   `resources/directory/read` carries, clamped to `1...maxPageSize`.
    ///
    /// Throws `MCPSkillError` when the skills do not form one consistent tree: two skills with the
    /// same root, a dynamic skill that contains another skill or sits inside one (only static skills
    /// nest), a path that is a file in one skill and a directory in another (a nested skill's
    /// root included), or an enclosing skill holding a file inside a static nested skill that the
    /// nested skill lacks or gives different bytes.
    public convenience init(
        serverName: String,
        serverVersion: String,
        instructions: String,
        tools: [MCPTool],
        resources: MCPResourceProvider? = nil,
        skills: [MCPSkill]? = nil,
        skillsDirectoryRead: Bool = false,
        pageSize: Int = MCPRequestHandler.defaultPageSize
    ) throws {
        let tree = try skills.map(SkillTree.init(checking:))
        self.init(
            checkedServerName: serverName,
            serverVersion: serverVersion,
            instructions: instructions,
            tools: tools,
            resources: resources,
            skillSource: tree.map(SkillSource.fixed),
            skillsDirectoryRead: skillsDirectoryRead,
            pageSize: pageSize
        )
    }

    /// A server whose skills can change while it runs: `skillSource` returns the current skills.
    ///
    /// It declares the `io.modelcontextprotocol/skills` extension and `resources` (and `directoryRead`
    /// with `skillsDirectoryRead`) whatever the source returns, so an empty snapshot is an empty
    /// catalog. Each `skills/list`, `skills/get`, `resources/list`, `resources/read` and
    /// `resources/directory/read` calls `skillSource` exactly once and answers entirely from that
    /// snapshot; `initialize`, `ping` and tools never call it. Each snapshot gets the checks the
    /// `skills:` initializer applies at init (one tree, the per-skill limits of complete manifests).
    /// A source that throws, or a snapshot that fails them, answers that request `-32603` with the
    /// error's text and is reported no other way; the next request takes a fresh snapshot.
    ///
    /// A request costs one call of the source plus those checks. Digests are computed when the app
    /// builds each `MCPSkill`, so returning the same values again costs no rehash.
    public convenience init(
        serverName: String,
        serverVersion: String,
        instructions: String,
        tools: [MCPTool],
        resources: MCPResourceProvider? = nil,
        skillSource: @escaping @Sendable () async throws -> [MCPSkill],
        skillsDirectoryRead: Bool = false,
        pageSize: Int = MCPRequestHandler.defaultPageSize
    ) {
        self.init(
            checkedServerName: serverName,
            serverVersion: serverVersion,
            instructions: instructions,
            tools: tools,
            resources: resources,
            skillSource: .live(skillSource),
            skillsDirectoryRead: skillsDirectoryRead,
            pageSize: pageSize
        )
    }

    private init(
        checkedServerName serverName: String,
        serverVersion: String,
        instructions: String,
        tools: [MCPTool],
        resources: MCPResourceProvider?,
        skillSource: SkillSource?,
        skillsDirectoryRead: Bool,
        pageSize: Int
    ) {
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.instructions = instructions
        self.orderedTools = tools
        self.tools = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        self.resourceProvider = resources
        self.skillSource = skillSource
        self.directoryRead = skillSource != nil && skillsDirectoryRead
        self.pageSize = min(max(1, pageSize), Self.maxPageSize)
    }

    /// The skills one request is served from. The fixed array was checked at init; a live source is
    /// called once here, and its result gets the same checks, so a bad snapshot fails only this
    /// request.
    func skillTree() async throws -> SkillTree {
        switch skillSource {
        case nil:
            return SkillTree(skills: [])
        case .fixed(let tree)?:
            return tree
        case .live(let source)?:
            let skills = try await source()
            return try SkillTree(checking: skills)
        }
    }

    /// Handles one HTTP POST body. Returns the response body, or `nil` when the body held only
    /// notifications or responses (the transport answers 202).
    public func handle(body: Data) async -> Data? {
        guard let message = try? JSONDecoder().decode(MCPValue.self, from: body) else {
            return encode(Self.errorResponse(id: .null, code: -32700, message: "Parse error"))
        }
        if let batch = message.arrayValue {
            guard !batch.isEmpty else {
                return encode(Self.errorResponse(id: .null, code: -32600, message: "Empty batch"))
            }
            var responses: [MCPValue] = []
            for item in batch {
                if let response = await handleMessage(item) { responses.append(response) }
            }
            return responses.isEmpty ? nil : encode(.array(responses))
        }
        guard let response = await handleMessage(message) else { return nil }
        return encode(response)
    }

    private func handleMessage(_ message: MCPValue) async -> MCPValue? {
        guard message.objectValue != nil else {
            return Self.errorResponse(id: .null, code: -32600, message: "Invalid Request")
        }
        // No `method` means a client response to something we sent (we send nothing).
        guard let method = message["method"]?.stringValue else { return nil }
        // No `id` means a notification: never answered.
        guard let id = message["id"], id != .null else { return nil }
        let params = message["params"] ?? [:]

        switch method {
        case "initialize":
            return initialize(id: id, params: params)
        case "ping":
            return Self.result(id: id, [:])
        case "tools/list":
            return Self.result(id: id, ["tools": .array(orderedTools.map(\.descriptor))])
        case "tools/call":
            return await callTool(id: id, params: params)
        default:
            guard let extended = await handleExtension(method: method, params: params) else {
                return Self.errorResponse(id: id, code: -32601, message: "Method not found: \(method)")
            }
            switch extended {
            case .success(let result): return Self.result(id: id, result)
            case .failure(let error): return Self.errorResponse(id: id, error)
            }
        }
    }

    private func initialize(id: MCPValue, params: MCPValue) -> MCPValue {
        let requested = params["protocolVersion"]?.stringValue
        let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
            ?? Self.supportedProtocolVersions[0]
        return Self.result(id: id, [
            "protocolVersion": .string(version),
            "capabilities": capabilities,
            "serverInfo": ["name": .string(serverName), "version": .string(serverVersion)],
            "instructions": .string(instructions)
        ])
    }

    /// `tools` always; `resources` with a provider or skills; the Skills extension with skills.
    /// Extensions are declared in `initialize`'s `capabilities.extensions`, as SEP-2133 allows for
    /// the initialization-based protocol versions this handler speaks. Decided at init: a live
    /// source is never called here, so its snapshots cannot change what is declared.
    private var capabilities: MCPValue {
        var capabilities: [String: MCPValue] = ["tools": ["listChanged": false]]
        if servesResources {
            capabilities["resources"] = ["subscribe": false, "listChanged": false]
        }
        if skillSource != nil {
            let settings: MCPValue = directoryRead ? ["directoryRead": true] : [:]
            capabilities["extensions"] = [Self.skillsExtension: settings]
        }
        return .object(capabilities)
    }

    private func callTool(id: MCPValue, params: MCPValue) async -> MCPValue {
        guard let name = params["name"]?.stringValue, let tool = tools[name] else {
            let shown = params["name"]?.stringValue ?? "(none)"
            return Self.errorResponse(id: id, code: -32602, message: "Unknown tool: \(shown)")
        }
        let arguments = params["arguments"] ?? [:]
        do {
            let content = try await tool.contentHandler(arguments)
            return Self.result(id: id, Self.toolResult(content, isError: false))
        } catch let error as MCPToolError {
            return Self.result(id: id, Self.toolResult([.text(error.message)], isError: true))
        } catch {
            let text = "Tool failed: \(error.localizedDescription)"
            return Self.result(id: id, Self.toolResult([.text(text)], isError: true))
        }
    }

    // MARK: - Envelope helpers

    private static func toolResult(_ content: [MCPContent], isError: Bool) -> MCPValue {
        ["content": .array(content.map(\.wireValue)), "isError": .bool(isError)]
    }

    static func result(id: MCPValue, _ result: MCPValue) -> MCPValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func errorResponse(id: MCPValue, code: Int, message: String) -> MCPValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]]
    }

    static func errorResponse(id: MCPValue, _ error: RPCError) -> MCPValue {
        var object: [String: MCPValue] = ["code": .number(Double(error.code)), "message": .string(error.message)]
        if let data = error.data { object["data"] = data }
        return ["jsonrpc": "2.0", "id": id, "error": .object(object)]
    }

    private func encode(_ value: MCPValue) -> Data? {
        try? JSONEncoder().encode(value)
    }
}
