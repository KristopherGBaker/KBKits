import CryptoKit
import Foundation
import KBMCPClient

// In-process fakes for the OAuth client's tests: an HTTP world (`FakeOAuthWorld`, the `MCPAuthHTTP` the client is given) that
// routes each request to a fake authorization server and a fake OAuth-protected MCP server, records every request, and a
// redirect receiver that delivers the callback in-process. Nothing touches the network, a browser or the Keychain.

/// The HTTP the client sees: each URL (without its query) routed to a handler, every request recorded, anything else 404.
public final class FakeOAuthWorld: MCPAuthHTTP, @unchecked Sendable {
    // Unchecked: every access to the mutable state holds `lock`.
    public struct Request: Sendable {
        public var method: String
        public var url: URL
        public var headers: [String: String]
        public var body: Data

        public var text: String { String(bytes: body, encoding: .utf8) ?? "" }
        /// The URL without its query.
        public var endpoint: String { FakeOAuthWorld.endpoint(url) }
        public var authorization: String? { headers["authorization"] }
        public var form: [String: String] { FakeOAuthWorld.parseForm(text) }
        public var query: [String: String] { FakeOAuthWorld.query(url) }
    }

    public struct Response: Sendable {
        public var status: Int
        public var headers: [String: String]
        public var body: Data

        public init(status: Int = 200, headers: [String: String] = [:], body: Data = Data()) {
            self.status = status
            self.headers = headers
            self.body = body
        }

        public static func json(_ object: Any, status: Int = 200, headers: [String: String] = [:]) -> Response {
            var headers = headers
            headers["Content-Type"] = "application/json"
            let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
            return Response(status: status, headers: headers, body: body)
        }

        public static func text(_ text: String, status: Int = 200) -> Response {
            Response(status: status, headers: ["Content-Type": "text/plain"], body: Data(text.utf8))
        }

        public static let notFound = Response(status: 404, body: Data("not found".utf8))
    }

    public typealias Route = @Sendable (Request) -> Response

    private let lock = NSLock()
    private var routes: [String: Route] = [:]
    private var recorded: [Request] = []
    private var failing: [String: String] = [:]

    public init() {}

    /// Every request so far, in order.
    public var requests: [Request] { lock.withLock { recorded } }

    public func requests(to endpoint: String) -> [Request] {
        requests.filter { $0.endpoint == endpoint }
    }

    public func route(_ endpoint: String, _ handler: @escaping Route) {
        lock.withLock { routes[endpoint] = handler }
    }

    public func removeRoute(_ endpoint: String) {
        lock.withLock { routes[endpoint] = nil }
    }

    /// Requests to `endpoint` throw an error whose description is `description` (a transport failure that is not a URLError).
    public func fail(_ endpoint: String, with description: String) {
        lock.withLock { failing[endpoint] = description }
    }

    private var holding: Set<String> = []
    private var held: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Requests to `endpoint` are recorded but not answered until `release(endpoint)` (a response that lands late).
    public func hold(_ endpoint: String) {
        lock.withLock { _ = holding.insert(endpoint) }
    }

