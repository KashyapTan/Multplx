import SwiftUI

struct TaskSearchField: View {
    let prompt: String
    @Binding var text: String
    let id: String
    var focusOnOpen = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            AstraIcon("search", size: 15).foregroundStyle(AstraStyle.muted)
            TextField(prompt, text: $text).textFieldStyle(.plain).focused($focused)
                .astraKeyboardFocus().accessibilityIdentifier(id)
            if !text.isEmpty {
                AstraIconButton("Clear search", icon: "x", size: 12) { text = "" }
            }
        }
        .font(.astra(size: 13))
        .padding(.horizontal, 10).frame(minHeight: 34)
        .background(AstraStyle.card, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(AstraStyle.line).allowsHitTesting(false))
        .task {
            // Hand typing to the popover once. Refreshing its results must
            // never steal focus from the selected row or the parent board.
            guard focusOnOpen else { return }
            await Task.yield()
            if !Task.isCancelled { focused = true }
        }
    }
}

extension PortfolioProject {
    func matches(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || ([name, path ?? ""] + aliases + checkouts + groupNames)
            .contains { $0.localizedCaseInsensitiveContains(term) }
    }
}

struct ProjectChooser: View {
    let projects: [PortfolioProject]
    @Binding var selection: String?
    let readOnly: Bool
    var pasteboard: NSPasteboard = .general
    let refresh: () async -> Void
    @State private var search = ""
    @State private var failure: String?
    @State private var adding = false
    @Environment(NativeHostStore.self) private var host
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let results = projects.filter { $0.matches(search) }
        VStack(alignment: .leading, spacing: 11) {
            TaskSearchField(prompt: "Find a project or group", text: $search, id: "task-project-search")
            Text("Workspace").font(.astra(size: 12, weight: .medium)).foregroundStyle(AstraStyle.muted)
                .padding(.horizontal, 9)
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    row(nil, "All projects", nil)
                    ForEach(results) { project in
                        row(project.id, project.label(in: projects), project.path, aliases: WorkspaceLocation.aliases(project.aliases + project.groupNames))
                    }
                    if results.isEmpty && !search.isEmpty {
                        Text("No matching projects").foregroundStyle(AstraStyle.muted).padding(8)
                    }
                }
            }
            if !readOnly {
                if adding { WorkspaceLoading("Adding project…") }
                if let failure { Text(failure).font(.astra(.caption)).textSelection(.enabled) }
                Divider()
                Button(action: addProject) {
                    HStack(spacing: 11) {
                        AstraIcon("folder-plus")
                        Text("Add local project…")
                        Spacer()
                    }.padding(8).contentShape(Rectangle())
                }
                .disabled(adding).astraSelection(false)
            }
        }
        .astraButtonStyle(.plain).font(.astra(size: 14)).foregroundStyle(AstraStyle.text)
        .padding(14).frame(width: 345, height: 360).background(AstraStyle.rail)
    }

    private func row(_ id: String?, _ name: String, _ path: String?, aliases: String = "") -> some View {
        HStack(spacing: 4) {
            Button { selection = id; dismiss() } label: {
                HStack(spacing: 11) {
                    AstraIcon(id == nil ? "folders" : "folder")
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: name).lineLimit(1)
                        if !aliases.isEmpty {
                            Text(verbatim: aliases).font(.astra(size: 12)).foregroundStyle(AstraStyle.muted).lineLimit(1)
                        }
                    }
                    Spacer()
                    if selection == id { AstraIcon("check") }
                }.padding(9).contentShape(Rectangle())
            }
            .astraSelection(selection == id)
            .accessibilityAddTraits(selection == id ? .isSelected : [])
            .accessibilityIdentifier("task-project-\(id ?? "all")")
            .help(aliases.isEmpty ? name : name + "\n" + aliases)
            if let path { WorkspacePathButton(path: path, actionLabel: "Copy \(name) path", pasteboard: pasteboard) }
        }
    }

    private func addProject() {
        guard !adding else { return }
        guard !readOnly, host.hasLiveSnapshot, let target = host.snapshot?.main?.target else {
            failure = "Reconnect to the workspace before adding a project."
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Register project"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let previousSearch = search
        adding = true
        failure = nil
        Task {
            defer { adding = false }
            do {
                guard let current = await host.readySnapshot(for: target), !current.readOnly,
                      current.main?.target == target else { throw NativeHostError.stale }
                let receipt: NativeReceipt = try await host.request("add_project",
                    ProjectRegistration(target: target, path: url.path))
                guard receipt.status == "saved" else { throw NativeHostError(code: "unconfirmed", message: receipt.message) }
                await refresh()
                if search == previousSearch { search = url.lastPathComponent }
            } catch {
                failure = MutationOutcome.afterDispatch(error) == .uncertain
                    ? "Registration unconfirmed. Check Projects before adding this folder again."
                    : error.localizedDescription
            }
        }
    }
}
