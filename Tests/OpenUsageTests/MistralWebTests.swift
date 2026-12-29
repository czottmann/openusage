import XCTest
@testable import OpenUsage

@MainActor
final class MistralWebTests: XCTestCase {
    private let monthly = #"{"api_budget":{"included":true,"usage_percentage":23}}"#
    private let balance = MetricValue(number: 7.25, kind: .dollars, currencyCode: "EUR")

    private func webLogin() -> AccountCredential {
        guard case .oauth(var tokens) = mistralCredential(session: UUID()) else { fatalError() }
        tokens.extras["mistral_web"] = "1"
        return .oauth(tokens)
    }

    private func client(_ body: String, status: Int = 200) -> RoutingHTTPClient {
        RoutingHTTPClient { request in
            XCTAssertEqual(request.url.host, "api.mistral.ai")
            if request.url.path == "/v1/users/me/organizations" {
                return .json(#"{"organizations":[{"id":"org"}]}"#)
            }
            if request.url.path == "/v1/billing/subscription" { return .json(#"{"plan_name":"FREE","payg_enabled":"true"}"#) }
            return .json(body, status: status)
        }
    }

    func testPrepaidNeedsEveryFieldAndKeepsZeroAndCurrency() {
        let fields = ["status": "checked", "wallet_amount": "0.1", "credit_notes_amount": "0.2",
                      "ongoing_usage_balance": "0.3", "currency": "EUR"]
        guard case .amount(let zero) = MistralPrepaid.parse(fields) else { return XCTFail() }
        XCTAssertEqual(zero, MetricValue(number: 0, kind: .dollars, currencyCode: "EUR"))
        for key in fields.keys {
            var partial = fields
            partial[key] = nil
            guard case .unavailable = MistralPrepaid.parse(partial) else { return XCTFail(key) }
        }
        for invalid in ["NaN", "", "true", "3,4", "1.0x"] {
            var partial = fields
            partial["wallet_amount"] = invalid
            guard case .unavailable = MistralPrepaid.parse(partial) else { return XCTFail(invalid) }
        }
        guard case .unavailable = MistralPrepaid.parse(["status": "HTTP 403"]) else { return XCTFail() }
    }

    func testBalanceSurvivesAbsentDeniedAndExpiredBudgetAndExportsCurrency() async throws {
        for (body, status) in [(monthly, 200), ("{}", 200), (#"{"api_budget":{"included":false}}"#, 200),
                               ("{}", 403), ("{}", 401), ("{}", 503)] {
            let store = makeAccountStore()
            let api = try store.add(kind: .mistralAPI, label: "Work", credential: webLogin())
            let runtime = AccountProviderRuntime(account: api, vault: store.credentialVault, http: client(body, status: status))
            runtime.readMistralPrepaid = { [balance] id in
                XCTAssertEqual(id, api.mistralSessionID)
                return .amount(balance)
            }
            let snapshot = try await runtime.refresh().get()
            XCTAssertEqual(snapshot.plan, status == 200 || status == 403 ? "Free · PAYG" : nil)
            XCTAssertEqual(snapshot.lines.map(\.label), body == monthly ? ["Monthly", "Prepaid"] : ["Prepaid"])
            XCTAssertEqual(snapshot.needsMistralSignIn == true, status == 401)
            let data = LimitsEnvelope(providers: [api.provider], snapshots: [api.cardID: snapshot]).data
            let json = String(decoding: data, as: UTF8.self)
            XCTAssertTrue(json.contains(#""prepaid":{"available":7.25,"kind":"balance","unit":"eur"}"#), json)
        }
    }

    func testMembershipChangesAndExpiredWebSessionKeepMonthly() async throws {
        let memberships = TestSwitch(#"{"organizations":[{"id":"org"},{"id":"other"}]}"#)
        let store = makeAccountStore()
        let api = try store.add(kind: .mistralAPI, label: "Work", credential: webLogin())
        let http = RoutingHTTPClient { [monthly] request in
            if request.url.path == "/v1/users/me/organizations" { return .json(memberships.value) }
            return .json(monthly)
        }
        let runtime = AccountProviderRuntime(account: api, vault: store.credentialVault, http: http)
        var calls = 0
        runtime.readMistralPrepaid = { [balance] _ in
            calls += 1
            return calls == 1 ? .amount(balance) : .expired
        }
        let multiple = try await runtime.refresh().get()
        XCTAssertEqual(multiple.lines.map(\.label), ["Monthly"])
        XCTAssertEqual(calls, 0)
        memberships.value = #"{"organizations":[{"id":"org"}]}"#
        let one = try await runtime.refresh().get()
        XCTAssertEqual(one.lines.map(\.label), ["Monthly", "Prepaid"])
        memberships.value = #"{"organizations":[{"id":"other"}]}"#
        let changed = try await runtime.refresh().get()
        XCTAssertEqual(changed.lines.map(\.label), ["Monthly"])
        XCTAssertEqual(calls, 1)
        memberships.value = #"{"organizations":[{"id":"org"}]}"#
        for _ in 0..<2 {
            let expired = try await runtime.refresh().get()
            XCTAssertEqual(expired.lines.map(\.label), ["Monthly"])
            XCTAssertEqual(expired.needsMistralSignIn, true)
        }
        XCTAssertEqual(calls, 2)
    }

    func testPrepaidRequiresFreshMembershipEvenAfterRestart() async throws {
        let single = #"{"organizations":[{"id":"org"}]}"#
        let multiple = #"{"organizations":[{"id":"org"},{"id":"other"}]}"#
        let response = TestSwitch(single)
        let store = makeAccountStore()
        let api = try store.add(kind: .mistralAPI, label: "Work", credential: webLogin())
        let http = RoutingHTTPClient { [monthly] request in
            guard request.url.path == "/v1/users/me/organizations" else { return .json(monthly) }
            return response.value.isEmpty ? .json("{}", status: 503) : .json(response.value)
        }
        var calls = 0
        for pass in 0...1 {
            let runtime = AccountProviderRuntime(account: api, vault: store.credentialVault, http: http)
            runtime.readMistralPrepaid = { [balance] _ in
                calls += 1
                return .amount(balance)
            }
            for body in pass == 0 ? [single, "", multiple, "", single] : ["", single] {
                response.value = body
                let snapshot = try await runtime.refresh().get()
                XCTAssertEqual(snapshot.lines.map(\.label), body == single ? ["Monthly", "Prepaid"] : ["Monthly"])
            }
            MistralSession.forget(try XCTUnwrap(api.mistralSessionID))
        }
        XCTAssertEqual(calls, 3)
    }

    func testMismatchEvictsCachedBalanceEvenWhenBudgetFails() async throws {
        for status in [401, 503] {
            let mismatch = TestSwitch(false)
            let store = makeAccountStore()
            let api = try store.add(kind: .mistralAPI, label: "Work", credential: webLogin())
            let http = RoutingHTTPClient { [monthly] request in
                if request.url.path == "/v1/users/me/organizations" {
                    return .json(mismatch.value ? #"{"organizations":[{"id":"other"}]}"# : #"{"organizations":[{"id":"org"}]}"#)
                }
                return mismatch.value ? .json("{}", status: status) : .json(monthly)
            }
            let app = AppContainer.forTesting(accounts: store, defaults: isolatedDefaults(), http: http)
            let runtime = try XCTUnwrap(app.dataStore.providersByID[api.cardID] as? AccountProviderRuntime)
            runtime.readMistralPrepaid = { [balance] _ in .amount(balance) }
            _ = await app.dataStore.refresh(providerID: api.cardID, force: true)
            XCTAssertEqual(app.dataStore.snapshots[api.cardID]?.lines.last?.label, "Prepaid")
            mismatch.value = true
            _ = await app.dataStore.refresh(providerID: api.cardID, force: true)
            let snapshot = try XCTUnwrap(app.dataStore.snapshots[api.cardID])
            XCTAssertTrue(snapshot.lines.isEmpty)
            XCTAssertNotNil(snapshot.notice)
            XCTAssertEqual(snapshot.needsMistralSignIn == true, status == 401)
            let data = LimitsEnvelope(providers: [api.provider], snapshots: [api.cardID: snapshot]).data
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(#""prepaid""#))
        }
    }

    func testInterruptedLoginCleanupWaitsForStartupAndProtectsSharedStores() async throws {
        let defaults = isolatedDefaults()
        let cleanup = WebSessionCleanup(defaults: defaults)
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault(), removeWebSession: cleanup.enqueue)
        let credential = webLogin()
        let shared = try XCTUnwrap(credential.mistralSessionID)
        let candidate = webLogin()
        let interrupted = try XCTUnwrap(candidate.mistralSessionID)
        let cancelled = UUID()
        cleanup.register(shared)
        cleanup.register(interrupted)
        try store.credentialVault.save(candidate, for: interrupted)
        cleanup.register(cancelled)
        cleanup.enqueue(cancelled)
        var removed: [UUID] = []
        await cleanup.retry(vault: store.credentialVault) { removed.append($0) }
        XCTAssertEqual(removed, [cancelled])
        XCTAssertEqual(try store.credentialVault.load(interrupted), candidate)
        XCTAssertEqual(cleanup.candidates, [shared, interrupted])
        try store.add(kind: .mistralVibe, label: "Work", credential: credential)
        XCTAssertEqual(cleanup.candidates, [interrupted])
        try store.add(kind: .mistralAPI, label: "Work", credential: credential)
        // Simulate termination between persisting the account list and clearing the marker.
        cleanup.register(shared)
        let restarted = WebSessionCleanup(defaults: defaults)
        restarted.recoverInterruptedLogins()
        await restarted.retry(vault: store.credentialVault) { removed.append($0) }
        XCTAssertEqual(removed, [cancelled, interrupted])
        XCTAssertNil(try store.credentialVault.load(interrupted))
        XCTAssertEqual(try store.credentialVault.load(shared), credential)
        XCTAssertTrue(restarted.pending.isEmpty)
        XCTAssertTrue(restarted.candidates.isEmpty)
    }

    func testCleanupRetriesCredentialFailuresBeforeRemovingWebStore() async throws {
        let defaults = isolatedDefaults()
        let cleanup = WebSessionCleanup(defaults: defaults)
        let vault = HookedVault()
        let candidate = webLogin()
        let id = try XCTUnwrap(candidate.mistralSessionID)
        try vault.save(candidate, for: id)
        cleanup.enqueue(id)
        defaults.set("unreadable", forKey: AccountStore.storageKey)
        await cleanup.retry(vault: vault) { _ in XCTFail("Could not check saved references") }
        XCTAssertEqual(cleanup.pending, [id])
        XCTAssertEqual(try vault.load(id), candidate)
        defaults.removeObject(forKey: AccountStore.storageKey)
        vault.onLoad.value = { _ in throw CredentialVaultError.missingCredential }
        await cleanup.retry(vault: vault) { _ in XCTFail("Web store removed before vault read") }
        XCTAssertEqual(cleanup.pending, [id])
        vault.onLoad.value = nil
        vault.onDelete.value = { _ in throw CredentialVaultError.missingCredential }
        await cleanup.retry(vault: vault) { _ in XCTFail("Web store removed before token deletion") }
        XCTAssertEqual(cleanup.pending, [id])
        XCTAssertEqual(try vault.load(id), candidate)
        vault.onDelete.value = nil
        let restarted = WebSessionCleanup(defaults: defaults)
        var removed: [UUID] = []
        await restarted.retry(vault: vault) { session in
            removed.append(session)
            await cleanup.retry(vault: vault) { _ in XCTFail("Concurrent cleanup repeated deletion") }
        }
        XCTAssertEqual(removed, [id])
        XCTAssertNil(try vault.load(id))
        XCTAssertTrue(restarted.pending.isEmpty)
    }

    func testCleanupPreservesHiddenReferencesAndUnrelatedCredentials() async throws {
        let defaults = isolatedDefaults()
        let cleanup = WebSessionCleanup(defaults: defaults)
        let vault = InMemoryCredentialVault()
        let hidden = UUID(), account = UUID(), unrelated = UUID(), mismatch = UUID()
        let entries = [["kind": "future", "id": account.uuidString, "mistralSessionID": hidden.uuidString]]
        defaults.set(try JSONEncoder().encode(entries), forKey: AccountStore.storageKey)
        let credentials: [UUID: AccountCredential] = [
            hidden: mistralCredential(session: hidden), account: mistralCredential(session: account),
            unrelated: .apiKey("sample"), mismatch: webLogin()
        ]
        for (id, credential) in credentials {
            try vault.save(credential, for: id)
            cleanup.enqueue(id)
        }
        var removed: Set<UUID> = []
        await cleanup.retry(vault: vault) { removed.insert($0) }
        XCTAssertEqual(removed, [mismatch, unrelated])
        for (id, credential) in credentials { XCTAssertEqual(try vault.load(id), credential) }
    }

    func testWebCleanupSurvivesFailureAndSkipsLiveStores() async throws {
        let defaults = isolatedDefaults()
        let cleanup = WebSessionCleanup(defaults: defaults)
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault(), removeWebSession: cleanup.enqueue)
        let credential = webLogin()
        let live = try XCTUnwrap(credential.mistralSessionID)
        let api = try store.add(kind: .mistralAPI, label: "Work", credential: credential)
        let vibe = try store.add(kind: .mistralVibe, label: "Work", credential: credential)
        try store.remove(api.id)
        XCTAssertTrue(cleanup.pending.isEmpty)
        cleanup.enqueue(live)
        let cancelled = webLogin()
        let orphan = try XCTUnwrap(cancelled.mistralSessionID)
        store.finishSignIn(cancelled, cli: nil)
        await cleanup.retry(vault: store.credentialVault) { id in
            XCTAssertEqual(id, orphan)
            throw ProviderError.connectionFailed
        }
        let restarted = WebSessionCleanup(defaults: defaults)
        XCTAssertEqual(restarted.pending, [orphan])
        var removed: [UUID] = []
        await restarted.retry(vault: store.credentialVault) { removed.append($0) }
        XCTAssertEqual(removed, [orphan])
        XCTAssertTrue(restarted.pending.isEmpty)
        try store.remove(vibe.id)
        XCTAssertEqual(restarted.pending, [live])
    }

    func testSharedUpgradeWithIncompleteBudgetAndCleanup() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        var removed: [UUID] = []
        let store = AccountStore(defaults: defaults, vault: vault, removeWebSession: { removed.append($0) })
        let old = mistralCredential(session: UUID())
        let api = try store.add(kind: .mistralAPI, label: "Work", credential: old)
        let vibe = try store.add(kind: .mistralVibe, label: "Vibe", credential: old)
        let app = AppContainer.forTesting(accounts: store, defaults: defaults, http: client(#"{"api_budget":{"included":true}}"#))
        let runtime = try XCTUnwrap(app.dataStore.providersByID[api.cardID] as? AccountProviderRuntime)
        runtime.readMistralPrepaid = { [balance] _ in .amount(balance) }
        let login = webLogin()
        let id = try XCTUnwrap(login.mistralSessionID)
        try await app.replaceCredential(login, for: api.cardID)
        XCTAssertEqual(app.dataStore.snapshots[api.cardID]?.lines.map(\.label), ["Prepaid"])
        XCTAssertEqual(store.accounts.map(\.id), [api.id, vibe.id])
        for card in [api, vibe] {
            let current = try XCTUnwrap(app.dataStore.providersByID[card.cardID] as? AccountProviderRuntime)
            XCTAssertEqual(current.mistralSession?.id, id)
            XCTAssertEqual(try store.credential(for: card.id), login)
        }
        XCTAssertNil(try vault.load(api.credentialID))
        store.finishSignIn(login, cli: nil)
        try store.remove(api.id)
        XCTAssertEqual(removed, [])
        try store.remove(vibe.id)
        XCTAssertEqual(removed, [id])
        let rejected = webLogin()
        store.finishSignIn(rejected, cli: nil)
        XCTAssertEqual(removed.last, rejected.mistralSessionID)
    }

    func testBlockedBillingRouteDoesNotLatchExpiry() async throws {
        let store = makeAccountStore()
        let api = try store.add(kind: .mistralAPI, label: "Work", credential: webLogin())
        let runtime = AccountProviderRuntime(account: api, vault: store.credentialVault, http: client(monthly))
        runtime.readMistralPrepaid = { _ in MistralPrepaid.parse(["status": "redirect"]) }
        let first = try await runtime.refresh().get()
        XCTAssertEqual(first.lines.map(\.label), ["Monthly"])
        XCTAssertEqual(first.needsMistralSignIn, true)
        XCTAssertFalse(runtime.mistralSession?.webExpired == true)
        runtime.readMistralPrepaid = { [balance] _ in .amount(balance) }
        let second = try await runtime.refresh().get()
        XCTAssertEqual(second.lines.map(\.label), ["Monthly", "Prepaid"])
        XCTAssertNotEqual(second.needsMistralSignIn, true)
        XCTAssertEqual(MistralWebHost(URL(string: "https://private.example/callback?code=private")!), .other)
        XCTAssertEqual(MistralWebHost(URL(string: "https://admin.mistral.ai/organization/billing")!), .admin)
        guard case .expired = MistralPrepaid.parse(["status": "HTTP 401"]) else { return XCTFail() }
    }

    func testOnlyTrustedFramesAndRedirectsCanNavigate() {
        func target(_ text: String, login: Bool, main: Bool = true, form: Bool = false) -> MistralDestination {
            mistralDestination(URL(string: text)!, login: login, method: "GET", form: form, mainFrame: main)
        }
        let challenge = "https://challenges.cloudflare.com/frame"
        XCTAssertEqual(target(challenge, login: true, main: false), .login)
        XCTAssertEqual(target(challenge, login: true), .blocked)
        XCTAssertEqual(target(challenge, login: false, main: false), .blocked)
        XCTAssertEqual(target("https://auth.mistral.ai/login", login: false), .sso)
        XCTAssertEqual(target("https://admin.mistral.ai/organization/billing", login: false), .billing)
        XCTAssertEqual(target("https://admin.mistral.ai/organization/billing", login: false, form: true), .blocked)
        XCTAssertEqual(target(MistralWeb.callback, login: true), .callback)
        XCTAssertEqual(target(MistralWeb.callback, login: false), .blocked)
        XCTAssertEqual(target(MistralWeb.callback, login: true, main: false), .blocked)
        for url in ["https://mistral.ai.example", "https://other.invalid", "https://auth.mistral.ai:1234", "http://admin.mistral.ai"] {
            XCTAssertEqual(target(url, login: true), .blocked)
            XCTAssertEqual(target(url, login: false), .blocked)
        }
    }
}
