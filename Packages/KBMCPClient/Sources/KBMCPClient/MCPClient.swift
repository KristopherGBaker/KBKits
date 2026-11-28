import Foundation
import KBMCPServer
import Synchronization

/// How long the client waits, and how far it follows a listing.
public struct MCPClientOptions: Sendable, Equatable {
    /// For `initialize` and `tools/list`.
    public var connectTimeout: Duration
    /// For `tools/call`, unless the call gives its own.
    public var requestTimeout: Duration
    /// The most pages one listing follows: far above any real catalog, so only a server that pages on forever reaches it,
    /// and reaching it is an error, never part of a listing.
    public var maxPages: Int

    public init(connectTimeout: Duration = .seconds(30), requestTimeout: Duration = .seconds(60), maxPages: Int = 10000) {
        self.connectTimeout = connectTimeout
        self.requestTimeout = requestTimeout
        self.maxPages = maxPages
    }
}

/// What a server said about itself in `initialize`.
public struct MCPServerInfo: Sendable, Equatable {
    public var name: String
    public var version: String
    public var protocolVersion: String
    public var instructions: String?
    /// The server declared the `resources` capability.
    public var declaresResources = false
    /// The server declared the skills extension (`capabilities.extensions["io.modelcontextprotocol/skills"]`, SEP-2640).
    public var declaresSkills = false
    /// The skills extension's `directoryRead: true`: the server implements `resources/directory/read`.
    public var directoryRead = false
}

/// A tool a server offers, with its description and input schema exactly as the server sent them.
public struct MCPToolInfo: Sendable, Equatable {
    public var name: String
    public var title: String?
    public var description: String
    public var inputSchema: MCPValue

    public init(name: String, title: String? = nil, description: String, inputSchema: MCPValue) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
    }
}

/// The answer to a `tools/call`.
public struct MCPToolResult: Sendable, Equatable {
    public enum Content: Sendable, Equatable {
        case text(String)
        case image(data: Data, mimeType: String)
        /// Anything else the server returned (audio, an embedded resource, a link), as it sent it.
        case other(MCPValue)
    }

    public var content: [Content]
    /// The server reported the call as failed (`isError`); `text` says why.
    public var isError: Bool

    public init(content: [Content], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    /// The text items joined by newlines; a non-text item that is not an image is noted in brackets.
    public var text: String {
        content.compactMap { item -> String? in
            switch item {
            case let .text(text): text
            case .image: nil
            case let .other(value): "[\(value["type"]?.stringValue ?? "content") omitted: \(MCPWire.summary(value, limit: 200))]"
            }
        }.joined(separator: "\n")
    }

    public var images: [(data: Data, mimeType: String)] {
        content.compactMap { if case let .image(data, mimeType) = $0 { (data, mimeType) } else { nil } }
    }
}

/// A client for one MCP server, over stdio or streamable HTTP. All I/O happens off the main actor; every wait is bounded by a
/// timeout; a failure is a typed `MCPClientError` naming the server.
public final class MCPClient: Sendable {
    public static let protocolVersion = "2025-06-18"

    public let name: String
    public let logURL: URL
    /// Who the app is in `initialize` (`clientInfo`).
    public let identity: MCPClientIdentity
    let transport: any MCPTransport
    let options: MCPClientOptions
    /// What the server said in `initialize`, once it has (the gates on `skills/*` and `resources/directory/read` read it).
    let declared = Mutex<MCPServerInfo?>(nil)

