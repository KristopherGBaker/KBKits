import Foundation
import KBMCPServer
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// A `FakeMCPServer` serving `catalog`, with its request log: the client suites' rig for resources and skills (SEP-2640).
struct CatalogRig {
    let folder: URL
    let catalogURL: URL
    let logURL: URL
    let client: MCPClient

    init(
        _ catalog: FakeSkillCatalog?, name: String = "alpha",
        options: MCPClientOptions = MCPClientOptions(connectTimeout: .seconds(10), requestTimeout: .seconds(10))
    ) throws {
        folder = try FakeMCPServer.temporaryFolder("catalog")
        catalogURL = folder.appendingPathComponent("catalog.json")
        logURL = folder.appendingPathComponent("requests.log")
        var arguments = ["--id", name, "--request-log", logURL.path]
        if let catalog {
            try catalog.write(to: catalogURL)
            arguments += ["--catalog", catalogURL.path]
        }
        client = MCPClient(
            name: name, identity: .test, transport: try FakeMCPServer.transport(arguments), logDirectory: folder.appendingPathComponent("logs"),
            options: options
        )
    }

    var methods: [String] { FakeMCPServer.methods(logURL) }
    var requests: [String] { FakeMCPServer.requests(logURL) }

    static func error(_ body: () async throws -> Void) async -> MCPClientError? {
        do {
            try await body()
            return nil
        } catch {
            return error as? MCPClientError
        }
    }
}

@Suite("MCP client extensions (SEP-2133)")
struct MCPClientExtensionsTests {
    @Test("initialize declares the skills extension as {} in the client capabilities")
    func declaresTheExtension() async throws {
        let rig = try CatalogRig(nil)
        try await rig.client.connect()
        await rig.client.close()
        let line = try #require(rig.requests.first { $0.hasPrefix("initialize ") })
        let params = try #require(try JSONSerialization.jsonObject(with: Data(line.dropFirst("initialize ".count).utf8)) as? [String: Any])
        let extensions = (params["capabilities"] as? [String: Any])?["extensions"] as? [String: Any]
        let skills = try #require(extensions?["io.modelcontextprotocol/skills"] as? [String: Any])
        #expect(skills.isEmpty)
    }

    @Test("MCPServerInfo reports resources, the extension and directoryRead as the server declared them, and false for each it did not")
    func readsTheDeclarations() async throws {
        var all = FakeSkillCatalog()
        all.directoryRead = true
        let full = try CatalogRig(all)
        let declared = try await full.client.connect()
        #expect(declared.declaresResources && declared.declaresSkills && declared.directoryRead)
        #expect(full.client.serverInfo == declared)
        await full.client.close()

        var noDirectory = FakeSkillCatalog()
        noDirectory.directoryRead = false
        let partial = try CatalogRig(noDirectory)
        let skillsOnly = try await partial.client.connect()
        #expect(skillsOnly.declaresSkills && !skillsOnly.directoryRead)
        await partial.client.close()

        for catalog in [FakeSkillCatalog.declaringNothing, nil] {
            let plain = try CatalogRig(catalog)
            let nothing = try await plain.client.connect()
            #expect(!nothing.declaresResources && !nothing.declaresSkills && !nothing.directoryRead)
            await plain.client.close()
        }
    }

    @Test("skills/* to a server that did not declare the extension, and directory reads without directoryRead, throw before anything is sent")
    func gatesBeforeSending() async throws {
        let rig = try CatalogRig(.declaringNothing)
        try await rig.client.connect()
        let listing = await CatalogRig.error { _ = try await rig.client.listSkills() }
        #expect(listing == .notDeclared(server: "alpha", method: "skills/list", needs: MCPClient.skillsExtension))
        let get = await CatalogRig.error { _ = try await rig.client.getSkill("skill://a/SKILL.md") }
        #expect(get == .notDeclared(server: "alpha", method: "skills/get", needs: MCPClient.skillsExtension))
        let directory = await CatalogRig.error { _ = try await rig.client.readDirectory("skill://a") }
        if case .notDeclared(server: "alpha", method: "resources/directory/read", _)? = directory {} else {
            Issue.record("got \(String(describing: directory))")
        }
        // A request after the refusals proves the server read everything sent before it.
        _ = try await rig.client.listTools()
        await rig.client.close()
        #expect(rig.methods == ["initialize", "notifications/initialized", "tools/list"], "nothing else reached the server: \(rig.methods)")

        // Declaring the extension without directoryRead still gates the directory read.
        var skills = FakeSkillCatalog()
        skills.directoryRead = false
        let declared = try CatalogRig(skills)
        try await declared.client.connect()
        _ = try await declared.client.listSkills()
        #expect(await CatalogRig.error { _ = try await declared.client.readDirectory("skill://a") } != nil)
        await declared.client.close()
        #expect(!declared.methods.contains("resources/directory/read"))
        #expect(declared.methods.contains("skills/list"))
    }
}
