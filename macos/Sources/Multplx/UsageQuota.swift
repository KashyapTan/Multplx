import SwiftUI

/// A host-bound account observation never borrows a plan, an allowance or a
/// window duration from local history. The host expires observations after 60s.
struct UsageQuota {
    enum Status: Equatable {
        case checking, unavailable, stale, observed(Bool?)

        var title: String {
            switch self {
            case .checking: "Checking Codex limits…"
            case .unavailable: "Live Codex limits unavailable."
            case .stale: "Stale reading. Refresh usage to check again."
            case .observed(true): "Included usage available at last check"
            case .observed(false): "Included usage unavailable at last check"
            case .observed(nil): "Included usage unverified"
            }
        }
    }

    struct Window {
        let name: String
        private let duration: String
        var summary: String? { used.map { "\(duration) · \($0)% used" } }
        let used: UInt64?
        let reset: Date?

        init?(_ label: String, minutes: UInt64?, used: UInt64?, reset: UInt64?) {
            self.used = used.flatMap { $0 <= 100 ? $0 : nil }
            self.reset = reset.flatMap {
                (1...253_402_300_799).contains($0) ? Date(timeIntervalSince1970: Double($0)) : nil
            }
            guard self.used != nil || self.reset != nil else { return nil }
            if let minutes, minutes > 0 {
                if minutes.isMultiple(of: 1_440) {
                    let days = minutes / 1_440
                    name = "\(days)-day window"
                    duration = days == 1 ? "1 day" : "\(days) days"
                } else if minutes.isMultiple(of: 60) {
                    name = "\(minutes / 60)-hour window"
                    duration = "\(minutes / 60) hr"
                } else {
                    name = "\(minutes)-minute window"
                    duration = "\(minutes) min"
                }
            } else {
                name = label + " window"
                duration = label
            }
        }
    }

    let status: Status
    let observedAt: Date?
    let windows: [Window]

    init(info: NativeProviderInfo?, previous: NativeAccountUsage?, checking: Bool, failure: String?, now: Date) {
        guard info?.id == "codex", ProviderAccount(info).status == .connected,
              let usage = info?.usage ?? previous,
              (1...253_402_300_799_999).contains(usage.observedAtMs) else {
            observedAt = nil
            windows = []
            status = checking ? .checking : .unavailable
            return
        }
        let observed = Date(timeIntervalSince1970: Double(usage.observedAtMs) / 1_000)
        observedAt = observed
        windows = [
            Window("Primary", minutes: usage.primaryMinutes, used: usage.primary, reset: usage.primaryResetAt),
            Window("Secondary", minutes: usage.secondaryMinutes, used: usage.secondary, reset: usage.secondaryResetAt)
        ].compactMap { $0 }
        if checking {
            status = .checking
        } else if info?.usage == nil || failure != nil || !(0..<60).contains(now.timeIntervalSince(observed))
                    || windows.contains(where: { $0.reset.map { $0 <= now } == true }) {
            status = .stale
        } else if usage.allowed == nil && windows.isEmpty {
            status = .unavailable
        } else {
            status = .observed(usage.allowed)
        }
    }
}

struct UsageQuotaCard: View {
    let info: NativeProviderInfo?
    let checking: Bool
    let failure: String?
    @Binding var expanded: Bool
    @State private var previous: NativeAccountUsage?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let quota = UsageQuota(info: info, previous: previous, checking: checking, failure: failure, now: context.date)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    AstraLabel("Codex account limits", icon: "activity")
                        .font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if let observed = quota.observedAt {
                        let sameDay = Calendar.current.isDate(observed, inSameDayAs: context.date)
                        Text("Checked \(observed.formatted(date: sameDay ? .omitted : .abbreviated, time: .standard))")
                            .help(observed.formatted(date: .complete, time: .standard))
                            .foregroundStyle(AstraStyle.muted)
                    }
                }
                HStack {
                    if checking { ProgressView().controlSize(.small) }
                    Text(quota.status.title).accessibilityIdentifier("usage-codex-status")
                }
                if let failure {
                    Text(verbatim: failure).foregroundStyle(AstraStyle.muted).textSelection(.enabled)
                } else if quota.observedAt == nil && !checking {
                    Text("Refresh to check this account.").foregroundStyle(AstraStyle.muted)
                }
                if !quota.windows.isEmpty {
                    DisclosureGroup(isExpanded: $expanded) {
                        VStack(alignment: .leading, spacing: 10) {
                            if let label = ProviderAccount.maskedLabel(info?.accountDisplay) {
                                Text(verbatim: label).foregroundStyle(AstraStyle.muted).lineLimit(2)
                            }
                            let columns = Array(repeating: GridItem(.flexible(), spacing: 24), count: quota.windows.count)
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                                ForEach(quota.windows.indices, id: \.self) { index in
                                    window(quota.windows[index], now: context.date)
                                }
                            }
                        }.padding(.top, 8)
                    } label: {
                        HStack {
                            Text(quota.status == .stale ? "Earlier limits and resets" : "Limits and resets")
                            Spacer()
                            if case .observed = quota.status, !expanded {
                                ForEach(quota.windows.indices, id: \.self) { index in
                                    let value = quota.windows[index]
                                    if let summary = value.summary {
                                        Text(summary).monospacedDigit().foregroundStyle(AstraStyle.muted)
                                    }
                                }
                            }
                        }
                    }
                    .accessibilityIdentifier("usage-quota-details")
                }
            }
            .padding(16).font(.system(size: 13)).astraCard()
        }
        .onChange(of: info?.usage, initial: true) { _, usage in
            if let usage { previous = usage }
        }
    }

    private func window(_ value: UsageQuota.Window, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(value.name).fontWeight(.medium)
                Spacer()
                if let used = value.used {
                    Text("\(used)% used").fontWeight(.semibold).monospacedDigit()
                } else {
                    Text("Usage unavailable")
                }
            }
            if let used = value.used {
                ProgressView(value: Double(used), total: 100).tint(AstraStyle.text).accessibilityHidden(true)
            }
            if let reset = value.reset {
                Text("\(reset <= now ? "Reset" : "Resets") \(reset.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(AstraStyle.muted)
            } else {
                Text("Reset time unavailable").foregroundStyle(AstraStyle.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Only a current denial on a verified account can prevent submission here.
/// The host independently checks authority and allowance at execution.
extension NativeProviderInfo {
    func denialExpiry(now: Date = .now) -> Date? {
        guard usage?.allowed == false else { return nil }
        let quota = UsageQuota(info: self, previous: nil, checking: false, failure: nil, now: now)
        guard quota.status == .observed(false), let observed = quota.observedAt else { return nil }
        return ([observed.addingTimeInterval(60)] + quota.windows.compactMap(\.reset)).min()
    }
}

struct UsageDenialNotice: View {
    nonisolated static let message = "Included usage is unavailable for this Codex account."
    let expiry: Date
    let connections: ProviderConnections?
    let refresh: () async -> Void

    var body: some View {
        HStack {
            AstraLabel(Self.message, icon: "triangle-alert").font(.callout).textSelection(.enabled)
            Spacer(minLength: 0)
            if let connections {
                UsageRecheck(connections: connections)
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

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Button(connections.refreshingUsage == .codex ? "Checking…" : "Refresh usage") {
                Task { await connections.refreshUsage(.codex) }
            }
            .disabled(!connections.canRefreshUsage(.codex))
            .accessibilityIdentifier("usage-denial-refresh")
            if let message = connections.usageMessage(.codex) {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }
}
