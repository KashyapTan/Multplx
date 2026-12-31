import SwiftUI

@MainActor struct UsageWidget: View {
    let context: WidgetContext
    @State private var period = UsageWidgetPeriod.today
    @State private var day = Int(Date.now.timeIntervalSince1970 / 86_400)
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let host = context.workspace.host
        let active = !context.collapsed && !context.workspace.demo && !context.stale && enabled && phase == .active
        Group {
            if let snapshot = host.snapshot, context.snapshot.home == host.home.path,
               let scope = UsageCache.Scope(displaying: host, home: host.home) {
                let providers = UsageWidgetReading.providers(in: snapshot)
                if providers.isEmpty {
                    Text("No connected providers").foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("widget-usage-empty")
                } else {
                    UsageWidgetContent(context: context, snapshot: snapshot, scope: scope, providers: providers,
                                       active: active, connections: context.workspace.providerConnections, period: $period)
                        .id(scope.identity)
                }
            } else {
                Text("Usage unavailable").foregroundStyle(.secondary)
            }
        }
        .font(.astra(.caption))
        .task(id: active ? day : nil) {
            guard active else { return }
            let midnight = Date(timeIntervalSince1970: Double(day + 1) * 86_400)
            try? await Task.sleep(for: .seconds(max(0, midnight.timeIntervalSinceNow)))
            if !Task.isCancelled { day = Int(Date.now.timeIntervalSince1970 / 86_400) }
        }
    }
}

/// The compact card reserves one gap before the first provider and
/// two around each divider. Only drop names when the measured rows and
/// the actual number of quota bars would exceed the remaining height.
struct UsageWidgetLayout {
    let dense, tight, short: Bool
    let gap: CGFloat
    var controlsHeight: CGFloat { tight ? 24 : 28 }

    init(size: CGSize, count: Int, gauges: Int) {
        dense = size.height < CGFloat(60 * count + 30)
        tight = dense && (size.height < 148 || (size.height < 178 && gauges >= 2))
        let dividers = max(0, count - 1)
        let rowsHeight = CGFloat(27 * count + 11 * gauges)
        let free = size.height - 24 - CGFloat(dividers) - rowsHeight
        let space = floor(free / CGFloat(1 + 2 * dividers))
        short = tight && space < 2
        if short { gap = 4 }
        else if tight { gap = min(3, space) }
        else if dense { gap = size.width < 215 || size.height < 160 ? 3 : 4 }
        else { gap = size.width >= 320 ? 12 : 4 }
    }
}

@MainActor private struct UsageWidgetContent: View {
    let context: WidgetContext
    let snapshot: NativeHostSnapshot
    let scope: UsageCache.Scope
    let providers: [ChatHarness]
    let active: Bool
    @ObservedObject var connections: ProviderConnections
    @Binding var period: UsageWidgetPeriod
    @State private var history: UsageWidgetHistory?
    @State private var recent: UsageReport?
    @State private var earlier: UsageReport?
    @State private var refresh = UsageWidgetRefresh()
    @State private var earliestRead = ContinuousClock.now
    @State private var failed = false
    @State private var scanFailed = false
    @State private var reload = 0
    @State private var open = Set<ChatHarness>()

    private struct Check: Equatable {
        let providers: [ChatHarness]
        let lastCheck: Date
    }

    private struct Read: Equatable {
        let target: NativeTarget
        let revision: UInt64?
        let reload: Int
        var receipts: UsageWidgetHistory.Receipts = [:]
    }

    private var cache: UsageWidgetCache { context.workspace.usageCache.widget }
    private var host: NativeHostStore { context.workspace.host }

