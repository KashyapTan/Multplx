import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class UsageFilters {
    var period = 30 { didSet { day = nil } }
    var day: Int?
    var chartExpanded = false
    var sourcesExpanded = false
    var quotaExpanded = false
}

struct UsageSettings: View {
    let workspace: Workspace
    @State var filters = UsageFilters()

    var body: some View {
        let host = workspace.host
        let home = workspace.demo ? nil : workspace.home
        if let scope = UsageCache.Scope(displaying: host, home: home) {
            UsageHistory(host: host, scope: scope, cache: workspace.usageCache, filters: filters,
                         connections: workspace.providerConnections).id(scope)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Text("Usage").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if home?.path == host.home.path {
                    AstraLabel(host.problem?.message ?? "Usage requires an active workspace connection.", icon: "network")
                    Button { Task { await host.refresh() } } label: { AstraLabel("Refresh usage", icon: "refresh") }
                } else {
                    AstraLabel("Connect a workspace to view usage.", icon: "network")
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct UsageHistory: View {
    let host: NativeHostStore
    let scope: UsageCache.Scope
    let cache: UsageCache
    @Bindable var filters: UsageFilters
    @ObservedObject var connections: ProviderConnections
    @State private var report: UsageReport?
    @State private var error: String?
    @State private var refreshing = true
    @State private var refreshID = 0
    @State private var providerID: String?
    private var period: Int { filters.period }
    @State private var cursorCSV: URL?
    @State private var importError: String?

    private var includesCodex: Bool { providerID == nil || providerID == "codex" }
    private var codex: NativeProviderInfo? { host.snapshot?.providers.first { $0.id == "codex" } }
    private var verified: Bool { connections.status(.codex) == .connected }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                Text("Usage").font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if let report {
                    Picker("Provider", selection: $providerID) {
                        Text("All providers").tag(String?.none)
                        ForEach(report.providers) { provider in
                            Text(provider.name).tag(Optional(provider.id))
                        }
                    }
                    .labelsHidden().fixedSize().accessibilityIdentifier("usage-provider")
                }
                AstraIconButton("Refresh usage", icon: "refresh") {
                    cache.clear()
                    refreshID += 1
                    if includesCodex && verified && connections.canRefreshUsage(.codex) {
                        Task {
                            guard scope == UsageCache.Scope(host: host, home: scope.home) else { return }
                            await connections.refreshUsage(.codex)
                        }
                    }
                }
                .help(includesCodex && verified && connections.canRefreshUsage(.codex)
                    ? "Refresh local history and check limits for the connected Codex account" : "Refresh local history")
                .disabled(refreshing || cursorCSV != nil || connections.refreshingUsage != nil)
            }
            AstraScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if refreshing {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Reading local usage…")
                        }.foregroundStyle(AstraStyle.muted)
                    }
                    if let error {
                        AstraLabel(error, icon: "circle-alert").textSelection(.enabled)
                    }
                    if includesCodex {
                        if verified {
                            UsageQuotaCard(info: codex, checking: connections.refreshingUsage == .codex,
                                           failure: connections.usageMessage(.codex), expanded: $filters.quotaExpanded)
                        } else if refreshID > 0 && !refreshing && error == nil {
                            AstraLabel("Live Codex limits unavailable · Local history only", icon: "circle-info")
                                .foregroundStyle(AstraStyle.muted).font(.system(size: 13))
                        }
                    }
                    if let report {
                        let series = report.series(providerID: providerID, period: period, cursor: cache.imported?.providers.first)
                        activity(series, ready: report.days >= period)
                        if providerID == "cursor" || cache.imported != nil { cursorImport }
                        DisclosureGroup(isExpanded: $filters.sourcesExpanded) {
                            VStack(alignment: .leading, spacing: 14) {
                                Text("Local history can include activity from other workspaces.")
                                if report.days >= period && !series.totals.costDetails.isEmpty {
                                    Text("\(period) days  ·  " + series.totals.costDetails)
                                }
                                limits(series.sources)
                                sources(series.sources)
                            }.padding(.top, 10)
                        } label: {
                            HStack {
                                AstraLabel("Sources and recorded limits", icon: "files").fontWeight(.medium)
                                Spacer()
                                Text("Updated \(report.generatedAt.formatted(date: .abbreviated, time: .shortened))")
                                    .foregroundStyle(AstraStyle.muted)
                            }
                        }
                        .accessibilityIdentifier("usage-sources")
                        .padding(12).astraCard()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .task(id: [refreshID, max(period, 30)]) {
            if host.hasLiveSnapshot && !host.isReady { await host.refresh() }
            guard !Task.isCancelled else { return }
            refreshing = true
            error = nil
            do {
                let result = try await cache.load(host: host, scope: scope, period: period)
                guard !Task.isCancelled else { return }
                report = result
                if !result.providers.contains(where: { $0.id == providerID }) { providerID = nil }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            refreshing = false
        }
        .task(id: cursorCSV) {
            guard let cursorCSV else { return }
            defer { self.cursorCSV = nil }
            do {
                try await cache.importCursor(cursorCSV, host: host, scope: scope)
            } catch {
                guard !Task.isCancelled else { return }
                importError = "Couldn’t import Cursor usage. Choose a dashboard CSV with activity in the last 90 days."
            }
        }
    }

    @ViewBuilder private func limits(_ providers: [UsageReport.Provider]) -> some View {
        let local = providers.filter { !$0.limits.isEmpty && !($0.id == "codex" && verified && codex?.usage != nil) }
        if local.isEmpty && !(includesCodex && verified) {
            AstraLabel("No subscription limits reported for this selection.", icon: "circle-info")
                .foregroundStyle(AstraStyle.muted).font(.system(size: 13))
        }
        ForEach(local) { provider in
            limitCard(provider.name, plan: provider.plan, windows: provider.limits)
        }
    }

    private func limitCard(_ name: String, plan: String?, windows: [UsageReport.Limit]) -> some View {
        let times = Set(windows.map(\.observedAt))
        let columns = Array(repeating: GridItem(.flexible(), spacing: 28), count: windows.count > 1 ? 2 : 1)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                AstraLabel("\(name) limits", icon: "activity")
                    .font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if let plan, !plan.isEmpty {
                    Text(verbatim: plan.capitalized)
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(AstraStyle.selection, in: Capsule())
                }
                Spacer()
                let source = "Local snapshot"
                let timestamp = times.count == 1 ? times.first : nil
                let date = timestamp?.formatted(date: .abbreviated, time: .shortened)
                Text(source + (date.map { " · " + $0 } ?? ""))
                    .foregroundStyle(AstraStyle.muted).font(.system(size: 13))
            }
            TimelineView(.everyMinute) { context in
                if !windows.isEmpty {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                        ForEach(windows.indices, id: \.self) { index in
                            limit(windows[index], now: context.date, showObservation: times.count > 1)
                        }
                    }
                }
            }
        }
        .padding(16).astraCard()
    }

