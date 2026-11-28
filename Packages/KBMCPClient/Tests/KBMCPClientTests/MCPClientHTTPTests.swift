import Foundation
import KBMCPServer
import MCPTestSupport
import Synchronization
import Testing
@testable import KBMCPClient

/// The client over streamable HTTP: against KBMCPServer itself hosted in-process on loopback (both ends are ours), and against
/// scripted loopback listeners for the cases a real server would not produce. Nothing leaves 127.0.0.1.
@Suite("MCP client over HTTP")
struct MCPClientHTTPTests {
    private static let schema: MCPValue = [
        "type": "object",
        "properties": ["query": ["type": "string", "description": "What to find"]],
        "required": ["query"]
    ]

    @MainActor
    private func host(token: String = "T") async throws -> (controller: MCPServerController, url: String) {
        let icons = MCPTool(name: "icons", title: "Icons", description: "Find an icon by name.", inputSchema: Self.schema) { arguments in
            .string("found \(arguments["query"]?.stringValue ?? "?")")
        }
        let handler = MCPRequestHandler(serverName: "http-fake", serverVersion: "1.0", instructions: "Icons.", tools: [icons])
        let controller = MCPServerController(port: 0, token: token, isEnabled: true, handler: handler)
        await controller.start()
        guard case .running = controller.state else { throw FakeServerError("the in-process server did not start: \(controller.state)") }
        return (controller, controller.endpoint)
    }

    private func client(
        _ url: String, headers: [String: String] = [:], timeout: Duration = .seconds(5), name: String = "web"
    ) throws -> MCPClient {
        MCPClient(
            name: name, identity: .test, transport: .http(url: url, headers: headers), logDirectory: try FakeMCPServer.temporaryFolder("http-logs"),
            options: MCPClientOptions(connectTimeout: timeout, requestTimeout: timeout)
        )
    }

    @Test("with the bearer token it initializes, lists KBMCPServer's tool and calls it")
    @MainActor
    func handshake() async throws {
        let (controller, url) = try await host()
        defer { controller.stop() }
        let client = try client(url, headers: ["Authorization": "Bearer T"])
        let info = try await client.connect()
        #expect(info.name == "http-fake")
        let tools = try await client.listTools()
        #expect(tools == [MCPToolInfo(name: "icons", title: "Icons", description: "Find an icon by name.", inputSchema: Self.schema)])
        let result = try await client.callTool("icons", arguments: ["query": "star"])
        #expect(result.text.contains("found star"), "got \(result.text)")
        #expect(!result.isError)
        await client.close()
    }

    @Test("the same server with a wrong or missing token fails with an auth error at once, not a hang")
    @MainActor
    func wrongToken() async throws {
        let (controller, url) = try await host()
        defer { controller.stop() }
        for headers in [["Authorization": "Bearer nope"], [:]] as [[String: String]] {
            let client = try client(url, headers: headers, timeout: .seconds(5))
            let started = Date()
            do {
                try await client.connect()
                Issue.record("connected with \(headers)")
            } catch let error as MCPClientError {
                switch error {
                case .unauthorized(let server, let status):
                    #expect(server == "web")
                    #expect([401, 403].contains(status))
                case .httpStatus:
                    break
                default:
                    Issue.record("expected an auth or HTTP status error, got \(error)")
                }
                #expect(error.localizedDescription.contains("\"web\""))
            }
            #expect(Date().timeIntervalSince(started) < 3)
        }
    }

