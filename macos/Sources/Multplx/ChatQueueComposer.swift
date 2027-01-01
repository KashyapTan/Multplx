import SwiftUI

struct ChatQueueComposer: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent?
    let canSend: Bool
    let onDraftStateChanged: (Bool) -> Void
    let compact: Bool
    let inChatModal: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    private let stopTarget: NativeTarget?
    private let dismissDockedSideChat: (() -> Void)?
    @State private var stopping: NativeTarget?
    @State private var stopFailure: (target: NativeTarget, message: String)?
    @AppStorage private var busyMode: String

    init(controller: ChatController, agent: NativeAgent?, canSend: Bool,
         onDraftStateChanged: @escaping (Bool) -> Void, compact: Bool = false, stopTarget: NativeTarget? = nil,
         inChatModal: Bool = false, dismissDockedSideChat: (() -> Void)? = nil) {
        self.controller = controller
        self.agent = agent
        self.canSend = canSend
        self.onDraftStateChanged = onDraftStateChanged
        self.compact = compact
        self.stopTarget = stopTarget
        self.inChatModal = inChatModal
        self.dismissDockedSideChat = dismissDockedSideChat
        let key = agent.map { BusyFollowUp.preferenceKey(for: $0.target) } ?? "busyFollowUp"
        _busyMode = AppStorage(wrappedValue: "queue", key)
    }

    // Stop stays available when quota prevents new submissions. Recheck
    // the captured turn even if a shortcut is delivered after a refresh.
    private var turnStop: ComposerStop? {
        guard let agent, agent.canInterrupt, !agent.paused, !agent.archived,
              controller.hasLiveSnapshot, controller.agent(for: agent.target)?.target == agent.target else { return nil }
        let target = agent.target
        if compact {
            guard stopTarget == target, target.taskID == "main", controller.main?.target == target,
                  agent.hasActiveTurn else { return nil }
        }
        // An in-flight Stop or follow-up can temporarily lock writes. Keep
        // the square in place until the host actually changes turn state.
        let interruptible = !compact || target.turnID?.isEmpty == false
        let available = interruptible && controller.canDisplayStop(target) && stopping != target
        return ComposerStop(target: target, enabled: available) {
            guard available, stopping != target, controller.canDisplayStop(target),
                  let live = controller.agent(for: target), live.target == target, !live.paused,
                  !compact || controller.main?.target == target else { return }
            stopping = target
            stopFailure = nil
            Task {
                defer { if stopping == target { stopping = nil } }
                do {
                    try await controller.stop(target)
                } catch {
                    if stopping == target { stopFailure = (target, error.localizedDescription) }
                }
            }
        }
    }

    @ViewBuilder private var activity: some View {
        let primaryVisible = enabled && inChatModal && !compact && agent?.target.taskID == "main"
            && controller.main?.target == agent?.target
        let active = agent?.hasActiveTurn == true && controller.hasLiveSnapshot
        if ChatActivityIndicator.shouldShow(active: active, primaryVisible: primaryVisible, reduceMotion: reduceMotion) {
            ChatActivityIndicator().frame(maxWidth: .infinity)
        } else if active && primaryVisible && reduceMotion {
            Text("Orchestrator is working").font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("chat-working-static")
        }
    }

    var body: some View {
        let drafts = controller.drafts.drafts(for: agent?.target)
        let recovering = agent.flatMap { controller.host?.isRecovering($0.target) } ?? false
        // A held edit belongs to the full transcript. Closing it leaves the
        // ordinary home draft available, without silently saving the edit.
        let message = compact ? drafts.draft : drafts.current
        let editing = drafts.edit === message
        let held = editing ? agent?.queue.first { $0.id == drafts.heldID && $0.held && $0.userEditable } : nil
        let active = agent?.canInterrupt == true
        let mode = BusyFollowUp.effectiveMode(for: agent, preference: busyMode)
        let hint = active && !editing ? BusyFollowUp.help(for: agent, preference: busyMode) : nil
        let label = editing ? "Save edit" : active ? BusyFollowUp.title(for: mode) : "Send"
        let main = agent?.target.taskID == "main" || agent == nil
        let side = agent?.role == "side_chat"
        let prepare = !main && !compact && !editing && controller.hasLiveSnapshot
            ? ThreadSuggestions.preparationTarget(agent, snapshot: controller.snapshot) : nil
        let key = agent.flatMap { agent -> ThreadSuggestions.Key? in
            guard main || !compact, !editing, canSend, controller.hasLiveSnapshot,
                  let snapshot = controller.snapshot else { return nil }
            return ThreadSuggestions.Key(agent, snapshot: snapshot)
        }
        let cancel: (() -> Void)? = held.map { item in
            { QueueChange.cancel.perform(item, for: agent, controller: controller, drafts: drafts) }
        }

        let onQueue: ((String, [ChatAttachment]) throws -> Void)? = editing ? nil : { text, files in
            guard let target = agent?.target, !drafts.managing, drafts.draft === message,
                  compact || drafts.edit == nil, canSend else { throw NativeHostError.stale }
            try controller.enqueue(text, attachments: files, target: target, mode: mode, from: message)
        }
        VStack(alignment: .leading, spacing: 6) {
            if let agent, let prior = controller.drafts.previousDrafts(for: agent.target) {
                PreviousChatDrafts(controller: controller, agent: agent, prior: prior)
            }
            if let stopping, stopping == agent?.target {
                Text("Stopping turn…").accessibilityIdentifier("chat-stop-pending")
            }
            if let failure = stopFailure, failure.target == agent?.target {
                Text(verbatim: failure.message).foregroundStyle(.orange).textSelection(.enabled)
                    .accessibilityIdentifier("chat-stop-error")
            }
            if let issue = drafts.storageProblem {
                Text(issue).foregroundStyle(.orange).textSelection(.enabled)
            }
            activity
            MessageComposer(
                placeholder: editing ? "Edit queued message" : main ? "Message the orchestrator"
                    : side ? "Ask a follow-up" : "Message \(agent?.name ?? "agent")",
                editorID: main ? "chat-composer" : side ? "side-chat-composer" : "worker-composer",
                sendLabel: label, sendHelp: hint, focusOnAppear: true, onEscape: cancel,
                // A newly mounted follow-up can receive Escape before the
                // header shortcut updates. Held edits keep their own action.
                onFocusedEscape: side ? (editing ? cancel : dismissDockedSideChat) : nil, stop: turnStop,
                canSend: { _, _ in
                    guard let agent, !drafts.managing, (compact ? drafts.draft : drafts.current) === message,
                          controller.agent(for: agent.target)?.target == agent.target else { return false }
                    if editing {
                        return agent.sideSourceUnavailable != true && held != nil &&
                            controller.canDisplayQueueManagement(agent.target)
                            && (agent.paused || controller.usageDeniedUntil(agent) == nil)
                    }
                    return canSend
                },
                retainedDraft: message, recipient: side ? nil : agent, sideChat: side ? agent : nil, compact: compact,
                threadSuggestions: controller.threadSuggestions,
                canSuggest: {
                    guard !editing, drafts.edit == nil, !drafts.managing, drafts.draft === message,
                          canSend, let agent else { return false }
                    return drafts.deliveries.isEmpty && ComposerPromptSuggestion.eligible(agent)
                },
                settingsWritable: !compact || (stopTarget != nil && stopTarget == agent?.target), onQueue: onQueue,
                onCheckDelivery: {
                    if let target = agent?.target { controller.checkDraftDelivery(message, for: target) }
                },
                onDraftStateChanged: onDraftStateChanged
            ) { text, files in
                guard let target = agent?.target, let id = message.deliveryID, !drafts.managing,
                      (compact ? drafts.draft : drafts.current) === message,
                      controller.agent(for: target)?.target == target else { throw NativeHostError.stale }
                if let issue = drafts.storageProblem { throw ChatFailure.unavailable(issue) }
                guard editing, let held, held.id == drafts.heldID else { throw NativeHostError.stale }
                try await controller.prepareChatAction(target)
                guard drafts.current === message, message.deliveryID == id,
                      held.id == drafts.heldID, !drafts.managing else { throw NativeHostError.stale }
                drafts.endOperation(for: target)
                try await controller.edit(held, target: target, text: text, attachments: files, id: id,
                                          chatReferences: message.chatReferences)
                drafts.finishEditing(held.id)
            }
            // A separate AppKit editor and undo history for each message.
            .id(ObjectIdentifier(message))
            .disabled(recovering || (drafts.managing && editing))
            .task(id: prepare) {
                guard let prepare, let host = controller.host else { return }
                await controller.threadSuggestions.prepare(prepare, host: host)
            }
            .task(id: key) {
                guard let key, let host = controller.host else { return }
                await controller.threadSuggestions.load(key, host: host)
            }
        }
        .font(.astra(.callout))
    }
}

