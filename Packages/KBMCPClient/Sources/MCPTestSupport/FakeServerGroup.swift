import Foundation
import KBMCPClient

/// A stdio server that starts a child and a grandchild before it becomes `FakeMCPServer`: a `/bin/sh` script in a fresh
/// temporary folder of its own (one per launch). Test-only.
///
/// The script writes `leader.pid` (its own pid) and starts a child `sh -c`, which starts a grandchild `sh -c`. The grandchild
/// writes `grandchild.pid` and becomes `sleep 600`; the child waits for that file, writes `child.pid` and becomes `sleep 600`.
/// Both keep the inherited stdin, stdout and stderr open and never read stdin, and in `resist` mode both ignore SIGTERM (set
/// before their pid file is written). The script then waits for a `release` file and `exec`s `FakeMCPServer` with the flags,
/// so the leader's pid is the server's.
public struct FakeServerGroup: Sendable {
    public enum Mode: String, Sendable {
        /// The descendants end on SIGTERM.
        case plain
        /// The descendants ignore SIGTERM: only SIGKILL ends them.
        case resist
    }

    /// The three processes, once both descendants have started.
    public struct Members: Sendable, Equatable {
        public var leader: Int32
        public var child: Int32
        public var grandchild: Int32

        public var all: [Int32] { [leader, child, grandchild] }

        /// Three distinct live processes, the descendants in the leader's process group.
        public var isGrouped: Bool {
            Set(all).count == 3 && all.allSatisfy { !FakeMCPServer.isGone($0) }
                && getpgid(child) == leader && getpgid(grandchild) == leader
        }
    }

    public let folder: URL
    public let mode: Mode
    public let flags: [String]

    private static let script = #"""
    #!/bin/sh
    # FakeServerGroup: DIR BINARY MODE FLAGS... (see MCPTestSupport's FakeServerGroup.swift)
    dir=$1 binary=$2 mode=$3
    shift 3
    echo $$ > "$dir/leader.pid.part" && mv "$dir/leader.pid.part" "$dir/leader.pid"
    grandchild='[ "$2" = resist ] && trap "" TERM
    echo $$ > "$1/grandchild.pid.part" && mv "$1/grandchild.pid.part" "$1/grandchild.pid"
    exec sleep 600'
    child='[ "$2" = resist ] && trap "" TERM
    sh -c "$3" grandchild "$1" "$2" <&0 &
    while [ ! -f "$1/grandchild.pid" ]; do sleep 0.02; done
    echo $$ > "$1/child.pid.part" && mv "$1/child.pid.part" "$1/child.pid"
    exec sleep 600'
    sh -c "$child" child "$dir" "$mode" "$grandchild" <&0 &
    while [ ! -f "$dir/release" ]; do sleep 0.02; done
    exec "$binary" "$@"
    """#

    /// A fresh folder with the script in it; `flags` are `FakeMCPServer`'s.
    public init(_ mode: Mode, flags: [String] = []) throws {
        folder = try FakeMCPServer.temporaryFolder("group")
        self.mode = mode
        self.flags = flags
        let url = folder.appendingPathComponent("group.sh")
        try Data((Self.script + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// The transport that launches it.
    public func transport() throws -> MCPServerConfig.Transport {
        .stdio(
            command: folder.appendingPathComponent("group.sh").path,
            args: [folder.path, try FakeMCPServer.binary().path, mode.rawValue] + flags, env: [:]
        )
    }

    /// A config entry that launches it.
    public func config(_ name: String) throws -> MCPServerConfig {
        MCPServerConfig(name: name, transport: try transport())
    }

    /// Wait (without blocking the caller's actor) up to `seconds` for both descendants to have started; their pids and the
    /// leader's. Setup only, never a measured bound.
    public func started(seconds: Double = 5) async throws -> Members {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            // `child.pid` is written last, so once it is there the other two are as well.
            if let child = pid("child"), let leader = pid("leader"), let grandchild = pid("grandchild") {
                return Members(leader: leader, child: child, grandchild: grandchild)
            }
            guard Date() < deadline else {
                throw FakeServerError("the group in \(folder.path) did not start its child and grandchild within \(seconds) s")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Let the leader become `FakeMCPServer`.
    public func release() {
        FileManager.default.createFile(atPath: folder.appendingPathComponent("release").path, contents: nil)
    }

    /// For a failed run: SIGKILL to each recorded process still there (in the leader's group or the caller's, so never a
    /// process that reused the pid), then the folder goes.
    public func cleanUp() {
        let leader = pid("leader")
        for name in ["grandchild", "child", "leader"] {
            guard let pid = pid(name), !FakeMCPServer.isGone(pid) else { continue }
            let group = getpgid(pid)
            guard group == leader || group == getpgrp() else { continue }
            kill(pid, SIGKILL)
        }
        try? FileManager.default.removeItem(at: folder)
    }

    private func pid(_ name: String) -> Int32? {
        let url = folder.appendingPathComponent("\(name).pid")
        return (try? String(contentsOf: url, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

extension FakeMCPServer {
    /// Wait (without blocking the caller's actor) until every one of `pids` is gone or `deadline` passes; true if all went.
    public static func gone(_ pids: [Int32], by deadline: Date) async -> Bool {
        while Date() < deadline {
            if pids.allSatisfy(isGone) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return pids.allSatisfy(isGone)
    }
}