    /// Answer the held requests to `endpoint`, and the later ones at once.
    public func release(_ endpoint: String) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding.remove(endpoint)
            return held.removeValue(forKey: endpoint) ?? []
        }
        for continuation in waiting { continuation.resume() }
    }

    private func waitIfHeld(_ endpoint: String) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let wait = lock.withLock { () -> Bool in
                guard holding.contains(endpoint) else { return false }
                held[endpoint, default: []].append(continuation)
                return true
            }
            if !wait { continuation.resume() }
        }
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value }
        let recordedRequest = Request(method: request.httpMethod ?? "GET", url: url, headers: headers, body: request.httpBody ?? Data())
        let (handler, failure) = lock.withLock { () -> (Route?, String?) in
            recorded.append(recordedRequest)
            return (routes[Self.endpoint(url)], failing[Self.endpoint(url)])
        }
        if let failure { throw FakeTransportFailure(description: failure) }
        await waitIfHeld(Self.endpoint(url))
        let response = handler?(recordedRequest) ?? .notFound
        guard let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers) else {
            throw URLError(.badServerResponse)
        }
        return (response.body, http)
    }

    public struct FakeTransportFailure: Error, CustomStringConvertible, LocalizedError {
        public var description: String
        public var errorDescription: String? { description }
    }

    /// The URL without its query or fragment, its scheme and host lowercased and a default port dropped (as a server sees it).
    public static func endpoint(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        components.query = nil
        components.fragment = nil
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if (components.scheme == "https" && components.port == 443) || (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        return components.string ?? url.absoluteString
    }

    public static func query(_ url: URL) -> [String: String] {
        var result: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] where result[item.name] == nil {
            result[item.name] = item.value ?? ""
        }
        return result
    }

    public static func parseForm(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let decode = { (part: Substring) in String(part).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(part) }
            let name = decode(parts[0])
            if result[name] == nil { result[name] = parts.count > 1 ? decode(parts[1]) : "" }
        }
        return result
    }

    public static func json(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// A fake authorization server: metadata at the URLs it is told, an authorization endpoint (`authorize`, which the fake opener
/// calls), a token endpoint enforcing PKCE, the client, the redirect URI and `resource`, single-use codes and client
/// authentication, and a registration endpoint.
public final class FakeAuthorizationServer: @unchecked Sendable {
    // Unchecked: every access to `options` and the issued state holds `lock`.
    public enum IssMode: Sendable, Equatable {
        case match
        case absent
        case value(String)
    }

    public struct Client: Sendable {
        public var secret: String?
        public var redirectURIs: [String]

        public init(secret: String? = nil, redirectURIs: [String] = []) {
            self.secret = secret
            self.redirectURIs = redirectURIs
        }
    }

    public struct Options: @unchecked Sendable {
        // Unchecked: `metadataOverrides` holds JSON values only.
        public var issuer: String
        /// The metadata URLs that answer (the others 404); nil: the first RFC 8414 candidate.
        public var metadataURLs: [String]?
        /// Merged over the metadata (a value of `NSNull()` removes the key).
        public var metadataOverrides: [String: Any] = [:]
        public var cimd = false
        /// The Client ID Metadata Document URL it accepts as a client (with `cimd`): the test identity's unless a test names
        /// another app's.
        public var cimdClientID = MCPClientIdentity.test.clientIDMetadataDocumentURL
        public var registration = true
        public var issSupported = false
        public var issMode = IssMode.match
        public var scopesSupported: [String] = []
        public var clients: [String: Client] = [:]
        /// Compare a registered client's redirect URI byte for byte (at authorization and at token).
        public var exactRedirect = false
        /// An error callback instead of a code.
        public var callbackError: (error: String, description: String?)?
        /// The code grant's answer, instead of tokens.
        public var tokenOverride: Response?
        /// The refresh grant's answer, instead of tokens.
        public var refreshOverride: Response?
        public var rotateRefresh = false
        public var expiresIn: Int? = 3600
        public var issueRefresh = true
        public var registrationError: Response?
        /// What its dynamically registered client ids start with (`dcr-1`, `dcr-2`…).
        public var registrationPrefix = "dcr"
        /// The access, refresh and rotated-refresh values to issue, in order, before the numbered ones.
        public var accessValues: [String] = []
        public var refreshValues: [String] = []
        public var tokenEndpointAuthMethods: [String]?

        public init(issuer: String = "https://auth.example") {
            self.issuer = issuer
        }
    }

    public typealias Response = FakeOAuthWorld.Response

    private struct Code {
        var clientID: String
        var redirectURI: String
        var challenge: String
        var resource: String
        var scopes: [String]
        var used = false
    }

    private let lock = NSLock()
    private var current: Options
    private var codes: [String: Code] = [:]
    private var refreshTokens: [String: FakeRefreshGrant] = [:]
    private var counter = 0
    private var registered: [String: Client] = [:]
    public let ledger: FakeTokenLedger
    public let world: FakeOAuthWorld

    public var options: Options {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    public var issuer: String { options.issuer }
    public var origin: String {
        let components = URLComponents(string: issuer)
        return "\(components?.scheme ?? "https")://\(components?.host ?? "")"
    }

    public var authorizationEndpoint: String { origin + "/authorize" }
    public var tokenEndpoint: String { origin + "/token" }
    public var registrationEndpoint: String { origin + "/register" }

    /// The authorization requests it was sent (through the fake opener).
    public private(set) var authorizations: [URL] {
        get { lock.withLock { authorizationLog } }
        set { lock.withLock { authorizationLog = newValue } }
    }

    private var authorizationLog: [URL] = []

    public init(world: FakeOAuthWorld, ledger: FakeTokenLedger, options: Options = Options()) {
        self.world = world
        self.ledger = ledger
        current = options
        install()
    }

    /// The metadata URL candidates of an issuer, in the spec's order.
    public static func candidates(_ issuer: String) -> [String] {
        let components = URLComponents(string: issuer)
        let origin = "\(components?.scheme ?? "https")://\(components?.host ?? "")"
        var path = components?.percentEncodedPath ?? ""
        if path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty { return [origin + "/.well-known/oauth-authorization-server", origin + "/.well-known/openid-configuration"] }
        return [
            origin + "/.well-known/oauth-authorization-server" + path, origin + "/.well-known/openid-configuration" + path,
            origin + path + "/.well-known/openid-configuration"
        ]
    }

    /// Put the routes in the world again (after its options changed which metadata URLs answer).
    public func install() {
        let options = options
        for candidate in Self.candidates(options.issuer) { world.removeRoute(candidate) }
        for url in options.metadataURLs ?? [Self.candidates(options.issuer)[0]] {
            world.route(url) { [weak self] _ in self?.metadataResponse() ?? .notFound }
        }
        world.route(tokenEndpoint) { [weak self] request in self?.token(request) ?? .notFound }
        world.route(registrationEndpoint) { [weak self] request in self?.register(request) ?? .notFound }
    }

    public var metadata: [String: Any] {
        let options = options
        var metadata: [String: Any] = [
            "issuer": options.issuer, "authorization_endpoint": authorizationEndpoint, "token_endpoint": tokenEndpoint,
            "code_challenge_methods_supported": ["S256"], "response_types_supported": ["code"]
        ]
        if options.registration { metadata["registration_endpoint"] = registrationEndpoint }
        if options.cimd { metadata["client_id_metadata_document_supported"] = true }
        if options.issSupported { metadata["authorization_response_iss_parameter_supported"] = true }
        if !options.scopesSupported.isEmpty { metadata["scopes_supported"] = options.scopesSupported }
        if let methods = options.tokenEndpointAuthMethods { metadata["token_endpoint_auth_methods_supported"] = methods }
        for (key, value) in options.metadataOverrides {
            if value is NSNull { metadata[key] = nil } else { metadata[key] = value }
        }
        return metadata
    }

    private func metadataResponse() -> Response {
        .json(metadata)
    }

    private func next() -> Int {
        lock.withLock {
            counter += 1
            return counter
        }
    }

    private func known(_ clientID: String) -> Client? {
        let options = options
        if let client = options.clients[clientID] { return client }
        if let client = lock.withLock({ registered[clientID] }) { return client }
        if options.cimd, clientID == options.cimdClientID {
            return Client(redirectURIs: [MCPClientMetadataDocument.redirectURI])
        }
        return nil
    }

    private func redirectAllowed(_ redirect: String, for client: Client) -> Bool {
        guard options.exactRedirect else { return true }
        return client.redirectURIs.contains(redirect)
    }

    /// The authorization endpoint: the query of the callback it sends back to the request's redirect URI (nil: the request
    /// is not one, and no redirect may be made).
    public func authorize(_ url: URL) -> (redirect: String, query: [String: String])? {
        lock.withLock { authorizationLog.append(url) }
        let query = FakeOAuthWorld.query(url)
        let options = options
        guard let redirect = query["redirect_uri"] else { return nil }
        var callback: [String: String] = [:]
        if let state = query["state"] { callback["state"] = state }
        switch options.issMode {
        case .match: callback["iss"] = options.issuer
        case .absent: break
        case let .value(value): callback["iss"] = value
        }
        guard let clientID = query["client_id"], let client = known(clientID), redirectAllowed(redirect, for: client),
              query["response_type"] == "code", query["code_challenge_method"] == "S256", let challenge = query["code_challenge"] else {
            callback["error"] = "invalid_request"
            return (redirect, callback)
        }
        if let error = options.callbackError {
            callback["error"] = error.error
            if let description = error.description { callback["error_description"] = description }
            return (redirect, callback)
        }
        let code = "code-\(next())"
        let scopes = (query["scope"] ?? "").split(separator: " ").map(String.init)
        lock.withLock {
            codes[code] = Code(clientID: clientID, redirectURI: redirect, challenge: challenge, resource: query["resource"] ?? "", scopes: scopes)
        }
        callback["code"] = code
        return (redirect, callback)
    }

    /// The client a token request authenticates as: Basic credentials, else the form's `client_id` (and `client_secret`).
    private func client(of request: FakeOAuthWorld.Request) -> (id: String, secret: String?)? {
        if let header = request.authorization, header.hasPrefix("Basic "),
           let decoded = Data(base64Encoded: String(header.dropFirst(6))).flatMap({ String(bytes: $0, encoding: .utf8) }),
           let colon = decoded.firstIndex(of: ":") {
            let id = String(decoded[..<colon]).removingPercentEncoding ?? ""
            let secret = String(decoded[decoded.index(after: colon)...]).removingPercentEncoding
            return (id, secret)
        }
        guard let id = request.form["client_id"] else { return nil }
        return (id, request.form["client_secret"])
    }

    private func error(_ code: String, _ description: String? = nil) -> Response {
        var body = ["error": code]
        if let description { body["error_description"] = description }
        return .json(body, status: 400)
    }

    private func token(_ request: FakeOAuthWorld.Request) -> Response {
        let form = request.form
        let options = options
        guard let caller = client(of: request), let registeredClient = known(caller.id) else { return error("invalid_client") }
        if let secret = registeredClient.secret, caller.secret != secret { return error("invalid_client") }
        switch form["grant_type"] {
        case "authorization_code":
            guard let codeValue = form["code"], let code = lock.withLock({ codes[codeValue] }), !code.used else { return error("invalid_grant") }
            lock.withLock { codes[codeValue]?.used = true }
            guard code.clientID == caller.id, form["redirect_uri"] == code.redirectURI, form["resource"] == code.resource,
                  redirectAllowed(code.redirectURI, for: registeredClient) else {
                return error("invalid_request")
            }
            let challenge = Data(SHA256.hash(data: Data((form["code_verifier"] ?? "").utf8))).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            guard challenge == code.challenge else { return error("invalid_grant", "PKCE verification failed") }
            if let override = options.tokenOverride { return override }
            return issue(clientID: caller.id, resource: code.resource, scopes: code.scopes)
        case "refresh_token":
            if let override = options.refreshOverride { return override }
            guard let refresh = form["refresh_token"], let held = lock.withLock({ refreshTokens[refresh] }), held.clientID == caller.id,
                  form["resource"] == held.resource else {
                return error("invalid_grant")
            }
            if options.rotateRefresh { _ = lock.withLock { refreshTokens.removeValue(forKey: refresh) } }
            return issue(clientID: caller.id, resource: held.resource, scopes: held.scopes, refresh: options.rotateRefresh ? nil : refresh)
        default:
            return error("unsupported_grant_type")
        }
    }

    private func issue(clientID: String, resource: String, scopes: [String], refresh existing: String? = nil) -> Response {
        let number = next()
        let options = options
        let access = lock.withLock { () -> String in
            if !current.accessValues.isEmpty { return current.accessValues.removeFirst() }
            return "access-\(number)"
        }
        var body: [String: Any] = ["access_token": access, "token_type": "Bearer", "scope": scopes.joined(separator: " ")]
        if let expiresIn = options.expiresIn { body["expires_in"] = expiresIn }
        ledger.issue(access, FakeTokenLedger.Grant(resource: resource, scopes: scopes, issuer: options.issuer))
        if options.issueRefresh {
            let refresh = existing ?? lock.withLock { () -> String in
                if !current.refreshValues.isEmpty { return current.refreshValues.removeFirst() }
                return "refresh-\(number)"
            }
            lock.withLock { refreshTokens[refresh] = FakeRefreshGrant(clientID: clientID, resource: resource, scopes: scopes) }
            body["refresh_token"] = refresh
        }
        return .json(body)
    }

    private func register(_ request: FakeOAuthWorld.Request) -> Response {
        if let failure = options.registrationError { return failure }
        let body = FakeOAuthWorld.json(request.body) ?? [:]
        let redirects = body["redirect_uris"] as? [String] ?? []
        let id = "\(options.registrationPrefix)-\(next())"
        lock.withLock { registered[id] = Client(redirectURIs: redirects) }
        return .json(["client_id": id, "redirect_uris": redirects, "token_endpoint_auth_method": "none"], status: 201)
    }
}

/// A fake MCP server behind OAuth: its protected resource metadata, and JSON-RPC that answers only a bearer the ledger issued
/// for its resource (401 with its challenge otherwise), with scripted tool behavior.
public final class FakeOAuthMCPServer: @unchecked Sendable {
    // Unchecked: every access to `options` holds `lock`.
    public struct Options: Sendable {
        public var url: String
        /// The `resource_metadata` the 401 names (nil: none, so the well-known URLs are read).
        public var resourceMetadataURL: String?
        /// Where the protected resource metadata is served (nil: the header's URL, else the path-inserted well-known one).
        public var prmURLs: [String]?
        public var authorizationServers: [String]
        public var scopesSupported: [String] = []
        /// The 401 challenge's `scope`.
        public var challengeScope: String?
        /// The 401's `WWW-Authenticate` exactly as given, instead of the one built from the fields above.
        public var rawChallenge: String?
        public var tools = ["search"]
        /// Tool → the scope it needs (403 `insufficient_scope` naming it otherwise).
        public var toolScopes: [String: String] = [:]
        /// Every request answered 401.
        public var alwaysUnauthorized = false
        /// Every request answered with a plain 403.
        public var plainForbidden = false
        /// `tools/call` answered with this text.
        public var callText: String?
        /// `tools/call` answered HTTP 500 with this body.
        public var callErrorBody: String?
        /// `tools/call`'s `content`, as raw JSON (an array).
        public var callContentJSON: String?
        /// Every request answered 307 to this URL.
        public var redirectTo: String?

        public init(url: String = "https://mcp.example/tools/mcp", authorizationServers: [String] = ["https://auth.example"]) {
            self.url = url
            self.authorizationServers = authorizationServers
        }
    }

    private let lock = NSLock()
    private var current: Options
    public let ledger: FakeTokenLedger
    public let world: FakeOAuthWorld

    public var options: Options {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    public init(world: FakeOAuthWorld, ledger: FakeTokenLedger, options: Options = Options()) {
        self.world = world
        self.ledger = ledger
        current = options
        install()
    }

    /// The one skill it serves (SEP-2640), behind the same bearer check as its tools.
    public static let skillURI = "skill://docs-guide/SKILL.md"
    public static let skillText = "---\nname: docs-guide\ndescription: The docs guide.\n---\nOAUTH-SKILL-MARKER"
    static var skillEntry: [String: Any] {
        [
            "uri": skillURI, "frontmatter": ["name": "docs-guide", "description": "The docs guide."],
            "resources": [FakeSkillCatalog.manifestEntry(skillURI, Data(skillText.utf8))]
        ]
    }

    public var defaultPRMURL: String {
        let components = URLComponents(string: options.url)
        return "\(components?.scheme ?? "https")://\(components?.host ?? "")/.well-known/oauth-protected-resource\(components?.path ?? "")"
    }

    public func install() {
        let options = options
        world.route(options.url) { [weak self] request in self?.rpc(request) ?? .notFound }
        for url in options.prmURLs ?? [options.resourceMetadataURL ?? defaultPRMURL] {
            world.route(url) { [weak self] _ in self?.prm() ?? .notFound }
        }
    }

    public var prmDocument: [String: Any] {
        let options = options
        var document: [String: Any] = ["resource": options.url, "authorization_servers": options.authorizationServers]
        if !options.scopesSupported.isEmpty { document["scopes_supported"] = options.scopesSupported }
        return document
    }

    private func prm() -> FakeOAuthWorld.Response {
        .json(prmDocument)
    }

    private func challenge(error: String? = nil, scope: String? = nil) -> String {
        let options = options
        var parts: [String] = []
        if let error { parts.append("error=\"\(error)\"") }
        if let scope { parts.append("scope=\"\(scope)\"") }
        if let metadata = options.resourceMetadataURL { parts.append("resource_metadata=\"\(metadata)\"") }
        return parts.isEmpty ? "Bearer realm=\"mcp\"" : "Bearer realm=\"mcp\", " + parts.joined(separator: ", ")
    }

    private func rpc(_ request: FakeOAuthWorld.Request) -> FakeOAuthWorld.Response {
        let options = options
        if let target = options.redirectTo { return FakeOAuthWorld.Response(status: 307, headers: ["Location": target]) }
        let unauthorized = FakeOAuthWorld.Response(
            status: 401, headers: ["WWW-Authenticate": options.rawChallenge ?? challenge(scope: options.challengeScope)],
            body: Data("unauthorized".utf8)
        )
        if options.alwaysUnauthorized { return unauthorized }
        guard let header = request.authorization, header.hasPrefix("Bearer "),
              let grant = ledger.grant(String(header.dropFirst(7))), grant.resource == options.url else {
            return unauthorized
        }
        if options.plainForbidden { return FakeOAuthWorld.Response(status: 403, body: Data("forbidden".utf8)) }
        let message = FakeOAuthWorld.json(request.body) ?? [:]
        guard let id = message["id"] else { return FakeOAuthWorld.Response(status: 202) }
        let method = message["method"] as? String ?? ""
        func result(_ value: Any) -> FakeOAuthWorld.Response { .json(["jsonrpc": "2.0", "id": id, "result": value]) }
        switch method {
        case "initialize":
            return result([
                "protocolVersion": "2025-06-18",
                "capabilities": ["tools": [:], "resources": [:], "extensions": ["io.modelcontextprotocol/skills": ["directoryRead": true]]],
                "serverInfo": ["name": "oauth-fake", "version": "1"]
            ])
        case "resources/list":
            return result(["resources": [["uri": Self.skillURI, "name": "SKILL.md", "mimeType": "text/markdown"]]])
        case "resources/read":
            return result(["contents": [["uri": Self.skillURI, "mimeType": "text/markdown", "text": Self.skillText]]])
        case "skills/list":
            return result(["skills": [Self.skillEntry]])
        case "skills/get":
            return result(["skill": Self.skillEntry])
        case "resources/directory/read":
            return result(["resources": [["uri": Self.skillURI, "name": "SKILL.md", "mimeType": "text/markdown"]]])
        case "tools/list":
            return result(["tools": options.tools.map { ["name": $0, "description": "The \($0) tool.", "inputSchema": ["type": "object"]] }])
        case "tools/call":
            let name = (message["params"] as? [String: Any])?["name"] as? String ?? ""
            if let needed = options.toolScopes[name], !grant.scopes.contains(needed) {
                return FakeOAuthWorld.Response(
                    status: 403, headers: ["WWW-Authenticate": challenge(error: "insufficient_scope", scope: needed)],
                    body: Data("insufficient scope".utf8)
                )
            }
            if let body = options.callErrorBody { return .text(body, status: 500) }
            if let raw = options.callContentJSON, let content = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) {
                return result(["content": content])
            }
            return result(["content": [["type": "text", "text": options.callText ?? "called \(name)"]]])
        default:
            return .json(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "no method \(method)"]])
        }
    }
}

