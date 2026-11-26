import Foundation

/// One `resources/list` entry: MCP's `Resource` object.
public struct MCPResource: Sendable, Equatable {
    public let uri: String
    public let name: String
    public let title: String?
    public let description: String?
    public let mimeType: String?
    /// The raw content's length in bytes, when known.
    public let size: Int?

    public init(
        uri: String,
        name: String,
        title: String? = nil,
        description: String? = nil,
        mimeType: String? = nil,
        size: Int? = nil
    ) {
        self.uri = uri
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
        self.size = size
    }

    /// The object as it goes on the wire; absent optionals are left out.
    public var wireValue: MCPValue {
        var object: [String: MCPValue] = ["uri": .string(uri), "name": .string(name)]
        if let title { object["title"] = .string(title) }
        if let description { object["description"] = .string(description) }
        if let mimeType { object["mimeType"] = .string(mimeType) }
        if let size { object["size"] = .number(Double(size)) }
        return .object(object)
    }
}

/// What `resources/read` answers for one URI: text, or binary data sent as base64 `blob`.
public struct MCPResourceContents: Sendable, Equatable {
    public enum Body: Sendable, Equatable {
        case text(String)
        case blob(Data)
    }

    public let uri: String
    public let mimeType: String?
    public let body: Body

    public init(uri: String, mimeType: String? = nil, body: Body) {
        self.uri = uri
        self.mimeType = mimeType
        self.body = body
    }

    public static func text(_ text: String, uri: String, mimeType: String? = "text/plain") -> MCPResourceContents {
        MCPResourceContents(uri: uri, mimeType: mimeType, body: .text(text))
    }

    public static func blob(_ data: Data, uri: String, mimeType: String? = "application/octet-stream") -> MCPResourceContents {
        MCPResourceContents(uri: uri, mimeType: mimeType, body: .blob(data))
    }

    /// The `contents` item as it goes on the wire.
    public var wireValue: MCPValue {
        var object: [String: MCPValue] = ["uri": .string(uri)]
        if let mimeType { object["mimeType"] = .string(mimeType) }
        switch body {
        case .text(let text): object["text"] = .string(text)
        case .blob(let data): object["blob"] = .string(data.base64EncodedString())
        }
        return .object(object)
    }
}

/// The resources a server offers besides its skills' files: a listing and a reader.
///
/// `list` returns every resource in a stable order (the handler paginates it). `read` returns the
/// contents for a URI, or nil when the URI is not one this provider serves, which `resources/read`
/// answers with `-32602 Resource not found`. Either closure throwing is answered with `-32603`.
public struct MCPResourceProvider: Sendable {
    public let list: @Sendable () async throws -> [MCPResource]
    public let read: @Sendable (String) async throws -> MCPResourceContents?

    public init(
        list: @escaping @Sendable () async throws -> [MCPResource],
        read: @escaping @Sendable (String) async throws -> MCPResourceContents?
    ) {
        self.list = list
        self.read = read
    }

    /// A fixed set of resources, listed in the order given. When two share a URI, the first wins.
    public init(_ entries: [(resource: MCPResource, body: MCPResourceContents.Body)]) {
        var seen = Set<String>()
        let unique = entries.filter { seen.insert($0.resource.uri).inserted }
        let bodies = Dictionary(unique.map { ($0.resource.uri, $0) }, uniquingKeysWith: { first, _ in first })
        self.list = { unique.map(\.resource) }
        self.read = { uri in
            guard let entry = bodies[uri] else { return nil }
            return MCPResourceContents(uri: uri, mimeType: entry.resource.mimeType, body: entry.body)
        }
    }
}
