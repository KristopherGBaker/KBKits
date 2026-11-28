import Foundation

/// Hiding a server's secret values in text that leaves the app's control (a log, an error message, a summary).
public enum SecretRedaction {
    /// What replaces a secret: `[redacted]`, or the first of the fallbacks that contains none of `values`, so a secret that is
    /// (or is part of) the marker is still removed. Empty when every marker would show one.
    public static func mark(hiding values: [String]) -> String {
        let candidates = ["[redacted]", "[hidden]", "•••", "***"]
        return candidates.first { mark in !values.contains { !$0.isEmpty && mark.contains($0) } } ?? ""
    }

    /// `text` with each of `values` replaced by `mark(hiding:)`, the longest first, so a value that contains another is
    /// hidden whole.
    public static func redact(_ text: String, hiding values: [String]) -> String {
        let mark = mark(hiding: values)
        return values.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
            .reduce(text) { $0.replacingOccurrences(of: $1, with: mark) }
    }

    /// Where `text` can be cut so that what comes before it can be redacted and written now: no later than the end of its last
    /// line, before any ending that could still be the start of a value (one with a newline in it, too), and never inside a
    /// whole value the text already holds. Nil when nothing can be written yet.
    static func safeCut(in text: String, hiding values: [String]) -> String.Index? {
        guard let newline = text.lastIndex(of: "\n") else { return nil }
        let values = values.filter { !$0.isEmpty }
        let longest = values.map(\.count).max() ?? 0
        var cut = text.index(after: newline)
        // The earliest ending (shorter than the longest value) that some value starts with.
        var start = text.index(text.endIndex, offsetBy: -max(longest - 1, 0), limitedBy: text.startIndex) ?? text.startIndex
        while start < text.endIndex {
            let ending = text[start...]
            if values.contains(where: { $0.hasPrefix(ending) }) {
                cut = min(cut, start)
                break
            }
            start = text.index(after: start)
        }
        // Move back to the start of any value the cut falls inside.
        var moved = true
        while moved {
            moved = false
            for value in values where !value.isEmpty {
                var from = text.startIndex
                while let found = text.range(of: value, range: from..<text.endIndex) {
                    if found.lowerBound < cut, cut < found.upperBound {
                        cut = found.lowerBound
                        moved = true
                    }
                    if found.lowerBound >= cut { break }
                    from = text.index(after: found.lowerBound)
                }
            }
        }
        return cut > text.startIndex ? cut : nil
    }
}
