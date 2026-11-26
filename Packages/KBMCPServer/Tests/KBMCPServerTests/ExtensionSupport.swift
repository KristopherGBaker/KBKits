import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import KBMCPServer

// MARK: - Fixtures

/// The two-file `git-workflow` skill. The digests and sizes are literals, computed outside the
/// code under test (`shasum -a 256` and `wc -c` over the same bytes).
enum GitWorkflow {
    static let skillMD = "---\n"
        + "name: git-workflow\n"
        + "description: Follow the team Git conventions for branches and commits.\n"
        + "license: Apache-2.0\n"
        + "count: 3\n"
        + "x-future: true\n"
        + "metadata:\n"
        + "  version: \"2.1.0\"\n"
        + "  tags: [a, b]\n"
        + "  depth:\n"
        + "    n: 3\n"
        + "---\n"
        + "# Git workflow\n"
        + "\n"
        + "Read references/GUIDE.md before branching.\n"
    static let guide = "# Guide\n\nBranch from main, rebase often, squash on merge.\n"
    static let skillMDDigest = "sha256:af8609f28e9dde6bba2e8ff18c9b673a0b7c34d105357726f61c77308717991e"
    static let guideDigest = "sha256:d1f87e6eb5e0e208dfdea16f565ea5106aae99190fd9324f62b02062c11eb7a9"
    static let skillMDSize = 263
    static let guideSize = 58
    static let uri = "skill://git-workflow/SKILL.md"
    static let guideURI = "skill://git-workflow/references/GUIDE.md"

    static let frontmatter: MCPValue = [
        "name": "git-workflow",
        "description": "Follow the team Git conventions for branches and commits.",
        "license": "Apache-2.0",
        "count": 3,
        "x-future": true,
        "metadata": ["version": "2.1.0", "tags": ["a", "b"], "depth": ["n": 3]]
    ]

    static let files: [String: Data] = ["SKILL.md": Data(skillMD.utf8), "references/GUIDE.md": Data(guide.utf8)]

    static func skill(listed: Bool = true) throws -> MCPSkill {
        try MCPSkill(path: "git-workflow", frontmatter: frontmatter, files: files, listed: listed)
    }
}

/// `acme/layout` with a nested `acme/layout/grids` skill inside it.
enum Layout {
    static let skillMD = "---\nname: layout\ndescription: Lay out pages.\n---\n# Layout\n"
    static let guide = "# Layout guide\nUse the grids skill for columns.\n"
    static let gridsSkillMD = "---\nname: grids\ndescription: Column grids.\n---\n# Grids\nSee cols.md.\n"
    static let cols = "12 columns, 24pt gutters.\n"

    static func skills() throws -> [MCPSkill] {
        let layout = try MCPSkill(
            path: "acme/layout",
            frontmatter: ["name": "layout", "description": "Lay out pages."],
            files: [
                "SKILL.md": Data(skillMD.utf8),
                "references/GUIDE.md": Data(guide.utf8),
                "grids/SKILL.md": Data(gridsSkillMD.utf8),
                "grids/cols.md": Data(cols.utf8)
            ]
        )
        let grids = try MCPSkill(
            path: "acme/layout/grids",
            frontmatter: ["name": "grids", "description": "Column grids."],
            files: ["SKILL.md": Data(gridsSkillMD.utf8), "cols.md": Data(cols.utf8)]
        )
        return [layout, grids]
    }
}

/// A served-but-unlisted skill.
enum Hidden {
    static let skillMD = "---\nname: hidden-tool\ndescription: Only reachable by URI.\n---\nHidden body.\n"
    static let uri = "skill://hidden-tool/SKILL.md"

    static func skill() throws -> MCPSkill {
        try MCPSkill(
            path: "hidden-tool",
            frontmatter: ["name": "hidden-tool", "description": "Only reachable by URI."],
            files: ["SKILL.md": Data(skillMD.utf8)],
            listed: false
        )
    }
}

/// A real 4x4 RGBA PNG made with ImageIO; it starts with the 0x89 'P' 'N' 'G' signature.
func pngFixture() throws -> Data {
    let width = 4, height = 4
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for index in 0..<(width * height) {
        pixels[index * 4] = UInt8((index * 37) % 256)
        pixels[index * 4 + 1] = UInt8((index * 91 + 128) % 256)
        pixels[index * 4 + 2] = UInt8((index * 53 + 200) % 256)
        pixels[index * 4 + 3] = 255
    }
    let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
    let image = try #require(CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    ))
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return output as Data
}

