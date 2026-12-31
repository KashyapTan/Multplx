import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class UsageFilters {
    static let periods = [7, 14, 30]
    var period = 30 { didSet { day = nil } }
    var day: Int?
    var chartExpanded = false
    var quotaExpanded: [ChatHarness: Bool] = [:]
}

struct UsageSettings: View {
    let workspace: Workspace
    @State var filters = UsageFilters()
    @Environment(\.settingsPageActive) private var active

    var body: some View {
        let host = workspace.host
        let home = workspace.demo ? nil : workspace.home
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            if let scope = UsageCache.Scope(displaying: host, home: home) {
                UsageHistory(host: host, scope: scope, cache: workspace.usageCache, filters: filters,
                             connections: workspace.providerConnections, active: active)
                    .id(scope.identity)
            } else {
                SettingsPage(.usage) {
                    VStack(alignment: .leading, spacing: 16) {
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
    }
}

private struct UsageHistory: View {
    let host: NativeHostStore
    let scope: UsageCache.Scope
    let cache: UsageCache
    @Bindable var filters: UsageFilters
    @ObservedObject var connections: ProviderConnections
    let active: Bool
    @State private var report: UsageReport?
    @State private var readFailed = false
    @State private var refreshing = true
    @State private var refreshID = 0
    @State private var cursorCSV: URL?
    @State private var importError: String?

    private struct Load: Equatable {
        let scope: UsageCache.Scope
        let request: Int
        let active: Bool
    }

    var body: some View {
        SettingsPage(.usage) {
            AstraScrollView {
                VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
                    activity
                    SettingsGroup("Account limits") {
                        ForEach(ChatHarness.allCases) { provider in
                            if provider != ChatHarness.allCases.first { Divider() }
                            UsageQuotaRow(provider: provider, connections: connections,
                                          expanded: Binding(get: { filters.quotaExpanded[provider] == true },
                                                            set: { filters.quotaExpanded[provider] = $0 }))
                        }
                    }
                    .settingsTarget("usage.limits")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        } actions: {
            AstraRefreshIndicator(refreshing: refreshing || cursorCSV != nil, label: "Reading local usage")
            if cache.imported(for: scope) != nil {
                AstraIconButton("Clear import", icon: "x") { cache.clearImport(); importError = nil }
                    .disabled(cursorCSV != nil)
                    .settingsTarget("usage.clearImport")
            }
            AstraIconButton("Import Cursor usage CSV…", icon: "import") { chooseCSV() }
                .accessibilityIdentifier("usage-cursor-import")
                .settingsTarget("usage.import")
                .disabled(refreshing || cursorCSV != nil)
            AstraIconButton("Refresh local usage", icon: "refresh") {
                cache.clear()
                refreshID += 1
            }
            .settingsTarget("usage.refresh")
            .disabled(refreshing || cursorCSV != nil)
        }
        .task(id: Load(scope: scope, request: refreshID, active: active)) {
            guard active else { return }
            refreshing = true
            do {
                guard await host.readySnapshot(for: scope.target) != nil else { throw NativeHostError.stale }
                let result = try await cache.load(host: host, scope: scope, period: filters.period)
                guard !Task.isCancelled else { return }
                report = result
                readFailed = false
            } catch {
                guard !Task.isCancelled else { return }
                readFailed = true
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

    private var activity: some View {
        let series = report?.series(providerID: nil, period: filters.period, cursor: cache.imported(for: scope)?.providers.first)
        return VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    total(series?.totals.tokens).fixedSize()
                    Spacer(minLength: 12)
                    periods.fixedSize()
                }
                VStack(alignment: .leading, spacing: 10) {
                    total(series?.totals.tokens)
                    periods
                }
            }
            if let series, series.totals.tokens != nil {
                if readFailed {
                    AstraLabel("Showing earlier activity. Refresh local usage to try again.", icon: "circle-alert")
                        .textSelection(.enabled)
                }
                UsageChart(series: series, pinned: $filters.day, expanded: $filters.chartExpanded)
            } else {
                historyStatus(series)
            }
            if let imported = cache.imported(for: scope) {
                Text("Using Cursor export from \(imported.generatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
            }
            if let importError { AstraLabel(importError, icon: "circle-alert") }
        }
        .padding(20).astraCard(radius: 11)
        .settingsTarget("usage.tokens")
    }

    private func historyStatus(_ series: UsageSeries?) -> some View {
        VStack(spacing: 8) {
            if readFailed {
                AstraLabel("Couldn’t read local activity. Refresh local usage to try again.", icon: "circle-alert")
                    .textSelection(.enabled)
            } else if let series, let message = series.emptyMessage {
                if let coverage = series.coverage {
                    Text(verbatim: message).textSelection(.enabled)
                    Text(verbatim: coverage).font(SettingsLayout.secondaryFont).textSelection(.enabled)
                } else {
                    Text(verbatim: message)
                    if series.totals.tools == nil {
                        Text("Earlier CLI activity may be missing.").font(SettingsLayout.secondaryFont)
                    }
                }
            } else {
                Text("Reading local usage…")
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(AstraStyle.muted)
        .frame(maxWidth: .infinity, minHeight: 200)
    }

    private var periods: some View {
        HStack(spacing: 2) {
            ForEach(UsageFilters.periods, id: \.self) { days in
                AstraSegment(title: "\(days) days", selected: days == filters.period) { filters.period = days }
                    .accessibilityIdentifier("usage-period-\(days)")
            }
        }
        .padding(2).background(AstraStyle.line, in: RoundedRectangle(cornerRadius: 8))
        .settingsTarget("usage.period")
    }

    private func total(_ tokens: Int?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Text("Total tokens").foregroundStyle(AstraStyle.muted)
                AstraInfoButton("About token totals") {
                    Text("Days follow UTC. Select a bar or the total for daily counts. Gaps mean no recorded tokens.")
                    Text("Totals include observed Multplx activity and private workspace history across accounts. Earlier CLI activity and some provider details may be missing.")
                    Text("Costs include only reported USD amounts. Account limits are checked separately and may include other apps.")
                    if let report {
                        Text("Activity updated \(report.generatedAt.formatted(date: .abbreviated, time: .standard))")
                    }
                    if let dashboard = URL(string: "https://cursor.com/dashboard/usage") {
                        Link("Cursor usage dashboard", destination: dashboard)
                    }
                    Text("Import a CSV to replace Cursor activity in this view. The import stays in memory for this UTC day.")
                }
            }
            Button { filters.chartExpanded.toggle() } label: {
                Text(tokens.map(UsageChart.compact) ?? "—")
                    .font(.astra(size: 28, weight: .semibold)).monospacedDigit()
            }
            .astraButtonStyle(.plain)
            .accessibilityLabel("Tokens")
            .accessibilityValue(tokens?.formatted() ?? "Unavailable")
            .help(tokens.map { "\($0.formatted()) tokens · Toggle daily breakdown" } ?? "No recorded tokens")
            .disabled(tokens == nil)
        }
    }

    private func chooseCSV() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.prompt = "Import"
        panel.message = "Choose a Cursor dashboard export. Only daily totals stay in memory for this UTC day."
        if panel.runModal() == .OK {
            importError = nil
            cursorCSV = panel.url
        }
    }
}
