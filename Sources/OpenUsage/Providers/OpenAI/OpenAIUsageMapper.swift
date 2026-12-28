import Foundation

enum OpenAIUsageMapper {
    struct Bucket: Decodable {
        let startTime: Int
        let endTime: Int
        let results: [Cost]

        struct Cost: Decodable {
            let amount: Amount
        }

        struct Amount: Decodable {
            let currency: String
            let value: Decimal
        }
    }

    /// Require exactly one bucket per UTC day. Only an explicit empty results list means no spend.
    static func map(_ buckets: [Bucket], start: Date, end: Date, now: Date) throws -> ProviderUsage {
        var expected = Int(start.timeIntervalSince1970)
        var today: Decimal = 0
        var month: Decimal = 0
        for bucket in buckets.sorted(by: { $0.startTime < $1.startTime }) {
            guard bucket.startTime == expected, bucket.endTime == expected + 86400 else {
                throw ProviderError.invalidResponse
            }
            today = 0
            for result in bucket.results {
                guard result.amount.currency.lowercased() == "usd" else { throw ProviderError.invalidResponse }
                today += result.amount.value
            }
            month += today
            expected = bucket.endTime
        }
        guard expected == Int(end.timeIntervalSince1970), today.isFinite, month.isFinite else {
            throw ProviderError.invalidResponse
        }
        let history = UsageHistory(calendar: .utc, asOf: now, reported: [
            .today: UsageTotals(values: [.spend: NSDecimalNumber(decimal: today).doubleValue]),
            .thisMonth: UsageTotals(values: [.spend: NSDecimalNumber(decimal: month).doubleValue])
        ])
        return ProviderUsage(lines: [], history: history)
    }
}

extension ProviderKind {
    /// Keep a small API charge distinct from an empty day on the dashboard and in its detail.
    func subcentCost(_ usd: Double?) -> String? {
        guard self == .openAIAPI, let usd, usd != 0, abs(usd) < 0.01 else { return nil }
        return usd.formatted(.currency(code: "USD").precision(.significantDigits(1...4)).locale(Locale(identifier: "en_US")))
    }
}
