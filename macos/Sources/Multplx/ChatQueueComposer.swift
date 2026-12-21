import SwiftUI

struct ChatQueueComposer: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent?
    let canSend: Bool
    let onDraftStateChanged: (Bool) -> Void
    let compact: Bool
    private let stopTarget: NativeTarget?
    @State private var stopping: NativeTarget?
    @State private var stopFailure: (target: NativeTarget, message: String)?
    @AppStorage private var busyMode: String

    init(controller: ChatController, agent: NativeAgent?, canSend: Bool,
         onDraftStateChanged: @escaping (Bool) -> Void, compact: Bool = false, stopTarget: NativeTarget? = nil) {
        self.controller = controller
        self.agent = agent
        self.canSend = canSend
        self.onDraftStateChanged = onDraftStateChanged
        self.compact = compact
        self.stopTarget = stopTarget
        let key = agent.map { BusyFollowUp.preferenceKey(for: $0.target) } ?? "busyFollowUp"
        _busyMode = AppStorage(wrappedValue: "queue", key)
    }

    // Stop stays available when quota prevents new submissions. Recheck
    // the captured turn even if a shortcut is delivered after a refresh.
    private var homeStop: ComposerStop? {
        guard compact, let target = stopTarget, target == agent?.target,
              target.taskID == "main", target.turnID?.isEmpty == false,
              let current = controller.main, current.target == target, current.canInterrupt,
              !current.paused, controller.canDisplayQueue(target), stopping == nil else { return nil }
        return ComposerStop(target: target, enabled: controller.canManageQueue(target)) {
            guard stopping == nil, let main = controller.main, main.target == target,
                  main.canInterrupt, !main.paused, controller.canManageQueue(target) else { return }
            stopping = target
            stopFailure = nil
            Task {
                defer { stopping = nil }
                do {
                    try await controller.stop(target)
                } catch {
                    stopFailure = (target, error.localizedDescription)
                }
            }
        }
    }

    var body: some View {
        let drafts = controller.drafts.drafts(for: agent?.target)
        // A held edit belongs to the full transcript. Closing it leaves the
        // ordinary home draft available, without silently saving the edit.
        let message = compact ? drafts.draft : drafts.current
        let editing = drafts.edit === message
        let held = editing ? agent?.queue.first { $0.id == drafts.heldID && $0.held && $0.userEditable } : nil
        let active = agent?.canInterrupt == true
        let mode = active && busyMode == "steer" ? "steer" : "queue"
        let label = editing ? "Save edit" : active ? mode.capitalized : "Send"
        let main = agent?.target.taskID == "main" || agent == nil
        let cancel: (() -> Void)? = held.map { item in
            { QueueChange.cancel.perform(item, for: agent, controller: controller, drafts: drafts) }
        }

        VStack(alignment: .leading, spacing: 6) {
            if let failure = stopFailure, failure.target == agent?.target {
                Text(verbatim: failure.message).foregroundStyle(.orange).textSelection(.enabled)
                    .accessibilityIdentifier("chat-stop-error")
            }
            if let issue = drafts.storageProblem {
                Text(issue).foregroundStyle(.orange).textSelection(.enabled)
            }
            MessageComposer(
                placeholder: editing ? "Edit queued message" : main ? "Message the orchestrator"
                    : "Message \(agent?.name ?? "agent")",
                editorID: main ? "chat-composer" : "worker-composer",
                sendLabel: label, focusOnAppear: true, onEscape: cancel, stop: homeStop,
                canSend: { _, _ in
                    guard let agent, !drafts.managing, (compact ? drafts.draft : drafts.current) === message,
                          controller.agent(for: agent.target)?.target == agent.target else { return false }
                    if editing {
                        return held != nil && controller.canManageQueue(agent.target)
                            && (agent.paused || controller.usageDeniedUntil(agent) == nil)
                    }
                    return canSend
                },
                retainedDraft: message, recipient: agent, compact: compact, onDraftStateChanged: onDraftStateChanged
            ) { text, files in
                guard let target = agent?.target, let id = message.deliveryID, !drafts.managing,
                      (compact ? drafts.draft : drafts.current) === message,
                      controller.agent(for: target)?.target == target else { throw NativeHostError.stale }
                if let issue = drafts.storageProblem { throw ChatFailure.unavailable(issue) }
                if editing {
                    guard let held, held.id == drafts.heldID else { throw NativeHostError.stale }
                    drafts.problem = nil
                    try await controller.edit(held, target: target, text: text, attachments: files, id: id)
                    drafts.finishEditing(held.id)
                } else {
                    try await controller.send(text, attachments: files, target: target, mode: mode, id: id)
                }
            }
            // A separate AppKit editor and undo history for each message.
            .id(ObjectIdentifier(message))
            .disabled(drafts.managing)
        }
        .font(.callout)
    }
}

/// Only the writable, scoped transcript can expose queue operations.
struct ChatPendingMessages: View {
    @Environment(\.openModelSettings) private var openModelSettings
    @ObservedObject var controller: ChatController
    let agent: NativeAgent

    var body: some View {
        let drafts = controller.drafts.drafts(for: agent.target)
        let allowed = controller.canManageQueue(agent.target) && !drafts.managing &&
            !drafts.draft.busy && !drafts.current.busy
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
                        .keyboardShortcut(.cancelAction)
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
            if let problem = drafts.problem {
                Text(problem).foregroundStyle(.orange).textSelection(.enabled)
                    .accessibilityIdentifier("queue-error")
            }
        }
        .font(.callout)
        .onChange(of: agent.queue.isEmpty) { _, empty in
            if empty { drafts.expanded = false }
        }
    }

    @ViewBuilder private func attachments(skill: String?, total: Int) -> some View {
        if let skill {
            AstraLabel(skill, icon: "skill")
                .font(.caption).lineLimit(1).frame(maxWidth: 120)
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
            .buttonStyle(.plain)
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
                        ForEach(Array(agent.queue.enumerated()), id: \.element.id) { index, item in
                            HStack(spacing: 8) {
                                Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                                Text(verbatim: item.text).lineLimit(1).help(item.text)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                let skill = item.attachments.first(where: ChatAttachment.isSkillReference)
                                attachments(skill: skill.map { ChatAttachment(reference: $0).name },
                                            total: item.attachments.count)
                                if item.userEditable {
                                    if drafts.heldID == item.id {
                                        Text("Editing").foregroundStyle(.secondary)
                                    } else {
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
        guard item.userEditable, let target = agent?.target, controller.canManageQueue(target),
              controller.drafts.drafts(for: target) === drafts,
              !drafts.managing, !drafts.draft.busy, !drafts.current.busy else { return }
        if self == .cancel && drafts.heldID != item.id { return }
        if self == .hold && drafts.edit != nil { return }
        drafts.managing = true
        drafts.problem = nil
        Task {
            defer { drafts.managing = false }
            do {
                switch self {
                case .hold:
                    let result = try await controller.hold(item, target: target)
                    guard result.held, controller.agent(for: target)?.queue.contains(result) == true else {
                        throw NativeHostError.stale
                    }
                    drafts.beginEditing(result)
                case .cancel:
                    try await controller.cancelEdit(item, target: target)
                    drafts.finishEditing(item.id)
                case .delete:
                    try await controller.delete(item, target: target)
                    drafts.finishEditing(item.id)
                }
            } catch {
                drafts.problem = error.localizedDescription
            }
        }
    }
}
