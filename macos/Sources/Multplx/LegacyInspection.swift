import SwiftUI

struct LegacyInspection: View {
    let preview: LegacyPreview
    var pasteboard: NSPasteboard = .general

    var body: some View {
        HStack(spacing: 6) {
            AstraLabel(WorkspaceLocation.pathLabel(preview.path), icon: "folder")
                .lineLimit(1).truncationMode(.middle)
            WorkspacePathButton(path: preview.path, actionLabel: "Copy inspected workspace path",
                                pasteboard: pasteboard, showsReviewButton: true)
        }
        Text("\(preview.homes) homes · \(preview.projects) projects · \(preview.tasks) tasks · \(preview.files) records")
        if !preview.eligible {
            AstraLabel("Archiving is blocked. Keep the original unchanged and inspect an isolated migration backup.",
                       icon: "triangle-alert")
        }
        if !preview.blockers.isEmpty || !preview.records.isEmpty {
            AstraDisclosure("Review recovery") {
                VStack(alignment: .leading, spacing: 8) {
                    if (preview.blockers.prefix(6) + preview.records.prefix(20)).contains(where: { $0.contains("/") }) {
                        Text("Copied entries include the locations in the report. Export the report to review them together.")
                            .foregroundStyle(AstraStyle.muted).font(.astra(.callout))
                    }
                    entries(preview.blockers.prefix(6), issue: true)
                    entries(preview.records.prefix(20), issue: false)
                    if preview.records.count > 20 || preview.blockers.count > 6 {
                        Text("Export the report to see the remaining details.")
                    }
                }
            }
        }
    }

    private func entries(_ rows: ArraySlice<String>, issue: Bool) -> some View {
        ForEach(Array(AstraStringItem.rows(Array(rows)).enumerated()), id: \.element) { index, item in
            let entry = item.text
            if entry.contains("/") {
                LegacyReportEntry(entry: entry, number: index + 1, issue: issue, pasteboard: pasteboard)
            } else if issue {
                AstraLabel(entry, icon: "triangle-alert")
            } else {
                Text(verbatim: entry).textSelection(.enabled)
            }
        }
    }
}

/// The inspector may shorten an entry or include several paths. Preserve the
/// report verbatim without treating any substring as a verified location.
private struct LegacyReportEntry: View {
    let entry: String
    let number: Int
    let issue: Bool
    let pasteboard: NSPasteboard
    @State private var copied = false

    private var summary: String {
        if issue {
            if entry.hasPrefix("Checkout or disk changed") {
                return "Checkout or disk changed. Locate the original before registering another copy."
            }
            if entry.hasSuffix("Nothing will be replayed.") {
                return "Check pending decisions, owners and submissions. Nothing will be replayed."
            }
            return "Couldn’t verify this record. Check the original and review the report."
        }
        if entry.hasPrefix("Earlier backup folder") { return "Earlier backup folder" }
        if entry.hasPrefix("Prior migration") { return "Prior migration" }
        if entry.contains(" · Git ") { return "Checkout and Git folder" }
        if entry.contains(" · device ") { return "Workspace folder" }
        return "Historical record"
    }

    var body: some View {
        let title = (issue ? "Issue " : "Record ") + String(number)
        HStack(spacing: 6) {
            AstraLabel(title, icon: issue ? "triangle-alert" : "file-text")
            AstraIconButton(copied ? "Entry copied" : "Copy reported \(title.lowercased())",
                            icon: copied ? "check" : "copy", size: 14) {
                pasteboard.clearContents()
                copied = pasteboard.setString(entry, forType: .string)
            }
            .accessibilityIdentifier("copy-report-entry")
            .accessibilityHint("Copies the report entry, including any paths")
            .task(id: copied) {
                guard copied else { return }
                do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
                copied = false
            }
            Text(verbatim: summary).foregroundStyle(AstraStyle.muted)
        }
    }
}