private extension NativeQueueItem {
    // The host rotates the mutation token on hold/edit. Keep the row stable.
    var presentationID: String { clientMessageID.map { "client:" + $0 } ?? "queue:" + id }
}

/// Only the writable, scoped transcript can expose queue operations.
struct ChatPendingMessages: View {
    @Environment(\.sideChatPresented) private var sideChatPresented
    @Environment(\.openModelSettings) private var openModelSettings
    @ObservedObject var controller: ChatController
    let agent: NativeAgent

    var body: some View {
        let drafts = controller.drafts.drafts(for: agent.target)
        let allowed = controller.canDisplayQueueManagement(agent.target) && !drafts.managing &&
            !drafts.draft.busy && !drafts.current.busy && drafts.edit?.deliveryID == nil
        VStack(alignment: .leading, spacing: 6) {
            if !agent.queue.isEmpty {
                queue(agent, drafts: drafts, allowed: allowed)
            }
            if let id = drafts.heldID {
                if let index = agent.queue.firstIndex(where: { $0.id == id && $0.held && $0.userEditable }) {
                    HStack {
                        Text("Editing #\(index + 1) · Return keeps its place")
                        Spacer()
                        Button("Cancel edit") {
                            QueueChange.cancel.perform(agent.queue[index], for: agent, controller: controller, drafts: drafts)
                        }
                        .keyboardShortcut(sideChatPresented ? nil : .cancelAction)
                        .accessibilityIdentifier("queue-cancel")
                        .disabled(!allowed)
                    }
                } else if !drafts.current.sending && !drafts.managing {
                    HStack {
                        Text("This item changed or left the queue. Copy any edits you want to keep.")
                        Button("Discard local edit") { drafts.finishEditing(id) }.disabled(!allowed)
                    }
                }
            } else if !drafts.alternates.isEmpty {
                Button("Switch saved drafts") { drafts.switchDraft() }
                    .disabled(drafts.draft.busy || drafts.managing)
            }
            if let operation = drafts.operation {
                Text(operation).foregroundStyle(.secondary).accessibilityIdentifier("queue-pending")
            }
            if let problem = drafts.queueFailure ?? drafts.problem {
                Text(problem).foregroundStyle(.orange).textSelection(.enabled)
                    .accessibilityIdentifier("queue-error")
            }
        }
        .font(.astra(.callout))
        .onChange(of: agent.queue.isEmpty) { _, empty in
            if empty { drafts.expanded = false }
        }
    }

