import Foundation

extension AccountProviderRuntime {
    func refreshOpenAI(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .apiKey(let key) = credential else { throw ProviderError.invalidResponse }
        return try await OpenAIUsageClient(http: http).costs(apiKey: key, now: now())
    }
}

struct OpenAIUsageClient {
    static let keysPage = URL(string: "https://platform.openai.com/settings/organization/admin-keys")!
    var http: any HTTPClient

    func costs(apiKey: String, now: Date) async throws -> ProviderUsage {
        let start = Calendar.utc.dateInterval(of: .month, for: now)!.start
        let end = Calendar.utc.dateInterval(of: .day, for: now)!.end
        var components = URLComponents(string: "https://api.openai.com/v1/organization/costs")!
        let query = [
            URLQueryItem(name: "start_time", value: String(Int(start.timeIntervalSince1970))),
            URLQueryItem(name: "end_time", value: String(Int(end.timeIntervalSince1970))),
            URLQueryItem(name: "bucket_width", value: "1d"),
            URLQueryItem(name: "limit", value: "31")
        ]
        var buckets: [OpenAIUsageMapper.Bucket] = []
        var cursors = Set<String>()
        var cursor: String?
        while true {
            components.queryItems = query + (cursor.map { [URLQueryItem(name: "page", value: $0)] } ?? [])
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            let response = try await http.get(components.url!, bearer: apiKey, headers: ["Accept": "application/json"])
            try ProviderError.requireSuccess(response, kind: .openAIAPI)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let page = try? decoder.decode(Page.self, from: response.body), !page.data.isEmpty else {
                throw ProviderError.invalidResponse
            }
            buckets += page.data
            if !page.hasMore { break }
            guard buckets.count < 31, let next = page.nextPage, !next.isEmpty, cursors.insert(next).inserted else {
                throw ProviderError.invalidResponse
            }
            cursor = next
        }
        return try OpenAIUsageMapper.map(buckets, start: start, end: end, now: now)
    }

    private struct Page: Decodable {
        let data: [OpenAIUsageMapper.Bucket]
        let hasMore: Bool
        let nextPage: String?
    }
}