    /// `identity` is the app's (`clientInfo` in `initialize`; the sign-in's is `auth`'s own).
    /// `logDirectory` is where a stdio server's stderr is kept (`<name>.log`). `baseEnvironment` is what a stdio child inherits;
    /// the config's `env` is added over it. Each of `redacting` (the secret values `config` carries) is replaced by `[redacted]`
    /// in everything written to the log, the server's own output included.
    ///
    /// An HTTP server's requests go through `http` (an ephemeral `URLSession` of its own by default). With `auth`, an HTTP
    /// server with no fixed `Authorization` header signs in with OAuth (`MCPAuthorization`, which writes the OAuth events to
    /// the same log and hides `redacting` there too); a stdio server ignores both.
    public init(
        name: String, identity: MCPClientIdentity, transport config: MCPServerConfig.Transport, logDirectory: URL,
        options: MCPClientOptions = MCPClientOptions(), baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        redacting: [String] = [], http: (any MCPAuthHTTP)? = nil, auth: MCPAuthorization? = nil
    ) {
        self.name = name
        self.identity = identity
        self.options = options
        let log = StderrLog(directory: logDirectory, server: name, redacting: redacting)
        logURL = log.url
        switch config {
        case let .stdio(command, args, env):
            transport = StdioTransport(
                server: name, command: command, arguments: args, environment: env, baseEnvironment: baseEnvironment, log: log
            )
        case let .http(url, headers):
            auth?.hide(redacting)
            if let auth, auth.canonicalURI == nil, !headers.keys.contains(where: { $0.lowercased() == "authorization" }) {
                transport = InvalidTransport(server: name, url: url, reason: auth.invalidURL)
            } else if let parsed = URL(string: url) {
                transport = HTTPTransport(server: name, url: parsed, headers: headers, http: http, auth: auth)
            } else {
                transport = InvalidTransport(server: name, url: url)
            }
        }
    }

    /// The child's process id, while a stdio server is running.
    public var processID: Int32? { transport.processID }

    /// Open the connection and run the `initialize` handshake. On failure the connection is closed again, so no child is left.
    @discardableResult
    public func connect() async throws -> MCPServerInfo {
        do {
            try await transport.start()
            // The skills extension is declared as SEP-2133 says, with no settings: a server that knows it may offer skills,
            // and one that does not ignores the key.
            let params = MCPWire.data([
                "protocolVersion": .string(Self.protocolVersion),
                "capabilities": ["extensions": .object([Self.skillsExtension: .object([:])])],
                "clientInfo": ["name": .string(identity.clientInfoName), "version": .string(identity.clientInfoVersion)]
            ])
            let result = try await transport.request(method: "initialize", params: params, timeout: options.connectTimeout)
            guard result.objectValue != nil else {
                throw MCPClientError.malformedResponse(server: name, detail: "initialize returned \(MCPWire.summary(result))")
            }
            try await transport.notify(method: "notifications/initialized", params: nil)
            let info = result["serverInfo"]
            let capabilities = result["capabilities"]
            let skills = capabilities?["extensions"]?[Self.skillsExtension]
            let declaredInfo = MCPServerInfo(
                name: info?["name"]?.stringValue ?? name, version: info?["version"]?.stringValue ?? "",
                protocolVersion: result["protocolVersion"]?.stringValue ?? Self.protocolVersion,
                instructions: result["instructions"]?.stringValue,
                declaresResources: capabilities?["resources"]?.objectValue != nil,
                declaresSkills: skills?.objectValue != nil,
                directoryRead: skills?["directoryRead"]?.boolValue == true
            )
            declared.withLock { $0 = declaredInfo }
            return declaredInfo
        } catch {
            await transport.close()
            throw error
        }
    }

    /// Every tool the server lists (following `nextCursor`).
    public func listTools() async throws -> [MCPToolInfo] {
        let listed = try await pages("tools/list", key: "tools") { params in
            try await self.transport.request(method: "tools/list", params: MCPWire.data(.object(params)), timeout: self.options.connectTimeout)
        }
        return try listed.map { entry in
            guard let toolName = entry["name"]?.stringValue, !toolName.isEmpty else {
                throw MCPClientError.malformedResponse(server: name, detail: "a tool without a name: \(MCPWire.summary(entry))")
            }
            return MCPToolInfo(
                name: toolName, title: entry["title"]?.stringValue, description: entry["description"]?.stringValue ?? "",
                inputSchema: entry["inputSchema"] ?? ["type": "object"]
            )
        }
    }

