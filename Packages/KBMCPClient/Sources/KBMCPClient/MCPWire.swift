import Foundation
import KBMCPServer

extension Data {
    /// The bytes as UTF-8 text, a bad sequence becoming U+FFFD: server output is shown in errors and logs, never dropped.
    var utf8Text: String {
        // swiftlint:disable:next optional_data_string_conversion - lossy on purpose: a chunk may end inside a character
        String(decoding: self, as: UTF8.self)
    }
}

/// JSON-RPC 2.0 framing shared by both transports. Types are KBMCPServer's `MCPValue`; nothing is copied from it.
enum MCPWire {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    /// A value as compact JSON with sorted keys.
    static func data(_ value: MCPValue) -> Data {
        (try? encoder.encode(value)) ?? Data("null".utf8)
    }

    /// `{"jsonrpc":"2.0","id":…,"method":…,"params":<params>}` on one line. `params` is spliced in as given, so a caller can
    /// pass bytes it did not build (a model's tool arguments) through untouched.
    static func envelope(id: Int?, method: String, params: Data?) -> Data {
        var out = Data(#"{"jsonrpc":"2.0""#.utf8)
        if let id { out.append(Data(#","id":\#(id)"#.utf8)) }
        out.append(Data(#","method":"#.utf8))
        out.append(data(.string(method)))
        if let params {
            out.append(Data(#","params":"#.utf8))
            out.append(params)
        }
        out.append(Data("}".utf8))
        return out
    }

    /// A JSON-RPC error reply to a request the server made of us (we implement none of them).
    static func methodNotFound(id: MCPValue) -> Data {
        data(["jsonrpc": "2.0", "id": id, "error": ["code": -32_601, "message": "Method not found"]])
    }

    /// What a message from the server is.
    enum Message {
        case response(id: Int, outcome: Result<MCPValue, WireFailure>)
        /// A request from the server to us (it has an id and a method).
        case request(id: MCPValue)
        case notification
    }

    struct WireFailure: Error {
        var code: Int
        var message: String
    }

    /// Classify a decoded message, or describe why it is not JSON-RPC.
    static func classify(_ value: MCPValue) -> (message: Message?, problem: String?) {
        guard let object = value.objectValue else { return (nil, "expected a JSON object, got \(summary(value))") }
        if let method = object["method"]?.stringValue, !method.isEmpty {
            if let id = object["id"], id != .null { return (.request(id: id), nil) }
            return (.notification, nil)
        }
        guard let id = object["id"]?.intValue else { return (nil, "no numeric \"id\" and no \"method\" in \(summary(value))") }
        if let error = object["error"]?.objectValue {
            let failure = WireFailure(code: error["code"]?.intValue ?? 0, message: error["message"]?.stringValue ?? "unknown error")
            return (.response(id: id, outcome: .failure(failure)), nil)
        }
        if let result = object["result"] { return (.response(id: id, outcome: .success(result)), nil) }
        return (nil, "response \(id) has neither \"result\" nor \"error\"")
    }

    static func summary(_ value: MCPValue, limit: Int = 120) -> String {
        let text = data(value).utf8Text
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    /// Parse one message from bytes.
    static func decode(_ data: Data) -> MCPValue? {
        try? JSONDecoder().decode(MCPValue.self, from: data)
    }
}

/// The directory of per-server logs and the file names in it.
public enum MCPServerLog {
    /// `<directory>/<server>.log`, the server's name made safe for a file name.
    public static func url(directory: URL, server: String) -> URL {
        directory.appendingPathComponent(fileSafe(server) + ".log")
    }

    static func fileSafe(_ name: String) -> String {
        let mapped = name.map { character -> Character in
            character.isLetter || character.isNumber || character == "-" || character == "_" || character == "." ? character : "_"
        }
        let text = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return text.isEmpty ? "server" : String(text.prefix(80))
    }
}
