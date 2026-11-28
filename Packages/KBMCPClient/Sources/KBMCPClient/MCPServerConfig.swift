import Foundation

/// One MCP server the user connected: how to reach it, whether it is on, and the tools they chose to always allow.
///
/// Stored in the `mcpServers` shape Claude Code and Claude Desktop use (`command`, `args`, `env`, or `url`, `headers`), so an
/// existing config can be pasted in, plus fields of our own: `enabled`, `alwaysAllow`, and `secretHeaders` (HTTP) or
/// `secretEnv` (stdio), the names whose values are kept elsewhere (the app's Keychain), never in the file: the file has each
/// such name with an empty value, so a Claude-style reader still sees it. Every other value is kept exactly as entered, in
/// plain text, the same as Claude's own config.
public struct MCPServerConfig: Equatable, Sendable, Identifiable {
    public enum Transport: Equatable, Sendable {
        /// Spawn `command` with `args` and `env` (added to this process's environment), JSON-RPC over stdin and stdout.
        case stdio(command: String, args: [String], env: [String: String])
        /// Streamable HTTP: POST JSON-RPC to `url` with `headers`.
        case http(url: String, headers: [String: String])

        /// What a secret name of this transport is: an `env` variable (stdio) or a header (HTTP).
        public var secretKind: SecretKind {
            switch self {
            case .stdio: .env
            case .http: .header
            }
        }

        /// The env (stdio) or the headers (HTTP).
        public var values: [String: String] {
            switch self {
            case let .stdio(_, _, env): env
            case let .http(_, headers): headers
            }
        }

        /// The same transport with its env or headers replaced.
        public func with(values: [String: String]) -> Transport {
            switch self {
            case let .stdio(command, args, _): .stdio(command: command, args: args, env: values)
            case let .http(url, _): .http(url: url, headers: values)
            }
        }
    }

    /// Where a secret value goes when the server is connected.
    public enum SecretKind: String, Sendable {
        case header
        case env
    }

    /// The person's own OAuth client for an HTTP server (registered at its authorization server): its id, whether it has a
    /// secret (kept in the Keychain, never here), and the redirect URI registered with it, when the server needs an exact one.
    public struct OAuthClient: Equatable, Sendable {
        public var clientID: String
        public var clientSecretInKeychain: Bool
        /// `http://127.0.0.1:<port>/<path>`; nil means any free port (RFC 8252 port variance).
        public var redirectURI: String?

        public init(clientID: String, clientSecretInKeychain: Bool = false, redirectURI: String? = nil) {
            self.clientID = clientID
            self.clientSecretInKeychain = clientSecretInKeychain
            self.redirectURI = redirectURI.flatMap { $0.isEmpty ? nil : $0 }
        }

        /// What is wrong with a redirect URI, nil when it can be used: it must be `http://127.0.0.1:<1024–65535>/<path>`, with
        /// no query or fragment.
        public static func redirectProblem(_ uri: String) -> String? {
            let problem = "The redirect URI must be http://127.0.0.1:<port>/<path>, with a port from 1024 to 65535 and no query."
            guard uri.hasPrefix("http://127.0.0.1:"), let components = URLComponents(string: uri), components.host == "127.0.0.1",
                  components.user == nil, components.password == nil, let port = components.port, (1024...65535).contains(port),
                  components.percentEncodedPath.hasPrefix("/"), components.percentEncodedQuery == nil,
                  components.percentEncodedFragment == nil else {
                return problem
            }
            return nil
        }
    }

    public var name: String
    /// The env or headers; a secret name's value here is always empty (`secretNames`).
    public var transport: Transport
    public var enabled: Bool
    /// The tools (by the server's own name for them) that run without asking, sorted and unique.
    public var alwaysAllow: [String]
    /// The person chose Always allow for the agent's `read_resource` on this server.
    public var alwaysAllowResources = false
    /// The server skills (by `SKILL.md` URI) the person chose Always allow for, each bound to the digest of the skill's whole
    /// `{uri, digest}` set when it was approved (SEP-2640's content-bound approval): another set is not approved.
    public var alwaysAllowSkills: [String: String] = [:]
    /// The names in the transport's env (stdio) or headers (HTTP) whose values are secret: not here, but in a store the caller
    /// keeps (the app's Keychain), read when the server is connected. Sorted and unique.
    public private(set) var secretNames: [String]
    /// The person's own OAuth client (HTTP only); nil lets the app register itself (its `MCPClientIdentity`).
    public var oauth: OAuthClient?

    public var id: String { name }

