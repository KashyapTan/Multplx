import SwiftUI

/// Shared presentation for the project, report and prerequisite lists.
struct WidgetRecordSummary: View {
    let value: String
    let label: String
    let stale: Bool

    var body: some View {
        let full = stale ? "Last known, \(label)" : label
        ViewThatFits(in: .horizontal) {
            Text(verbatim: full).lineLimit(1).fixedSize()
            Text(verbatim: stale ? "Stale" : value)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .fontWeight(.medium)
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: full))
        .help(full)
    }
}

struct WidgetRecordRow: View {
    let title: String
    let badge: String?
    let subtitle: String
    var extra: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(verbatim: title).fontWeight(.medium).lineLimit(1).fixedSize()
                    if let badge {
                        Spacer(minLength: 0)
                        Text(verbatim: badge).font(.astra(.caption, weight: .medium)).fixedSize()
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).fontWeight(.medium).lineLimit(2)
                    if let badge { Text(verbatim: badge).font(.astra(.caption, weight: .medium)) }
                }
            }
            if !subtitle.isEmpty { Text(verbatim: subtitle).font(.astra(.caption)).foregroundStyle(.secondary).lineLimit(2) }
            if let extra { Text(verbatim: extra).font(.astra(.caption)).foregroundStyle(.secondary).lineLimit(2) }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 4)
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct WidgetRecordInspector<Content: View>: View {
    let title: String
    let close: () -> Void
    var pathButton: WorkspacePathButton? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(verbatim: title).font(.astra(.headline)).accessibilityAddTraits(.isHeader)
                pathButton
                Spacer(minLength: 0)
                WorkspaceToolbarButton(symbol: "x", label: "Close \(title)", action: close)
            }
            Divider()
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 10, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .astraButtonStyle(.plain)
    }
}
