import Darwin
import Foundation
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// The real redirect listener, over real sockets on 127.0.0.1 (the one OAuth suite that listens): one callback, then closed;
/// another path 404 and still waiting; timeout and cancel close it; an exact port bound exactly or refused.
@Suite("Loopback redirect listener", .serialized)
struct LoopbackRedirectListenerTests {
    private func get(_ url: String) async throws -> (Int, String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(from: try #require(URL(string: url)))
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    /// Whether a TCP connection to 127.0.0.1:`port` is accepted now.
    private func accepts(_ port: UInt16) -> Bool {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    /// Whether the port stops accepting within a few seconds (the socket closes on the listener's queue).
    private func closes(_ port: UInt16) async throws -> Bool {
        for _ in 0..<100 {
            if !accepts(port) { return true }
            try await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    /// A socket of the test's own holding 127.0.0.1:`port` (any free one for 0); its port.
    private func hold(_ port: UInt16 = 0) throws -> (socket: Int32, port: UInt16) {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(bound == 0 && Darwin.listen(socket, 1) == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        return (socket, UInt16(bigEndian: address.sin_port))
    }

    @Test("it listens on 127.0.0.1 only, answers another path 404 and keeps waiting, delivers the callback with a page, then refuses connections")
    func oneCallback() async throws {
        let listener = try LoopbackRedirectListener(policy: .any, displayName: MCPClientIdentity.test.displayName)
        #expect(listener.redirectURI == "http://127.0.0.1:\(listener.port)/oauth/callback")
        let (status404, _) = try await get("http://127.0.0.1:\(listener.port)/other")
        #expect(status404 == 404)
        #expect(accepts(listener.port))
        async let waited = listener.callback(timeout: .seconds(30))
        let (status, page) = try await get("http://127.0.0.1:\(listener.port)/oauth/callback?code=c&state=s&iss=https%3A%2F%2Fauth.example")
        #expect(status == 200)
        #expect(page.contains("You can close this window"))
        let callback = try await waited
        #expect(callback.code == "c")
        #expect(callback.state == "s")
        #expect(callback.iss == "https://auth.example")
        #expect(try await closes(listener.port))
    }

    @Test("it is bound to the loopback address, not every interface")
    func loopbackOnly() throws {
        let listener = try LoopbackRedirectListener(policy: .any, displayName: MCPClientIdentity.test.displayName)
        defer { listener.cancel() }
        // The same port on every interface is still free: only 127.0.0.1's is taken.
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = listener.port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let again = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(again != 0, "127.0.0.1:\(listener.port) is held by the listener")
        #expect(listener.boundAddress == "127.0.0.1")
        #expect(listener.redirectURI.hasPrefix("http://127.0.0.1:"))
        for policy in [MCPRedirectPortPolicy.preferred(listener.port), .exact("http://127.0.0.1:\(listener.port &+ 1)/cb")] {
            guard let other = try? LoopbackRedirectListener(policy: policy, displayName: MCPClientIdentity.test.displayName) else { continue }
            #expect(other.boundAddress == "127.0.0.1")
            other.cancel()
        }
    }

    @Test("a timeout and a cancel both close it")
    func timeoutAndCancel() async throws {
        let timing = try LoopbackRedirectListener(policy: .any, displayName: MCPClientIdentity.test.displayName)
        await #expect(throws: MCPRedirectError.timedOut) { try await timing.callback(timeout: .milliseconds(100)) }
        #expect(try await closes(timing.port))
        let cancelled = try LoopbackRedirectListener(policy: .any, displayName: MCPClientIdentity.test.displayName)
        let waited = Task { try await cancelled.callback(timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        await #expect(throws: MCPRedirectError.cancelled) { try await waited.value }
        #expect(try await closes(cancelled.port))
    }

    @Test("an exact redirect binds its port when free, and with the port held throws portInUse binding no other")
    func exactPort() async throws {
        let (probe, free) = try hold()
        Darwin.close(probe)
        let uri = "http://127.0.0.1:\(free)/oauth/callback"
        let exact = try LoopbackRedirectListener(policy: .exact(uri), displayName: MCPClientIdentity.test.displayName)
        #expect(exact.port == free)
        #expect(exact.redirectURI == uri)
        exact.cancel()
        #expect(try await closes(free))

        let (held, port) = try hold()
        defer { Darwin.close(held) }
        #expect(throws: MCPRedirectError.portInUse(port)) {
            try LoopbackRedirectListener(policy: .exact("http://127.0.0.1:\(port)/oauth/callback"), displayName: MCPClientIdentity.test.displayName)
        }
        let preferred = try LoopbackRedirectListener(policy: .preferred(port), displayName: MCPClientIdentity.test.displayName)
        defer { preferred.cancel() }
        #expect(preferred.port != port, "a preferred port falls back; an exact one never does")
    }

    @Test("Sign Out while dynamic registration is still answering closes the listener at once: its port is refused")
    func listenerOwnedBeforeRegistration() async throws {
        let fixture = FakeOAuthFixture()
        let harness = try OAuthHarness(fixture, receiver: LoopbackRedirectReceiver())
        _ = await OAuthHarness.error { try await harness.connect() }
        let endpoint = fixture.authServer.registrationEndpoint
        fixture.world.hold(endpoint)
        let signingIn = Task { await OAuthHarness.error { try await harness.auth.signIn() } }
        while fixture.registrationRequests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let body = try #require(FakeOAuthWorld.json(fixture.registrationRequests[0].body))
        let redirect = try #require((body["redirect_uris"] as? [String])?.first)
        let port = try #require(URLComponents(string: redirect)?.port.flatMap { UInt16(exactly: $0) })
        #expect(accepts(port), "the listener is up while registering")
        await harness.auth.signOut()
        // Before the registration answers: Sign Out alone must have closed it.
        #expect(try await closes(port), "port \(port) still accepts connections after Sign Out")
        fixture.world.release(endpoint)
        _ = await signingIn.value
        #expect(fixture.openedURLs.isEmpty)
    }

    @Test("end to end: the opener GETs the real listener and the server connects")
    func endToEnd() async throws {
        let fixture = FakeOAuthFixture()
        fixture.deliverOverHTTP = { url in
            let session = URLSession(configuration: .ephemeral)
            _ = try? await session.data(from: url)
            session.invalidateAndCancel()
        }
        let logs = try FakeMCPServer.temporaryFolder("oauth-listener")
        let store = InMemoryMCPTokenStore()
        let auth = MCPAuthorization(
            server: "docs", url: fixture.mcp.options.url, identity: .test, http: fixture.world, store: store, opener: fixture.opener,
            receiver: LoopbackRedirectReceiver(), logDirectory: logs
        )
        func client() -> MCPClient {
            MCPClient(
                name: "docs", identity: .test, transport: .http(url: fixture.mcp.options.url, headers: [:]), logDirectory: logs,
                http: fixture.world, auth: auth
            )
        }
        #expect(await OAuthHarness.error { try await client().connect() } == .authorizationRequired(server: "docs"))
        try await auth.signIn()
        let connected = client()
        try await connected.connect()
        #expect(try await connected.listTools().map(\.name) == ["search"])
        let redirect = FakeOAuthWorld.query(try #require(fixture.openedURLs.first))["redirect_uri"] ?? ""
        #expect(redirect.hasPrefix("http://127.0.0.1:"))
    }
}
