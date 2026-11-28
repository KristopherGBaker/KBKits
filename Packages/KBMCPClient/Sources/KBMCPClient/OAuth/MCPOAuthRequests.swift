import Foundation
import Synchronization

/// Every secret an authorization has seen (access and refresh tokens, client secrets), shared with its guarded HTTP.
final class MCPKnownSecrets: Sendable {
    private let values = Mutex<Set<String>>([])

    var all: [String] { Array(values.withLock { $0 }) }

    func add(_ secrets: [String]) {
        values.withLock { $0.formUnion(secrets.filter { !$0.isEmpty }) }
    }

    /// Whether `url` holds one of the secrets, as written or percent-decoded (its path, query or anywhere else).
    func appear(in url: URL) -> Bool {
        let written = url.absoluteString
        let decoded = written.removingPercentEncoding ?? written
        return values.withLock { secrets in secrets.contains { written.contains($0) || decoded.contains($0) } }
    }
}

/// The authorization's HTTP: refuses, unsent, any request whose URL holds a known token or client secret, so a server that
/// names a metadata URL carrying one (or any other path to one) never sends a secret in a URL.
struct MCPSecretGuardedHTTP: MCPAuthHTTP {
    let base: any MCPAuthHTTP
    let secrets: MCPKnownSecrets

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let url = request.url, secrets.appear(in: url) {
            throw MCPOAuthFailure(reason: "a request to \(url.host() ?? "a server") would have put a token or secret in its URL; it was not sent")
        }
        return try await base.send(request)
    }
}

/// The client a sign-in uses and the redirect it listens on.
struct MCPOAuthClientChoice {
    var id: String
    var secret: String?
    /// How the secret goes to the token endpoint; nil picks `client_secret_basic`.
    var method: String?
    /// The person's own client, pinned to the issuer on success.
    var pin = false
}

/// A started sign-in's client, its listener and the redirect URI sent (byte for byte the same on both requests).
struct MCPOAuthSignInPlan {
    var client: MCPOAuthClientChoice
    var listening: any MCPRedirectListening
    var redirect: String
}

/// A validated token response.
struct MCPOAuthTokenResponse {
    var accessToken: String
    var refreshToken: String?
    var expiresIn: Int?
    var scopes: [String]?
}

/// The token and registration requests of the flow, and the validation of their answers: no state of their own.
enum MCPOAuthRequests {
    static func words(_ text: String?) -> [String] {
        (text ?? "").split(separator: " ").map(String.init)
    }

    /// Start the redirect listener by `policy` (a port in use is said as such, naming the port); its page names `displayName`.
    static func listen(
        _ receiver: (any MCPRedirectReceiver)?, _ policy: MCPRedirectPortPolicy, displayName: String
    ) async throws -> any MCPRedirectListening {
        guard let receiver else { throw MCPOAuthFailure(reason: "this app cannot receive the sign-in redirect") }
        do {
            return try await receiver.start(policy, displayName: displayName)
        } catch let error as MCPRedirectError {
            throw MCPOAuthFailure(reason: error.errorDescription ?? "the sign-in redirect could not be received")
        } catch {
            throw MCPOAuthFailure(reason: "the sign-in redirect could not be received: \(error.localizedDescription)")
        }
    }

    /// The redirect's checks, in order: `state`, then `iss` (RFC 9207), and only then its `error`; the `code` when they pass.
    static func check(_ callback: MCPRedirectCallback, state: String, metadata: MCPAuthServerMetadata) throws -> String {
        guard let returned = callback.state, returned == state else {
            throw MCPOAuthFailure(reason: "the sign-in response does not belong to this sign-in (its state does not match)")
        }
        switch (metadata.issParameterSupported, callback.iss) {
        case let (_, iss?) where iss != metadata.issuer:
            // The response's own text is not shown: it did not come from the expected server.
            throw MCPOAuthFailure(
                reason: "the sign-in response came from an authorization server other than \(metadata.issuer) (iss mismatch)"
            )
        case (true, nil):
            throw MCPOAuthFailure(reason: "the sign-in response has no iss, which \(metadata.issuer) promised to send")
        default:
            break
        }
        if let error = callback.error {
            let detail = callback.errorDescription.map { " (\($0))" } ?? ""
            throw MCPOAuthFailure(reason: "the authorization server refused: \(error)\(detail)")
        }
        guard let code = callback.code, !code.isEmpty else { throw MCPOAuthFailure(reason: "the sign-in response has no code") }
        return code
    }

    /// The scopes to ask for: for a step-up the granted ones and the ones asked for, else the challenge's, else the resource's
    /// `scopes_supported`, else none. `offline_access` is asked for only when the authorization server lists it, whichever of
    /// those named it (and then always).
    static func scopes(
        stepUp: (granted: [String], asked: [String])?, challenge: String?, resource: MCPProtectedResource, metadata: MCPAuthServerMetadata
    ) -> [String] {
        var scopes: [String]
        if let stepUp {
            scopes = stepUp.granted
            for scope in stepUp.asked where !scopes.contains(scope) { scopes.append(scope) }
        } else if !words(challenge).isEmpty {
            scopes = words(challenge)
        } else {
            scopes = resource.scopesSupported
        }
        let offline = "offline_access"
        scopes.removeAll { $0 == offline }
        if metadata.scopesSupported.contains(offline) { scopes.append(offline) }
        return scopes
    }

