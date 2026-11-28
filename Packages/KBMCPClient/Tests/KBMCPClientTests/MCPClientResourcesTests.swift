import Foundation
import KBMCPServer
import MCPTestSupport
import Testing
@testable import KBMCPClient

@Suite("MCP client resources")
struct MCPClientResourcesTests {
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0xFF])

    private func catalog() -> FakeSkillCatalog {
        var catalog = FakeSkillCatalog()
        catalog.pageSize = 2
        catalog.directoryRead = true
        catalog.addText("repo://docs/a.md", "alpha text é ✓")
        catalog.addText("repo://docs/b.md", "beta text")
        catalog.addBlob("repo://docs/logo.png", Self.png, mimeType: "image/png")
        catalog.addBlob("repo://docs/data.bin", Data([1, 2, 3]), mimeType: "application/octet-stream")
        catalog.files.append(["uri": "repo://docs/bad.bin", "mimeType": "application/octet-stream", "blob": "!!! not base64 ***"])
        catalog.directories["repo://docs"] = (1...5).map { ["uri": "repo://docs/f\($0).md", "name": "f\($0).md", "mimeType": "text/markdown"] }
            + [["uri": "repo://docs/sub", "name": "sub", "mimeType": "inode/directory"]]
        catalog.directories["repo://docs/empty"] = []
        return catalog
    }

    @Test("resources/list follows nextCursor across pages and returns every entry")
    func listsEveryPage() async throws {
        let rig = try CatalogRig(catalog())
        try await rig.client.connect()
        let listed = try await rig.client.listResources()
        await rig.client.close()
        #expect(listed.map(\.uri) == ["repo://docs/a.md", "repo://docs/b.md", "repo://docs/logo.png", "repo://docs/data.bin", "repo://docs/bad.bin"])
        #expect(listed[2].mimeType == "image/png")
        #expect(rig.methods.filter { $0 == "resources/list" }.count == 3, "three pages of two")
    }

    @Test("resources/read returns text exactly, and a blob as its decoded bytes with its MIME type")
    func readsTextAndBlob() async throws {
        let rig = try CatalogRig(catalog())
        try await rig.client.connect()
        let text = try await rig.client.readResource("repo://docs/a.md")
        #expect(text.items == [.text(uri: "repo://docs/a.md", mimeType: "text/markdown", text: "alpha text é ✓")])
        #expect(text.byteCount == "alpha text é ✓".utf8.count)
        let blob = try await rig.client.readResource("repo://docs/logo.png")
        #expect(blob.items == [.blob(uri: "repo://docs/logo.png", mimeType: "image/png", data: Self.png)])
        await rig.client.close()
    }

    @Test("an unknown URI is notFound naming the server (-32602), and a blob that is not base64 is a malformed response with no bytes")
    func unknownAndMalformed() async throws {
        let rig = try CatalogRig(catalog())
        try await rig.client.connect()
        let unknown = await CatalogRig.error { _ = try await rig.client.readResource("repo://docs/missing.md") }
        guard case let .notFound(server, uri, _)? = unknown else {
            Issue.record("got \(String(describing: unknown))")
            return
        }
        #expect(server == "alpha" && uri == "repo://docs/missing.md")
        #expect(unknown?.errorDescription?.contains("alpha") == true)
        let malformed = await CatalogRig.error { _ = try await rig.client.readResource("repo://docs/bad.bin") }
        if case .malformedResponse(server: "alpha", _)? = malformed {} else { Issue.record("got \(String(describing: malformed))") }
        await rig.client.close()
    }

    @Test("resources/directory/read returns the direct children across pages (a directory among them), [] for an empty one, and notFound for an unknown one")
    func readsDirectories() async throws {
        let rig = try CatalogRig(catalog())
        try await rig.client.connect()
        let children = try await rig.client.readDirectory("repo://docs")
        #expect(children.count == 6)
        #expect(children.last?.isDirectory == true)
        #expect(rig.requests.filter { $0 == "resources/directory/read repo://docs" }.count == 3)
        #expect(try await rig.client.readDirectory("repo://docs/empty").isEmpty)
        let unknown = await CatalogRig.error { _ = try await rig.client.readDirectory("repo://docs/a.md") }
        if case .notFound(server: "alpha", uri: "repo://docs/a.md", _)? = unknown {} else { Issue.record("got \(String(describing: unknown))") }
        await rig.client.close()
    }
}
