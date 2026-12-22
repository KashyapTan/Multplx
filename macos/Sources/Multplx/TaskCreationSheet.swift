import SwiftUI

struct TaskCreationButton: View {
    var disabled = false
    @Environment(NativeHostStore.self) private var host
    @State private var presenting = false

    var body: some View {
        Button { presenting = true } label: { AstraLabel("New Task", icon: "plus") }
            .help("Create a task in the main chat")
            .disabled(disabled || !host.isReady)
            .accessibilityIdentifier("taskCreation.open")
            .sheet(isPresented: $presenting) { TaskCreationSheet().environment(host) }
    }
}

@MainActor
struct TaskCreationSheet: View {
    @Environment(NativeHostStore.self) private var host
    @Environment(Workspace.self) private var workspace: Workspace?
    @Environment(\.dismiss) private var dismiss
    @State private var model = TaskCreationModel()
    @State private var selectedID: String?
    @State private var confirmDiscard = false
    @State private var confirmClose = false
    @State private var wasReady = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text(model.selectedRequest == nil ? "New Task" : "Task delivery").font(.title2.bold())
                        if model.selectedRequest == nil {
                            AstraInfoButton("About task briefs", detail: "Describe the work for each agent. To include attachments, use Chat.")
                                .accessibilityIdentifier("taskCreation.help")
                        }
                    }
                    Text("Main chat · \(host.snapshot?.main?.name ?? "Orchestrator")")
                        .foregroundStyle(AstraStyle.muted).lineLimit(1)
                }
                Spacer()
                if !model.pending.isEmpty, model.receipt == nil {
                    Menu("Check delivery (\(model.pending.count))") {
                        ForEach(model.pending) { batch in
                            Button(batch.items.first?.title ?? "Tasks") { model.show(batch.id) }
                        }
                    }.fixedSize().disabled(model.sending || model.needsSave)
                }
            }
            Divider()
            if let batch = model.displayed, let snapshot = host.snapshot {
                if model.selectedRequest != nil {
                    delivery(batch, snapshot)
                } else if let item = batch.items.first(where: { $0.id == selectedID }) ?? batch.items.first {
                    editor(batch, item, snapshot).disabled(model.sending)
                }
            } else {
                ContentUnavailableView {
                    AstraIcon("triangle-alert", size: 34)
                    Text("New Task unavailable")
                } description: {
                    Text(host.problem?.message ?? "Waiting for the workspace.")
                }
            }
            if let message = model.storageProblem ?? model.problem {
                Text(message).foregroundStyle(.red).lineLimit(3).help(message).textSelection(.enabled)
            }
            Divider()
            footer
        }
        .padding(22).frame(width: 660, height: 570).astraPanel()
        .disabled(model.closing)
        .interactiveDismissDisabled()
        .task(id: host.snapshot?.homeID) { model.open(host) }
        .confirmationDialog("Discard this draft?", isPresented: $confirmDiscard) {
            Button("Discard Draft", role: .destructive) {
                if let snapshot = host.snapshot { model.discardDraft(snapshot) }
            }
        }
        .confirmationDialog("Close without saving your latest changes?", isPresented: $confirmClose) {
            Button("Close Without Saving", role: .destructive) { dismiss() }
        }
    }

    private func editor(_ batch: TaskCreationBatch, _ item: TaskCreationItem, _ snapshot: NativeHostSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if batch.items.count > 1 {
                    Menu {
                        ForEach(Array(batch.items.enumerated()), id: \.element.id) { i, entry in
                            Button("\(i + 1) · \(entry.title)") { selectedID = entry.id }
                        }
                    } label: {
                        Text("Task \((batch.items.firstIndex(of: item) ?? 0) + 1) of \(batch.items.count)")
                    }.fixedSize()
                    Button("Remove", role: .destructive) {
                        var next = batch
                        next.items.removeAll { $0.id == item.id }
                        selectedID = nil
                        model.edit(next)
                    }
                } else {
                    Text("Assignment").font(.headline)
                }
                Spacer()
                Button {
                    var copy = item
                    copy.id = UUID().uuidString
                    copy.name = "\(item.title) \(batch.items.count + 1)"
                    append(copy)
                } label: { AstraLabel("Duplicate", icon: "duplicate") }
                .help("Add a copy of this task and its brief")
                .accessibilityIdentifier("taskCreation.duplicate")
                Button {
                    append(TaskCreationItem(projectID: item.projectID, provider: item.provider, model: item.model))
                } label: { AstraLabel("Add Task", icon: "plus") }
                .help("Start a blank task with this project, provider and model")
                .accessibilityIdentifier("taskCreation.add")
            }
            AstraScrollView {
                TaskCreationEditor(item: Binding(get: {
                    model.draft?.items.first { $0.id == item.id } ?? item
                }, set: { value in
                    guard var current = model.draft, let i = current.items.firstIndex(where: { $0.id == value.id })
                    else { return }
                    current.items[i] = value
                    model.edit(current)
                }), snapshot: snapshot).id(item.id)
            }.scrollBounceBehavior(.basedOnSize)
            if host.hasLiveSnapshot, batch.target == snapshot.main?.target,
               let expiry = batch.items.compactMap({ $0.denialExpiry(in: snapshot) }).min() {
                UsageDenialNotice(expiry: expiry, connections: workspace?.providerConnections, refresh: host.refresh)
            } else if let issue = host.hasLiveSnapshot ? batch.issue(in: snapshot) : model.issue(host) {
                HStack {
                    Text(issue).lineLimit(2).help(issue).foregroundStyle(AstraStyle.muted)
                    if let main = snapshot.main, batch.target != main.target, host.hasLiveSnapshot {
                        Button("Use Current Main Chat") { model.review(main.target) }.disabled(!host.isReady)
                    }
                }
            }
        }
    }

    private func append(_ item: TaskCreationItem) {
        guard var current = model.draft else { return }
        current.items.append(item)
        model.edit(current)
        selectedID = item.id
    }

    private var deliveryStatus: String {
        if model.checking { return "Checking delivery…" }
        if model.sending { return "Sending…" }
        return model.receipt == nil ? "Delivery unconfirmed" : "Saved"
    }

    private func delivery(_ batch: TaskCreationBatch, _ snapshot: NativeHostSnapshot) -> some View {
        VStack(alignment: .leading) {
            HStack {
                if model.sending { ProgressView().controlSize(.small) }
                Text(deliveryStatus)
                    .font(.headline).accessibilityIdentifier("taskCreation.receipt")
            }
            Text(model.receipt == nil ? "Your original request is saved locally." :
                 "Saved confirms intake only. Track progress in Tasks.")
                .foregroundStyle(AstraStyle.muted)
            AstraScrollView {
                VStack(spacing: 9) {
                    ForEach(batch.items) { item in
                        let agent = model.receipt != nil && host.hasLiveSnapshot ? batch.observation(for: item, in: snapshot) : nil
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(item.title).font(.headline).lineLimit(2)
                                Spacer()
                                Text(agent?.state.capitalized ?? deliveryStatus)
                            }
                            let provider = agent?.provider ?? (item.provider.isEmpty ? "Role default" : item.provider)
                            let requested = agent?.requestedModel ?? (item.model.isEmpty ? nil : item.model)
                            let actual = agent?.actualModel
                            let models = if let actual, actual == requested {
                                "Requested and actual \(actual)"
                            } else {
                                "Requested \(requested ?? "default") · Actual \(actual ?? "unverified")"
                            }
                            Text("\(item.role.rawValue.capitalized) · \(provider) · \(models)")
                                .font(.callout).foregroundStyle(AstraStyle.muted)
                            AstraDisclosure("Brief and task ID") {
                                Text(verbatim: item.text).textSelection(.enabled)
                                Text(verbatim: item.id).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }.padding(12).astraCard()
                    }
                }
            }
        }
    }

    private enum Submission { case ready, refreshing, unavailable }

    private var submission: Submission {
        guard !model.sending, model.storageProblem == nil, host.hasLiveSnapshot,
              let snapshot = host.snapshot, let draft = model.draft, draft.issue(in: snapshot) == nil
        else { return .unavailable }
        if let workspace, workspace.demo || workspace.host !== host || !workspace.store.hasLiveProjection {
            return .unavailable
        }
        return host.isReady ? .ready : .refreshing
    }

    private var footer: some View {
        HStack {
            if model.sending, model.selectedRequest != nil {
                // The request is already in the private pending archive. The
                // user can keep working and inspect that same receipt later.
                Text("Reopen New Task to check delivery.").font(.callout).foregroundStyle(AstraStyle.muted)
            } else if !host.hasLiveSnapshot || model.displayed == nil {
                Button("Reconnect") { Task { await host.refresh(); model.open(host) } }
            } else if model.selectedRequest == nil {
                Button("Discard Draft", role: .destructive) { confirmDiscard = true }
            } else if model.receipt == nil {
                Button("Back to Draft") { model.show(nil) }
            }
            Spacer()
            if model.sending, model.selectedRequest != nil {
                Button("Hide") { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("taskCreation.hide")
                    .disabled(model.needsSave)
            } else {
                let title = model.selectedRequest != nil || model.draft == nil ? "Done" : "Save & Close"
                Button(model.closing ? "Saving…" : title) {
                    Task {
                        guard !model.closing, !model.sending else { return }
                        if await model.finish() { dismiss() } else { confirmClose = true }
                    }
                }.keyboardShortcut(.cancelAction).accessibilityIdentifier("taskCreation.done")
            }
            if model.selectedRequest == nil, let draft = model.draft {
                let state = submission
                let title = draft.items.count == 1 ? "Create Task" : "Create \(draft.items.count) Tasks"
                Button(model.sending ? "Preparing…" : title) {
                    guard submission == .ready else { return }
                    model.startSubmission(host)
                }.keyboardShortcut(.return, modifiers: .command)
                    .disabled(state != .ready)
                    .accessibilityIdentifier("taskCreation.submit")
                    .buttonStyle(AstraButtonStyle(primary: true, deferDimming: state == .refreshing && wasReady))
                    .task(id: state) {
                        // Disable immediately, but avoid flashing the tint for a quick refresh.
                        if state == .refreshing {
                            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                        }
                        guard !Task.isCancelled else { return }
                        wasReady = state == .ready
                    }
            } else if !model.sending, model.selectedRequest != nil, model.receipt == nil {
                Button("Check Receipt") { Task { await model.inspect(host) } }
                    .accessibilityIdentifier("taskCreation.inspect")
            }
        }.disabled(model.sending && model.selectedRequest == nil)
    }
}

