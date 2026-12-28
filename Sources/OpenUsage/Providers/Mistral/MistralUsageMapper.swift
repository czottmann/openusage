import Foundation

enum MistralUsageMapper: String {
    case api = "api_budget"
    case vibe = "vibe_budget"

    func map(_ body: Data) throws -> ProviderUsage {
        guard let budget = ProviderParse.jsonObject(body)?[rawValue] as? [String: Any] else {
            throw ProviderError.invalidResponse
        }
        if self == .api || budget["initial_budget"] != nil {
            guard let amount = ProviderParse.number(budget["initial_budget"]) else { throw ProviderError.invalidResponse }
            guard amount > 0 else {
                if self == .api {
                    throw ProviderError.unavailable("This account has no included Mistral API budget.")
                }
                throw ProviderError.unavailable("This account has no included Mistral Vibe budget.")
            }
        }
        guard let reset = ProviderParse.date(budget["reset_at"]) else { throw ProviderError.invalidResponse }

        var lines: [MetricLine] = []
        if self == .vibe, let raw = budget["windows"], !(raw is NSNull) {
            guard let windows = raw as? [[String: Any]] else { throw ProviderError.invalidResponse }
            for (name, label, period) in [("5h", "Session", MetricPeriod.sessionMs), ("week", "Weekly", MetricPeriod.weekMs)] {
                guard let window = windows.first(where: { $0["name"] as? String == name }) else { continue }
                let date = ProviderParse.date(window["resets_at"])
                guard date != nil || window["resets_at"] is NSNull else { throw ProviderError.invalidResponse }
                lines.append(.percent(label, try percentage(window), resetsAt: date, periodMs: period))
            }
        }
        // The billing period is also present on plans that omit the windows array.
        lines.append(.percent("Monthly", try percentage(budget), resetsAt: reset, periodMs: MetricPeriod.monthMs))
        return ProviderUsage(plan: nil, lines: lines)
    }

    private func percentage(_ budget: [String: Any]) throws -> Double {
        guard let value = ProviderParse.number(budget["usage_percentage"]), (0...100).contains(value) else {
            throw ProviderError.invalidResponse
        }
        return value
    }
}
