import SwiftUI

/// Share the line pattern as well as the color with the process key.
private struct SeriesStyle {
    let color: Color
    let stroke: StrokeStyle

    init(runtime: Bool, scheme: ColorScheme) {
        if scheme == .dark {
            color = runtime ? Color(red: 1, green: 0.72, blue: 0.42) : Color(red: 0.35, green: 0.8, blue: 1)
        } else {
            color = runtime ? Color(red: 0.67, green: 0.29, blue: 0.04) : Color(red: 0.02, green: 0.38, blue: 0.62)
        }
        stroke = StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round, dash: runtime ? [4, 4] : [])
    }
}

struct PerformanceWidgetSeriesKey: View {
    let runtime: Bool
    let layout: PerformanceWidgetLayout
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let style = SeriesStyle(runtime: runtime, scheme: scheme)
        let detail = runtime
            ? "Runtime measures the Multplx process that coordinates agents, excluding separate provider processes."
            : "App measures the Multplx Mac app, including the graph and chat windows."
        HStack(spacing: 4) {
            if layout.keyWidth > 0 {
                Path { path in
                    path.move(to: .zero)
                    path.addLine(to: CGPoint(x: layout.keyWidth, y: 0))
                }
                .stroke(style.color, style: style.stroke)
                .frame(width: layout.keyWidth, height: 1)
                .accessibilityHidden(true)
            }
            Text(runtime ? (layout.size.width < 155 ? "Host" : "Runtime") : "App")
                .overlay(alignment: .bottom) {
                    if layout.keyWidth == 0 && layout.chartHeight > 0 {
                        Path { path in
                            path.move(to: .zero)
                            path.addLine(to: CGPoint(x: 16, y: 0))
                        }.stroke(style.color, style: style.stroke)
                            .frame(width: 16, height: 1).offset(y: 2)
                            .accessibilityHidden(true)
                    }
                }
        }
        .frame(width: layout.columnWidth, alignment: .trailing)
        .contentShape(Rectangle())
        .help(detail)
        .accessibilityHint(Text(verbatim: detail))
    }
}

struct PerformanceWidgetGraph: View {
    let app, runtime: PerformanceWidgetHistory
    let metric: PerformanceWidgetMetric
    let layout: PerformanceWidgetLayout
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let plot = Plot(app: app, runtime: runtime, metric: metric)
        let summary = "Mac app, \(app.label(metric)). Runtime, \(runtime.label(metric))."
        VStack(spacing: 0) {
            HStack(spacing: layout.spacing) {
                Text(layout.abbreviated && metric == .memory ? "RAM" : metric.rawValue)
                    .font(.astra(size: layout.font, weight: .medium))
                    .frame(width: layout.titleWidth, alignment: .leading)
                value(app)
                value(runtime)
            }
            .frame(height: layout.row)
            if layout.chartHeight > 0 && (!plot.app.isEmpty || !plot.runtime.isEmpty) {
                chart(plot).frame(height: layout.chartHeight)
            }
        }
        .frame(height: layout.row + layout.chartHeight, alignment: .top)
        .contentShape(Rectangle())
        .help(summary + "\n" + metric.explanation)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(Text(verbatim: metric.rawValue))
        .accessibilityValue(Text(verbatim: summary))
        .accessibilityHint(Text(verbatim: metric.explanation))
        .accessibilityCustomContent("Samples, oldest first", Text(verbatim: plot.description(metric)))
        .accessibilityIdentifier(metric == .cpu ? "widget-performance-cpu" : "widget-performance-memory")
    }

    private func value(_ history: PerformanceWidgetHistory) -> some View {
        Text(verbatim: history.reading(metric, compact: layout.compact))
            .font(.astra(size: layout.font, weight: .semibold)).monospacedDigit()
            .minimumScaleFactor(0.64)
            .frame(width: layout.columnWidth, alignment: .trailing)
    }

    private func chart(_ plot: Plot) -> some View {
        HStack(spacing: 0) {
            if layout.scaleLabels {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: metric.format(plot.ceiling))
                    Spacer(minLength: 0)
                    Text("0")
                }
                .font(.astra(size: min(11, layout.font - 1))).monospacedDigit()
                .foregroundStyle(contrast == .increased ? AstraStyle.text : AstraStyle.muted)
                .padding(.trailing, 3)
                .frame(width: layout.titleWidth, alignment: .leading)
            }
            GeometryReader { geometry in
                ZStack {
                    VStack(spacing: 0) {
                        Divider()
                        Spacer(minLength: 0)
                        if layout.chartHeight >= 32 {
                            Divider()
                            Spacer(minLength: 0)
                        }
                        Divider()
                    }
                    line(plot.app, plot: plot, size: geometry.size, runtime: false)
                    line(plot.runtime, plot: plot, size: geometry.size, runtime: true)
                }
            }
            .padding(.horizontal, 3)
            .padding(.vertical, layout.scaleLabels ? 7 : 4)
        }
    }

    @ViewBuilder private func line(_ series: [Plot.Entry], plot: Plot, size: CGSize, runtime: Bool) -> some View {
        let style = SeriesStyle(runtime: runtime, scheme: scheme)
        let points = series.map { plot.position($0, size: size) }
        if let last = points.last {
            Path { path in path.addLines(points) }.stroke(style.color, style: style.stroke)
            Circle().fill(style.color).frame(width: 5, height: 5).position(last)
        }
    }

    struct Plot {
        typealias Entry = (sample: PerformanceWidgetSample, value: Double)
        let app, runtime: [Entry]
        let first, last: PerformanceWidgetSample?
        let maximum, ceiling: Double

        init(app: PerformanceWidgetHistory, runtime: PerformanceWidgetHistory, metric: PerformanceWidgetMetric) {
            func series(_ history: PerformanceWidgetHistory) -> [Entry] {
                history.points.compactMap { point in
                    point.value(metric).map { (point.sample, $0) }
                }
            }
            self.app = series(app)
            self.runtime = series(runtime)
            // Align the time axes. CPU has no rate until the second sample.
            let starts = [app.points.first?.sample, runtime.points.first?.sample].compactMap { $0 }
            let ends = [app.points.last?.sample, runtime.points.last?.sample].compactMap { $0 }
            first = starts.min { $0.monotonicNs < $1.monotonicNs }
            last = ends.max { $0.monotonicNs < $1.monotonicNs }
            maximum = (self.app + self.runtime).map(\.value).max() ?? 0
            // Rounded ticks keep a noisy process from constantly rescaling
            // the plot. Never cap CPU at one core or subtract a memory floor.
            let peak = max(maximum, metric == .cpu ? 5 : 1_000_000)
            let magnitude = pow(10, floor(log10(peak)))
            ceiling = [1, 2, 2.5, 5, 7.5, 10].map { $0 * magnitude }.first { $0 >= peak } ?? peak
        }

        func description(_ metric: PerformanceWidgetMetric) -> String {
            func values(_ entries: [Entry]) -> String {
                entries.isEmpty ? "unavailable" : entries.map { metric.format($0.value) }.joined(separator: ", ")
            }
            return "Mac app, \(values(app)). Runtime, \(values(runtime))."
        }

        func position(_ entry: Entry, size: CGSize) -> CGPoint {
            let start = first?.monotonicNs ?? 0
            let elapsed = Double(entry.sample.monotonicNs - start)
            let span = Double((last?.monotonicNs ?? start) - start)
            return CGPoint(x: size.width * (span > 0 ? elapsed / span : 1),
                           y: size.height * (1 - entry.value / ceiling))
        }
    }
}
