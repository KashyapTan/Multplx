import SwiftUI

@MainActor struct UsageWidgetProvider: View {
    let row: UsageWidgetReading
    let width: CGFloat
    let expanded: Bool
    let dense: Bool
    let showScope: Bool
    let loading: Bool
    @ObservedObject var connections: ProviderConnections
    @Binding var open: Bool

    private var roomy: Bool { width >= 330 }
    private var large: Bool { expanded && width >= 420 }
    private var gap: CGFloat { dense ? 1 : roomy ? 7 : 2 }
    private var bodyFont: Font { .astra(size: large ? 14 : roomy ? 13 : 11) }

    var body: some View {
        VStack(alignment: .leading, spacing: gap) {
            Button { open.toggle() } label: {
                VStack(alignment: .leading, spacing: gap) {
                    if let activity = row.activity, let input = activity.input, let output = activity.output {
                        if dense { compactHeader(activity) } else { header }
                        metrics(input: input, output: output, price: activity.price)
                    } else {
                        header
                        if row.accountLabel == nil {
                            Text(loading ? "Reading usage…" : "No token data")
                                .foregroundStyle(AstraStyle.muted)
                        }
                    }
                    if !dense || row.activity?.input == nil, let account = row.accountLabel {
                        Text(verbatim: account).monospacedDigit().foregroundStyle(AstraStyle.muted)
                    }
                    if !dense || row.activity?.input == nil, let limit = row.limit { limitLine(limit) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(row.id.displayName + " usage")
            .accessibilityValue(row.summary)
            .accessibilityHint(open ? "Hide details" : "Show details and refresh limits")
            .accessibilityIdentifier("widget-usage-\(row.id.rawValue)")
            .help(row.summary)
            if open { detail }
        }
        .font(bodyFont)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                title
                badges.fixedSize()
                chevron
            }
            VStack(alignment: .leading, spacing: gap) {
                HStack(spacing: 3) { title; chevron }
                badges.fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var title: some View {
        HStack(spacing: dense ? 4 : 5) {
            ProviderMark(provider: row.id, size: roomy ? 17 : 13)
            Text(row.id.displayName).font(.astra(size: large ? 17 : roomy ? 15 : 12, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.82)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var chevron: some View {
        AstraIcon(open ? "chevron-up" : "chevron-down", size: 10).foregroundStyle(AstraStyle.muted)
    }

    private var badges: some View {
        HStack(spacing: 5) {
            if showScope, row.activity?.amounts.tokens != nil || row.importedAt != nil {
                Text(row.scope).foregroundStyle(AstraStyle.muted)
            }
            if row.activity?.partial == true {
                Text("Partial").foregroundStyle(AstraStyle.muted)
            }
        }
    }

    // Reserve two lines for history and price. A quota is supplementary and
    // always remains available in the disclosure and the spoken summary.
    private func compactHeader(_ activity: UsageWidgetActivity) -> some View {
        ViewThatFits(in: .horizontal) {
            if let limit = row.limit {
                headline(activity, limit: compactLimit(limit))
                if row.quota.status != .observed(false) {
                    if let percent = row.quota.details?.percent {
                        headline(activity, limit: "\(percent)% left")
                    } else if let used = row.quota.windows.compactMap(\.used).first {
                        headline(activity, limit: "\(used)% used")
                    }
                }
            }
            headline(activity, limit: nil)
            VStack(alignment: .leading, spacing: gap) {
                HStack(spacing: 3) { title; chevron }
                if activity.partial { Text("Partial").foregroundStyle(AstraStyle.muted) }
                if let price = activity.price { Text(verbatim: price).monospacedDigit() }
            }
        }
    }

    private func headline(_ activity: UsageWidgetActivity, limit: String?) -> some View {
        HStack(spacing: width < 180 ? 3 : 5) {
            title
            if activity.partial { Text("Partial").font(.astra(.caption)).foregroundStyle(AstraStyle.muted).fixedSize() }
            if let limit { Text(verbatim: limit).font(.astra(.caption)).foregroundStyle(AstraStyle.muted).fixedSize() }
            if let price = activity.price { Text(verbatim: price).monospacedDigit().fixedSize() }
            chevron
        }
    }

    private func metrics(input: Int, output: Int, price: String?) -> some View {
        let source = row.activity?.device == true && row.importedAt == nil ? "Device" : row.scope
        let trailing = dense ? (showScope ? source : nil) : price
        let subtitle = trailing.map {
            Text(verbatim: $0)
                .font(dense && width < 180 ? .astra(.caption) : bodyFont)
                .foregroundStyle(dense ? AstraStyle.muted : AstraStyle.text)
        }
        let pair = HStack(spacing: dense ? 6 : roomy ? 18 : 10) {
            measure(input, label: roomy ? "input" : "in")
            measure(output, label: roomy ? "output" : "out")
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                pair.frame(maxWidth: .infinity, alignment: .leading)
                subtitle
            }
            VStack(alignment: .leading, spacing: gap) { pair; subtitle }
            VStack(alignment: .leading, spacing: gap) {
                measure(input, label: "in")
                measure(output, label: "out")
                subtitle
            }
        }
        .monospacedDigit()
    }

    private func compactLimit(_ value: String) -> String {
        value.replacingOccurrences(of: " hr · ", with: "h ")
            .replacingOccurrences(of: " days · ", with: "d ")
            .replacingOccurrences(of: " min · ", with: "m ")
    }

    private func measure(_ value: Int, label: String) -> some View {
        HStack(spacing: 3) {
            Text(large ? value.formatted() : UsageChart.compact(value)).fontWeight(.medium)
            Text(label).foregroundStyle(AstraStyle.muted)
        }
        .fixedSize()
        .frame(minWidth: roomy ? (large ? 135 : 98) : nil, alignment: .leading)
    }

    private func limitLine(_ text: String) -> some View {
        HStack(spacing: 7) {
            Text(verbatim: text).foregroundStyle(AstraStyle.muted)
                .frame(minWidth: roomy ? 138 : width >= 230 ? 118 : nil, alignment: .leading)
            if width >= 180, row.quota.status != .observed(false), row.quota.details?.percent == nil,
               let used = row.quota.windows.first?.used {
                GeometryReader { area in
                    Capsule().fill(AstraStyle.line)
                        .overlay(alignment: .leading) {
                            Capsule().fill(AstraStyle.muted).frame(width: area.size.width * CGFloat(used) / 100)
                        }
                }
                .frame(minWidth: 24, maxWidth: 152, minHeight: 4, maxHeight: 4)
                .accessibilityHidden(true)
            }
        }
    }

    private static let planFields: Set<String> = ["Plan", "Scope", "Spending limit", "Consumed", "Remaining"]

    private var detail: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let data = row.activity {
                if let input = data.input, let output = data.output {
                    if dense && showScope { Text(row.scope) }
                    Text("\(input.formatted()) input · \(output.formatted()) output")
                    let cached = data.amounts.cacheRead + data.amounts.cacheWrite
                    if cached > 0 { Text("Includes \(cached.formatted()) cached input tokens.") }
                }
                ForEach(data.priceDetails, id: \.self) { Text(verbatim: $0) }
                if data.readIncomplete {
                    Text("Some activity could not be read.")
                } else if data.partial {
                    Text("Earlier activity may be missing.")
                }
            }
            if dense, row.activity?.input != nil, let account = row.accountLabel { Text(verbatim: account) }
            if let imported = row.importedAt {
                Text("Imported \(imported.formatted(date: .abbreviated, time: .shortened))")
            } else if row.id == .cursor, row.activity?.amounts.tokens == nil {
                Text("Import a Cursor dashboard CSV in Settings → Usage.")
            }
            HStack {
                Text("Account limits").fontWeight(.medium)
                Spacer(minLength: 0)
                AstraIconButton("Refresh \(row.id.displayName) limits", icon: "refresh", size: 13) {
                    guard let account = connections.displayedAccount(row.id) else { return }
                    Task { await connections.refreshDisplayedUsage(account) }
                }
                .disabled(!connections.showsRefreshUsage(row.id))
            }
            if case .observed = row.quota.status {
                if row.quota.windows.isEmpty { Text(row.quota.summary) }
                ForEach(row.quota.windows) { window in
                    Text(window.summary ?? window.name)
                    if let reset = window.reset {
                        Text("Resets \(reset.formatted(date: .abbreviated, time: .shortened))")
                    }
                }
                if let details = row.quota.details {
                    ForEach(details.rows.filter { Self.planFields.contains($0.label) }, id: \.label) { field in
                        LabeledContent(field.label, value: field.value)
                    }
                }
                if let observed = row.quota.observedAt {
                    Text("Checked \(observed.formatted(date: .abbreviated, time: .shortened))")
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