    @ViewBuilder private func attachments(skill: String?, total: Int) -> some View {
        if let skill {
            AstraLabel(skill, icon: "skill")
                .font(.astra(.caption)).lineLimit(1).frame(maxWidth: 120)
                .accessibilityLabel("Skill \(skill)")
        }
        let files = total - (skill == nil ? 0 : 1)
        if files > 0 {
            AstraLabel("\(files)", icon: "paperclip")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(files == 1 ? "1 file" : "\(files) files")
        }
    }

    private func queue(_ agent: NativeAgent, drafts: ChatDrafts, allowed: Bool) -> some View {
        let held = agent.queue.filter(\.held).count
        return VStack(alignment: .leading, spacing: 5) {
            Button {
                drafts.expanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    AstraIcon(drafts.expanded ? "chevron-down" : "chevron-right", size: 12)
                    Text("Queued · \(agent.queue.count)").fontWeight(.medium)
                    if held > 0 { Text("· \(held) held for editing").foregroundStyle(.secondary) }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .astraButtonStyle(.plain)
            .astraSelection(false)
            .help(drafts.expanded ? "Hide queued messages" : "Show queued messages")
            .accessibilityValue(drafts.expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("queue-toggle")
            if agent.paused {
                Text("Queued messages are saved on this Mac. They have not been sent.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("queue-saved-local")
                if agent.provider == "cursor", agent.reason?.contains("workspace trust") == true {
                    if let openModelSettings {
                        Button("Review Cursor workspace trust") { openModelSettings() }
                            .accessibilityIdentifier("queue-cursor-trust")
                    } else {
                        Text("Open Models and review Workspace trust under Cursor.")
                    }
                }
            }
            if drafts.expanded {
                AstraScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(agent.queue.enumerated()), id: \.element.presentationID) { index, item in
                            HStack(spacing: 8) {
                                Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                                let label = item.userEditable ? ComposerSecretReference.contents(item.text).label : item.text
                                Text(verbatim: label).lineLimit(1).help(label)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                let chats = agent.references(for: item.clientMessageID)
                                if !chats.isEmpty {
                                    AstraLabel("\(chats.count)", icon: "messages-square")
                                        .help(chats.map(\.title).joined(separator: ", "))
                                        .accessibilityLabel("Referenced chats " + chats.map(\.title).joined(separator: ", "))
                                }
                                let skill = item.attachments.first(where: ChatAttachment.isSkillReference)
                                attachments(skill: skill.map { ChatAttachment(reference: $0).name },
                                            total: item.attachments.count)
                                if item.userEditable {
                                    if drafts.heldID == item.id {
                                        Text("Editing").foregroundStyle(.secondary)
                                    } else if agent.sideSourceUnavailable != true {
                                        Button {
                                            QueueChange.hold.perform(item, for: agent, controller: controller, drafts: drafts)
                                        } label: {
                                            if item.held { Text("Resume edit") }
                                            else { AstraIcon("pencil", size: 14).frame(width: 28) }
                                        }
                                        .disabled(!allowed || drafts.edit != nil)
                                        .help(item.held ? "Resume editing message \(index + 1)" : "Edit message \(index + 1)")
                                        .accessibilityLabel("Edit message \(index + 1)")
                                        .accessibilityIdentifier("queue-edit-\(index + 1)")
                                    }
                                    Button(role: .destructive) {
                                        QueueChange.delete.perform(item, for: agent, controller: controller, drafts: drafts)
                                    } label: {
                                        AstraIcon("trash", size: 14).frame(width: 34)
                                    }
                                    .disabled(!allowed)
                                    .help("Delete message \(index + 1)")
                                    .accessibilityLabel("Delete message \(index + 1)")
                                    .accessibilityIdentifier("queue-delete-\(index + 1)")
                                } else {
                                    Text(item.routed == true ? "Routed" : "Read-only").foregroundStyle(.secondary)
                                }
                            }
                            .frame(height: 28)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: CGFloat(min(agent.queue.count, 4) * 32))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(AstraStyle.rail, in: RoundedRectangle(cornerRadius: 10))
    }
}

@MainActor private enum QueueChange {
    case hold, cancel, delete

    func perform(_ item: NativeQueueItem, for agent: NativeAgent?, controller: ChatController, drafts: ChatDrafts) {
        guard item.userEditable, let target = agent?.target, controller.canDisplayQueueManagement(target),
              controller.drafts.drafts(for: target) === drafts,
              !drafts.managing, !drafts.draft.busy, !drafts.current.busy, drafts.edit?.deliveryID == nil else { return }
        if self == .cancel && drafts.heldID != item.id { return }
        if self == .hold && drafts.edit != nil { return }
        let operation = switch self {
        case .hold: "Holding message for editing…"
        case .cancel: "Cancelling edit…"
        case .delete: "Removing queued message…"
        }
        drafts.beginOperation(operation, for: target)
        Task {
            do {
                try await controller.prepareChatAction(target)
                guard controller.canManageQueue(target), controller.drafts.drafts(for: target) === drafts,
                      controller.agent(for: target)?.queue.contains(item) == true,
                      !drafts.draft.busy, !drafts.current.busy, drafts.edit?.deliveryID == nil,
                      self != .cancel || drafts.heldID == item.id,
                      self != .hold || drafts.edit == nil else { throw NativeHostError.stale }
                switch self {
                case .hold:
                    let result = try await controller.hold(item, target: target)
                    guard result.held, let current = controller.agent(for: target), current.queue.contains(result) else {
                        throw NativeHostError.stale
                    }
                    drafts.beginEditing(result, chatReferences: current.references(for: result.clientMessageID))
                case .cancel:
                    try await controller.cancelEdit(item, target: target)
                    if controller.agent(for: target) != nil { drafts.finishEditing(item.id) }
                case .delete:
                    try await controller.delete(item, target: target)
                    if controller.agent(for: target) != nil { drafts.finishEditing(item.id) }
                }
                drafts.endOperation(for: target)
            } catch {
                drafts.endOperation(for: target, failure: error.localizedDescription)
            }
        }
    }
}

/// Read-only review after a parent revision. This sheet never forwards a
/// draft or grants access to a different worker, attempt or generation.
private struct PreviousChatDrafts: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent
    let prior: ChatDrafts
    @State private var reviewing = false
    @Environment(FilePreviewNavigation.self) private var previews: FilePreviewNavigation?

    private var inputs: [MessageDraft] {
        [prior.draft] + prior.alternates + [prior.edit].compactMap { $0 }
    }

    var body: some View {
        Button("Review previous drafts") { reviewing = true }
            .accessibilityIdentifier("chat-previous-drafts")
            .sheet(isPresented: previews?.suspending($reviewing) ?? $reviewing) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Previous assignment").font(.astra(.headline))
                    Text("This assignment changed. Review any unsent text before copying it to a new draft.")
                        .foregroundStyle(.secondary)
                    AstraScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(inputs, id: \.selfID) { input in
                                if input.hasContent || input.unconfirmed {
                                    inputRow(input.text, files: input.attachments, chats: input.chatReferences)
                                    if input.deliveryID != nil {
                                        Button("Check delivery") {
                                            controller.checkDraftDelivery(input, for: agent.target, earlier: true)
                                        }
                                        .disabled(input.busy)
                                    }
                                    if let error = input.error { Text(error).foregroundStyle(.orange) }
                                }
                            }
                            ForEach(prior.deliveries) { delivery in
                                inputRow(delivery.text, files: delivery.attachments, chats: delivery.chatReferences)
                                if let detail = delivery.detail { Text(detail).foregroundStyle(.orange) }
                                if delivery.state == .failed {
                                    Button("Remove failed message", role: .destructive) {
                                        guard prior.deliveries.contains(where: {
                                            $0.id == delivery.id && $0.state == .failed
                                        }) else { return }
                                        prior.discardDelivery(delivery.id)
                                    }
                                } else {
                                    Button(delivery.state == .checking ? "Checking…" : "Check delivery") {
                                        controller.checkDelivery(delivery.row(in: agent), for: agent, earlier: true)
                                    }
                                    .disabled([.pending, .sending, .checking].contains(delivery.state))
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button("Done") { reviewing = false }.keyboardShortcut(.cancelAction)
                }
                .font(.astra(.body))
                .frame(width: 430, height: 320)
                .padding(20)
                .astraPanel()
                .astraModalClose { reviewing = false }
            }
    }

    private func inputRow(_ text: String, files: [ChatAttachment], chats: [ChatReference]) -> some View {
        VStack(alignment: .leading) {
            Divider()
            if !text.isEmpty { Text(verbatim: ComposerSecretReference.contents(text).label).textSelection(.enabled) }
            if !files.isEmpty || !chats.isEmpty { AttachmentRow(attachments: files, chats: chats) }
        }
    }
}

private extension MessageDraft {
    var selfID: ObjectIdentifier { ObjectIdentifier(self) }
}