private struct TaskCreationEditor: View {
    @Binding var item: TaskCreationItem
    let snapshot: NativeHostSnapshot
    @FocusState private var writing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Name (optional)", text: $item.name).astraField()
                .accessibilityIdentifier("taskCreation.name")
            TextEditor(text: $item.text).astraScrollbars().scrollContentBackground(.hidden)
                .focused($writing).frame(minHeight: 104).padding(8).astraCard()
                .accessibilityLabel("Brief").accessibilityIdentifier("taskCreation.brief")
                .overlay(alignment: .topLeading) {
                    if item.text.isEmpty {
                        Text("What should the agent do?").foregroundStyle(.secondary)
                            .padding(.horizontal, 13).padding(.vertical, 9).allowsHitTesting(false)
                    }
                }
            let project = snapshot.projects.first { $0.id == item.projectID }
            HStack {
                Picker("Role", selection: $item.role) {
                    ForEach(TaskCreationRole.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }.accessibilityIdentifier("taskCreation.role")
                    .onChange(of: item.role) { if item.role != .researcher { item.holdSeconds = 0 } }
                Picker("Project", selection: $item.projectID) {
                    Text("No project").tag(String?.none)
                    ForEach(snapshot.projects) { project in
                        Text(verbatim: project.label(in: snapshot.projects)).tag(Optional(project.id))
                    }
                    if let id = item.projectID, project == nil {
                        Text("Unavailable").tag(Optional(id))
                    }
                }.accessibilityIdentifier("taskCreation.project")
                if let project {
                    WorkspacePathButton(path: project.path, actionLabel: "Copy project path")
                }
            }
            if project != nil {
                Text("Uses the latest commit. Uncommitted changes stay in place.")
                    .font(.callout).foregroundStyle(AstraStyle.muted).textSelection(.enabled)
            }
            HStack {
                Picker("Provider", selection: $item.provider) {
                    Text("Role default").tag("")
                    ForEach(snapshot.providers) { provider in
                        let unavailable = provider.models(for: item.role.rawValue).isEmpty
                        let reason = ProviderAccount(provider).status == .connected ? "Role unavailable" : "Not connected"
                        Text(provider.id.capitalized + (unavailable ? " · " + reason : "")).tag(provider.id)
                            .disabled(unavailable)
                    }
                }.accessibilityIdentifier("taskCreation.provider")
                    .onChange(of: item.provider) {
                        item.model = snapshot.providers.first { $0.id == item.provider }?.models(for: item.role.rawValue).first ?? ""
                    }
                Picker("Model", selection: $item.model) {
                    Text("Default").tag("")
                    ForEach(snapshot.providers.first { $0.id == item.provider }?.models(for: item.role.rawValue) ?? [], id: \.self) {
                        Text($0).tag($0)
                    }
                }.disabled(item.provider.isEmpty).accessibilityIdentifier("taskCreation.model")
            }
            if item.provider == "cursor" || item.provider == "claude" {
                Text(item.provider == "cursor" ? ProviderAccount.cursorTerms : ProviderAccount.claudeTerms)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if item.role == .researcher {
                HStack {
                    Text("Timed wait")
                    TextField("Seconds", value: $item.holdSeconds, format: .number.grouping(.never))
                        .frame(width: 76).accessibilityIdentifier("taskCreation.wait")
                    Stepper("Adjust by 30 seconds", value: $item.holdSeconds, in: 0...86_400, step: 30).labelsHidden()
                        .help("Adjust by 30 seconds, up to 24 hours")
                    Text(item.holdSeconds == 0 ? "seconds · Off" : "seconds after acknowledgement")
                        .foregroundStyle(AstraStyle.muted)
                }
            }
        }.pickerStyle(.menu).padding(2).onAppear { writing = true }
    }
}
