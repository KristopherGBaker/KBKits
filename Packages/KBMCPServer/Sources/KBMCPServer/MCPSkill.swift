import CryptoKit
import Foundation

/// Thrown when a skill cannot be registered: its frontmatter, name, files or size break a rule of
/// the Agent Skills specification or SEP-2640.
public struct MCPSkillError: Error, Sendable, Equatable, LocalizedError {
    public let message: String

    public init(_ message: String) { self.message = message }

    public var errorDescription: String? { message }
}

/// One skill served over the MCP Skills extension (SEP-2640): a directory of files, minimally a
/// `SKILL.md`, exposed as resources under `skill://<path>/<file>`.
///
/// The library does not parse YAML. The caller supplies the `SKILL.md` frontmatter already parsed
/// into an `MCPValue` object, and it must be identical in content to the frontmatter the file
/// itself begins with: `skills/list` and `skills/get` publish it verbatim and hosts compare the
/// two field by field.
public struct MCPSkill: Sendable {
    /// SEP-2640's per-skill limits: files (`SKILL.md` included) and total bytes.
    public static let maxFiles = 512
    public static let maxTotalSize = 16_777_216

    /// The `/`-separated skill path; its final segment is the skill's `name`.
    public let path: String
    /// The parsed `SKILL.md` frontmatter, passed through as given.
    public let frontmatter: MCPValue
    /// False to serve the skill without listing it: `skills/get` and `resources/read` still answer
    /// for it, but `skills/list` and `resources/list` leave it out.
    public let listed: Bool
    let content: Content

    enum Content: Sendable {
        /// A snapshot, `SKILL.md` first and then by path, with digests computed once, and the
        /// directories declared besides those that hold a file (empty ones included).
        case files([File], directories: Set<String>)
        /// Generated on each read; the entry carries `"resources": "dynamic"`.
        case dynamic(@Sendable () async throws -> [String: Data])
    }

    struct File: Sendable {
        let relativePath: String
        let data: Data
        let digest: String
    }

    /// `frontmatter.name`, which equals the final segment of `path`.
    public var name: String { frontmatter["name"]?.stringValue ?? "" }
    /// `frontmatter.description`.
    public var description: String { frontmatter["description"]?.stringValue ?? "" }
    /// `path`'s segments, unencoded.
    var pathSegments: [String] { path.split(separator: "/").map(String.init) }
    /// `skill://<path>/SKILL.md`, the skill's URI, each segment percent-encoded (RFC 3986).
    public var uri: String { SkillURI.make(pathSegments + ["SKILL.md"]) }
    /// `skill://<path>`, the skill's root directory (no trailing slash), each segment percent-encoded.
    public var rootURI: String { SkillURI.make(pathSegments) }
    /// True for a skill whose content is generated at read time.
    public var isDynamic: Bool {
        if case .dynamic = content { return true }
        return false
    }

    /// A skill from in-memory files, keyed by path relative to the skill root (`SKILL.md`,
    /// `references/GUIDE.md`). The files are a snapshot: digests are computed here. `directories`
    /// names directories that exist besides those holding a file, so an empty one (`templates`) is
    /// still listed by `resources/directory/read`; each must be a valid relative path that is not a
    /// file and has no file as an ancestor.
    public init(
        path: String,
        frontmatter: MCPValue,
        files: [String: Data],
        directories: [String] = [],
        listed: Bool = true
    ) throws {
        try Self.validate(path: path, frontmatter: frontmatter)
        guard files["SKILL.md"] != nil else { throw MCPSkillError("Skill '\(path)' has no SKILL.md.") }
        guard files.count <= Self.maxFiles else {
            throw MCPSkillError("Skill '\(path)' has \(files.count) files; the limit is \(Self.maxFiles).")
        }
        let total = files.values.reduce(0) { $0 + $1.count }
        guard total <= Self.maxTotalSize else {
            throw MCPSkillError("Skill '\(path)' is \(total) bytes; the limit is \(Self.maxTotalSize).")
        }
        for relative in files.keys where !Self.isValidRelativePath(relative) {
            throw MCPSkillError("Skill '\(path)' has an invalid file path '\(relative)'.")
        }
        // A path is a file or a directory, never both: no file may sit below another file.
        for relative in files.keys {
            if let file = Self.pathAndAncestors(relative.split(separator: "/").dropLast()).first(where: { files[$0] != nil }) {
                throw MCPSkillError("Skill '\(path)' has '\(file)' as both a file and a directory (it holds '\(relative)').")
            }
        }
        for directory in directories {
            guard Self.isValidRelativePath(directory) else {
                throw MCPSkillError("Skill '\(path)' has an invalid directory '\(directory)'.")
            }
            if let file = Self.pathAndAncestors(directory.split(separator: "/")).first(where: { files[$0] != nil }) {
                throw MCPSkillError("Skill '\(path)' has '\(file)' as both a file and a directory ('\(directory)').")
            }
        }
        let ordered = files.keys.sorted { lhs, rhs in
            if lhs == "SKILL.md" || rhs == "SKILL.md" { return lhs == "SKILL.md" && rhs != "SKILL.md" }
            return lhs < rhs
        }
        self.path = path
        self.frontmatter = frontmatter
        self.listed = listed
        self.content = .files(ordered.map { relative in
            let data = files[relative] ?? Data()
            return File(relativePath: relative, data: data, digest: Self.digest(of: data))
        }, directories: Set(directories))
    }

