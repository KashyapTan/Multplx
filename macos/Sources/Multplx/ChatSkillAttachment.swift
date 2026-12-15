import Foundation

extension Workspace {
    /// Settings is bound to the main conversation. Never append a skill to a
    /// previously visible worker or send a message when dismissing Settings.
    func useSkillInChat(name: String, invocation: String, expected: NativeTarget) throws {
        try chat.prepareSkill(name: name, invocation: invocation, expected: expected)
        showPrimaryChat()
        sheet = nil
    }
}

extension ChatController {
    func prepareSkill(name: String, invocation: String, expected: NativeTarget) throws {
        guard let main, main.target == expected, expected.conversationID == "main",
              canManageQueue(expected) else {
            throw ChatFailure.unavailable("Main chat changed. Refresh Skills and choose the skill again.")
        }
        guard ChatAttachment.skillName(invocation) == name else {
            throw ChatFailure.unavailable("This skill changed. Refresh Skills and choose it again.")
        }
        let drafts = drafts.drafts(for: expected)
        let message = drafts.current
        guard !drafts.managing, !message.busy, !message.unconfirmed else {
            throw ChatFailure.unavailable("Finish the current action or check delivery in main chat first.")
        }
        if let held = drafts.heldID, !main.queue.contains(where: { $0.id == held && $0.held }) {
            throw ChatFailure.unavailable("The queued message changed. Review the saved edit in main chat first.")
        }
        if let existing = message.attachments.first(where: \.isSkill) {
            guard existing.reference == invocation else {
                throw ChatFailure.unavailable("Remove the current skill in main chat before choosing another.")
            }
            return
        }
        guard message.attachments.count < 8 else {
            throw ChatFailure.unavailable("Remove an attachment in main chat to make room for the skill.")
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
