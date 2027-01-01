import AppKit
import Testing
@testable import Multplx

/// Direct calls on detached editors and private, named pasteboards only.
/// Never put the generated canary or pasted text in test diagnostics.
@MainActor @Suite(.serialized)
struct ComposerSecretPasteTests {
    private final class Editor: ComposerPasteEditor {
        let history = UndoManager()
        override var undoManager: UndoManager? { history }
    }

    private func review(_ text: String, explicit: Bool = false) throws -> ComposerSecretPaste {
        guard case .review(let paste) = ComposerPaste.inspect(text, asSecret: explicit) else {
            throw Failure.expectedReview
        }
        return paste
    }

    private enum Failure: Error { case expectedReview, pasteboard }

    /// Compare the synthetic handoff inside the write operation. No read path.
    private struct CheckingStore: WidgetSecretStore {
        let expected: Data
        func list(_ home: String) throws -> [WidgetSecretItem] { [] }
        func insert(_ home: String, _ item: WidgetSecretItem, _ value: Data) throws {
            guard value == expected else { throw WidgetSecretError.invalidInput }
        }
        func value(_ home: String, _ item: WidgetSecretItem) throws -> Data { throw WidgetSecretError.unauthorized }
        func update(_ home: String, _ item: WidgetSecretItem, to replacement: WidgetSecretItem, value: Data?) throws {
            throw WidgetSecretError.unauthorized
        }
        func delete(_ home: String, _ item: WidgetSecretItem) throws { throw WidgetSecretError.unauthorized }
    }

    private func write(_ items: [NSPasteboardItem], to board: NSPasteboard) throws {
        board.clearContents()
        guard board.writeObjects(items) else { throw Failure.pasteboard }
    }

