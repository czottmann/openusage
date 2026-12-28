import XCTest
@testable import OpenUsage

@MainActor
final class MistralVibeTests: XCTestCase {
    func testVibeWindowsInDashboardOrder() async throws {
        let kind = try XCTUnwrap(ProviderKind(rawValue: "mistral-vibe"))
        let http = RoutingHTTPClient { request in
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.url.absoluteString, "https://api.mistral.ai/v1/billing/budget")
            XCTAssertEqual(request.headers["Authorization"], "Bearer sample")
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
        let runtime = try AccountProviderRuntime.forTesting(kind, credential: .apiKey("sample"), http: http)
        let snapshot = try await runtime.refresh().get()
        XCTAssertEqual(runtime.widgetDescriptors.map(\.key), ["session", "weekly", "monthly"])
        XCTAssertEqual(snapshot.lines, [
            .percent("Session", 18, resetsAt: ProviderParse.date("2026-07-22T13:00:00Z"), periodMs: MetricPeriod.sessionMs),
            .percent("Weekly", 30, resetsAt: ProviderParse.date("2026-07-28T02:00:00Z"), periodMs: MetricPeriod.weekMs),
            .percent("Monthly", 42.5, resetsAt: ProviderParse.date("2026-08-01T00:00:00Z"), periodMs: MetricPeriod.monthMs)
        ])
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
            #"{"api_budget":{"usage_percentage":5,"reset_at":"2026-08-01T00:00:00Z"}}"#,
            #"{"vibe_budget":{"usage_percentage":true,"reset_at":"2026-08-01T00:00:00Z"}}"#,
            #"{"vibe_budget":{"usage_percentage":20,"reset_at":"bad date"}}"#
        ] {
            XCTAssertThrowsError(try MistralUsageMapper.vibe.map(Data(body.utf8))) { error in
                XCTAssertEqual(error as? ProviderError, .invalidResponse)
            }
        }
    }

    func testRejectedKeyAndUnavailableSeatDoNotExposeSecrets() async throws {
        for (status, expected) in [
            (401, "Mistral Vibe rejected the API key. Replace it on the account's page."),
            (403, "Mistral denied access to the Vibe budget. Check your seat and permissions.")
        ] {
            let http = RoutingHTTPClient { _ in .json(#"{"error":"private body"}"#, status: status) }
            let runtime = try AccountProviderRuntime.forTesting(.mistralVibe, credential: .apiKey("private key"), http: http)
            let result = await runtime.refresh()
            XCTAssertEqual(result.failure?.message, expected)
            XCTAssertEqual(result.failure?.logMessage, expected)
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
                XCTAssertThrowsError(try MistralUsageMapper.vibe.map(data)) { error in
                    XCTAssertEqual(error as? ProviderError, .unavailable("This account has no included Mistral Vibe budget."))
                }
            }
        }
    }

    func testLoginChecksThePastedKey() async throws {
        let http = RoutingHTTPClient { request in
            XCTAssertEqual(request.headers["Authorization"], "Bearer sample")
            return .json(#"{"vibe_budget":{"initial_budget":"100","usage_percentage":0,"reset_at":"2026-08-01T00:00:00Z"}}"#)
        }
        let login = APIKeyLogin(kind: .mistralVibe, http: http)
        let input = AsyncStream<String> { $0.yield("sample"); $0.finish() }
        let result = try await login.login(prompt: { _ in }, pastedCode: input)
        XCTAssertEqual(result.label, "Mistral Vibe")
        XCTAssertEqual(result.credential, .apiKey("sample"))
    }
}
