import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

@Suite("MCP servers config")
struct MCPServersConfigTests {
    private let pasted = """
    {"mcpServers":{"a":{"command":"x","args":["1"],"env":{"K":"V"}},"b":{"url":"http://h/mcp","headers":{"Authorization":"Bearer s"}}}}
    """

    @Test("pasting an mcpServers document yields a stdio and an HTTP server, both enabled, with the fields as given")
    func paste() throws {
        let servers = try MCPServersConfig.parsePaste(pasted)
        #expect(servers.count == 2)
        let a = try #require(servers.first { $0.name == "a" })
        let b = try #require(servers.first { $0.name == "b" })
        #expect(a.transport == .stdio(command: "x", args: ["1"], env: ["K": "V"]))
        #expect(b.transport == .http(url: "http://h/mcp", headers: ["Authorization": "Bearer s"]))
        #expect(a.enabled && b.enabled)
        #expect(a.alwaysAllow.isEmpty && b.alwaysAllow.isEmpty)
    }

    @Test("a tolerated type, and no args or env, is still a server")
    func typeIsTolerated() throws {
        let servers = try MCPServersConfig.parsePaste(
            #"{"mcpServers":{"s":{"type":"stdio","command":"npx"},"h":{"type":"http","url":"https://example.com/mcp"},"l":{"type":"sse","url":"https://example.com/sse"}}}"#
        )
        #expect(servers.map(\.name) == ["h", "l", "s"])
        #expect(servers[2].transport == .stdio(command: "npx", args: [], env: [:]))
    }

    @Test("save then reload gives an equal config, with enabled:false and the always-allow list kept, and secrets verbatim in the file")
    func roundTrip() throws {
        let folder = try FakeMCPServer.temporaryFolder("config")
        let url = folder.appendingPathComponent("mcp-servers.json")
        var config = MCPServersConfig(servers: try MCPServersConfig.parsePaste(pasted))
        try config.update("a") {
            $0.enabled = false
            $0.alwaysAllow = ["search", "lookup", "search"]
        }
        try MCPServersFile.save(config, to: url)
        let loaded = try MCPServersFile.load(from: url)
        #expect(loaded == config)
        let a = try #require(loaded.server(named: "a"))
        #expect(a.enabled == false)
        #expect(a.alwaysAllow == ["lookup", "search"])
        #expect(loaded.server(named: "b")?.enabled == true)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("Bearer s"))
        #expect(text.contains(#""K" : "V""#))
        #expect(text.contains("http://h/mcp"), "slashes are not escaped")
    }

    @Test("the file is in the shape Claude's config has, so it can be copied back")
    func shape() throws {
        let data = try MCPServersConfig(servers: try MCPServersConfig.parsePaste(pasted)).encoded()
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try #require(object["mcpServers"] as? [String: [String: Any]])
        #expect(servers["a"]?["command"] as? String == "x")
        #expect(servers["a"]?["args"] as? [String] == ["1"])
        #expect(servers["b"]?["url"] as? String == "http://h/mcp")
        #expect(servers["a"]?["enabled"] == nil, "the default is not written")
    }

    /// The test app's folder and override variable (each app passes its own).
    private let appFolder = "TestApp"
    private let variable = "TESTAPP_MCP_SERVERS_FILE"

    @Test("the default path is Application Support under the home, and the app's override variable (never another spelling) redirects it")
    func paths() throws {
        let home = try FakeMCPServer.temporaryFolder("home")
        func url(_ environment: [String: String]) -> URL {
            MCPServersFile.defaultURL(appFolder: appFolder, overrideVariable: variable, environment: environment, home: home)
        }
        func logs(_ environment: [String: String]) -> URL {
            MCPServersFile.defaultLogDirectory(appFolder: appFolder, overrideVariable: variable, environment: environment, home: home)
        }
        #expect(url([:]) == home.appendingPathComponent("Library/Application Support/TestApp/mcp-servers.json"))
        let elsewhere = home.appendingPathComponent("elsewhere.json").path
        #expect(url([variable: elsewhere]).path == elsewhere)
        #expect(url(["VELLUM_MCP_SERVERS_FILE": elsewhere]).path != elsewhere)
        #expect(url([variable: ""]).lastPathComponent == "mcp-servers.json")
        #expect(logs([:]).path.hasPrefix(home.path))
        #expect(logs([variable: elsewhere]).path.hasPrefix(home.path))
    }

