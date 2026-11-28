import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// `secretHeaders` / `secretEnv` in the servers file: names only, values empty, read back as secret; older files unchanged;
/// and the stderr log hiding a secret value even when it arrives in pieces.
@Suite("MCP server secret names")
struct MCPServerSecretNamesTests {
    @Test("secret names are written beside the values with empty values, read back as secret, and resolve only with every value")
    func roundTrip() throws {
        let config = MCPServersConfig(servers: [
            MCPServerConfig(
                name: "icons", transport: .stdio(command: "npx", args: [], env: ["KEY": "typed-but-secret", "REGION": "eu"]),
                secretNames: ["KEY"]
            ),
            MCPServerConfig(name: "web", transport: .http(url: "http://h/mcp", headers: ["Authorization": "x"]), secretNames: ["Authorization"])
        ])
        let data = try config.encoded()
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("typed-but-secret"), "a secret name's value is never written")
        #expect(text.contains(#""secretEnv" : ["#) && text.contains(#""secretHeaders" : ["#))
        let back = try MCPServersConfig.decode(data)
        #expect(back == config)
        let icons = try #require(back.server(named: "icons"))
        #expect(icons.secretNames == ["KEY"])
        #expect(icons.transport == .stdio(command: "npx", args: [], env: ["KEY": "", "REGION": "eu"]))
        #expect(try icons.resolved(["KEY": "v"]) == .stdio(command: "npx", args: [], env: ["KEY": "v", "REGION": "eu"]))
        #expect(throws: MCPConfigError.missingSecret(server: "icons", name: "KEY")) { try icons.resolved([:]) }
        #expect(throws: MCPConfigError.missingSecret(server: "icons", name: "KEY")) { try icons.resolved(["KEY": ""]) }

        // A Claude-style reader sees the name with an empty value.
        let claude = try #require(try JSONSerialization.jsonObject(with: data) as? [String: [String: [String: Any]]])
        #expect(claude["mcpServers"]?["web"]?["headers"] as? [String: String] == ["Authorization": ""])
    }

    @Test("a file without the new fields reads as before: every value plain, no secret names, and writes no new field")
    func olderFile() throws {
        let older = #"{"mcpServers":{"a":{"command":"x","env":{"TOKEN":"t"}},"b":{"url":"http://h/m","headers":{"Authorization":"Bearer s"}}}}"#
        let config = try MCPServersConfig.decode(Data(older.utf8))
        #expect(config.servers.allSatisfy { $0.secretNames.isEmpty })
        #expect(config.server(named: "a")?.transport == .stdio(command: "x", args: [], env: ["TOKEN": "t"]))
        #expect(try config.server(named: "b")?.resolved([:]) == .http(url: "http://h/m", headers: ["Authorization": "Bearer s"]))
        let written = String(decoding: try config.encoded(), as: UTF8.self)
        #expect(!written.contains("secret"))
        #expect(try MCPServersConfig.decode(Data(written.utf8)) == config)
    }

    @Test("the log hides a secret value, whole lines and lines split across reads alike, in the file and in the error tail")
    func logRedaction() throws {
        let folder = try FakeMCPServer.temporaryFolder("redact-log")
        let log = StderrLog(directory: folder, server: "s", redacting: ["s3cret-VALUE"])
        log.begin(command: "run")
        log.append(Data("first s3cret-VALUE line\nsecond s3cr".utf8))
        log.append(Data("et-VALUE end\nunfinished s3cret-".utf8))
        #expect(log.tail.contains("unfinished [redacted]") == false, "a partial value stays partial")
        log.append(Data("VALUE".utf8))
        #expect(log.tail.hasSuffix("unfinished [redacted]"), "\(log.tail)")
        log.note("noted s3cret-VALUE")
        log.close()
        let text = try String(contentsOf: log.url, encoding: .utf8)
        #expect(!text.contains("s3cret-VALUE"), "\(text)")
        #expect(text.contains("first [redacted] line\nsecond [redacted] end\nunfinished [redacted]--- noted [redacted]\n"), "\(text)")

        let plain = StderrLog(directory: folder, server: "p")
        plain.begin(command: "run")
        plain.append(Data("as is, no newline".utf8))
        #expect(plain.tail == "as is, no newline", "with nothing to hide, output is written as it arrives")
        plain.close()
    }

    @Test("a value with a newline in it is hidden across reads, never written half and half")
    func multilineValueRedaction() throws {
        let folder = try FakeMCPServer.temporaryFolder("redact-multiline")
        let log = StderrLog(directory: folder, server: "m", redacting: ["abc\ndef"])
        log.begin(command: "run")
        log.append(Data("prefix abc\n".utf8))
        log.append(Data("def suffix\n".utf8))
        log.close()
        let text = try String(contentsOf: log.url, encoding: .utf8)
        #expect(!text.contains("abc"), "\(text)")
        #expect(!text.contains("def"), "\(text)")
        #expect(text.contains("prefix [redacted] suffix\n"), "\(text)")
    }

    @Test("a value that is the marker, or part of it, is still removed: another marker stands in")
    func valueEqualToTheMarker() throws {
        #expect(SecretRedaction.redact("token [redacted] end", hiding: ["[redacted]"]) == "token [hidden] end")
        #expect(SecretRedaction.redact("x d x", hiding: ["d"]) == "x \u{2022}\u{2022}\u{2022} x")
        #expect(!SecretRedaction.redact("a*b", hiding: ["[redacted]", "[hidden]", "\u{2022}\u{2022}\u{2022}", "*"]).contains("*"))
        let folder = try FakeMCPServer.temporaryFolder("redact-marker")
        let log = StderrLog(directory: folder, server: "k", redacting: ["[redacted]"])
        log.begin(command: "run")
        log.append(Data("key [redacted] here\n".utf8))
        log.close()
        let text = try String(contentsOf: log.url, encoding: .utf8)
        #expect(!text.contains("[redacted]"), "\(text)")
        #expect(text.contains("key [hidden] here\n"), "\(text)")
    }
}
