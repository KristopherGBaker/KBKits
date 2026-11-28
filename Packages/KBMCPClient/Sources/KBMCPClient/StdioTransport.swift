import Foundation
import KBMCPServer
import Synchronization

/// What a client needs from a connection to one server; `StdioTransport` and `HTTPTransport` are the two.
protocol MCPTransport: Sendable {
    /// Open the connection (spawn the process). Throws `failedToStart` when that cannot be done.
    func start() async throws
    /// Send a request and return its `result`. Throws the typed per-server error for anything else.
    func request(method: String, params: Data?, timeout: Duration) async throws -> MCPValue
    func notify(method: String, params: Data?) async throws
    /// End the connection; a stdio server's process group (the server and anything it started) is gone when this returns, or
    /// after a short grace period at most.
    func close() async
    /// The same, but synchronous and as quick as it can be, for app termination.
    func terminateNow()
    var processID: Int32? { get }
}

/// A server that runs as a child process, spoken to in newline-delimited JSON-RPC over its stdin and stdout. It leads a process
/// group of its own (`StdioProcessGroup`), and the group goes with it: when the connection is closed, and when the server
/// exits by itself.
final class StdioTransport: MCPTransport, Sendable {
    private let server: String
    private let command: String
    private let arguments: [String]
    private let environment: [String: String]
    private let log: StderrLog

    private struct Pending {
        var continuation: CheckedContinuation<MCPValue, any Error>
        var timer: Task<Void, Never>?
    }

    private struct State {
        var group: StdioProcessGroup?
        var input: FileHandle?
        /// stdout's and stderr's read ends: kept, so they stay open while their handlers read them.
        var outputs: [FileHandle] = []
        var nextID = 1
        var pending: [Int: Pending] = [:]
        var buffer = Data()
        /// Set once the server is gone; every later request fails with it.
        var terminal: MCPClientError?
        var closing = false
    }

    private let state = Mutex(State())

    /// `baseEnvironment` is what the child inherits (the process's own by default); `environment` is added over it.
    init(server: String, command: String, arguments: [String], environment: [String: String], baseEnvironment: [String: String], log: StderrLog) {
        self.server = server
        self.command = command
        self.arguments = arguments
        self.environment = baseEnvironment.merging(environment) { _, new in new }
        self.log = log
    }

    var processID: Int32? {
        state.withLock { $0.group?.pid }
    }

    // MARK: - Start

