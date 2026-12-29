import Foundation

struct MistralUsageClient: Sendable {
    private static let budgetURL = URL(string: "https://api.mistral.ai/v1/billing/budget")!
    var http: any HTTPClient

    struct Organization: Decodable, Sendable {
        let id: String
        let name: String?
    }

    func organizations(_ token: String) async throws -> [Organization] {
        struct Page: Decodable { let organizations: [Organization] }
        let url = URL(string: "https://api.mistral.ai/v1/users/me/organizations?limit=100&offset=0")!
        return try await http.get(url, bearer: token).decoded(Page.self).organizations
    }

    func fetchBudget(_ tokens: OAuthTokens) async throws -> HTTPResponse {
        guard let org = tokens.extras["organization"], let workspace = tokens.extras["workspace"] else {
            throw ProviderError.invalidResponse
        }
        return try await http.get(Self.budgetURL, bearer: tokens.accessToken, headers: [
            "Accept": "application/json", "x-external-organization-id": org, "x-external-workspace-id": workspace
        ])
    }
}
