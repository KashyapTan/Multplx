import SwiftUI

struct ArtifactsWidgetRow: Identifiable {
    let report: PortfolioArtifact
    let source: NativeTarget
    let recordID: String
    let assignment: String
    let project: String
    let workspace: NativeTarget

    var id: String { report.id }
    var period: String { report.isHistorical ? "Earlier assignment" : "Current assignment" }
    var origin: String { "\(project), \(assignment), revision \(source.revision)" }

    static func images(_ snapshot: PortfolioSnapshot) -> [PortfolioArtifact] {
        snapshot.artifacts.filter { $0.chatImage?.image.saved == true }
    }

    static func summary(count: Int, hasImages: Bool) -> String {
        if hasImages { return count == 1 ? "1 artifact" : "\(count) artifacts" }
        return count == 1 ? "1 report" : "\(count) reports"
    }

    static func rows(_ snapshot: PortfolioSnapshot) -> [Self] {
        guard let main = snapshot.primary?.nativeAgent else { return [] }
        let tasks = Dictionary(grouping: snapshot.tasks, by: \.id)
        return snapshot.artifacts.compactMap { report in
            guard let target = report.nativeTarget, let source = report.evidenceTarget,
                  let id = report.evidenceID, !id.isEmpty,
                  source.homeID == target.homeID, source.conversationID == target.conversationID,
                  source.taskID == target.taskID, !source.attemptID.isEmpty,
                  source.belongsToAssignment(target) != report.isHistorical else { return nil }
            let task = tasks[PortfolioTask.key(for: target)]?.first { $0.nativeTarget == target }
            guard task != nil || target == main.target else { return nil }
            // An earlier result need not share the current checkout.
            let project = report.isHistorical ? "History" : task.map {
                $0.project.displayName
            } ?? "Workspace"
            return Self(report: report, source: source, recordID: id,
                        assignment: task?.title ?? main.name, project: project, workspace: main.target)
        }
    }

    func available(in snapshot: PortfolioSnapshot?, stale: Bool) -> Bool {
        guard !stale, let snapshot, !snapshot.freshness.partial,
              let main = snapshot.primary?.nativeTarget, main.ownerID == workspace.ownerID,
              main.belongsToAssignment(workspace) else { return false }
        return snapshot.artifacts.contains(report)
    }
}

@MainActor struct ArtifactsWidget: View {
    let context: WidgetContext

