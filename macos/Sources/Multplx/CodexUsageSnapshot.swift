import Foundation

struct CodexUsageSnapshot: Sendable {
    struct Spend: Sendable {
        enum Unit: String, Sendable { case usd, credit }
        let unit: Unit
        let used: Decimal
        let limit: Decimal? // nil only for an explicit "unlimited" cap
        let resetsAt: Date?
    }

    let plan: String?
    let limits: [UsageReport.Limit]
    var spend: Spend? = nil
}

extension CodexUsageSnapshot {
    init?(reply: ChatObject, observedAt: Date = Date()) {
        // rateLimits repeats one entry of rateLimitsByLimitId for older clients.
        // Keep provider buckets distinct even when their window lengths coincide.
        let legacy = reply["rateLimits"] as? ChatObject
        var buckets = reply["rateLimitsByLimitId"] as? ChatObject ?? [:]
        let legacyID = legacy?["limitId"] as? String ?? "codex"
        if let legacy, buckets[legacyID] as? ChatObject == nil { buckets[legacyID] = legacy }
        guard buckets.count <= 64 else { return nil }
        var windows: [UsageReport.Limit] = []
        var plan: String?
        var spend = Self.spend(legacy?["individualLimit"])
        let ids = ["codex"] + buckets.keys.filter { $0 != "codex" }.sorted()
        for id in ids {
            guard let bucket = buckets[id] as? ChatObject else { continue }
            let name = Self.label(bucket["limitName"]) ?? Self.label(id)
            guard let name else { continue }
            let label = id == "codex" && name == id ? nil : name
            for key in ["primary", "secondary"] {
                guard let window = bucket[key] as? ChatObject,
                      let duration = Self.number(window["windowDurationMins"]),
                      let minutes = Int(exactly: duration), (1...525_600).contains(minutes),
                      let used = Self.number(window["usedPercent"]), (0...100).contains(used) else { continue }
                windows.append(.init(windowMinutes: minutes, usedPercent: used,
                                     resetsAt: Self.resetDate(window["resetsAt"]), observedAt: observedAt, bucket: label))
            }
            plan = plan ?? Self.plans[bucket["planType"] as? String ?? ""]
            spend = spend ?? Self.spend(bucket["individualLimit"])
        }
        guard !windows.isEmpty || spend != nil else { return nil }
        self.init(plan: plan ?? Self.plans[legacy?["planType"] as? String ?? ""], limits: windows, spend: spend)
    }

    private static func spend(_ value: Any?) -> Spend? {
        guard let meter = value as? ChatObject, let used = amount(meter["used"]) else { return nil }
        // Older Codex servers omitted the unit for credits. An unknown unit
        // cannot be treated as credits or as an amount of money.
        let unit: Spend.Unit
        if meter["unit"] == nil {
            unit = .credit
        } else {
            guard let raw = meter["unit"] as? String, let known = Spend.Unit(rawValue: raw) else { return nil }
            unit = known
        }
        let cap = amount(meter["limit"])
        guard cap != nil || meter["limit"] as? String == "unlimited" else { return nil }
        return Spend(unit: unit, used: used, limit: cap, resetsAt: resetDate(meter["resetsAt"]))
    }

    private static func amount(_ value: Any?) -> Decimal? {
        // Decimal(string:) accepts trailing junk and rounds long inputs.
        guard let text = value as? String, text.utf8.count <= 39,
              text.wholeMatch(of: #/[0-9]+(?:\.[0-9]+)?/#) != nil,
              text.filter(\.isNumber).count <= 38 else { return nil }
        return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func resetDate(_ value: Any?) -> Date? {
        guard let seconds = number(value), (1...253_402_300_799).contains(seconds),
              seconds.rounded() == seconds else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }

    private static func label(_ value: Any?) -> String? {
        guard let text = value as? String, (1...80).contains(text.utf8.count),
              text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return text
    }

    // Same plan display names and numeric bounds as the local rollout reader.
    private static let plans = [
        "free": "Free", "go": "Go", "plus": "Plus", "pro": "Pro (More)",
        "prolite": "Pro", "promax": "Pro (Max)", "team": "Team", "business": "Business",
        "self_serve_business_prolite": "Self Serve Business ProLite",
        "self_serve_business_usage_based": "Self Serve Business Usage Based",
        "ent26": "Enterprise", "hc_consumption": "Enterprise", "law": "Enterprise",
        "finserv": "Enterprise", "enterprise": "Enterprise", "hc": "Enterprise",
        "enterprise_cbp_automation": "Enterprise (Automation)",
        "enterprise_cbp_usage_based": "Enterprise CBP Usage Based",
        "edu": "Edu", "education": "Edu", "edu_plus": "Edu Plus", "edu_pro": "Edu Pro",
        "sci": "Academic Researchers", "sci_plus": "Academic Researchers Plus"
    ]
}
