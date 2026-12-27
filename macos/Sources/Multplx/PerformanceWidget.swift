import SwiftUI

@MainActor struct PerformanceWidget: View {
    let context: WidgetContext
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var enabled
    @State private var app = PerformanceWidgetHistory()
    @State private var runtime = PerformanceWidgetHistory()
    @State private var thermal = ProcessInfo.ThermalState.nominal
    @State private var unsupportedOwner: String?

    // The board disables widgets covered by a sheet, inspector or another
    // enlarged widget. Both sampling task IDs become nil while covered.
    private var active: Bool { enabled && phase == .active }

    private var owner: String? {
        let host = context.workspace.host
        guard active, !context.collapsed, !context.stale, context.snapshot.home == host.home.path,
              host.hasLiveSnapshot else { return nil }
        return host.snapshot?.ownerID
    }

    var body: some View {
        let interval = PerformanceWidgetSampling.cadence(active: active, collapsed: context.collapsed, runtime: false)
        let owner = self.owner
        let runtime = self.runtime.points.last?.sample.owner == owner ? self.runtime : PerformanceWidgetHistory()
        Group {
            if !active {
                Text("Sampling paused").font(.astra(.caption)).foregroundStyle(.secondary)
            } else if context.collapsed {
                PerformanceWidgetSummary(app: app, size: context.size)
            } else {
                PerformanceWidgetContent(size: context.size, app: app, runtime: runtime, thermal: thermal)
            }
        }
        .task(id: interval) {
            await PerformanceWidgetSampling.run(interval: interval) {
                let sample = await PerformanceWidgetSample.application()
                guard !Task.isCancelled else { return false }
                app.record(sample)
                thermal = ProcessInfo.processInfo.thermalState
                return true
            }
        }
        .task(id: owner) {
            guard let owner, owner != unsupportedOwner else { return }
            let cadence = PerformanceWidgetSampling.cadence(active: active, collapsed: context.collapsed, runtime: true)
            await PerformanceWidgetSampling.run(interval: cadence) {
                do {
                    let sample = try await PerformanceWidgetSample.runtime(context.workspace.host, owner: owner)
                    guard !Task.isCancelled else { return false }
                    self.runtime.record(sample)
                } catch {
                    guard !Task.isCancelled else { return false }
                    self.runtime.record(nil)
                    if (error as? NativeHostError)?.code == "invalid_request" {
                        unsupportedOwner = owner
                        return false
                    }
                }
                return true
            }
        }
    }
}

/// Folding stops runtime reads. Keep both app values visible, even in the
/// 38-point slot between the move and expand controls on a minimum-width card.
struct PerformanceWidgetSummary: View {
    let app: PerformanceWidgetHistory
    let size: CGSize

    var body: some View {
        let cpu = app.reading(.cpu, compact: true)
        let memory = app.reading(.memory, compact: true)
        let description = "Mac app CPU, \(app.label(.cpu)). Memory, \(app.label(.memory))."
        Group {
            if size.width < 92 && size.height >= 23 {
                VStack(spacing: 0) {
                    Text(cpu)
                    Text(memory)
                }.font(.astra(size: min(11, size.height / 2.6), weight: .medium))
            } else {
                ViewThatFits(in: .horizontal) {
                    Text("App   CPU \(cpu)   Memory \(memory)").fixedSize()
                    Text("CPU \(cpu)   RAM \(memory)").fixedSize()
                    Text("\(cpu) · \(memory)")
                }.font(.astra(size: 12, weight: .medium))
            }
        }
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel("Mac app performance")
        .accessibilityValue(description)
        .accessibilityIdentifier("widget-performance-summary")
        .help(description + "\n" + PerformanceWidgetMetric.cpu.explanation)
    }
}