    /// How a client with `secret` authenticates, by the metadata's `token_endpoint_auth_methods_supported`:
    /// `client_secret_basic` unless only `client_secret_post` is listed; `none` without a secret.
    static func authMethod(_ secret: String?, _ supported: [String]?) -> String {
        guard secret != nil else { return "none" }
        guard let supported, !supported.contains("client_secret_basic") else { return "client_secret_basic" }
        return supported.contains("client_secret_post") ? "client_secret_post" : "client_secret_basic"
    }

    /// POST a token request to `endpoint` with the client's authentication, and validate the answer.
    static func token(
        _ endpoint: String, pairs: [(String, String)], client: MCPOAuthClientChoice, http: any MCPAuthHTTP
    ) async throws -> MCPOAuthTokenResponse {
        guard let url = URL(string: endpoint) else { throw MCPOAuthFailure(reason: "the token endpoint \(endpoint) is not a URL") }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body = pairs
        let method = client.secret == nil ? "none" : client.method ?? "client_secret_basic"
        if let secret = client.secret, method == "client_secret_basic" {
            let credentials = "\(MCPOAuthWire.percentEncode(client.id)):\(MCPOAuthWire.percentEncode(secret))"
            request.setValue("Basic \(Data(credentials.utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        } else if let secret = client.secret, method == "client_secret_post" {
            body += [("client_id", client.id), ("client_secret", secret)]
        } else {
            body.append(("client_id", client.id))
        }
        request.httpBody = Data(MCPOAuthWire.form(body).utf8)
        let (data, response) = try await send(request, http: http)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard response.statusCode == 200 else {
            throw MCPOAuthFailure(
                reason: "the authorization server refused the token request: " + describeError(object, status: response.statusCode)
            )
        }
        guard let object else { throw MCPOAuthFailure(reason: "the token response is not a JSON object") }
        return try validateTokenResponse(object)
    }

    /// Dynamic client registration (RFC 7591) as a native public client with `redirect`, named by `identity`.
    static func register(
        at endpoint: String, issuer: String, redirect: String, identity: MCPClientIdentity, http: any MCPAuthHTTP
    ) async throws -> MCPOAuthRegistration {
        guard let url = URL(string: endpoint) else { throw MCPOAuthFailure(reason: "the registration endpoint \(endpoint) is not a URL") }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body: [String: Any] = [
            "redirect_uris": [redirect], "token_endpoint_auth_method": "none",
            "grant_types": MCPClientMetadataDocument.grantTypes, "response_types": MCPClientMetadataDocument.responseTypes,
            "application_type": MCPClientMetadataDocument.applicationType, "client_name": identity.registrationClientName
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let (data, response) = try await send(request, http: http)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(response.statusCode), let clientID = object?["client_id"] as? String, !clientID.isEmpty else {
            throw MCPOAuthFailure(
                reason: "the authorization server refused to register \(identity.displayName): "
                    + describeError(object, status: response.statusCode)
            )
        }
        let secret = (object?["client_secret"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return MCPOAuthRegistration(
            kind: .dynamic, issuer: issuer, clientID: clientID, clientSecret: secret, redirectURI: redirect,
            tokenEndpointAuthMethod: object?["token_endpoint_auth_method"] as? String
        )
    }

    /// A token response's fields, or why it cannot be used: a nonempty `access_token`, `token_type` Bearer, a positive integer
    /// `expires_in` when there is one, a nonempty `refresh_token` when there is one.
    static func validateTokenResponse(_ object: [String: Any]) throws -> MCPOAuthTokenResponse {
        guard let access = object["access_token"] as? String, !access.isEmpty else {
            throw MCPOAuthFailure(reason: "the token response has no access token")
        }
        guard let type = object["token_type"] as? String, type.lowercased() == "bearer" else {
            throw MCPOAuthFailure(reason: "the token response is not a Bearer token")
        }
        var expiresIn: Int?
        if let value = object["expires_in"] {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue > 0,
                  number.doubleValue == number.doubleValue.rounded(), number.doubleValue < Double(Int32.max) else {
                throw MCPOAuthFailure(reason: "the token response's expires_in is not a positive number of seconds")
            }
            expiresIn = number.intValue
        }
        var refresh: String?
        if let value = object["refresh_token"] {
            guard let text = value as? String, !text.isEmpty else {
                throw MCPOAuthFailure(reason: "the token response's refresh token is empty")
            }
            refresh = text
        }
        let scopes = (object["scope"] as? String).map { words($0) }
        return MCPOAuthTokenResponse(accessToken: access, refreshToken: refresh, expiresIn: expiresIn, scopes: scopes)
    }

    /// An OAuth error body's `error` and `error_description`, else its status.
    static func describeError(_ object: [String: Any]?, status: Int) -> String {
        guard let error = object?["error"] as? String else { return "HTTP \(status)" }
        let detail = (object?["error_description"] as? String).map { " (\($0))" } ?? ""
        return error + detail
    }

    /// Send `request`; a cancelled task throws, a transport failure is a failure naming the host.
    static func send(_ request: URLRequest, http: any MCPAuthHTTP) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await http.send(request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw MCPOAuthFailure(reason: "\(request.url?.host() ?? "the authorization server") could not be reached")
        }
    }
}
