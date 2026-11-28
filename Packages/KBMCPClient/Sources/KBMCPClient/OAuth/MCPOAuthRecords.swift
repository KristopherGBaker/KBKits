import Foundation

/// A server's tokens, as kept in its `tokens` item: what they are, and what they are bound to. The access token goes only to
/// `resource` (while `issuer` is the server's authorization server); the refresh token only to `tokenEndpoint`.
public struct MCPOAuthTokens: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var issuer: String
    /// The server's canonical URI the tokens were issued for (RFC 8707 `resource`).
    public var resource: String
    /// The issuer's validated token endpoint, for refreshing.
    public var tokenEndpoint: String
    public var scopes: [String]
    public var clientID: String
    /// How the client authenticated at the token endpoint, to refresh the same way.
    public var tokenEndpointAuthMethod: String?

    public init(
        accessToken: String, refreshToken: String?, expiresAt: Date?, issuer: String, resource: String, tokenEndpoint: String,
        scopes: [String], clientID: String
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.issuer = issuer
        self.resource = resource
        self.tokenEndpoint = tokenEndpoint
        self.scopes = scopes
        self.clientID = clientID
    }

    /// The secret values of the record (to hide from every text that leaves the app).
    var secrets: [String] { [accessToken] + (refreshToken.map { [$0] } ?? []) }

    static func decode(_ text: String?) -> MCPOAuthTokens? {
        text.flatMap { try? JSONDecoder.oauth.decode(MCPOAuthTokens.self, from: Data($0.utf8)) }
    }

    var encoded: String {
        (try? JSONEncoder.oauth.encode(self)).map(\.utf8Text) ?? ""
    }
}

extension MCPOAuthTokens {
    /// The tokens a sign-in's code grant brought, bound to `issuer`, `resource` and its token endpoint.
    init(
        _ response: MCPOAuthTokenResponse, issuer: String, resource: String, tokenEndpoint: String, requested: [String],
        client: MCPOAuthClientChoice, now: Date
    ) {
        self.init(
            accessToken: response.accessToken, refreshToken: response.refreshToken,
            expiresAt: response.expiresIn.map { now.addingTimeInterval(TimeInterval($0)) }, issuer: issuer, resource: resource,
            tokenEndpoint: tokenEndpoint, scopes: response.scopes ?? requested, clientID: client.id
        )
        tokenEndpointAuthMethod = client.method
    }

    /// These tokens after a refresh: the new values (the refresh token kept unless it rotated), the same bindings and client.
    func refreshed(by response: MCPOAuthTokenResponse, now: Date) -> MCPOAuthTokens {
        var tokens = self
        tokens.accessToken = response.accessToken
        tokens.refreshToken = response.refreshToken ?? refreshToken
        tokens.expiresAt = response.expiresIn.map { now.addingTimeInterval(TimeInterval($0)) }
        tokens.scopes = response.scopes ?? scopes
        return tokens
    }
}

/// A server's `registration` item: a dynamic client registration (its client, the issuer it is for and the redirect URI it
/// registered), or the issuer the person's own client was first used with (a pin: a different issuer later is refused).
public struct MCPOAuthRegistration: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case dynamic
        case pinned
    }

    public var kind: Kind
    public var issuer: String
    public var clientID: String
    public var clientSecret: String?
    public var redirectURI: String?
    public var tokenEndpointAuthMethod: String?

    public init(
        kind: Kind, issuer: String, clientID: String, clientSecret: String? = nil, redirectURI: String? = nil,
        tokenEndpointAuthMethod: String? = nil
    ) {
        self.kind = kind
        self.issuer = issuer
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.redirectURI = redirectURI
        self.tokenEndpointAuthMethod = tokenEndpointAuthMethod
    }

    static func decode(_ text: String?) -> MCPOAuthRegistration? {
        text.flatMap { try? JSONDecoder.oauth.decode(MCPOAuthRegistration.self, from: Data($0.utf8)) }
    }

    var encoded: String {
        (try? JSONEncoder.oauth.encode(self)).map(\.utf8Text) ?? ""
    }
}

/// The app's Client ID Metadata Document: the `client_id` an authorization server that supports them fetches. The app hosts
/// it, as a static file at its identity's `clientIDMetadataDocumentURL`; `json(for:)` renders it.
public enum MCPClientMetadataDocument {
    /// The redirect it registers, portless: the loopback listener's port varies (RFC 8252 §7.3).
    public static let redirectURI = "http://127.0.0.1/oauth/callback"
    public static let tokenEndpointAuthMethod = "none"
    public static let grantTypes = ["authorization_code", "refresh_token"]
    public static let responseTypes = ["code"]
    public static let applicationType = "native"

    /// The document for `identity`, as the app serves it at `identity.clientIDMetadataDocumentURL` (its `client_id`): the
    /// fields the sign-in's CIMD client relies on, with sorted keys.
    public static func json(for identity: MCPClientIdentity) -> Data {
        let document: [String: Any] = [
            "client_id": identity.clientIDMetadataDocumentURL, "client_name": identity.metadataDocumentClientName,
            "redirect_uris": [redirectURI], "token_endpoint_auth_method": tokenEndpointAuthMethod, "grant_types": grantTypes,
            "response_types": responseTypes, "application_type": applicationType
        ]
        return (try? JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
            ?? Data()
    }
}

extension JSONEncoder {
    static var oauth: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }
}

extension JSONDecoder {
    static var oauth: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
