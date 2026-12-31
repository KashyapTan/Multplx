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
                Text("Changes").font(.astra(.title3, weight: .semibold))
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                AstraIconButton("Refresh changed files", icon: "refresh") {
                    file = nil
                    reload = UUID()
                }
                .disabled(busy || !scope.current(host))
                .accessibilityValue(mode.title)
                AstraIconButton("Close Changes", icon: "x", action: onClose)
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
                    Text(verbatim: project.displayName).font(.astra(.headline))
                }
                if scope.managed {
                    AstraDisclosure(scope.target.taskID) {
                        LabeledContent("Revision", value: String(scope.target.revision))
                        LabeledContent("Attempt", value: scope.target.attemptID)
                        LabeledContent("Generation", value: String(scope.target.generation))
                    }
                    .font(.astra(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
                    .help("Show assignment details")
                    let comparisons = [GitComparison.combined, .commits, .working]
                    AstraPicker("Compare", selection: Binding(get: { mode }, set: {
                        comparison = $0
                        file = nil
                    }), options: comparisons.map { AstraChoice($0, $0.title) })
                    .disabled(busy)
                    .accessibilityIdentifier("widget-git-compare")
                } else {
                    Text(mode.title).font(.astra(.callout))
                }
                if let issue {
                    Text("Refresh needed. \(issue)").foregroundStyle(.orange).textSelection(.enabled)
                }
                if let result {
                    overview(result)
                    Divider()
                    if let file {
                        Button("All files") { self.file = nil }.astraButtonStyle(.link)
                            .help("Return to the changed files")
                            .accessibilityLabel("Show all changed files")
                        if let row = result.data.files.first(where: { $0.id == file }) {
                            fileRow(row, name: fileName(row.path), selectable: false)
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
        Text(verbatim: data.branchLabel).font(.astra(.callout, weight: .medium)).textSelection(.enabled)
        GitRevisions(data: data, full: true)
        LabeledContent("Working tree", value: data.status).font(.astra(.callout))
        if file == nil && data.tracked > 0 {
            HStack {
                Text("\(data.fileCount) changed").font(.astra(.headline))
                GitDelta(plus: data.additions, minus: data.deletions)
            }
            if data.binary > 0 { Text("Line totals exclude binary files.").font(.astra(.caption)) }
        }
        Text("Checked \(result.observed.formatted()). Submodules excluded.")
            .font(.astra(.caption)).foregroundStyle(.secondary)
    }

    @ViewBuilder private func list(_ data: GitChanges) -> some View {
        if data.files.count < data.tracked {
            Text("Showing the first \(data.files.count) files. Totals include all tracked changes.")
                .foregroundStyle(.orange)
        }
        if data.tracked == 0 { Text("No tracked changes for this comparison.").foregroundStyle(.secondary) }
        let names = Dictionary(grouping: data.files.map(\.path) + data.names, by: fileName)
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(data.files) { row in
                fileRow(row, name: fileName(row.path, distinguishing: names), selectable: row.additions != nil)
            }
        }
        if data.untracked > 0 {
            Divider()
            Text("Untracked files").font(.astra(.headline))
            if data.names.count < data.untracked {
                Text("Showing the first \(data.names.count) names.").foregroundStyle(.orange)
            }
            ForEach(AstraStringItem.rows(data.names)) { item in
                let path = item.text
                HStack(spacing: 6) {
                    Text(verbatim: fileName(path, distinguishing: names)).font(.astra(.callout)).textSelection(.enabled)
                    WorkspacePathButton(path: path, actionLabel: "Copy file path")
                }
            }
        }
    }

    private func fileName(_ path: String) -> String {
        let name = WorkspaceLocation.pathLabel(path)
        return name.rangeOfCharacter(from: .controlCharacters) == nil
            && name == name.trimmingCharacters(in: .whitespaces) ? name : name.debugDescription
    }

    private func fileName(_ path: String, distinguishing names: [String: [String]]) -> String {
        let name = fileName(path)
        return names[name]?.count == 1 ? name : WorkspaceLocation.distinguish(name, id: path)
    }

    private func fileRow(_ row: GitChanges.File, name: String, selectable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let previous = row.previous {
                HStack(spacing: 6) {
                    Text(verbatim: "From " + fileName(previous)).font(.astra(.caption)).foregroundStyle(.secondary)
                    WorkspacePathButton(path: previous, actionLabel: "Copy previous file path")
                }
            }
            HStack(spacing: 6) {
                if selectable, let plus = row.additions, let minus = row.deletions {
                    Button { file = row.id } label: {
                        HStack {
                            fileLabel(row, name: name)
                            AstraIcon("chevron-right", size: 12).foregroundStyle(.secondary)
                        }
                        .padding(8).background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 7))
                    }.astraButtonStyle(.plain).disabled(busy || issue != nil)
                    .help("View changes to \(name)")
                    .accessibilityLabel("View changes to \(name)")
                    .accessibilityValue(Text(verbatim: "\(plus) additions, \(minus) deletions"))
                } else {
                    fileLabel(row, name: name)
                }
                WorkspacePathButton(path: row.path, actionLabel: "Copy file path")
            }
        }
    }

    private func fileLabel(_ row: GitChanges.File, name: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: name).font(.astra(.callout))
            if let plus = row.additions, let minus = row.deletions {
                GitDelta(plus: plus, minus: minus).font(.astra(.caption, weight: .semibold))
            } else { Text("Binary").font(.astra(.caption)).foregroundStyle(.secondary) }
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
    var remote = false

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

    struct Position: Equatable {
        let old, new: Int?
    }

    static func positions(_ lines: [String]) -> [Position] {
        var old: Int?
        var new: Int?
        func start(_ value: Substring, _ sign: Character) -> Int? {
            guard value.first == sign, let n = Int(value.dropFirst().prefix(while: { $0 != "," })),
                  (0...Int(Int32.max)).contains(n) else { return nil }
            return n
        }
        return lines.map { line in
            if line.hasPrefix("@@") {
                let parts = line.split(separator: " ", maxSplits: 4)
                old = parts.count >= 4 ? start(parts[1], "-") : nil
                new = parts.count >= 4 ? start(parts[2], "+") : nil
                return Position(old: nil, new: nil)
            }
            guard let left = old, let right = new, !line.hasPrefix("\\") else {
                return Position(old: nil, new: nil)
            }
            let added = line.hasPrefix("+")
            let removed = line.hasPrefix("-")
            if !added { old = left + 1 }
            if !removed { new = right + 1 }
            return Position(old: added ? nil : left, new: removed ? nil : right)
        }
    }

    private func number(_ value: Int?) -> some View {
        Text(verbatim: value.map(String.init) ?? "")
            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            .lineLimit(1).minimumScaleFactor(0.65).frame(width: 39, alignment: .trailing)
            .padding(.top, 1).accessibilityHidden(true)
    }

    var body: some View {
        let rows = Self.rows(text)
        let positions = remote ? Self.positions(rows.lines) : []
        if truncated || rows.clipped {
            Text(remote ? "Partial preview. Open on GitHub for the full patch."
                        : "Partial preview. Inspect the checkout for the full patch.").foregroundStyle(.orange)
        }
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows.lines.indices, id: \.self) { i in
                let line = rows.lines[i]
                HStack(alignment: .top, spacing: 6) {
                    if remote && !line.hasPrefix("@@") {
                        number(positions[i].old)
                        number(positions[i].new)
                    }
                    Text(verbatim: line.isEmpty ? " " : line)
                        .font(.system(remote ? .body : .caption, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 6)
                }
                .padding(.vertical, remote ? 3 : 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tint(line).opacity(0.13))
            }
        }
    }

    private func tint(_ line: String) -> Color {
        if line.hasPrefix("@@") { return remote ? AstraStyle.muted : .blue }
        if line.hasPrefix("+") { return .green }
        if line.hasPrefix("-") { return .red }
        return .clear
    }
}
