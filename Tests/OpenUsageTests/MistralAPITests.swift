import XCTest
@testable import OpenUsage

@MainActor
final class MistralAPITests: XCTestCase {
    func testSharedKeyKeepsAccountsAndBudgetsSeparate() async throws {
        let kind = try XCTUnwrap(ProviderKind(rawValue: "mistral-api"))
        let vault = InMemoryCredentialVault()
        let store = AccountStore(defaults: isolatedDefaults(), vault: vault)
        let vibe = try store.add(kind: .mistralVibe, label: "Vibe", credential: .apiKey("sample"))
        let http = RoutingHTTPClient { request in
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.url.absoluteString, "https://api.mistral.ai/v1/billing/budget")
            XCTAssertEqual(request.headers["Authorization"], "Bearer sample")
            return .json(#"""
            {"api_budget":{"initial_budget":"100","usage_percentage":"42.5","reset_at":"2026-08-01T00:00:00Z"},
             "vibe_budget":{"usage_percentage":77,"reset_at":"2026-08-12T00:00:00Z"}}
            """#)
        }
        let login = APIKeyLogin(kind: kind, http: http)
        let input = AsyncStream<String> { $0.yield("sample"); $0.finish() }
        let result = try await login.login(prompt: { _ in }, pastedCode: input)
        XCTAssertEqual(result.label, "Mistral API")
        let api = try store.add(kind: kind, label: result.label, credential: result.credential)
        XCTAssertNotEqual(api.cardID, vibe.cardID)
        let runtime = AccountProviderRuntime(account: api, vault: vault, http: http)
        let snapshot = try await runtime.refresh().get()
        XCTAssertEqual(runtime.widgetDescriptors.map(\.key), ["monthly"])
        XCTAssertEqual(snapshot.lines, [
            .percent("Monthly", 42.5, resetsAt: ProviderParse.date("2026-08-01T00:00:00Z"), periodMs: MetricPeriod.monthMs)
        ])
        try store.remove(api.id)
        let other = try await AccountProviderRuntime(account: vibe, vault: vault, http: http).refresh().get()
        XCTAssertEqual(other.lines, [
            .percent("Monthly", 77, resetsAt: ProviderParse.date("2026-08-12T00:00:00Z"), periodMs: MetricPeriod.monthMs)
        ])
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
            #"{"vibe_budget":{"usage_percentage":12,"reset_at":"2026-08-01T00:00:00Z"}}"#,
            #"{"api_budget":{"usage_percentage":0,"reset_at":"2026-08-01T00:00:00Z"}}"#,
            #"{"api_budget":{"initial_budget":"bad","usage_percentage":0,"reset_at":"2026-08-01T00:00:00Z"}}"#,
            #"{"api_budget":{"initial_budget":100,"usage_percentage":101,"reset_at":"2026-08-01T00:00:00Z"}}"#,
            #"{"api_budget":{"initial_budget":100,"usage_percentage":0,"reset_at":null}}"#
        ] {
            let result = try await refresh(body)
            XCTAssertEqual(result.failure?.message, ProviderError.invalidResponse.localizedDescription)
        }
        for amount in ["0", #""-1""#] {
            let body = #"{"api_budget":{"initial_budget":\#(amount),"usage_percentage":0,"reset_at":"2026-08-01T00:00:00Z"}}"#
            let result = try await refresh(body)
            XCTAssertEqual(result.failure?.message, "This account has no included Mistral API budget.")
        }
    }

    func testRejectedKeyAndUnavailableSeatDoNotExposeSecrets() async throws {
        for (status, expected) in [
            (401, "Mistral API rejected the API key. Replace it on the account's page."),
            (403, "Mistral denied access to the API budget. Check your seat and permissions.")
        ] {
            let result = try await refresh(#"{"error":"private body"}"#, status: status)
            XCTAssertEqual(result.failure?.message, expected)
            XCTAssertEqual(result.failure?.logMessage, expected)
        }
    }

    private func refresh(_ body: String, status: Int = 200) async throws -> Result<ProviderSnapshot, RefreshFailure> {
        let http = RoutingHTTPClient { _ in .json(body, status: status) }
        let runtime = try AccountProviderRuntime.forTesting(.mistralAPI, credential: .apiKey("private key"), http: http)
        return await runtime.refresh()
    }
}
