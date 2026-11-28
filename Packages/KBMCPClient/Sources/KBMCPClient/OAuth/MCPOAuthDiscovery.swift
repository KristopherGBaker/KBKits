import Foundation

/// Why a step of the OAuth flow failed, in words for the server's status (redacted by the caller).
struct MCPOAuthFailure: Error, Equatable {
    var reason: String
}

/// A server's protected resource metadata (RFC 9728), validated.
struct MCPProtectedResource: Sendable, Equatable {
    /// Where it was read from.
    var url: String
    /// The canonical URI it names, equal to the server's.
    var resource: String
    /// The first of its `authorization_servers`: the issuer identifier to use, exactly as written.
    var authorizationServer: String
    var scopesSupported: [String]
}

/// An authorization server's metadata (RFC 8414 or OpenID Connect discovery), validated.
struct MCPAuthServerMetadata: Sendable, Equatable {
    var issuer: String
    var authorizationEndpoint: String
    var tokenEndpoint: String
    var registrationEndpoint: String?
    var scopesSupported: [String]
    /// RFC 9207's `authorization_response_iss_parameter_supported`.
    var issParameterSupported: Bool
    /// `client_id_metadata_document_supported`.
    var clientIDMetadataDocumentSupported: Bool
    /// `token_endpoint_auth_methods_supported`, when listed.
    var tokenEndpointAuthMethods: [String]?
}

/// Authorization server and protected resource discovery, as the MCP authorization spec orders it. A candidate URL that does
/// not answer 2xx (or cannot be reached) moves on to the next; one that answers 2xx with something invalid ends discovery, so
/// a bad document is never skipped over to a later one.
enum MCPOAuthDiscovery {
    /// The well-known protected resource metadata URLs of `canonical`, in order: the path-inserted one, then the root one.
    static func protectedResourceCandidates(_ canonical: String) -> [String] {
        let origin = MCPCanonicalURI.origin(of: canonical)
        let path = URLComponents(string: canonical)?.percentEncodedPath ?? ""
        let root = origin + "/.well-known/oauth-protected-resource"
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.isEmpty ? [root] : [root + trimmed, root]
    }

    /// The metadata URLs of the issuer `issuer`, in the spec's priority: for a path, RFC 8414 path-inserted, OpenID Connect
    /// path-inserted, OpenID Connect path-appended; for none, RFC 8414 then OpenID Connect.
    static func authorizationServerCandidates(_ issuer: String) -> [String] {
        let origin = MCPCanonicalURI.origin(of: issuer)
        var path = URLComponents(string: issuer)?.percentEncodedPath ?? ""
        if path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty {
            return [origin + "/.well-known/oauth-authorization-server", origin + "/.well-known/openid-configuration"]
        }
        return [
            origin + "/.well-known/oauth-authorization-server" + path,
            origin + "/.well-known/openid-configuration" + path,
            origin + path + "/.well-known/openid-configuration"
        ]
    }