    private func copied(_ text: String) throws -> NSPasteboardItem {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string) else { throw Failure.pasteboard }
        return item
    }

    @Test func commonNamesTokensAndBlocksNeverBecomePlainText() throws {
        let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let header = "-----BEGIN " + "OPENSSH PRIVATE KEY-----"
        let pem = header + "\r\n" + raw + "\r\n" + header.replacingOccurrences(of: "BEGIN", with: "END")
        let cases = ["SERVICE_API_TOKEN=" + raw, "export CLIENT_SECRET='" + raw + "'",
                     "NAME=" + raw, "Bearer " + raw, "Authorization: Bearer " + raw,
                     "X-API-Key: " + raw, "API key: " + raw, "Cookie: session=" + raw + "; second=" + raw,
                     "password = \"" + raw + " with spaces\"",
                     "{\"access_token\": \"" + raw + "\"}", "https://user:" + raw + "@example.invalid/",
                     "sk-proj-" + raw, "sk-ant-" + raw, "ghp_" + raw, "github_pat_" + raw,
                     "glpat-" + raw, "xoxb-" + raw, "ATATT" + raw, "AIza" + raw, "AKIA" + raw,
                     "eyJ" + raw + "." + raw + "." + raw, pem, "PRIVATE_KEY=" + pem]
        for value in cases {
            let result = try review("First line 🌱\n" + value + "\nLast line")
            let clean = !result.remainder.contains(raw) && result.remainder.hasPrefix("First line 🌱\n")
                && result.remainder.hasSuffix("\nLast line") && result.inputs.count == 1
            #expect(clean)
            result.discard()
        }
        let mixed = try review("Start\nTOKEN=" + raw + "\nMiddle\n" + pem + "\nEnd " + raw)
        let clean = !mixed.remainder.contains(raw) && mixed.remainder.contains("Middle") && mixed.inputs.count == 2
        #expect(clean)
        #expect(Mirror(reflecting: mixed).children.isEmpty)
        #expect(String(reflecting: mixed) == "[private paste]")
    }

    @Test func nearbyWordsAndQueryParametersSurviveWhileWholeCopiesStayPrivate() throws {
        let prose = try review("Use red and blue, API_KEY=a then ask Dana. Again: a.")
        let intact = prose.remainder == "Use red and blue, [private] then ask Dana. Again: …."
        #expect(intact)
        let url = try review("https://example.invalid/?token=example&lang=en&password=extra#details")
        let preserved = url.remainder == "https://example.invalid/?[private]&lang=en&[private]#details"
            && url.inputs.count == 2
        #expect(preserved)
        let prefix = "https://example.invalid/?token="
        let context = ComposerPaste.context(in: prefix, at: prefix.utf16.count)
        let raw = UUID().uuidString
        guard case .review(let value) = ComposerPaste.inspect(raw + "&lang=en", context: context) else {
            throw Failure.expectedReview
        }
        let components = value.remainder == "[private]&lang=en"
        #expect(components)
    }

    @Test func ordinaryTextIsPreservedAndArbitraryValuesRequireExplicitProtection() throws {
        let unknown = UUID().uuidString
        for value in ["Build task-widget-client", "COLOR=blue", "key: value", "A:\n@alex /tool", unknown] {
            guard case .text(let plain) = ComposerPaste.inspect(value) else { Issue.record("Ordinary paste changed"); return }
            let unchanged = plain == value
            #expect(unchanged)
        }
        let paste = try review(unknown + "\n" + unknown, explicit: true)
        #expect(paste.explicit && paste.remainder.isEmpty && paste.inputs.count == 1)
    }

    @Test func incompleteOversizedAndMalformedInputsAreRefusedWithoutEcho() throws {
        let raw = UUID().uuidString
        let header = "-----BEGIN " + "PRIVATE KEY-----"
        let values = [header + "\n" + raw, raw + "\n" + header.replacingOccurrences(of: "BEGIN", with: "END"),
                      String(header.dropLast()) + "\n" + raw, "TOKEN=\"" + raw, "TOKEN=" + raw + "\0",
                      "TOKEN=" + String(repeating: raw, count: 120),
                      String(repeating: "TOKEN=" + raw + "\n", count: 9),
                      String(repeating: "a", count: ComposerPaste.limit) + raw]
        for value in values {
            guard case .refused(let reason) = ComposerPaste.inspect(value) else {
                Issue.record("Unsafe paste accepted")
                return
            }
            let clean = !reason.contains(raw)
            #expect(clean)
        }
        let long = try review(String(repeating: "plain\n", count: 16_000) + "TOKEN=" + raw)
        let clean = !long.remainder.contains(raw) && long.remainder.hasPrefix("plain\n")
        #expect(clean)
    }

    @Test func everyPasteRouteChecksBeforeInsertionUndoAndFileFallback() throws {
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        let editor = Editor(frame: .zero)
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isEditable = true
        editor.string = "Keep this selection"
        let range = NSRange(location: 5, length: 4)
        editor.setSelectedRange(range)
        editor.history.removeAllActions()
        editor.pasteboard = { board }
        var recognized = 0
        var attachments = 0
        var refused = 0
        editor.onSecret = { value, _ in recognized += 1; value.discard() }
        editor.onAttachments = { attachments += $0.count }
        editor.onPasteProblem = { _ in refused += 1 }
        let text = "SERVICE_TOKEN=" + UUID().uuidString
        let item = try copied(text)
        guard item.setData(Data([0, 1]), forType: .png),
              item.setString("file:///synthetic/image.png", forType: .fileURL) else { throw Failure.pasteboard }
        try write([item], to: board)
        let version = board.changeCount
        editor.paste(nil)
        editor.pasteAsPlainText(nil)
        editor.pasteAsRichText(nil)
        _ = editor.readSelection(from: board)
        _ = editor.readSelection(from: board, type: .string)
        editor.insertText(text, replacementRange: range)
        editor.insertText(NSAttributedString(string: text), replacementRange: range)
        let accepted = editor.shouldChangeText(in: range, replacementString: text)
        let multi = editor.shouldChangeText(inRanges: [NSValue(range: range)], replacementStrings: [text])
        let clean = editor.string == "Keep this selection" && editor.selectedRange() == range
            && !editor.history.canUndo && editor.window == nil && board.changeCount == version
        #expect(clean && !accepted && !multi)
        #expect(recognized == 9 && attachments == 0 && refused == 0)

        editor.onSecret = nil
        editor.paste(nil)
        let unchanged = editor.string == "Keep this selection" && !editor.history.canUndo
        #expect(unchanged && refused == 1 && attachments == 0)
        editor.isEditable = false
        editor.paste(nil)
        #expect(refused == 1)
    }

    @Test func explicitPasteAndSafeTextFilesAndImagesStaySeparate() throws {
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        let editor = Editor(frame: .zero)
        editor.pasteboard = { board }
        editor.isRichText = false
        editor.isEditable = true
        var recognized = 0
        var files = 0
        var images = 0
        editor.onSecret = { value, _ in recognized += 1; value.discard() }
        editor.onAttachments = { sources in
            for source in sources {
                switch source {
                case .image: images += 1
                case .file: files += 1
                }
            }
        }
        try write([copied(UUID().uuidString)], to: board)
        let version = board.changeCount
        editor.pasteSecret(nil)
        let clean = editor.string.isEmpty && board.changeCount == version && recognized == 1
        #expect(clean)

        let image = NSPasteboardItem(), file = NSPasteboardItem()
        guard image.setData(Data([1, 2]), forType: .png),
              file.setString("file:///synthetic/example.txt", forType: .fileURL) else { throw Failure.pasteboard }
        try write([file, image], to: board)
        editor.pasteSecret(nil)
        #expect(images == 0 && files == 0)
        editor.paste(nil)
        #expect(images == 1 && files == 1)
        try write([copied("Safe title"), copied("API_KEY=" + UUID().uuidString)], to: board)
        editor.paste(nil)
        let privateBatch = editor.string.isEmpty && recognized == 2
        #expect(privateBatch)
        try write([copied("ordinary text")], to: board)
        editor.paste(nil)
        let inserted = editor.string == "ordinary text"
        #expect(inserted)
    }

    @Test func labelAlreadyInDraftProtectsValueAndReviewedTextCanUndoWithoutIt() throws {
        let board = NSPasteboard(name: .init(UUID().uuidString))
        let copy = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally(); copy.releaseGlobally() }
        let editor = Editor(frame: .zero)
        editor.pasteboard = { board }
        editor.isRichText = false
        editor.isEditable = true
        editor.allowsUndo = true
        editor.history.groupsByEvent = false
        let prefix = "Use this SERVICE_TOKEN="
        editor.string = prefix
        let range = NSRange(location: prefix.utf16.count, length: 0)
        editor.setSelectedRange(range)
        editor.history.removeAllActions()
        let raw = UUID().uuidString
        try write([copied(raw + "\nKeep these instructions")], to: board)
        var pending: ComposerSecretPaste?
        editor.onSecret = { value, _ in pending = value }
        editor.paste(nil)
        let untouched = editor.string == prefix && !editor.history.canUndo
        #expect(untouched)
        let approved = try #require(pending)
        editor.history.beginUndoGrouping()
        editor.insertRemainder(of: approved, at: range)
        editor.history.endUndoGrouping()
        let safe = editor.string.hasSuffix("Keep these instructions") && !editor.string.contains(raw)
        #expect(safe)
        editor.setSelectedRange(NSRange(location: 0, length: editor.string.utf16.count))
        let wrote = editor.writeSelection(to: copy, types: editor.writablePasteboardTypes)
        let privateCopy = copy.string(forType: .string)?.contains(raw) == false
        #expect(wrote && privateCopy)
        editor.history.undo()
        let restored = editor.string == prefix
        #expect(restored)
        editor.history.redo()
        let redone = editor.string.hasSuffix("Keep these instructions") && !editor.string.contains(raw)
        #expect(redone)
    }

    @Test func quotedAssignmentsTakeTheWholePasteAndNeverEditTheOriginal() async throws {
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        let scope = WidgetSecretScope(homeID: "fixture", ownerID: "test")
        let raw = UUID().uuidString + " second word\nanother line"
        try write([copied(raw)], to: board)
        let version = board.changeCount
        let editor = Editor(frame: .zero)
        editor.pasteboard = { board }
        editor.isRichText = false
        editor.isEditable = true
        editor.allowsUndo = true
        for (before, after) in [("API_KEY=\"", "\""), ("export SECRET='", "'"),
                                ("{\"password\": \"", "\"}"), ("TOKEN=\"part\\\" of ", "value\"")] {
            editor.string = before + after
            let caret = NSRange(location: before.utf16.count, length: 0)
            editor.setSelectedRange(caret)
            editor.history.removeAllActions()
            var pending: ComposerSecretPaste?
            editor.onSecret = { value, _ in pending = value }
            editor.paste(nil)
            let cancelled = try #require(pending)
            cancelled.discard()
            pending = nil
            editor.insertText(raw, replacementRange: caret)
            let approved = try #require(pending)
            let whole = approved.remainder.isEmpty && approved.inputs.count == 1
            #expect(whole)
            let vault = WidgetSecretVault(storage: .session, store: CheckingStore(expected: Data(raw.utf8)))
            _ = try await approved.save(at: 0, in: vault, scope: scope, temporary: false) { true }
            editor.insertRemainder(of: approved, at: caret)
            let clean = editor.string == before + after && editor.selectedRange() == caret &&
                !editor.history.canUndo && board.changeCount == version && editor.window == nil
            #expect(clean)
        }
        let closed = "TOKEN=\"done\" then "
        #expect(ComposerPaste.context(in: closed, at: closed.utf16.count) == .ordinary)
    }

    @Test func suspiciousFileNamesAndLargeTextNeverFallbackToImagesOrFiles() throws {
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        let file = NSPasteboardItem()
        guard file.setString("file:///synthetic/ghp_" + UUID().uuidString, forType: .fileURL) else {
            throw Failure.pasteboard
        }
        let long = try copied(String(repeating: "x", count: ComposerPaste.limit + 1))
        guard long.setData(Data([2, 3]), forType: .png) else { throw Failure.pasteboard }
        for item in [file, long] {
            try write([item], to: board)
            guard case .paste(.refused) = ComposerPasteboard.read(board, attachments: true) else {
                Issue.record("Refused paste fell through to an attachment")
                return
            }
        }
    }

    @Test func onlyOpaqueNamesAndSurroundingTextReachDraftArchiveAndSend() async throws {
        let vault = WidgetSecretVault.session()
        let scope = WidgetSecretScope(homeID: "fixture", ownerID: "test")
        let raw = UUID().uuidString
        let paste = try review("Review this\nAPI_TOKEN=" + raw + "\nKeep the dates.")
        let draft = MessageDraft()
        let before = try await vault.list(in: scope)
        #expect(before.isEmpty && !draft.hasContent)
        let reference = try await paste.save(at: 0, in: vault, scope: scope, temporary: false) { true }
        draft.secretReferences = [reference]
        let names = draft.secretReferences
        let name = try #require(names.first)
        let records = try await vault.list(in: scope)
        #expect(records.count == 1 && records.first?.alias == names.first?.alias)
        #expect(records.first?.binding == nil && records.first?.hasCurrentAccess == false)
        #expect(draft.hasContent && draft.hasReferences && draft.attachments.isEmpty && draft.text.isEmpty)
        draft.text = paste.remainder
        let sent = draft.submissionText
        let data = try JSONEncoder().encode(ChatDrafts.SavedMessage(draft))
        let clean = !sent.contains(raw) && !String(decoding: data, as: UTF8.self).contains(raw)
            && sent.contains(name.alias) && sent.contains("grant no access") && sent.contains("Keep the dates.")
        #expect(clean)
        let store = ChatAttachmentStore(directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let restored = try JSONDecoder().decode(ChatDrafts.SavedMessage.self, from: data).restore(store)
        #expect(restored.secretReferences == names && restored.attachments.isEmpty)
        restored.secretReferences.removeAll()
        let removed = !restored.hasReferences && restored.submissionText == paste.remainder
        #expect(removed)
        let saved = try await vault.list(in: scope)
        #expect(saved.count == 1)
    }

    @Test func manualSettingsNamesRemainOrdinaryRequests() {
        for name in ["work", "project-129", "temp-work-2", "build-report", "temp-ab-cd",
                     "temp-report", "secret-1234abcd", "temp-secret-1234abcd"] {
            let request = "Use the saved secret \(name) for my task."
            guard case .text(let text) = ComposerPaste.inspect(request) else {
                Issue.record("An alias mention was mistaken for a private value")
                return
            }
            let draft = MessageDraft()
            draft.text = text
            #expect(!draft.hasReferences && draft.submissionText == request)
        }
    }

    @Test func sendingNamesAloneNeverRequestsAnAction() throws {
        let draft = MessageDraft()
        draft.secretReferences = [try #require(ComposerSecretReference("secret-0123abcd"))]
        draft.text = " \n "
        let sent = draft.submissionText
        #expect(sent.contains("secret-0123abcd") && sent.contains("grant no access"))
        #expect(sent.contains("No use was requested") && !sent.contains("use_secret") && !sent.contains("mx_application"))
    }

    @Test func chipGuidanceDescribesOnlyTheConditionalAliasTool() throws {
        let draft = MessageDraft()
        draft.text = "Use the second name for this task."
        draft.secretReferences = [try #require(ComposerSecretReference("secret-0123abcd")),
                                  try #require(ComposerSecretReference("temp-secret-abcd0123"))]
        let sent = draft.submissionText
        #expect(sent.hasPrefix(draft.text + "\n\n"))
        #expect(sent.contains("(secret-0123abcd, temp-secret-abcd0123)"))
        #expect(sent.contains("explicitly request use") && sent.contains("use_secret is available to your role"))
        #expect(sent.contains("mx_application with request set to the JSON string"))
        let first = try #require(sent.firstIndex(of: "{"))
        let last = try #require(sent.lastIndex(of: "}"))
        let template = sent[first...last]
        #expect(template == #"{"action":"invoke","operation":"use_secret","arguments":{"alias":"ALIAS"}}"#)
        #expect(sent.contains("one exact requested name") && sent.contains("checks permission"))
        #expect(sent.contains("declined") && sent.contains("unavailable") && sent.contains("stop without retrying"))
        #expect(sent.contains("If failed, unavailable or unconfirmed, the action may have run."))
        #expect(sent.contains("may have run") && sent.contains("check the recipient first"))
        #expect(!sent.contains("shell") && !sent.contains("command") && !sent.contains("destination"))
    }

    @Test func protectedMessageEditsKeepReferencesSeparateFromThePrompt() throws {
        let secret = try #require(ComposerSecretReference("temp-secret-0123abcd"))
        let prompt = "Review the fixture"
        let text = ComposerSecretReference.message(prompt, references: [secret])
        let draft = ChatDrafts()
        draft.beginEditing(NativeQueueItem(id: "message@1", text: text, held: true, routed: false))
        #expect(draft.edit?.text == prompt)
        #expect(draft.edit?.secretReferences == [secret])
        #expect(draft.edit?.submissionText == text)
        let row = ChatMessage(id: "message", role: .user, text: text)
        #expect(row.disclosureLabel == prompt + "\n" + secret.alias)
        #expect(try ChatReplay(original: row).validatedContent() == text)
        #expect(!ChatReplay(original: row, editedText: prompt).hasEdits)
        #expect(try ChatReplay(original: row, editedText: "New").validatedContent() ==
                ComposerSecretReference.message("New", references: [secret]))
        let only = ComposerSecretReference.message("", references: [secret])
        #expect(ChatMessage(id: "name", role: .user, text: only).promptPreview == "Secret · " + secret.alias)
        #expect(ChatMessage(id: "quoted", role: .assistant, text: only).promptPreview == only)
        #expect(ChatMessage(id: "name", role: .user, text: only).disclosureLabel == "Secret · " + secret.alias)
        #expect(ChatMessage(id: "quoted", role: .assistant, text: only).disclosureLabel == only)
        let ordinary = text + " Additional instructions."
        let other = ChatDrafts()
        other.beginEditing(NativeQueueItem(id: "other@1", text: ordinary, held: true, routed: false))
        #expect(other.edit?.text == ordinary && other.edit?.secretReferences.isEmpty == true)
    }

    @Test func oneApprovalWritesOneNameAndStoppingPreservesIt() async throws {
        let vault = WidgetSecretVault.session()
        let scope = WidgetSecretScope(homeID: "fixture", ownerID: "test")
        let paste = try review("TOKEN=" + UUID().uuidString + "\nPASSWORD=" + UUID().uuidString)
        let first = try await paste.save(at: 0, in: vault, scope: scope, temporary: false) { true }
        let draft = MessageDraft()
        draft.secretReferences.append(first)
        let records = try await vault.list(in: scope)
        #expect(records.count == 1 && records.first?.alias == first.alias)
        paste.discard()
        do {
            _ = try await paste.save(at: 1, in: vault, scope: scope, temporary: false) { true }
            Issue.record("A stopped paste wrote another value")
        } catch {}
        let remaining = try await vault.list(in: scope)
        #expect(remaining == records && draft.secretReferences == [first])
    }

    @Test func temporaryChoiceIsExplicitAndALockedSaveNeverFallsBack() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = WidgetSecretScope(homeID: "fixture", ownerID: "test")
        let vault = WidgetSecretVault.encrypted(directory: root)
        let paste = try review("TOKEN=" + UUID().uuidString + "\nPASSWORD=" + UUID().uuidString)
        let expected = paste.alias(at: 0, temporary: true)
        let saved = try await paste.save(at: 0, in: vault, scope: scope, temporary: true) { true }
        let aliasMatches = saved.alias == expected && expected.hasPrefix("temp-secret-")
        #expect(aliasMatches)
        let encoded = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(ComposerSecretReference.self, from: encoded)
        #expect(decoded == saved)
        do {
            _ = try await paste.save(at: 1, in: vault, scope: scope, temporary: false) { true }
            Issue.record("A locked permanent save silently fell back to temporary storage")
        } catch WidgetSecretError.locked {}
        let kept = try await vault.list(in: scope)
        #expect(kept.count == 1 && kept.first?.storage == .session && kept.first?.alias == saved.alias)
        #expect(kept.first?.binding == nil && kept.first?.hasCurrentAccess == false)
    }

    @Test func cancelledReusedAndSupersededPrivateInputsCannotAttach() async throws {
        let scope = WidgetSecretScope(homeID: "fixture", ownerID: "test")
        let vault = WidgetSecretVault.session()
        for stale in [false, true] {
            let paste = try review(UUID().uuidString, explicit: true)
            if !stale { paste.discard() }
            do {
                _ = try await paste.save(at: 0, in: vault, scope: scope, temporary: false) { !stale }
                Issue.record("A dismissed paste acquired a reference")
            } catch {}
        }
        let empty = try await vault.list(in: scope)
        #expect(empty.isEmpty)
        let batch = try review("TOKEN=" + UUID().uuidString + "\nPASSWORD=" + UUID().uuidString)
        var checks = 0
        do {
            _ = try await batch.save(at: 0, in: vault, scope: scope, temporary: false) {
                checks += 1
                return checks == 1
            }
            Issue.record("A superseded paste acquired a reference")
        } catch ComposerSecretPaste.SaveError.savedButUnattached(let saved) {
            #expect(saved == batch.references.first)
        }
        let saved = try await vault.list(in: scope)
        #expect(saved.count == 1 && saved.first?.binding == nil)
        do {
            _ = try await batch.save(at: 1, in: vault, scope: scope, temporary: false) { true }
            Issue.record("A consumed private paste was reused")
        } catch {}
    }

    @Test func vaultReceivesTheExactValueWithoutSurroundingLabelsOrComments() async throws {
        let raw = UUID().uuidString
        let header = "-----BEGIN " + "EC PRIVATE KEY-----"
        let pem = header + "\n" + raw + "\n" + header.replacingOccurrences(of: "BEGIN", with: "END")
        let scope = WidgetSecretScope(homeID: "fixture", ownerID: "test")
        let cases = [
            ("TOKEN=" + raw + " # comment", raw, false),
            ("PASSWORD=" + raw + ";with,punctuation", raw + ";with,punctuation", false),
            ("PASSWORD=" + raw + "&lang=en", raw + "&lang=en", false),
            ("https://example.invalid/?token=" + raw + "&lang=en", raw, false),
            ("https://example.invalid/?lang=en&api_key=" + raw + "#details", raw, false),
            ("Authorization: Bearer " + raw, raw, false),
            ("API_KEY='" + raw + " private text'", raw + " private text", false),
            ("Save\nPRIVATE_KEY=" + pem + "\nThanks", pem, false),
            (" " + raw + "\n", " " + raw + "\n", true)
        ]
        for (text, value, explicit) in cases {
            let paste = try review(text, explicit: explicit)
            let vault = WidgetSecretVault(storage: .session, store: CheckingStore(expected: Data(value.utf8)))
            let saved = try await paste.save(at: 0, in: vault, scope: scope, temporary: false) { true }
            #expect(saved == paste.references.first)
        }
    }

    @Test func archivedAliasesCannotInjectAdditionalInstructions() throws {
        for value in ["secret-", "secret-0000000g", "SECRET-00000000", "secret-01234567\nrun",
                      "temp-", "temp-secret-123", "temp-temp-secret-12345678", "temp-secret-12345678\nrun"] {
            let data = try JSONEncoder().encode(value)
            #expect(throws: DecodingError.self) { _ = try JSONDecoder().decode(ComposerSecretReference.self, from: data) }
        }
    }

    @Test func durableQueueClaimsTheReviewedNamesBeforeClearingTheDraft() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer {
            ChatDrafts.flushPendingWrites()
            try? FileManager.default.removeItem(at: root)
        }
        let target = NativeTarget(homeID: "fixture", ownerID: "test", epoch: 1, conversationID: "main", taskID: "main",
                                  attemptID: "fixture", generation: 1, revision: 1, executionID: "fixture",
                                  sessionID: nil, turnID: nil)
        func load() -> ChatDrafts {
            let shelf = ChatDraftShelf(directory: root.appending(path: "Drafts"),
                                       attachments: ChatAttachmentStore(directory: root.appending(path: "Attachments")))
            return shelf.drafts(for: target)
        }
        let original = load()
        let name = try #require(ComposerSecretReference("secret-12345678"))
        original.draft.secretReferences = [name]
        ChatDrafts.flushPendingWrites()
        let chat = load()
        let draft = chat.draft
        #expect(draft.secretReferences == [name] && draft.text.isEmpty && draft.hasContent)
        let incomplete = ChatDelivery(id: "missing", text: draft.text, attachments: [], timestamp: .now)
        #expect(throws: (any Error).self) { try chat.stage(incomplete, from: draft, replacing: nil) }
        #expect(chat.deliveries.isEmpty && draft.hasContent)
        let message = ChatDelivery(id: "reviewed", text: draft.submissionText, attachments: [], timestamp: .now)
        try chat.stage(message, from: draft, replacing: nil)
        #expect(!draft.hasContent && !draft.hasReferences)
        ChatDrafts.flushPendingWrites()
        let restored = load()
        #expect(!restored.draft.hasContent && restored.deliveries.count == 1)
        #expect(restored.deliveries.first?.text == message.text && message.text.contains(name.alias))
    }
}
