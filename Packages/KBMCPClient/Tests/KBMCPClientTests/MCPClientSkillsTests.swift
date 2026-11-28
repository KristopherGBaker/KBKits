import Foundation
import KBMCPServer
import MCPTestSupport
import Testing
@testable import KBMCPClient

@Suite("MCP client skills")
struct MCPClientSkillsTests {
    private func catalog() -> FakeSkillCatalog {
        var catalog = FakeSkillCatalog()
        catalog.pageSize = 2
        catalog.addSkill(root: "skill://refunds", name: "refunds", body: "R")
        catalog.addSkill(
            root: "skill://acme/billing", name: "billing", body: "B",
            frontmatter: ["name": "billing", "description": "Bill.", "metadata": ["version": 2, "tags": ["a", "b"]], "x-extra": true]
        )
        catalog.skills.append(["uri": "skill://gen/SKILL.md", "frontmatter": ["name": "gen", "description": "Generated."], "resources": "dynamic"])
        catalog.skills.append(["uri": "skill://none/SKILL.md", "frontmatter": ["name": "none", "description": "No resources."]])
        catalog.skills.append(["uri": "skill://odd/SKILL.md", "frontmatter": ["name": "odd", "description": "Odd."], "resources": 7])
        catalog.addSkill(root: "skill://hidden", name: "hidden", body: "H", listed: false)
        return catalog
    }

    @Test("skills/list follows nextCursor, keeps frontmatter verbatim, and reads resources as files, dynamic or invalid")
    func listsSkills() async throws {
        let rig = try CatalogRig(catalog())
        try await rig.client.connect()
        let skills = try await rig.client.listSkills()
        await rig.client.close()
        #expect(skills.map(\.uri) == [
            "skill://refunds/SKILL.md", "skill://acme/billing/SKILL.md", "skill://gen/SKILL.md", "skill://none/SKILL.md", "skill://odd/SKILL.md"
        ])
        #expect(rig.methods.filter { $0 == "skills/list" }.count == 3)
        #expect(skills[1].frontmatter == [
            "name": "billing", "description": "Bill.", "metadata": ["version": 2, "tags": ["a", "b"]], "x-extra": true
        ])
        guard case let .files(files) = skills[0].resources else {
            Issue.record("got \(skills[0].resources)")
            return
        }
        #expect(files.map(\.uri) == ["skill://refunds/SKILL.md"])
        #expect(files[0].byteCount == Data("---\nname: refunds\ndescription: A test skill.\n---\nR".utf8).count)
        #expect(skills[2].resources == .dynamic)
        if case .invalid = skills[3].resources {} else { Issue.record("no resources is invalid: \(skills[3].resources)") }
        if case .invalid = skills[4].resources {} else { Issue.record("a number is invalid: \(skills[4].resources)") }
    }

    @Test("skills/get returns an unlisted skill's entry, and an unknown URI is notFound naming the server")
    func getsSkills() async throws {
        let rig = try CatalogRig(catalog())
        try await rig.client.connect()
        let hidden = try await rig.client.getSkill("skill://hidden/SKILL.md")
        #expect(hidden.name == "hidden")
        let unknown = await CatalogRig.error { _ = try await rig.client.getSkill("skill://nothing/SKILL.md") }
        if case .notFound(server: "alpha", uri: "skill://nothing/SKILL.md", _)? = unknown {} else {
            Issue.record("got \(String(describing: unknown))")
        }
        await rig.client.close()
        #expect(rig.requests.contains("skills/get skill://hidden/SKILL.md"))
    }
}
