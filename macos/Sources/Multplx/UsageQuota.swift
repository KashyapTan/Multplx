import SwiftUI

/// A host-bound account observation never borrows a plan, an allowance or a
/// window duration from local history. The host expires observations after 60s.
struct UsageQuota {
    enum Status: Equatable {
        case checking, unavailable, stale, observed(Bool?)

        var title: String {
            switch self {
            case .checking: "Checking usage…"
            case .unavailable: "Live usage unavailable."
            case .stale: "Stale reading. Refresh usage to check again."
            case .observed(true): "Included usage available at last check"
            case .observed(false): "Usage restricted at last check"
            case .observed(nil): "Provider-managed usage"
            }
        }
    }

    struct Window: Identifiable {
        let id: String
        let name: String
        let compactName: String?
        private let duration: String
        var summary: String? { used.map { "\(duration) · \($0)% used" } }
        let used: UInt64?
        let reset: Date?

        init?(_ label: String, minutes: UInt64?, used: UInt64?, reset: UInt64?) {
            id = label
            self.used = used.flatMap { $0 <= 100 ? $0 : nil }
            self.reset = reset.flatMap {
                (1...253_402_300_799).contains($0) ? Date(timeIntervalSince1970: Double($0)) : nil
            }
            guard self.used != nil || self.reset != nil else { return nil }
            if let minutes, minutes > 0 {
                if minutes.isMultiple(of: 1_440) {
                    let days = minutes / 1_440
                    compactName = "\(days)d"
                    name = "\(days)-day window"
                    duration = days == 1 ? "1 day" : "\(days) days"
                } else if minutes.isMultiple(of: 60) {
                    compactName = "\(minutes / 60)h"
                    name = "\(minutes / 60)-hour window"
                    duration = "\(minutes / 60) hr"
                } else {
                    compactName = "\(minutes)m"
                    name = "\(minutes)-minute window"
                    duration = "\(minutes) min"
                }
            } else {
                compactName = nil
                name = label + " window"
                duration = label
            }
        }
    }

    let status: Status
    let observedAt: Date?
    let windows: [Window]
    let details: UsageDetails?

    var title: String {
        if case .observed = status, let restriction = details?.restriction { return restriction }
        return status.title
    }

    init(info: NativeProviderInfo?, previous: NativeAccountUsage?, checking: Bool, failure: String?, now: Date) {
        guard [.connected, .planReview].contains(ProviderAccount(info).status),
              let usage = info?.usage ?? previous,
              (1...253_402_300_799_999).contains(usage.observedAtMs) else {
            details = nil
            observedAt = nil
            windows = []
            status = checking ? .checking : .unavailable
            return
        }
        details = usage.details
        let observed = Date(timeIntervalSince1970: Double(usage.observedAtMs) / 1_000)
        observedAt = observed
        windows = [
            Window("Primary", minutes: usage.primaryMinutes, used: usage.primary, reset: usage.primaryResetAt),
            Window("Secondary", minutes: usage.secondaryMinutes, used: usage.secondary, reset: usage.secondaryResetAt)
        ].compactMap { $0 }
        if checking {
            status = .checking
        } else if usage.allowed == nil && windows.isEmpty && details?.hasUsage != true {
            status = .unavailable
        } else if info?.usage == nil || failure != nil || !(0..<60).contains(now.timeIntervalSince(observed))
                    || windows.contains(where: { $0.reset.map { $0 <= now } == true }) {
            status = .stale
        } else if details?.restriction != nil {
            status = .observed(false)
        } else {
            status = .observed(usage.allowed)
        }
    }
}

extension UsageQuota {
    var summary: String {
        switch status {
        case .checking: return "Checking…"
        case .unavailable: return "Unavailable"
        case .stale: return "Out of date"
        case .observed(false): return details?.restriction ?? "Restricted"
        case .observed(let allowed):
            if let balance = details?.balance {
                if details?.scope == "individual" { return "Individual limit · " + balance }
                return balance
            }
            if let window = windows.compactMap(\.summary).first { return window }
            return allowed == true ? "Available" : "Provider managed"
        }
    }
}

struct UsageQuotaRow: View {
    let provider: ChatHarness
    @ObservedObject var connections: ProviderConnections
    @Binding var expanded: Bool
    @State private var previous: NativeAccountUsage?

