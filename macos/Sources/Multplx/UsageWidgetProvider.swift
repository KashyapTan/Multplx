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

    var body: some View {
        VStack(alignment: .leading, spacing: gap) {
            Button { open.toggle() } label: {
                VStack(alignment: .leading, spacing: gap) {
                    header
                    if let activity = row.activity, let input = activity.input, let output = activity.output {
                        metrics(input: input, output: output, price: activity.price)
                    } else if row.accountLabel == nil {
                        Text(loading ? "Reading usage…" : "No token data")
                            .foregroundStyle(AstraStyle.muted)
                    }
                    if !dense || row.activity?.input == nil, let account = row.accountLabel {
                        Text(verbatim: account).monospacedDigit().foregroundStyle(AstraStyle.muted)
                    }
                    if let limit = row.limit {
                        if !dense || width < 155 || row.activity?.input == nil { limitLine(limit) }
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
            .help(row.summary)
            if open { detail }
        }
        .font(.astra(size: large ? 14 : roomy ? 13 : 11))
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
        HStack(spacing: 5) {
            ProviderMark(provider: row.id, size: roomy ? 17 : 13)
            Text(row.id.displayName).font(.astra(size: large ? 17 : roomy ? 15 : 12, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.82)
            Spacer(minLength: 0)
        }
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
            if dense, width >= 155, let price = row.activity?.price {
                Text(verbatim: price).monospacedDigit()
            }
        }
    }

    @ViewBuilder private func metrics(input: Int, output: Int, price: String?) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: dense ? 6 : roomy ? 18 : 10) {
                measure(input, label: roomy ? "input" : "in")
                measure(output, label: roomy ? "output" : "out")
                Spacer(minLength: 0)
                if dense, width >= 155, let limit = row.limit {
                    Text(verbatim: compactLimit(limit)).foregroundStyle(AstraStyle.muted).fixedSize()
                } else if !dense || width < 155, let price { Text(verbatim: price).fixedSize() }
            }
            VStack(alignment: .leading, spacing: gap) {
                measure(input, label: "in")
                measure(output, label: "out")
                if dense, width >= 155, let limit = row.limit {
                    Text(verbatim: limit).foregroundStyle(AstraStyle.muted)
                } else if !dense || width < 155, let price { Text(verbatim: price) }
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
