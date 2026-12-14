import Combine
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class UsageFilters {
    var period = 30 { didSet { day = nil } }
    var day: Int?
}

struct UsageSettings: View {
    let workspace: Workspace
    var readCodex: (@MainActor (URL) async throws -> CodexUsageSnapshot?)?
    @State var filters = UsageFilters()

    var body: some View {
        let home = workspace.demo ? nil : workspace.home
        UsagePanel(home: home, environment: workspace.settingsEnvironment, cache: workspace.usageCache,
                   chat: workspace.chat, readCodex: readCodex ?? workspace.chat.currentCodexUsage,
                   filters: filters).id(home)
    }
}

private struct UsagePanel: View {
    let home: URL?
    let environment: [String: String]
    let cache: UsageCache
    let chat: ChatController
    let readCodex: @MainActor (URL) async throws -> CodexUsageSnapshot?
    @State private var codexRequest = 0
    @State private var fetchingLimits = false
    @State private var live: CodexUsageSnapshot?
    @State private var checkedAt: Date?
    @State private var liveUnavailable = false
    @Bindable var filters: UsageFilters
    @State private var report: UsageReport?
    @State private var error: String?
    @State private var refreshing = true
    @State private var refreshID = 0
    @State private var providerID: String?
    private var period: Int { filters.period }
    @State private var cursorCSV: URL?
    @State private var importError: String?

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
                if home != nil {
                    Button {
                        cache.clear()
                        refreshID += 1
                        if includesCodex { codexRequest += 1 }
                    } label: { AstraIcon("rotate-cw") }
                    .accessibilityLabel("Refresh usage")
                    .help(includesCodex ? "Refresh local usage and request limits from the connected Codex session" : "Refresh local usage")
                    .disabled(refreshing || fetchingLimits || cursorCSV != nil)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if home == nil {
                        AstraLabel("Connect a workspace to view usage.", icon: "network")
                    } else if refreshing {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Reading local usage…")
                        }.foregroundStyle(AstraStyle.muted)
                    }
                    if let error {
                        AstraLabel(error, icon: "circle-alert").textSelection(.enabled)
                    }
                    if includesCodex {
                        if fetchingLimits {
                            Text("Checking Codex limits…").foregroundStyle(AstraStyle.muted)
                        } else if liveUnavailable {
                            AstraLabel("Live Codex limits unavailable. Only local records are shown.", icon: "circle-info")
                                .foregroundStyle(AstraStyle.muted).font(.system(size: 13))
                        }
                        if let live {
                            limitCard("Codex", plan: live.plan, windows: live.limits, checked: checkedAt, spend: live.spend)
                        }
                    }
                    if let report {
                        let series = report.series(providerID: providerID, period: period, cursor: cache.imported?.providers.first)
                        limits(series.sources)
                        activity(series, ready: report.days >= period)
                        sources(series.sources, generatedAt: report.generatedAt)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .task(id: [refreshID, max(period, 30)]) {
            guard let home else { return }
            refreshing = true
            error = nil
            do {
                let result = try await cache.load(home: home, period: period, environment: environment)
                guard !Task.isCancelled else { return }
                report = result
                if !result.providers.contains(where: { $0.id == providerID }) { providerID = nil }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            refreshing = false
        }
        // Only the explicit Refresh action may contact a provider. Keep the
        // reply scoped to the account and connection that supplied it.
        .task(id: codexRequest) {
            guard codexRequest > 0, let home else { return }
            let session = chat.codexUsageSession
            live = nil
            liveUnavailable = false
            fetchingLimits = true
            let result = try? await readCodex(home)
            guard !Task.isCancelled, chat.codexUsageSession == session else { return }
            checkedAt = Date()
            live = result
            liveUnavailable = result == nil
            fetchingLimits = false
            codexRequest = 0
        }
        .onReceive(chat.$codexUsageSession.dropFirst()) { _ in
            codexRequest = 0
            live = nil
            liveUnavailable = false
            fetchingLimits = false
        }
        .task(id: cursorCSV) {
            guard let home, let cursorCSV else { return }
            defer { self.cursorCSV = nil }
            do {
                try await cache.importCursor(cursorCSV, home: home, environment: environment)
            } catch {
                guard !Task.isCancelled else { return }
                importError = "Couldn’t import Cursor usage. Choose a dashboard CSV with activity in the last 90 days."
            }
        }
    }

    private var includesCodex: Bool { providerID == nil || providerID == "codex" }

    @ViewBuilder private func limits(_ providers: [UsageReport.Provider]) -> some View {
        let local = providers.filter { !$0.limits.isEmpty && ($0.id != "codex" || live == nil) }
        if local.isEmpty && !(includesCodex && (live != nil || fetchingLimits || liveUnavailable)) {
            AstraLabel("No subscription limits reported for this selection.", icon: "circle-info")
                .foregroundStyle(AstraStyle.muted).font(.system(size: 13))
        }
        ForEach(local) { provider in
            limitCard(provider.name, plan: provider.plan, windows: provider.limits)
        }
    }

    private func limitCard(_ name: String, plan: String?, windows: [UsageReport.Limit], checked: Date? = nil,
                           spend: CodexUsageSnapshot.Spend? = nil) -> some View {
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
                let source = checked == nil ? "Local snapshot" : "Live check"
                let timestamp = checked ?? (times.count == 1 ? times.first : nil)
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
                if let spend { spending(spend, now: context.date) }
            }
        }
        .padding(16).astraCard()
    }

    private func spending(_ spend: CodexUsageSnapshot.Spend, now: Date) -> some View {
        let expired = spend.resetsAt.map { $0 <= now } ?? false
        let value = spend.display(spend.used)
        let cap = spend.limit.map { " of " + spend.display($0) } ?? " · Unlimited"
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(spend.unit == .usd ? "Individual spend" : "Individual credits")
                    .fontWeight(.medium)
                Spacer()
                Text(value + cap).fontWeight(.semibold).monospacedDigit()
            }
            if !expired, let limit = spend.limit, limit > 0 {
                meter(NSDecimalNumber(decimal: spend.used / limit).doubleValue)
            }
            if let reset = spend.resetsAt {
                Text("\(expired ? "Reset" : "Resets") \(reset.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(AstraStyle.muted)
            }
        }
        .font(.system(size: 13))
        .accessibilityElement(children: .combine)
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
                Text((limit.bucket.map { $0 + " · " } ?? "") + limit.window + " window").fontWeight(.medium)
                Spacer()
                Text(expired ? "\(percent)% before reset" : "\(percent)% used")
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
                    AstraLabel("Partial history · Totals include only available records.", icon: "circle-alert")
                        .foregroundStyle(AstraStyle.muted).font(.system(size: 13))
                }
                UsageChart(series: series, pinned: $filters.day).id(period)
                VStack(alignment: .leading, spacing: 4) {
                    if series.totals.unpriced > 0 || (series.totals.estimated != nil && series.totals.reported != nil) {
                        Text("\(period) days  ·  " + series.totals.costDetails)
                    }
                    Text("Local history can include other workspaces. USD estimates use API rates. Check your provider for actual charges.")
                }
                .foregroundStyle(AstraStyle.muted).font(.system(size: 13))
            } else {
                Text("No activity recorded in the last \(period) days.")
                    .foregroundStyle(AstraStyle.muted)
                    .frame(maxWidth: .infinity, minHeight: 96).astraCard()
            }
        }
    }

    private func sources(_ providers: [UsageReport.Provider], generatedAt: Date) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Sources").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("Updated \(generatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(AstraStyle.muted)
            }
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
                if provider.id == "cursor" { cursorImport }
            }
        }
        .font(.system(size: 13))
    }

    private var cursorImport: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let dashboard = URL(string: "https://cursor.com/dashboard/usage") {
                    Link(destination: dashboard) { AstraLabel("Cursor dashboard", icon: "arrow-up-right") }
                }
                Spacer()
                if cursorCSV != nil { ProgressView().controlSize(.small) }
                if cache.imported != nil {
                    Button("Clear import") { cache.clearImport(); importError = nil }
                }
                Button("Import usage CSV…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.commaSeparatedText]
                    panel.prompt = "Import"
                    panel.message = "Choose a Cursor dashboard export. Only daily totals stay in memory."
                    if panel.runModal() == .OK {
                        importError = nil
                        cursorCSV = panel.url
                    }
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

extension CodexUsageSnapshot.Spend {
    func display(_ amount: Decimal) -> String {
        let number = amount.formatted(.number)
        return unit == .credit ? number : "$" + number
    }
}
