import XCTest
@testable import OpenUsage

@MainActor
final class MistralAPITests: XCTestCase {
    func testSharedSignInKeepsAccountsAndBudgetsSeparate() async throws {
        let kind = ProviderKind.mistralAPI
        let vault = InMemoryCredentialVault()
        let store = AccountStore(defaults: isolatedDefaults(), vault: vault)
        let credential = mistralCredential(session: UUID())
        let vibe = try store.add(kind: .mistralVibe, label: "Vibe", credential: credential)
        let http = RoutingHTTPClient { request in
            XCTAssertEqual(request.headers["x-external-organization-id"], "org")
            XCTAssertEqual(request.headers["x-external-workspace-id"], "ws")
            XCTAssertEqual(request.method, "GET")
            if request.url.path == "/v1/billing/subscription" { return .json(#"{"plan_name":"TEAM","payg_enabled":true,"vibe_payg_enabled":true}"#) }
            XCTAssertEqual(request.url.absoluteString, "https://api.mistral.ai/v1/billing/budget")
            XCTAssertEqual(request.headers["Authorization"], "Bearer sample")
            return .json(#"""
            {"api_budget":{"initial_budget":"100","usage_percentage":"42.5","reset_at":"2026-08-01T00:00:00Z"},
             "vibe_budget":{"usage_percentage":77,"reset_at":"2026-08-12T00:00:00Z"}}
            """#)
        }
        let flow = AddAccountFlow(store: store, openURL: { _ in XCTFail("Opened the browser") })
        flow.choose(kind)
        XCTAssertEqual(flow.reusableAccounts.map(\.id), [vibe.id])
        flow.reuse(try XCTUnwrap(flow.reusableAccounts.first))
        while flow.isWorking { await Task.yield() }
        XCTAssertTrue(flow.isFinished)
        let api = try XCTUnwrap(store.accounts.last)
        XCTAssertEqual(api.mistralSessionID, vibe.mistralSessionID)
        XCTAssertNotEqual(api.cardID, vibe.cardID)
        let runtime = AccountProviderRuntime(account: api, vault: vault, http: http)
        let snapshot = try await runtime.refresh().get()
        XCTAssertEqual(runtime.widgetDescriptors.map(\.key), ["monthly", "prepaid"])
        XCTAssertEqual(snapshot.lines, [
            .percent("Monthly", 42.5, resetsAt: ProviderParse.date("2026-08-01T00:00:00Z"), periodMs: MetricPeriod.monthMs)
        ])
        let other = try await AccountProviderRuntime(account: vibe, vault: vault, http: http).refresh().get()
        try store.remove(vibe.id)
        let remaining = try await runtime.refresh().get()
        XCTAssertEqual(remaining.lines, snapshot.lines)
        XCTAssertEqual(snapshot.plan, "Team · PAYG")
        XCTAssertEqual(remaining.plan, snapshot.plan)
        XCTAssertEqual(other.plan, "Team")
        XCTAssertEqual(http.requests.filter { $0.url.path == "/v1/billing/subscription" }.count, 2)
        try store.remove(api.id)
        XCTAssertNil(try vault.load(api.credentialID))
        XCTAssertEqual(other.lines, [
            .percent("Monthly", 77, resetsAt: ProviderParse.date("2026-08-12T00:00:00Z"), periodMs: MetricPeriod.monthMs)
        ])
    }

    func testOrganizationPlanOnlyAddsExplicitAPIPayAsYouGo() throws {
        for (body, expected) in [
            (#"{"plan_name":"FREE","payg_enabled":"true","vibe_payg_enabled":false}"#, "Free · PAYG"),
            (#"{"plan_name":"INDIVIDUAL","payg_enabled":false,"vibe_payg_enabled":true}"#, "Individual"),
            (#"{"plan_name":"EDU","payg_enabled":"false"}"#, "Edu"),
            (#"{"plan_name":"TEAM","enterprise":"true","payg_enabled":true}"#, "Enterprise · PAYG"),
            (#"{"plan_name":"FREE","enterprise":true}"#, "Enterprise"),
            (#"{"plan_name":"FREE","payg_enabled":1}"#, "Free"),
            (#"{"plan_name":"TEAM","vibe_payg_enabled":"true"}"#, "Team")
        ] {
            XCTAssertEqual(try MistralUsageMapper.api.plan(Data(body.utf8)), expected)
        }
        XCTAssertThrowsError(try MistralUsageMapper.api.plan(Data(#"{"payg_enabled":true}"#.utf8)))
    }

    func testSubscriptionBackoffKeepsPlanAndBudgetNotice() async throws {
        let subscription = TestSwitch(HTTPResponse.json(#"{"plan_name":"FREE","payg_enabled":true}"#))
        let http = RoutingHTTPClient { request in
            if request.url.path == "/v1/billing/subscription" { return subscription.value }
            return .json(#"{"api_budget":{"included":false}}"#)
        }
        let runtime = try AccountProviderRuntime.forTesting(.mistralAPI, credential: mistralCredential(), http: http)
        for _ in 0..<3 {
            runtime.forgetHourlyReads()
            let snapshot = try await runtime.refresh().get()
            XCTAssertEqual(snapshot.plan, "Free · PAYG")
            XCTAssertEqual(snapshot.notice, "This account has no included Mistral API budget.")
            XCTAssertTrue(snapshot.lines.isEmpty)
            subscription.value = .status(429, headers: ["retry-after": "120"])
        }
        XCTAssertEqual(http.requests.filter { $0.url.path == "/v1/billing/subscription" }.count, 2)
    }

    func testLinkedCardsShareSubscriptionWaitEvenWhenAnEarlierRequestSucceedsLate() async throws {
        let clock = TestSwitch(Date())
        let store = makeAccountStore()
        let login = mistralCredential(session: UUID())
        let api = try store.add(kind: .mistralAPI, label: "API", credential: login)
        let vibe = try store.add(kind: .mistralVibe, label: "Vibe", credential: login)
        let gate = HeldResponse()
        let apiHTTP = RoutingHTTPClient { request in
            if request.url.path == "/v1/billing/subscription" {
                await gate.hold()
                return .json(#"{"plan_name":"FREE","payg_enabled":true}"#)
            }
            return .json(#"{"api_budget":{"included":true,"usage_percentage":23}}"#)
        }
        let vibeHTTP = RoutingHTTPClient { request in
            if request.url.path == "/v1/billing/subscription" { return .status(429, headers: ["retry-after": "120"]) }
            return .json(#"{"vibe_budget":{"usage_percentage":12}}"#)
        }
        let first = AccountProviderRuntime(account: api, vault: store.credentialVault, http: apiHTTP, now: { clock.value })
        let second = AccountProviderRuntime(account: vibe, vault: store.credentialVault, http: vibeHTTP, now: { clock.value })
        let pending = Task { await first.refresh() }
        await gate.waitUntilHeld()
        let limited = await second.refresh()
        await gate.release()
        let late = try await pending.value.get()
        XCTAssertNil(try limited.get().plan)
        XCTAssertEqual(late.plan, "Free · PAYG")
        first.forgetHourlyReads()
        let waiting = try await first.refresh().get()
        XCTAssertEqual(waiting.lines, late.lines)
        XCTAssertEqual(waiting.plan, late.plan)
        XCTAssertEqual(apiHTTP.requests.map { $0.url.lastPathComponent }, ["budget", "subscription", "budget"])
        clock.value.addTimeInterval(120)
        _ = try await first.refresh().get()
        XCTAssertEqual(apiHTTP.requests.last?.url.lastPathComponent, "subscription")
    }

    func testNumericAndStringPercentagesIncludeBothLimits() async throws {
        for value in [0.0, 23.5, 100.0] {
            for raw in [String(value), "\"\(value)\""] {
                let body = #"{"api_budget":{"initial_budget":100,"usage_percentage":\#(raw),"reset_at":"2026-08-01T00:00:00Z"}}"#
                let result = try await refresh(body)
                XCTAssertEqual(try result.get().lines, [
                    .percent("Monthly", value, resetsAt: ProviderParse.date("2026-08-01T00:00:00Z"), periodMs: MetricPeriod.monthMs)
                ])
            }
        }
    }

    func testMissingOrInvalidAPIBudgetDoesNotShowUsage() async throws {
        for body in [
            #"{"api_budget":[]}"#,
            #"{"api_budget":{"usage_percentage":0,"reset_at":"2026-08-01T00:00:00Z"}}"#,
            #"{"api_budget":{"initial_budget":"bad","usage_percentage":0,"reset_at":"2026-08-01T00:00:00Z"}}"#,
            #"{"api_budget":{"initial_budget":100,"usage_percentage":101,"reset_at":"2026-08-01T00:00:00Z"}}"#,
            #"{"api_budget":{"initial_budget":100,"usage_percentage":true,"reset_at":null}}"#
        ] {
            let result = try await refresh(body)
            XCTAssertEqual(result.failure?.message, ProviderError.invalidResponse.localizedDescription)
        }
        for amount in ["0", #""-1""#] {
            let body = #"{"api_budget":{"initial_budget":\#(amount),"usage_percentage":0,"reset_at":"2026-08-01T00:00:00Z"}}"#
            let result = try await refresh(body)
            XCTAssertEqual(try result.get().notice, "This account has no included Mistral API budget.")
            XCTAssertTrue(try result.get().lines.isEmpty)
        }
    }

    func testExpiredSessionAndUnavailableSeatDoNotExposeSecrets() async throws {
        for (status, expected) in [
            (401, "Mistral API sign-in expired. Sign in again to keep reading usage."),
            (403, "Mistral denied access to the API budget. Check your seat and permissions.")
        ] {
            let result = try await refresh(#"{"error":"private body"}"#, status: status)
            if status == 403 {
                XCTAssertEqual(try result.get().notice, expected)
            } else {
                XCTAssertEqual(result.failure?.message, expected)
                XCTAssertEqual(result.failure?.logMessage, expected)
            }
        }
    }

    private func refresh(_ body: String, status: Int = 200) async throws -> Result<ProviderSnapshot, RefreshFailure> {
        let http = RoutingHTTPClient { _ in .json(body, status: status) }
        let runtime = try AccountProviderRuntime.forTesting(.mistralAPI, credential: mistralCredential(), http: http)
        return await runtime.refresh()
    }
}
