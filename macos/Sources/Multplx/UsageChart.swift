import SwiftUI

/// Daily columns share a scale and a provider order. Missing days stay
/// selectable so the keyboard and VoiceOver can also inspect gaps.
struct UsageChart: View {
    let series: UsageSeries
    @Binding var pinned: Int?
    @Binding var expanded: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    private var index: Int {
        if let pinned, series.points.indices.contains(pinned) { return pinned }
        return series.points.lastIndex { $0.amounts.tokens != nil } ?? 0
    }

    private var peak: Int { max(1, series.points.compactMap(\.amounts.tokens).max() ?? 0) }

    private func tint(_ id: String) -> Color {
        switch id {
        case "codex": AstraStyle.text
        case "claude": AstraStyle.muted
        default: AstraStyle.text.opacity(contrast == .increased ? 0.48 : 0.35)
        }
    }

    static func compact(_ value: Int) -> String {
        value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            plot.frame(height: 200)
            HStack {
                Text(series.points.first?.label ?? "")
                Spacer()
                Text(series.points.last?.label ?? "")
            }
            .font(SettingsLayout.secondaryFont).monospacedDigit().foregroundStyle(AstraStyle.muted)
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 22) { legend }.fixedSize()
                VStack(alignment: .leading, spacing: 8) { legend }
            }
            if let note = series.coverage {
                Text(note).font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
            }
            if let cost = series.totals.reportedCost {
                Text(verbatim: cost).font(SettingsLayout.secondaryFont).monospacedDigit()
            }
            if expanded && series.points.indices.contains(index) {
                Divider()
                details(series.points[index])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage-chart")
    }

    private var plot: some View {
        let maximum = peak
        return GeometryReader { geometry in
            let count = CGFloat(max(1, series.points.count))
            let gap = min(12, geometry.size.width / count * 0.32)
            let height = geometry.size.height
            ZStack {
                ForEach([0.25, 0.5, 0.75], id: \.self) { fraction in
                    Rectangle().fill(AstraStyle.line).frame(height: 1)
                        .offset(y: height * (fraction - 0.5)).accessibilityHidden(true)
                }
                HStack(alignment: .bottom, spacing: 0) {
                    ForEach(series.points, id: \.date) { point in
                        Button {
                            pinned = point.index
                            expanded = true
                        } label: {
                            VStack(spacing: 0) {
                                if point.amounts.tokens == 0 {
                                    // A baseline tick distinguishes a recorded zero from a gap.
                                    Capsule().fill(AstraStyle.muted).frame(height: 2)
                                }
                                ForEach(series.sources) { provider in
                                    if let tokens = point.amounts.byProvider[provider.id], tokens > 0 {
                                        Rectangle().fill(tint(provider.id))
                                            .frame(height: height * CGFloat(tokens) / CGFloat(maximum))
                                    }
                                }
                            }
                            .frame(maxWidth: 52)
                            .mask(UnevenRoundedRectangle(topLeadingRadius: 3, topTrailingRadius: 3))
                            .padding(.horizontal, gap / 2)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .background(expanded && point.index == index ? AstraStyle.selection : .clear,
                                        in: RoundedRectangle(cornerRadius: 4))
                            .contentShape(Rectangle())
                        }
                        .astraButtonStyle(.plain)
                        .accessibilityLabel(point.label + " UTC")
                        .accessibilityValue(description(point))
                        .accessibilityAddTraits(expanded && point.index == index ? .isSelected : [])
                        .help(point.label + " UTC · " + description(point))
                    }
                }
            }
        }
    }

    private func description(_ day: UsagePoint) -> String {
        guard let total = day.amounts.tokens else { return series.dayWithoutTokens(day) }
        let amounts = series.sources.compactMap { provider in
            day.amounts.byProvider[provider.id].map { "\(provider.name) \($0.formatted())" }
        }
        return (["\(total.formatted()) tokens"] + amounts).joined(separator: " · ")
    }

    private var legend: some View {
        ForEach(series.sources) { provider in
            let value = series.totals.byProvider[provider.id]
            HStack(spacing: 7) {
                Circle().fill(tint(provider.id)).frame(width: 9, height: 9).accessibilityHidden(true)
                Text(provider.name)
                Text(value.map(Self.compact) ?? "—").fontWeight(.semibold).monospacedDigit()
            }
            .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(provider.name)
            .accessibilityValue(value.map { "\($0.formatted()) tokens" } ?? "No tokens recorded")
            .help(value.map { "\($0.formatted()) tokens" } ?? "No tokens recorded")
        }
    }

    private func details(_ day: UsagePoint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                step(-1)
                Text(day.label + " UTC").fontWeight(.medium)
                step(1)
                Spacer(minLength: 0)
                if let tokens = day.amounts.tokens {
                    Text("\(tokens.formatted()) tokens")
                } else {
                    Text(series.dayWithoutTokens(day)).foregroundStyle(AstraStyle.muted)
                }
                AstraIconButton("Close daily breakdown", icon: "x", size: 14) { expanded = false }
            }
            ForEach(series.sources) { source in
                if let count = day.amounts.byProvider[source.id] {
                    LabeledContent(source.name, value: count.formatted())
                }
            }
            if let tools = day.amounts.tools { LabeledContent("Recorded tool calls", value: tools.formatted()) }
            if let cost = day.amounts.reportedCost { Text(day.label + " · " + cost) }
        }
        .font(SettingsLayout.secondaryFont).monospacedDigit()
    }

    private func step(_ direction: Int) -> some View {
        let title = direction < 0 ? "Previous day" : "Next day"
        let target = index + direction
        return AstraIconButton(title, icon: direction < 0 ? "chevron-left" : "chevron-right", size: 14) {
            pinned = target
        }.disabled(!series.points.indices.contains(target))
    }
}
