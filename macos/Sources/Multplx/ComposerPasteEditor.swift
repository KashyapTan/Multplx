import AppKit
import UniformTypeIdentifiers

/// Commit exactly the checked text, without giving AppKit a second chance
/// to fetch a changed pasteboard or a different representation.
@MainActor enum ComposerPasteboard {
    enum Reading {
        case paste(ComposerPaste)
        case attachments([ChatAttachmentSource])
    }

    static func read(_ board: NSPasteboard, asSecret: Bool = false, attachments: Bool = false,
                     context: ComposerPaste.Context = .ordinary) -> Reading {
        let version = board.changeCount
        let unreadable = Reading.paste(.refused(ComposerPaste.unreadable))
        guard let items = board.pasteboardItems, !items.isEmpty else { return unreadable }
        var text: [String] = []
        var bytes = 0
        for item in items {
            let type = item.types.contains(.string) ? .string : item.types.first { type in
                UTType(type.rawValue)?.conforms(to: .plainText) == true
            } ?? (item.types.contains(.URL) ? .URL : nil)
            if let type {
                guard let string = item.string(forType: type) else { return unreadable }
                bytes += string.utf8.count
                guard bytes <= ComposerPaste.limit else { return .paste(.refused(ComposerPaste.tooLarge)) }
                text.append(string)
            }
        }
        guard version == board.changeCount else { return unreadable }
        if asSecret && text.count != items.count { return unreadable }
        let result = ComposerPaste.inspect(text.joined(separator: "\n"), asSecret: asSecret, context: context)
        // Always check text before reading any file URL or image payload.
        guard case .text = result else { return .paste(result) }
        if attachments && !asSecret {
            for item in items where item.types.contains(.fileURL) {
                guard let path = item.string(forType: .fileURL),
                      case .text = ComposerPaste.inspect(path.removingPercentEncoding ?? path) else {
                    return .paste(.refused("This file reference may contain a secret. Paste plain text separately."))
                }
            }
            let sources = ChatAttachmentSource.read(items: items)
            guard version == board.changeCount else { return unreadable }
            if !sources.isEmpty { return .attachments(sources) }
        }
        return text.isEmpty ? unreadable : .paste(result)
    }
}

/// Shared by Home, Chat, Side Chat, queued edits and the smaller reply editors.
class ComposerPasteEditor: NSTextView {
    var onAttachments: (([ChatAttachmentSource]) -> Void)?
    var onSecret: ((ComposerSecretPaste, NSRange) -> Void)?
    var onPasteProblem: ((String) -> Void)?
    var pasteboard: () -> NSPasteboard = { .general }
    private var insertingCheckedText = false

    override func paste(_ sender: Any?) { pasteFromClipboard(attachments: true) }
    override func pasteAsPlainText(_ sender: Any?) { pasteFromClipboard() }
    override func pasteAsRichText(_ sender: Any?) { pasteFromClipboard() }

    @objc func pasteSecret(_ sender: Any?) { pasteFromClipboard(asSecret: true) }

    private func pasteFromClipboard(asSecret: Bool = false, attachments: Bool = false) {
        guard isEditable else { return }
        _ = read(pasteboard(), asSecret: asSecret, attachments: attachments)
    }

    override func readSelection(from pboard: NSPasteboard) -> Bool { read(pboard) }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        read(pboard)
    }

    private func read(_ board: NSPasteboard, asSecret: Bool = false, attachments: Bool = false) -> Bool {
        guard isEditable else { return false }
        let range = selectedRange()
        let context = ComposerPaste.context(in: string, at: range.location)
        switch ComposerPasteboard.read(board, asSecret: asSecret, attachments: attachments && onAttachments != nil,
                                       context: context) {
        case .attachments(let files):
            onAttachments?(files)
        case .paste(.text(let text)):
            insertChecked(text, at: range)
        case .paste(let protected):
            handle(protected, at: range)
        }
        return true
    }

    func insertRemainder(of paste: ComposerSecretPaste, at range: NSRange) {
        insertChecked(paste.remainder, at: range)
    }

    /// An ordinary plain-text edit keeps selection, undo and IME behavior.
    private func insertChecked(_ text: String, at range: NSRange) {
        guard !text.isEmpty, isEditable, Range(range, in: string) != nil else { return }
        insertingCheckedText = true
        defer { insertingCheckedText = false }
        breakUndoCoalescing()
        super.insertText(text, replacementRange: range)
        breakUndoCoalescing()
    }

    private func handle(_ result: ComposerPaste, at range: NSRange) {
        switch result {
        case .review(let paste):
            guard let onSecret else {
                paste.discard()
                onPasteProblem?("Secret paste blocked. Use Paste Secret in the message composer.")
                return
            }
            onSecret(paste, range.location == NSNotFound ? selectedRange() : range)
        case .refused(let reason): onPasteProblem?(reason)
        case .text: break
        }
    }

    // Services, drag-and-drop and some input methods supply a replacement
    // directly. Veto before the text system records an edit or informs a delegate.
    private func accepts(_ value: String?, at range: NSRange) -> Bool {
        guard !insertingCheckedText, let value, value.utf8.count > 1 else { return true }
        let location = range.location == NSNotFound ? selectedRange().location : range.location
        let result = ComposerPaste.inspect(value, context: ComposerPaste.context(in: string, at: location))
        if case .text = result { return true }
        if isEditable { handle(result, at: range) }
        return false
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let text = (insertString as? NSAttributedString)?.string ?? insertString as? String
        guard accepts(text, at: replacementRange) else { return }
        super.insertText(insertString, replacementRange: replacementRange)
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        accepts(replacementString, at: affectedCharRange)
            && super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }

    override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        if let replacements = replacementStrings {
            for (range, text) in zip(affectedRanges, replacements) where !accepts(text, at: range.rangeValue) {
                return false
            }
        }
        return super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(pasteSecret(_:)) { return isEditable && onSecret != nil }
        if item.action == #selector(paste(_:)), isEditable, onAttachments != nil,
           ChatAttachmentSource.canRead(from: pasteboard()) { return true }
        return super.validateUserInterfaceItem(item)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let original = super.menu(for: event)
        guard let menu = original?.copy() as? NSMenu, isEditable, onSecret != nil else { return original }
        let item = NSMenuItem(title: "Paste Secret…", action: #selector(pasteSecret(_:)), keyEquivalent: "v")
        item.target = self
        item.keyEquivalentModifierMask = [.control, .command]
        let index = menu.items.firstIndex { $0.action == #selector(paste(_:)) }.map { $0 + 1 } ?? 0
        menu.insertItem(item, at: index)
        return menu
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isEditable, onSecret != nil, let window, window.firstResponder === self, window.attachedSheet == nil,
           event.type == .keyDown, event.charactersIgnoringModifiers?.lowercased() == "v",
           event.modifierFlags.intersection([.command, .control, .shift, .option]) == [.control, .command] {
            if !event.isARepeat { pasteSecret(nil) }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