    /// `secretNames` are kept in the transport's env or headers with an empty value, whatever `transport` held for them.
    public init(
        name: String, transport: Transport, enabled: Bool = true, alwaysAllow: [String] = [], secretNames: [String] = [],
        oauth: OAuthClient? = nil
    ) {
        self.name = name
        self.oauth = oauth
        let secrets = Array(Set(secretNames.filter { !$0.isEmpty })).sorted()
        var values = transport.values
        for secret in secrets { values[secret] = "" }
        self.transport = secrets.isEmpty ? transport : transport.with(values: values)
        self.enabled = enabled
        self.alwaysAllow = Array(Set(alwaysAllow)).sorted()
        self.secretNames = secrets
    }

    /// The transport to connect with: each secret name's value from `secrets` (by name). A name `secrets` lacks, or has empty,
    /// is reported (the first, by name) instead, so a secret is never sent empty.
    public func resolved(_ secrets: [String: String]) throws -> Transport {
        var values = transport.values
        for name in secretNames {
            guard let value = secrets[name], !value.isEmpty else { throw MCPConfigError.missingSecret(server: self.name, name: name) }
            values[name] = value
        }
        return secretNames.isEmpty ? transport : transport.with(values: values)
    }

    /// Whether the server signs in with OAuth when it asks to: an HTTP server with no fixed `Authorization` header (plain or
    /// secret, in any letter case). A stdio server takes its credentials from its environment instead.
    public var usesOAuth: Bool {
        guard case let .http(_, headers) = transport else { return false }
        return !headers.keys.contains { $0.lowercased() == "authorization" }
    }

    /// What identifies the server in a list: the command line, or the URL.
    public var summary: String {
        switch transport {
        case let .stdio(command, args, _): ([command] + args).joined(separator: " ")
        case let .http(url, _): url
        }
    }
}

/// Why a config could not be read, parsed or changed. Every case carries what the person needs to fix it.
public enum MCPConfigError: Error, Equatable, LocalizedError, Sendable {
    case unreadable(path: String, reason: String)
    case notJSON(reason: String)
    case missingMCPServers
    case invalidServer(name: String, reason: String)
    case emptyName
    case duplicate(name: String)
    case unknownServer(name: String)
    case unwritable(path: String, reason: String)
    /// A secret name of the server has no value in the store, so the server is not connected (nothing is sent empty).
    case missingSecret(server: String, name: String)
    /// A secret was marked but no value was given for it, and none is stored.
    case secretNeeded(name: String)
    /// The store refused to keep a secret's value.
    case secretNotSaved(name: String)

    public var errorDescription: String? {
        switch self {
        case let .unreadable(path, reason): "Could not read \(path): \(reason)"
        case let .notJSON(reason): "That is not valid JSON: \(reason)"
        case .missingMCPServers:
            "Expected a JSON object with an \"mcpServers\" object, like {\"mcpServers\": {\"name\": {\"command\": \"npx\", \"args\": []}}}."
        case let .invalidServer(name, reason): "Server \"\(name)\": \(reason)"
        case .emptyName: "A server needs a name."
        case let .duplicate(name): "There is already a server named \"\(name)\"."
        case let .unknownServer(name): "No server named \"\(name)\"."
        case let .unwritable(path, reason): "Could not save \(path): \(reason)"
        case let .missingSecret(_, name): "\(name) is missing from the Keychain. Edit the server and enter it again."
        case let .secretNeeded(name): "Enter a value for the secret \(name)."
        case let .secretNotSaved(name): "The Keychain did not save \(name)."
        }
    }
}

/// The servers, sorted by name.
public struct MCPServersConfig: Equatable, Sendable {
    public private(set) var servers: [MCPServerConfig]

    public init(servers: [MCPServerConfig] = []) {
        self.servers = servers.sorted { $0.name < $1.name }
    }

    public func server(named name: String) -> MCPServerConfig? {
        servers.first { $0.name == name }
    }

