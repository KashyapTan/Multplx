import Foundation
import Testing
@testable import Multplx

@Test @MainActor func replayUsesOriginalAttachmentsAndOnlyChangesEditedText() async throws {
    let attachment = ChatAttachment(id: UUID(), name: "Report.txt", url: URL(fileURLWithPath: "/tmp/Report.txt"),
                                    isImage: false, byteCount: 10)
    let original = ChatMessage(id: "original", role: .user, text: "Original\nrequest", attachments: [attachment])
    let replay = ChatReplay(original: original)
    #expect(try replay.validatedContent() == original.text)
    #expect(replay.matches(original))
    let edit = ChatReplay(original: original, editedText: "  Revised\nrequest ")
    #expect(try edit.validatedContent() == "Revised\nrequest")
    #expect(edit.original.attachments == [attachment])
    #expect(try ChatReplay(original: original, editedText: "").validatedContent() == "")
    #expect(throws: ChatFailure.self) { try ChatReplay(original: original, editedText: original.text + " ").validatedContent() }
    #expect(throws: ChatFailure.self) { try ChatReplay(original: original, editedText: "  /review").validatedContent() }
    #expect(throws: ChatFailure.self) { try ChatReplay(original: original, editedText: "  !ls").validatedContent() }
    #expect(original.text == "Original\nrequest")
}

@Test(arguments: [
    " /model",
    "!ls",
    "\u{2063}MULTPLX_OP: v1 launch-brief: worker input",
    " \n[mx-from-parent]\u{2063}Private task input",
    "<environment_context>\nHidden environment",
    "# AGENTS.md instructions for a checkout",
    "My reply concerns Task example.\nVerify the open question and revision through Multplx."
])
func replayRejectsCommandsAndOperationalMessages(text: String) {
    let message = ChatMessage(id: "private", role: .user, text: text)
    #expect(ChatReplay.unavailableReason(for: message) != nil)
    #expect(throws: ChatFailure.self) { try ChatReplay(original: message, editedText: "Replacement").validatedContent() }
}
