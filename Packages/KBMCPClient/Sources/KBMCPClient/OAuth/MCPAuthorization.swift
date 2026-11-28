import Foundation
import Synchronization

/// The OAuth side of one streamable-HTTP server (the MCP authorization spec, 2026-07-28): its tokens, sent as a bearer only to
/// the resource and issuer they were issued for, refreshed once when they expire or are refused, and the sign-in that gets them.
///
/// Nothing reaches an authorization server until `signIn()`: a 401 only reads the server's own protected resource metadata
/// (so its status can say "Sign in required"). Sign-in is the authorization code flow with PKCE (S256), `state`, `resource`
/// (RFC 8707) and the RFC 9207 `iss` check, through the person's browser (`opener`) and a one-shot loopback redirect
/// (`receiver`). The client is the person's own (from the config), else the app's Client ID Metadata Document (its
/// `identity`) when the authorization server supports one, else a dynamic registration, kept per server and bound to the
/// issuer.
///
/// Every token value it sees is added to `knownSecrets` and hidden in the server's log; the caller hides them from statuses,
/// errors and results.
public actor MCPAuthorization {
    public nonisolated let server: String
    /// The server's canonical URI; nil when its URL cannot be one (`invalidURL` says why).
    public nonisolated let canonicalURI: String?
    /// Who the app is to authorization servers: its metadata document, its registration and the name its messages use.
    public nonisolated let identity: MCPClientIdentity
    nonisolated let invalidURL: String?
    /// The server's log, which the OAuth events go to.
    nonisolated let log: StderrLog
    /// How many step-up sign-ins a server gets (until Sign Out or a relaunch).
    public static let stepUpLimit = 2
    /// How long the browser has to come back.
    static let callbackTimeout: Duration = .seconds(300)

    private let client: MCPServerConfig.OAuthClient?
    private let http: any MCPAuthHTTP
    // Not private, here and below where marked: the store extension (`MCPAuthorization+Store.swift`) uses them.
    let store: any MCPTokenStore
    private let opener: MCPURLOpener?
    private let receiver: (any MCPRedirectReceiver)?
    private let now: @Sendable () -> Date

    nonisolated let mirror = Mutex(Mirror())
    struct Mirror {
        var signedIn = false
        var pinConflict = false
    }

    /// The tokens last read or written (the store extension's).
    var record: MCPOAuthTokens?
    private var resourceMetadata: MCPProtectedResource?
    private var challenge: MCPBearerChallenge?
    /// The issuer the server's protected resource metadata names now, once read.
    private var currentIssuer: String?
    /// The scopes a 403 `insufficient_scope` asked for, until the step-up sign-in.
    private var stepUpScopes: [String]?
    private var stepUps = 0
    /// Bumped by each sign-in and each cancel, so a late callback of an older one changes nothing (the store extension's).
    var generation = 0
    /// Bumped by Sign Out, `invalidate()` (removal, a rename, a new URL) and an issuer change, so a refresh or a token save
    /// that lands after one stores nothing (the store extension's).
    var epoch = 0
    private var pending: (any MCPRedirectListening)?
    private var refreshing: Task<MCPOAuthTokens?, Never>?
    /// The token saves in flight, and those an invalidation outran until their undo is done, by operation (the store
    /// extension's): a later valid sign-in issued the same token string is never mistaken for one of them.
    var saving: [UUID: String] = [:]
    var staleSaves: [UUID: String] = [:]
    /// Every secret seen (tokens, client secrets), which the guarded HTTP refuses to put in any URL.
    nonisolated let secretList: MCPKnownSecrets

    /// `url` is the server's; `identity` the app's; `client` the person's own OAuth client from the config. `opener` and
    /// `receiver` are the browser and the redirect listener (nil: sign-in is not offered here); `now` is the clock tokens
    /// expire by.
    public init(
        server: String, url: String, identity: MCPClientIdentity, client: MCPServerConfig.OAuthClient? = nil,
        http: any MCPAuthHTTP = URLSessionAuthHTTP(), store: any MCPTokenStore = InMemoryMCPTokenStore(), opener: MCPURLOpener? = nil,
        receiver: (any MCPRedirectReceiver)? = nil, logDirectory: URL, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.server = server
        self.identity = identity
        do {
            canonicalURI = try MCPCanonicalURI.canonical(url)
            invalidURL = nil
        } catch let invalid as MCPCanonicalURI.Invalid {
            canonicalURI = nil
            invalidURL = invalid.reason
        } catch {
            canonicalURI = nil
            invalidURL = "\"\(url)\" is not a valid URL"
        }
        self.client = client
        // Every request of the flow (discovery, registration, token) goes through the guard: no secret it knows in a URL.
        let secrets = MCPKnownSecrets()
        secretList = secrets
        self.http = MCPSecretGuardedHTTP(base: http, secrets: secrets)
        self.store = store
        self.opener = opener
        self.receiver = receiver
        self.now = now
        log = StderrLog(directory: logDirectory, server: server)
    }

    // MARK: - What the caller reads

    /// Every token value seen (current, earlier and rotated), to hide from what leaves the app.
    public nonisolated var knownSecrets: [String] { secretList.all }

    /// Whether the server has tokens (Sign Out is offered).
    public nonisolated var isSignedIn: Bool { mirror.withLock { $0.signedIn } }

    /// Whether the last sign-in stopped because the person's own client was first used with another issuer: re-saving the
    /// client in the editor (which clears the registration item) is what lets it go on.
    public nonisolated var hasIssuerConflict: Bool { mirror.withLock { $0.pinConflict } }

    /// Hide `values` too (the server's other secrets), in the log.
    public nonisolated func hide(_ values: [String]) {
        let values = values.filter { !$0.isEmpty }
        guard !values.isEmpty else { return }
        secretList.add(values)
        log.hide(values)
    }

    /// Load the stored tokens (hiding them), so `isSignedIn` and `knownSecrets` hold before any request.
    public func prepare() async {
        _ = await currentRecord()
    }

    nonisolated func note(_ text: String) {
        log.openIfNeeded()
        log.note(text)
    }

    private func failure(_ reason: String) -> MCPClientError {
        note("OAuth: \(reason)")
        return .authorization(server: server, reason: reason)
    }

    // MARK: - Tokens on requests (the transport)

    /// Whether a request to `destination` is to this server's resource (its canonical URI), the only place its token may go.
    nonisolated func isBound(to destination: URL) -> Bool {
        guard let canonicalURI, let target = try? MCPCanonicalURI.canonical(destination.absoluteString) else { return false }
        return target == canonicalURI
    }

    /// The access token to send to `destination`, refreshed first when it has expired; nil when there is none for that
    /// resource and the current issuer (a destination that is not this server's resource never gets one). Throws
    /// `authorizationRequired` when it expired and could not be refreshed.
    func bearer(for destination: URL) async throws -> String? {
        guard isBound(to: destination), let canonicalURI, let record = await currentRecord() else { return nil }
        guard record.resource == canonicalURI, currentIssuer.map({ $0 == record.issuer }) ?? true else { return nil }
        let started = epoch
        if let expires = record.expiresAt, now() >= expires.addingTimeInterval(-30) {
            guard record.refreshToken != nil else {
                note("OAuth: the access token expired and there is no refresh token")
                await clearRecord()
                throw MCPClientError.authorizationRequired(server: server)
            }
            guard let refreshed = await refreshOnce(record) else {
                await dropTokens(ifStill: started)
                throw MCPClientError.authorizationRequired(server: server)
            }
            return refreshed.accessToken
        }
        return record.accessToken
    }

    /// The server answered 401 to a request that carried `sent` (nil: no token). Reads its protected resource metadata (the
    /// server's own), then: true to send the request again with a refreshed token (once: `retried` says it was), or throws
    /// `authorizationRequired` (the tokens dropped), or the metadata's failure.
    func unauthorized(_ challenge: MCPBearerChallenge?, sent: String?, retried: Bool) async throws -> Bool {
        if let challenge { self.challenge = challenge }
        guard let canonicalURI else { throw failure(invalidURL ?? "the server's URL is not valid") }
        let resource: MCPProtectedResource
        do {
            resource = try await MCPOAuthDiscovery.protectedResource(
                canonical: canonicalURI, challenge: challenge, http: http, note: { self.note($0) }
            )
        } catch let failed as MCPOAuthFailure {
            throw failure(failed.reason)
        }
        adopt(resource)
        let record = await currentRecord()
        if let record, record.issuer != resource.authorizationServer {
            note("OAuth: the server now names the authorization server \(resource.authorizationServer); its tokens were dropped")
            await clearRecord()
            throw MCPClientError.authorizationRequired(server: server)
        }
        guard let record, let sent, !retried else {
            if record != nil { await clearRecord() }
            throw MCPClientError.authorizationRequired(server: server)
        }
        if record.accessToken != sent { return true }
        let started = epoch
        guard record.refreshToken != nil, await refreshOnce(record) != nil else {
            await dropTokens(ifStill: started)
            throw MCPClientError.authorizationRequired(server: server)
        }
        return true
    }

    /// Delete the tokens after a failed refresh, unless the sign-in changed meanwhile (a Sign Out and a new sign-in: the
    /// new tokens are not this refresh's to drop).
    private func dropTokens(ifStill started: Int) async {
        if epoch == started { await clearRecord() }
    }

    /// Take the server's protected resource metadata as current. When it names another authorization server than before, a
    /// sign-in waiting for its callback and a refresh in flight are cancelled: their results are for the old issuer.
    private func adopt(_ resource: MCPProtectedResource) {
        if let previous = currentIssuer, previous != resource.authorizationServer {
            note("OAuth: the server now names the authorization server \(resource.authorizationServer); work for \(previous) was cancelled")
            invalidate()
        }
        resourceMetadata = resource
        currentIssuer = resource.authorizationServer
    }

    /// The server answered 403. With `insufficient_scope` that is a step-up, from the person's click only (and at most
    /// `stepUpLimit` times); anything else is `unauthorized`.
    func forbidden(_ challenge: MCPBearerChallenge?) throws -> Never {
        guard let challenge, challenge.error == "insufficient_scope" else {
            throw MCPClientError.unauthorized(server: server, status: 403)
        }
        guard stepUps < Self.stepUpLimit else {
            throw failure("it still needs more access after \(Self.stepUpLimit) sign-ins; check what your account may do")
        }
        self.challenge = challenge
        stepUpScopes = MCPOAuthRequests.words(challenge.scope)
        note("OAuth: the server needs more access (\(challenge.scope ?? "no scope named"))")
        throw MCPClientError.insufficientScope(server: server)
    }

    // MARK: - Refresh

    /// One refresh at a time: a second caller waits for the first one's outcome. Nil, too, when Sign Out, `invalidate()` or
    /// an issuer change came while it ran.
    private func refreshOnce(_ record: MCPOAuthTokens) async -> MCPOAuthTokens? {
        let started = epoch
        if let refreshing {
            let result = await refreshing.value
            return epoch == started ? result : nil
        }
        let task = Task { await self.refresh(record, epoch: started) }
        refreshing = task
        let result = await task.value
        if epoch == started { refreshing = nil }
        return epoch == started ? result : nil
    }

    private func refresh(_ record: MCPOAuthTokens, epoch started: Int) async -> MCPOAuthTokens? {
        guard let refreshToken = record.refreshToken, let canonicalURI else { return nil }
        let chosen = await clientForRefresh(record)
        // After the awaits of loading the client: a Sign Out or invalidation meanwhile sends nothing.
        guard isCurrent(epoch: started) else { return nil }
        let pairs = [("grant_type", "refresh_token"), ("refresh_token", refreshToken), ("resource", canonicalURI)]
        do {
            let response = try await tokenRequest(record.tokenEndpoint, pairs: pairs, client: chosen)
            // Signed out, removed, renamed, moved or re-issued meanwhile: the answer is for tokens that are gone.
            guard isCurrent(epoch: started) else {
                note("OAuth: a refresh that finished after the sign-in ended was discarded")
                return nil
            }
            let refreshed = record.refreshed(by: response, now: now())
            guard await storeRecord(refreshed, epoch: started) == .kept else { return nil }
            note("OAuth: the access token was refreshed")
            return refreshed
        } catch let failed as MCPOAuthFailure {
            note("OAuth: refreshing the token failed: \(failed.reason)")
            return nil
        } catch {
            note("OAuth: refreshing the token failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// The client the tokens were issued to, authenticating as it did at sign-in.
    private func clientForRefresh(_ record: MCPOAuthTokens) async -> MCPOAuthClientChoice {
        if let client, client.clientID == record.clientID {
            let secret = client.clientSecretInKeychain ? await loadClientSecret() : nil
            return MCPOAuthClientChoice(id: client.clientID, secret: secret, method: record.tokenEndpointAuthMethod)
        }
        if let registration = await loadRegistration(), registration.kind == .dynamic, registration.clientID == record.clientID {
            return MCPOAuthClientChoice(id: registration.clientID, secret: registration.clientSecret, method: registration.tokenEndpointAuthMethod)
        }
        return MCPOAuthClientChoice(id: record.clientID, secret: nil, method: nil)
    }

    // MARK: - Sign In and Sign Out

    /// Forget the tokens (the item is deleted), any step-up asked for and counted, and cancel a sign-in and a refresh in
    /// progress.
    public func signOut() async {
        invalidate()
        stepUps = 0
        stepUpScopes = nil
        note("OAuth: signed out")
        await clearRecord()
    }

    /// End everything in flight for the current tokens (the server is removed, renamed, moved to another URL or names
    /// another issuer): a sign-in waiting for its callback and a refresh. Whatever they bring back later is discarded.
    public func invalidate() {
        invalidateTokens()
        cancelPendingSignIn()
    }

    /// Discard what a refresh in flight brings back.
    private func invalidateTokens() {
        epoch += 1
        staleSaves.merge(saving) { current, _ in current }
        refreshing?.cancel()
        refreshing = nil
    }

    /// Stop a sign-in in progress: its listener closes and a late callback changes nothing.
    public func cancelPendingSignIn() {
        generation += 1
        pending?.cancel()
        pending = nil
    }

    /// Sign in: discover the authorization server, choose the client, open the authorization page in the browser, wait for the
    /// redirect, check it, and exchange its code for tokens. A step-up (after a 403 `insufficient_scope`) asks for the scopes
    /// granted so far and the ones asked for. Throws `MCPClientError.authorization` with what went wrong.
    public func signIn() async throws {
        do {
            try await runSignIn()
        } catch let failed as MCPOAuthFailure {
            throw failure(failed.reason)
        }
    }

    private func runSignIn() async throws {
        guard let canonicalURI else { throw failure(invalidURL ?? "the server's URL is not valid") }
        guard let opener, receiver != nil else { throw failure("this app cannot open a browser to sign in") }
        cancelPendingSignIn()
        let flow = generation
        // The flow owns its listener from the moment `startListening` hands it over: however the flow ends (done, failed,
        // cancelled by Sign Out or by its task), it is closed here unless a newer flow already took over.
        defer {
            if generation == flow {
                pending?.cancel()
                pending = nil
            }
        }
        let isStepUp = stepUpScopes != nil
        if isStepUp {
            guard stepUps < Self.stepUpLimit else {
                throw failure("it still needs more access after \(Self.stepUpLimit) sign-ins; check what your account may do")
            }
            stepUps += 1
        }
        let resource = try await step(flow) { try await resourceForSignIn(canonicalURI) }
        // After this sign-in's own discovery (which may move to a new issuer): a later Sign Out or invalidation discards it.
        let tokensEpoch = epoch
        let metadata = try await step(flow) {
            try await MCPOAuthDiscovery.authorizationServer(resource.authorizationServer, http: http, note: { self.note($0) })
        }
        let plan = try await step(flow) { try await chooseClient(metadata, flow: flow) }
        let (chosen, listening, redirect) = (plan.client, plan.listening, plan.redirect)
        let scopes = requestedScopes(resource, metadata, stepUp: isStepUp)
        let verifier = MCPOAuthWire.codeVerifier()
        let state = MCPOAuthWire.state()
        var pairs = [
            ("response_type", "code"), ("client_id", chosen.id), ("redirect_uri", redirect),
            ("code_challenge", MCPOAuthWire.codeChallenge(verifier)), ("code_challenge_method", "S256"), ("state", state),
            ("resource", canonicalURI)
        ]
        if !scopes.isEmpty { pairs.append(("scope", scopes.joined(separator: " "))) }
        guard let url = MCPOAuthWire.url(metadata.authorizationEndpoint, adding: pairs) else {
            throw failure("the authorization endpoint \(metadata.authorizationEndpoint) is not a URL")
        }
        note("OAuth: opening the sign-in page of \(metadata.issuer)")
        // Sign Out, removal or an issuer change during any await above (the secret load included) stops it here.
        try ensureCurrent(flow)
        guard await opener(url) else { throw failure("the browser could not be opened") }
        try ensureCurrent(flow)
        let callback: MCPRedirectCallback
        do {
            callback = try await listening.callback(timeout: Self.callbackTimeout)
        } catch let error as MCPRedirectError {
            try ensureCurrent(flow)
            throw failure(error.errorDescription ?? "the sign-in did not finish")
        }
        try ensureCurrent(flow)
        let code = try MCPOAuthRequests.check(callback, state: state, metadata: metadata)
        // The server's metadata may have named another issuer while the browser was open (`adopt` cancels this flow then).
        guard currentIssuer.map({ $0 == metadata.issuer }) ?? true else {
            throw failure("the server now names another authorization server than \(metadata.issuer); sign in again")
        }
        try ensureCurrent(flow)
        let response = try await step(flow) {
            try await tokenRequest(
                metadata.tokenEndpoint,
                pairs: [
                    ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirect), ("code_verifier", verifier),
                    ("resource", canonicalURI)
                ],
                client: chosen
            )
        }
        let tokens = MCPOAuthTokens(
            response, issuer: metadata.issuer, resource: canonicalURI, tokenEndpoint: metadata.tokenEndpoint, requested: scopes,
            client: chosen, now: now()
        )
        // Kept only if no Sign Out, removal or issuer change came before or during the save (then it is undone).
        try ensureCurrent(flow)
        switch await storeRecord(tokens, epoch: tokensEpoch) {
        case .kept: break
        case .stale: throw MCPClientError.authorization(server: server, reason: "the sign-in was cancelled")
        case .refused: throw failure("the Keychain did not save the tokens; sign in again")
        }
        guard flow == generation else {
            await clearRecord()
            throw MCPClientError.authorization(server: server, reason: "the sign-in was cancelled")
        }
        currentIssuer = metadata.issuer
        stepUpScopes = nil
        note("OAuth: signed in with \(metadata.issuer)")
    }

    /// The protected resource metadata read on the last 401, else read now (from the last challenge, else the well-known URLs).
    private func resourceForSignIn(_ canonical: String) async throws -> MCPProtectedResource {
        if let resourceMetadata { return resourceMetadata }
        do {
            let resource = try await MCPOAuthDiscovery.protectedResource(
                canonical: canonical, challenge: challenge, http: http, note: { self.note($0) }
            )
            // This sign-in is for the issuer it names; a refresh for an earlier one is discarded.
            if let previous = currentIssuer, previous != resource.authorizationServer { invalidateTokens() }
            resourceMetadata = resource
            currentIssuer = resource.authorizationServer
            return resource
        } catch let failed as MCPOAuthFailure {
            throw failure(failed.reason)
        }
    }

    /// The client, in priority: the person's own, the app's Client ID Metadata Document, a dynamic registration (reused
    /// for the same issuer and redirect). Starts the redirect listener on the port the client needs.
    private func chooseClient(_ metadata: MCPAuthServerMetadata, flow: Int) async throws -> MCPOAuthSignInPlan {
        let registration = try await step(flow) { await loadRegistration() }
        if let client {
            if let registration, registration.kind == .pinned, registration.issuer != metadata.issuer {
                mirror.withLock { $0.pinConflict = true }
                throw failure(
                    "its authorization server changed from \(registration.issuer) to \(metadata.issuer). Your client ID was not sent "
                        + "to the new one; save the server again in the editor (with its OAuth client ID) to use it there"
                )
            }
            mirror.withLock { $0.pinConflict = false }
            if let uri = client.redirectURI, let problem = MCPServerConfig.OAuthClient.redirectProblem(uri) { throw failure(problem) }
            // Pinned before anything of the client is sent: an issuer change later is refused even if this sign-in fails.
            if registration?.kind != .pinned {
                try await saveRegistration(MCPOAuthRegistration(kind: .pinned, issuer: metadata.issuer, clientID: client.clientID), flow: flow)
            }
            let listening = try await startListening(client.redirectURI.map { .exact($0) } ?? .any, flow: flow)
            let secret = client.clientSecretInKeychain ? try await step(flow) { await loadClientSecret() } : nil
            let method = MCPOAuthRequests.authMethod(secret, metadata.tokenEndpointAuthMethods)
            let chosen = MCPOAuthClientChoice(id: client.clientID, secret: secret, method: method, pin: true)
            return MCPOAuthSignInPlan(client: chosen, listening: listening, redirect: client.redirectURI ?? listening.redirectURI)
        }
        if metadata.clientIDMetadataDocumentSupported {
            let listening = try await startListening(.any, flow: flow)
            let chosen = MCPOAuthClientChoice(id: identity.clientIDMetadataDocumentURL, secret: nil, method: "none")
            return MCPOAuthSignInPlan(client: chosen, listening: listening, redirect: listening.redirectURI)
        }
        guard let endpoint = metadata.registrationEndpoint else {
            throw failure(
                "its authorization server offers no way for \(identity.displayName) to register; enter a client ID in the server editor "
                    + "(OAuth client ID)"
            )
        }
        let reusable = registration.flatMap { $0.kind == .dynamic && $0.issuer == metadata.issuer ? $0 : nil }
        let preferred = reusable?.redirectURI.flatMap { URLComponents(string: $0)?.port }.flatMap { UInt16(exactly: $0) }
        let listening = try await startListening(preferred.map { .preferred($0) } ?? .any, flow: flow)
        if let reusable, reusable.redirectURI == listening.redirectURI {
            let chosen = MCPOAuthClientChoice(id: reusable.clientID, secret: reusable.clientSecret, method: reusable.tokenEndpointAuthMethod)
            return MCPOAuthSignInPlan(client: chosen, listening: listening, redirect: listening.redirectURI)
        }
        // On a failure the listener is closed by `runSignIn`, which owns it from here.
        let registered = try await step(flow) {
            try await register(at: endpoint, issuer: metadata.issuer, redirect: listening.redirectURI, flow: flow)
        }
        let chosen = MCPOAuthClientChoice(id: registered.clientID, secret: registered.clientSecret, method: registered.tokenEndpointAuthMethod)
        return MCPOAuthSignInPlan(client: chosen, listening: listening, redirect: listening.redirectURI)
    }

    /// Start the redirect listener for the flow `flow`, owned by its cancellation from that moment: Sign Out, removal or an
    /// issuer change while registering or loading the secret closes it at once.
    private func startListening(_ policy: MCPRedirectPortPolicy, flow: Int) async throws -> any MCPRedirectListening {
        let listening = try await MCPOAuthRequests.listen(receiver, policy, displayName: identity.displayName)
        guard flow == generation, !Task.isCancelled else {
            listening.cancel()
            throw MCPClientError.authorization(server: server, reason: "the sign-in was cancelled")
        }
        pending = listening
        return listening
    }

    /// Dynamic client registration (`MCPOAuthRequests.register`), kept as the server's registration.
    private func register(at endpoint: String, issuer: String, redirect: String, flow: Int) async throws -> MCPOAuthRegistration {
        note("OAuth: registering \(identity.displayName) at \(endpoint)")
        let registration = try await MCPOAuthRequests.register(
            at: endpoint, issuer: issuer, redirect: redirect, identity: identity, http: http
        )
        if let secret = registration.clientSecret { hide([secret]) }
        // A sign-in cancelled while registering (Sign Out, removal, an issuer change) keeps nothing.
        try await saveRegistration(registration, flow: flow)
        return registration
    }

    /// The scopes to ask for (`MCPOAuthRequests.scopes`): a step-up's are the granted ones and the ones asked for.
    private func requestedScopes(_ resource: MCPProtectedResource, _ metadata: MCPAuthServerMetadata, stepUp: Bool) -> [String] {
        MCPOAuthRequests.scopes(
            stepUp: stepUp ? (granted: record?.scopes ?? [], asked: stepUpScopes ?? []) : nil, challenge: challenge?.scope,
            resource: resource, metadata: metadata
        )
    }

    /// A token request (`MCPOAuthRequests.token`), its token values hidden at once.
    private func tokenRequest(
        _ endpoint: String, pairs: [(String, String)], client: MCPOAuthClientChoice
    ) async throws -> MCPOAuthTokenResponse {
        let parsed = try await MCPOAuthRequests.token(endpoint, pairs: pairs, client: client, http: http)
        hide([parsed.accessToken] + (parsed.refreshToken.map { [$0] } ?? []))
        return parsed
    }
}