/// A world with one fake authorization server, one fake OAuth MCP server, a fake receiver and the opener that ties them:
/// opening the authorization URL runs the fake authorization endpoint and delivers its callback to the latest listener
/// (unless `holdCallbacks`, when `releaseCallback()` does).
public final class FakeOAuthFixture: @unchecked Sendable {
    // Unchecked: every access to the held callback holds `lock`.
    public let world = FakeOAuthWorld()
    public let ledger = FakeTokenLedger()
    public let authServer: FakeAuthorizationServer
    public let mcp: FakeOAuthMCPServer
    public let receiver = FakeRedirectReceiver()
    private let lock = NSLock()
    private var opened: [URL] = []
    private var held: (listener: FakeRedirectListening, query: [String: String])?
    public var holdCallbacks = false
    /// How the callback reaches the redirect URI (the real listener's test GETs it); nil: the fake receiver's listener.
    public var deliverOverHTTP: (@Sendable (URL) async -> Void)?

    public init(as options: FakeAuthorizationServer.Options = .init(), mcp mcpOptions: FakeOAuthMCPServer.Options = .init()) {
        authServer = FakeAuthorizationServer(world: world, ledger: ledger, options: options)
        mcp = FakeOAuthMCPServer(world: world, ledger: ledger, options: mcpOptions)
    }

