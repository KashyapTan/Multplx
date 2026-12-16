import Foundation

/// An expired reading may stay on screen, but only within the same verified
/// connection. Never show a private account key or persist these readings.
struct UsageWidgetAccount: Equatable {
    private let home, owner, account: String
    private let source: ProviderSignIn
    private let version: String?
    let sample: NativeAccountUsage?

    init?(_ snapshot: NativeHostSnapshot) {
        guard let info = snapshot.providers.first(where: { $0.id == "codex" }),
              ProviderAccount(info).status == .connected,
              let account = info.account, let source = info.accountSource else { return nil }
        home = snapshot.homeID
        owner = snapshot.ownerID
        self.account = account
        self.source = source
        version = info.version
        sample = info.usage
    }

    func retaining(_ prior: Self?) -> Self {
        guard sample == nil, let prior, home == prior.home, owner == prior.owner,
              source == prior.source, version == prior.version, account == prior.account else { return self }
        return prior
    }
}

struct UsageWidgetReading {
    let provider: ChatHarness
    let quota: UsageQuota
    let cached: Bool
    let conversations: [NativeAgent]
    let expiry: Date?

    init(snapshot: NativeHostSnapshot, selection: ChatHarness?, previous: UsageWidgetAccount?,
         stale: Bool, checking: Bool, failure: String?, now: Date) {
        let current = UsageWidgetAccount(snapshot)?.retaining(previous)
        let preferred = snapshot.main.flatMap { ChatHarness(rawValue: $0.provider) }
        let provider = selection ?? (current?.sample != nil ? .codex : preferred ?? .codex)
        self.provider = provider
        let info = snapshot.providers.first { $0.id == provider.rawValue }
        let quota = UsageQuota(info: info, previous: current?.sample, checking: checking && provider == .codex,
                               failure: failure, now: now)
        self.quota = quota
        cached = stale || snapshot.readOnly || snapshot.service == "recovery" || quota.status == .stale
            || quota.status == .checking
        if case .observed = quota.status, !cached, let observed = quota.observedAt {
            expiry = ([observed.addingTimeInterval(60)] + quota.windows.compactMap(\.reset)).min()
        } else {
            expiry = nil
        }
        conversations = snapshot.agents.filter { $0.provider == provider.rawValue }
    }

    func conversation(_ target: NativeTarget?) -> NativeAgent? {
        conversations.first { $0.target == target } ?? conversations.first { $0.target.taskID == "main" }
            ?? conversations.first
    }

    var summary: String {
        if let used = quota.windows.compactMap(\.used).first {
            return cached ? "Cached \(used)%" : "\(used)% used"
        }
        switch quota.status {
        case .checking: return "Checking…"
        case .observed(false) where !cached: return "Limit reached"
        case .observed(true) where !cached: return "Available"
        default: return "No quota data"
        }
    }

    var compactSummary: String {
        if let used = quota.windows.compactMap(\.used).first { return cached ? "Last \(used)%" : "\(used)%" }
        switch quota.status {
        case .checking: return "Checking"
        case .observed(false) where !cached: return "At limit"
        case .observed(true) where !cached: return "Available"
        default: return "No data"
        }
    }

    var spokenSummary: String {
        guard let window = quota.windows.first(where: { $0.used != nil }) else {
            return "\(provider.displayName), \(summary)"
        }
        return "\(provider.displayName), \(window.name), \(summary)"
    }
}