    /// Add a server; the name must be new and non-empty.
    public mutating func add(_ server: MCPServerConfig) throws {
        let name = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MCPConfigError.emptyName }
        guard self.server(named: name) == nil else { throw MCPConfigError.duplicate(name: name) }
        var added = server
        added.name = name
        servers = (servers + [added]).sorted { $0.name < $1.name }
    }

    /// Replace the server called `name` (it may be renamed, to a name nothing else uses).
    public mutating func replace(_ name: String, with server: MCPServerConfig) throws {
        guard let index = servers.firstIndex(where: { $0.name == name }) else { throw MCPConfigError.unknownServer(name: name) }
        let newName = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { throw MCPConfigError.emptyName }
        guard newName == name || self.server(named: newName) == nil else { throw MCPConfigError.duplicate(name: newName) }
        var replaced = server
        replaced.name = newName
        servers[index] = replaced
        servers.sort { $0.name < $1.name }
    }

    public mutating func remove(_ name: String) throws {
        guard servers.contains(where: { $0.name == name }) else { throw MCPConfigError.unknownServer(name: name) }
        servers.removeAll { $0.name == name }
    }

    public mutating func update(_ name: String, _ change: (inout MCPServerConfig) -> Void) throws {
        guard let index = servers.firstIndex(where: { $0.name == name }) else { throw MCPConfigError.unknownServer(name: name) }
        change(&servers[index])
        servers[index].alwaysAllow = Array(Set(servers[index].alwaysAllow)).sorted()
    }

    // MARK: - JSON

    /// A config file's content. A document without `mcpServers` is an empty config.
    public static func decode(_ data: Data) throws -> MCPServersConfig {
        MCPServersConfig(servers: try parse(data, requireMCPServers: false))
    }

    /// Pasted text: a full `{"mcpServers": {…}}` document, the way Claude's config files and docs show one. Anything else is an
    /// error (so a server's bare object, which has no name, is never guessed at).
    public static func parsePaste(_ text: String) throws -> [MCPServerConfig] {
        try parse(Data(text.utf8), requireMCPServers: true)
    }

    private static func parse(_ data: Data, requireMCPServers: Bool) throws -> [MCPServerConfig] {
        let document: Document
        do {
            document = try JSONDecoder().decode(Document.self, from: data)
        } catch let error as DecodingError {
            throw MCPConfigError.notJSON(reason: describe(error))
        } catch {
            throw MCPConfigError.notJSON(reason: error.localizedDescription)
        }
        guard let entries = document.mcpServers else {
            if requireMCPServers { throw MCPConfigError.missingMCPServers }
            return []
        }
        return try entries.map { name, entry in try entry.server(named: name) }.sorted { $0.name < $1.name }
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case let .dataCorrupted(context), let .typeMismatch(_, context), let .valueNotFound(_, context), let .keyNotFound(_, context):
            context.debugDescription
        @unknown default:
            "unexpected content"
        }
    }

    /// The file's JSON: pretty, keys sorted, `enabled`, `alwaysAllow` and `secretHeaders`/`secretEnv` only when they differ
    /// from the defaults. A secret name's value is written empty.
    public func encoded() throws -> Data {
        var entries: [String: Entry] = [:]
        for server in servers { entries[server.name] = Entry(server) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(Document(mcpServers: entries))
    }

    private struct Document: Codable {
        var mcpServers: [String: Entry]?
    }

    /// An HTTP entry's `oauth`: the person's own client.
    private struct OAuthEntry: Codable {
        var clientId: String
        var clientSecretInKeychain: Bool?
        var redirectURI: String?
    }

    private struct Entry: Codable {
        var type: String?
        var command: String?
        var args: [String]?
        var env: [String: String]?
        var url: String?
        var headers: [String: String]?
        var enabled: Bool?
        var alwaysAllow: [String]?
        var alwaysAllowResources: Bool?
        var alwaysAllowSkills: [String: String]?
        var secretHeaders: [String]?
        var secretEnv: [String]?
        var oauth: OAuthEntry?

        init(_ server: MCPServerConfig) {
            // A secret name is written with an empty value, whatever the transport holds for it.
            var values = server.transport.values
            for name in server.secretNames { values[name] = "" }
            let secrets = server.secretNames.isEmpty ? nil : server.secretNames
            switch server.transport {
            case let .stdio(command, args, _):
                self.command = command
                self.args = args.isEmpty ? nil : args
                env = values.isEmpty ? nil : values
                secretEnv = secrets
            case let .http(url, _):
                type = "http"
                self.url = url
                headers = values.isEmpty ? nil : values
                secretHeaders = secrets
                oauth = server.oauth.map { client in
                    OAuthEntry(
                        clientId: client.clientID, clientSecretInKeychain: client.clientSecretInKeychain ? true : nil,
                        redirectURI: client.redirectURI
                    )
                }
            }
            enabled = server.enabled ? nil : false
            alwaysAllow = server.alwaysAllow.isEmpty ? nil : server.alwaysAllow
            alwaysAllowResources = server.alwaysAllowResources ? true : nil
            alwaysAllowSkills = server.alwaysAllowSkills.isEmpty ? nil : server.alwaysAllowSkills
        }

        func server(named name: String) throws -> MCPServerConfig {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw MCPConfigError.emptyName }
            func invalid(_ reason: String) -> MCPConfigError { .invalidServer(name: trimmed, reason: reason) }
            let command = self.command?.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = self.url?.trimmingCharacters(in: .whitespacesAndNewlines)
            let transport: MCPServerConfig.Transport
            let secrets: [String]
            var client: MCPServerConfig.OAuthClient?
            switch (command?.isEmpty == false, url?.isEmpty == false) {
            case (true, true):
                throw invalid("has both a \"command\" and a \"url\"; use one.")
            case (false, false):
                throw invalid("needs a \"command\" (a program to run) or a \"url\" (an HTTP server).")
            case (true, false):
                transport = .stdio(command: command ?? "", args: args ?? [], env: env ?? [:])
                secrets = secretEnv ?? []
            case (false, true):
                let text = url ?? ""
                guard let parsed = URL(string: text), let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme),
                      parsed.host != nil else {
                    throw invalid("\"\(text)\" is not an http(s) URL.")
                }
                transport = .http(url: text, headers: headers ?? [:])
                secrets = secretHeaders ?? []
                // Kept as written: a redirect URI that cannot be used is the server's failed status, not the whole file's.
                client = oauth.flatMap { entry in
                    let id = entry.clientId.trimmingCharacters(in: .whitespacesAndNewlines)
                    return id.isEmpty ? nil : MCPServerConfig.OAuthClient(
                        clientID: id, clientSecretInKeychain: entry.clientSecretInKeychain ?? false, redirectURI: entry.redirectURI
                    )
                }
            }
            var server = MCPServerConfig(
                name: trimmed, transport: transport, enabled: enabled ?? true, alwaysAllow: alwaysAllow ?? [], secretNames: secrets,
                oauth: client
            )
            server.alwaysAllowResources = alwaysAllowResources ?? false
            server.alwaysAllowSkills = alwaysAllowSkills ?? [:]
            return server
        }
    }
}