    /// The protected resource metadata of the server at `canonical`: from the challenge's `resource_metadata` when it has one
    /// (and then only from there), else from the well-known URLs.
    static func protectedResource(
        canonical: String, challenge: MCPBearerChallenge?, http: any MCPAuthHTTP, note: @Sendable (String) -> Void
    ) async throws -> MCPProtectedResource {
        // Given at all, it is authoritative: an empty or unusable one fails, with no well-known fallback.
        if let header = challenge?.resourceMetadata {
            guard let url = URL(string: header), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                throw MCPOAuthFailure(reason: "the server's resource_metadata \"\(header)\" is not an http(s) URL")
            }
            note("OAuth: protected resource metadata from \(header)")
            switch try await fetch(url, http: http) {
            case let .document(object):
                return try validateResource(object, url: header, canonical: canonical)
            case let .unavailable(why):
                throw MCPOAuthFailure(reason: "its protected resource metadata at \(header) \(why)")
            case .invalidJSON:
                throw MCPOAuthFailure(reason: "its protected resource metadata at \(header) is not a JSON object")
            }
        }
        for candidate in protectedResourceCandidates(canonical) {
            guard let url = URL(string: candidate) else { continue }
            note("OAuth: protected resource metadata from \(candidate)")
            switch try await fetch(url, http: http) {
            case let .document(object):
                return try validateResource(object, url: candidate, canonical: canonical)
            case .unavailable:
                continue
            case .invalidJSON:
                throw MCPOAuthFailure(reason: "its protected resource metadata at \(candidate) is not a JSON object")
            }
        }
        throw MCPOAuthFailure(reason: "it asks for sign-in but publishes no protected resource metadata")
    }

    /// The metadata of the authorization server `issuer` (from the protected resource metadata), from the first candidate URL
    /// that answers.
    static func authorizationServer(
        _ issuer: String, http: any MCPAuthHTTP, note: @Sendable (String) -> Void
    ) async throws -> MCPAuthServerMetadata {
        for candidate in authorizationServerCandidates(issuer) {
            guard let url = URL(string: candidate) else { continue }
            note("OAuth: authorization server metadata from \(candidate)")
            switch try await fetch(url, http: http) {
            case let .document(object):
                return try validateAuthorizationServer(object, issuer: issuer, url: candidate)
            case .unavailable:
                continue
            case .invalidJSON:
                throw MCPOAuthFailure(reason: "the authorization server metadata at \(candidate) is not a JSON object")
            }
        }
        throw MCPOAuthFailure(reason: "no authorization server metadata was found for \(issuer)")
    }

    // MARK: - Validation

    static func validateResource(_ object: [String: Any], url: String, canonical: String) throws -> MCPProtectedResource {
        func invalid(_ why: String) -> MCPOAuthFailure { MCPOAuthFailure(reason: "its protected resource metadata at \(url) \(why)") }
        guard let resource = object["resource"] as? String else { throw invalid("has no \"resource\"") }
        guard (try? MCPCanonicalURI.canonical(resource)) == canonical else {
            throw invalid("is for \(resource), not \(canonical)")
        }
        guard let servers = object["authorization_servers"] as? [Any], !servers.isEmpty else {
            throw invalid("lists no authorization_servers")
        }
        guard let strings = servers as? [String], let first = strings.first else { throw invalid("has an authorization server that is not a string") }
        guard let parsed = URLComponents(string: first), parsed.scheme == "https", !(parsed.host ?? "").isEmpty, parsed.fragment == nil else {
            throw invalid("names the authorization server \(first), which is not an https URL")
        }
        return MCPProtectedResource(
            url: url, resource: canonical, authorizationServer: first, scopesSupported: object["scopes_supported"] as? [String] ?? []
        )
    }

    static func validateAuthorizationServer(_ object: [String: Any], issuer: String, url: String) throws -> MCPAuthServerMetadata {
        func invalid(_ why: String) -> MCPOAuthFailure { MCPOAuthFailure(reason: "the authorization server metadata at \(url) \(why)") }
        guard let stated = object["issuer"] as? String else { throw invalid("has no issuer") }
        guard stated == issuer else { throw invalid("names the issuer \(stated), not \(issuer)") }
        func https(_ key: String, required: Bool) throws -> String? {
            guard let value = object[key] else {
                if required { throw invalid("has no \(key)") }
                return nil
            }
            guard let text = value as? String, let components = URLComponents(string: text), components.scheme == "https",
                  !(components.host ?? "").isEmpty else {
                throw invalid("has a \(key) that is not an https URL")
            }
            return text
        }
        let authorization = try https("authorization_endpoint", required: true) ?? ""
        let token = try https("token_endpoint", required: true) ?? ""
        let registration = try https("registration_endpoint", required: false)
        guard let methods = object["code_challenge_methods_supported"] as? [String], methods.contains("S256") else {
            throw invalid("does not list S256 in code_challenge_methods_supported, so PKCE cannot be used")
        }
        return MCPAuthServerMetadata(
            issuer: stated, authorizationEndpoint: authorization, tokenEndpoint: token, registrationEndpoint: registration,
            scopesSupported: object["scopes_supported"] as? [String] ?? [],
            issParameterSupported: object["authorization_response_iss_parameter_supported"] as? Bool ?? false,
            clientIDMetadataDocumentSupported: object["client_id_metadata_document_supported"] as? Bool ?? false,
            tokenEndpointAuthMethods: object["token_endpoint_auth_methods_supported"] as? [String]
        )
    }

    // MARK: - Fetching

    enum Fetched {
        case document([String: Any])
        case unavailable(String)
        case invalidJSON
    }

    /// GET a metadata document. A cancelled task throws; a transport failure or a non-2xx status is `unavailable`.
    static func fetch(_ url: URL, http: any MCPAuthHTTP) async throws -> Fetched {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.send(request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            return .unavailable("could not be reached")
        }
        guard (200..<300).contains(response.statusCode) else { return .unavailable("answered HTTP \(response.statusCode)") }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .invalidJSON }
        return .document(object)
    }
}
