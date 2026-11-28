import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// Where the config file and the logs are, for the app's folder and override variable: two apps, each with a home of its
/// own, and no name built in (another app's variable, and the one this module came with, change nothing).
@Suite("MCP servers file location")
struct MCPServersFileLocationTests {
    struct App: Sendable, CustomTestStringConvertible {
        var folder: String
        var variable: String
        /// The other app's variable, which must not move this one's file.
        var otherVariable: String
        /// The folder of this app's override, under the test's temporary folder.
        var overrideFolder: String

        var testDescription: String { folder }
    }

    static let apps = [
        App(folder: "AcmeApp", variable: "ACME_MCP_SERVERS_FILE", otherVariable: "MNEME_SERVERS_PATH", overrideFolder: "acme-override"),
        App(folder: "Mneme Desk", variable: "MNEME_SERVERS_PATH", otherVariable: "ACME_MCP_SERVERS_FILE", overrideFolder: "mneme-override")
    ]

    private struct Resolved {
        var url: URL
        var logs: URL
    }

    private func resolve(_ app: App, _ environment: [String: String], home: URL) -> Resolved {
        Resolved(
            url: MCPServersFile.defaultURL(appFolder: app.folder, overrideVariable: app.variable, environment: environment, home: home),
            logs: MCPServersFile.defaultLogDirectory(appFolder: app.folder, overrideVariable: app.variable, environment: environment, home: home)
        )
    }

    /// The default location under `home`, checked exactly.
    private func expectDefault(_ resolved: Resolved, _ app: App, home: URL, _ comment: Comment) {
        let support = home.path + "/Library/Application Support/" + app.folder
        #expect(resolved.url == home.appendingPathComponent("Library/Application Support/\(app.folder)/mcp-servers.json"), comment)
        #expect(resolved.url.path == support + "/mcp-servers.json", comment)
        #expect(resolved.logs == home.appendingPathComponent("Library/Application Support/\(app.folder)/MCP Logs", isDirectory: true), comment)
        #expect(resolved.logs.path == support + "/MCP Logs", comment)
    }

    @Test("unset, the file and the logs are in the app's Application Support folder under the home", arguments: apps)
    func unset(_ app: App) throws {
        let home = try FakeMCPServer.temporaryFolder("home-\(app.overrideFolder)")
        expectDefault(resolve(app, [:], home: home), app, home: home, "unset")
    }

    @Test("set to empty, it is the same as unset", arguments: apps)
    func empty(_ app: App) throws {
        let home = try FakeMCPServer.temporaryFolder("home-\(app.overrideFolder)")
        expectDefault(resolve(app, [app.variable: ""], home: home), app, home: home, "empty")
    }

    @Test("set, the file is exactly the variable's path and the logs are mcp-logs beside it", arguments: apps)
    func set(_ app: App) throws {
        let home = try FakeMCPServer.temporaryFolder("home-\(app.overrideFolder)")
        let root = try FakeMCPServer.temporaryFolder("override")
        let path = root.path + "/\(app.overrideFolder)/servers.json"
        let resolved = resolve(app, [app.variable: path], home: home)
        #expect(resolved.url == URL(fileURLWithPath: path))
        #expect(resolved.url.path == path)
        #expect(resolved.logs == URL(fileURLWithPath: root.path + "/\(app.overrideFolder)", isDirectory: true).appendingPathComponent("mcp-logs", isDirectory: true))
        #expect(resolved.logs.path == root.path + "/\(app.overrideFolder)/mcp-logs")
    }

    @Test("SILVERPOINT_MCP_SERVERS_FILE alone is ignored", arguments: apps)
    func silverpointVariableIgnored(_ app: App) throws {
        let home = try FakeMCPServer.temporaryFolder("home-\(app.overrideFolder)")
        let elsewhere = try FakeMCPServer.temporaryFolder("elsewhere").appendingPathComponent("servers.json").path
        expectDefault(resolve(app, ["SILVERPOINT_MCP_SERVERS_FILE": elsewhere], home: home), app, home: home, "SILVERPOINT_ variable")
    }

    @Test("the other app's variable is ignored", arguments: apps)
    func otherAppsVariableIgnored(_ app: App) throws {
        let home = try FakeMCPServer.temporaryFolder("home-\(app.overrideFolder)")
        let elsewhere = try FakeMCPServer.temporaryFolder("elsewhere").appendingPathComponent("servers.json").path
        expectDefault(resolve(app, [app.otherVariable: elsewhere], home: home), app, home: home, "\(app.otherVariable)")
    }
}
