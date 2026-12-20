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

extension LibraryItem {
    /// This filters navigation only. The host rechecks grants and permissions
    /// at dispatch, including the project checkout and current revision.
    func canUse(in agent: NativeAgent) -> Bool {
        guard active, compatible.contains(agent.provider), providers.contains(agent.provider),
              roles.contains(agent.role), projectID == nil || projectID == agent.projectID else { return false }
        if kind == "skill" { return true }
        guard kind == "mcp", let permission = agent.preferences?.permission else { return false }
        return permission == AgentPermission.fullAccess.rawValue
            || (localStdio == false && permission == AgentPermission.workspaceEdit.rawValue)
    }

    func chatGuidance(_ agents: [NativeAgent]) -> String {
        let scoped = agents.filter { projectID == nil || $0.projectID == projectID }
        if projectID != nil && scoped.isEmpty { return "Start an agent in this project to use \(name)." }
        let matching = scoped.filter { compatible.contains($0.provider) && providers.contains($0.provider) }
        if matching.isEmpty { return "No open chats use these providers. Choose another destination in Edit access." }
        if !matching.contains(where: { roles.contains($0.role) }) {
            return "No matching chats have these roles. Check Roles in Edit access."
        }
        if kind == "mcp" && !matching.contains(where: { canUse(in: $0) }) {
            let required = isLocal ? "Full access" : "Workspace edit or Full access"
            return "This server needs \(required). Check Chat → Permissions for the agent."
        }
        return "No matching chat can accept a message. Check the agent’s status."
    }
}

/// The human chooses the exact conversation, including its attempt and turn.
/// Never auto-send a message or contact the server from Settings.
struct LibraryChatUse: View {
    let workspace: Workspace
    let item: LibraryItem
    @State private var issue: String?
    private var skill: Bool { item.kind == "skill" }

    private var recipients: [NativeAgent] {
        (workspace.host.snapshot?.agents ?? []).filter { agent in
            item.canUse(in: agent) && workspace.chat.canManageQueue(agent.target)
        }
    }

    var body: some View {
        let eligible = recipients
        VStack(alignment: .leading, spacing: 4) {
            if eligible.isEmpty {
                Text(verbatim: item.chatGuidance(workspace.host.snapshot?.agents ?? []))
                    .font(.callout).foregroundStyle(AstraStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("library-chat-issue-" + item.name)
            } else {
                Menu(skill ? "Add to draft" : "Open chat") {
                    Text(skill ? "Multplx checks skill access when you send." : "Ask the agent to use \(item.name). Approve calls in Inbox.")
                    Divider()
                    ForEach(eligible) { agent in
                        Button(agent.id == "main" ? "Main chat" : "\(agent.name) · \(agent.role) · \(agent.id)") {
                            use(agent.target)
                        }
                    }
                }
                .fixedSize()
                .help(skill ? "Add this skill to a draft without sending" : "Open a chat and ask the agent to use \(item.name)")
                .accessibilityHint(skill ? "Adds this skill without sending a message." : "Opens a chat without starting any tools.")
                .accessibilityIdentifier("library-\(item.kind)-use-" + item.id)
            }
            if let issue { Text(verbatim: issue).font(.callout) }
        }
    }

    private func use(_ target: NativeTarget) {
        do {
            guard recipients.contains(where: { $0.target == target }) else { throw NativeHostError.stale }
            if !skill {
                issue = workspace.showAgent(target) ? nil : "Couldn’t open this chat. Check its current status and try again."
                return
            }
            let invocation = "skill_\(item.id)_\(item.revision)_\(item.name)"
            try workspace.chat.prepareSkill(name: item.name, invocation: invocation, expected: target)
            issue = workspace.showAgent(target) ? nil : "Skill added. Open the selected chat to review its draft."
        } catch {
            issue = error.localizedDescription
        }
    }
}
