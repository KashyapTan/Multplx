import Foundation

/// An expired reading may stay on screen, but only within the same verified
/// connection. Never show a private account key or persist these readings.
struct UsageWidgetAccount: Equatable {
    private let home, owner, account: String
    private let source: ProviderSignIn
    private let provider: ChatHarness
    private let version: String?
    let sample: NativeAccountUsage?

    init?(_ snapshot: NativeHostSnapshot, provider: ChatHarness = .codex) {
        guard let info = snapshot.providers.first(where: { $0.id == provider.rawValue }),
              ProviderAccount(info).status == .connected,
              let account = info.account, let source = info.accountSource else { return nil }
        home = snapshot.homeID
        owner = snapshot.ownerID
        self.account = account
        self.source = source
        self.provider = provider
        version = info.version
        sample = info.usage
    }

    func retaining(_ prior: Self?) -> Self {
        guard sample == nil, let prior, home == prior.home, owner == prior.owner,
              source == prior.source, version == prior.version, account == prior.account, provider == prior.provider else { return self }
        return prior
    }
}

struct UsageWidgetReading {
    /// A passive selection follows turns within one owner, provider and
    /// assignment. The current snapshot supplies all displayed data.
    struct Choice {
        let provider: ChatHarness
        let owner: String
        let target: NativeTarget
    }

    let provider: ChatHarness
    let quota: UsageQuota
    let cached: Bool
    let conversations: [NativeAgent]
    let expiry: Date?
    let conversation: NativeAgent?
    private let owner: String

    init(snapshot: NativeHostSnapshot, selection: ChatHarness?, choice: Choice? = nil,
         previous: UsageWidgetAccount?,
         stale: Bool, checking: Bool, failure: String?, now: Date) {
        let provider = choice?.provider ?? selection ?? snapshot.main.flatMap { ChatHarness(rawValue: $0.provider) } ?? .codex
        self.provider = provider
        let current = UsageWidgetAccount(snapshot, provider: provider)?.retaining(previous)
        let info = snapshot.providers.first { $0.id == provider.rawValue }
        let quota = UsageQuota(info: info, previous: current?.sample, checking: checking,
                               failure: failure, now: now)
        self.quota = quota
        cached = stale || snapshot.readOnly || snapshot.service == "recovery" || quota.status == .stale
            || quota.status == .checking
        if case .observed = quota.status, !cached, let observed = quota.observedAt {
            expiry = ([observed.addingTimeInterval(60)] + quota.windows.compactMap(\.reset)).min()
        } else {
            expiry = nil
        }
        owner = snapshot.ownerID
        conversations = snapshot.agents.filter { $0.provider == provider.rawValue }
        if let choice {
            conversation = choice.owner == snapshot.ownerID ? conversations.first {
                $0.target.ownerID == choice.target.ownerID && $0.target.belongsToAssignment(choice.target)
            } : nil
        } else {
            conversation = conversations.first { $0.target.taskID == "main" } ?? conversations.first
        }
    }

    func choice(for agent: NativeAgent) -> Choice {
        Choice(provider: provider, owner: owner, target: agent.target)
    }

    // Build labels once per menu, even when many workers share a name.
    var conversationLabels: [String: String] {
        var counts = [String: Int]()
        for agent in conversations { counts[agent.name, default: 0] += 1 }
        var labels = [String: String]()
        for agent in conversations {
            labels[agent.id] = counts[agent.name] == 1 ? agent.name : "\(agent.name) · \(agent.id)"
        }
        return labels
    }

    var summary: String {
        if quota.status == .observed(false), !cached { return quota.details?.restriction ?? "Limit reached" }
        if let balance = quota.details?.balance { return (cached ? "Cached " : "") + balance }
        if let used = quota.windows.compactMap(\.used).first {
            return cached ? "Cached \(used)%" : "\(used)% used"
        }
        switch quota.status {
        case .checking: return "Checking…"
        case .observed(true) where !cached: return "Available"
        default: return "No quota data"
        }
    }

    var compactSummary: String {
        if quota.status == .observed(false), !cached { return "At limit" }
        if let percent = quota.details?.percent { return (cached ? "Last " : "") + "\(percent)% left" }
        if let used = quota.windows.compactMap(\.used).first { return cached ? "Last \(used)%" : "\(used)%" }
        switch quota.status {
        case .checking: return "Checking"
        case .observed(true) where !cached: return "Available"
        default: return "No data"
        }
    }

    var spokenSummary: String {
        guard quota.details?.balance == nil, quota.status != .observed(false), let window = quota.windows.first(where: { $0.used != nil }) else {
            return "\(provider.displayName), \(summary)"
        }
        return "\(provider.displayName), \(window.name), \(summary)"
    }
}