    /// The items under `key` of every page of `method`, following each `nextCursor` to the end. A server that sends a cursor
    /// it already sent, or pages past `options.maxPages`, is refused with an error naming it: a listing is whole or not at all.
    func pages(
        _ method: String, key: String, params: [String: MCPValue] = [:],
        request: ([String: MCPValue]) async throws -> MCPValue
    ) async throws -> [MCPValue] {
        var items: [MCPValue] = []
        var seen: Set<String> = []
        var page = params
        for _ in 0..<max(1, options.maxPages) {
            let result = try await request(page)
            guard let listed = result[key]?.arrayValue else {
                throw MCPClientError.malformedResponse(server: name, detail: "\(method) returned \(MCPWire.summary(result))")
            }
            items += listed
            guard let next = result["nextCursor"]?.stringValue, !next.isEmpty else { return items }
            guard seen.insert(next).inserted else {
                throw MCPClientError.malformedResponse(
                    server: name, detail: "\(method) sent the cursor \(MCPWire.summary(.string(next), limit: 60)) again, so its listing never ends"
                )
            }
            page["cursor"] = .string(next)
        }
        throw MCPClientError.malformedResponse(
            server: name, detail: "\(method) kept paging past \(max(1, options.maxPages)) pages, so its listing was not used"
        )
    }

    /// Call a tool with arguments built from a value.
    public func callTool(_ tool: String, arguments: MCPValue = [:], timeout: Duration? = nil) async throws -> MCPToolResult {
        try await callTool(tool, rawArguments: MCPWire.data(arguments), timeout: timeout)
    }

    /// Call a tool with the arguments' JSON as the caller has it. The bytes go to the server as they are (a model's arguments
    /// arrive exactly as sent) unless they span lines, which a stdio message cannot, and then they are re-encoded compactly.
    /// Empty arguments mean `{}`; anything but a JSON object is `invalidArguments`.
    public func callTool(_ tool: String, rawArguments: Data, timeout: Duration? = nil) async throws -> MCPToolResult {
        var arguments = rawArguments
        if arguments.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { arguments = Data("{}".utf8) }
        guard let value = MCPWire.decode(arguments) else {
            throw MCPClientError.invalidArguments(server: name, reason: "not valid JSON")
        }
        guard value.objectValue != nil else {
            throw MCPClientError.invalidArguments(server: name, reason: "got \(MCPWire.summary(value, limit: 40))")
        }
        if arguments.contains(0x0A) || arguments.contains(0x0D) { arguments = MCPWire.data(value) }
        var params = Data(#"{"name":"#.utf8)
        params.append(MCPWire.data(.string(tool)))
        params.append(Data(#","arguments":"#.utf8))
        params.append(arguments)
        params.append(Data("}".utf8))
        let result = try await transport.request(method: "tools/call", params: params, timeout: timeout ?? options.requestTimeout)
        return try parseResult(result)
    }

    private func parseResult(_ result: MCPValue) throws -> MCPToolResult {
        guard result.objectValue != nil else {
            throw MCPClientError.malformedResponse(server: name, detail: "tools/call returned \(MCPWire.summary(result))")
        }
        var content: [MCPToolResult.Content] = []
        for item in result["content"]?.arrayValue ?? [] {
            switch item["type"]?.stringValue {
            case "text":
                content.append(.text(item["text"]?.stringValue ?? ""))
            case "image":
                guard let encoded = item["data"]?.stringValue, let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else {
                    throw MCPClientError.malformedResponse(server: name, detail: "an image item whose data is not base64")
                }
                content.append(.image(data: data, mimeType: item["mimeType"]?.stringValue ?? "image/png"))
            default:
                content.append(.other(item))
            }
        }
        if content.isEmpty, let structured = result["structuredContent"] {
            content.append(.text(MCPWire.data(structured).utf8Text))
        }
        return MCPToolResult(content: content, isError: result["isError"]?.boolValue ?? false)
    }

    /// Close the connection; a stdio server's process group (the server and anything it started) goes: SIGTERM to the group,
    /// then SIGKILL after a grace period.
    public func close() async {
        await transport.close()
    }

    /// Close now, without waiting on anything async (for app termination).
    public func terminateNow() {
        transport.terminateNow()
    }
}

/// The transport of a server whose URL does not parse: every use fails the same clear way.
private struct InvalidTransport: MCPTransport {
    let server: String
    let url: String
    var reason: String?

    private var failure: MCPClientError { .unreachable(server: server, reason: reason ?? "\"\(url)\" is not a valid URL") }

    func start() async throws { throw failure }
    func request(method: String, params: Data?, timeout: Duration) async throws -> MCPValue { throw failure }
    func notify(method: String, params: Data?) async throws { throw failure }
    func close() async {}
    func terminateNow() {}
    var processID: Int32? { nil }
}
