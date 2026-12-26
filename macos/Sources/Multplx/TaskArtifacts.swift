import SwiftUI
import ImageIO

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
        return WorkspaceLocation.label(title)
    }

    var fileExtension: String {
        ((sourcePath ?? route ?? title) as NSString).pathExtension.lowercased()
    }

    var format: (icon: String, name: String) {
        switch fileExtension {
        case "md", "markdown": ("file-text", "Markdown")
        case "log": ("square-terminal", "Log")
        case "png", "jpg", "jpeg": ("image", "Image")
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
        .buttonStyle(.plain).astraSelection(false)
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
            TaskSearchField(prompt: "Search artifacts", text: $search, id: "artifact-search")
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

struct ArtifactReader: View {
    let artifact: PortfolioArtifact
    let store: PortfolioStore
    @Environment(\.dismiss) private var dismiss
    @State private var preview: ArtifactPreview?
    @State private var failure: String?
    @State private var source = false
    @State private var retry = 0
    @State private var htmlFailed = false

    private struct Request: Hashable {
        let artifact: PortfolioArtifact
        let retry: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 9) {
                AstraIcon(artifact.format.icon, size: 19)
                Text(verbatim: artifact.displayTitle).font(.astra(size: 18, weight: .semibold)).lineLimit(1)
                    .truncationMode(.middle).help(artifact.displayTitle)
                if let path = artifact.copyPath { WorkspacePathButton(path: path, actionLabel: "Copy artifact path") }
                Spacer()
                if case .text(let text) = preview, (isHTML && !htmlFailed) || canRenderMarkdown(text) {
                    Button { source.toggle() } label: {
                        AstraLabel(source ? "Preview" : "View source", icon: source ? "inspect" : "file-code")
                    }
                    .buttonStyle(AstraButtonStyle())
                    .accessibilityLabel(source ? "Preview" : "View source")
                    .help(source ? "Show the rendered preview" : "Show the original text")
                }
                WorkspaceToolbarButton(symbol: "x", label: "Close preview") { dismiss() }
            }
            Divider()
            Group {
                switch preview {
                case .text(let text) where isHTML && !source:
                    ArtifactHTML(source: text) { htmlFailed = true; source = true }
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("Static HTML preview")
                case .text(let text):
                    let markdown = !source && canRenderMarkdown(text)
                    AstraScrollView {
                        Group {
                            if markdown {
                                ChatMarkdown(source: text, size: 16)
                                    .frame(maxWidth: 880, alignment: .leading)
                                    .environment(\.openURL, OpenURLAction { url in
                                        ["https", "http"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
                                    })
                            } else {
                                Text(verbatim: text).font(previewFont)
                                    .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: markdown ? .center : .leading)
                            .padding(8)
                    }
                case .image(let image):
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                        .accessibilityLabel(artifact.displayTitle)
                case nil:
                    if let failure {
                        VStack(spacing: 12) {
                            AstraIcon("circle-alert", size: 28)
                            Text(failure).textSelection(.enabled)
                            Button("Refresh workspace") { retry += 1 }.buttonStyle(AstraButtonStyle())
                        }
                    } else { WorkspaceLoading("Loading preview…") }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if case .text = preview, isHTML && (!source || htmlFailed) {
                    if htmlFailed {
                        AstraLabel("Preview unavailable. Showing HTML source.", icon: "circle-alert")
                    } else {
                        Text("Static preview").font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                        AstraInfoButton("About HTML previews", detail: "Scripts and external resources are disabled.")
                    }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(AstraButtonStyle(primary: true))
            }
        }
        .font(.astra(.body))
        .padding(22).readerFrame()
        .astraModalClose()
        .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
        .task(id: Request(artifact: artifact, retry: retry)) {
            preview = nil
            failure = nil
            source = false
            htmlFailed = false
            if retry > 0 { await store.refresh() }
            do {
                let loaded = try await store.artifactPreview(artifact)
                if !Task.isCancelled { preview = loaded }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private var previewFont: Font {
        // Raw markup, logs and source files depend on column alignment.
        if ["", "txt", "text"].contains(artifact.fileExtension) { return .astra(size: 14) }
        return .system(size: 14, design: .monospaced)
    }

    private var isHTML: Bool { ["html", "htm"].contains(artifact.fileExtension) }

    private func canRenderMarkdown(_ text: String) -> Bool {
        ["md", "markdown"].contains(artifact.fileExtension) && text.utf8.count <= 128 * 1024
    }
}
