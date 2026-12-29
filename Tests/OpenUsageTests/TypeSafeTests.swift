import WebKit
import XCTest
@testable import OpenUsage

@MainActor
final class TypeSafeTests: XCTestCase {
    func testOnlyConsoleBillingCanReadUsage() throws {
        XCTAssertTrue(TypeSafeWeb.isBilling(TypeSafeWeb.billing))
        XCTAssertTrue(TypeSafeWeb.isBilling(try XCTUnwrap(URL(string: "https://console.typesafe.ai:443/billing/?test=1"))))
        for url in [
            "http://console.typesafe.ai/billing", "https://console.typesafe.ai:444/billing",
            "https://console.typesafe.ai.example.com/billing", "https://console.typesafe.ai@example.com/billing",
            "https://x@console.typesafe.ai/billing", "https://console.typesafe.ai/billing/other",
            "https://console.typesafe.ai/login?next=/billing"
        ] {
            XCTAssertFalse(TypeSafeWeb.isBilling(try XCTUnwrap(URL(string: url))), url)
        }
    }

    func testGoogleSignInHasAnEmailHintForMainFrameAndPopup() throws {
        let google = try XCTUnwrap(URL(string: "https://accounts.google.com/o/oauth2/v2/auth"))
        for frame: Bool? in [true, nil] {
            let error = try XCTUnwrap(TypeSafeWeb.loginError(for: google, mainFrame: frame))
            XCTAssertTrue(error.message.english.contains("TypeSafe email"))
        }
        XCTAssertNil(TypeSafeWeb.loginError(for: google, mainFrame: false))
        XCTAssertNil(TypeSafeWeb.loginError(for: TypeSafeWeb.billing, mainFrame: true))
    }

