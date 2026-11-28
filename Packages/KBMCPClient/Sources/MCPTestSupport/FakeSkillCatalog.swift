import CryptoKit
import Foundation

/// The resources and skills a `FakeMCPServer` serves with `--catalog` (SEP-2640), built in Swift and written as the JSON file
/// the fake reads again for every request, so a test can change what it serves while it runs. Test-only.
///
/// A skill is built from its files (`addSkill`): its `SKILL.md` is the front matter and the body, and its entry lists every
/// file with its real digest and size, so a fixture starts valid and a test breaks exactly the part it is about.
public struct FakeSkillCatalog {
    public var declaresResources = true
    public var declaresSkills = true
    public var directoryRead = false
    /// The fake's `serverInfo.name` (nil: `FakeMCPServer`).
    public var serverName: String?
    /// Items per page of every listing (nil: all on one page).
    public var pageSize: Int?
    /// The resources, each `{uri, mimeType, text | blob | fill, size, listed, items}` (see the fake's header).
    public var files: [[String: Any]] = []
    /// The `skills/list` entries, as sent.
    public var skills: [[String: Any]] = []
    /// What `skills/get` answers for a URI, when it is not the listed entry.
    public var getSkills: [String: [String: Any]] = [:]
    /// Each directory's children, as `resources/directory/read` lists them.
    public var directories: [String: [[String: Any]]] = [:]
    /// A server whose every listing (`tools/list` too) pages on forever: `repeat` sends the same cursor each time, `endless` a
    /// new one each time (nil: honest paging).
    public var hostileCursor: String?

    public init() {}

    /// A catalog declaring nothing: the fake is a tools-only server, as without `--catalog`.
    public static var declaringNothing: FakeSkillCatalog {
        var catalog = FakeSkillCatalog()
        catalog.declaresResources = false
        catalog.declaresSkills = false
        return catalog
    }

    // MARK: - Files

    public mutating func addText(_ uri: String, _ text: String, mimeType: String = "text/markdown", listed: Bool = true, size: Int? = nil) {
        var file: [String: Any] = ["uri": uri, "mimeType": mimeType, "text": text, "listed": listed]
        if let size { file["size"] = size }
        files.append(file)
    }

    public mutating func addBlob(_ uri: String, _ data: Data, mimeType: String, size: Int? = nil) {
        var file: [String: Any] = ["uri": uri, "mimeType": mimeType, "blob": data.base64EncodedString()]
        if let size { file["size"] = size }
        files.append(file)
    }

    /// A resource of `unit` repeated `count` times, as text or as a blob of its UTF-8 bytes (big fixtures, small files).
    public mutating func addFill(_ uri: String, unit: String, count: Int, blob: Bool = false, mimeType: String = "text/plain", size: Int? = nil) {
        var file: [String: Any] = ["uri": uri, "mimeType": mimeType, "fill": ["unit": unit, "count": count, "blob": blob]]
        if let size { file["size"] = size }
        files.append(file)
    }

    /// A resource answered with several items, the first `text` and the rest `extra` (each its own text).
    public mutating func addItems(_ uri: String, _ texts: [String], mimeType: String = "text/plain") {
        var file: [String: Any] = ["uri": uri, "mimeType": mimeType, "text": texts.first ?? ""]
        file["items"] = texts.dropFirst().map { ["uri": uri, "mimeType": mimeType, "text": $0] }
        files.append(file)
    }

    /// Replace a served file's text (its entry is unchanged, so it no longer matches it).
    public mutating func replaceText(_ uri: String, with text: String) {
        guard let index = files.firstIndex(where: { $0["uri"] as? String == uri }) else { return }
        files[index]["text"] = text
        files[index]["fill"] = nil
    }

    // MARK: - Skills

    /// A skill at `root` (`skill://refunds`): its `SKILL.md` (`yaml` front matter, else `name` and `description`, then
    /// `body`) and `files` (path under the root → text), all served, and its entry, whose `frontmatter` is `frontmatter`
    /// (else `name` and `description`) and whose manifest lists every file with its digest and size. `listed` puts the entry
    /// in `skills/list`; otherwise only `skills/get` answers for it. Returns the entry.
    @discardableResult
    public mutating func addSkill(
        root: String, name: String, description: String = "A test skill.", body: String, yaml: String? = nil,
        frontmatter: [String: Any]? = nil, files supporting: [(path: String, text: String)] = [], listed: Bool = true
    ) -> [String: Any] {
        let skillURI = root + "/SKILL.md"
        let text = "---\n" + (yaml ?? "name: \(name)\ndescription: \(description)") + "\n---\n" + body
        addText(skillURI, text)
        var manifest = [Self.manifestEntry(skillURI, Data(text.utf8))]
        for file in supporting {
            let uri = root + "/" + file.path
            addText(uri, file.text, mimeType: file.path.hasSuffix(".md") ? "text/markdown" : "text/plain")
            manifest.append(Self.manifestEntry(uri, Data(file.text.utf8)))
        }
        let entry: [String: Any] = [
            "uri": skillURI, "frontmatter": frontmatter ?? ["name": name, "description": description], "resources": manifest
        ]
        if listed { skills.append(entry) } else { getSkills[skillURI] = entry }
        return entry
    }

    /// `{uri, digest, size}` of `data`.
    public static func manifestEntry(_ uri: String, _ data: Data) -> [String: Any] {
        ["uri": uri, "digest": digest(data), "size": data.count]
    }

    public static func digest(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Change the listed entry for `uri` (a bad digest, a stale manifest…).
    public mutating func editListed(_ uri: String, _ change: (inout [String: Any]) -> Void) {
        guard let index = skills.firstIndex(where: { $0["uri"] as? String == uri }) else { return }
        change(&skills[index])
    }

    /// The listed entry for `uri`.
    public func listed(_ uri: String) -> [String: Any]? {
        skills.first { $0["uri"] as? String == uri }
    }

    // MARK: - Writing

    public var json: [String: Any] {
        var json: [String: Any] = [
            "declaresResources": declaresResources, "declaresSkills": declaresSkills, "directoryRead": directoryRead,
            "files": files, "skills": skills, "getSkills": getSkills, "directories": directories
        ]
        if let serverName { json["serverName"] = serverName }
        if let pageSize { json["pageSize"] = pageSize }
        if let hostileCursor { json["hostileCursor"] = hostileCursor }
        return json
    }

    /// Write it to `url` (atomically, so a running fake never reads half a file).
    public func write(to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }
}
