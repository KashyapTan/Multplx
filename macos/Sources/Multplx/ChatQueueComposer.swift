import SwiftUI

struct ChatQueueComposer: View {
    @Environment(Workspace.self) private var workspace: Workspace?
    @ObservedObject var controller: ChatController
    let agent: NativeAgent?
    let canSend: Bool
    let onDraftStateChanged: (Bool) -> Void
    @AppStorage("busyFollowUp") private var busyMode = "queue"

    var body: some View {
        let drafts = controller.drafts.drafts(for: agent?.target)
        let message = drafts.current
        let held = agent?.queue.first { $0.id == drafts.heldID && $0.held }
        let managing = agent.map { controller.canManageQueue($0.target) } == true
        let active = agent?.canInterrupt == true
        let mode = active && busyMode == "steer" ? "steer" : "queue"
        let label = drafts.edit != nil ? "Save edit" : active ? mode.capitalized : "Send"
        let main = agent?.target.taskID == "main" || agent == nil

        VStack(alignment: .leading, spacing: 8) {
            if let agent, !agent.queue.isEmpty {
                queue(agent, drafts: drafts, allowed: managing && !drafts.managing && !message.busy)
            }
            if let id = drafts.heldID {
                if let held, let index = agent?.queue.firstIndex(of: held) {
                    HStack {
                        Text("Editing #\(index + 1) · Return keeps its place")
                        Spacer()
                        Button("Cancel edit") { change(.cancel, held, drafts: drafts) }
                            .accessibilityIdentifier("queue-cancel")
                            .disabled(!managing || drafts.managing || message.busy)
                    }
                } else if !message.sending && !drafts.managing {
                    HStack {
                        Text("This item changed or left the queue. Copy any edits you want to keep.")
                        Button("Discard local edit") { drafts.finishEditing(id) }
                            .disabled(message.busy || !managing)
                    }
                }
            } else if !drafts.alternates.isEmpty {
                Button("Switch saved drafts") { drafts.switchDraft() }.disabled(message.busy || drafts.managing)
            }
            if let problem = drafts.storageProblem ?? drafts.problem {
                Text(problem).foregroundStyle(.orange).textSelection(.enabled)
                    .accessibilityIdentifier("queue-error")
            }
            if let agent, message.sending {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Pending · \(agent.name) · \(message.text)").lineLimit(1)
                    attachments(skill: message.attachments.first(where: \.isSkill)?.name,
                                total: message.attachments.count)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("composer-pending")
            } else if let agent, agent.paused || ["uncertain", "stopping"].contains(agent.state) {
                Text("Sending paused · Draft retained").foregroundStyle(.secondary)
            } else if active && held == nil {
                Text(mode == "steer"
                     ? "Steer stops this turn. The new turn starts here after the stop is verified."
                     : "Queue sends follow-ups in order after this turn.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("composer-mode")
            }

            MessageComposer(
                placeholder: drafts.edit != nil ? "Edit queued message" : main ? "Message the orchestrator"
                    : "Message \(agent?.name ?? "agent")",
                editorID: main ? "chat-composer" : "worker-composer",
                // A late first host snapshot can mount Chat while the user is
                // typing in the browser or a personal shell.
                sendLabel: label, focusOnAppear: workspace?.companionTools.visible != true,
                onEscape: held.map { item in { change(.cancel, item, drafts: drafts) } },
                layout: .primary,
                canSend: { _, _ in
                    guard !drafts.managing, drafts.current === message, agent != nil else { return false }
                    if drafts.edit != nil, let agent {
                        return held != nil && managing && (agent.paused || controller.usageDeniedUntil(agent) == nil)
                    }
                    return canSend
                },
                retainedDraft: message, onDraftStateChanged: onDraftStateChanged
            ) { text, files in
                guard let target = agent?.target, let id = message.deliveryID, drafts.current === message,
                      controller.agent(for: target)?.target == target, !drafts.managing else {
                    throw NativeHostError.stale
                }
                if let issue = drafts.storageProblem { throw ChatFailure.unavailable(issue) }
                drafts.problem = nil
                if let held {
                    guard held.id == drafts.heldID else { throw NativeHostError.stale }
                    try await controller.edit(held, target: target, text: text, attachments: files, id: id)
                    drafts.finishEditing(held.id)
                } else {
                    guard drafts.edit == nil else { throw NativeHostError.stale }
                    try await controller.send(text, attachments: files, target: target, mode: mode, id: id)
                }
            }
            // A separate AppKit editor and undo history for each message.
            .id(ObjectIdentifier(message))
            .disabled(drafts.managing)
        }
        .font(.callout)
        .onChange(of: agent?.queue.isEmpty) { _, empty in
            if empty == true { drafts.expanded = false }
        }
    }

    @ViewBuilder private func attachments(skill: String?, total: Int) -> some View {
        if let skill {
            Label(skill, systemImage: "book.closed")
                .font(.caption).lineLimit(1).frame(maxWidth: 120)
                .accessibilityLabel("Skill \(skill)")
        }
        let files = total - (skill == nil ? 0 : 1)
        if files > 0 { Label("\(files)", systemImage: "paperclip") }
    }

    private func queue(_ agent: NativeAgent, drafts: ChatDrafts, allowed: Bool) -> some View {
        let held = agent.queue.filter(\.held).count
        return VStack(alignment: .leading, spacing: 5) {
            Button {
                drafts.expanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: drafts.expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.bold()).frame(width: 12)
                    Text("Queued · \(agent.queue.count)").fontWeight(.medium)
                    if held > 0 { Text("· \(held) held for editing").foregroundStyle(.secondary) }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(drafts.expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("queue-toggle")
            if drafts.expanded {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(agent.queue.enumerated()), id: \.element.id) { index, item in
                            HStack(spacing: 8) {
                                Text("\(index + 1)").monospacedDigit().foregroundStyle(.secondary)
                                Text(verbatim: item.text).lineLimit(1).help(item.text)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                let skill = item.attachments.first(where: ChatAttachment.isSkillReference)
                                attachments(skill: skill.map { ChatAttachment(reference: $0).name },
                                            total: item.attachments.count)
                                if drafts.heldID == item.id {
                                    Text("Editing").foregroundStyle(.secondary)
                                } else {
                                    Button(item.held ? "Resume edit" : "Edit") { change(.hold, item, drafts: drafts) }
                                        .disabled(!allowed || drafts.edit != nil)
                                        .accessibilityLabel("Edit message \(index + 1)")
                                        .accessibilityIdentifier("queue-edit-\(index + 1)")
                                }
                                Button("Delete", role: .destructive) { change(.delete, item, drafts: drafts) }
                                    .disabled(!allowed)
                                    .accessibilityLabel("Delete message \(index + 1)")
                                    .accessibilityIdentifier("queue-delete-\(index + 1)")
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

    private enum Change { case hold, cancel, delete }

    private func change(_ action: Change, _ item: NativeQueueItem, drafts: ChatDrafts) {
        guard let target = agent?.target, controller.canManageQueue(target),
              !drafts.managing, !drafts.current.busy else { return }
        drafts.managing = true
        drafts.problem = nil
        Task {
            defer { drafts.managing = false }
            do {
                switch action {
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
