import Foundation

struct ChatReplay {
    let original: ChatMessage
    var editedText: String? = nil

    static func unavailableReason(for message: ChatMessage) -> String? {
        guard message.role == .user else { return "Choose a user message to send again." }
        if let status = message.status, status.hasPrefix("steer_"), SteerStatus(rawValue: status)?.settled != true {
            return "Check guidance delivery before sending again."
        }
        if message.localDelivery != nil || ["uncertain", "sending", "queued", "held", "starting"].contains(message.status ?? "") { return "Check delivery first." }
        if message.attachments.contains(where: \.isSkill) {
            return "Select the skill again before sending a new message."
        }
        if message.hasUnrestorableInput { return "Some of this message’s input is no longer available." }
        if isProtected(message.text) { return "Provider commands and internal messages can’t be sent again." }
        if message.attachments.count > 8 {
            return "This message has more than eight attachments."
        }
        if message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           message.attachments.isEmpty {
            return "This message has no content to send again."
        }
        return nil
    }

    private static func isProtected(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("/") || text.hasPrefix("!")
            || ChatTranscript.isOperational(text)
            || text.hasPrefix("<environment_context>")
            || text.hasPrefix("# AGENTS.md instructions")
            || (text.hasPrefix("My reply concerns Task ") && text.contains("\nVerify the open question and revision through Multplx."))
    }

    func matches(_ message: ChatMessage) -> Bool {
        message.id == original.id && message.role == original.role && message.text == original.text
            && message.attachments == original.attachments && message.hasUnrestorableInput == original.hasUnrestorableInput
            && message.chatReferences.map(\.id) == original.chatReferences.map(\.id)
            && message.status == original.status
    }

    private var editedContent: String? {
        editedText?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasEdits: Bool {
        guard let editedContent else { return false }
        return editedContent != original.promptContents.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func validatedContent() throws -> String {
        if let reason = Self.unavailableReason(for: original) { throw ChatFailure.unavailable(reason) }
        guard let text = editedContent else { return original.text }
        guard hasEdits else { throw ChatFailure.unavailable("Change the message before sending it.") }
        guard !text.isEmpty || !original.attachments.isEmpty else {
            throw ChatFailure.unavailable("Enter a message to send.")
        }
        guard !Self.isProtected(text) else {
            throw ChatFailure.unavailable("Enter a message without a provider command or internal instruction.")
        }
        return ComposerSecretReference.message(text, references: original.promptContents.references)
    }
}