    var body: some View {
        let rows = ArtifactsWidgetRow.rows(context.snapshot)
        let unavailable = context.snapshot.tasks.flatMap(\.unavailableEvidence)
        let images = ArtifactsWidgetRow.images(context.snapshot)
        let count = rows.count + images.count + unavailable.count
        let summary = ArtifactsWidgetRow.summary(count: count, hasImages: !images.isEmpty)
        if context.collapsed {
            WidgetRecordSummary(value: String(count), label: summary, stale: context.stale)
        } else {
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if context.stale {
                        Text(images.isEmpty ? "Last known reports" : "Last known artifacts").foregroundStyle(.secondary)
                    }
                    if count == 0 { Text("No reports yet").foregroundStyle(.secondary) }
                    ForEach(images) { file in
                        Button {
                            context.workspace.filePreviews.open(FilePreviewRequest(artifact: file))
                        } label: {
                            HStack(spacing: 4) {
                                AstraIcon("image", size: 15)
                                WidgetRecordRow(title: file.displayTitle, badge: nil, subtitle: "Saved image")
                            }.contentShape(Rectangle())
                        }
                        .astraSelection(false)
                        .help("Open saved image")
                        .accessibilityLabel(Text(verbatim: file.displayTitle))
                        .accessibilityHint("Open saved image")
                        .accessibilityIdentifier("saved-chat-image-\(file.chatImage?.id ?? "")")
                        .disabled(context.stale)
                    }
                    ForEach(rows) { row in
                        HStack(spacing: 4) {
                            Button {
                                context.workspace.filePreviews.open(FilePreviewRequest(artifact: row.report))
                            } label: {
                                HStack(spacing: 4) {
                                    WidgetSymbol(.verified, label: "Verified report")
                                    WidgetRecordRow(title: row.report.displayTitle,
                                        badge: row.report.isHistorical ? "Earlier" : nil,
                                        subtitle: row.report.displayTitle == row.assignment ? "" : row.assignment,
                                        extra: context.expanded ? "Revision \(row.source.revision)" : nil)
                                }.contentShape(Rectangle())
                            }
                            .astraSelection(false)
                            .help(Text(verbatim: "Read verified report\n\(row.period)\n\(row.origin)"))
                            .accessibilityLabel(Text(verbatim: row.report.displayTitle))
                            .accessibilityValue(Text(verbatim: "Verified report, \(row.period), \(row.origin), result \(row.recordID)"))
                            .accessibilityHint("Read recorded report")
                            AstraIconButton("Report details", icon: "circle-info", size: 14) {
                                context.showInspector { close in
                                    ArtifactsWidgetDetail(row: row, store: context.workspace.store, close: close)
                                        .id(row.report)
                                }
                            }
                            .accessibilityValue(Text(verbatim: row.report.displayTitle))
                        }
                        .disabled(context.stale)
                    }
                    ForEach(unavailable) { report in
                        HStack(spacing: 5) {
                            WidgetSymbol(.warning, label: "Verification unavailable")
                            Text(verbatim: report.displayTitle).foregroundStyle(.secondary).lineLimit(1)
                            Spacer(minLength: 0)
                            Text("Unverified").font(.astra(.caption, weight: .medium))
                        }
                        .frame(minHeight: 22)
                        .accessibilityElement(children: .combine)
                        .help(Text(verbatim: "Verification unavailable for " + report.displayTitle))
                    }
                }
            }.widgetCount(context.stale || count < 2 ? 0 : count, label: images.isEmpty ? "All reports" : "All artifacts")
        }
    }
}

@MainActor private struct ArtifactsWidgetDetail: View {
    let row: ArtifactsWidgetRow
    let store: PortfolioStore
    let close: () -> Void
    @State private var text: String?
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        let available = row.available(in: store.snapshot, stale: !store.hasLiveProjection)
        let copy = row.report.copyPath.map { WorkspacePathButton(path: $0, actionLabel: "Copy artifact path") }
        WidgetRecordInspector(title: "Verified report", close: close, pathButton: available ? copy : nil) {
            if available {
                Text(verbatim: row.report.displayTitle).font(.astra(.headline))
                Text(verbatim: row.origin)
                Text(verbatim: row.period)
                AstraDisclosure("Evidence details") {
                    Text(verbatim: "Result \(row.recordID)").textSelection(.enabled)
                    Text(verbatim: "Task \(row.source.taskID), attempt \(row.source.attemptID), generation \(row.source.generation)")
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text("This record alone does not confirm delivery.").foregroundStyle(.secondary)
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    if let text {
                        // Never interpret report contents as Markdown, file paths or URLs.
                        Text(verbatim: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    } else if failed {
                        Text("Couldn’t read this report.")
                        Button("Retry") { retry += 1 }.buttonStyle(AstraButtonStyle())
                            .help("Try reading this verified report again.")
                            .accessibilityLabel("Retry reading report")
                    } else {
                        Text("Reading report…").foregroundStyle(.secondary)
                    }
                }.task(id: retry) {
                    guard text == nil else { return }
                    failed = false
                    do {
                        let value = try await store.readArtifact(row.report)
                        guard !Task.isCancelled, row.available(in: store.snapshot, stale: !store.hasLiveProjection) else { return }
                        text = value
                    } catch {
                        if !Task.isCancelled { failed = true }
                    }
                }
            } else {
                Text("This result changed or is unavailable. Reopen it from Artifacts.")
            }
        }
    }
}
