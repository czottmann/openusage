import Foundation

struct MistralUsageClient: Sendable {
    static let keysPage = URL(string: "https://console.mistral.ai/api-keys")!
    private static let budgetURL = URL(string: "https://api.mistral.ai/v1/billing/budget")!

    var http: any HTTPClient

    func fetchBudget(apiKey: String) async throws -> HTTPResponse {
        try await http.get(Self.budgetURL, bearer: apiKey, headers: ["Accept": "application/json"])
    }
}