    /// A skill read from a directory on disk, once, here. Every regular file below `directory` is
    /// a file of the skill, hidden ones (`.support.md`, `.config/…`) included, at its path relative
    /// to the directory, and every real subdirectory, empty ones included, is a directory of it. A
    /// symbolic link is followed only when everything it resolves to stays inside the directory and
    /// ends at a regular file (served at the link's own path); a link that leads outside, or to
    /// anything but a regular file, is left out. Linked directories are neither listed nor descended.
    public init(path: String, frontmatter: MCPValue, directory: URL, listed: Bool = true) throws {
        let manager = FileManager.default
        guard let root = Self.canonicalPath(directory.path),
              (try? manager.attributesOfItem(atPath: root)[.type] as? FileAttributeType) == .typeDirectory,
              let enumerator = manager.enumerator(atPath: root)
        else {
            throw MCPSkillError("Skill directory not found: \(directory.path)")
        }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        var files: [String: Data] = [:]
        var directories: [String] = []
        while let relative = enumerator.nextObject() as? String {
            let full = prefix + relative
            // Only the final component may be a link: nothing is taken from inside a linked directory.
            let parent = (full as NSString).deletingLastPathComponent
            guard Self.canonicalPath(parent) == parent else { continue }
            // `attributesOfItem` does not follow a final symbolic link, so a linked directory is a link here.
            if (try? manager.attributesOfItem(atPath: full)[.type] as? FileAttributeType) == .typeDirectory {
                directories.append(relative)
                continue
            }
            guard let resolved = Self.canonicalPath(full), resolved.hasPrefix(prefix),
                  (try? manager.attributesOfItem(atPath: resolved)[.type] as? FileAttributeType) == .typeRegular
            else { continue }
            files[relative] = try Data(contentsOf: URL(fileURLWithPath: resolved))
        }
        try self.init(path: path, frontmatter: frontmatter, files: files, directories: directories, listed: listed)
    }

    /// The path with every symbolic link, `.` and `..` resolved (`realpath(3)`), or nil when it
    /// does not exist.
    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A skill whose files are generated when read. `files` is called for every read and listing
    /// and returns the current files keyed by relative path, `SKILL.md` included; the entry
    /// publishes `"resources": "dynamic"` instead of digests.
    public static func dynamic(
        path: String,
        frontmatter: MCPValue,
        listed: Bool = true,
        files: @escaping @Sendable () async throws -> [String: Data]
    ) throws -> MCPSkill {
        try validate(path: path, frontmatter: frontmatter)
        return MCPSkill(path: path, frontmatter: frontmatter, listed: listed, content: .dynamic(files))
    }

    private init(path: String, frontmatter: MCPValue, listed: Bool, content: Content) {
        self.path = path
        self.frontmatter = frontmatter
        self.listed = listed
        self.content = content
    }

    // MARK: - Files

    /// The skill's current files in order, `SKILL.md` first. A dynamic skill's invalid paths are
    /// dropped, and so is any file below another file: the file wins, so no path is both.
    func currentFiles() async throws -> [(relativePath: String, data: Data)] {
        switch content {
        case .files(let files, _):
            return files.map { ($0.relativePath, $0.data) }
        case .dynamic(let generate):
            let generated = try await generate()
            let files = generated.filter { file in
                Self.isValidRelativePath(file.key)
                    && !Self.pathAndAncestors(file.key.split(separator: "/").dropLast()).contains { generated[$0] != nil }
            }
            return files.sorted { lhs, rhs in
                if lhs.key == "SKILL.md" || rhs.key == "SKILL.md" { return lhs.key == "SKILL.md" && rhs.key != "SKILL.md" }
                return lhs.key < rhs.key
            }.map { ($0.key, $0.value) }
        }
    }

    /// The `skills/list` and `skills/get` entry.
    var entry: MCPValue { entry(including: { _ in true }) }

    /// The entry with only the files `including` accepts (by relative path) in its manifest.
    func entry(including: (String) -> Bool) -> MCPValue {
        let resources: MCPValue
        switch content {
        case .files(let files, _):
            resources = .array(files.filter { including($0.relativePath) }.map { file in
                [
                    "uri": .string(uri(forRelativePath: file.relativePath)),
                    "digest": .string(file.digest),
                    "size": .number(Double(file.data.count))
                ]
            })
        case .dynamic:
            resources = "dynamic"
        }
        return ["uri": .string(uri), "frontmatter": frontmatter, "resources": resources]
    }

