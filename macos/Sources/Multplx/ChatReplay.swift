import Foundation

struct ChatReplay {
    let original: ChatMessage
    var editedText: String? = nil

    static func unavailableReason(for message: ChatMessage) -> String? {
        guard message.role == .user else { return "Choose a user message to send again." }
        if message.hasUnrestorableInput { return "Some of this message’s input is no longer available." }
        if isProtected(message.text) { return "Provider commands and internal messages can’t be sent again." }
        if message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && message.attachments.isEmpty {
            return "This message has no content to send again."
        }
        return nil
    }

    private static func isProtected(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SlashInvocation.isCommand(text) || text.hasPrefix("!")
            || ChatTranscript.isOperational(text)
            || text.hasPrefix("<environment_context>")
            || text.hasPrefix("# AGENTS.md instructions")
            || (text.hasPrefix("My reply concerns Task ") && text.contains("\nVerify the open question and revision through Multplx."))
    }

    func matches(_ message: ChatMessage) -> Bool {
        message.id == original.id && message.role == original.role && message.text == original.text
            && message.attachments == original.attachments && message.hasUnrestorableInput == original.hasUnrestorableInput
    }

    private var editedContent: String? {
        editedText?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasEdits: Bool {
        guard let editedContent else { return false }
        return editedContent != original.text.trimmingCharacters(in: .whitespacesAndNewlines)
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
        return text
    }

    @MainActor
    func deliver(using send: (String, [ChatAttachment]) async throws -> Void) async throws {
        try await send(validatedContent(), original.attachments)
    }
}