/// One shared key, two rows of readings and independent, zero-based plots.
/// Drop the time axis and then the plots before compressing the latest values.
struct PerformanceWidgetLayout {
    let size: CGSize
    let font, row, gap, titleWidth, chartHeight: CGFloat
    let timeAxis: Bool
    var abbreviated: Bool { size.width < 181 }
    var compact: Bool { size.width < 208 }
    var scaleLabels: Bool { chartHeight >= 34 && size.width >= 180 }
    var keyWidth: CGFloat { size.width < 135 ? 0 : size.width < 200 ? 11 : 15 }
    var spacing: CGFloat { size.width < 110 ? 2 : 6 }
    var columnWidth: CGFloat { (size.width - titleWidth) / 2 - spacing }

    init(size: CGSize, preferred: CGFloat) {
        self.size = size
        let widthLimit = min(19, max(10, size.width / 17))
        let heightLimit = max(10, (size.height - 10) / 4.5)
        font = min(preferred, widthLimit, heightLimit)
        row = ceil(font * 1.35)
        gap = min(10, max(2, size.height / 28))
        titleWidth = min(size.width * 0.26, font * (size.width < 181 ? 2.6 : 4.5))
        timeAxis = size.height >= 196 && size.width >= 220
        let header = row + (timeAxis ? row + gap : 0)
        let remaining = size.height - header - 2 * (row + gap)
        chartHeight = remaining >= 36 ? floor(remaining / 2) : 0
    }
}

struct PerformanceWidgetContent: View {
    let size: CGSize
    let app, runtime: PerformanceWidgetHistory
    let thermal: ProcessInfo.ThermalState
    @ScaledMetric private var preferred: CGFloat = 14
    @Environment(\.colorSchemeContrast) private var contrast
    private var axisColor: Color { contrast == .increased ? AstraStyle.text : AstraStyle.muted }

    var body: some View {
        let layout = PerformanceWidgetLayout(size: size, preferred: preferred * (size.width >= 400 ? 1.25 : 1))
        VStack(alignment: .leading, spacing: layout.gap) {
            legend(layout)
            ForEach(PerformanceWidgetMetric.allCases, id: \.self) { metric in
                PerformanceWidgetGraph(app: app, runtime: runtime, metric: metric, layout: layout)
            }
            if layout.timeAxis { timeRange(layout) }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.72)
        .foregroundStyle(AstraStyle.text)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    private func legend(_ layout: PerformanceWidgetLayout) -> some View {
        HStack(spacing: layout.spacing) {
            Group {
                if thermal == .serious || thermal == .critical {
                    Image(systemName: "thermometer.high").accessibilityLabel(thermalLabel)
                } else { Color.clear }
            }.frame(width: layout.titleWidth, alignment: .leading).help(thermalLabel)
            PerformanceWidgetSeriesKey(runtime: false, layout: layout)
            PerformanceWidgetSeriesKey(runtime: true, layout: layout)
        }
        .font(.astra(size: max(10, layout.font - 1), weight: .medium))
        .frame(height: layout.row)
    }

    private func timeRange(_ layout: PerformanceWidgetLayout) -> some View {
        let plot = PerformanceWidgetGraph.Plot(app: app, runtime: runtime, metric: .memory)
        return HStack {
            if let first = plot.first, let last = plot.last, first.monotonicNs < last.monotonicNs {
                Text(first.observed.formatted(date: .omitted, time: .standard))
                Spacer()
                Text(last.observed.formatted(date: .omitted, time: .standard))
            }
        }
        .font(.astra(size: 12)).monospacedDigit()
        .padding(.leading, layout.titleWidth + 3)
        .padding(.trailing, 3)
        .foregroundStyle(axisColor)
        .frame(height: layout.row)
    }

    private var thermalLabel: String {
        switch thermal {
        case .nominal: "Mac thermal state is nominal."
        case .fair: "Mac thermal state is fair."
        case .serious: "Mac thermal state is serious."
        case .critical: "Mac thermal state is critical."
        @unknown default: "Mac thermal state is unavailable."
        }
    }
}
