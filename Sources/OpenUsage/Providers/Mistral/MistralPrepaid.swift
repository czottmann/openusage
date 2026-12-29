import Foundation

enum MistralPrepaid {
    case amount(MetricValue)
    case blocked
    case expired
    case unavailable
    case unverified

    static func parse(_ result: [String: String]) -> Self {
        if result["status"] == "redirect" { return .blocked }
        guard result["status"] == "checked" else {
            return result["status"] == "HTTP 401" ? .expired : .unavailable
        }
        let amounts = ["wallet_amount", "credit_notes_amount", "ongoing_usage_balance"].compactMap { key -> Decimal? in
            guard let value = result[key], value.count <= 38,
                  value.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/) != nil,
                  let amount = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")), !amount.isNaN else { return nil }
            return amount
        }
        guard amounts.count == 3, let code = result["currency"],
              Locale.Currency.isoCurrencies.contains(where: { $0.identifier == code }) else { return .unavailable }
        let total = amounts[0] + amounts[1] - amounts[2]
        guard !total.isNaN else { return .unavailable }
        return .amount(MetricValue(number: NSDecimalNumber(decimal: total).doubleValue, kind: .dollars, currencyCode: code))
    }

    // Only the three amounts, currency and status cross WebKit's isolated world boundary.
    static let script = #"""
    if (window !== window.top || location.origin !== "https://admin.mistral.ai" ||
        !/^\/organization\/billing\/?$/.test(location.pathname)) return {status:"wrong_page"};
    try {
        const response = await fetch("https://admin.mistral.ai/api/billing/credits", {
            method:"GET", mode:"same-origin", credentials:"same-origin",
            redirect:"manual", cache:"no-store", referrerPolicy:"no-referrer",
            headers:{Accept:"application/json"}
        });
        if (response.type === "opaqueredirect") return {status:"redirect"};
        if (!response.ok) return {status:"HTTP " + response.status};
        const data = await response.json();
        const out = {status:"checked"};
        for (const key of ["wallet_amount","credit_notes_amount","ongoing_usage_balance"]) {
            const value = data?.[key];
            if (typeof value === "number" && Number.isFinite(value)) out[key] = String(value);
            if (typeof value === "string" && /^-?\d+(?:\.\d+)?$/.test(value) && value.length <= 32) out[key] = value;
        }
        if (typeof data?.currency === "string" && /^[A-Za-z]{3}$/.test(data.currency))
            out.currency = data.currency.toUpperCase();
        return out;
    } catch {
        return {status:"unavailable"};
    }
    """#
}
