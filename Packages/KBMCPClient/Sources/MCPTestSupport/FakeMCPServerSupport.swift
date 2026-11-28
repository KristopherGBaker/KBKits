import Foundation
import KBMCPClient

extension MCPClientIdentity {
    /// The identity the suites connect and sign in as: every field distinct, none an app's.
    public static let test = MCPClientIdentity(
        clientInfoName: "TestInfo", clientInfoVersion: "0.9", clientIDMetadataDocumentURL: "https://client.test/oauth/client-metadata.json",
        metadataDocumentClientName: "TestCIMD", registrationClientName: "TestReg", displayName: "Test Display"
    )
}

/// Finding the `FakeMCPServer` test binary and making configs that launch it. Test-only; no suite spawns anything else.
public struct FakeServerError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public enum FakeMCPServer {
    private static let buildConfiguration: String = {
        #if DEBUG
        "debug"
        #else
        "release"
        #endif
    }()

    /// The built `FakeMCPServer`: beside the `.xctest` bundle (the test targets depend on it, so it is built there), else
    /// `<repository>/.build/<configuration>/FakeMCPServer`. A missing binary throws, so a test fails and never skips.
    public static func binary() throws -> URL {
        try located.get()
    }

    /// Looked up once, so every call names the same path.
    private static let located = Result { try locate() }

    private static func locate() throws -> URL {
        var candidates = Bundle.allBundles.filter { $0.bundleURL.pathExtension == "xctest" }.map {
            $0.bundleURL.deletingLastPathComponent().appendingPathComponent("FakeMCPServer")
        }
        // This file is <repository>/Packages/KBMCPClient/Sources/MCPTestSupport/FakeMCPServerSupport.swift.
        let repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(repositoryRoot.appendingPathComponent(".build/\(buildConfiguration)/FakeMCPServer"))
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) { return found }
        let looked = candidates.map(\.path).joined(separator: ", ")
        throw FakeServerError("FakeMCPServer was not found (looked at \(looked)); build it with `swift build --product FakeMCPServer`")
    }

    /// A stdio transport that launches the fake with `arguments` (see FakeMCPServer's main.swift for the flags).
    public static func transport(_ arguments: [String] = [], env: [String: String] = [:]) throws -> MCPServerConfig.Transport {
        .stdio(command: try binary().path, args: arguments, env: env)
    }

    /// A config entry that launches the fake.
    public static func config(
        _ name: String, _ arguments: [String] = [], enabled: Bool = true, alwaysAllow: [String] = []
    ) throws -> MCPServerConfig {
        MCPServerConfig(name: name, transport: try transport(["--id", name] + arguments), enabled: enabled, alwaysAllow: alwaysAllow)
    }

    /// The lines a `--request-log` file holds: one per message received, `<method>` or `<method> <uri>` (`initialize` with
    /// its params as JSON). None when the server wrote none.
    public static func requests(_ url: URL) -> [String] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// The methods of those lines.
    public static func methods(_ url: URL) -> [String] {
        requests(url).map { String($0.split(separator: " ").first ?? "") }
    }

    /// A fresh temporary folder.
    public static func temporaryFolder(_ label: String = "mcp") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kbmcpclient-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    /// Whether process `pid` is gone: `kill(pid, 0)` reports no such process.
    public static func isGone(_ pid: Int32) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }

    /// Wait up to `seconds` for `condition`; true if it held in time.
    public static func eventually(seconds: Double = 2, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return condition()
    }
}