    var body: some View {
        let info = connections.info(provider)
        let checking = connections.refreshingUsage == provider
        let failure = connections.usageMessage(provider)
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            // A response can arrive between ticks. Use the actual display
            // time so a just-verified observation never flashes as stale.
            let now = Date.now
            let quota = UsageQuota(info: info, previous: previous, checking: checking,
                                   failure: failure, now: now)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Button { expanded.toggle() } label: {
                        HStack(spacing: 12) {
                            ProviderMark(provider: provider)
                                .frame(width: 30, height: 30)
                                .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 8))
                            Text(provider.settingsName).font(SettingsLayout.rowFont).fixedSize()
                            Spacer(minLength: 0)
                            Text(quota.summary).font(SettingsLayout.secondaryFont)
                                .foregroundStyle(AstraStyle.muted).multilineTextAlignment(.trailing)
                                .monospacedDigit()
                                .accessibilityIdentifier("usage-\(provider.rawValue)-status")
                            AstraIcon(expanded ? "chevron-down" : "chevron-right", size: 12)
                                .foregroundStyle(AstraStyle.muted)
                        }
                        .frame(minHeight: SettingsLayout.rowHeight)
                        .contentShape(Rectangle())
                    }
                    .astraButtonStyle(.plain)
                    .accessibilityLabel("\(provider.settingsName) account limits")
                    .accessibilityValue(quota.summary)
                    .accessibilityHint(expanded ? "Hide details" : "Show details")
                    .accessibilityIdentifier("usage-\(provider.rawValue)-details")
                    refreshButton(checking: checking)
                }
                if let failure, !checking {
                    Text(verbatim: failure).foregroundStyle(AstraStyle.muted)
                        .padding(.bottom, 12).textSelection(.enabled)
                }
                if expanded {
                    details(quota, now: now, info: info)
                        .padding(.bottom, 16)
                }
            }
            .font(SettingsLayout.secondaryFont)
        }
        .onChange(of: info?.usage, initial: true) { _, usage in
            if let usage { previous = usage }
        }
    }

    private func refreshButton(checking: Bool) -> some View {
        let canRefresh = connections.showsRefreshUsage(provider)
        let title = "Refresh \(provider.settingsName) limits"
        return AstraIconButton(title, icon: "refresh", size: 15,
                               help: canRefresh ? title : unavailableReason) {
            guard let review = connections.displayedAccount(provider) else { return }
            Task { await connections.refreshDisplayedUsage(review) }
        }
        .accessibilityIdentifier("usage-\(provider.rawValue)-refresh")
        .disabled(!canRefresh)
        .opacity(checking ? 0 : 1)
        .overlay { AstraRefreshIndicator(refreshing: checking, label: "Checking \(provider.settingsName) limits") }
    }

    private var unavailableReason: String {
        switch connections.status(provider) {
        case .checking, .connecting: "Waiting for the provider."
        case .connected, .planReview:
            connections.info(provider)?.executionHold?.installationHold == true
                ? "Review the installation in Models & accounts."
                : "Wait for the current account check to finish."
        case .verificationRequired: "Verify the connection in Models & accounts."
        default: "Connect the provider in Models & accounts."
        }
    }

    private func details(_ quota: UsageQuota, now: Date, info: NativeProviderInfo?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let label = ProviderAccount.maskedLabel(info?.accountDisplay, provider: provider.rawValue) {
                Text(verbatim: label).foregroundStyle(AstraStyle.muted)
            }
            if let observed = quota.observedAt {
                Text("Checked \(observed.formatted(date: .abbreviated, time: .standard))")
                    .foregroundStyle(AstraStyle.muted)
            }
            if quota.status == .unavailable {
                Text(connections.showsRefreshUsage(provider)
                     ? "Refresh to check this account. Some plans don’t report limits."
                     : unavailableReason)
            } else {
                Text(quota.title)
                if quota.status != .checking {
                    ForEach(quota.windows) { window in
                        LabeledContent(window.name, value: window.used.map { "\($0)% used" } ?? "Unavailable")
                        if let reset = window.reset {
                            Text("\(reset <= now ? "Reset" : "Resets") \(reset.formatted(date: .abbreviated, time: .shortened))")
                                .foregroundStyle(AstraStyle.muted)
                        }
                    }
                    if let details = quota.details {
                        ForEach(details.rows, id: \.label) { row in
                            LabeledContent(row.label) { Text(verbatim: row.value) }
                        }
                    }
                    Text("Limits apply to this account across apps. Check the provider dashboard for billing.")
                        .foregroundStyle(AstraStyle.muted)
                }
            }
        }
        .monospacedDigit()
        .textSelection(.enabled)
    }
}

/// Only a current denial on a verified account can prevent submission here.
/// The host independently checks authority and allowance at execution.
extension NativeProviderInfo {
    func denialExpiry(now: Date = .now) -> Date? {
        guard usage?.allowed == false || usage?.details?.restriction != nil else { return nil }
        let quota = UsageQuota(info: self, previous: nil, checking: false, failure: nil, now: now)
        guard quota.status == .observed(false), let observed = quota.observedAt else { return nil }
        return ([observed.addingTimeInterval(60)] + quota.windows.compactMap(\.reset)).min()
    }
}

struct UsageDenialNotice: View {
    nonisolated static let message = "The provider reported a usage restriction for this account."
    let expiry: Date
    var providerID: String? = nil
    let connections: ProviderConnections?
    let refresh: () async -> Void

    var body: some View {
        HStack {
            let provider = providerID.flatMap(ChatHarness.init(rawValue:))
            let restriction = provider.flatMap { connections?.info($0)?.usage?.details?.restriction }
            AstraLabel(restriction ?? Self.message, icon: "triangle-alert").font(.astra(.callout)).textSelection(.enabled)
            Spacer(minLength: 0)
            if let connections, let provider {
                UsageRecheck(connections: connections, provider: provider)
            } else {
                AstraIconButton("Check again", icon: "retry") { Task { await refresh() } }
            }
        }
        .task(id: expiry) {
            // Expire the warning even if no more events arrive. This reads
            // the local projection only. Provider checks require a click.
            try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
            if !Task.isCancelled { await refresh() }
        }
    }
}

private struct UsageRecheck: View {
    @ObservedObject var connections: ProviderConnections
    let provider: ChatHarness

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Button(connections.refreshingUsage == provider ? "Checking…" : "Refresh usage") {
                guard let review = connections.displayedAccount(provider) else { return }
                Task { await connections.refreshDisplayedUsage(review) }
            }
            .disabled(!connections.showsRefreshUsage(provider))
            .accessibilityIdentifier("usage-denial-refresh")
            if let message = connections.usageMessage(provider) {
                Text(message).font(.astra(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }
}
