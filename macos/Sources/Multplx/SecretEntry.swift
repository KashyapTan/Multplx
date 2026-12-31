import SwiftUI

/// A custom name is public. Only add a new character to its visible preview
/// when it came from a corresponding single keypress. The native editor
/// obscures every other insertion, including a paste over a selection.
@MainActor @Observable
final class SecretNameDraft {
    private(set) var text = ""
    private(set) var issue: String?

    func clear() {
        text = ""
        issue = nil
    }

    func accept(_ candidate: String, event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            issue = "Type the name here. Paste the token below."
            return false
        }
        let deleting = event.keyCode == 51 || event.keyCode == 117
        let key = event.characters?.utf8
        guard candidate.utf8.count <= 21, deleting || key?.count == 1,
              candidate.utf8.allSatisfy({ (97...122).contains($0) || $0 == 45 }) else {
            issue = "Use lowercase letters and one optional hyphen."
            return false
        }
        let old = Array(text.utf8)
        let next = Array(candidate.utf8)
        let inserted = deleting ? 0 : 1
        // Apart from the typed character, every byte must already be a
        // verified prefix or suffix. This also supports edits in the middle.
        guard next.count >= inserted, next.count - inserted <= old.count,
              (0...(next.count - inserted)).contains(where: { position in
                  (deleting || next[position] == key?.first) &&
                      old.starts(with: next.prefix(position)) &&
                      old.suffix(next.count - position - inserted).elementsEqual(next.dropFirst(position + inserted))
              }) else {
            issue = "Type the name here. Paste the token below."
            return false
        }
        text = candidate
        issue = nil
        return true
    }
}

/// SwiftUI keeps only a weak link to the native editor. There is no text
/// binding, draft or way to repopulate a saved value.
@MainActor
final class SecretEntryHandle {
    weak var field: SecretEntryField?

    func takeInput() -> WidgetSecretInput? {
        guard let field else { return nil }
        defer { field.clear() }
        return WidgetSecretInput(field.currentEditor()?.string ?? field.stringValue)
    }

    /// A raw token pasted into the address field stays obscured, too. Only
    /// an exact, validated HTTPS address can advance to the review screen.
    func takeDestination() -> String? {
        guard let field else { return nil }
        defer { field.clear() }
        let address = field.currentEditor()?.string ?? field.stringValue
        return WidgetSecretBinding.validDestination(address) ? address : nil
    }

    func clear() { field?.clear() }

    func focus() {
        guard let field, field.isEnabled else { return }
        field.window?.makeFirstResponder(field)
    }
}

final class SecretEntryField: NSSecureTextField {
    var submit: (() -> Void)?
    var lengthChanged: ((Int) -> Void)?
    var nameDraft: SecretNameDraft?

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        drawsBackground = false
        font = .astra(ofSize: 14)
        usesSingleLineMode = true
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setAccessibilityProtectedContent(true)
        (cell as? NSSecureTextFieldCell)?.echosBullets = true
        cell?.allowsUndo = false
        cell?.sendsActionOnEndEditing = false
        isAutomaticTextCompletionEnabled = false
        if #available(macOS 15.2, *) { allowsWritingTools = false }
        target = self
        action = #selector(entered)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func entered() {
        if isEnabled { submit?() }
    }

    override class var restorableStateKeyPaths: [String] { [] }
    override func accessibilityValue() -> String? { nil }
    override func accessibilitySelectedText() -> String? { nil }
    override func accessibilityString(for range: NSRange) -> String? { nil }
    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? { nil }
    override func accessibilityRTF(for range: NSRange) -> Data? { nil }

    var byteCount: Int { (currentEditor()?.string ?? stringValue).utf8.count }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        if let nameDraft {
            let candidate = currentEditor()?.string ?? stringValue
            if candidate != nameDraft.text, !nameDraft.accept(candidate, event: NSApp?.currentEvent) {
                stringValue = nameDraft.text
                currentEditor()?.string = nameDraft.text
            }
        }
        // The archive API measures its passphrases in UTF-8 bytes.
        lengthChanged?(byteCount)
    }

    override func textShouldBeginEditing(_ textObject: NSText) -> Bool {
        guard let editor = textObject as? NSTextView, super.textShouldBeginEditing(textObject) else { return false }
        editor.allowsUndo = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.inlinePredictionType = .no
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        if #available(macOS 15, *) {
            editor.writingToolsBehavior = .none
            editor.mathExpressionCompletionType = .no
        }
        return true
    }

    func clear() {
        currentEditor()?.string = ""
        abortEditing()
        stringValue = ""
    }
}

struct SecretEntry: NSViewRepresentable {
    enum Purpose {
        case token, destination, setup, confirmation, unlock, name

        var label: String {
            switch self {
            case .token: "Secret value"
            case .destination: "HTTPS destination"
            case .setup: "New vault passphrase"
            case .confirmation: "Confirm vault passphrase"
            case .unlock: "Vault passphrase"
            case .name: "Custom secret name"
            }
        }

        var identifier: String {
            switch self {
            case .token: "secret-input"
            case .destination: "secret-destination"
            case .setup: "secret-setup"
            case .confirmation: "secret-confirm-passphrase"
            case .unlock: "secret-unlock"
            case .name: "secret-custom-name"
            }
        }

        var placeholder: String {
            switch self {
            case .token: "Type or paste a token"
            case .destination: "Paste the full HTTPS address"
            case .name: "Type a short name, such as build-test"
            case .setup, .confirmation, .unlock: label
            }
        }
    }

    let handle: SecretEntryHandle
    let purpose: Purpose
    var lengthChanged: ((Int) -> Void)?
    var nameDraft: SecretNameDraft?
    let submit: () -> Void

    func makeNSView(context: Context) -> SecretEntryField {
        let field = SecretEntryField(frame: .zero)
        field.focusRingType = .none
        field.setAccessibilityLabel(purpose.label)
        field.setAccessibilityIdentifier(purpose.identifier)
        field.placeholderString = purpose.placeholder
        handle.field = field
        return field
    }

    func updateNSView(_ field: SecretEntryField, context: Context) {
        field.isEnabled = context.environment.isEnabled
        field.submit = submit
        field.lengthChanged = lengthChanged
        field.nameDraft = nameDraft
    }

    static func dismantleNSView(_ field: SecretEntryField, coordinator: ()) {
        field.submit = nil
        field.lengthChanged = nil
        field.nameDraft = nil
        field.clear()
    }
}
