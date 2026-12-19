import SwiftUI

extension Workspace {
    /// Settings is bound to the main conversation. Never append a skill to a
    /// previously visible worker or send a message when dismissing Settings.
    func useSkillInChat(name: String, invocation: String, expected: NativeTarget) throws {
        guard expected.conversationID == "main" else { throw NativeHostError.stale }
        try chat.prepareSkill(name: name, invocation: invocation, expected: expected)
        showPrimaryChat()
    }
}

extension ChatController {
    func prepareSkill(name: String, invocation: String, expected: NativeTarget) throws {
        guard let recipient = agent(for: expected), recipient.target == expected,
              canManageQueue(expected) else {
            throw ChatFailure.unavailable("The chat changed. Refresh Skills and choose the skill again.")
        }
        guard ChatAttachment.skillName(invocation) == name else {
            throw ChatFailure.unavailable("This skill changed. Refresh Skills and choose it again.")
        }
        let drafts = drafts.drafts(for: expected)
        let message = drafts.current
        guard !drafts.managing, !message.busy, !message.unconfirmed else {
            throw ChatFailure.unavailable("Finish the current action or check delivery in this chat first.")
        }
        if let held = drafts.heldID, !recipient.queue.contains(where: { $0.id == held && $0.held }) {
            throw ChatFailure.unavailable("The queued message changed. Review the saved edit in this chat first.")
        }
        if let existing = message.attachments.first(where: \.isSkill) {
            guard existing.reference == invocation else {
                throw ChatFailure.unavailable("Remove the current skill in this chat before choosing another.")
            }
            return
        }
        guard message.attachments.count < 8 else {
            throw ChatFailure.unavailable("Remove an attachment in this chat to make room for the skill.")
        }
        if let issue = drafts.storageProblem { throw ChatFailure.unavailable(issue) }
        message.attachments.insert(ChatAttachment(reference: invocation), at: 0)
    }
}

extension ChatAttachment {
    static func isSkillReference(_ reference: String) -> Bool { reference.hasPrefix("skill_") }
    var isSkill: Bool { reference.map(Self.isSkillReference) == true }

    /// Only the validated display suffix reaches the UI. The host rechecks
    /// source, content, project and enablement at submission and dispatch.
    static func skillName(_ reference: String) -> String? {
        guard isSkillReference(reference) else { return nil }
        let parts = reference.split(separator: "_", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts[1...2].allSatisfy({ digest in
                  digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
              }),
              (1...128).contains(parts[3].utf8.count),
              let first = parts[3].first, first.isLetter || first.isNumber,
              parts[3].allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }) else { return nil }
        return String(parts[3])
    }
}

/// Library access is granted by provider and role. The human chooses the
/// exact conversation, including its attempt and turn. Never auto-send.
struct LibrarySkillUse: View {
    let workspace: Workspace
    let item: LibraryItem
    @State private var issue: String?

    private var recipients: [NativeAgent] {
        guard item.kind == "skill", item.active else { return [] }
        return (workspace.host.snapshot?.agents ?? []).filter { agent in
            item.providers.contains(agent.provider) && item.roles.contains(agent.role)
                && (item.projectID == nil || item.projectID == agent.projectID)
                && workspace.chat.canManageQueue(agent.target)
        }
    }

    var body: some View {
        let eligible = recipients
        VStack(alignment: .leading, spacing: 4) {
            if eligible.isEmpty {
                Text("No eligible chats").font(.callout).foregroundStyle(AstraStyle.muted)
            } else {
                Menu("Add to draft") {
                    Text("Includes reviewed text files. Multplx checks project access on send.")
                    Divider()
                    ForEach(eligible) { agent in
                        Button(agent.id == "main" ? "Main chat" : "\(agent.name) · \(agent.role) · \(agent.id)") {
                            attach(agent.target)
                        }
                    }
                }
                .fixedSize()
                .help("Add approved instructions and text references without sending")
                .accessibilityHint("Adds approved text to one draft without sending it.")
                .accessibilityIdentifier("library-skill-use-" + item.id)
            }
            if let issue { Text(verbatim: issue).font(.callout) }
        }
    }

    private func attach(_ target: NativeTarget) {
        do {
            guard recipients.contains(where: { $0.target == target }) else { throw NativeHostError.stale }
            let invocation = "skill_\(item.id)_\(item.revision)_\(item.name)"
            try workspace.chat.prepareSkill(name: item.name, invocation: invocation, expected: target)
            issue = workspace.showAgent(target) ? nil : "Skill added. Open the selected chat to review its draft."
        } catch {
            issue = error.localizedDescription
        }
    }
}
