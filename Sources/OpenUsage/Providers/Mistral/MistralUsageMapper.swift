import Foundation

enum MistralUsageMapper: String {
    case api = "api_budget"
    case vibe = "vibe_budget"

    func plan(_ body: Data) throws -> String {
        guard let root = ProviderParse.jsonObject(body), root["error"] == nil else { throw ProviderError.invalidResponse }
        // The billing API documents strings but can also return JSON booleans.
        func flag(_ value: Any?) -> Bool? {
            guard let value else { return nil }
            if let string = value as? String { return Bool(string) }
            return CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() ? value as? Bool : nil
        }

        let enterprise = flag(root["enterprise"])
        if let value = root["enterprise"], !(value is NSNull), enterprise == nil { throw ProviderError.invalidResponse }
        let name: String
        if enterprise == true {
            name = "Enterprise"
        } else {
            name = switch root["plan_name"] as? String {
            case "FREE": "Free"
            case "INDIVIDUAL": "Individual"
            case "EDU": "Edu"
            case "TEAM": "Team"
            default: throw ProviderError.invalidResponse
            }
        }
        return self == .api && flag(root["payg_enabled"]) == true ? "\(name) · PAYG" : name
    }

    func map(_ body: Data) throws -> ProviderUsage {
        guard let root = ProviderParse.jsonObject(body), root["error"] == nil else { throw ProviderError.invalidResponse }
        if root[rawValue] is NSNull || root[rawValue] == nil {
            let notice: LocalizedStringResource = self == .api
                ? "Mistral did not report an API budget."
                : "Mistral did not report a Vibe budget."
            return ProviderUsage(plan: nil, lines: [], notice: notice.english)
        }
        guard let budget = root[rawValue] as? [String: Any] else { throw ProviderError.invalidResponse }
        // Newer responses replace initial_budget with the explicit included flag.
        let included: Bool?
        if let flag = budget["included"], !(flag is NSNull) {
            included = (flag as? String).flatMap(Bool.init) ?? (flag as? Bool)
        } else {
            included = ProviderParse.number(budget["initial_budget"]).map { $0 > 0 }
        }
        let windows = (budget["windows"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        var lines: [MetricLine] = []
        if self == .vibe {
            for (name, label, period) in [("5h", "Session", MetricPeriod.sessionMs), ("week", "Weekly", MetricPeriod.weekMs)] {
                guard let window = windows.first(where: { $0["name"] as? String == name }),
                      let value = percentage(window) else { continue }
                lines.append(.percent(label, value, resetsAt: ProviderParse.date(window["resets_at"]), periodMs: period))
            }
        }
        let month = windows.first { $0["name"] as? String == "month" }
        if included == true || (self == .vibe && included == nil && budget["initial_budget"] == nil && (budget["included"] == nil || budget["included"] is NSNull)),
           let value = percentage(budget) ?? month.flatMap(percentage) {
            let reset = ProviderParse.date(budget["reset_at"]) ?? ProviderParse.date(month?["resets_at"])
            lines.append(.percent("Monthly", value, resetsAt: reset, periodMs: MetricPeriod.monthMs))
        }
        if lines.isEmpty {
            guard included == false else { throw ProviderError.invalidResponse }
            let notice: LocalizedStringResource = self == .api
                ? "This account has no included Mistral API budget."
                : "This account has no included Mistral Vibe budget."
            return ProviderUsage(plan: nil, lines: [], notice: notice.english)
        }
        return ProviderUsage(plan: nil, lines: lines)
    }

    private func percentage(_ budget: [String: Any]) -> Double? {
        guard let value = ProviderParse.number(budget["usage_percentage"]), (0...100).contains(value) else { return nil }
        return value
    }
}