    /// The URLs the opener was asked to open.
    public var openedURLs: [URL] { lock.withLock { opened } }

    private var others: [FakeAuthorizationServer] = []

    /// Another authorization server in the same world (the opener sends its authorization requests to it by host).
    @discardableResult
    public func addAuthorizationServer(_ options: FakeAuthorizationServer.Options) -> FakeAuthorizationServer {
        let server = FakeAuthorizationServer(world: world, ledger: ledger, options: options)
        lock.withLock { others.append(server) }
        return server
    }

    private func server(for url: URL) -> FakeAuthorizationServer {
        let candidates = [authServer] + lock.withLock { others }
        return candidates.first { URLComponents(string: $0.authorizationEndpoint)?.host == url.host() } ?? authServer
    }

    public var opener: MCPURLOpener {
        { [self] url in
            lock.withLock { opened.append(url) }
            guard let (redirect, query) = server(for: url).authorize(url) else { return true }
            if let deliverOverHTTP, var components = URLComponents(string: redirect) {
                components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
                if let target = components.url { await deliverOverHTTP(target) }
                return true
            }
            guard let listener = receiver.listeners.last(where: { $0.redirectURI == redirect }) ?? receiver.latest else { return true }
            if holdCallbacks {
                lock.withLock { held = (listener, query) }
            } else {
                listener.deliver(query)
            }
            return true
        }
    }

    /// Deliver the callback held back by `holdCallbacks`.
    public func releaseCallback() {
        let pending = lock.withLock { () -> (listener: FakeRedirectListening, query: [String: String])? in
            defer { held = nil }
            return held
        }
        pending?.listener.deliver(pending?.query ?? [:])
    }

    /// Requests to anything of the authorization server's (metadata, authorize, token, registration).
    public var authServerRequests: [FakeOAuthWorld.Request] {
        world.requests.filter { $0.url.host() == URLComponents(string: authServer.issuer)?.host }
    }

    public var tokenRequests: [FakeOAuthWorld.Request] { world.requests(to: authServer.tokenEndpoint) }
    public var registrationRequests: [FakeOAuthWorld.Request] { world.requests(to: authServer.registrationEndpoint) }
    public var mcpRequests: [FakeOAuthWorld.Request] { world.requests(to: mcp.options.url) }
}