    private func meter(_ fraction: Double) -> some View {
        Capsule().fill(AstraStyle.selection)
            .overlay(alignment: .leading) {
                GeometryReader { size in
                    Capsule().fill(AstraStyle.text)
                        .frame(width: size.size.width * min(1, max(0, fraction)))
                }
            }
            .frame(height: 6).accessibilityHidden(true)
    }

    private func limit(_ limit: UsageReport.Limit, now: Date, showObservation: Bool) -> some View {
        let expired = limit.resetsAt.map { $0 <= now } ?? false
        let percent = limit.usedPercent.formatted(.number.precision(.fractionLength(0...1)))
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(limit.window + " window").fontWeight(.medium)
                Spacer()
                Text(expired ? "\(percent)% used before reset" : "\(percent)% used")
                    .monospacedDigit().fontWeight(.semibold)
            }
            if !expired { meter(limit.usedPercent / 100) }
            if let reset = limit.resetsAt {
                Text("\(expired ? "Reset" : "Resets") \(reset.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(AstraStyle.muted)
            }
            if showObservation {
                Text("Reported \(limit.observedAt.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(AstraStyle.muted)
            }
        }
        .font(.system(size: 13))
        .accessibilityElement(children: .combine)
    }

    private func activity(_ series: UsageSeries, ready: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Daily activity").font(.system(size: 16, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("UTC").font(.system(size: 12)).foregroundStyle(AstraStyle.muted)
                Spacer()
                HStack(spacing: 2) {
                    ForEach([7, 30, 90], id: \.self) { days in
                        AstraSegment(title: "\(days) days", selected: days == period) { filters.period = days }
                            .accessibilityIdentifier("usage-period-\(days)")
                    }
                }
            }
            if !ready {
                if error != nil { Text("Select a shorter period or refresh to try again.") }
            } else if series.totals.tokens != nil || series.totals.tools != nil || series.totals.cost != nil {
                if series.sources.contains(where: { $0.status == "partial" }) {
                    AstraLabel("Partial history · Some records are missing.", icon: "circle-alert")
                        .foregroundStyle(AstraStyle.muted).font(.system(size: 13))
                }
                UsageChart(series: series, pinned: $filters.day, expanded: $filters.chartExpanded).id(period)
            } else {
                Text("No activity recorded in the last \(period) days.")
                    .foregroundStyle(AstraStyle.muted)
                    .frame(maxWidth: .infinity, minHeight: 96).astraCard()
            }
        }
    }

    private func sources(_ providers: [UsageReport.Provider]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(providers) { provider in
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(provider.source).fontWeight(.medium)
                        if !provider.note.isEmpty {
                            Text(provider.note).foregroundStyle(AstraStyle.muted)
                        }
                    }
                    Spacer()
                    Text(provider.status.capitalized).fontWeight(.medium)
                }.accessibilityElement(children: .combine)
                if provider.id == "cursor" && providerID == nil && cache.imported == nil { cursorImport }
            }
        }
        .font(.system(size: 13))
    }

    private var cursorImport: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let dashboard = URL(string: "https://cursor.com/dashboard/usage") {
                    Link(destination: dashboard) { AstraLabel("Cursor dashboard", icon: "open-external") }
                }
                Spacer()
                if cursorCSV != nil { ProgressView().controlSize(.small) }
                if cache.imported != nil {
                    AstraIconButton("Clear import", icon: "x") { cache.clearImport(); importError = nil }
                }
                Button {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.commaSeparatedText]
                    panel.prompt = "Import"
                    panel.message = "Choose a Cursor dashboard export. Only daily totals stay in memory."
                    if panel.runModal() == .OK {
                        importError = nil
                        cursorCSV = panel.url
                    }
                } label: {
                    AstraLabel("Import usage CSV…", icon: "import")
                }
                .accessibilityIdentifier("usage-cursor-import")
            }
            .disabled(refreshing || cursorCSV != nil)
            if let imported = cache.imported {
                Text("Imported \(imported.generatedAt.formatted(date: .abbreviated, time: .shortened)). Totals stay in memory for this UTC day.")
                    .foregroundStyle(AstraStyle.muted)
            }
            if let importError { AstraLabel(importError, icon: "circle-alert") }
        }
    }
}
