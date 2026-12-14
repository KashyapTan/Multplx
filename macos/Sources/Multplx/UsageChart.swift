import Charts
import SwiftUI

enum UsageMetric: CaseIterable {
    case tokens, cost, tools

    func title(_ amounts: UsageAmounts) -> String {
        switch self {
        case .tokens: "Tokens"
        case .cost: amounts.costLabel
        case .tools: "Tool calls"
        }
    }

    func value(_ amounts: UsageAmounts) -> Double? {
        switch self {
        case .tokens: amounts.tokens.map(Double.init)
        case .cost: amounts.cost
        case .tools: amounts.tools.map(Double.init)
        }
    }

    func formatted(_ amounts: UsageAmounts) -> String {
        switch self {
        case .tokens: amounts.tokens?.formatted() ?? "Unavailable"
        case .cost: amounts.cost.map(UsageAmounts.usd) ?? "Unavailable"
        case .tools: amounts.tools?.formatted() ?? "Unavailable"
        }
    }
}

struct UsageChart: View {
    let series: UsageSeries
    @State private var selectedMetric = UsageMetric.tokens
    @State private var hovered: Int?
    @Binding var pinned: Int?
    @Binding var expanded: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    private var metric: UsageMetric {
        if selectedMetric.value(series.totals) != nil { return selectedMetric }
        return UsageMetric.allCases.first { $0.value(series.totals) != nil } ?? .tokens
    }

    private var index: Int {
        hovered ?? pinned ?? series.points.lastIndex { metric.value($0.amounts) != nil } ?? 0
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                ForEach(UsageMetric.allCases, id: \.self) { item in
                    metricButton(item)
                }
            }
            if let note = series.totals.billingNote {
                Text(note).font(.system(size: 13)).foregroundStyle(AstraStyle.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            DisclosureGroup("Daily chart and breakdown", isExpanded: $expanded) {
                VStack(spacing: 12) {
                    chart.frame(height: 176)
                    Divider()
                    dayDetails(series.points[index])
                }.padding(.top, 10)
            }
            .accessibilityIdentifier("usage-chart")
        }
        .padding(14).astraCard()
    }

    private func metricButton(_ item: UsageMetric) -> some View {
        let totals = series.totals
        let title = item.title(totals)
        let missing = item.value(totals) == nil
        let partial = item == .cost && totals.unpriced > 0 && !missing
        return Button { selectedMetric = item; expanded = true } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(title).font(.system(size: 13, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.8)
                    if partial { AstraIcon("circle-alert", size: 14) }
                }
                Text(item.formatted(totals))
                    .font(.system(size: 22, weight: .semibold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.6)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10).contentShape(Rectangle())
        }
        .buttonStyle(.plain).astraSelection(item == metric)
        .accessibilityLabel(title)
        .accessibilityValue(missing ? "Unavailable" : item.formatted(totals) + (partial ? ", partial" : ""))
        .accessibilityAddTraits(item == metric ? .isSelected : [])
        .help(missing ? "No \(title.lowercased()) recorded" : "Chart daily \(title.lowercased())" + (partial ? " (partial)" : ""))
        .disabled(missing)
    }

    private var chart: some View {
        let count = series.points.count
        let last = count - 1
        let ticks = (0...4).map { last * $0 / 4 }
        return Chart(series.points) { point in
            if let value = metric.value(point.amounts) {
                // An isolated observation has no neighboring x values from
                // which Charts can infer a bar width. Use calendar-day edges.
                RectangleMark(xStart: .value("Day", Double(point.index) + 0.14),
                              xEnd: .value("Day", Double(point.index) + 0.86),
                              yStart: .value(metric.title(series.totals), 0.0),
                              yEnd: .value(metric.title(series.totals), value))
                    .cornerRadius(count > 30 ? 2 : 4)
                    .foregroundStyle(AstraStyle.text.opacity(point.index == index ? 1 : contrast == .increased ? 0.76 : 0.52))
                    .accessibilityLabel(point.label)
                    .accessibilityValue(metric.formatted(point.amounts))
            }
        }
        .chartXScale(domain: 0...Double(count), range: .plotDimension(padding: 0))
        .chartXAxis {
            AxisMarks(values: ticks.map { Double($0) + 0.5 }) { value in
                if let position = value.as(Double.self) {
                    let day = Int(position)
                    AxisValueLabel(anchor: day == 0 ? .topLeading : day == last ? .topTrailing : .top) {
                        Text(series.points[day].label).font(.system(size: 12)).foregroundStyle(AstraStyle.muted)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 1, dash: [3, 4])).foregroundStyle(AstraStyle.line)
                if let number = value.as(Double.self) {
                    AxisValueLabel {
                        let compact = number.formatted(.number.notation(.compactName))
                        Text(metric == .cost ? "$" + compact : compact)
                            .font(.system(size: 12)).foregroundStyle(AstraStyle.muted)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let frame = proxy.plotFrame {
                    let rect = geometry[frame]
                    HStack(spacing: 0) {
                        ForEach(series.points) { point in
                            Button { pinned = point.index } label: {
                                Color.clear
                                    .frame(width: rect.width / CGFloat(count), height: rect.height)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).focusable(false)
                            .accessibilityLabel(point.label)
                            .accessibilityValue(metric.formatted(point.amounts))
                            .onHover { inside in
                                if inside { hovered = point.index }
                                else if hovered == point.index { hovered = nil }
                            }
                        }
                    }
                    .offset(x: rect.minX, y: rect.minY)
                }
            }
        }
        .accessibilityLabel("Daily \(metric.title(series.totals).lowercased()) in UTC")
    }

    private func dayDetails(_ point: UsagePoint) -> some View {
        let amounts = point.amounts
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                step(-1)
                Text(point.label).fontWeight(.semibold).frame(minWidth: 52)
                step(1)
                Spacer()
                if amounts.tokens == nil && amounts.tools == nil && amounts.cost == nil {
                    Text("No recorded activity").foregroundStyle(AstraStyle.muted)
                } else {
                    Text(daySummary(amounts)).fontWeight(.medium).multilineTextAlignment(.trailing)
                }
            }
            if amounts.tokens != nil {
                Text("Input \(amounts.input.formatted())  ·  Output \(amounts.output.formatted())  ·  Cache read \(amounts.cacheRead.formatted())  ·  Cache write \(amounts.cacheWrite.formatted())")
                    .foregroundStyle(AstraStyle.muted)
            }
            if !amounts.costDetails.isEmpty {
                Text(amounts.costDetails).foregroundStyle(AstraStyle.muted)
            }
        }
        .font(.system(size: 13)).monospacedDigit()
        .frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
    }

    private func daySummary(_ amounts: UsageAmounts) -> String {
        var parts = [String]()
        if let tokens = amounts.tokens { parts.append(tokens == 1 ? "1 token" : "\(tokens.formatted()) tokens") }
        if let tools = amounts.tools { parts.append(tools == 1 ? "1 tool call" : "\(tools.formatted()) tool calls") }
        return parts.joined(separator: "  ·  ")
    }

    private func step(_ direction: Int) -> some View {
        let title = direction < 0 ? "Previous day" : "Next day"
        let target = index + direction
        return Button { pinned = target } label: {
            AstraIcon(direction < 0 ? "chevron-left" : "chevron-right", size: 14)
                .frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(.plain).astraSelection(false)
        .disabled(!series.points.indices.contains(target))
        .accessibilityLabel(title).help(title)
    }
}
