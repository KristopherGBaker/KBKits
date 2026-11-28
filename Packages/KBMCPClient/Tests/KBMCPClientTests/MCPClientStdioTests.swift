import Foundation
import KBMCPServer
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// The client against `FakeMCPServer`, a real child process speaking stdio. Timeouts are short here; every wait is bounded.
@Suite("MCP client over stdio")
struct MCPClientStdioTests {
    private let logs: URL

    init() throws {
        logs = try FakeMCPServer.temporaryFolder("mcp-logs")
    }

    private func client(
        _ name: String = "alpha", _ arguments: [String] = [], timeout: Duration = .seconds(10)
    ) throws -> MCPClient {
        MCPClient(
            name: name, identity: .test, transport: try FakeMCPServer.transport(["--id", name] + arguments), logDirectory: logs,
            options: MCPClientOptions(connectTimeout: timeout, requestTimeout: timeout)
        )
    }

    @Test("initialize succeeds, tools/list returns the fake's tools with their exact names, descriptions and schemas, and tools/call returns its text")
    func handshake() async throws {
        let client = try client()
        let info = try await client.connect()
        #expect(info.name == "FakeMCPServer")
        #expect(info.protocolVersion == MCPClient.protocolVersion)
        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["search", "echo", "oneof", "fail", "snap", "env"])
        let echo = try #require(tools.first { $0.name == "echo" })
        #expect(echo.description == "Return the arguments it was given.")
        #expect(echo.inputSchema == [
            "type": "object", "properties": ["text": ["type": "string", "description": "Anything"]], "required": []
        ])
        let search = try #require(tools.first { $0.name == "search" })
        #expect(search.description == "Search the icon library for an icon by name or tag.")
        #expect(search.inputSchema["required"] == ["query"])
        #expect(search.inputSchema["properties"]?["filters"]?["required"] == ["tag"])
        #expect(search.inputSchema["properties"]?["style"]?["enum"] == ["line", "solid", "duotone"])
        let result = try await client.callTool("echo", arguments: ["text": "hi"])
        #expect(result.text == #"alpha echo {"text":"hi"}"#)
        #expect(!result.isError)
        await client.close()
    }

    @Test("tool arguments reach the server as the bytes the caller had, and a multi-line object is re-encoded on one line")
    func rawArguments() async throws {
        let client = try client()
        try await client.connect()
        let compact = #"{"b":[1,2.5,{"z":"é/\"q\""}],"a":null}"#
        #expect(try await client.callTool("echo", rawArguments: Data(compact.utf8)).text == "alpha echo \(compact)")
        let spread = "{\n  \"text\": \"x\"\n}"
        #expect(try await client.callTool("echo", rawArguments: Data(spread.utf8)).text == #"alpha echo {"text":"x"}"#)
        #expect(try await client.callTool("echo", rawArguments: Data()).text == "alpha echo {}")
        for bad in ["[1]", "\"x\"", "{nope"] {
            await #expect(throws: MCPClientError.self, "\(bad)") { try await client.callTool("echo", rawArguments: Data(bad.utf8)) }
        }
        await client.close()
    }

    @Test("an image in the result comes back as its bytes, and isError is reported")
    func imagesAndErrors() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03])
        let client = try client("pics", ["--image-b64", png.base64EncodedString()])
        try await client.connect()
        let snap = try await client.callTool("snap")
        #expect(snap.images.count == 1)
        #expect(snap.images.first?.data == png)
        #expect(snap.images.first?.mimeType == "image/png")
        #expect(snap.text == "pics snap")
        let failed = try await client.callTool("fail")
        #expect(failed.isError)
        #expect(failed.text == "pics refused: nothing to do")
        await #expect(throws: MCPClientError.rpc(server: "pics", code: -32_602, message: "Unknown tool: nope")) {
            try await client.callTool("nope")
        }
        await client.close()
    }

    @Test("a call the server never answers fails with a timeout within the timeout plus 2 s, and the main actor stays free meanwhile")
    @MainActor
    func timeoutKeepsMainActorFree() async throws {
        let client = try client("slow", ["--hang-call"], timeout: .seconds(2))
        try await client.connect()
        let started = Date()
        let tick = Task { @MainActor in Date() }
        do {
            _ = try await client.callTool("echo")
            Issue.record("a call nobody answers succeeded")
        } catch let error as MCPClientError {
            guard case let .timedOut(server, method, seconds) = error else {
                Issue.record("expected a timeout, got \(error)")
                return
            }
            #expect(server == "slow")
            #expect(method == "tools/call")
            #expect(seconds == 2)
        }
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed >= 1.9 && elapsed < 4, "took \(elapsed) s")
        let ticked = await tick.value.timeIntervalSince(started)
        #expect(ticked < 1, "a main-actor task waited \(ticked) s behind the call")
        await client.close()
    }

    @Test("a per-call timeout overrides the default, and a server that never answers initialize fails the connect")
    func timeouts() async throws {
        let hanging = try client("quiet", ["--hang-init"], timeout: .seconds(1))
        let started = Date()
        await #expect(throws: MCPClientError.timedOut(server: "quiet", method: "initialize", seconds: 1)) { try await hanging.connect() }
        #expect(Date().timeIntervalSince(started) < 3)
        let pid = hanging.processID
        if let pid { #expect(FakeMCPServer.eventually { FakeMCPServer.isGone(pid) }, "a failed connect leaves no child") }

        let slow = try client("slowcall", ["--hang-call"], timeout: .seconds(30))
        try await slow.connect()
        let callStarted = Date()
        await #expect(throws: MCPClientError.self) { try await slow.callTool("echo", rawArguments: Data("{}".utf8), timeout: .milliseconds(500)) }
        #expect(Date().timeIntervalSince(callStarted) < 3)
        await slow.close()
    }

    @Test("cancelling the task that waits on a call ends the wait at once")
    func cancellation() async throws {
        let client = try client("held", ["--hang-call"], timeout: .seconds(30))
        try await client.connect()
        let call = Task { try await client.callTool("echo") }
        try await Task.sleep(for: .milliseconds(200))
        let started = Date()
        call.cancel()
        let outcome = await call.result
        #expect(Date().timeIntervalSince(started) < 2)
        if case .success = outcome { Issue.record("a cancelled call succeeded") }
        await client.close()
    }

    @Test("a server that exits during a call gives an exited error naming it, and every later call fails the same way at once")
    func crash() async throws {
        let client = try client("fragile", ["--crash-call"])
        try await client.connect()
        do {
            _ = try await client.callTool("echo")
            Issue.record("a crashed server answered")
        } catch let error as MCPClientError {
            guard case let .exited(server, status, detail) = error else {
                Issue.record("expected exited, got \(error)")
                return
            }
            #expect(server == "fragile")
            #expect(status == 3 || status == nil)
            #expect(error.localizedDescription.contains("\"fragile\""))
            _ = detail
        }
        let started = Date()
        await #expect(throws: MCPClientError.self) { try await client.callTool("echo") }
        #expect(Date().timeIntervalSince(started) < 1)
        await client.close()
    }

    @Test("a line that is not JSON gives a malformed-response error")
    func garbage() async throws {
        let client = try client("noisy", ["--garbage-call"])
        try await client.connect()
        do {
            _ = try await client.callTool("echo")
            Issue.record("garbage was accepted")
        } catch let error as MCPClientError {
            guard case let .malformedResponse(server, detail) = error else {
                Issue.record("expected malformedResponse, got \(error)")
                return
            }
            #expect(server == "noisy")
            #expect(detail.contains("this is not json"))
        }
        await client.close()
    }

    @Test("a command that does not exist fails to start, naming the command")
    func missingCommand() async throws {
        let client = MCPClient(
            name: "ghost", identity: .test, transport: .stdio(command: "definitely-not-a-real-command-4821", args: [], env: [:]), logDirectory: logs
        )
        do {
            try await client.connect()
            Issue.record("a missing command connected")
        } catch let error as MCPClientError {
            guard case let .failedToStart(server, command, _) = error else {
                Issue.record("expected failedToStart, got \(error)")
                return
            }
            #expect(server == "ghost")
            #expect(command == "definitely-not-a-real-command-4821")
            #expect(error.localizedDescription.contains("definitely-not-a-real-command-4821"))
        }
        await #expect(throws: MCPClientError.self) { try await client.callTool("echo") }
    }

    @Test("a program that exits at once fails the connect with an exited error naming it and its status")
    func exitsAtOnce() async throws {
        let client = try client("brief", ["--exit-now", "--stderr", "no thanks"])
        do {
            try await client.connect()
            Issue.record("a program that exited connected")
        } catch let error as MCPClientError {
            guard case let .exited(server, status, _) = error else {
                Issue.record("expected exited, got \(error)")
                return
            }
            #expect(server == "brief")
            #expect(status == 5 || status == nil)
        }
    }

    @Test("what the server writes to stderr goes to its own log file and no other server's")
    func stderrLog() async throws {
        let alpha = try client("alpha", ["--stderr", "alpha-says-hello"])
        let beta = try client("beta", ["--stderr", "beta-says-hi"])
        try await alpha.connect()
        try await beta.connect()
        let alphaLog = alpha.logURL
        let betaLog = beta.logURL
        #expect(alphaLog.deletingLastPathComponent() == logs)
        #expect(alphaLog != betaLog)
        func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
        #expect(FakeMCPServer.eventually { text(alphaLog).contains("alpha-says-hello") && text(betaLog).contains("beta-says-hi") })
        #expect(!text(alphaLog).contains("beta-says-hi"))
        #expect(!text(betaLog).contains("alpha-says-hello"))
        await alpha.close()
        await beta.close()
    }

    @Test("the environment in the config reaches the child over what it inherits")
    func environment() async throws {
        let client = MCPClient(
            name: "env", identity: .test, transport: try FakeMCPServer.transport(["--id", "env"], env: ["EXTRA": "1", "OVERRIDDEN": "config"]),
            logDirectory: logs, baseEnvironment: ["PATH": "/usr/bin:/bin", "FROM_BASE": "yes", "OVERRIDDEN": "base"]
        )
        try await client.connect()
        #expect(try await client.callTool("env", arguments: ["name": "EXTRA"]).text == "env env EXTRA=1")
        #expect(try await client.callTool("env", arguments: ["name": "FROM_BASE"]).text == "env env FROM_BASE=yes")
        #expect(try await client.callTool("env", arguments: ["name": "OVERRIDDEN"]).text == "env env OVERRIDDEN=config")
        await client.close()
    }

    @Test("closing ends the child process within 2 s, and a closed client refuses calls")
    func closing() async throws {
        let client = try client()
        try await client.connect()
        let pid = try #require(client.processID)
        #expect(!FakeMCPServer.isGone(pid))
        await client.close()
        #expect(FakeMCPServer.eventually { FakeMCPServer.isGone(pid) })
        await #expect(throws: MCPClientError.notConnected(server: "alpha")) { try await client.callTool("echo") }
    }

    @Test("terminateNow ends the child synchronously")
    func terminateNow() async throws {
        let client = try client("sync")
        try await client.connect()
        let pid = try #require(client.processID)
        client.terminateNow()
        #expect(FakeMCPServer.eventually { FakeMCPServer.isGone(pid) })
    }

    @Test("a child that ignores SIGTERM is killed")
    func stubbornChild() async throws {
        let client = try client("stubborn", ["--ignore-term", "--hang-init"], timeout: .milliseconds(300))
        await #expect(throws: MCPClientError.self) { try await client.connect() }
        let pid = try #require(client.processID)
        #expect(FakeMCPServer.eventually(seconds: 3) { FakeMCPServer.isGone(pid) })
    }
}
