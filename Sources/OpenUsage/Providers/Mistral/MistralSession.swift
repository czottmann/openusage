import Foundation

/// The two dashboard accounts share a single rotating token. Its lifetime and Keychain slot
/// belong to the sign-in, even while one of the accounts is removed or signs in separately.
@MainActor
final class MistralSession {
    private static var active: [UUID: MistralSession] = [:]
    let id: UUID
    private(set) var pending: OAuthTokens?
    private var write: Task<Void, Never>?
    var webExpired = false
    var subscriptionBackoff: RefreshBackoff?
    var renewal: Task<OAuthTokens, Error>?

    private init(id: UUID) { self.id = id }

    static func shared(_ id: UUID) -> MistralSession {
        if let session = active[id] { return session }
        let session = MistralSession(id: id)
        active[id] = session
        return session
    }

    static func forget(_ id: UUID) {
        active[id] = nil
    }

    /// Keep a grant in memory until its rotated token has reached Keychain. An update can
    /// never recreate a session that the last account removed during the grant.
    func persist(_ tokens: OAuthTokens, in vault: any CredentialVault) async {
        while let write {
            if pending == tokens { return await write.value }
            await write.value
        }
        pending = tokens
        let write = Task {
            defer { self.write = nil }
            do {
                try await loadOffMainActor { [id] in try vault.update(.oauth(tokens), for: id) }
                pending = nil
            } catch {
                AppLog.error(.auth, "Could not save renewed Mistral sign-in, will retry: \(error.logDescription)")
            }
        }
        self.write = write
        await write.value
    }
}

extension AccountProviderRuntime {
    func refreshMistral(_ credential: AccountCredential) async throws -> ProviderUsage {
        let kind = account.kind
        guard case .oauth(let saved) = credential, credential.mistralSessionID == account.mistralSessionID,
              let nonce = saved.extras["nonce"], let subject = saved.extras["subject"] else {
            throw ProviderError.signInExpired(kind)
        }
        var current = saved
        var budgetError: Error?
        var result: ProviderUsage
        do {
            result = try await mistralBudget(&current, nonce: nonce, subject: subject)
        } catch {
            if isCheckingNewSignIn, case ProviderError.signInExpired = error { throw error }
            budgetError = error
            result = ProviderUsage(plan: planRead.value, lines: [])
        }
        guard let session = mistralSession, credential.hasMistralWebSession else {
            if let budgetError { throw budgetError }
            result.needsMistralSignIn = mistralSession != nil
            return result
        }
        guard kind == .mistralAPI else {
            if let budgetError { throw budgetError }
            return result
        }
        try Task.checkCancellation()
        let prepaid = await mistralBalance(current, session: session)
        if let budgetError {
            // Throwing keeps the last snapshot. A membership mismatch must evict its balance.
            switch prepaid {
            case .unverified where !isCheckingNewSignIn, .amount: break
            default: throw budgetError
            }
            let message: LocalizedStringResource = "Mistral could not report the API budget."
            result.notice = message.english
            if case ProviderError.signInExpired = budgetError {
                result.notice = ProviderError.signInExpired(kind).message.english
                result.needsMistralSignIn = true
            }
            AppLog.warn(LogTag.plugin(kind.rawValue), "\(account.cardID) budget unavailable.")
        }
        switch prepaid {
        case .amount(let value):
            result.lines.append(.values(label: "Prepaid", values: [value]))
            if budgetError == nil { result.notice = nil }
        case .expired:
            session.webExpired = true
            result.needsMistralSignIn = true
            let message: LocalizedStringResource = "Sign in again to check the Mistral prepaid balance."
            result.notice = message.english
        case .unverified:
            let message: LocalizedStringResource = "Prepaid requires a single verified Mistral organization."
            if !result.needsMistralSignIn { result.notice = message.english }
        case .blocked, .unavailable:
            if case .blocked = prepaid { result.needsMistralSignIn = true }
            AppLog.warn(LogTag.plugin(kind.rawValue), "\(account.cardID) prepaid balance unavailable.")
            let message: LocalizedStringResource = "Mistral did not report the prepaid balance."
            result.notice = result.notice ?? message.english
        }
        return result
    }

