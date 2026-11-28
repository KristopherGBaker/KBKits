import Foundation

/// The token and registration items, written so that nothing a Sign Out, removal, rename or issuer change outran survives it:
/// the epoch (tokens) or the flow (registrations) is checked before and after each store call, and a write it outran is
/// undone. Every secret the store holds is read here, and hidden before it is used.
extension MCPAuthorization {
    // MARK: - Cancellation, re-checked after every await

    /// The sign-in `flow` is still the current one: thrown after each of its awaits, before any side effect (a request, the
    /// opener, a listener, a save).
    func ensureCurrent(_ flow: Int) throws {
        guard flow == generation, !Task.isCancelled else {
            throw MCPClientError.authorization(server: server, reason: "the sign-in was cancelled")
        }
    }

    /// Await `work` for the sign-in `flow`, then check it is still current: the one way the flow awaits.
    func step<T>(_ flow: Int, _ work: () async throws -> T) async throws -> T {
        let value = try await work()
        try ensureCurrent(flow)
        return value
    }

    /// The tokens of `started` are still the current ones (no Sign Out or invalidation since): checked after each await of a
    /// refresh, before its request and its save.
    func isCurrent(epoch started: Int) -> Bool {
        epoch == started && !Task.isCancelled
    }

    // MARK: - Loads (every one hides what it read)

    /// The stored tokens, read from the store each time (so a Sign Out, a move or a deletion elsewhere holds at once). Tokens a
    /// stale save is still being undone for are not read back (and are removed), and a read a Sign Out overtook publishes
    /// nothing.
    func currentRecord() async -> MCPOAuthTokens? {
        let started = epoch
        var loaded = MCPOAuthTokens.decode(await store.load(.tokens, server: server))
        if let loaded { hide(loaded.secrets) }
        guard epoch == started else { return nil }
        if let found = loaded, staleSaves.values.contains(found.accessToken) {
            loaded = nil
            await removeIfStill(found)
            guard epoch == started else { return nil }
        }
        record = loaded
        mirror.withLock { $0.signedIn = loaded != nil }
        return loaded
    }

    /// The person's client secret, hidden before it is used.
    func loadClientSecret() async -> String? {
        guard let secret = await store.load(.clientSecret, server: server), !secret.isEmpty else { return nil }
        hide([secret])
        return secret
    }

    /// The stored registration (a dynamic one's client secret hidden before it is used), or the pin.
    func loadRegistration() async -> MCPOAuthRegistration? {
        let registration = MCPOAuthRegistration.decode(await store.load(.registration, server: server))
        if let secret = registration?.clientSecret { hide([secret]) }
        return registration
    }

    // MARK: - Tokens

    enum StoreOutcome {
        case kept
        /// Sign Out or `invalidate()` outran it.
        case stale
        /// The store refused it (a Keychain write that failed).
        case refused
    }

    /// Save `new` as the tokens, unless Sign Out or `invalidate()` came since `started`, before or during the save. A save
    /// they outran is undone, and its operation (not its token value) is what reads skip until the undo is done; one the
    /// store refused keeps nothing. Only a kept save makes the server signed in.
    func storeRecord(_ new: MCPOAuthTokens, epoch started: Int) async -> StoreOutcome {
        guard epoch == started else { return .stale }
        hide(new.secrets)
        let operation = UUID()
        saving[operation] = new.accessToken
        let saved = await store.save(new.encoded, .tokens, server: server)
        saving[operation] = nil
        guard epoch == started else {
            staleSaves[operation] = new.accessToken
            await removeIfStill(new)
            staleSaves[operation] = nil
            note("OAuth: tokens that arrived after the sign-in ended were discarded")
            return .stale
        }
        guard saved else {
            note("OAuth: the Keychain did not save the tokens")
            return .refused
        }
        record = new
        mirror.withLock { $0.signedIn = true }
        return .kept
    }

    /// Forget the tokens: signed out at once, then the item deleted.
    func clearRecord() async {
        record = nil
        mirror.withLock { $0.signedIn = false }
        await store.delete(.tokens, server: server)
    }

    /// Delete the tokens item if it still holds `tokens` (a stale save), never a newer sign-in's.
    private func removeIfStill(_ tokens: MCPOAuthTokens) async {
        guard MCPOAuthTokens.decode(await store.load(.tokens, server: server))?.accessToken == tokens.accessToken else { return }
        await store.delete(.tokens, server: server)
    }

    // MARK: - Registrations

    /// Save a registration (dynamic, or the pin of the person's client) for the flow `flow`; one a cancel outran is undone,
    /// and one the store refused fails the sign-in (nothing goes on to the authorization server without it).
    func saveRegistration(_ registration: MCPOAuthRegistration, flow: Int) async throws {
        guard flow == generation, !Task.isCancelled else {
            throw MCPClientError.authorization(server: server, reason: "the sign-in was cancelled")
        }
        let saved = await store.save(registration.encoded, .registration, server: server)
        guard saved else {
            throw MCPOAuthFailure(reason: "the Keychain did not save the client registration; nothing was sent, try again")
        }
        guard flow == generation, !Task.isCancelled else {
            if await loadRegistration() == registration { await store.delete(.registration, server: server) }
            throw MCPClientError.authorization(server: server, reason: "the sign-in was cancelled")
        }
    }
}
