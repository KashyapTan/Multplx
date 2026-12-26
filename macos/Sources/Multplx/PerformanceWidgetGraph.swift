import SwiftUI

struct PerformanceWidgetGraph: View {
    let app, runtime: PerformanceWidgetHistory
    let metric: PerformanceWidgetMetric
    let height: CGFloat
    var detail = true

    var body: some View {
        let plot = Plot(app: app, runtime: runtime, metric: metric)
        if let first = plot.first, let last = plot.last {
            VStack(spacing: 4) {
                key("App", history: app, dashed: false)
                key("Runtime", history: runtime, dashed: true)
                GeometryReader { geometry in
                    ZStack {
                        VStack(spacing: 0) {
                            Divider()
                            Spacer()
                            Divider()
                            Spacer()
                            Divider()
                        }
                        line(plot.app, plot: plot, size: geometry.size, dashed: false)
                        line(plot.runtime, plot: plot, size: geometry.size, dashed: true)
                    }
                }.frame(height: height).padding(.horizontal, 3)
                if detail {
                    HStack {
                        if first.observed < last.observed {
                            Text(first.observed.formatted(date: .omitted, time: .standard))
                            Spacer()
                        }
                        Text(last.observed.formatted(date: .omitted, time: .standard))
                    }
                    .foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .font(.astra(.caption))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Recent \(metric.rawValue) samples, oldest first")
            .accessibilityValue(plot.description(metric))
        } else {
            Text(app.points.isEmpty && runtime.points.isEmpty ? "Waiting for samples" : "Measuring " + metric.rawValue + "…")
                .foregroundStyle(.secondary).font(.astra(.callout))
                .help(metric.explanation)
        }
    }

    private func color(_ dashed: Bool) -> Color { dashed ? .purple : .teal }

    private func key(_ name: String, history: PerformanceWidgetHistory, dashed: Bool) -> some View {
        let time = history.points.last?.sample.observed.formatted(date: .omitted, time: .standard)
        return HStack(spacing: 5) {
            Path { path in
                path.move(to: .zero)
                path.addLine(to: CGPoint(x: 18, y: 0))
            }
            .stroke(color(dashed), style: StrokeStyle(lineWidth: 2, dash: dashed ? [4, 3] : []))
            .frame(width: 18, height: 1)
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(name)
                    Spacer(minLength: 3)
                    Text(history.label(metric)).fontWeight(.semibold).monospacedDigit()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                    Text(history.label(metric)).fontWeight(.semibold).monospacedDigit()
                }
            }
        }
        .font(.astra(.callout))
        .help((time.map { "Sampled at " + $0 + ". " } ?? "") + metric.explanation)
    }

    @ViewBuilder private func line(_ series: [Plot.Entry], plot: Plot, size: CGSize, dashed: Bool) -> some View {
        let points = series.map { plot.position($0, size: size) }
        if let last = points.last {
            Path { path in path.addLines(points) }
                .stroke(color(dashed), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round,
                                                         dash: dashed ? [4, 4] : []))
            Circle().fill(color(dashed)).frame(width: 5, height: 5).position(last)
        }
    }

    struct Plot {
        typealias Entry = (sample: PerformanceWidgetSample, value: Double)
        let app, runtime: [Entry]
        let first, last: PerformanceWidgetSample?
        let maximum: Double

        init(app: PerformanceWidgetHistory, runtime: PerformanceWidgetHistory, metric: PerformanceWidgetMetric) {
            func series(_ history: PerformanceWidgetHistory) -> [Entry] {
                history.points.compactMap { point in
                    point.value(metric).map { (point.sample, $0) }
                }
            }
            self.app = series(app)
            self.runtime = series(runtime)
            let all = self.app + self.runtime
            first = all.min { $0.sample.monotonicNs < $1.sample.monotonicNs }?.sample
            last = all.max { $0.sample.monotonicNs < $1.sample.monotonicNs }?.sample
            maximum = max(1, all.map(\.value).max() ?? 1)
        }

        func position(_ entry: Entry, size: CGSize) -> CGPoint {
            let start = first?.monotonicNs ?? 0
            let elapsed = Double(entry.sample.monotonicNs - start)
            let span = Double((last?.monotonicNs ?? start) - start)
            return CGPoint(x: size.width * (span > 0 ? elapsed / span : 1),
                           y: size.height * (1 - entry.value / maximum))
        }

        func description(_ metric: PerformanceWidgetMetric) -> String {
            func values(_ entries: [Entry]) -> String {
                entries.isEmpty ? "unavailable" : entries.map { metric.format($0.value) }.joined(separator: ", ")
            }
            return "Mac app, \(values(app)). Runtime, \(values(runtime))."
        }
    }
}
