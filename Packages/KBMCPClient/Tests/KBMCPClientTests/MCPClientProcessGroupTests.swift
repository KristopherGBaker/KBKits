import Foundation
import MCPTestSupport
import KBMCPClient
import Testing

/// A stdio server's process group ends with it: what the server started (a child and a grandchild of `FakeServerGroup`'s
/// script, which keep its pipes open and never read stdin) is gone after `close()`, after `terminateNow()`, and after the server
/// exits by itself. Every bound is one deadline from the action that starts the ending: the grace that applies (`close` 1.5 s,
/// `terminateNow` 0.5 s, a server's own exit 1.5 s) plus 0.5 s for scheduling, reaping and launchd collecting the orphans.
@Suite("MCP client over stdio: the server's process group")
struct MCPClientProcessGroupTests {
    private let logs: URL

    init() throws {
        logs = try FakeMCPServer.temporaryFolder("mcp-group-logs")
    }

    private func client(_ name: String, _ group: FakeServerGroup, connectTimeout: Duration = .seconds(10)) throws -> MCPClient {
        MCPClient(
            name: name, identity: .test, transport: try group.transport(), logDirectory: logs,
            options: MCPClientOptions(connectTimeout: connectTimeout, requestTimeout: .seconds(10))
        )
    }

    /// Start connecting, wait for the script's child and grandchild, check they are in the leader's group (recorded, not fatal,
    /// so the cleanup expectations still run), then let the leader become the server. Returns when `release` was created.
    private func launch(
        _ client: MCPClient, _ group: FakeServerGroup, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> (members: FakeServerGroup.Members, released: Date, connecting: Task<MCPServerInfo, any Error>) {
        let connecting = Task { try await client.connect() }
        let members = try await group.started()
        #expect(members.isGrouped, "precondition: \(members) in one group", sourceLocation: sourceLocation)
        group.release()
        return (members, Date(), connecting)
    }

    private func connected(
        _ client: MCPClient, _ group: FakeServerGroup, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> FakeServerGroup.Members {
        let launched = try await launch(client, group, sourceLocation: sourceLocation)
        _ = try await launched.connecting.value
        #expect(client.processID == launched.members.leader, sourceLocation: sourceLocation)
        return launched.members
    }

    /// Wait until `deadline` at most, then expect each of the processes gone.
    private func expectGone(
        _ members: FakeServerGroup.Members, by deadline: Date, leader: Bool = true, _ comment: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        _ = await FakeMCPServer.gone(leader ? members.all : [members.child, members.grandchild], by: deadline)
        if leader { #expect(FakeMCPServer.isGone(members.leader), "\(comment): the leader", sourceLocation: sourceLocation) }
        #expect(FakeMCPServer.isGone(members.child), "\(comment): the child", sourceLocation: sourceLocation)
        #expect(FakeMCPServer.isGone(members.grandchild), "\(comment): the grandchild", sourceLocation: sourceLocation)
    }

    private func since(_ start: Date) -> Double { Date().timeIntervalSince(start) }

    @Test("a stdio server leads a process group of its own, not the app's")
    func leadsItsOwnGroup() async throws {
        let client = MCPClient(name: "leader", identity: .test, transport: try FakeMCPServer.transport(["--id", "leader"]), logDirectory: logs)
        try await client.connect()
        let pid = try #require(client.processID)
        #expect(getpgid(pid) == pid)
        #expect(getpgid(pid) != getpgrp())
        await client.close()
    }

    @Test("close() ends the server, its child and its grandchild within its grace")
    func closeEndsTheGroup() async throws {
        let group = try FakeServerGroup(.plain, flags: ["--id", "closing"])
        defer { group.cleanUp() }
        let client = try client("closing", group)
        let members = try await connected(client, group)
        let start = Date()
        await client.close()
        #expect(since(start) <= 2.0, "close took \(since(start)) s")
        await expectGone(members, by: start.addingTimeInterval(2.0), "after close()")
    }

    @Test("terminateNow() ends the server, its child and its grandchild within its grace")
    func terminateNowEndsTheGroup() async throws {
        let group = try FakeServerGroup(.plain, flags: ["--id", "quitting"])
        defer { group.cleanUp() }
        let client = try client("quitting", group)
        let members = try await connected(client, group)
        let start = Date()
        client.terminateNow()
        #expect(since(start) <= 1.0, "terminateNow took \(since(start)) s")
        await expectGone(members, by: start.addingTimeInterval(1.0), "after terminateNow()")
    }

    @Test("close() SIGKILLs a group whose members ignore SIGTERM")
    func closeKillsAStubbornGroup() async throws {
        let group = try FakeServerGroup(.resist, flags: ["--id", "stubborn", "--ignore-term"])
        defer { group.cleanUp() }
        let client = try client("stubborn", group)
        let members = try await connected(client, group)
        let start = Date()
        await client.close()
        #expect(since(start) <= 2.0, "close took \(since(start)) s")
        await expectGone(members, by: start.addingTimeInterval(2.0), "after close() of a group that ignores SIGTERM")
    }

    @Test("terminateNow() SIGKILLs a group whose members ignore SIGTERM")
    func terminateNowKillsAStubbornGroup() async throws {
        let group = try FakeServerGroup(.resist, flags: ["--id", "stubborn-quit"])
        defer { group.cleanUp() }
        let client = try client("stubborn-quit", group)
        let members = try await connected(client, group)
        let start = Date()
        client.terminateNow()
        #expect(since(start) <= 1.0, "terminateNow took \(since(start)) s")
        await expectGone(members, by: start.addingTimeInterval(1.0), "after terminateNow() of a group that ignores SIGTERM")
    }

    @Test("a server that crashes mid-call is reported as exited at once, though its child holds stdout, and its group goes too")
    func crashTakesTheGroup() async throws {
        let marker = "group-crash-marker-\(UUID().uuidString.prefix(8))"
        let group = try FakeServerGroup(.resist, flags: ["--id", "fragile", "--stderr", marker, "--crash-call"])
        defer { group.cleanUp() }
        let client = try client("fragile", group)
        let members = try await connected(client, group)
        let start = Date()
        do {
            _ = try await client.callTool("echo")
            Issue.record("a crashed server answered")
        } catch let error as MCPClientError {
            #expect(since(start) <= 1.0, "the exit took \(since(start)) s to be reported")
            guard case let .exited(server, status, detail) = error else {
                Issue.record("expected exited, got \(error)")
                return
            }
            #expect(server == "fragile")
            #expect(status == 3)
            #expect(detail.contains(marker), "the log's tail: \(detail)")
        }
        await expectGone(members, by: start.addingTimeInterval(2.0), leader: false, "after the server crashed")
        let later = Date()
        await #expect(throws: MCPClientError.self) { try await client.callTool("echo") }
        #expect(since(later) < 1)
    }

    @Test("a server that exits at startup fails the connect as exited, and its group goes too")
    func exitAtStartupTakesTheGroup() async throws {
        let group = try FakeServerGroup(.plain, flags: ["--id", "brief", "--exit-now"])
        defer { group.cleanUp() }
        let client = try client("brief", group)
        let launched = try await launch(client, group)
        do {
            _ = try await launched.connecting.value
            Issue.record("a program that exited connected")
        } catch let error as MCPClientError {
            #expect(since(launched.released) <= 1.0, "the exit took \(since(launched.released)) s to be reported")
            guard case let .exited(server, status, _) = error else {
                Issue.record("expected exited, got \(error)")
                return
            }
            #expect(server == "brief")
            #expect(status == 5 || status == nil)
        }
        await expectGone(launched.members, by: launched.released.addingTimeInterval(2.0), leader: false, "after the server exited")
    }

    @Test("a server with no children that ends on SIGTERM is not waited for: close() and terminateNow() return within their grace")
    func fastExitIsNotWaitedOut() async throws {
        let closing = MCPClient(name: "quick", identity: .test, transport: try FakeMCPServer.transport(["--id", "quick"]), logDirectory: logs)
        try await closing.connect()
        let closingPID = try #require(closing.processID)
        var start = Date()
        await closing.close()
        #expect(since(start) < 1.5, "close took \(since(start)) s")
        #expect(FakeMCPServer.isGone(closingPID), "the server is reaped when close() returns")

        let quitting = MCPClient(name: "quicker", identity: .test, transport: try FakeMCPServer.transport(["--id", "quicker"]), logDirectory: logs)
        try await quitting.connect()
        let quittingPID = try #require(quitting.processID)
        start = Date()
        quitting.terminateNow()
        #expect(since(start) < 0.5, "terminateNow took \(since(start)) s")
        #expect(FakeMCPServer.isGone(quittingPID), "the server is reaped when terminateNow() returns")
    }

    @Test("terminateNow() during the grace after a crash cuts it short instead of adding to it")
    func terminateNowCutsTheExitGraceShort() async throws {
        let group = try FakeServerGroup(.resist, flags: ["--id", "cut", "--crash-call"])
        defer { group.cleanUp() }
        let client = try client("cut", group)
        let members = try await connected(client, group)
        await #expect(throws: MCPClientError.self) { try await client.callTool("echo") }
        let start = Date()
        client.terminateNow()
        #expect(since(start) <= 1.0, "terminateNow took \(since(start)) s")
        await expectGone(members, by: start.addingTimeInterval(1.0), "after terminateNow() in the exit's grace")
    }

    @Test(
        "a server that never answers initialize times the connect out, and its whole group is gone (one that ignores SIGTERM too)",
        arguments: [FakeServerGroup.Mode.plain, .resist]
    )
    func failedInitializeTakesTheGroup(_ mode: FakeServerGroup.Mode) async throws {
        let group = try FakeServerGroup(mode, flags: ["--id", "quiet", "--hang-init"])
        defer { group.cleanUp() }
        let client = try client("quiet", group, connectTimeout: .seconds(1))
        let launched = try await launch(client, group)
        let deadline = launched.released.addingTimeInterval(3.0)
        await #expect(throws: MCPClientError.timedOut(server: "quiet", method: "initialize", seconds: 1)) {
            try await launched.connecting.value
        }
        #expect(Date() <= deadline, "the connect failed \(since(launched.released)) s after the release")
        await expectGone(launched.members, by: deadline, "after the failed connect")
    }

    @Test("a server that exits while idle takes its SIGTERM-resistant group with it, and a later call reports the exit")
    func idleExitTakesTheGroup() async throws {
        let group = try FakeServerGroup(.resist, flags: ["--id", "leaving", "--exit-after", "0.5"])
        defer { group.cleanUp() }
        let client = try client("leaving", group)
        let members = try await connected(client, group)
        let connectedAt = Date()
        await expectGone(members, by: connectedAt.addingTimeInterval(2.5), "after the server exited by itself")
        let later = Date()
        await #expect(throws: MCPClientError.exited(server: "leaving", status: 0, detail: "")) {
            do {
                _ = try await client.callTool("echo")
            } catch let MCPClientError.exited(server, status, _) {
                // The log's tail is not what this checks.
                throw MCPClientError.exited(server: server, status: status, detail: "")
            }
        }
        #expect(since(later) < 1)
    }
}
