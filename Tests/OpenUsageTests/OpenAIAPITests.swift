import XCTest
@testable import OpenUsage

@MainActor
final class OpenAIAPITests: XCTestCase {
    func testIndependentOfChatGPT() async throws {
        let kind = try XCTUnwrap(ProviderKind(rawValue: "openai-api"))
        let vault = InMemoryCredentialVault()
        let store = AccountStore(defaults: isolatedDefaults(), vault: vault)
        let chat = try store.add(kind: .codex, label: "ChatGPT", credential: .oauth(OAuthTokens(accessToken: "sample")))
        let api = try store.add(kind: kind, label: kind.displayName, credential: .apiKey("admin"))
        XCTAssertNotEqual(api.cardID, chat.cardID)
        XCTAssertEqual(api.provider.widgetDescriptors.map(\.key), ["today", "month"])
        try store.remove(api.id)
        XCTAssertNotNil(try vault.load(chat.id))
    }

    func testUTCMonthAndDayBoundariesAndPagination() async throws {
        let january = 1_735_689_600
        let february = january + 31 * 86400
        for (now, start, days) in [(february - 1, january, 31), (february, february, 1),
                                   (february + 86400, february, 2)] {
            let http = RoutingHTTPClient { request in
                XCTAssertEqual(request.method, "GET")
                XCTAssertEqual(request.headers["Authorization"], "Bearer admin")
                XCTAssertEqual(request.url.absoluteString.components(separatedBy: "?").first, "https://api.openai.com/v1/organization/costs")
                let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)!.queryItems!
                let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value!) })
                XCTAssertEqual(query["start_time"], String(start))
                XCTAssertEqual(query["end_time"], String(start + days * 86400))
                XCTAssertEqual(query["bucket_width"], "1d")
                XCTAssertNil(query["project_ids"])
                let second = query["page"] == "page_A+B/C="
                if second {
                    XCTAssertTrue(request.url.absoluteString.contains("page=page_A%2BB/C%3D"))
                }
                let more = days == 31 && !second
                let buckets = ((second ? 30 : 0)..<(more ? 30 : days)).map { index in
                    bucket(start + index * 86400, results: index == days - 1 ? tiny : dollar)
                }
                return .json(page(buckets, more: more))
            }
            let snapshot = try await refresh(http, now: now).get()
            XCTAssertEqual(snapshot.lines.map(\.label), ["Today", "This Month"])
            let totals = try XCTUnwrap(snapshot.usageBreakdowns)
            XCTAssertEqual(try XCTUnwrap(totals["today"]?.totals[.spend]), 0.000123, accuracy: 1e-14)
            XCTAssertEqual(try XCTUnwrap(totals["month"]?.totals[.spend]), Double(days - 1) + 0.000123, accuracy: 1e-14)
            XCTAssertEqual(http.requests.count, days == 31 ? 2 : 1)
        }
    }

    func testTinyCostsAndEmptyCLIResources() async throws {
        let http = RoutingHTTPClient { _ in .json(page([bucket(1_735_689_600, results: tiny)])) }
        let snapshot = try await refresh(http, now: 1_735_689_600).get()
        let provider = Provider(id: snapshot.providerID, kind: .openAIAPI)
        let store = await refreshedStore(provider, provider.widgetDescriptors, lines: snapshot.lines)
        for descriptor in provider.widgetDescriptors {
            XCTAssertEqual(store.data(for: descriptor).unboundedDetail, "$0.000123")
        }
        let envelope = LimitsEnvelope(providers: [provider], snapshots: [provider.id: snapshot])
        let json = try XCTUnwrap(ProviderParse.jsonObject(envelope.data))
        let providers = try XCTUnwrap(json["providers"] as? [String: [String: Any]])
        XCTAssertEqual((providers[provider.id]?["resources"] as? [String: Any])?.count, 0)
    }

    func testEmptyDayIsZeroButInvalidOrIncompleteDataFails() async throws {
        let start = 1_735_689_600
        let today = bucket(start + 86400, results: "")
        let yesterday = bucket(start, results: dollar)
        let valid = RoutingHTTPClient { _ in .json(page([yesterday, today])) }
        let snapshot = try await refresh(valid, now: start + 86400).get()
        XCTAssertEqual(snapshot.lines, [
            .values(label: "Today", values: [.init(number: 0, kind: .dollars)]),
            .values(label: "This Month", values: [.init(number: 1, kind: .dollars)])
        ])
        for body in ["{}", page([]), page([yesterday]), page([today, today]),
                     page([yesterday, bucket(start + 86400, results: "{}")]),
                     page([yesterday, bucket(start + 86400, results: dollar.replacingOccurrences(of: "usd", with: "eur"))]),
                     page([yesterday], more: true)] {
            let result = try await refresh(RoutingHTTPClient { _ in .json(body) }, now: start + 86400)
            XCTAssertEqual(result.failure?.message, ProviderError.invalidResponse.localizedDescription)
        }
    }

    func testMissingBucketsNeverCreateZeroReadings() async throws {
        let http = RoutingHTTPClient { _ in .json(page([])) }
        let runtime = try AccountProviderRuntime.forTesting(.openAIAPI, credential: .apiKey("admin"), http: http)
        let store = WidgetDataStore.forTesting([runtime], defaults: isolatedDefaults())
        await store.refreshAll()
        XCTAssertNil(store.snapshots[runtime.provider.id])
        for descriptor in runtime.widgetDescriptors {
            XCTAssertFalse(store.data(for: descriptor).hasData)
        }
    }

    func testFailedSecondPageReturnsOnlySafeError() async throws {
        for status in [401, 403, 503] {
            let http = RoutingHTTPClient { request in
                if request.url.absoluteString.contains("page=page_A") {
                    return .json("private body", status: status)
                }
                return .json(page([bucket(1_735_689_600, results: dollar)], more: true))
            }
            let result = try await refresh(http, now: 1_735_776_000)
            let expected = status == 503 ? ProviderError.requestFailed(status).localizedDescription
                : "OpenAI API rejected the API key. Replace it on the account's page."
            XCTAssertEqual(result.failure?.message, expected)
            XCTAssertEqual(result.failure?.logMessage, expected)
        }
    }

    private func refresh(_ http: RoutingHTTPClient, now: Int) async throws -> Result<ProviderSnapshot, RefreshFailure> {
        let runtime = try AccountProviderRuntime.forTesting(.openAIAPI, credential: .apiKey("admin"), http: http,
                                                            now: { Date(timeIntervalSince1970: Double(now)) })
        return await runtime.refresh()
    }
}

private let dollar = #"{"amount":{"currency":"usd","value":0.4}},{"amount":{"currency":"usd","value":0.6}}"#
private let tiny = #"{"amount":{"currency":"usd","value":0.000123}}"#

private func bucket(_ start: Int, results: String) -> String {
    #"{"start_time":\#(start),"end_time":\#(start + 86400),"results":[\#(results)]}"#
}

private func page(_ buckets: [String], more: Bool = false) -> String {
    #"{"data":[\#(buckets.joined(separator: ","))],"has_more":\#(more),"next_page":\#(more ? #""page_A+B/C=""# : "null")}"#
}
