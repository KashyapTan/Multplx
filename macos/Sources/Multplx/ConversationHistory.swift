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
        VStack(spacing: 0) {
            HStack {
                Text("Conversations").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            HStack(spacing: 0) {
                VStack(alignment: .leading) {
                    TextField("Search Codex conversations", text: $search).textFieldStyle(.roundedBorder).padding(10)
                    List(selection: $selected) {
                        ForEach(filteredThreads) { thread in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(thread.title).lineLimit(2)
                                Text(thread.date.formatted()).font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 6).tag(thread.id)
                        }
                    }
                }.frame(width: 272)
                Divider()
                if selected == nil {
                    ContentUnavailableView("Codex history", systemImage: "clock.arrow.circlepath",
                        description: Text("Browse conversations saved in the Multplx runtime and home. Select one to read or resume it."))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            ChatMessageRows(messages: library.messages)
                        }.chatConversationColumn().padding(.vertical, 24)
                    }.id(selected)
                }
            }
            if library.loading { ProgressView().controlSize(.small).padding(6) }
            if let error = library.error { Text(error).textSelection(.enabled).padding(8) }
            Divider()
            HStack {
                if let blocked, !isCurrent { Text(blocked).foregroundStyle(.secondary) }
                Spacer()
                if isCurrent {
                    Button("Open Current Chat", action: closeToChat).keyboardShortcut(.defaultAction)
                } else if controller.managedConversation == nil && !controller.status.canStart && controller.primaryProvider == .codex {
                    Button("Open Console") { console = true }
                } else {
                    Button("Resume in Console") { selectConversation(inChat: false) }
                        .disabled(!canOpenSelection || blocked != nil)
                    Button("Resume in Chat") { selectConversation(inChat: true) }
                        .disabled(!canOpenSelection || blocked != nil)
                        .keyboardShortcut(.defaultAction)
                }
            }.padding()
        }.frame(width: 820, height: 560)
        .task { await library.open(home) }
        .task(id: selected) { if let selected { await library.read(selected) } }
        .onDisappear { library.close() }
        .sheet(isPresented: $console) { EmbeddedConsole(controller: controller, existingOnly: true) }
        .alert("Resume this conversation?", isPresented: Binding(presenting: $resumeConfirmation),
               presenting: resumeConfirmation) { request in
            Button("Resume Conversation") {
                guard !hasDraft else { return }
                controller.resume(threadID: request.threadID, codexHome: request.codexHome,
                                  managedCodex: request.inChat, replacing: request.current)
                closeToChat()
            }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("The current Codex conversation stays in history. Multplx will end its idle session and resume the selected conversation.")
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
            Text("\(provider.displayName) conversations").font(.title2.bold())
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
                    }.keyboardShortcut(.defaultAction).disabled(hasDraft)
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
        .padding(24).frame(width: 420)
        .sheet(isPresented: $console) { EmbeddedConsole(controller: controller, existingOnly: true) }
    }
}
