import XCTest
@testable import OpenUsage

func mistralCredential(session: UUID? = nil, refresh: String? = nil, org: String = "org") -> AccountCredential {
    var extras = [OAuthTokens.identityKey: "4:user:\(org)", "organization": org, "workspace": "ws",
                  "subject": "user", "nonce": "nonce"]
    extras["mistral_session"] = session?.uuidString
    return .oauth(.init(accessToken: "sample", refreshToken: refresh, extras: extras))
}

@MainActor
final class MistralLoginTests: XCTestCase {
    let idToken = unsignedJWT(#"{"iss":"https://auth.mistral.ai","aud":["829da7e7-628f-4795-829a-8cca609c76d4"],"sub":"user","nonce":"nonce","exp":4102444800}"#)

    func testTenantSelectionUsesIDTokenAndChecksNonceAndSubject() async throws {
        let id = idToken
        let http = RoutingHTTPClient { request in
            if request.url.path == "/v1/users/me/organizations" {
                return .json(#"{"organizations":[{"id":"org","name":"Acme"}]}"#)
            }
            XCTAssertEqual(request.url.path, "/v1/users/me/workspaces")
            XCTAssertEqual(request.headers["Authorization"], "Bearer \(id)")
            return .json(#"{"workspaces":[{"organization_id":"other","id":"other"},{"organization_id":"org","id":"ws"}]}"#)
        }
        let login = MistralLogin(http: http, chooseWorkspace: { $0[1] })
        let token = try HTTPResponse.json(#"{"id_token":"\#(id)","access_token":"ignored"}"#).decoded(OAuthTokenResponse.self)
        let result = try await login.signIn(token, nonce: "nonce")
        XCTAssertEqual(result.label, "Mistral · Acme")
        XCTAssertEqual(result.credential.signInIdentity, mistralCredential().signInIdentity)
        XCTAssertThrowsError(try MistralLogin.idGrant(token, nonce: "wrong", subject: nil, now: Date()))
        XCTAssertThrowsError(try MistralLogin.idGrant(token, nonce: "nonce", subject: "other", now: Date()))
    }

    func testLegacyKeyRequiresSignInAndReplacementPreservesCardWithoutBudget() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let store = AccountStore(defaults: defaults, vault: vault)
        let account = try store.add(kind: .mistralAPI, label: "Work", credential: .apiKey("old"))
        let http = RoutingHTTPClient { _ in .json(#"{"api_budget":{"included":false,"usage_percentage":0}}"#) }
        let result = await AccountProviderRuntime(account: account, vault: vault, http: http).refresh()
        XCTAssertEqual(result.failure?.message, ProviderError.signInExpired(.mistralAPI).localizedDescription)
        XCTAssertTrue(http.requests.isEmpty)
        let app = AppContainer.forTesting(accounts: store, defaults: defaults, http: http)
        let new = mistralCredential(session: UUID())
        try await app.replaceCredential(new, for: account.cardID)
        let reloaded = AccountStore(defaults: defaults, vault: vault)
        XCTAssertEqual(reloaded.accounts.map(\.cardID), [account.cardID])
        XCTAssertEqual(reloaded.accounts.first?.label, "Work")
        XCTAssertEqual(try reloaded.credential(for: account.id), new)
        XCTAssertNil(try vault.load(account.id))
        do {
            try await app.replaceCredential(mistralCredential(session: UUID(), org: "other"), for: account.cardID)
            XCTFail("Accepted another organization")
        } catch { }
        XCTAssertEqual(try store.credential(for: account.id), new)
    }

    func testSharedSessionRotatesOnceOnConcurrentRefusal() async throws {
        let vault = InMemoryCredentialVault()
        let store = AccountStore(defaults: isolatedDefaults(), vault: vault)
        let login = mistralCredential(session: UUID(), refresh: "first")
        let api = try store.add(kind: .mistralAPI, label: "API", credential: login)
        let vibe = try store.add(kind: .mistralVibe, label: "Vibe", credential: login)
        let id = idToken
        let http = RoutingHTTPClient { request in
            if request.url == MistralLogin.tokenURL {
                try await Task.sleep(for: .milliseconds(20))
                return .json(#"{"access_token":"unused","refresh_token":"next","id_token":"\#(id)"}"#)
            }
            if request.headers["Authorization"] == "Bearer sample" { return .status(401) }
            XCTAssertEqual(request.headers["Authorization"], "Bearer \(id)")
            if request.url.path == "/v1/billing/subscription" { return .json(#"{"plan_name":"TEAM"}"#) }
            return .json(#"{"api_budget":{"included":true,"usage_percentage":0},"vibe_budget":{"usage_percentage":21}}"#)
        }
        let first = AccountProviderRuntime(account: api, vault: vault, http: http)
        let second = AccountProviderRuntime(account: vibe, vault: vault, http: http)
        async let a = first.refresh()
        async let b = second.refresh()
        let results = try await [a.get(), b.get()]
        XCTAssertEqual(results[1].plan, "Team")
        XCTAssertEqual(results[0].lines, [.percent("Monthly", 0, periodMs: MetricPeriod.monthMs)])
        XCTAssertEqual(http.requests.filter { $0.url == MistralLogin.tokenURL }.count, 1)
        try store.remove(api.id)
        guard case .oauth(let saved) = try store.credential(for: vibe.id) else { return XCTFail() }
        XCTAssertEqual(saved.refreshToken, "next")
    }
}

extension MistralLoginTests {
    func testMissingAndNullBudgetPermitMigrationButMalformedBudgetFails() async throws {
        for (body, status) in [
            ("{}", 200), (#"{"vibe_budget":null}"#, 200), (#"{"api_budget":null}"#, 200),
            (#"{"vibe_budget":{"usage_percentage":2}}"#, 200), ("{}", 403)
        ] {
            let store = makeAccountStore()
            let account = try store.add(kind: .mistralAPI, label: "Work", credential: .apiKey("old"))
            let http = RoutingHTTPClient { _ in .json(body, status: status) }
            let app = AppContainer.forTesting(accounts: store, defaults: isolatedDefaults(), http: http)
            let credential = mistralCredential(session: UUID())
            try await app.replaceCredential(credential, for: account.cardID)
            XCTAssertEqual(try store.credential(for: account.id), credential)
            XCTAssertNotNil(app.dataStore.snapshots[account.cardID]?.notice)
        }
        for body in [#"{"api_budget":{}}"#, #"{"error":"unavailable"}"#] {
            XCTAssertThrowsError(try MistralUsageMapper.api.map(Data(body.utf8)))
        }
    }

    func testOldSessionFinishesRotatingAfterOneAccountSignsInSeparately() async throws {
        let store = makeAccountStore()
        let login = mistralCredential(session: UUID(), refresh: "first")
        let api = try store.add(kind: .mistralAPI, label: "API", credential: login)
        let vibe = try store.add(kind: .mistralVibe, label: "Vibe", credential: login)
        let gate = HeldResponse()
        let id = idToken
        let http = RoutingHTTPClient { request in
            if request.url == MistralLogin.tokenURL {
                await gate.hold()
                try Task.checkCancellation()
                return .json(#"{"access_token":"unused","refresh_token":"next","id_token":"\#(id)"}"#)
            }
            if request.headers["Authorization"] == "Bearer sample" { return .status(401) }
            return .json(#"{"api_budget":{"included":true,"usage_percentage":12}}"#)
        }
        let app = AppContainer.forTesting(accounts: store, defaults: isolatedDefaults(), http: http)
        let runtime = try XCTUnwrap(app.dataStore.providersByID[api.cardID])
        let first = Task { await runtime.refresh() }
        await gate.waitUntilHeld()
        var new = OAuthTokens(accessToken: "independent")
        guard case .oauth(let candidate) = mistralCredential(session: UUID()) else { return XCTFail() }
        new.extras = candidate.extras
        try await app.replaceCredential(.oauth(new), for: api.cardID)
        await gate.release()
        _ = try await first.value.get()
        XCTAssertEqual(try store.credential(for: api.id), .oauth(new))
        guard case .oauth(let saved) = try store.credential(for: vibe.id) else { return XCTFail() }
        XCTAssertEqual(saved.refreshToken, "next")
    }

    func testSurvivorRetriesFailedRotationWriteAfterRemoval() async throws {
        let vault = HookedVault()
        let store = makeAccountStore(vault: vault)
        let login = mistralCredential(session: UUID(), refresh: "first")
        let api = try store.add(kind: .mistralAPI, label: "API", credential: login)
        let vibe = try store.add(kind: .mistralVibe, label: "Vibe", credential: login)
        let id = idToken
        let http = RoutingHTTPClient { request in
            if request.url == MistralLogin.tokenURL {
                return .json(#"{"access_token":"unused","refresh_token":"next","id_token":"\#(id)"}"#)
            }
            if request.headers["Authorization"] == "Bearer sample" { return .status(401) }
            return .json(#"{"api_budget":{"included":false},"vibe_budget":{"usage_percentage":21}}"#)
        }
        vault.onUpdate.value = { _ in throw CredentialVaultError.missingCredential }
        _ = try await AccountProviderRuntime(account: api, vault: vault, http: http).refresh().get()
        XCTAssertEqual(try vault.load(api.credentialID), login)
        try store.remove(api.id)
        vault.onUpdate.value = nil
        _ = try await AccountProviderRuntime(account: vibe, vault: vault, http: http).refresh().get()
        XCTAssertEqual(http.requests.filter { $0.url == MistralLogin.tokenURL }.count, 1)
        guard case .oauth(let saved) = try store.credential(for: vibe.id) else { return XCTFail() }
        XCTAssertEqual(saved.refreshToken, "next")
    }

    func testMissingIDTokenRetainsRotationAndDoesNotRetryExpiredOrRefusedBearer() async throws {
        for lifetime in [-60.0, 60, 3600] {
            let store = makeAccountStore()
            guard case .oauth(var old) = mistralCredential(session: UUID(), refresh: "first") else { return XCTFail() }
            old.expiresAt = Date().addingTimeInterval(lifetime)
            let api = try store.add(kind: .mistralAPI, label: "API", credential: .oauth(old))
            let http = RoutingHTTPClient { request in
                if request.url == MistralLogin.tokenURL {
                    return .json(#"{"access_token":"unused","refresh_token":"next"}"#)
                }
                return lifetime > 300 ? .status(401) : .json(#"{"api_budget":{"included":false}}"#)
            }
            let result = await AccountProviderRuntime(account: api, vault: store.credentialVault, http: http).refresh()
            if lifetime == 60 { XCTAssertNoThrow(try result.get()) }
            else { XCTAssertEqual(result.failure?.message, ProviderError.signInExpired(.mistralAPI).localizedDescription) }
            XCTAssertEqual(http.requests.filter { $0.url.path != "/v1/billing/subscription" }.count, lifetime < 0 ? 1 : 2)
            XCTAssertEqual(http.requests.filter { $0.url.path == "/v1/billing/subscription" }.count, lifetime == 60 ? 1 : 0)
            old.refreshToken = "next"
            XCTAssertEqual(try store.credential(for: api.id), .oauth(old))
        }
    }

    func testReuseFiltersKnownIdentityAndSeparatesOrganizationsWithTheSameEmail() throws {
        let vault = HookedVault()
        let store = makeAccountStore(vault: vault)
        let api = try store.add(kind: .mistralAPI, label: "Work", credential: mistralCredential(session: UUID()))
        let email = "test@example.org"
        let match = try store.add(kind: .mistralVibe, label: email, credential: mistralCredential(session: UUID()))
        try store.add(kind: .mistralVibe, label: email, credential: mistralCredential(session: UUID(), org: "other"))
        let flow = AddAccountFlow(store: store, signingInAgainTo: api)
        flow.startSigningInAgain()
        XCTAssertEqual(flow.reusableAccounts.map(\.id), [match.id])
        let add = AddAccountFlow(store: store)
        add.choose(.mistralAPI)
        XCTAssertEqual(add.reusableAccounts.map(\.label), ["\(email) · org", "\(email) · other"])
    }

    func testUnreadableIdentityFailsClosedAndFailedMigrationRemovesOnlyUnlinkedItem() async throws {
        let vault = HookedVault()
        let store = makeAccountStore(vault: vault)
        let legacy = try store.add(kind: .mistralAPI, label: "Old", credential: .apiKey("old"))
        let candidate = mistralCredential(session: UUID())
        let session = try XCTUnwrap(candidate.mistralSessionID)
        let http = RoutingHTTPClient { _ in .json(#"{"api_budget":{"included":false}}"#) }
        let app = AppContainer.forTesting(accounts: store, defaults: isolatedDefaults(), http: http)
        vault.onLoad.value = { _ in throw CredentialVaultError.missingCredential }
        do {
            try await app.replaceCredential(candidate, for: legacy.cardID)
            XCTFail("Ignored unreadable identity")
        } catch { }
        XCTAssertTrue(http.requests.isEmpty)
        vault.onLoad.value = nil
        let fail = TestSwitch(true)
        vault.onDelete.value = { _ in
            if fail.value {
                fail.value = false
                throw CredentialVaultError.missingCredential
            }
        }
        XCTAssertThrowsError(try store.replaceCredential(candidate, for: legacy.id))
        XCTAssertNil(try vault.load(session))
        XCTAssertEqual(try vault.load(legacy.id), .apiKey("old"))
        try store.add(kind: .mistralVibe, label: "Shared", credential: candidate)
        fail.value = true
        XCTAssertThrowsError(try store.replaceCredential(candidate, for: legacy.id))
        XCTAssertEqual(try vault.load(session), candidate)
    }
}

extension MistralLoginTests {
    func testStringAllowanceFlagsOverrideLegacyAmounts() throws {
        for mapper in [MistralUsageMapper.api, .vibe] {
            let included = #"{"\#(mapper.rawValue)":{"included":"true","initial_budget":0,"usage_percentage":12}}"#
            let excluded = #"{"\#(mapper.rawValue)":{"included":"false","initial_budget":1,"usage_percentage":12}}"#
            XCTAssertEqual(try mapper.map(Data(included.utf8)).lines, [.percent("Monthly", 12, periodMs: MetricPeriod.monthMs)])
            XCTAssertTrue(try mapper.map(Data(excluded.utf8)).lines.isEmpty)
        }
    }

    func testMissingLinkedIdentityPreventsReuseAndInPlaceReplacement() async throws {
        let vault = InMemoryCredentialVault()
        let store = makeAccountStore(vault: vault)
        let api = try store.add(kind: .mistralAPI, label: "Work", credential: mistralCredential(session: UUID()))
        let unrelated = mistralCredential(session: UUID(), org: "other")
        try store.add(kind: .mistralVibe, label: "Other", credential: unrelated)
        try vault.delete(api.credentialID)
        let flow = AddAccountFlow(store: store, openURL: { _ in XCTFail() }, signingInAgainTo: api)
        flow.startSigningInAgain()
        XCTAssertTrue(flow.reusableAccounts.isEmpty)
        XCTAssertNotNil(flow.errorMessage)
        let http = RoutingHTTPClient { _ in .json("{}") }
        let app = AppContainer.forTesting(accounts: store, defaults: isolatedDefaults(), http: http)
        do {
            try await app.replaceCredential(unrelated, for: api.cardID)
            XCTFail("Accepted an unverified replacement")
        } catch { }
        XCTAssertEqual(store.account(cardID: api.cardID), api)
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testIDLessRotationAfterProactiveRenewalPreservesLatestIDAndExpiry() async throws {
        let store = makeAccountStore()
        guard case .oauth(var old) = mistralCredential(session: UUID(), refresh: "first") else { return XCTFail() }
        old.expiresAt = Date().addingTimeInterval(30)
        let api = try store.add(kind: .mistralAPI, label: "Work", credential: .oauth(old))
        let id = idToken
        let http = RoutingHTTPClient { request in
            if request.url == MistralLogin.tokenURL {
                let body = String(decoding: request.body ?? Data(), as: UTF8.self)
                if body.contains("refresh_token=first") {
                    return .json(#"{"access_token":"unused","refresh_token":"second","id_token":"\#(id)"}"#)
                }
                XCTAssertTrue(body.contains("refresh_token=second"))
                return .json(#"{"access_token":"unused","refresh_token":"third"}"#)
            }
            XCTAssertEqual(request.headers["Authorization"], "Bearer \(id)")
            return .status(401)
        }
        let result = await AccountProviderRuntime(account: api, vault: store.credentialVault, http: http).refresh()
        XCTAssertEqual(result.failure?.message, ProviderError.signInExpired(.mistralAPI).localizedDescription)
        XCTAssertEqual(http.requests.count, 3)
        guard case .oauth(let saved) = try store.credential(for: api.id) else { return XCTFail() }
        XCTAssertEqual(saved.accessToken, id)
        XCTAssertEqual(saved.refreshToken, "third")
        XCTAssertEqual(saved.expiresAt, ProviderParse.jwtExpiry(id))
    }
}
