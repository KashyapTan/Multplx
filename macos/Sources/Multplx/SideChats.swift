import Foundation
import Observation

extension Workspace {
    func canOpenSideChat(for scope: AgentWorkspaceScope) -> Bool {
        guard host.home.path == scope.snapshot.home, sheet?.agent?.node.id == scope.node.id,
              scope.matches(host.snapshot), !scope.readOnly, !scope.agent.archived,
              !scope.agent.awaitingModel, !chat.workspaceSelection.switching else { return false }
        return host.hasLiveSnapshot && host.snapshot?.readOnly == false
    }

    @discardableResult
    func openSideChat(for scope: AgentWorkspaceScope, selection: String?) -> Bool {
        guard canOpenSideChat(for: scope), let snapshot = host.snapshot else { return false }
        chat.sideChats.open(scope.target, in: snapshot, selection: selection)
        return true
    }
}

/// A local draft has no provider target. Its UUID identifies the first Send
/// and lets the resulting projection replace only that draft, even when a
/// different chat is selected before the receipt arrives.
@Observable @MainActor final class SideChats {
    struct Source: Hashable {
        let session: String?
        let assignment: ChatDraftKey

        init(_ target: NativeTarget, in snapshot: NativeHostSnapshot) {
            session = snapshot.workspaceSessionID
            assignment = ChatDraftKey(target)
        }

        func history(in snapshot: NativeHostSnapshot) -> [NativeAgent] {
            guard session == snapshot.workspaceSessionID,
                  snapshot.agents.contains(where: { ChatDraftKey($0.target) == assignment }) else { return [] }
            return snapshot.sideChats.filter { $0.parentID == assignment.conversation }
        }
    }

    struct Draft: Identifiable {
        let id = UUID().uuidString
        let message = MessageDraft()
        var conversationID: String { "side-" + id }
    }

    private(set) var selected = [Source: String]()
    private(set) var drafts = [Source: [Draft]]()
    private var pending = Set<String>()
    var writing: Bool { !pending.isEmpty }

    static func quote(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { "> " + $0 }.joined(separator: "\n") + "\n\n"
    }

    func open(_ target: NativeTarget, in snapshot: NativeHostSnapshot, selection: String?) {
        let source = Source(target, in: snapshot)
        if selection == nil {
            if let current = selected[source], drafts[source]?.contains(where: {
                $0.conversationID == current && $0.message.hasContent
            }) == true { return }
            let history = source.history(in: snapshot)
            if let agent = history.first(where: { $0.id == selected[source] }) ?? history.last {
                select(agent.id, for: source)
                return
            }
        }
        new(for: source, selection: selection)
    }

    func new(for source: Source, selection: String? = nil) {
        let draft = Draft()
        if let selection { draft.message.text = Self.quote(selection) }
        select(draft.conversationID, for: source)
        drafts[source, default: []].append(draft)
    }

    func select(_ id: String, for source: Source) {
        drafts[source]?.removeAll { !$0.message.hasContent && !$0.message.busy && $0.conversationID != id }
        selected[source] = id
    }

    func reconcile(_ snapshot: NativeHostSnapshot) {
        for source in drafts.keys where source.session == snapshot.workspaceSessionID {
            let history = source.history(in: snapshot)
            guard !history.isEmpty else { continue }
            drafts[source]?.removeAll { draft in history.contains { $0.id == draft.conversationID } }
        }
    }

    func start(_ draft: Draft, for source: Source, parent: NativeTarget, chat: ChatController) async {
        struct Start: Encodable {
            let target: NativeTarget
            let text: String
        }
        let message = draft.message
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !message.busy, selected[source] == draft.conversationID,
              drafts[source]?.contains(where: { $0.message === message }) == true else { return }
        let checking = message.unconfirmed
        message.sending = true
        message.error = nil
        pending.insert(draft.id)
        defer {
            pending.remove(draft.id)
            message.sending = false
        }
        do {
            guard let host = chat.host, !chat.workspaceSelection.switching,
                  let before = host.snapshot, Source(parent, in: before) == source,
                  let original = before.agents.first(where: { $0.target == parent }),
                  let current = await host.readySnapshot(for: parent), !current.readOnly,
                  Source(parent, in: current) == source,
                  let agent = current.agents.first(where: { $0.target == parent }),
                  agent.provider == original.provider, agent.preferences == original.preferences,
                  !chat.workspaceSelection.switching else { throw NativeHostError.stale }
            if checking {
                let query = ChatController.Inspection(target: parent, requestID: draft.id)
                let receipt: NativeReceipt = try await host.request("inspect_send", query)
                if receipt.status == "not_saved" { message.deliveryID = nil }
                else if receipt.status == "removed" {
                    drafts[source]?.removeAll { $0.id == draft.id }
                    if selected[source] == draft.conversationID { new(for: source) }
                }
                else if receipt.status != "saved" { throw NativeHostError.unresolved }
            } else {
                guard agent.allowsConversation, !agent.handoffPending, chat.providerReady(agent),
                      chat.usageDeniedUntil(agent) == nil,
                      let account = before.providers.first(where: { $0.id == agent.provider }),
                      let latest = current.providers.first(where: { $0.id == agent.provider }),
                      account.account == latest.account, account.version == latest.version,
                      account.authSource == latest.authSource else {
                    throw NativeHostError.stale
                }
                message.deliveryID = draft.id
                let receipt: NativeReceipt = try await host.request("start_side_chat", Start(target: parent, text: text), id: draft.id)
                guard receipt.status == "saved" else {
                    throw NativeHostError.unresolved
                }
            }
        } catch {
            if !checking, let failure = error as? NativeHostError,
               !["disconnected", "timeout", "invalid_frame", "uncertain", "unconfirmed", "storage", "conflict"].contains(failure.code) {
                message.deliveryID = nil
            }
            message.error = error.localizedDescription
        }
    }

    /// Never turn a stale tray action into input for a different assignment,
    /// a held queue edit, or a message awaiting delivery confirmation.
    func add(_ message: ChatMessage, from side: NativeTarget, to parent: NativeTarget,
             source: Source, chat: ChatController) throws {
        guard chat.hasLiveSnapshot, !chat.workspaceSelection.switching, let snapshot = chat.snapshot,
              !snapshot.readOnly, Source(parent, in: snapshot) == source,
              selected[source] == side.conversationID,
              let current = snapshot.agents.first(where: { $0.target == parent }), current.allowsConversation,
              let agent = source.history(in: snapshot).first(where: { $0.target == side }),
              message.role == .assistant, !message.text.isEmpty,
              chat.transcript(for: agent).contains(message) else { throw NativeHostError.stale }
        let drafts = chat.drafts.drafts(for: parent)
        let draft = drafts.draft
        guard !draft.busy, !draft.unconfirmed, !drafts.managing, drafts.edit == nil else {
            throw WorkspaceFailure("Finish the current draft action before adding this reply.")
        }
        draft.text += (draft.text.isEmpty ? "" : "\n\n") + Self.quote(message.text)
    }
}
