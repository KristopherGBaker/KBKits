import Foundation
import Synchronization

/// A stdio server's stderr, appended to its log file as it arrives, with the last of it kept for error messages.
///
/// Each of `redacting` (the server's secret values) is replaced by `redacted` before anything reaches the file or the tail. With
/// any to hide, the server's output is held back to the end of a line, and the end that could still be the start of a value (one
/// with a newline in it, too), so a value split across two reads is still caught (`SecretRedaction.safeCut`).
final class StderrLog: Sendable {
    let url: URL
    private struct State {
        var handle: FileHandle?
        var tail = ""
        /// The server's output since its last newline, while there are values to hide.
        var pending = Data()
    }
    private let state = Mutex(State())
    /// The values to hide, the longest first, so a value that contains another is hidden whole. More are added as they become
    /// known (an OAuth server's tokens, `hide`).
    private let hiding: Mutex<[String]>
    /// The log is cut back to nothing when a server starts with more than this in it.
    private static let limit = 512 * 1024
    private static let tailLimit = 600

    init(directory: URL, server: String, redacting: [String] = []) {
        url = MCPServerLog.url(directory: directory, server: server)
        hiding = Mutex(Self.ordered(redacting))
    }

    private static func ordered(_ values: [String]) -> [String] {
        Array(Set(values.filter { !$0.isEmpty })).sorted { $0.count > $1.count }
    }

    private var redacting: [String] { hiding.withLock { $0 } }

    /// Hide `values` too, from now on.
    func hide(_ values: [String]) {
        hiding.withLock { $0 = Self.ordered($0 + values) }
    }

    /// `text` with every secret value replaced.
    func redact(_ text: String) -> String {
        SecretRedaction.redact(text, hiding: redacting)
    }

    /// Open the file for appending, as `begin` does but with no line, when it is not open yet (an HTTP server's notes).
    func openIfNeeded() {
        guard state.withLock({ $0.handle == nil }) else { return }
        open()
    }

    /// Open the file for appending (creating the folder), with a line saying a run began.
    func begin(command: String) {
        open()
        write("--- \(ISO8601DateFormatter().string(from: Date())) started: \(command)\n")
    }

    private func open() {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? Int, size > Self.limit {
            try? fileManager.removeItem(at: url)
        }
        if !fileManager.fileExists(atPath: url.path) { fileManager.createFile(atPath: url.path, contents: nil) }
        let handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
        state.withLock {
            $0.handle = handle
            $0.tail = ""
            $0.pending = Data()
        }
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        let redacting = redacting
        state.withLock { state in
            guard !redacting.isEmpty else {
                Self.record(data, in: &state)
                return
            }
            state.pending.append(data)
            // Only up to a whole character: a read can end inside one.
            guard let text = String(data: state.pending, encoding: .utf8),
                  let cut = SecretRedaction.safeCut(in: text, hiding: redacting) else { return }
            state.pending = Data(text[cut...].utf8)
            Self.record(Data(redact(String(text[..<cut])).utf8), in: &state)
        }
    }

    private static func record(_ data: Data, in state: inout State) {
        try? state.handle?.write(contentsOf: data)
        state.tail = String((state.tail + data.utf8Text).suffix(tailLimit))
    }

    /// A line of ours (not the server's) in the log.
    func note(_ text: String) {
        flush()
        write("--- \(text)\n")
    }

    /// The end of what the server wrote to stderr, trimmed, for an error message.
    var tail: String {
        let held = state.withLock { $0.pending.utf8Text }
        return redact(state.withLock { $0.tail } + held).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func close() {
        flush()
        state.withLock { state in
            try? state.handle?.close()
            state.handle = nil
        }
    }

    /// Write out what is held back (the server's last, unfinished line), redacted.
    private func flush() {
        state.withLock { state in
            guard !state.pending.isEmpty else { return }
            let held = state.pending
            state.pending = Data()
            Self.record(Data(redact(held.utf8Text).utf8), in: &state)
        }
    }

    private func write(_ text: String) {
        let text = redact(text)
        state.withLock { try? $0.handle?.write(contentsOf: Data(text.utf8)) }
    }
}