// MARK: - Handlers

/// The full-init handler for fixtures that form a valid tree. An init error is recorded as a test
/// issue (and a tools-only handler returned) rather than thrown, so call sites stay `try`-free;
/// tests of the init's errors call `MCPRequestHandler(...)` directly.
func makeExtendedHandler(
    nonce: String,
    tools: [MCPTool]? = nil,
    resources: MCPResourceProvider? = nil,
    skills: [MCPSkill]? = nil,
    directoryRead: Bool = false,
    pageSize: Int = MCPRequestHandler.defaultPageSize,
    sourceLocation: SourceLocation = #_sourceLocation
) -> MCPRequestHandler {
    do {
        return try MCPRequestHandler(
            serverName: "srv-\(nonce)",
            serverVersion: "v-\(nonce)",
            instructions: "ins-\(nonce)",
            tools: tools ?? [echoTool(nonce: nonce)],
            resources: resources,
            skills: skills,
            skillsDirectoryRead: directoryRead,
            pageSize: pageSize
        )
    } catch {
        Issue.record(error, "handler init failed", sourceLocation: sourceLocation)
        return makeHandler(nonce: nonce, tools: tools)
    }
}

/// A provider of `count` resources `mem://<nonce>/r<i>`: even ones text, odd ones binary.
func memoryProvider(nonce: String, count: Int) -> MCPResourceProvider {
    MCPResourceProvider((0..<count).map { index in
        let uri = "mem://\(nonce)/r\(index)"
        if index.isMultiple(of: 2) {
            return (MCPResource(uri: uri, name: "r\(index)", mimeType: "text/plain"), .text("text-\(index)-\(nonce)"))
        }
        return (MCPResource(uri: uri, name: "r\(index)", mimeType: "application/octet-stream"), .blob(blobBytes(index)))
    })
}

/// Distinct bytes per index that are not valid UTF-8.
func blobBytes(_ index: Int) -> Data {
    Data([0xFF, 0xFE, 0x00, 0x80, UInt8(index), 0xC3])
}

// MARK: - Calls

typealias Send = @Sendable (String) async throws -> MCPValue

func direct(_ handler: MCPRequestHandler) -> Send {
    { body in try await rpc(handler, body) }
}

func overHTTP(port: UInt16, token: String) -> Send {
    { body in
        let reply = try await post(port: port, token: token, body: body)
        #expect(reply.status == 200)
        return try JSONDecoder().decode(MCPValue.self, from: reply.data)
    }
}

/// Follows `nextCursor` from a request without one and returns every page's `result`.
func allPages(_ method: String, params: [String: MCPValue] = [:], send: Send) async throws -> [MCPValue] {
    var pages: [MCPValue] = []
    var cursor: String?
    repeat {
        var current = params
        if let cursor { current["cursor"] = .string(cursor) }
        let reply = try await send(try request(method, .object(current), id: pages.count + 1))
        let result = try #require(reply["result"], "no result: \(reply)")
        pages.append(result)
        cursor = result["nextCursor"]?.stringValue
        if pages.count > 100 {
            Issue.record("pagination did not end")
            break
        }
    } while cursor != nil
    return pages
}

/// The URIs of every page's `key` array, in order.
func uris(_ pages: [MCPValue], key: String) -> [String] {
    pages.flatMap { $0[key]?.arrayValue ?? [] }.compactMap { $0["uri"]?.stringValue }
}

/// Starts a real loopback server for `handler` on an ephemeral port.
func runningServer(_ handler: MCPRequestHandler, token: String) async throws -> (MCPHTTPServer, UInt16) {
    let server = MCPHTTPServer(handler: handler, token: token)
    let state = await server.start(port: 0)
    guard case .running(let port) = state else {
        server.stop()
        throw MCPToolError("server did not start: \(state)")
    }
    return (server, port)
}

/// An object's keys; empty for anything else.
func keySet(_ value: MCPValue?) -> Set<String> {
    Set((value?.objectValue ?? [:]).keys)
}

/// Re-encodes a value with sorted keys, so two documents compare as text.
func sortedJSON(_ value: MCPValue) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try utf8(try encoder.encode(value))
}
