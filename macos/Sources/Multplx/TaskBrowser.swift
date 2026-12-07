import SwiftUI

struct TaskFilter {
    var project: String?
    var search = ""

    func matches(_ task: PortfolioTask) -> Bool {
        guard project == nil || task.project.id == project else { return false }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || [task.title, task.taskID, task.project.name, task.role, task.statusLabel,
            task.summary ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
            || task.artifacts.contains { $0.title.localizedCaseInsensitiveContains(query) }
    }
}

struct TaskBrowser: View {
    let snapshot: PortfolioSnapshot
    let store: PortfolioStore
    let readOnly: Bool
    @Binding var selected: String?
    @Binding var filter: TaskFilter
    @Binding var history: Bool
    let answer: (PortfolioAttention, String) async throws -> Void

    @State private var picking = false
    @State private var artifact: PortfolioArtifact?
    @State private var replying: PortfolioAttention?
    @State private var browsing = false
    private var attentionKeys: Set<String> { Set(snapshot.attention.map(\.taskKey)) }

    var body: some View {
        let matches = snapshot.tasks.filter(filter.matches)
        let pending = attentionKeys
        let active = matches.filter { !$0.isHistory || pending.contains($0.id) }
        let past = matches.filter { $0.isHistory && !pending.contains($0.id) }
        let current = matches.first { $0.id == selected && (history || !$0.isHistory || pending.contains($0.id)) }
            ?? active.first ?? (history ? past.first : nil)
        HSplitView {
            VStack(alignment: .leading, spacing: 14) {
                Button { picking.toggle() } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "folder")
                            .frame(width: 16, height: 16)
                        Text(snapshot.projects.first { $0.id == filter.project }?.name ?? "All projects")
                            .font(.headline).lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }.padding(10).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("task-project-picker")
                .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
                .popover(isPresented: $picking) {
                    ProjectChooser(projects: snapshot.projects, selection: $filter.project, readOnly: readOnly) {
                        await store.refresh()
                    }
                }
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                    TextField("Search tasks and artifacts", text: $filter.search)
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("task-search")
                    if !filter.search.isEmpty {
                        Button { filter.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("Clear search")
                    }
                    Button { browsing.toggle() } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.plain).help("Browse artifacts").accessibilityLabel("Browse artifacts")
                        .popover(isPresented: $browsing) {
                            ArtifactList(files: filter.project == nil ? snapshot.artifacts :
                                snapshot.tasks.filter { $0.project.id == filter.project }.flatMap(\.artifacts)) { file in
                                browsing = false
                                artifact = file
                            }
                        }
                }.padding(.horizontal, 10)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        let urgent = active.filter { pending.contains($0.id) }
                        if !urgent.isEmpty {
                            heading("Needs you", urgent.count)
                            rows(urgent, current)
                        }
                        let work = active.filter { !pending.contains($0.id) }
                        heading("In progress", work.count)
                        if work.isEmpty {
                            Text("No active tasks").foregroundStyle(.secondary).padding(10)
                        }
                        rows(work, current)
                        if !past.isEmpty {
                            DisclosureGroup(isExpanded: $history) {
                                rows(past, current)
                            } label: {
                                heading("Completed & archived", past.count)
                                    .contentShape(Rectangle())
                                    .onTapGesture { history.toggle() }
                                    .accessibilityIdentifier("task-history-heading")
                            }
                            .padding(.top, 8)
                        }
                    }
                }
            }
            .padding(18).frame(minWidth: 260, idealWidth: 335, maxWidth: 460)
            .background(.bar)
            Group {
                if let current {
                    detail(current).id(current.id)
                } else {
                    ContentUnavailableView("Select a task", systemImage: "checklist",
                        description: Text("Choose a project or open completed work to see its details."))
                }
            }.frame(minWidth: 390, maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(item: $artifact) { ArtifactReader(artifact: $0, store: store) }
        .sheet(item: $replying) { ReplySheet(item: $0, answer: answer) }
    }

    private func heading(_ title: String, _ count: Int) -> some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Text(count, format: .number).monospacedDigit().foregroundStyle(.secondary)
        }.padding(9)
    }

    private func rows(_ tasks: [PortfolioTask], _ current: PortfolioTask?) -> some View {
        ForEach(tasks) { task in
            Button { selected = task.id } label: {
                VStack(alignment: .leading, spacing: 7) {
                    Text(task.title).fontWeight(.medium).lineLimit(2).multilineTextAlignment(.leading)
                    Text("\(task.project.name)   ·   \(task.statusLabel)").font(.caption)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(11).frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(current?.id == task.id ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }.buttonStyle(.plain).help(task.title)
                .accessibilityIdentifier("task-row-\(task.id)")
        }
    }

    private func detail(_ task: PortfolioTask) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Label(task.project.name, systemImage: "folder").foregroundStyle(.secondary)
                Text(task.title).font(.system(size: 26, weight: .semibold)).textSelection(.enabled)
                Text("\(task.statusLabel)   ·   \(task.role.capitalized)").foregroundStyle(.secondary)
                ForEach(snapshot.attention.filter { $0.taskKey == task.id }) { item in
                    VStack(alignment: .leading, spacing: 12) {
                        Label(item.kind == .question ? "Your answer is needed" : "Pull request",
                              systemImage: item.kind == .question ? "bubble.left" : "arrow.triangle.pull")
                            .font(.headline)
                        Text(item.text).textSelection(.enabled)
                        if item.kind == .question {
                            Button("Answer in conversation") { replying = item }.disabled(readOnly)
                        } else if let url = item.url {
                            Link("Review pull request ↗", destination: url)
                        }
                    }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
                }
                if let summary = task.summary, !summary.isEmpty, summary != task.title {
                    Text(summary).lineSpacing(4).textSelection(.enabled)
                }
                if let change = task.latestChange, !change.isEmpty, change != task.summary {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Latest update").font(.headline)
                        Text(change).lineLimit(6).textSelection(.enabled)
                    }
                }
                ForEach(task.dependencies.filter(\.blocking)) { dependency in
                    Label("Waiting for " + (snapshot.tasks.first { $0.id == dependency.taskKey }?.title ?? dependency.taskID),
                          systemImage: "clock")
                }
                if let url = task.reviewURL, !snapshot.attention.contains(where: { $0.url == url }) {
                    Link("View pull request ↗", destination: url)
                }
                Divider()
                Text("Artifacts").font(.title3.weight(.semibold))
                if task.artifacts.isEmpty && task.unavailableEvidence.isEmpty {
                    Text("No artifacts yet").foregroundStyle(.secondary)
                }
                ForEach(task.artifacts) { file in
                    Button { artifact = file } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.text").font(.title3)
                            Text(file.title).lineLimit(2)
                            Spacer()
                            Text(file.kind).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption)
                        }.padding(.vertical, 5).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if !task.unavailableEvidence.isEmpty {
                    DisclosureGroup("Evidence without a preview") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(task.unavailableEvidence) { file in
                                LabeledContent(file.title) {
                                    Text(verbatim: file.sourcePath ?? file.title)
                                        .textSelection(.enabled)
                                }
                            }
                        }.padding(.top, 8)
                    }.foregroundStyle(.secondary)
                }
                DisclosureGroup("Task details") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(task.taskID)
                        if let path = task.project.path { Text(path) }
                        if let provider = task.provider { Text(provider) }
                        Text("Recorded state · \(task.state)")
                        if let change = task.latestChange { Text(change) }
                        if let commit = task.deliveryCommit { Text("Commit · " + commit) }
                        if let stage = task.workflowStage { Text("Workflow · " + stage) }
                        ForEach(task.sessions.indices, id: \.self) { index in
                            let session = task.sessions[index]
                            Text([session.current ? "Current session" : "Past session", session.provider,
                                  session.state, session.sessionID].compactMap { $0 }.joined(separator: " · "))
                        }
                    }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }.foregroundStyle(.secondary)
            }.frame(maxWidth: 680, alignment: .leading).padding(35).frame(maxWidth: .infinity)
        }
    }
}

