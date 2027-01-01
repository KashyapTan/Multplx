import SwiftUI

extension PortfolioSnapshot {
    func artifacts(in project: String?) -> [PortfolioArtifact] {
        guard let project else { return artifacts }
        return tasks.filter { $0.project.id == project }.flatMap(\.artifacts)
    }
}

extension PortfolioArtifact {
    // Native evidence can also refer to a web resource. Keep URLs and
    // internal preview routes out of filesystem copy controls.
    static func filePath(_ value: String?) -> String? {
        guard let value, !value.isEmpty, !value.utf8.contains(0) else { return nil }
        if value.contains("://"), !value.hasPrefix("/") {
            guard value.hasPrefix("file:///"), let url = URLComponents(string: value),
                  url.query == nil, url.fragment == nil else { return nil }
        }
        return value
    }

    var copyPath: String? {
        guard sourcePath != route else { return nil }
        return Self.filePath(sourcePath)
    }

    var displayTitle: String {
        // The legacy catalog generates labels such as task/brief.md.
        if title == sourcePath || (route != nil && title.contains("/")) {
            return WorkspaceLocation.pathLabel(title)
        }
        // Native summaries can contain inline file links. Use their displayed
        // labels for rows, tooltips and the reader without changing the record.
        if nativeTarget != nil, title.contains("/") {
            let displayed = ChatFileLinks.display(AttributedString(title))
            return WorkspaceLocation.label(String(displayed.characters))
        }
        return WorkspaceLocation.label(title)
    }

    var fileExtension: String {
        ((sourcePath ?? route ?? title) as NSString).pathExtension.lowercased()
    }

    var format: (icon: String, name: String) {
        switch fileExtension {
        case "md", "markdown": ("file-text", "Markdown")
        case "log": ("square-terminal", "Log")
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "avif", "bmp": ("image", "Image")
        case "json", "jsonl", "xml", "yml", "yaml", "html", "htm": ("file-code", fileExtension.uppercased())
        default: ("file-text", kind.capitalized)
        }
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [title, sourcePath ?? "", kind, format.name].contains { $0.localizedCaseInsensitiveContains(query) }
    }

    static func results(_ files: [Self], search: String) -> [Self] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var unique: [String: Self] = [:]
        for file in files {
            if Task.isCancelled { return [] }
            if unique[file.id] == nil, file.matches(term) { unique[file.id] = file }
        }
        return unique.values.sorted {
            if $0.title == $1.title { return $0.id < $1.id }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
}

struct TaskArtifactRow: View {
    let file: PortfolioArtifact
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                AstraIcon(file.format.icon)
                Text(verbatim: file.displayTitle).lineLimit(2).multilineTextAlignment(.leading)
                Spacer()
                if file.isHistorical { Text("Earlier assignment").font(.astra(.caption)) }
                Text(file.format.name).font(.astra(size: 12)).foregroundStyle(AstraStyle.muted)
                AstraIcon("chevron-right", size: 13)
            }
            .font(.astra(size: 14)).padding(.horizontal, 6).frame(minHeight: 41).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(false)
        .help(file.displayTitle)
    }
}

struct ArtifactList: View {
    let snapshot: PortfolioSnapshot
    let projectID: String?
    let project: String
    let select: (PortfolioArtifact) -> Void
    @State private var search = ""
    @State private var result: (query: TaskQuery, empty: Bool, files: [PortfolioArtifact])?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let query = TaskQuery(revision: snapshot.revision, filter: TaskFilter(project: projectID, search: search))
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Artifacts").font(.astra(size: 16, weight: .semibold))
                Spacer()
                WorkspaceToolbarButton(symbol: "x", label: "Close artifacts") { dismiss() }
            }
            TaskSearchField(prompt: "Search artifacts", text: $search, id: "artifact-search", focusOnOpen: true)
            Text(project).font(.astra(size: 12, weight: .medium)).lineLimit(1).foregroundStyle(AstraStyle.muted)
                .help(project)
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let result, result.query.filter == query.filter {
                        if result.files.isEmpty {
                            Text(result.empty ? "No artifacts yet" : "No matching files")
                                .foregroundStyle(AstraStyle.muted).padding(7)
                                .accessibilityIdentifier(result.empty ? "artifact-list-empty" : "artifact-no-results")
                        }
                        ForEach(result.files) { file in
                            TaskArtifactRow(file: file) { select(file) }
                                .accessibilityIdentifier("artifact-result-\(file.id)")
                        }
                    } else {
                        WorkspaceLoading("Loading artifacts…").padding(7)
                    }
                }
            }
        }
        .task(id: query) {
            let (empty, files) = await PortfolioWork.run { [snapshot] in
                let files = snapshot.artifacts(in: query.filter.project)
                return (files.isEmpty, PortfolioArtifact.results(files, search: query.filter.search))
            }
            guard !Task.isCancelled else { return }
            result = (query, empty, files)
        }
        .font(.astra(.body))
        .padding(16).frame(width: 374, height: 356)
        .foregroundStyle(AstraStyle.text).background(AstraStyle.rail)
    }
}
