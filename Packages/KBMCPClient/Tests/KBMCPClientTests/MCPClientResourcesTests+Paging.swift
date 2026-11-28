import Foundation
import KBMCPServer
import MCPTestSupport
import Testing
@testable import KBMCPClient

/// Listings follow every cursor: a long, honest listing comes back whole, and a server that pages on forever is refused with
/// an error naming it, never answered with the part it sent.
extension MCPClientResourcesTests {
    static let longListing = 201

    private func longCatalog() -> FakeSkillCatalog {
        var catalog = FakeSkillCatalog()
        catalog.pageSize = 1
        catalog.directoryRead = true
        for index in 1...Self.longListing {
            catalog.addText("repo://many/r\(index).md", "r\(index)")
            catalog.skills.append([
                "uri": "skill://s\(index)/SKILL.md", "frontmatter": ["name": "s\(index)", "description": "S."], "resources": "dynamic"
            ])
        }
        catalog.directories["repo://many"] = (1...Self.longListing).map {
            ["uri": "repo://many/r\($0).md", "name": "r\($0).md", "mimeType": "text/markdown"]
        }
        return catalog
    }

    @Test("201 one-item pages of resources, of skills and of a directory's children all list in full", .timeLimit(.minutes(2)))
    func followsEveryCursor() async throws {
        let rig = try CatalogRig(longCatalog())
        try await rig.client.connect()
        let resources = try await rig.client.listResources()
        let skills = try await rig.client.listSkills()
        let children = try await rig.client.readDirectory("repo://many")
        await rig.client.close()
        let count = Self.longListing
        #expect(resources.count == count && skills.count == count && children.count == count)
        let wholeResources = resources.map(\.uri) == (1...count).map { "repo://many/r\($0).md" }
        let wholeSkills = skills.map(\.uri) == (1...count).map { "skill://s\($0)/SKILL.md" }
        let wholeChildren = children.map(\.uri) == (1...count).map { "repo://many/r\($0).md" }
        #expect(wholeResources && wholeSkills && wholeChildren, "every item, in order, the last page's too")
        #expect(resources.last?.uri == "repo://many/r\(count).md")
        #expect(skills.last?.uri == "skill://s\(count)/SKILL.md")
        #expect(children.last?.uri == "repo://many/r\(count).md")
        #expect(rig.methods.filter { $0 == "resources/list" }.count == count)
        #expect(rig.methods.filter { $0 == "skills/list" }.count == count)
        #expect(rig.methods.filter { $0 == "resources/directory/read" }.count == count)
    }

    @Test("a server that sends the same cursor again is refused, naming it, on every listing (tools/list too)")
    func refusesARepeatedCursor() async throws {
        var catalog = FakeSkillCatalog()
        catalog.directoryRead = true
        catalog.hostileCursor = "repeat"
        catalog.addText("repo://docs/a.md", "a")
        catalog.directories["repo://docs"] = [["uri": "repo://docs/a.md", "name": "a.md"]]
        let rig = try CatalogRig(catalog)
        try await rig.client.connect()
        let listings: [(String, () async throws -> Void)] = [
            ("resources/list", { _ = try await rig.client.listResources() }),
            ("skills/list", { _ = try await rig.client.listSkills() }),
            ("resources/directory/read", { _ = try await rig.client.readDirectory("repo://docs") }),
            ("tools/list", { _ = try await rig.client.listTools() })
        ]
        for (method, list) in listings {
            let error = await CatalogRig.error(list)
            guard case let .malformedResponse(server, detail)? = error else {
                Issue.record("\(method): got \(String(describing: error))")
                continue
            }
            #expect(server == "alpha", "\(method)")
            #expect(detail.contains(method) && detail.contains("\"again\""), "\(method): \(detail)")
            #expect(error?.errorDescription?.contains("alpha") == true)
            #expect(rig.methods.filter { $0 == method }.count == 2, "\(method): the repeat is seen on the second page")
        }
        await rig.client.close()
    }

    @Test("a server whose new cursors never end is refused at the page bound, naming it, not answered with what it sent")
    func refusesAnEndlessListing() async throws {
        var catalog = FakeSkillCatalog()
        catalog.directoryRead = true
        catalog.hostileCursor = "endless"
        catalog.pageSize = 1
        catalog.addText("repo://docs/a.md", "a")
        catalog.directories["repo://docs"] = [["uri": "repo://docs/a.md", "name": "a.md"]]
        let options = MCPClientOptions(connectTimeout: .seconds(10), requestTimeout: .seconds(10), maxPages: 5)
        let rig = try CatalogRig(catalog, options: options)
        try await rig.client.connect()
        let listings: [(String, () async throws -> Void)] = [
            ("resources/list", { _ = try await rig.client.listResources() }),
            ("skills/list", { _ = try await rig.client.listSkills() }),
            ("resources/directory/read", { _ = try await rig.client.readDirectory("repo://docs") }),
            ("tools/list", { _ = try await rig.client.listTools() })
        ]
        for (method, list) in listings {
            let error = await CatalogRig.error(list)
            guard case let .malformedResponse(server, detail)? = error else {
                Issue.record("\(method): got \(String(describing: error))")
                continue
            }
            #expect(server == "alpha" && detail.contains(method) && detail.contains("5 pages"), "\(method): \(detail)")
            #expect(rig.methods.filter { $0 == method }.count == 5, "\(method): stops at the bound")
        }
        await rig.client.close()
        #expect(MCPClientOptions().maxPages >= 10000, "the default bound is far above any real listing")
    }
}
