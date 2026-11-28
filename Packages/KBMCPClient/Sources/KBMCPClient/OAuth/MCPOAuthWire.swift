import CryptoKit
import Foundation

/// A server's canonical URI (RFC 8707 / the MCP authorization spec): what its tokens are bound to and what `resource` says.
public enum MCPCanonicalURI {
    public struct Invalid: Error, Equatable, Sendable {
        public var reason: String
    }

    /// `text` with its scheme and host lowercased and a default port dropped; the path (and any query) kept as is. Throws for a
    /// URL that is not absolute, not http(s), has no host, or has a fragment.
    public static func canonical(_ text: String) throws -> String {
        guard let components = URLComponents(string: text), let scheme = components.scheme?.lowercased() else {
            throw Invalid(reason: "\"\(text)\" is not an absolute URL")
        }
        guard scheme == "http" || scheme == "https" else { throw Invalid(reason: "\"\(text)\" is not an http(s) URL") }
        guard let host = components.percentEncodedHost?.lowercased(), !host.isEmpty else {
            throw Invalid(reason: "\"\(text)\" has no host")
        }
        guard components.percentEncodedFragment == nil else { throw Invalid(reason: "\"\(text)\" has a fragment") }
        var result = "\(scheme)://\(host)"
        if let port = components.port, !(scheme == "http" && port == 80), !(scheme == "https" && port == 443) {
            result += ":\(port)"
        }
        result += components.percentEncodedPath
        if let query = components.percentEncodedQuery { result += "?\(query)" }
        return result
    }

    /// `scheme://host[:port]` of a canonical URI.
    static func origin(of canonical: String) -> String {
        guard let components = URLComponents(string: canonical), let scheme = components.scheme, let host = components.percentEncodedHost
        else { return canonical }
        return "\(scheme)://\(host)" + (components.port.map { ":\($0)" } ?? "")
    }
}

/// The parameters of a `WWW-Authenticate: Bearer …` challenge that the flow reads.
public struct MCPBearerChallenge: Sendable, Equatable {
    public var resourceMetadata: String?
    public var scope: String?
    public var error: String?

    public init(resourceMetadata: String? = nil, scope: String? = nil, error: String? = nil) {
        self.resourceMetadata = resourceMetadata
        self.scope = scope
        self.error = error
    }

    /// The Bearer challenge of a header value (other schemes ignored), nil when there is none. RFC 9110 §11.6.1: challenges
    /// and auth-params separated by commas, optional whitespace around `=` and the commas, a value that is a token or a
    /// quoted-string (with `\` escapes), scheme and parameter names in any letter case, the first of a repeated parameter
    /// kept. A token68 credential (another scheme's) is skipped. An explicitly empty value is kept as empty, not absent.
    public static func parse(_ header: String?) -> MCPBearerChallenge? {
        guard let header else { return nil }
        var reader = AuthParamReader(Array(header.unicodeScalars))
        var params: [String: String] = [:]
        var inBearer = false
        var sawBearer = false
        while reader.skipSeparators() {
            let name = reader.token()
            guard !name.isEmpty else {
                reader.skipOne()
                continue
            }
            reader.skipWhitespace()
            guard reader.take("=") else {
                // A new challenge's scheme name.
                inBearer = name.lowercased() == "bearer"
                sawBearer = sawBearer || inBearer
                continue
            }
            reader.skipWhitespace()
            let value: String
            if reader.peek == "\"" {
                value = reader.quotedString()
            } else {
                value = reader.token()
                // `name=` then `=`, a comma or the end: token68 padding (`abc==`), not a parameter.
                guard !value.isEmpty else {
                    reader.skipPadding()
                    continue
                }
            }
            if inBearer, params[name.lowercased()] == nil { params[name.lowercased()] = value }
        }
        guard sawBearer else { return nil }
        return MCPBearerChallenge(resourceMetadata: params["resource_metadata"], scope: params["scope"], error: params["error"])
    }
}

/// A cursor over a `WWW-Authenticate` value, by RFC 9110's grammar (tokens, quoted-strings, optional whitespace).
private struct AuthParamReader {
    private let scalars: [Unicode.Scalar]
    private var index = 0
    private static let tokenSymbols = Set("!#$%&'*+-.^_`|~".unicodeScalars)

    init(_ scalars: [Unicode.Scalar]) {
        self.scalars = scalars
    }

    var peek: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

    mutating func skipWhitespace() {
        while let scalar = peek, scalar == " " || scalar == "\t" { index += 1 }
    }

    /// Skip whitespace and commas; false at the end.
    mutating func skipSeparators() -> Bool {
        while let scalar = peek, scalar == " " || scalar == "\t" || scalar == "," { index += 1 }
        return peek != nil
    }

    mutating func skipOne() {
        index += 1
    }

    mutating func skipPadding() {
        while peek == "=" { index += 1 }
    }

    mutating func take(_ scalar: Unicode.Scalar) -> Bool {
        guard peek == scalar else { return false }
        index += 1
        return true
    }

    /// 1*tchar, or empty.
    mutating func token() -> String {
        var text = String.UnicodeScalarView()
        while let scalar = peek, scalar.isASCII, scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
            || Self.tokenSymbols.contains(scalar) {
            text.append(scalar)
            index += 1
        }
        return String(text)
    }

    /// A quoted-string at the cursor, unquoted and unescaped (an unterminated one runs to the end).
    mutating func quotedString() -> String {
        index += 1
        var text = String.UnicodeScalarView()
        while let scalar = peek, scalar != "\"" {
            if scalar == "\\", index + 1 < scalars.count { index += 1 }
            text.append(scalars[index])
            index += 1
        }
        index += 1
        return String(text)
    }
}

/// `application/x-www-form-urlencoded` and the random values of a flow.
enum MCPOAuthWire {
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Every character but the unreserved ones percent-encoded (a space as `%20`).
    static func percentEncode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? text
    }

    static func form(_ pairs: [(String, String)]) -> String {
        pairs.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&")
    }

    /// The pairs of a form body (tests and the fake read requests with it).
    static func parseForm(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let decode = { (part: Substring) in String(part).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(part) }
            let name = decode(parts[0])
            if result[name] == nil { result[name] = parts.count > 1 ? decode(parts[1]) : "" }
        }
        return result
    }

    /// `endpoint` with `pairs` added to its query.
    static func url(_ endpoint: String, adding pairs: [(String, String)]) -> URL? {
        guard var components = URLComponents(string: endpoint) else { return nil }
        let added = form(pairs)
        components.percentEncodedQuery = components.percentEncodedQuery.map { $0.isEmpty ? added : "\($0)&\(added)" } ?? added
        return components.url
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// `count` bytes from the system's cryptographic random source.
    static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// A PKCE code verifier: 64 unreserved characters (RFC 7636 allows 43 to 128).
    static func codeVerifier() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var generator = SystemRandomNumberGenerator()
        return String((0..<64).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] })
    }

    /// The S256 challenge of a verifier: base64url of its SHA-256, unpadded.
    static func codeChallenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// A `state`: 32 random bytes, base64url.
    static func state() -> String {
        base64URL(randomBytes(32))
    }
}