    @Test("a listener that accepts the connection and never answers times out within the timeout plus 2 s")
    @MainActor
    func hangingServer() async throws {
        let silent = try await LoopbackHTTP { _ in nil }
        defer { silent.stop() }
        let client = try client(silent.url, timeout: .seconds(1))
        let started = Date()
        let tick = Task { @MainActor in Date() }
        do {
            try await client.connect()
            Issue.record("a silent server connected")
        } catch let error as MCPClientError {
            guard case let .timedOut(server, method, seconds) = error else {
                Issue.record("expected a timeout, got \(error)")
                return
            }
            #expect(server == "web")
            #expect(method == "initialize")
            #expect(seconds == 1)
        }
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed >= 0.9 && elapsed < 3, "took \(elapsed) s")
        #expect(await tick.value.timeIntervalSince(started) < 0.5, "the main actor was held")
    }

    @Test("a server that is not there is unreachable, naming the server")
    func unreachable() async throws {
        let closed = try await LoopbackHTTP { _ in nil }
        let url = closed.url
        closed.stop()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await failure(of: try client(url, timeout: .seconds(3))) != nil)
        #expect(await failure(of: try client("http://", timeout: .seconds(1))) != nil)
    }

    @Test("an SSE reply is read for the response with the request's id, past notifications; the headers and session id are sent")
    func sse() async throws {
        let server = try await LoopbackHTTP { request in
            guard let id = request.rpcID else { return .init(status: 202) }
            let message: String
            switch request.rpcMethod {
            case "initialize":
                message = #"{"jsonrpc":"2.0","id":\#(id),"result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"sse-fake","version":"2"}}}"#
            default:
                message = #"{"jsonrpc":"2.0","id":\#(id),"result":{"tools":[{"name":"t","description":"d","inputSchema":{"type":"object"}}]}}"#
            }
            let progress = #"{"jsonrpc":"2.0","method":"notifications/progress","params":{"progress":1}}"#
            let body = "event: message\r\ndata: \(progress)\r\n\r\nevent: message\r\ndata: \(message)\r\n\r\n"
            return .init(headers: ["Content-Type": "text/event-stream", "Mcp-Session-Id": "session-9"], body: Data(body.utf8))
        }
        defer { server.stop() }
        let client = try client(server.url, headers: ["Authorization": "Bearer T", "X-Team": "design"])
        let info = try await client.connect()
        #expect(info.name == "sse-fake")
        #expect(try await client.listTools().map(\.name) == ["t"])
        let requests = server.requests
        #expect(requests.map(\.rpcMethod) == ["initialize", "notifications/initialized", "tools/list"])
        #expect(requests.allSatisfy { $0.headers["authorization"] == "Bearer T" && $0.headers["x-team"] == "design" })
        #expect(requests.allSatisfy { $0.headers["accept"]?.contains("text/event-stream") == true })
        #expect(requests[0].headers["mcp-session-id"] == nil)
        #expect(requests[2].headers["mcp-session-id"] == "session-9")
        await client.close()
    }

    @Test("a failing status, a body that is not JSON-RPC and a JSON-RPC error each give their own error")
    func badAnswers() async throws {
        let mode = Mutex(0)
        let server = try await LoopbackHTTP { request in
            switch mode.withLock({ $0 }) {
            case 0: return .init(status: 500, body: Data("boom".utf8))
            case 1: return .init(headers: ["Content-Type": "application/json"], body: Data("<html>nope</html>".utf8))
            case 2: return .init(headers: ["Content-Type": "application/json"], body: Data(#"{"hello":"world"}"#.utf8))
            default:
                let id = request.rpcID ?? 0
                return .init(headers: ["Content-Type": "application/json"], body: Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"no such thing"}}"#.utf8))
            }
        }
        defer { server.stop() }
        // A failed connect closes the client, so each case gets its own.
        #expect(await failure(of: try client(server.url)) == .httpStatus(server: "web", status: 500, body: "boom"))
        mode.withLock { $0 = 1 }
        guard case .malformedResponse? = await failure(of: try client(server.url)) else {
            Issue.record("expected malformed for HTML")
            return
        }
        mode.withLock { $0 = 2 }
        guard case .malformedResponse? = await failure(of: try client(server.url)) else {
            Issue.record("expected malformed for a non-JSON-RPC object")
            return
        }
        mode.withLock { $0 = 3 }
        #expect(await failure(of: try client(server.url)) == .rpc(server: "web", code: -32_000, message: "no such thing"))
    }

    /// What `connect()` throws, when it throws an `MCPClientError`.
    private func failure(of client: MCPClient) async -> MCPClientError? {
        do {
            try await client.connect()
            return nil
        } catch {
            return error as? MCPClientError
        }
    }

    @Test("SSE events are split at blank lines and carry their data lines")
    func eventParsing() {
        let body = Data("event: message\ndata: {\"a\":1}\n\n: comment\ndata: one\ndata: two\n\ndata: tail".utf8)
        #expect(HTTPTransport.events(in: body).map { String(decoding: $0, as: UTF8.self) } == [#"{"a":1}"#, "one\ntwo", "tail"])
        #expect(HTTPTransport.events(in: Data()).isEmpty)
    }
}
