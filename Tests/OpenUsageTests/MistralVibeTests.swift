import XCTest
@testable import OpenUsage

@MainActor
final class MistralVibeTests: XCTestCase {
    func testVibeWindowsInDashboardOrder() async throws {
        let kind = try XCTUnwrap(ProviderKind(rawValue: "mistral-vibe"))
        let http = RoutingHTTPClient { request in
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.headers["Authorization"], "Bearer sample")
            XCTAssertEqual(request.headers["x-external-organization-id"], "org")
            XCTAssertEqual(request.headers["x-external-workspace-id"], "ws")
            if request.url.absoluteString == "https://api.mistral.ai/v1/billing/subscription" {
                return .json(#"{"plan_name":"INDIVIDUAL","enterprise":"false"}"#)
            }
            XCTAssertEqual(request.url.absoluteString, "https://api.mistral.ai/v1/billing/budget")
            return .json(#"""
            {"api_budget":{"usage_percentage":99},"vibe_budget":{
              "usage_percentage":"42.5","reset_at":"2026-08-01T00:00:00Z",
              "windows":[
                {"name":"month","usage_percentage":42.5,"resets_at":"2026-08-01T00:00:00Z"},
                {"name":"week","usage_percentage":"30","resets_at":"2026-07-28T02:00:00Z"},
                {"name":"5h","usage_percentage":18,"resets_at":"2026-07-22T13:00:00Z"}
              ]}}
            """#)
        }
        let runtime = try AccountProviderRuntime.forTesting(kind, credential: mistralCredential(), http: http)
        let snapshot = try await runtime.refresh().get()
        XCTAssertEqual(snapshot.plan, "Individual")
        XCTAssertEqual(runtime.widgetDescriptors.map(\.key), ["session", "weekly", "monthly"])
        XCTAssertEqual(snapshot.lines, [
            .percent("Session", 18, resetsAt: ProviderParse.date("2026-07-22T13:00:00Z"), periodMs: MetricPeriod.sessionMs),
            .percent("Weekly", 30, resetsAt: ProviderParse.date("2026-07-28T02:00:00Z"), periodMs: MetricPeriod.weekMs),
            .percent("Monthly", 42.5, resetsAt: ProviderParse.date("2026-08-01T00:00:00Z"), periodMs: MetricPeriod.monthMs)
        ])
    }

    func testPlanUsesOnlyReportedNamesAndExplicitEnterpriseFlag() throws {
        for (body, expected) in [
            (#"{"plan_name":"FREE"}"#, "Free"),
            (#"{"plan_name":"EDU","enterprise":false}"#, "Edu"),
            (#"{"plan_name":"TEAM","enterprise":"false"}"#, "Team"),
            (#"{"plan_name":"TEAM","enterprise":true}"#, "Enterprise"),
            (#"{"plan_name":"FREE","enterprise":"true"}"#, "Enterprise")
        ] {
            XCTAssertEqual(try MistralUsageMapper.vibe.plan(Data(body.utf8)), expected)
        }
        for body in ["{}", #"{"plan_name":"UNKNOWN"}"#, #"{"enterprise":1}"#, #"{"error":"private","plan_name":"TEAM"}"#] {
            XCTAssertThrowsError(try MistralUsageMapper.vibe.plan(Data(body.utf8)))
        }
    }

    func testSubscriptionFailureKeepsUsageAndLastPlanUntilNextHourlyOrForcedRead() async throws {
        let clock = TestSwitch(Date())
        let subscription = TestSwitch(HTTPResponse.status(403))
        let http = RoutingHTTPClient { request in
            if request.url.path == "/v1/billing/subscription" { return subscription.value }
            return .json(#"{"vibe_budget":{"usage_percentage":12}}"#)
        }
        let runtime = try AccountProviderRuntime.forTesting(.mistralVibe, credential: mistralCredential(), http: http, now: { clock.value })
        let first = try await runtime.refresh().get()
        XCTAssertNil(first.plan)
        XCTAssertEqual(first.lines, [.percent("Monthly", 12, periodMs: MetricPeriod.monthMs)])
        XCTAssertNil(first.notice)
        subscription.value = .json(#"{"plan_name":"TEAM"}"#)
        clock.value.addTimeInterval(300)
        let cached = try await runtime.refresh().get()
        XCTAssertNil(cached.plan)
        clock.value.addTimeInterval(3300)
        let fresh = try await runtime.refresh().get()
        XCTAssertEqual(fresh.plan, "Team")
        subscription.value = .status(401)
        runtime.forgetHourlyReads()
        let forced = try await runtime.refresh().get()
        XCTAssertEqual(forced.plan, "Team")
        XCTAssertEqual(forced.lines, first.lines)
        XCTAssertEqual(http.requests.filter { $0.url.path == "/v1/billing/subscription" }.count, 3)
    }

    func testDeniedBudgetStillShowsPlanAndNotice() async throws {
        let http = RoutingHTTPClient { request in
            request.url.path == "/v1/billing/subscription" ? .json(#"{"plan_name":"EDU"}"#) : .status(403)
        }
        let runtime = try AccountProviderRuntime.forTesting(.mistralVibe, credential: mistralCredential(), http: http)
        for _ in 0..<2 {
            let snapshot = try await runtime.refresh().get()
            XCTAssertEqual(snapshot.plan, "Edu")
            XCTAssertTrue(snapshot.lines.isEmpty)
            XCTAssertEqual(snapshot.notice, "Mistral denied access to the Vibe budget. Check your seat and permissions.")
        }
        XCTAssertEqual(http.requests.filter { $0.url.path == "/v1/billing/subscription" }.count, 1)
    }

    func testSubscriptionRetryAfterSurvivesManualRefreshWithoutHoldingBudget() async throws {
        let clock = TestSwitch(Date())
        let subscription = TestSwitch(HTTPResponse.status(429, headers: ["retry-after": "120"]))
        let http = RoutingHTTPClient { request in
            if request.url.path == "/v1/billing/subscription" { return subscription.value }
            return .json(#"{"vibe_budget":{"usage_percentage":12}}"#)
        }
        let runtime = try AccountProviderRuntime.forTesting(.mistralVibe, credential: mistralCredential(), http: http, now: { clock.value })
        let first = try await runtime.refresh().get()
        subscription.value = .json(#"{"plan_name":"TEAM"}"#)
        clock.value.addTimeInterval(119)
        runtime.forgetHourlyReads()
        let waiting = try await runtime.refresh().get()
        XCTAssertNil(waiting.plan)
        XCTAssertEqual(waiting.lines, first.lines)
        clock.value.addTimeInterval(1)
        runtime.forgetHourlyReads()
        let ready = try await runtime.refresh().get()
        XCTAssertEqual(ready.plan, "Team")
        XCTAssertEqual(http.requests.map { $0.url.lastPathComponent }, ["budget", "subscription", "budget", "budget", "subscription"])
    }

    func testHeaderlessSubscriptionRateLimitsBackOffAcrossManualRefreshes() async throws {
        let clock = TestSwitch(Date())
        let http = RoutingHTTPClient { request in
            if request.url.path == "/v1/billing/subscription" { return .status(429) }
            return .json(#"{"vibe_budget":{"usage_percentage":12}}"#)
        }
        let runtime = try AccountProviderRuntime.forTesting(.mistralVibe, credential: mistralCredential(), http: http, now: { clock.value })
        for attempt in 1...2 {
            runtime.forgetHourlyReads()
            _ = try await runtime.refresh().get()
            clock.value.addTimeInterval(RefreshBackoff.delay(failures: attempt) - 1)
            runtime.forgetHourlyReads()
            let waiting = try await runtime.refresh().get()
            XCTAssertEqual(waiting.lines.count, 1)
            XCTAssertEqual(http.requests.filter { $0.url.path == "/v1/billing/subscription" }.count, attempt)
            clock.value.addTimeInterval(1)
        }
    }

    func testMonthlyOnlyAcceptsNumbersAndNumericStrings() throws {
        for value in ["42.5", #""42.5""#] {
            let body = #"{"vibe_budget":{"usage_percentage":\#(value),"reset_at":"2026-08-01T00:00:00Z"}}"#
            let usage = try MistralUsageMapper.vibe.map(Data(body.utf8))
            XCTAssertEqual(usage.lines, [
                .percent("Monthly", 42.5, resetsAt: ProviderParse.date("2026-08-01T00:00:00Z"), periodMs: MetricPeriod.monthMs)
            ])
        }
    }

    func testNullResetStaysUnsetAndAbsentWeekIsOmitted() throws {
        let body = #"""
        {"vibe_budget":{"usage_percentage":8,"reset_at":"2026-08-01T00:00:00Z",
            "windows":[{"name":"5h","usage_percentage":0,"resets_at":null}]}}
        """#
        let lines = try MistralUsageMapper.vibe.map(Data(body.utf8)).lines
        XCTAssertEqual(lines.map(\.label), ["Session", "Monthly"])
        XCTAssertEqual(lines.first, .percent("Session", 0, periodMs: MetricPeriod.sessionMs))
    }

    func testMissingOrMalformedVibeBudgetFails() {
        for body in [
            #"{"vibe_budget":"wrong"}"#,
            #"{"vibe_budget":{"usage_percentage":true,"reset_at":"2026-08-01T00:00:00Z"}}"#,
            #"{"vibe_budget":{"usage_percentage":-1,"reset_at":"bad date"}}"#
        ] {
            XCTAssertThrowsError(try MistralUsageMapper.vibe.map(Data(body.utf8))) { error in
                XCTAssertEqual(error as? ProviderError, .invalidResponse)
            }
        }
    }

    func testExpiredSessionAndUnavailableSeatDoNotExposeSecrets() async throws {
        for (status, expected) in [
            (401, "Mistral Vibe sign-in expired. Sign in again to keep reading usage."),
            (403, "Mistral denied access to the Vibe budget. Check your seat and permissions.")
        ] {
            let http = RoutingHTTPClient { _ in .json(#"{"error":"private body"}"#, status: status) }
            let runtime = try AccountProviderRuntime.forTesting(.mistralVibe, credential: mistralCredential(), http: http)
            let result = await runtime.refresh()
            if status == 403 {
                XCTAssertEqual(try result.get().notice, expected)
            } else {
                XCTAssertEqual(result.failure?.message, expected)
                XCTAssertEqual(result.failure?.logMessage, expected)
            }
        }
    }

    func testNoIncludedAllowanceIsDifferentFromZeroUsage() throws {
        for amount in ["0", #""-1""#, #""0""#, "100"] {
            let body = #"{"vibe_budget":{"initial_budget":\#(amount),"usage_percentage":0,"reset_at":"2026-08-01T00:00:00Z"}}"#
            let data = Data(body.utf8)
            if amount == "100" {
                XCTAssertEqual(try MistralUsageMapper.vibe.map(data).lines, [
                    .percent("Monthly", 0, resetsAt: ProviderParse.date("2026-08-01T00:00:00Z"), periodMs: MetricPeriod.monthMs)
                ])
            } else {
                XCTAssertTrue(try MistralUsageMapper.vibe.map(data).lines.isEmpty)
            }
        }
    }

    func testMissingMonthlyAndInvalidWindowsPreserveOtherValues() throws {
        let body = #"""
        {"vibe_budget":{"included":true,"windows":[null,{"name":"week"},{"name":"5h","usage_percentage":0},
            {"name":"month","usage_percentage":31}]}}
        """#
        XCTAssertEqual(try MistralUsageMapper.vibe.map(Data(body.utf8)).lines, [
            .percent("Session", 0, periodMs: MetricPeriod.sessionMs),
            .percent("Monthly", 31, periodMs: MetricPeriod.monthMs)
        ])
    }
}
