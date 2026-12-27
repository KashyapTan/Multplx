import SwiftUI

extension Workspace {
    /// Settings is bound to the main conversation. Never append a skill to a
    /// previously visible worker or send a message when dismissing Settings.
    func useSkillInChat(name: String, invocation: String, expected: NativeTarget) throws {
        guard expected.taskID == "main", chat.main?.target == expected else { throw NativeHostError.stale }
        try chat.prepareSkill(name: name, invocation: invocation, expected: expected)
        showPrimaryChat()
    }
}

extension ChatController {
    func prepareSkill(name: String, invocation: String, expected: NativeTarget) throws {
        guard ChatAttachment.skillName(invocation) == name else {
            throw ChatFailure.unavailable("This skill changed. Refresh Skills and choose it again.")
        }
        try prepareInvocation(.attach(invocation), expected: expected)
    }

    func prepareInvocation(_ invocation: ComposerInvocation, expected: NativeTarget) throws {
        guard let recipient = agent(for: expected), recipient.target == expected,
              canManageQueue(expected) else {
            throw ChatFailure.unavailable("The chat changed. Refresh Skills and choose the skill again.")
        }
        let drafts = drafts.drafts(for: expected)
        let message = drafts.current
        guard !drafts.managing, !message.busy, !message.unconfirmed else {
            throw ChatFailure.unavailable("Finish the current action or check delivery in this chat first.")
        }
        if let held = drafts.heldID, !recipient.queue.contains(where: { $0.id == held && $0.held }) {
            throw ChatFailure.unavailable("The queued message changed. Review the saved edit in this chat first.")
        }
        if let issue = drafts.storageProblem { throw ChatFailure.unavailable(issue) }
        try invocation.apply(to: message)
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
    func inScope(of agent: NativeAgent) -> Bool {
        guard projectID == nil || projectID == agent.projectID else { return false }
        if native != nil, effective?["assigned"]?.contains(agent.id) == true { return true }
        if native?.selectable == false, effective?["available"]?.contains(agent.id) == true {
            return true
        }
        // A scoped exclusion describes who loses a provider default, not a
        // positive assignment to the excluded role or conversation.
        if native?.selectable == false && native?.hasExclusions == true && exclusionRequested { return true }
        return (conversationID == nil || conversationID == agent.id) && (roles.isEmpty || roles.contains(agent.role))
    }

    // Cursor's offline command inventory confirms installation only. A
    // user may insert the literal command, but only ACP can report a run.
    var unverifiedCommand: Bool {
        guard let native else { return false }
        return native.provider == "cursor" && kind == "command" && native.installed == true &&
            !native.selectable && native.canAssign && native.accessible == nil && native.invocation != nil
    }

    /// This filters navigation only. The host rechecks grants and permissions
    /// at dispatch, including the project checkout and current revision.
    func canUse(in agent: NativeAgent) -> Bool {
        guard inScope(of: agent), native?.preview != true else { return false }
        if let status = accessStatus(for: agent),
           !["available", "assigned", "connected", "configured"].contains(status),
           !(status == "unknown" && unverifiedCommand) { return false }
        if let native {
            guard native.provider == agent.provider, native.available || unverifiedCommand,
                  blocked == nil, !disabled, !changed, !native.excluded(for: agent),
                  native.hasExclusions || !exclusionRequested else { return false }
            return !native.selectable || (active && providers.contains(agent.provider))
                || effective?["assigned"]?.contains(agent.id) == true
        }
        guard active, compatible.contains(agent.provider), providers.contains(agent.provider),
              roles.contains(agent.role) else { return false }
        if kind == "skill" { return true }
        guard kind == "mcp", let permission = agent.preferences?.permission else { return false }
        return permission == AgentPermission.fullAccess.rawValue
            || (localStdio == false && permission == AgentPermission.workspaceEdit.rawValue)
    }

    func chatGuidance(_ agents: [NativeAgent]) -> String {
        let scoped = agents.filter { (projectID == nil || projectID == $0.projectID) &&
            (conversationID == nil || conversationID == $0.id) }
        if conversationID != nil && scoped.isEmpty { return "Open the assigned chat or edit this tool’s access." }
        if let native {
            return native.recovery ?? "Check the provider and agent in Edit access."
        }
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
    let catalog: [LibraryItem]
    var projectID: String? = nil
    @State private var issue: String?
    private var addsToDraft: Bool { item.kind == "skill" || item.native != nil }

    private var recipients: [NativeAgent] {
        (workspace.host.snapshot?.agents ?? []).filter { agent in
            (item.native == nil || projectID == agent.projectID) &&
                item.canUse(in: agent) && workspace.chat.canDisplayQueueManagement(agent.target)
        }
    }

    var body: some View {
        let eligible = recipients
        VStack(alignment: .leading, spacing: 4) {
            if eligible.isEmpty {
                Text(verbatim: item.chatGuidance(workspace.host.snapshot?.agents ?? []))
                    .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("library-chat-issue-" + item.name)
            } else {
                let guidance = addsToDraft ? "Review the draft before sending." :
                    "Ask the agent to use \(item.name). Review any required approvals in Inbox."
                let chats = eligible.map { agent in
                    let title = agent.target.taskID == "main" ? "Main chat" : "\(agent.name) · \(agent.role) · \(agent.id)"
                    return AstraMenuItem(title, id: "library-chat-target-" + agent.id) {
                        Task { await use(agent.target) }
                    }
                }
                AstraMenu(addsToDraft ? "Add to draft" : "Open chat", items: [.header(guidance)] + chats)
                    .id(eligible.map(\.target))
                    .fixedSize()
                    .help(addsToDraft ? "Add to a draft without sending" : "Open a chat and ask the agent to use \(item.name)")
                    .accessibilityHint(addsToDraft ? "Adds to a draft without sending a message." : "Opens a chat without starting any tools.")
                    .accessibilityIdentifier("library-\(item.kind)-use-" + item.id)
            }
            if let issue { Text(verbatim: issue).font(.astra(.callout)) }
        }
        .font(.astra(.body))
    }

    private func use(_ target: NativeTarget) async {
        do {
            try await workspace.chat.prepareChatAction(target)
            try openChat(target)
        } catch {
            issue = error.localizedDescription
        }
    }

    private func openChat(_ target: NativeTarget) throws {
        guard let agent = recipients.first(where: { $0.target == target }),
              workspace.chat.canManageQueue(target) else { throw NativeHostError.stale }
        if addsToDraft, let command = item.commandKey,
           ComposerChoice.ambiguousCommands(catalog, for: agent).contains(command) {
            throw ChatFailure.unavailable("Multiple items use this command. Review the duplicate names in Tools.")
        }
        if !addsToDraft {
            issue = workspace.showAgent(target) ? nil : "Couldn’t open this chat. Check its current status and try again."
            return
        }
        guard let invocation = item.composerInvocation else {
            throw ChatFailure.unavailable("This item has no supported invocation. Review it in Tools.")
        }
        try workspace.chat.prepareInvocation(invocation, expected: target)
        issue = workspace.showAgent(target) ? nil : "Added. Open the selected chat to review its draft."
    }
}
