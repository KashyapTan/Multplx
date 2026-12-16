import SwiftUI

@MainActor struct GitChangesInspector: View {
    let host: NativeHostStore
    let initial: GitObservation
    let onClose: () -> Void
    @State private var comparison: GitComparison?
    @State private var value: GitObservation?
    @State private var file: String?
    @State private var reload = UUID()
    @State private var issue: String?
    @State private var busy = false

    private var scope: GitWidgetScope { initial.scope }
    private var mode: GitComparison { comparison ?? scope.initial }
    private var result: GitObservation? {
        let result = value ?? initial
        return mode == result.data.comparison ? result : nil
    }
    private struct Request: Equatable {
        let mode: GitComparison
        let file: String?
        let reload: UUID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Changes").font(.title3.weight(.semibold))
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button { file = nil; reload = UUID() } label: {
                    WidgetSymbol(.retry, label: "Reload the changed files")
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                    .buttonStyle(.plain).disabled(busy || !scope.current(host))
                    .help("Reload the changed files")
                    .accessibilityLabel("Refresh changed files")
                    .accessibilityValue(mode.title)
                Button(action: onClose) {
                    WidgetSymbol(.close, label: "Close Changes")
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                    .buttonStyle(.plain).help("Close Changes").accessibilityLabel("Close Changes")
            }
            if !scope.current(host) {
                Text("This assignment or project changed, or the workspace is unavailable. Reopen Changes to continue.")
            } else {
                content.task(id: Request(mode: mode, file: file, reload: reload)) { await load(mode, file) }
            }
            Spacer(minLength: 0)
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var content: some View {
        AstraScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let project = host.snapshot?.projects.first(where: { $0.id == scope.projectID }) {
                    Text(project.name).font(.headline)
                }
                if scope.managed {
                    DisclosureGroup(scope.target.taskID) {
                        LabeledContent("Revision", value: String(scope.target.revision))
                        LabeledContent("Attempt", value: scope.target.attemptID)
                        LabeledContent("Generation", value: String(scope.target.generation))
                    }
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .help("Show assignment details")
                    Picker("Compare", selection: Binding(get: { mode }, set: {
                        comparison = $0
                        file = nil
                    })) {
                        ForEach([GitComparison.combined, .commits, .working], id: \.self) {
                            Text($0.title).tag($0)
                        }
                    }.disabled(busy)
                } else {
                    Text(mode.title).font(.callout)
                }
                if let issue {
                    Text("Refresh needed. \(issue)").foregroundStyle(.orange).textSelection(.enabled)
                }
                if let result {
                    overview(result)
                    Divider()
                    if let file {
                        Button("All files") { self.file = nil }.buttonStyle(.link)
                            .help("Return to the changed files")
                            .accessibilityLabel("Show all changed files")
                        if let row = result.data.files.first(where: { $0.id == file }) {
                            fileLabel(row)
                            if issue == nil, !busy, let patch = result.data.patch {
                                GitPatchPreview(text: patch, truncated: result.data.truncated)
                            }
                        }
                    } else {
                        list(result.data)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func overview(_ result: GitObservation) -> some View {
        let data = result.data
        Text(verbatim: data.branchLabel).font(.callout.weight(.medium)).textSelection(.enabled)
        GitRevisions(data: data, full: true)
        LabeledContent("Working tree", value: data.status).font(.callout)
        if file == nil && data.tracked > 0 {
            HStack {
                Text("\(data.fileCount) changed").font(.headline)
                GitDelta(plus: data.additions, minus: data.deletions)
            }
            if data.binary > 0 { Text("Line totals exclude binary files.").font(.caption) }
        }
        Text("Checked \(result.observed.formatted()). Submodules excluded.")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private func list(_ data: GitChanges) -> some View {
        if data.files.count < data.tracked {
            Text("Showing the first \(data.files.count) files. Totals include all tracked changes.")
                .foregroundStyle(.orange)
        }
        if data.tracked == 0 { Text("No tracked changes for this comparison.").foregroundStyle(.secondary) }
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(data.files) { row in
                if row.additions == nil {
                    fileLabel(row)
                } else {
                    Button { file = row.id } label: {
                        HStack {
                            fileLabel(row)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(8).background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(.plain).disabled(busy || issue != nil)
                    .help("View changes to \(displayPath(row.path))")
                    .accessibilityLabel("View changes to \(displayPath(row.path))")
                    .accessibilityValue(fileDescription(row))
                }
            }
        }
        if data.untracked > 0 {
            Divider()
            Text("Untracked files").font(.headline)
            if data.names.count < data.untracked {
                Text("Showing the first \(data.names.count) names.").foregroundStyle(.orange)
            }
            ForEach(data.names.indices, id: \.self) { index in
                Text(verbatim: displayPath(data.names[index])).font(.callout.monospaced()).textSelection(.enabled)
            }
        }
    }

    private func displayPath(_ path: String) -> String {
        path.rangeOfCharacter(from: .controlCharacters) == nil
            && path == path.trimmingCharacters(in: .whitespaces) ? path : path.debugDescription
    }

    private func fileDescription(_ row: GitChanges.File) -> String {
        let origin = row.previous.map { "Renamed from " + displayPath($0) + ", " } ?? ""
        guard let plus = row.additions, let minus = row.deletions else { return origin + "Line counts unavailable" }
        return origin + "\(plus) additions, \(minus) deletions"
    }

    private func fileLabel(_ row: GitChanges.File) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let previous = row.previous {
                Text(verbatim: "From " + displayPath(previous)).font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim: displayPath(row.path)).font(.callout.monospaced())
            if let plus = row.additions, let minus = row.deletions {
                GitDelta(plus: plus, minus: minus).font(.caption.weight(.semibold))
            } else { Text("Binary").font(.caption).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load(_ comparison: GitComparison, _ selected: String?) async {
        guard !Task.isCancelled else { return }
        busy = true
        issue = nil
        defer { if !Task.isCancelled { busy = false } }
        do {
            value = try await scope.read(host, comparison: comparison, file: selected)
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }
}

/// Bound both the number of views and the cost of laying out a single
/// generated line. Only the host's complete numstat supplies totals.
struct GitPatchPreview: View {
    let text: String
    let truncated: Bool

    static func rows(_ text: String) -> (lines: [String], clipped: Bool) {
        var clipped = false
        let source = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let lines = source.prefix(1_200).map { line in
            if line.utf8.count > 2_048 {
                clipped = true
                return String(decoding: line.utf8.prefix(2_048), as: UTF8.self) + "…"
            }
            return String(line)
        }
        return (lines, clipped || source.count > lines.count)
    }

    var body: some View {
        let rows = Self.rows(text)
        if truncated || rows.clipped {
            Text("Partial preview. Inspect the checkout for the full patch.").foregroundStyle(.orange)
        }
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows.lines.indices, id: \.self) { i in
                let line = rows.lines[i]
                Text(verbatim: line.isEmpty ? " " : line)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(tint(line).opacity(0.13))
            }
        }
    }

    private func tint(_ line: String) -> Color {
        if line.hasPrefix("@@") { return .blue }
        if line.hasPrefix("+") { return .green }
        if line.hasPrefix("-") { return .red }
        return .clear
    }
}
