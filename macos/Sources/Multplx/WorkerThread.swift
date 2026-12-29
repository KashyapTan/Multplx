import SwiftUI

extension NativeTarget {
    var isWorkerThread: Bool { taskID == conversationID && conversationID.hasPrefix("thread-") }
}

extension NativeAgent {
    var isIndividual: Bool { role == "worker" && parentID == nil && target.isWorkerThread }

    var canChooseThreadProvider: Bool {
        isIndividual && messages.isEmpty && !historyTruncated && queue.isEmpty &&
            target.sessionID == nil && target.turnID == nil && state == "idle" &&
            !paused && !archived && hasPendingEffects != true
    }

    /// A preference change before the first message keeps the same editor.
    /// Once a turn starts, only the ordinary handoff path can change providers.
    func changedThreadProvider(from previous: NativeAgent) -> Bool {
        guard previous.canChooseThreadProvider, canChooseThreadProvider,
              previous.target == target, previous.projectID == projectID, previous.provider != provider,
              let old = previous.preferences, let next = preferences else { return false }
        return old.providers?.contains(provider) == true && next.revision > old.revision
    }
}

/// This operation only creates a conversation. The composer owns the first Send.
struct WorkerThreadIntent: Encodable, Sendable, Equatable {
    let target: NativeTarget
    let expectedWorkspaceSessionID: String
    let projectID: String?

    init?(_ state: NativeHostSnapshot?) {
        guard let state, let main = state.main, let session = state.workspaceSessionID,
              !main.archived, !state.readOnly, state.validSessionDirectory else { return nil }
        target = main.target
        expectedWorkspaceSessionID = session
        projectID = main.projectID
    }
}

@MainActor @Observable final class WorkerThreadCreation {
    private(set) var pending = false

    /// Check the initiating editor both before the write and after publication.
    /// A late reply may add a thread, but must never replace another selection.
    func open(_ intent: WorkerThreadIntent, in workspace: Workspace,
              from selection: GraphAgentSelection?) async throws -> NativeTarget? {
        guard !pending else { return nil }
        pending = true
        defer { pending = false }
        let host = workspace.host
        let chat = workspace.chat
        let route = workspace.chatSelection.routeID
        func stillWanted() -> Bool {
            !Task.isCancelled && workspace.displayedSessionID == intent.expectedWorkspaceSessionID &&
                workspace.chatSelection.routeID == route && workspace.canStartThread(from: selection)
        }
        guard let before = await host.readySnapshot(for: intent.target), stillWanted(),
              WorkerThreadIntent(before) == intent, let portfolio = workspace.store.snapshot,
              portfolio.primary?.nativeTarget == intent.target else { throw NativeHostError.stale }
        let source = selection?.node.hostAgent?.target ?? intent.target
        let editor = chat.displayedAgent(for: source)?.target ?? source
        guard !chat.drafts.hasInput(for: editor) || chat.drafts.canLeave(editor) else {
            throw WorkspaceFailure("Check that the current draft is saved before starting a new thread.")
        }

        let id = UUID().uuidString
        let receipt: NativeReceipt
        let unconfirmed = ChatFailure.uncertain("Thread creation unconfirmed. Check the thread list before trying again.")
        do {
            receipt = try await host.request("create_worker_thread", intent, id: id)
        } catch {
            if MutationOutcome.afterDispatch(error) == .uncertain { throw unconfirmed }
            throw error
        }
        guard receipt.status == "saved" else { throw WorkspaceFailure(receipt.message) }
        guard stillWanted() else { return nil }
        guard let current = host.snapshot, current.ownerID == before.ownerID, current.homeID == before.homeID,
              current.workspaceSessionID == intent.expectedWorkspaceSessionID, current.validSessionDirectory,
              current.cursor >= receipt.cursor, receipt.cursor > before.cursor,
              receipt.id == id, receipt.message == "thread-" + id,
              !before.agents.contains(where: { $0.id == receipt.message }),
              let thread = current.agents.first(where: { $0.id == receipt.message }),
              thread.isIndividual, !thread.archived, thread.target.ownerID == current.ownerID,
              thread.projectID == intent.projectID else { throw unconfirmed }
        let opened: Bool
        if let selection {
            opened = workspace.openThread(thread.target, from: selection, in: portfolio)
        } else {
            opened = workspace.showAgent(thread.target)
        }
        guard opened else {
            throw WorkspaceFailure("Thread created. Check your saved draft, then open the thread from the sidebar.")
        }
        return thread.target
    }
}

extension Workspace {
    func canStartThread(from selection: GraphAgentSelection?) -> Bool {
        guard !demo, home == host.home, setupHomeID == nil, !findingAgent, displayedSessionID != nil,
              store.hasLiveProjection, !chat.workspaceSelection.switching else { return false }
        if let selection { return sheet?.agent === selection }
        return sheet == nil
    }
}

struct NewThreadButton<Label: View>: View {
    let workspace: Workspace
    let selection: GraphAgentSelection?
    var onOpen: (NativeTarget) -> Void = { _ in }
    @ViewBuilder let label: () -> Label
    @State private var failure: String?

    var body: some View {
        let creation = workspace.chat.threadCreation
        let session = workspace.displayedSessionID
        Button {
            if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 { return }
            guard !creation.pending, session == workspace.displayedSessionID,
                  workspace.canStartThread(from: selection),
                  let intent = WorkerThreadIntent(workspace.host.snapshot) else { return }
            Task {
                do {
                    if let target = try await creation.open(intent, in: workspace, from: selection) {
                        onOpen(target)
                    }
                } catch {
                    guard workspace.sheet?.agent === selection, workspace.displayedSessionID == session else { return }
                    failure = error.localizedDescription
                }
            }
        } label: { label() }
        .accessibilityLabel("New Thread")
        .help(creation.pending ? "Creating thread…" : "New Thread")
        .disabled(creation.pending || !workspace.canStartThread(from: selection))
        .astraAlert("Couldn’t open a new thread", isPresented: Binding(presenting: $failure),
                    presenting: failure) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(verbatim: message)
        }
    }
}