    private func mistralBalance(_ tokens: OAuthTokens, session: MistralSession) async -> MistralPrepaid {
        guard !session.webExpired else { return .expired }
        guard let org = tokens.extras["organization"], !org.isEmpty else { return .unverified }
        do {
            let memberships = try await MistralUsageClient(http: http).organizations(tokens.accessToken)
            guard memberships.map(\.id) == [org] else { return .unverified }
        } catch {
            AppLog.warn(.auth, "Could not refresh Mistral memberships.")
            return .unavailable
        }
        guard !Task.isCancelled else { return .unavailable }
        return await readMistralPrepaid(session.id)
    }

    private func mistralBudget(_ current: inout OAuthTokens, nonce: String, subject: String) async throws -> ProviderUsage {
        let kind = account.kind
        let saved = current
        let credential = AccountCredential.oauth(saved)
        let client = MistralUsageClient(http: http)
        // A proactive renewal and a later 401 can spend different refresh tokens in one read.
        // An ID-less response retains the bearer and expiry of the grant being renewed.
        func grant(for current: OAuthTokens) -> @Sendable (String, any HTTPClient, Date) async throws -> OAuthGrant {
            { refresh, http, now in
                let token = try await OAuthTokenResponse.renewed(
                    refresh, clientID: MistralLogin.clientID, at: MistralLogin.tokenURL, kind: kind, http: http
                )
                if token.idToken == nil {
                    return OAuthGrant(accessToken: current.accessToken, refreshToken: token.refreshToken, expiresAt: current.expiresAt)
                }
                return try MistralLogin.idGrant(token, nonce: nonce, subject: subject, now: now)
            }
        }
        current = try await freshTokens(credential, grant: grant(for: saved))
        if let expiry = current.expiresAt, expiry <= now() { throw ProviderError.signInExpired(kind) }
        var response = try await client.fetch(.budget, for: current)
        let rotatedOnly = saved.accessToken == current.accessToken && saved.refreshToken != current.refreshToken
        if response.statusCode == 401, current.refreshToken != nil, !rotatedOnly {
            let renewed = try await renewedTokens(current, grant: grant(for: current))
            if renewed.accessToken != current.accessToken {
                current = renewed
                response = try await client.fetch(.budget, for: renewed)
            }
        }
        let mapper: MistralUsageMapper = kind == .mistralAPI ? .api : .vibe
        var result: ProviderUsage
        if response.statusCode == 403, ProviderError.isAuthFailure(response) {
            let message: LocalizedStringResource = kind == .mistralAPI
                ? "Mistral denied access to the API budget. Check your seat and permissions."
                : "Mistral denied access to the Vibe budget. Check your seat and permissions."
            AppLog.warn(LogTag.plugin(kind.rawValue), "\(account.cardID) budget access denied (HTTP 403)")
            result = ProviderUsage(plan: nil, lines: [], notice: message.english)
        } else {
            try ProviderError.requireSuccess(response, kind: kind)
            result = try mapper.map(response.body)
        }
        // A seat can read its subscription even when access to the budget was denied.
        if planRead.isDue(at: now()), mistralSubscriptionBackoff?.holds(at: now(), forced: true) != true {
            try Task.checkCancellation()
            var plan: String?
            do {
                let subscription = try await client.fetch(.subscription, for: current)
                if subscription.statusCode == 429 {
                    throw ProviderError.rateLimited(retryAfter: subscription.retryAfter(now: now()))
                }
                try ProviderError.requireSuccess(subscription, kind: kind)
                // A linked card may have received a rate limit while this request was in flight.
                if mistralSubscriptionBackoff?.holds(at: now(), forced: true) != true {
                    mistralSubscriptionBackoff = nil
                }
                plan = try mapper.plan(subscription.body)
            } catch {
                try Task.checkCancellation()
                if case ProviderError.rateLimited = error {
                    let previous = mistralSubscriptionBackoff
                    var next = RefreshBackoff.after(RefreshFailure(error: error), previous: previous, now: now())
                    if let previous { next.retryAt = max(previous.retryAt, next.retryAt) }
                    mistralSubscriptionBackoff = next
                }
                AppLog.warn(LogTag.plugin(kind.rawValue), "\(account.cardID) subscription unavailable.")
            }
            planRead.record(plan, at: now())
        }
        result.plan = planRead.value
        return result
    }
}