private struct ArtifactList: View {
    let files: [PortfolioArtifact]
    let select: (PortfolioArtifact) -> Void
    @State private var search = ""

    var body: some View {
        let unique = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let matches = unique.values.filter {
            search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) ||
                ($0.sourcePath ?? "").localizedCaseInsensitiveContains(search)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        VStack(alignment: .leading) {
            Text("Artifacts").font(.headline)
            TextField("Find a file", text: $search).textFieldStyle(.roundedBorder)
            if matches.isEmpty { Text("No matching files").foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(matches) { file in
                        Button { select(file) } label: {
                            Label(file.title, systemImage: "doc.text").lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(7).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityIdentifier("artifact-result-\(file.id)")
                    }
                }
            }
        }.padding(16).frame(width: 365, height: 360)
    }
}

private struct ProjectChooser: View {
    let projects: [PortfolioProject]
    @Binding var selection: String?
    let readOnly: Bool
    let refresh: () async -> Void
    @State private var search = ""
    @State private var failure: String?
    @State private var adding = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack {
            TextField("Find a project", text: $search).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading) {
                    row(nil, "All projects", nil)
                    ForEach(projects.filter {
                        search.isEmpty || ([$0.name, $0.path ?? ""] + $0.aliases)
                            .contains { $0.localizedCaseInsensitiveContains(search) }
                    }) { row($0.id, $0.name, $0.path) }
                }
            }
            if !readOnly {
                if let failure { Text(failure).font(.caption).textSelection(.enabled) }
                Divider()
                Button("Add local project…", systemImage: "folder.badge.plus") { addProject() }
                    .disabled(adding)
            }
        }.padding(14).frame(width: 325, height: 340)
    }

    private func addProject() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Register project"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        adding = true
        failure = nil
        Task {
            defer { adding = false }
            do {
                try await ChatRuntime.command(ChatRuntime.launcherURL(), ["project", "register", url.path],
                                              environment: PortfolioRuntime.environment)
                await refresh()
                search = url.lastPathComponent
            } catch { failure = error.localizedDescription }
        }
    }

    private func row(_ id: String?, _ name: String, _ path: String?) -> some View {
        Button { selection = id; dismiss() } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(name)
                    if let path { Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                }
                Spacer()
                if selection == id { Image(systemName: "checkmark") }
            }.padding(8).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityIdentifier("task-project-\(id ?? "all")")
    }
}

