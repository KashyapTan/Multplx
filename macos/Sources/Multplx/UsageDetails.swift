import Foundation

/// Optional observations from the currently bound provider. A missing window,
/// an unfamiliar subscription or a zero balance cannot authorize or block work.
struct UsageDetails: Codable, Equatable, Sendable {
    var organization, subscription, billingModel, currency, spendingLimit, consumed, remaining, creditBalance, scope: String?
    var remainingPercent: UInt64?
    var dailyTokens: [[UInt64]]?
    var dailyTokensObservedAtMs: UInt64?
    var spendLimitReached, rateLimitReached, hasCredits, unlimited, extraUsageEnabled: Bool?

    enum CodingKeys: String, CodingKey {
        case organization, subscription, currency, consumed, remaining, scope, unlimited
        case billingModel = "billing_model", spendingLimit = "spending_limit", creditBalance = "credit_balance"
        case dailyTokens = "daily_tokens", dailyTokensObservedAtMs = "daily_tokens_observed_at_ms"
        case remainingPercent = "remaining_percent", spendLimitReached = "spend_limit_reached"
        case rateLimitReached = "rate_limit_reached", hasCredits = "has_credits", extraUsageEnabled = "extra_usage_enabled"
    }

    var restriction: String? {
        if spendLimitReached == true { return "Spending limit reached" }
        if rateLimitReached == true { return "Rate limit reached" }
        return nil
    }

    var percent: UInt64? { remainingPercent.flatMap { $0 <= 100 ? $0 : nil } }

    var hasUsage: Bool {
        percent != nil || spendLimitReached != nil || rateLimitReached != nil ||
        hasCredits != nil || unlimited != nil || extraUsageEnabled != nil ||
        [spendingLimit, consumed, remaining].contains { amount($0) != nil } || Self.label(creditBalance) != nil
    }

    static func label(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.utf8.count <= 128,
              text.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) ||
                  " .,-_+%$€£¥…()".unicodeScalars.contains($0) }) else { return nil }
        return text
    }

    private func amount(_ value: String?) -> String? {
        guard let amount = Self.label(value) else { return nil }
        if amount.lowercased() == "unlimited" { return "Unlimited" }
        guard let unit = Self.label(currency)?.uppercased(),
              unit.count == 3, Locale.Currency.isoCurrencies.contains(Locale.Currency(unit)),
              amount.allSatisfy({ $0.isNumber || $0 == "." }),
              let value = Double(amount), value.isFinite, value >= 0 else { return nil }
        return amount + " " + unit
    }

    var balance: String? {
        if let percent { return "\(percent)% remaining" }
        if let left = amount(remaining) { return left + " remaining" }
        if let credits = Self.label(creditBalance) { return credits + " credits" }
        return nil
    }

    var rows: [(label: String, value: String)] {
        let fields: [(String, String?)] = [
            ("Organization", Self.label(organization)), ("Plan", Self.label(subscription)),
            ("Billing", Self.label(billingModel)), ("Scope", Self.label(scope)),
            ("Spending limit", amount(spendingLimit)), ("Consumed", amount(consumed)),
            ("Remaining", amount(remaining)), ("Credits", Self.label(creditBalance)),
            ("Credit availability", hasCredits.map { $0 ? "Available" : "None reported" }),
            ("Unlimited credits", unlimited.map { $0 ? "Yes" : "No" }),
            ("Extra usage", extraUsageEnabled.map { $0 ? "Enabled" : "Off" }),
            ("Spending limit reached", spendLimitReached.map { $0 ? "Yes" : "No" }),
            ("Rate limit reached", rateLimitReached.map { $0 ? "Yes" : "No" })
        ]
        return fields.compactMap { label, value in value.map { (label, $0) } }
    }
}

extension NativeHostStore {
    func refreshUsage(target: NativeTarget, provider: String, account: String,
                      discovery: Bool, installedOnly: Bool = false, id: String = UUID().uuidString) async throws -> NativeReceipt {
        struct Request: Encodable, Sendable {
            let target: NativeTarget
            let provider, account: String
            let discovery, installedOnly: Bool?
        }
        let payload = Request(target: target, provider: provider, account: account, discovery: discovery ? true : nil,
                              installedOnly: discovery && installedOnly ? true : nil)
        return try await request("refresh_usage", payload, id: id)
    }
}
