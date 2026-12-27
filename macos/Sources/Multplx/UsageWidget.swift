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
        let dense = providers.count > 1 && context.size.height < CGFloat(60 * providers.count + 30)
        let scopes = Set(rows.filter { $0.importedAt == nil && $0.activity?.input != nil }.map(\.scope))
        let caption = scopes.count == 1 ? scopes.first ?? "" : ""
        let expiry = rows.compactMap(\.expiry).min()
        let request = Read(target: scope.target, revision: snapshot.usageRevision, reload: reload)
        let device = Read(target: scope.target, revision: nil, reload: reload, receipts: history?.pending ?? [:])
        Group {
            if context.collapsed {
                folded(rows)
            } else {
                AstraScrollView {
                    VStack(alignment: .leading, spacing: dense ? (context.size.width < 215 ? 2 : 4) : context.size.width >= 320 ? 12 : 4) {
                        controls(caption)
                        if failed || scanFailed {
                            Button { reload += 1 } label: {
                                AstraLabel("Incomplete history · Retry", icon: "refresh")
                            }
                            .buttonStyle(.plain).foregroundStyle(AstraStyle.muted)
                        }
                        ForEach(rows) { row in
                            if row.id != providers.first {
                                Rectangle().fill(AstraStyle.line).frame(height: 1).accessibilityHidden(true)
                            }
                            UsageWidgetProvider(row: row, width: context.size.width, expanded: context.expanded,
                                                dense: dense, showScope: caption.isEmpty || row.importedAt != nil,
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
        let totals = rows.compactMap { $0.activity?.amounts.tokens }
        let mixed = Set(rows.map(\.scope)).count > 1
        let prefix = mixed ? "Mixed" : rows.first?.scope ?? ""
        let title = totals.isEmpty ? "\(rows.count) provider\(rows.count == 1 ? "" : "s")" :
            "\(period.short) · \(UsageChart.compact(totals.reduce(0, +))) · \(prefix)"
        return ViewThatFits(in: .horizontal) {
            Text(verbatim: title).fixedSize()
            if !totals.isEmpty {
                Text(UsageChart.compact(totals.reduce(0, +))).lineLimit(1).minimumScaleFactor(0.75)
            } else {
                Text(rows.count.formatted())
            }
        }
            .accessibilityLabel(rows.map { $0.id.displayName + ", " + $0.summary }.joined(separator: ". "))
            .help(rows.map { $0.id.displayName + " · " + $0.summary }.joined(separator: "\n"))
    }

    private func controls(_ caption: String) -> some View {
        let wide = context.size.width >= (caption.isEmpty ? 215 : 330)
        let layout = context.size.width < 164 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            if !caption.isEmpty {
                Text(verbatim: caption)
                    .font(.astra(size: wide ? 12 : 11, weight: .medium))
                    .foregroundStyle(AstraStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: context.size.width < 164 ? .infinity : max(76, context.size.width - 140), alignment: .leading)
                    .layoutPriority(wide ? 0 : 1)
            }
            HStack(spacing: 2) {
                ForEach(UsageWidgetPeriod.allCases) { option in
                    Button { period = option } label: {
                        Text(wide ? option.title : option.short)
                            .font(.astra(size: wide ? 12 : 11, weight: .medium))
                            .foregroundStyle(period == option ? AstraStyle.text : AstraStyle.muted)
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .astraSelection(period == option)
                    .accessibilityAddTraits(period == option ? .isSelected : [])
                    .accessibilityLabel(option.label)
                    .accessibilityIdentifier("widget-usage-period-\(option.id)")
                    .help(option.label)
                }
            }
            .padding(2)
            .background(AstraStyle.line, in: RoundedRectangle(cornerRadius: 8))
            .frame(minWidth: wide ? 174 : min(84, max(0, context.size.width - 20)), maxWidth: wide ? 260 : 132)
            if context.size.width >= (caption.isEmpty ? 145 : 215) {
                AstraInfoButton("About usage") {
                    Text("Device usage covers recorded chats and local CLI activity on this Mac. It may include other accounts and omit activity from other devices.")
                    Text("Input includes cache reads and writes. Estimates use standard API prices for the observed models. Plan fees and discounts are excluded.")
                    Text("Account totals and limits come from the provider. Limits follow their own reset windows.")
                }
            }
        }
    }
}
