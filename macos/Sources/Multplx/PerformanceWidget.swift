import SwiftUI

@MainActor struct PerformanceWidget: View {
    let context: WidgetContext
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var enabled
    @State private var metric = PerformanceWidgetMetric.cpu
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

    private var foldedValue: String {
        if context.size.width >= 90 { return "App \(metric.rawValue) \(app.label(metric))" }
        guard let point = app.points.last else { return "No data" }
        return point.value(metric) == nil ? "Starting" : app.label(metric)
    }

    var body: some View {
        let interval = PerformanceWidgetSampling.cadence(active: active, collapsed: context.collapsed, runtime: false)
        let owner = self.owner
        let runtime = self.runtime.points.last?.sample.owner == owner ? self.runtime : PerformanceWidgetHistory()
        Group {
            if !active {
                Text("Sampling paused").foregroundStyle(.secondary)
            } else if context.collapsed {
                Text(foldedValue).lineLimit(1)
                    .help("App \(metric.rawValue) \(app.label(metric))")
                    .accessibilityLabel("Mac app \(metric.rawValue), \(app.label(metric)), \(metric.explanation)")
            } else {
                PerformanceWidgetContent(metric: $metric, size: context.size, app: app, runtime: runtime, thermal: thermal)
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

struct PerformanceWidgetContent: View {
    @Binding var metric: PerformanceWidgetMetric
    let size: CGSize
    let app, runtime: PerformanceWidgetHistory
    let thermal: ProcessInfo.ThermalState

    private var detail: Bool { size.height >= 168 }
    private var hot: Bool { thermal == .serious || thermal == .critical }
    private var graphHeight: CGFloat {
        if hot && !detail { return 22 }
        return min(180, max(28, size.height * (detail ? 0.42 : 0.34)))
    }

    var body: some View {
        AstraScrollView {
            VStack(alignment: .leading, spacing: detail ? 10 : 6) {
                Group {
                    if size.width >= 124 {
                        picker.pickerStyle(.segmented).controlSize(.small)
                    } else {
                        picker.pickerStyle(.menu)
                    }
                }
                .labelsHidden().help("Switch between CPU use and memory")
                .accessibilityLabel("Performance metric")
                .accessibilityIdentifier("widget-performance-metric")
                if hot { temperature }
                PerformanceWidgetGraph(app: app, runtime: runtime, metric: metric,
                    height: graphHeight,
                    detail: detail)
                if detail {
                    Text(metric.explanation).font(.astra(.caption)).foregroundStyle(.secondary)
                    if !app.points.isEmpty && !hot { temperature }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var picker: some View {
        Picker("Metric", selection: $metric) {
            ForEach(PerformanceWidgetMetric.allCases, id: \.self) { metric in
                Text(metric.rawValue).tag(metric)
            }
        }
    }

    private var temperature: some View {
        Text("Mac thermal state: \(thermalLabel)").font(.astra(.caption)).foregroundStyle(hot ? Color.orange : .secondary)
    }

    private var thermalLabel: String {
        switch thermal {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unavailable"
        }
    }

}
