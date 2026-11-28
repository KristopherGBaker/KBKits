import Foundation

/// The resources and skills `--catalog` serves: the JSON file read again for every request (see main.swift's header).
struct Catalog {
    let json: [String: Any]

    init?(path: String?) {
        guard let path, let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        self.json = json
    }

    var serverName: String? { json["serverName"] as? String }

    /// What `initialize` declares beside `tools`.
    var capabilities: [String: Any] {
        var capabilities: [String: Any] = ["tools": [String: Any]()]
        if json["declaresResources"] as? Bool == true { capabilities["resources"] = [String: Any]() }
        if json["declaresSkills"] as? Bool == true {
            let settings: [String: Any] = json["directoryRead"] as? Bool == true ? ["directoryRead": true] : [:]
            capabilities["extensions"] = ["io.modelcontextprotocol/skills": settings]
        }
        return capabilities
    }

    private var pageSize: Int { max(1, json["pageSize"] as? Int ?? 1000) }
    private var files: [[String: Any]] { json["files"] as? [[String: Any]] ?? [] }
    private var skills: [[String: Any]] { json["skills"] as? [[String: Any]] ?? [] }

    /// The answer to `method`: a result, or an error's code and message; nil for a method the catalog does not serve.
    func answer(_ method: String, _ params: [String: Any]) -> Result<[String: Any], Failure>? {
        let uri = params["uri"] as? String ?? ""
        switch method {
        case "tools/list" where hostileCursor != nil:
            return .success(page([], key: "tools", cursor: params["cursor"]))
        case "resources/list":
            let listed = files.filter { $0["listed"] as? Bool ?? true }.map(Self.listing)
            return .success(page(listed, key: "resources", cursor: params["cursor"]))
        case "resources/read":
            guard let file = files.first(where: { $0["uri"] as? String == uri }) else { return .failure(.unknown(uri)) }
            let items = [file] + (file["items"] as? [[String: Any]] ?? [])
            return .success(["contents": items.map { Self.content($0, uri: uri) }])
        case "skills/list":
            return .success(page(skills, key: "skills", cursor: params["cursor"]))
        case "skills/get":
            let got = (json["getSkills"] as? [String: Any])?[uri] as? [String: Any] ?? skills.first { $0["uri"] as? String == uri }
            guard let got else { return .failure(.unknown(uri)) }
            return .success(["skill": got])
        case "resources/directory/read":
            guard let children = (json["directories"] as? [String: Any])?[uri] as? [[String: Any]] else {
                return .failure(.unknown(uri))
            }
            return .success(page(children, key: "resources", cursor: params["cursor"]))
        default:
            return nil
        }
    }

    struct Failure: Error {
        var code: Int
        var message: String

        static func unknown(_ uri: String) -> Failure { Failure(code: -32_602, message: "Unknown resource: \(uri)") }
    }

    /// `hostileCursor`: `repeat` answers every page with the cursor `again`, `endless` with the next page's offset forever
    /// (empty pages past the end): listings a client must refuse rather than follow, or cut short.
    private var hostileCursor: String? { json["hostileCursor"] as? String }

    private func page(_ items: [[String: Any]], key: String, cursor: Any?) -> [String: Any] {
        let start = min(items.count, Int(cursor as? String ?? "") ?? 0)
        let end = min(items.count, start + pageSize)
        var result: [String: Any] = [key: Array(items[start..<end])]
        switch hostileCursor {
        case "repeat": result["nextCursor"] = "again"
        case "endless": result["nextCursor"] = String((Int(cursor as? String ?? "") ?? 0) + pageSize)
        default: if end < items.count { result["nextCursor"] = String(end) }
        }
        return result
    }

    private static func listing(_ file: [String: Any]) -> [String: Any] {
        let uri = file["uri"] as? String ?? ""
        var listed: [String: Any] = ["uri": uri, "name": uri.split(separator: "/").last.map(String.init) ?? uri]
        if let mimeType = file["mimeType"] { listed["mimeType"] = mimeType }
        if let size = file["size"] { listed["size"] = size }
        return listed
    }

    /// One `contents` item: `text`, `blob` (sent as written, so a test can send one that is not base64), or `fill`
    /// (`{unit, count, blob}`: `unit` repeated `count` times, as text or as a blob of its UTF-8 bytes).
    private static func content(_ file: [String: Any], uri: String) -> [String: Any] {
        var item: [String: Any] = ["uri": file["uri"] as? String ?? uri]
        if let mimeType = file["mimeType"] { item["mimeType"] = mimeType }
        if let fill = file["fill"] as? [String: Any] {
            let text = String(repeating: fill["unit"] as? String ?? "a", count: fill["count"] as? Int ?? 0)
            if fill["blob"] as? Bool == true {
                item["blob"] = Data(text.utf8).base64EncodedString()
            } else {
                item["text"] = text
            }
        } else if let blob = file["blob"] {
            item["blob"] = blob
        } else {
            item["text"] = file["text"] as? String ?? ""
        }
        return item
    }
}
