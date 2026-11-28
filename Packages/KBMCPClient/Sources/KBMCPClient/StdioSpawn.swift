import Darwin
import Foundation
import Synchronization

/// Starting a stdio server as the leader of a process group of its own (`posix_spawn` with `POSIX_SPAWN_SETPGROUP`), so
/// closing the client ends the server and everything it started.
enum StdioSpawn {
    /// What a server gets as its stdin, stdout and stderr.
    struct Descriptors {
        var stdin: Int32
        var stdout: Int32
        var stderr: Int32
    }

    /// Start `executable` (an absolute path) with `arguments` and exactly `environment`, `descriptors` as its stdin, stdout and
    /// stderr, leading a new process group, with default signal handling, an empty signal mask and nothing else inherited.
    /// Returns its process id, which is also its group's id.
    static func spawn(
        _ executable: String, arguments: [String], environment: [String: String],
        descriptors: Descriptors
    ) throws(SpawnError) -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, descriptors.stdin, 0)
        posix_spawn_file_actions_adddup2(&actions, descriptors.stdout, 1)
        posix_spawn_file_actions_adddup2(&actions, descriptors.stderr, 2)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGCHLD] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            variables.forEach { free($0) }
        }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &actions, &attributes, argv, variables)
        guard spawned == 0 else { throw SpawnError(message: String(cString: strerror(spawned))) }
        return pid
    }

    /// Whether any process of group `group` is still running. A zombie does not count (the leader, held unreaped until its
    /// group is ended, or a child its parent has not collected): it runs nothing and holds no descriptor.
    static func hasRunningMembers(_ group: pid_t) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PGRP, group]
        let stride = MemoryLayout<kinfo_proc>.stride
        // The group can grow between sizing the list and reading it: room for a few more, and another try if that was short.
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else { break }
            var members = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 8)
            size = members.count * stride
            if sysctl(&mib, u_int(mib.count), &members, &size, nil, 0) == 0 {
                return members.prefix(size / stride).contains { Int32($0.kp_proc.p_stat) != SZOMB }
            }
            guard errno == ENOMEM else { break }
        }
        // The list could not be read: count the group as running, so it is waited for up to its deadline and then killed.
        return true
    }
}

/// Why a server's process could not be started.
struct SpawnError: Error {
    var message: String
}

/// A running stdio server: the leader of a process group of its own (`StdioSpawn`), and whatever it started in that group.
///
/// A reaper thread waits for the leader to exit without reaping it (`waitid` with `WNOWAIT`): while it is an unreaped zombie
/// its process id, which is the group's id, cannot be given to another process. The thread reports the exit (`onExit`), ends
/// the group (SIGTERM, then SIGKILL from the deadline on, while any member still runs) and only then reaps the leader.
/// `reaped` is set under the same lock as the reap, and every signal to the group is sent under that lock while it is false,
/// so a group id is never signalled once it could name another group. A process that left the group (`setsid`, a daemon) is
/// out of reach.
final class StdioProcessGroup: Sendable {
    /// How the leader ended: its exit status, or the signal that ended it.
    struct Exit: Sendable, Equatable {
        var status: Int32
        var signaled: Bool
    }

    /// The leader's process id, which is also the group's id.
    let pid: pid_t

    private struct State {
        /// The leader has exited (it may still be an unreaped zombie).
        var exit: Exit?
        /// The leader has been reaped: its id may now name another process, so the group is never signalled again.
        var reaped = false
        /// When the group is sent SIGKILL. Set by the first to end it (who sends SIGTERM); a later one only brings it closer.
        var groupDeadline: Date?
    }

    private let state = Mutex(State())

    /// How long the group has after the leader exited by itself, before SIGKILL.
    static let exitGrace: TimeInterval = 1.5
    /// How long past the deadline a waiter waits for the reap before it returns anyway (the reaper still ends the group).
    static let reapAllowance: TimeInterval = 0.5

    /// Watch `pid`, a group leader just spawned; `onExit` is called once, on the reaper's thread, when it exits (nil when how
    /// it ended cannot be known).
    init(pid: pid_t, onExit: @escaping @Sendable (Exit?) -> Void) {
        self.pid = pid
        // On a thread of its own (a blocked `waitid` must not hold a shared worker). It keeps the group, never the transport.
        Thread.detachNewThread { [self] in
            var info = siginfo_t()
            var waited: Int32
            repeat { waited = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) } while waited == -1 && errno == EINTR
            guard waited == 0 else {
                // Not ours to wait for (something else reaped it): its id may already name another process, so the group
                // is never signalled; the exit is reported without a status.
                state.withLock { $0.reaped = true }
                onExit(nil)
                return
            }
            let exit = Exit(status: info.si_status, signaled: info.si_code != CLD_EXITED)
            state.withLock { $0.exit = exit }
            onExit(exit)
            // Whatever it left running served only it, and may be holding its pipes open: it goes too.
            end(grace: Self.exitGrace)
            while StdioSpawn.hasRunningMembers(pid) {
                killIfDue()
                usleep(20_000)
            }
            state.withLock { state in
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1, errno == EINTR {}
                state.reaped = true
            }
        }
    }

    /// How the leader ended, once it has.
    var exit: Exit? { state.withLock { $0.exit } }

    /// The leader has been reaped: the group is ended and is never signalled again.
    var isReaped: Bool { state.withLock { $0.reaped } }

    /// End the group: SIGTERM to every member, and SIGKILL `grace` seconds from now if any still runs. When it is already being
    /// ended this only brings the deadline closer (never later, and SIGTERM is not sent again).
    func end(grace: TimeInterval) {
        state.withLock { state in
            guard !state.reaped else { return }
            let proposed = Date().addingTimeInterval(grace)
            if let deadline = state.groupDeadline {
                state.groupDeadline = min(deadline, proposed)
            } else {
                kill(-pid, SIGTERM)
                state.groupDeadline = proposed
            }
        }
    }

    /// One step of waiting for the group to end, after `end`: SIGKILL to the group once its deadline (read afresh, so a closer
    /// one counts) has passed. True when the wait is over: the leader is reaped, or the deadline passed `reapAllowance` ago.
    func waitStep() -> Bool {
        let (reaped, deadline) = state.withLock { ($0.reaped, $0.groupDeadline) }
        if reaped { return true }
        killIfDue()
        return Date() >= (deadline ?? Date()).addingTimeInterval(Self.reapAllowance)
    }

    /// SIGKILL to the group when its deadline has passed and its leader is not reaped yet.
    private func killIfDue() {
        state.withLock { state in
            guard !state.reaped, let deadline = state.groupDeadline, Date() >= deadline else { return }
            kill(-pid, SIGKILL)
        }
    }
}