    @Test("the app's override variable redirects both load and save")
    func redirect() throws {
        let home = try FakeMCPServer.temporaryFolder("home")
        let target = home.appendingPathComponent("custom/place.json")
        let url = MCPServersFile.defaultURL(
            appFolder: appFolder, overrideVariable: variable, environment: [variable: target.path], home: home
        )
        #expect(url == target)
        try MCPServersFile.save(MCPServersConfig(servers: try MCPServersConfig.parsePaste(pasted)), to: url)
        #expect(FileManager.default.fileExists(atPath: target.path))
        #expect(try MCPServersFile.load(from: url).servers.count == 2)
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("Library").path), "nothing under the home")
    }

    @Test("a missing file is an empty config and not an error")
    func missing() throws {
        let folder = try FakeMCPServer.temporaryFolder("config")
        #expect(try MCPServersFile.load(from: folder.appendingPathComponent("nope.json")).servers.isEmpty)
    }

    @Test("a malformed file is a typed load error")
    func malformed() throws {
        let folder = try FakeMCPServer.temporaryFolder("config")
        let url = folder.appendingPathComponent("bad.json")
        try Data("{ not json".utf8).write(to: url)
        #expect(throws: MCPConfigError.self) { try MCPServersFile.load(from: url) }
        try Data(#"{"mcpServers":{"x":{"args":["1"]}}}"#.utf8).write(to: url)
        do {
            _ = try MCPServersFile.load(from: url)
            Issue.record("a server with neither command nor url loaded")
        } catch let error as MCPConfigError {
            #expect(error == .invalidServer(name: "x", reason: "needs a \"command\" (a program to run) or a \"url\" (an HTTP server)."))
        }
    }

    @Test("invalid pastes are errors: bad JSON, no mcpServers, a bare server, a bad URL, both transports")
    func invalidPastes() {
        for text in [
            "not json", "[]", "{}", #"{"servers":{}}"#, #"{"command":"x"}"#,
            #"{"mcpServers":{"a":{"url":"not a url"}}}"#, #"{"mcpServers":{"a":{"url":"ftp://h/x"}}}"#,
            #"{"mcpServers":{"a":{"command":"x","url":"http://h/mcp"}}}"#, #"{"mcpServers":{"a":{}}}"#
        ] {
            #expect(throws: MCPConfigError.self, "\(text)") { try MCPServersConfig.parsePaste(text) }
        }
    }

    @Test("adding, replacing and removing keep names unique and sorted")
    func editing() throws {
        var config = MCPServersConfig()
        try config.add(MCPServerConfig(name: "zed", transport: .stdio(command: "z", args: [], env: [:])))
        try config.add(MCPServerConfig(name: "  alpha ", transport: .http(url: "http://h/mcp", headers: [:])))
        #expect(config.servers.map(\.name) == ["alpha", "zed"])
        #expect(throws: MCPConfigError.duplicate(name: "zed")) {
            try config.add(MCPServerConfig(name: "zed", transport: .stdio(command: "z", args: [], env: [:])))
        }
        #expect(throws: MCPConfigError.emptyName) { try config.add(MCPServerConfig(name: " ", transport: .stdio(command: "z", args: [], env: [:]))) }
        try config.replace("zed", with: MCPServerConfig(name: "beta", transport: .stdio(command: "b", args: ["-v"], env: [:])))
        #expect(config.servers.map(\.name) == ["alpha", "beta"])
        #expect(throws: MCPConfigError.duplicate(name: "alpha")) {
            try config.replace("beta", with: MCPServerConfig(name: "alpha", transport: .stdio(command: "b", args: [], env: [:])))
        }
        try config.remove("alpha")
        #expect(config.servers.map(\.name) == ["beta"])
        #expect(throws: MCPConfigError.unknownServer(name: "alpha")) { try config.remove("alpha") }
    }

    @Test("an HTTP server's oauth client (id, secret flag, redirect URI) round-trips, and a file without one reads as before")
    func oauthRoundTrip() throws {
        let client = MCPServerConfig.OAuthClient(
            clientID: "mine", clientSecretInKeychain: true, redirectURI: "http://127.0.0.1:47123/oauth/callback"
        )
        let config = MCPServersConfig(servers: [
            MCPServerConfig(name: "docs", transport: .http(url: "https://mcp.example/mcp", headers: [:]), oauth: client),
            MCPServerConfig(name: "plain", transport: .http(url: "https://plain.example/mcp", headers: [:]),
                            oauth: .init(clientID: "id-only"))
        ])
        let data = try config.encoded()
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""clientId" : "mine""#))
        #expect(text.contains(#""clientSecretInKeychain" : true"#))
        #expect(text.contains(#""redirectURI" : "http://127.0.0.1:47123/oauth/callback""#))
        let decoded = try MCPServersConfig.decode(data)
        #expect(decoded == config)
        #expect(decoded.server(named: "plain")?.oauth == .init(clientID: "id-only"))

        let older = #"{"mcpServers":{"web":{"type":"http","url":"https://x.example/mcp","headers":{"X-Key":"v"}}}}"#
        let read = try MCPServersConfig.decode(Data(older.utf8))
        #expect(read == MCPServersConfig(servers: [MCPServerConfig(name: "web", transport: .http(url: "https://x.example/mcp", headers: ["X-Key": "v"]))]))
        #expect(read.server(named: "web")?.oauth == nil)
        #expect(!String(decoding: try read.encoded(), as: UTF8.self).contains("oauth"))
    }

    @Test("a redirect URI must be http://127.0.0.1:<1024–65535>/<path> with no query")
    func redirectURIs() {
        for bad in ["https://127.0.0.1:5/cb", "http://localhost:5/cb", "http://127.0.0.1/cb", "http://127.0.0.1:80/cb?x=1",
                    "http://127.0.0.1:80/cb", "http://127.0.0.1:47123/cb?x=1", "http://127.0.0.1:47123/cb#f", "http://127.0.0.1:70000/cb",
                    "http://127.0.0.1:47123", "HTTP://127.0.0.1:47123/cb"] {
            #expect(MCPServerConfig.OAuthClient.redirectProblem(bad) != nil, "\(bad)")
        }
        for good in ["http://127.0.0.1:47123/oauth/callback", "http://127.0.0.1:1024/", "http://127.0.0.1:65535/a/b"] {
            #expect(MCPServerConfig.OAuthClient.redirectProblem(good) == nil, "\(good)")
        }
    }
}
