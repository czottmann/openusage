import Foundation

enum TypeSafeUsageMapper {
    // The isolated script passes only the two amounts and HTTP response metadata back to Swift.
    static let script = #"""
    if (window !== window.top || location.origin !== "https://console.typesafe.ai" ||
        !/^\/billing\/?$/.test(location.pathname)) return {};
    const response = await fetch("https://console.typesafe.ai/api/billing/overview", {
        method: "GET", credentials: "same-origin", mode: "same-origin", redirect: "manual",
        cache: "no-store", referrer: "https://console.typesafe.ai/billing", referrerPolicy: "same-origin",
        headers: {Accept: "application/json"}
    });
    if (response.type === "opaqueredirect") return {status: "401"};
    const result = {status: String(response.status)};
    if (response.headers.get("cf-mitigated") === "challenge") return {...result, challenge: "1"};
    if (!response.ok) {
        const retryAfter = response.headers.get("retry-after");
        if (retryAfter) result.retryAfter = retryAfter;
        return result;
    }
    if (response.headers.get("content-type")?.includes("text/html")) return {status: "401"};
    const data = await response.json().catch(() => null);
    for (const key of ["balance", "spent"]) {
        const value = data?.billing?.[key];
        if (typeof value === "number" && Number.isFinite(value)) result[key] = String(value);
        if (typeof value === "string" && value.length <= 38 && /^-?\d+(?:\.\d+)?$/.test(value)) result[key] = value;
    }
    return result;
    """#

    static func requireSuccess(status: Int, retryAfter: String?, challenge: Bool) throws {
        if challenge {
            throw ProviderError.unavailable("TypeSafe needs to verify your browser. Sign in again to continue.")
        }
        let headers = retryAfter.map { ["retry-after": $0] } ?? [:]
        try ProviderError.requireSuccess(HTTPResponse(statusCode: status, headers: headers, body: Data()), kind: .typesafe)
    }

    static func usage(_ fields: [String: String]) throws -> ProviderUsage {
        guard let status = fields["status"].flatMap(Int.init) else { throw ProviderError.invalidResponse }
        try requireSuccess(status: status, retryAfter: fields["retryAfter"], challenge: fields["challenge"] == "1")
        func dollars(_ key: String) throws -> MetricValue {
            guard let raw = fields[key], let value = Double(raw), value.isFinite else { throw ProviderError.invalidResponse }
            return MetricValue(number: value, kind: .dollars)
        }
        return try ProviderUsage(lines: [
            .values(label: "Balance", values: [dollars("balance")]),
            .values(label: "Cycle Spend", values: [dollars("spent")])
        ])
    }
}

extension AccountProviderRuntime {
    func refreshTypeSafe(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .typeSafe(let session) = credential, account.typeSafeSessionID == session else {
            throw ProviderError.signInExpired(.typesafe)
        }
        return try await readTypeSafe(session)
    }
}