private struct ArtifactReader: View {
    let artifact: PortfolioArtifact
    let store: PortfolioStore
    @Environment(\.dismiss) private var dismiss
    @State private var content: String?
    @State private var failure: String?

    var body: some View {
        VStack {
            HStack {
                Text(artifact.title).font(.headline).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            if let content {
                ScrollView {
                    Text(verbatim: content).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                }
            } else if let failure {
                ContentUnavailableView(failure, systemImage: "doc.badge.ellipsis")
            } else { ProgressView().frame(maxHeight: .infinity) }
        }.frame(width: 680, height: 480)
        .task {
            do { content = try await store.readArtifact(artifact) }
            catch { failure = error.localizedDescription }
        }
    }
}

private struct ReplySheet: View {
    @State private var consoleDraft: ConsoleDraft?
    let item: PortfolioAttention
    let answer: (PortfolioAttention, String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var failure: String?
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(item.title).font(.headline).lineLimit(2)
            ScrollView { Text(item.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: 140)
            TextField("Your answer", text: $text, axis: .vertical).lineLimit(3...8).textFieldStyle(.roundedBorder)
            if let failure { Text(failure).foregroundStyle(.secondary) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(sending)
                Spacer()
                Button("Send to orchestrator") {
                    sending = true
                    Task {
                        defer { sending = false }
                        do { try await answer(item, text); dismiss() }
                        catch {
                            consoleDraft = error as? ConsoleDraft
                            failure = error.localizedDescription
                        }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 490).interactiveDismissDisabled(sending)
        .consoleDraft($consoleDraft)
    }
}