    var body: some View {
        let now = max(refresh.latest, .now)
        let imported = context.workspace.usageCache.imported(for: scope)
        let rows = providers.map { provider in
            UsageWidgetReading(provider: provider, snapshot: snapshot, history: history, period: period,
                               checking: connections.refreshingUsage == provider,
                               failure: connections.usageMessage(provider), now: now, imported: imported)
        }
        let layout = UsageWidgetLayout(size: context.size, count: rows.count,
                                       gauges: rows.compactMap { UsageWidgetQuota($0.quota) }.count)
        let expiry = rows.compactMap(\.expiry).min()
        let request = Read(target: scope.target, revision: snapshot.usageRevision, reload: reload)
        let device = Read(target: scope.target, revision: nil, reload: reload, receipts: history?.pending ?? [:])
        Group {
            if context.collapsed {
                folded(rows)
            } else {
                AstraScrollView {
                    VStack(alignment: .leading, spacing: layout.gap) {
                        controls(height: layout.controlsHeight)
                        ForEach(rows) { row in
                            if let index = providers.firstIndex(of: row.id), index > 0 {
                                let afterGauge = layout.dense && UsageWidgetQuota(rows[index - 1].quota) != nil
                                Rectangle().fill(AstraStyle.line).opacity(afterGauge ? 0 : 1)
                                    .frame(height: 1).accessibilityHidden(true)
                            }
                            UsageWidgetProvider(row: row, width: context.size.width, expanded: context.expanded,
                                                dense: layout.dense, tight: layout.tight, short: layout.short,
                                                loading: earlier == nil && !scanFailed,
                                                connections: connections,
                                                open: Binding(get: { open.contains(row.id) }, set: { value in
                                                    if value { open.insert(row.id) } else { open.remove(row.id) }
                                                }))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        // Ordinary stream updates use the lightweight host summary.
        // Only new receipts for pending CLI records need an earlier scan.
        .task(id: active ? request : nil) {
            guard active else { return }
            do {
                try await Task.sleep(until: earliestRead, clock: .continuous)
                earliestRead = ContinuousClock.now.advanced(by: .seconds(2))
                let result = try await UsageWidgetHistory.load(host: host, scope: scope)
                history = try UsageWidgetHistory(report: result, day: scope.utcDay, backfill: earlier)
                recent = result
                failed = false
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .task(id: active ? device : nil) {
            guard active else { return }
            do {
                var retry = reload > 0 && scanFailed
                while !Task.isCancelled {
                    let scan = try await cache.historical(scope, host: host, retry: retry, receipts: device.receipts)
                    retry = false
                    let result = scan.report
                    history = try UsageWidgetHistory(report: recent ?? result, day: scope.utcDay,
                                                     backfill: recent == nil ? nil : result)
                    earlier = result
                    scanFailed = false
                    try await Task.sleep(until: scan.nextRead(for: device.receipts), clock: .continuous)
                }
            } catch {
                if !Task.isCancelled { scanFailed = true }
            }
        }
        .onChange(of: snapshot.providers.filter { $0.usage != nil }.map(\.id)) { before, after in
            if !Set(before).isSubset(of: after) { refresh.wake() }
        }
        .onChange(of: expiry) { previous, _ in
            // A provider snapshot can retire a deadline just before its
            // sleeping task wakes. Consume that expiration exactly once.
            if let previous, previous <= .now { refresh.wake(at: previous) }
        }
        .onChange(of: connections.refreshingUsage) { _, provider in
            if provider == nil { refresh.available() }
        }
        .task(id: active ? Check(providers: providers, lastCheck: refresh.request) : nil) {
            guard active, !Task.isCancelled, refresh.start(busy: connections.refreshingUsage != nil) else { return }
            defer { refresh.finish() }
            await cache.refreshMissing(providers, identity: scope.identity, connections: connections, host: host)
        }
        .task(id: active ? expiry : nil) {
            guard active, let expiry else { return }
            try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
            if !Task.isCancelled { refresh.wake(at: expiry) }
        }
    }

    private func folded(_ rows: [UsageWidgetReading]) -> some View {
        let summary = rows.map { $0.id.displayName + " · " + $0.summary }
        return HStack(spacing: 4) {
            ViewThatFits(in: .horizontal) {
                if rows.contains(where: { $0.activity?.displayPrice != nil }) {
                    HStack(spacing: 7) {
                        ForEach(rows) { row in
                            HStack(spacing: 2) {
                                ProviderMark(provider: row.id, size: 13)
                                Text(verbatim: row.foldedPrice).monospacedDigit()
                            }
                        }
                    }
                    .fixedSize()
                }
                HStack(spacing: 4) {
                    ForEach(rows) { row in ProviderMark(provider: row.id, size: 13) }
                }
                .fixedSize()
                Color.clear.frame(width: 0)
            }
            Spacer(minLength: 0)
            Text(period.short).foregroundStyle(AstraStyle.muted).fixedSize()
        }
        .font(.astra(size: 11, weight: .medium))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel("Usage")
        .accessibilityValue(summary.joined(separator: ". "))
        .accessibilityIdentifier("widget-usage-folded")
        .help(summary.joined(separator: "\n"))
    }

    private func controls(height: CGFloat) -> some View {
        let retry = failed || scanFailed
        let available = max(0, context.size.width - (retry ? 28 : 0))
        return HStack(spacing: 0) {
            if retry {
                AstraIconButton("Incomplete history · Retry", icon: "refresh", size: 13) { reload += 1 }
                    .accessibilityIdentifier("widget-usage-retry")
            }
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                ForEach(UsageWidgetPeriod.allCases) { option in
                    Button { period = option } label: {
                        Text(option.short)
                            .font(.astra(size: context.expanded ? 13 : 11, weight: .medium))
                            .foregroundStyle(period == option ? AstraStyle.text : AstraStyle.muted)
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: height - 4)
                            .contentShape(Rectangle())
                    }
                    .astraButtonStyle(.plain)
                    .astraSelection(period == option)
                    .accessibilityAddTraits(period == option ? .isSelected : [])
                    .accessibilityLabel(option.label)
                    .accessibilityIdentifier("widget-usage-period-\(option.id)")
                    .help(option.label)
                }
            }
            .padding(2)
            .background(AstraStyle.line, in: RoundedRectangle(cornerRadius: 8))
            .frame(width: min(available, context.expanded ? 156 : 132))
        }
    }
}
