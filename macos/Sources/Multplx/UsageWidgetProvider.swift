import SwiftUI

/// All bars measure consumption, even for a provider that reports remaining
/// percentage. Never infer a percentage from a balance or a restriction.
struct UsageWidgetQuota {
    let consumed: UInt64
    let windowID: String?

    init?(_ quota: UsageQuota) {
        guard case .observed = quota.status else { return nil }
        if let remaining = quota.details?.percent {
            consumed = 100 - remaining
            windowID = nil
        } else if let window = quota.windows.first(where: { $0.used != nil }), let used = window.used {
            consumed = used
            windowID = window.id
        } else { return nil }
    }
}

struct UsageQuotaGauge: View {
    private let fraction: Double
    private let label: String
    private let labelPadding: CGFloat
    private let height: CGFloat
    private let fontSize: CGFloat
    private let fontWeight: Font.Weight
    private let labelOpacity: Double
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(percent: UInt64, roomy: Bool, tight: Bool = false) {
        fraction = min(1, Double(percent) / 100)
        label = "\(percent)%"
        labelPadding = 0
        height = tight ? 10 : roomy ? 13 : 11
        fontSize = tight ? 8.5 : roomy ? 10 : 9.5
        fontWeight = .medium
        labelOpacity = 0.90
    }

    init(fraction: Double, label: String, roomy: Bool, tight: Bool = false, labelPadding: CGFloat = 0) {
        self.fraction = min(1, max(0, fraction))
        self.label = label
        self.labelPadding = labelPadding
        height = tight ? 13 : roomy ? 18 : 15
        fontSize = tight ? 9.5 : roomy ? 10.5 : 10
        fontWeight = .medium
        labelOpacity = 0.90
    }

    var body: some View {
        let increased = contrast == .increased
        Text(verbatim: label)
            .font(.astra(size: fontSize, weight: increased ? .semibold : fontWeight)).monospacedDigit()
            .foregroundStyle(AstraStyle.text.opacity(increased ? 1 : labelOpacity))
            .padding(.horizontal, labelPadding)
            .frame(minWidth: 44, maxWidth: .infinity)
            .frame(height: height)
            .background {
                GeometryReader { area in
                    // Keep the label legible on both halves of the track.
                    AstraStyle.text.opacity(scheme == .dark ? 0.36 : 0.48)
                        .frame(width: area.size.width * fraction)
                }
            }
            // Raise the contrast between track and fill for softer labels.
            .background(labelOpacity < 1 && !increased
                        ? Color.black.opacity(scheme == .dark ? 0.25 : 0)
                        : AstraStyle.text.opacity(0.04))
            .background(AstraStyle.base)
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(AstraStyle.text.opacity(contrast == .increased ? 0.65 : 0.18)))
    }
}

@MainActor struct UsageWidgetProvider: View {
    let row: UsageWidgetReading
    let width: CGFloat
    let expanded: Bool
    let dense: Bool
    let tight: Bool
    let short: Bool
    let loading: Bool
    @ObservedObject var connections: ProviderConnections
    @Binding var open: Bool

    private var roomy: Bool { width >= 330 && !tight }
    private var large: Bool { expanded && width >= 420 }
    private var gap: CGFloat { tight ? 0 : dense ? 1 : roomy ? 7 : 3 }
    private var bodySize: CGFloat { tight ? 10 : large ? 15 : roomy ? 13 : width >= 205 ? 12 : 11 }
    private var quota: UsageWidgetQuota? { UsageWidgetQuota(row.quota) }

    // Choose once from shared rail dimensions. Individual prices and token
    // counts must never hide only some provider names on the same card.
    private var inline: Bool { short && width >= 158 }
    var showsProviderName: Bool { !inline || width >= 220 }

