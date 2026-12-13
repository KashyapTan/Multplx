import SwiftUI

struct SavedConversation: Identifiable, Hashable {
    let id: String
    let title: String
    let date: Date

    init?(_ row: ChatObject, roots: Set<String>) {
        guard let id = row["id"] as? String, UUID(uuidString: id) != nil,
              let cwd = row["cwd"] as? String, roots.contains(cwd),
              !(row["parentThreadId"] is String), !(row["agentRole"] is String) else { return nil }
        self.id = id
        date = Date(timeIntervalSince1970: row["updatedAt"] as? Double ?? 0)
        let label = (row["name"] as? String ?? row["preview"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        title = label.isEmpty || ChatTranscript.isOperational(label) ? "Orchestrator conversation" : String(label.prefix(220))
    }
}

/// The history connection only reads persisted threads. The managed launcher owns resume.
@MainActor @Observable final class HistoryLibrary {
    private(set) var threads: [SavedConversation] = []
    private(set) var messages: [ChatMessage] = []
    private(set) var loading = false
    private(set) var error: String?
    private(set) var providerHome: URL?
    private let environment: [String: String]
    private var rpc: ChatRPC?
    private var opening: UUID?
    private var reading: UUID?

    init(environment: [String: String] = PortfolioRuntime.environment) {
        self.environment = environment
    }

    func open(_ home: URL) async {
        close()
        let operation = UUID()
        opening = operation
        loading = true
        error = nil
        threads = []
        messages = []
        defer {
            if opening == operation {
                opening = nil
                loading = reading != nil
            }
        }
        do {
            let env = environment.merging(["MX_HOME": home.path]) { _, exact in exact }
            let paths = try await ChatRuntime.command(ChatRuntime.launcherURL(environment: env), ["paths"], environment: env)
            try Task.checkCancellation()
            guard opening == operation else { return }
            var roots: Set<String> = [home.path]
            let resolvedHome = home.resolvingSymlinksInPath().path
            for line in String(decoding: paths, as: UTF8.self).split(separator: "\n") {
                if line.hasPrefix("root=/") {
                    roots.insert(String(line.dropFirst(5)))
                } else if line.hasPrefix("home=/") {
                    let reported = String(line.dropFirst(5))
                    // Codex compares saved working directories by their recorded spelling.
                    if URL(fileURLWithPath: reported).resolvingSymlinksInPath().path == resolvedHome {
                        roots.insert(reported)
                    }
                }
            }
            let recorded = ChatRuntime.target(home: home)
            let target: ChatTarget? = if let recorded,
               (try? await recorded.verified(in: home.appendingPathComponent("state"), environment: env)) == true {
                recorded
            } else { nil }
            try Task.checkCancellation()
            guard opening == operation else { return }
            let defaultHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
            let codexHome = URL(fileURLWithPath: target?.codexHome ?? env["CODEX_HOME"] ?? defaultHome)
            guard let codex = target.flatMap({ try? $0.providerExecutable(environment: env) }) ??
                    ChatRuntime.findExecutable("codex", environment: env) else {
                throw WorkspaceFailure("Install Codex in Workspace settings to browse Codex conversations.")
            }
            let client = ChatRPC(executable: codex, codexHome: codexHome, environment: env, stdio: true)
            rpc = client
            try await client.connect()
            let info = try await client.request("initialize", ["clientInfo": ["name": "multplx_history", "version": "1"],
                                                               "capabilities": ["experimentalApi": true]])
            try Task.checkCancellation()
            guard opening == operation else { return }
            guard sameChatDirectory(info["codexHome"] as? String, codexHome.path) else {
                throw WorkspaceFailure("The Codex history reader belongs to a different home.")
            }
            providerHome = codexHome
            try client.notify("initialized")
            var seen = Set<String>()
            for path in roots.sorted() {
                var cursor: String?
                var cursors = Set<String>()
                repeat {
                    var params: ChatObject = ["cwd": path, "limit": 50, "sortKey": "updated_at"]
                    params["cursor"] = cursor
                    let page = try await client.request("thread/list", params)
                    try Task.checkCancellation()
                    guard opening == operation else { return }
                    guard let rows = page["data"] as? [ChatObject] else { throw WorkspaceFailure("Invalid Codex history response.") }
                    threads += rows.compactMap { SavedConversation($0, roots: roots) }.filter { seen.insert($0.id).inserted }
                    cursor = page["nextCursor"] as? String
                    if let cursor, !cursors.insert(cursor).inserted { throw WorkspaceFailure("Codex history pagination repeated a page.") }
                } while cursor != nil
            }
            threads.sort { $0.date > $1.date }
        } catch {
            if opening == operation && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    func read(_ id: String) async {
        guard let rpc, threads.contains(where: { $0.id == id }) else { return }
        let operation = UUID()
        reading = operation
        messages = []
        error = nil
        loading = true
        defer {
            if reading == operation {
                reading = nil
                loading = opening != nil
            }
        }
        do {
            var cursor: String?
            var cursors = Set<String>()
            var seen = Set<String>()
            repeat {
                var params: ChatObject = ["threadId": id, "itemsView": "full", "sortDirection": "asc", "limit": 8]
                params["cursor"] = cursor
                let page = try await rpc.request("thread/turns/list", params)
                try Task.checkCancellation()
                guard reading == operation else { return }
                guard let turns = page["data"] as? [ChatObject] else { throw WorkspaceFailure("Invalid conversation page.") }
                messages += turns.flatMap(ChatTranscript.visibleTurn)
                    .filter { seen.insert($0.id).inserted }
                cursor = page["nextCursor"] as? String
                if let cursor, !cursors.insert(cursor).inserted { throw WorkspaceFailure("Codex history pagination repeated a page.") }
            } while cursor != nil
            if let providerHome, !messages.isEmpty,
               let result = try? await rpc.request("thread/read", ["threadId": id, "includeTurns": false]),
               let thread = result["thread"] as? ChatObject, thread["id"] as? String == id,
               let path = thread["path"] as? String, path.hasPrefix("/"), reading == operation {
                let ids = Set(messages.map(\.id))
                let reader = Task.detached(priority: .utility) {
                    ChatRolloutObserver.historyMetadata(in: URL(fileURLWithPath: path), codexHome: providerHome,
                                                       threadID: id, ids: ids)
                }
                let metadata = await withTaskCancellationHandler {
                    await reader.value
                } onCancel: {
                    reader.cancel()
                }
                if reading == operation, !Task.isCancelled {
                    messages = ChatTranscript.enriched(messages, with: metadata)
                }
            }
        } catch {
            if reading == operation && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    func close() {
        opening = nil
        reading = nil
        rpc?.close()
        rpc = nil
        providerHome = nil
        loading = false
    }
}

struct ConversationHistory: View {
    let home: URL
    @ObservedObject var controller: ChatController
    let hasDraft: Bool
    let revealChat: () -> Void
    @State private var library = HistoryLibrary()
    @State private var selected: String?
    @State private var search = ""
    @State private var console = false
    @State private var resumeConfirmation: ResumeRequest?
    @Environment(\.dismiss) private var dismiss

    private struct ResumeRequest {
        let threadID: String
        let codexHome: URL
        let inChat: Bool
        let current: ChatController.ManagedConversation
    }

    private var blocked: String? {
        hasDraft ? MessageComposer.draftChangeMessage : controller.conversationChangeUnavailable
    }

    private var filteredThreads: [SavedConversation] {
        library.threads.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
    }

    private var canOpenSelection: Bool {
        guard let selected, library.providerHome != nil else { return false }
        return filteredThreads.contains { $0.id == selected }
    }

    private var isCurrent: Bool {
        guard canOpenSelection, let selected, let codexHome = library.providerHome else { return false }
        return controller.isCurrentConversation(threadID: selected, codexHome: codexHome)
    }

    var body: some View {
        let available = ConsoleSheetLayout.size(on: NSScreen.main?.visibleFrame.size)
        VStack(spacing: 18) {
            HStack {
                Text("Conversations").font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack(alignment: .top, spacing: 16) {
                conversationList.frame(width: min(265, available.width * 0.34))
                Divider()
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if library.loading { WorkspaceLoading(selected == nil ? "Loading conversations…" : "Loading conversation…") }
            if let error = library.error {
                HStack {
                    AstraLabel(error, icon: "circle-alert").textSelection(.enabled)
                    Spacer()
                    Button("Try again") {
                        Task {
                            if let selected, canOpenSelection { await library.read(selected) }
                            else { await library.open(home) }
                        }
                    }.disabled(library.loading)
                }
            }
            Divider()
            HStack {
                if let blocked, !isCurrent { Text(blocked).foregroundStyle(AstraStyle.muted) }
                Spacer()
                if isCurrent {
                    Button("Open Current Chat", action: closeToChat).keyboardShortcut(.defaultAction)
                        .buttonStyle(AstraButtonStyle(primary: true))
                } else if controller.managedConversation == nil && !controller.status.canStart && controller.primaryProvider == .codex {
                    Button("Open Console") { console = true }
                } else {
                    Button("Resume in Console") { selectConversation(inChat: false) }
                        .disabled(!canOpenSelection || blocked != nil)
                    Button("Resume in Chat") { selectConversation(inChat: true) }
                        .buttonStyle(AstraButtonStyle(primary: true))
                        .disabled(!canOpenSelection || blocked != nil)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: min(834, available.width), height: min(560, available.height))
        .buttonStyle(AstraButtonStyle())
        .astraPanel()
        .task { await library.open(home) }
        .task(id: selected) { if let selected { await library.read(selected) } }
        .onDisappear { library.close() }
        .sheet(isPresented: $console) { EmbeddedConsole(controller: controller, existingOnly: true) }
        .sheet(isPresented: Binding(presenting: $resumeConfirmation)) {
            if let request = resumeConfirmation {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Resume this conversation?").font(.system(size: 18, weight: .semibold))
                    Text("The current Codex conversation stays in history. Multplx will end its idle session and resume the selected conversation.")
                        .fixedSize(horizontal: false, vertical: true).foregroundStyle(AstraStyle.muted)
                    HStack {
                        Spacer()
                        Button("Cancel") { resumeConfirmation = nil }.keyboardShortcut(.cancelAction)
                        Button("Resume Conversation") {
                            guard blocked == nil, selected == request.threadID, canOpenSelection else { return }
                            resumeConfirmation = nil
                            controller.resume(threadID: request.threadID, codexHome: request.codexHome,
                                              managedCodex: request.inChat, replacing: request.current)
                            closeToChat()
                        }
                        .buttonStyle(AstraButtonStyle(primary: true)).disabled(blocked != nil)
                    }
                }.padding(24).frame(width: 423).buttonStyle(AstraButtonStyle()).astraPanel()
            }
        }
    }

    private var conversationList: some View {
        VStack(alignment: .leading, spacing: 12) {
            TaskSearchField(prompt: "Search conversations", text: $search, id: "history-search")
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filteredThreads) { thread in
                            Button { selected = thread.id } label: {
                                HStack(spacing: 10) {
                                    AstraIcon("message-square")
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: thread.title).lineLimit(2)
                                        Text(thread.date.formatted()).font(.system(size: 12))
                                            .foregroundStyle(AstraStyle.muted)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(10).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).astraSelection(selected == thread.id)
                            .accessibilityAddTraits(selected == thread.id ? .isSelected : [])
                            .accessibilityIdentifier("history-thread-" + thread.id)
                            .help(thread.title)
                        }
                    }
                }
                .onMoveCommand { direction in
                    let items = filteredThreads
                    guard !items.isEmpty, direction == .down || direction == .up else { return }
                    let index = items.firstIndex { $0.id == selected } ?? (direction == .down ? -1 : items.count)
                    let next = max(0, min(items.count - 1, index + (direction == .down ? 1 : -1)))
                    selected = items[next].id
                    reader.scrollTo(items[next].id)
                }
            }
        }
    }

    @ViewBuilder private var preview: some View {
        if let thread = filteredThreads.first(where: { $0.id == selected }) {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: thread.title).font(.system(size: 17, weight: .semibold)).lineLimit(2)
                Text(isCurrent ? "Current conversation" : thread.date.formatted())
                    .font(.system(size: 12)).foregroundStyle(AstraStyle.muted)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ChatMessageRows(messages: library.messages)
                    }.chatConversationColumn(inset: 0).padding(.vertical, 8)
                }.id(selected)
            }
        } else if !library.loading {
            VStack(spacing: 12) {
                AstraIcon("history", size: 25)
                Text(filteredThreads.isEmpty ? (search.isEmpty ? "No saved conversations" : "No matching conversations") : "Codex history")
                    .font(.system(size: 17, weight: .semibold))
                if !filteredThreads.isEmpty {
                    Text("Select a conversation to read or resume it.").foregroundStyle(AstraStyle.muted)
                }
            }
        }
    }

    private func selectConversation(inChat: Bool) {
        guard blocked == nil, canOpenSelection, let selected, let codexHome = library.providerHome else { return }
        if let current = controller.managedConversation {
            resumeConfirmation = ResumeRequest(threadID: selected, codexHome: codexHome, inChat: inChat, current: current)
        } else {
            controller.resume(threadID: selected, codexHome: codexHome, managedCodex: inChat)
            closeToChat()
        }
    }

    private func closeToChat() {
        revealChat()
        dismiss()
    }
}

struct ProviderHistory: View {
    let provider: ChatHarness
    @ObservedObject var controller: ChatController
    let hasDraft: Bool
    let revealChat: () -> Void
    @State private var console = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AstraLabel("\(provider.displayName) conversations", icon: "history").font(.system(size: 18, weight: .semibold))
            if hasDraft {
                Text(MessageComposer.draftChangeMessage)
            } else if controller.status.canStart {
                Text("Choose a saved conversation in the \(provider.displayName) console.")
            } else {
                Text("Finish and exit the active session before opening the provider’s saved conversations.")
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                if controller.status.canStart {
                    Button("Resume Conversation") {
                        controller.resume(provider: provider)
                        revealChat()
                        dismiss()
                    }.buttonStyle(AstraButtonStyle(primary: true)).keyboardShortcut(.defaultAction).disabled(hasDraft)
                } else if controller.primaryProvider == provider {
                    Button("Open Console") { console = true }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Back to Chat") {
                        revealChat()
                        dismiss()
                    }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24).frame(width: 430).buttonStyle(AstraButtonStyle()).astraPanel()
        .sheet(isPresented: $console) { EmbeddedConsole(controller: controller, existingOnly: true) }
    }
}