    func start() async throws {
        log.begin(command: ([command] + arguments).joined(separator: " "))
        guard let executable = Self.resolve(command, environment: environment) else {
            let reason = command.contains("/") ? "no executable file there" : "not found in PATH"
            log.note("could not start: \(reason)")
            throw MCPClientError.failedToStart(server: server, command: command, reason: reason)
        }
        let input = Pipe(), output = Pipe(), errors = Pipe()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            self?.received(handle.availableData, from: handle)
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { self?.log.append(data) }
        }
        let pid: pid_t
        do {
            pid = try StdioSpawn.spawn(
                executable.path, arguments: arguments, environment: environment,
                descriptors: StdioSpawn.Descriptors(
                    stdin: input.fileHandleForReading.fileDescriptor, stdout: output.fileHandleForWriting.fileDescriptor,
                    stderr: errors.fileHandleForWriting.fileDescriptor
                )
            )
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            log.note("could not start: \(error.message)")
            throw MCPClientError.failedToStart(server: server, command: command, reason: error.message)
        }
        let group = StdioProcessGroup(pid: pid) { [weak self] exit in self?.processEnded(exit) }
        // The child has its ends; ours must go, or the pipes never report end-of-file.
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
        // A write to a pipe the child has closed must fail with an error, not kill this process with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        state.withLock {
            $0.group = group
            $0.input = input.fileHandleForWriting
            $0.outputs = [output.fileHandleForReading, errors.fileHandleForReading]
        }
    }

    /// `command` as an executable: a path as given, else the first match on PATH (the app's PATH is short, so the usual
    /// Homebrew folders are tried after it).
    static func resolve(_ command: String, environment: [String: String]) -> URL? {
        let expanded = (command as NSString).expandingTildeInPath
        func executable(_ path: String) -> URL? {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
                  FileManager.default.isExecutableFile(atPath: path) else { return nil }
            return URL(fileURLWithPath: path)
        }
        if expanded.contains("/") { return executable(expanded) }
        let searched = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for directory in searched + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] where !directory.isEmpty {
            if let found = executable(directory + "/" + expanded) { return found }
        }
        return nil
    }

    // MARK: - Requests

    func request(method: String, params: Data?, timeout: Duration) async throws -> MCPValue {
        let id = state.withLock { state -> Int in
            defer { state.nextID += 1 }
            return state.nextID
        }
        let line = MCPWire.envelope(id: id, method: method, params: params)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MCPValue, any Error>) in
                let refusal = state.withLock { state -> MCPClientError? in
                    if let terminal = state.terminal { return terminal }
                    if state.group == nil || state.closing { return .notConnected(server: server) }
                    state.pending[id] = Pending(continuation: continuation)
                    return nil
                }
                if let refusal {
                    continuation.resume(throwing: refusal)
                    return
                }
                let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
                let timer = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled, let self else { return }
                    self.resolve(id, .failure(MCPClientError.timedOut(server: self.server, method: method, seconds: seconds)))
                }
                state.withLock { $0.pending[id]?.timer = timer }
                if Task.isCancelled { resolve(id, .failure(CancellationError())) }
                do {
                    try write(line)
                } catch {
                    resolve(id, .failure(exitedError()))
                }
            }
        } onCancel: {
            resolve(id, .failure(CancellationError()))
        }
    }

    func notify(method: String, params: Data?) async throws {
        if let terminal = state.withLock({ $0.terminal }) { throw terminal }
        do {
            try write(MCPWire.envelope(id: nil, method: method, params: params))
        } catch {
            throw exitedError()
        }
    }

    private func write(_ message: Data) throws {
        guard let input = state.withLock({ $0.input }) else { throw MCPClientError.notConnected(server: server) }
        try input.write(contentsOf: message + Data("\n".utf8))
    }

    /// Finish request `id` (once): a no-op when it already finished (answered, timed out or cancelled).
    private func resolve(_ id: Int, _ outcome: Result<MCPValue, any Error>) {
        let pending = state.withLock { $0.pending.removeValue(forKey: id) }
        guard let pending else { return }
        pending.timer?.cancel()
        pending.continuation.resume(with: outcome)
    }

    /// Fail every request in flight with `error`; with `terminal`, every later one too.
    private func failAll(_ error: MCPClientError, terminal: Bool) {
        let drained = state.withLock { state -> [Pending] in
            if terminal, state.terminal == nil { state.terminal = error }
            defer { state.pending = [:] }
            return Array(state.pending.values)
        }
        for pending in drained {
            pending.timer?.cancel()
            pending.continuation.resume(throwing: error)
        }
    }

    // MARK: - Output

    private func received(_ data: Data, from handle: FileHandle) {
        guard !data.isEmpty else {
            handle.readabilityHandler = nil
            streamEnded()
            return
        }
        let lines = state.withLock { state -> [Data] in
            state.buffer.append(data)
            var lines: [Data] = []
            while let newline = state.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                lines.append(Data(state.buffer[state.buffer.startIndex..<newline]))
                state.buffer.removeSubrange(state.buffer.startIndex...newline)
            }
            return lines
        }
        for line in lines { process(line: line) }
    }

    private func process(line: Data) {
        let trimmed = line.last == UInt8(ascii: "\r") ? Data(line.dropLast()) : line
        guard !trimmed.isEmpty else { return }
        guard let value = MCPWire.decode(trimmed) else {
            let shown = Data(trimmed.prefix(120)).utf8Text
            log.note("stdout was not JSON: \(shown)")
            failAll(.malformedResponse(server: server, detail: "a line of output that is not JSON: \(shown)"), terminal: false)
            return
        }
        let classified = MCPWire.classify(value)
        switch classified.message {
        case let .response(id, outcome)?:
            switch outcome {
            case let .success(result): resolve(id, .success(result))
            case let .failure(failure): resolve(id, .failure(MCPClientError.rpc(server: server, code: failure.code, message: failure.message)))
            }
        case let .request(id)?:
            try? write(MCPWire.methodNotFound(id: id))
        case .notification?:
            break
        case nil:
            let detail = classified.problem ?? "unrecognised message"
            log.note("unexpected message: \(detail)")
            failAll(.malformedResponse(server: server, detail: detail), terminal: false)
        }
    }

    // MARK: - End

    private func exitedError(status: Int32? = nil) -> MCPClientError {
        if let terminal = state.withLock({ $0.terminal }) { return terminal }
        let group = state.withLock { $0.group }
        return .exited(server: server, status: status ?? group?.exit?.status, detail: log.tail)
    }

    /// stdout closed: the server is going or gone. Give the exit status a moment to arrive.
    private func streamEnded() {
        guard !state.withLock({ $0.closing }) else { return }
        let group = state.withLock { $0.group }
        let deadline = Date().addingTimeInterval(0.3)
        while let group, group.exit == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        failAll(exitedError(), terminal: true)
    }

    /// The server's own process exited (its group is ended next, by the reaper); `exit` is nil when how is not known.
    private func processEnded(_ exit: StdioProcessGroup.Exit?) {
        log.note(exit.map { "exited with status \($0.status)" + ($0.signaled ? " (signal)" : "") } ?? "exited")
        if state.withLock({ $0.closing }) {
            failAll(.notConnected(server: server), terminal: true)
        } else {
            failAll(.exited(server: server, status: exit?.status, detail: log.tail), terminal: true)
        }
    }

    // MARK: - Close

    /// The grace `close` gives the process group before SIGKILL; `terminateNow`'s is shorter.
    static let closeGrace: TimeInterval = 1.5
    static let terminateGrace: TimeInterval = 0.5

    func close() async {
        guard let group = beginClosing(grace: Self.closeGrace) else { return }
        while !group.waitStep() {
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                // A cancelled task (`Task.sleep` throws at once) still waits for the group, without spinning.
                usleep(20_000)
            }
        }
        finishClosing()
    }

    func terminateNow() {
        guard let group = beginClosing(grace: Self.terminateGrace) else { return }
        while !group.waitStep() { Thread.sleep(forTimeInterval: 0.01) }
        finishClosing()
    }

    /// Stop talking and ask the process group to end (closing the server's stdin, then SIGTERM to the group, SIGKILL after
    /// `grace`). Nil when there is nothing to end: never started, or the group is already ended and its leader reaped.
    private func beginClosing(grace: TimeInterval) -> StdioProcessGroup? {
        let (group, input) = state.withLock { state -> (StdioProcessGroup?, FileHandle?) in
            state.closing = true
            defer { state.input = nil }
            return (state.group, state.input)
        }
        failAll(.notConnected(server: server), terminal: true)
        try? input?.close()
        guard let group, !group.isReaped else {
            finishClosing()
            return nil
        }
        group.end(grace: grace)
        return group
    }

    private func finishClosing() {
        log.close()
    }
}