/// The config file and the folder of per-server logs, both under the app's Application Support folder unless the environment
/// says otherwise. The app names both: its folder (`appFolder`, under `Library/Application Support`) and the environment
/// variable that overrides the file's path (`overrideVariable`).
public enum MCPServersFile {
    public static let fileName = "mcp-servers.json"

    /// `~/Library/Application Support/<appFolder>/mcp-servers.json`, or `$<overrideVariable>` when it is set and not empty
    /// (a leading `~` is the process's real home). `environment` and `home` are injectable so a test never reaches the real
    /// file.
    public static func defaultURL(
        appFolder: String, overrideVariable: String,
        environment: [String: String] = ProcessInfo.processInfo.environment, home: URL = currentHome
    ) -> URL {
        if let override = overridePath(overrideVariable, environment) {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return applicationSupport(appFolder, home: home).appendingPathComponent(fileName)
    }

    /// Where each server's stderr log goes: `MCP Logs` beside the default config file, or `mcp-logs` beside an overridden one
    /// (so a run that redirects the config never writes logs into the real Application Support folder).
    public static func defaultLogDirectory(
        appFolder: String, overrideVariable: String,
        environment: [String: String] = ProcessInfo.processInfo.environment, home: URL = currentHome
    ) -> URL {
        if overridePath(overrideVariable, environment) != nil {
            return defaultURL(appFolder: appFolder, overrideVariable: overrideVariable, environment: environment, home: home)
                .deletingLastPathComponent().appendingPathComponent("mcp-logs", isDirectory: true)
        }
        return applicationSupport(appFolder, home: home).appendingPathComponent("MCP Logs", isDirectory: true)
    }

    /// The current user's home folder: `defaultURL`'s and `defaultLogDirectory`'s `home` unless a test gives another.
    public static var currentHome: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser
        #else
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #endif
    }

    /// `home/Library/Application Support/<appFolder>`.
    private static func applicationSupport(_ appFolder: String, home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support", isDirectory: true).appendingPathComponent(appFolder, isDirectory: true)
    }

    /// `$<variable>`, when set and not empty: whether `defaultURL` is overridden, which moves the logs beside the overridden
    /// file.
    private static func overridePath(_ variable: String, _ environment: [String: String]) -> String? {
        guard let path = environment[variable], !path.isEmpty else { return nil }
        return path
    }

    /// The config at `url`. A missing file is an empty config; a file that cannot be read or parsed throws.
    public static func load(from url: URL) throws -> MCPServersConfig {
        guard FileManager.default.fileExists(atPath: url.path) else { return MCPServersConfig() }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw MCPConfigError.unreadable(path: url.path, reason: error.localizedDescription)
        }
        return try MCPServersConfig.decode(data)
    }

    /// Write `config` to `url`, creating its folder.
    public static func save(_ config: MCPServersConfig, to url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try config.encoded().write(to: url, options: .atomic)
        } catch {
            throw MCPConfigError.unwritable(path: url.path, reason: error.localizedDescription)
        }
    }
}