    /// The `skill://` URI of a file or directory at `relativePath` below the root, every segment
    /// percent-encoded.
    func uri(forRelativePath relativePath: String) -> String {
        SkillURI.make(pathSegments + relativePath.split(separator: "/").map(String.init))
    }

    /// Every directory below the root, as relative paths: the declared ones (empty ones included)
    /// and every ancestor of a file.
    func directories(holding files: [(relativePath: String, data: Data)]) -> Set<String> {
        var result: Set<String> = []
        if case .files(_, let declared) = content {
            for directory in declared { result.formUnion(Self.pathAndAncestors(directory.split(separator: "/"))) }
        }
        for file in files {
            result.formUnion(Self.pathAndAncestors(file.relativePath.split(separator: "/").dropLast()))
        }
        return result
    }

    /// `a/b/c` → `a`, `a/b`, `a/b/c`.
    private static func pathAndAncestors(_ segments: some Collection<Substring>) -> [String] {
        let segments = Array(segments)
        return segments.indices.map { segments[...$0].joined(separator: "/") }
    }

    // MARK: - Rules

    /// `sha256:` and 64 lowercase hex characters over the raw bytes.
    static func digest(of data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func validate(path: String, frontmatter: MCPValue) throws {
        guard frontmatter.objectValue != nil else {
            throw MCPSkillError("Skill '\(path)' frontmatter must be an object.")
        }
        guard let name = frontmatter["name"]?.stringValue else {
            throw MCPSkillError("Skill '\(path)' frontmatter has no string 'name'.")
        }
        guard frontmatter["description"]?.stringValue != nil else {
            throw MCPSkillError("Skill '\(path)' frontmatter has no string 'description'.")
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw MCPSkillError("Skill path '\(path)' is not a '/'-separated path of non-empty segments.")
        }
        guard segments.last.map(String.init) == name else {
            throw MCPSkillError("Skill name '\(name)' does not match the final segment of path '\(path)'.")
        }
        guard isValidName(name) else {
            throw MCPSkillError(
                "Skill name '\(name)' must be 1-64 characters of a-z, 0-9 and single hyphens, not at either end."
            )
        }
    }

    /// The Agent Skills name rule: 1-64 characters, lowercase letters, digits and hyphens, no
    /// leading, trailing or consecutive hyphen.
    static func isValidName(_ name: String) -> Bool {
        guard (1...64).contains(name.count), !name.hasPrefix("-"), !name.hasSuffix("-"), !name.contains("--") else {
            return false
        }
        return name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    static func isValidRelativePath(_ path: String) -> Bool {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        return !path.isEmpty && segments.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// The MIME type for a file of the skill, from its extension.
    static func mimeType(for relativePath: String) -> String {
        let fileExtension = (relativePath as NSString).pathExtension.lowercased()
        switch fileExtension {
        case "md", "markdown": return "text/markdown"
        case "txt": return "text/plain"
        case "json": return "application/json"
        case "yaml", "yml": return "application/yaml"
        case "html", "htm": return "text/html"
        case "css": return "text/css"
        case "csv": return "text/csv"
        case "xml": return "application/xml"
        case "js", "mjs": return "text/javascript"
        case "ts": return "text/x-typescript"
        case "py": return "text/x-python"
        case "sh": return "text/x-shellscript"
        case "swift": return "text/x-swift"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }

    /// Text MIME types are read back as `text` when the bytes are UTF-8; everything else as `blob`.
    static func isTextual(_ mimeType: String) -> Bool {
        mimeType.hasPrefix("text/") || ["application/json", "application/yaml", "application/xml", "image/svg+xml"]
            .contains(mimeType)
    }
}

/// `skill://` URIs built from and parsed into unencoded path segments.
///
/// Every segment is percent-encoded per RFC 3986: anything outside the unreserved set
/// (`A-Z a-z 0-9 - . _ ~`) becomes `%XX` over its UTF-8 bytes, so a space, `#`, `?`, `%` or a
/// non-ASCII name still yields a valid URI. Parsing decodes the same way, so every URI the server
/// publishes reads back.
enum SkillURI {
    static let scheme = "skill://"
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func make(_ segments: [String]) -> String {
        scheme + segments.map { $0.addingPercentEncoding(withAllowedCharacters: unreserved) ?? $0 }.joined(separator: "/")
    }

    /// The decoded segments of a `skill://` URI, or nil when it is not one or any segment is empty,
    /// `.` or `..` after decoding, decodes to something holding `/`, or is not valid percent-encoded
    /// UTF-8.
    static func segments(of uri: String) -> [String]? {
        guard uri.hasPrefix(scheme) else { return nil }
        var segments: [String] = []
        for raw in uri.dropFirst(scheme.count).split(separator: "/", omittingEmptySubsequences: false) {
            guard let segment = String(raw).removingPercentEncoding,
                  !segment.isEmpty, segment != ".", segment != "..", !segment.contains("/")
            else { return nil }
            segments.append(segment)
        }
        return segments
    }
}