    var body: some View {
        VStack(alignment: .leading, spacing: gap) {
            Button { open.toggle() } label: {
                VStack(alignment: .leading, spacing: gap) {
                    if inline { compactLine } else { standard }
                    if let quota {
                        UsageQuotaGauge(percent: quota.consumed, roomy: roomy, tight: tight)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(row.id.displayName + " usage")
            .accessibilityValue(row.summary)
            .accessibilityHint(open ? "Hide details" : "Show details and refresh limits")
            .accessibilityIdentifier("widget-usage-\(row.id.rawValue)")
            .help(row.id.displayName + " · " + row.summary)
            if open { detail }
        }
        .font(.astra(size: bodySize))
    }

    private var standard: some View {
        VStack(alignment: .leading, spacing: gap) { header; metrics }
    }

    /// Short rails can keep a quota on its own line by sharing the other
    /// line between the provider and its amounts. Keep the name when it fits.
    private var compactLine: some View {
        HStack(spacing: 3) {
            ProviderMark(provider: row.id, size: 13)
            if showsProviderName {
                Text(verbatim: row.id.displayName)
                    .font(.astra(size: 10, weight: .semibold)).fixedSize()
            }
            metrics
            Spacer(minLength: 0)
            AstraIcon(open ? "chevron-up" : "chevron-down", size: 10)
                .foregroundStyle(AstraStyle.muted)
        }
        .padding(.vertical, 2)
    }

    private var header: some View {
        let tiny = width < 105
        let size: CGFloat = tight || tiny ? 11 : large ? 17 : roomy ? 15 : 12
        return HStack(spacing: tiny ? 2 : dense ? 4 : 5) {
            ProviderMark(provider: row.id, size: roomy ? 17 : tiny ? 12 : 13)
            Text(verbatim: row.id.displayName)
                .font(.astra(size: size, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.82)
            Spacer(minLength: 0)
            AstraIcon(open ? "chevron-up" : "chevron-down", size: roomy ? 13 : 10)
                .foregroundStyle(AstraStyle.muted)
        }
    }

    @ViewBuilder private var metrics: some View {
        let price = row.activity?.displayPrice
        let cost = Text(verbatim: price ?? "—").monospacedDigit()
            .foregroundStyle(price == nil ? AstraStyle.muted : AstraStyle.text)
        if let input = row.activity?.input, let output = row.activity?.output {
            let pair = HStack(spacing: short ? 5 : roomy ? 18 : 8) {
                measure(input, incoming: true)
                measure(output, incoming: false)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: short ? 6 : roomy ? 20 : 10) { pair; cost }
                VStack(alignment: .leading, spacing: gap) { pair; cost }
                VStack(alignment: .leading, spacing: gap) {
                    measure(input, incoming: true)
                    measure(output, incoming: false)
                    cost
                }
            }
        } else {
            HStack(spacing: 6) {
                Text(loading ? "Reading…" : "No token data").foregroundStyle(AstraStyle.muted)
                if price != nil { cost }
            }
        }
    }

    private func measure(_ value: Int, incoming: Bool) -> some View {
        HStack(spacing: 2) {
            AstraIcon("arrow-up", size: bodySize + 2)
                .rotationEffect(.degrees(incoming ? 0 : 180))
            Text(large ? value.formatted() : UsageChart.compact(value))
                .font(.astra(size: bodySize, weight: .medium)).monospacedDigit()
        }
        .fixedSize()
    }

    private static let planFields: Set<String> = ["Plan", "Spending limit", "Consumed", "Remaining", "Credits"]

    private var refresh: some View {
        let title = "Refresh \(row.id.displayName) limits"
        let checked = row.quota.observedAt.map { "Checked \($0.formatted(date: .abbreviated, time: .shortened))" }
        return AstraIconButton(title, icon: "refresh", size: 13, help: checked.map { title + "\n" + $0 }) {
            guard let account = connections.displayedAccount(row.id) else { return }
            Task { await connections.refreshDisplayedUsage(account) }
        }
        .accessibilityValue(checked ?? "")
        .disabled(!connections.showsRefreshUsage(row.id))
    }

    @ViewBuilder private func windowDetail(_ window: UsageQuota.Window) -> some View {
        let secondary = quota?.windowID == window.id ? nil : window.used
        if secondary != nil || window.reset != nil || window.compactName != nil {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(window.compactName ?? window.id)
                    if let reset = window.reset {
                        Text("Resets \(reset.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                    }
                }
                if let secondary {
                    UsageQuotaGauge(percent: secondary, roomy: roomy, tight: tight)
                        .accessibilityLabel("\(secondary)% used")
                }
            }
            .help(window.name)
        }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let data = row.activity {
                let cached = data.amounts.cacheRead + data.amounts.cacheWrite
                if cached > 0 { Text("\(cached.formatted()) cached tokens") }
                if data.amounts.estimate != nil, let reported = data.amounts.reported {
                    Text("Reported separately · \(UsageAmounts.usd(reported))")
                }
                if data.amounts.unpriced > 0 {
                    Text("\(data.amounts.unpriced.formatted()) tokens without prices")
                }
            }
            if let account = row.accountLabel { Text(verbatim: account) }
            if row.id == .cursor, row.importedAt == nil, row.activity?.amounts.tokens == nil {
                Text("Add a dashboard CSV in Settings → Usage.")
            }
            HStack {
                Text("Account limits").fontWeight(.medium)
                Spacer(minLength: 0)
                refresh
            }
            if case .observed(let allowed) = row.quota.status {
                if allowed == false {
                    Text(row.quota.details?.restriction ?? "Limit reached")
                }
                ForEach(row.quota.windows) { window in windowDetail(window) }
                if let details = row.quota.details {
                    ForEach(details.rows.filter { Self.planFields.contains($0.label) }, id: \.label) { field in
                        LabeledContent(field.label, value: field.value)
                    }
                }
            } else {
                Text(connections.usageMessage(row.id) ?? row.quota.title)
            }
        }
        .foregroundStyle(AstraStyle.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