    func testIsolatedScriptReadsOnlyBillingAmountsWithoutFollowingRedirects() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        let script = """
        const location = {origin, pathname: "/billing"};
        const fetch = async (url, options) => {
            if (url !== "https://console.typesafe.ai/api/billing/overview" ||
                options.mode !== "same-origin" || options.credentials !== "same-origin" ||
                options.redirect !== "manual" || options.referrerPolicy !== "same-origin" ||
                options.referrer !== "https://console.typesafe.ai/billing") throw new Error();
            if (responseType === "limited")
                return {ok: false, status: 429, headers: new Headers({"Retry-After": "42"})};
            if (responseType === "challenge")
                return {ok: false, status: 403, headers: new Headers({"cf-mitigated": "challenge"})};
            return {
                ok: true, status: 200, type: responseType, headers: new Headers(),
                json: async () => ({billing: {balance: 0, spent: "4.25", other: "ignored"}})
            };
        };
        \(TypeSafeUsageMapper.script)
        """
        func read(_ origin: String, _ responseType: String) async throws -> [String: String] {
            try await withCheckedThrowingContinuation { continuation in
                let arguments = ["origin": origin, "responseType": responseType]
                web.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { result in
                    continuation.resume(with: result.flatMap { value in
                        Result { try XCTUnwrap(value as? [String: String]) }
                    })
                }
            }
        }
        let fields = try await read("https://console.typesafe.ai", "basic")
        XCTAssertEqual(fields, ["status": "200", "balance": "0", "spent": "4.25"])
        let blocked = try await read("https://example.com", "basic")
        XCTAssertEqual(blocked, [:])
        let redirect = try await read("https://console.typesafe.ai", "opaqueredirect")
        XCTAssertEqual(redirect, ["status": "401"])
        let limited = try await read("https://console.typesafe.ai", "limited")
        XCTAssertThrowsError(try TypeSafeUsageMapper.usage(limited)) {
            XCTAssertEqual($0 as? ProviderError, .rateLimited(retryAfter: 42))
        }
        let challenge = try await read("https://console.typesafe.ai", "challenge")
        XCTAssertThrowsError(try TypeSafeUsageMapper.usage(challenge)) {
            guard case ProviderError.unavailable = $0 else { return XCTFail("Expected browser verification") }
        }
    }

    func testInvalidAmountsExpiryAndServerErrors() {
        for invalid in ["NaN", "inf", "", "1e999", "true", "1.0x"] {
            XCTAssertThrowsError(try TypeSafeUsageMapper.usage(["status": "200", "balance": invalid, "spent": "0"]))
        }
        XCTAssertThrowsError(try TypeSafeUsageMapper.usage(["status": "200", "balance": "0"]))
        for (status, error) in [
            ("401", ProviderError.signInExpired(.typesafe)), ("403", .signInExpired(.typesafe)),
            ("429", .rateLimited(retryAfter: nil)), ("503", .requestFailed(503))
        ] {
            XCTAssertThrowsError(try TypeSafeUsageMapper.usage(["status": status])) { XCTAssertEqual($0 as? ProviderError, error) }
        }
    }

    func testBillingUsesAccountStoreAndExportsDollarsInDashboardOrder() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let store = AccountStore(defaults: defaults, vault: vault)
        let session = UUID()
        let account = try store.add(kind: .typesafe, label: "Work", credential: .typeSafe(session))
        let restored = try XCTUnwrap(AccountStore.load(from: defaults).accounts.first)
        XCTAssertEqual(account, restored)
        XCTAssertNil(try vault.load(account.id))
        let runtime = AccountProviderRuntime(account: restored, vault: vault)
        runtime.readTypeSafe = { id in
            XCTAssertEqual(id, session)
            return try TypeSafeUsageMapper.usage(["status": "200", "balance": "0", "spent": "5.25"])
        }
        let snapshot = try await runtime.refresh().get()
        XCTAssertEqual(snapshot.lines.map(\.label), ["Balance", "Cycle Spend"])
        XCTAssertEqual(runtime.widgetDescriptors.map(\.metricLabel), snapshot.lines.map(\.label))
        let data = LimitsEnvelope(providers: [account.provider], snapshots: [account.cardID: snapshot]).data
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains(#""balance":{"available":0,"kind":"balance","unit":"usd"}"#), json)
        XCTAssertTrue(json.contains(#""cycleSpend":{"kind":"consumption","unit":"usd","used":5.25}"#), json)
    }

    func testSignInAgainChecksNewStoreBeforeReplacingExpiredSession() async throws {
        let defaults = isolatedDefaults()
        var removed: [UUID] = []
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault(), removeWebSession: { removed.append($0) })
        let old = UUID(), new = UUID(), failed = UUID()
        let account = try store.add(kind: .typesafe, label: "Work", credential: .typeSafe(old))
        let app = AppContainer.forTesting(accounts: store, defaults: defaults)
        let runtime = try XCTUnwrap(app.dataStore.providersByID[account.cardID] as? AccountProviderRuntime)
        runtime.readTypeSafe = { id in
            if id == failed { throw ProviderError.signInExpired(.typesafe) }
            XCTAssertEqual(id, new)
            return try TypeSafeUsageMapper.usage(["status": "200", "balance": "10", "spent": "0"])
        }
        do {
            try await app.replaceCredential(.typeSafe(failed), for: account.cardID)
            XCTFail("Accepted an expired session")
        } catch ProviderError.signInExpired {}
        store.finishSignIn(.typeSafe(failed), cli: nil)
        XCTAssertEqual(try store.credential(for: account.id), .typeSafe(old))
        try await app.replaceCredential(.typeSafe(new), for: account.cardID)
        store.finishSignIn(.typeSafe(new), cli: nil)
        XCTAssertEqual(try store.credential(for: account.id), .typeSafe(new))
        let replacement = try XCTUnwrap(app.dataStore.providersByID[account.cardID] as? AccountProviderRuntime)
        let saved = try await replacement.loadCredential()
        XCTAssertEqual(saved, .typeSafe(new))
        let cache = ProviderSnapshotCache(userDefaults: defaults)
        cache.save(app.dataStore.snapshots)
        XCTAssertEqual(cache.load(for: [replacement.provider])[account.cardID]?.typeSafeSessionID, new)
        XCTAssertTrue(cache.load(for: [account.provider]).isEmpty)
        try store.remove(account.id)
        XCTAssertEqual(removed, [failed, old, new])
    }

    func testInterruptedLoginCleanupKeepsSavedStores() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let store = AccountStore(defaults: defaults, vault: vault)
        let live = UUID(), orphan = UUID()
        let cleanup = WebSessionCleanup(defaults: defaults)
        cleanup.register(live)
        try store.add(kind: .typesafe, label: "Work", credential: .typeSafe(live))
        XCTAssertTrue(cleanup.candidates.isEmpty)
        cleanup.register(orphan)
        cleanup.enqueue(live)
        cleanup.recoverInterruptedLogins()
        var removed: [UUID] = []
        await cleanup.retry(vault: vault) { removed.append($0) }
        XCTAssertEqual(removed, [orphan])
    }
}
