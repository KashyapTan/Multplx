import SwiftUI

struct UserPreferencesSettings: View {
    @Bindable var model: PersonalInstructions
    var application: ApplicationPreferences?
    let showAccounts: () -> Void

    var body: some View {
        AstraScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("User Preferences")
                    .font(.system(size: 22, weight: .semibold)).accessibilityAddTraits(.isHeader)

                if let application, application.available {
                    ApplicationReview(model: application).disabled(model.locked)
                }

                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        AstraLabel("Personal instructions", icon: "file-text")
                            .font(.headline).accessibilityAddTraits(.isHeader)
                        AstraInfoButton("About personal instructions", detail: "Multplx still controls roles, permissions and approvals.")
                    }
                    Text("Applies to the Codex orchestrator and workers across projects.").foregroundStyle(AstraStyle.muted)
                    Divider()
                    if model.profileChanged {
                        Text("Codex profile changed or disconnected. Reconnect the original profile to see your draft, or cancel to discard it.")
                            .accessibilityIdentifier("instructions-profile-changed")
                        cancel
                    } else if let message = model.unavailableReason {
                        Text(verbatim: message)
                        Button("Models & accounts", action: showAccounts)
                            .accessibilityIdentifier("instructions-accounts")
                    } else if let profile = model.profile {
                        scope(profile.source)
                        if let issue = model.issue {
                            AstraLabel(issue, icon: "triangle-alert")
                                .accessibilityIdentifier("instructions-error")
                        }
                        if model.editing {
                            editor
                        } else {
                            HStack {
                                Button(model.busy ? "Opening…" : "Edit instructions") {
                                    Task { await model.open() }
                                }
                                .buttonStyle(AstraButtonStyle(primary: true))
                                .disabled(!model.canOpen)
                                .accessibilityIdentifier("instructions-open")
                                if model.saved {
                                    AstraLabel("Saved", icon: "check").foregroundStyle(AstraStyle.muted)
                                        .accessibilityIdentifier("instructions-saved")
                                }
                            }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18).astraCard()

                if model.profile != nil && !model.profileChanged {
                    AstraLabel("Codex may send these instructions to the model. Leave out passwords and other secrets.", icon: "credentials")
                        .font(.callout).foregroundStyle(AstraStyle.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: RuntimeSetup.optionsWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onDisappear { if !model.locked { model.cancel() } }
    }

    private func scope(_ source: ProviderSignIn) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("AGENTS.md").font(.system(.body, design: .monospaced))
                Text(source == .cli ? "Shared with Codex CLI" : "Multplx only")
                    .font(.caption.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(AstraStyle.hover, in: Capsule())
                    .accessibilityIdentifier("instructions-scope")
            }
            Text(source == .cli
                 ? "Saving also changes Codex instructions outside Multplx. Existing chats may keep earlier instructions."
                 : "Existing chats may keep earlier instructions.")
                .font(.callout).foregroundStyle(AstraStyle.muted)
        }
    }

    private var cancel: some View {
        Button("Cancel") { model.cancel() }
            .disabled(model.busy)
            .accessibilityIdentifier("instructions-cancel")
    }

    @ViewBuilder private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.needsPrivateApproval {
                Text(model.draft.isEmpty
                     ? "Saving approves this file for Codex in Multplx and leaves it empty."
                     : "Save to let Codex use these preferences in Multplx.")
                    .font(.callout)
            } else if model.draft.isEmpty {
                Text(model.newFile
                     ? "No file yet. Add your preferences and save to create AGENTS.md."
                     : "Saving an empty file clears your personal instructions.")
                    .font(.callout).foregroundStyle(AstraStyle.muted)
            }
            PreferencesTextView(text: $model.draft)
                .disabled(model.busy)
                .privacySensitive()
                .frame(height: 245)
                .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(AstraStyle.line))
            let size = model.draft.utf8.count
            if let error = model.validationError {
                Text(error).foregroundStyle(.red).font(.callout)
            }
            HStack(spacing: 10) {
                if size >= model.limit * 9 / 10 {
                    Text("\(size.formatted()) / \(model.limit.formatted()) bytes")
                        .font(.caption.monospacedDigit()).foregroundStyle(AstraStyle.muted)
                        .accessibilityLabel("\(size) of \(model.limit) bytes")
                }
                Spacer(minLength: 0)
                cancel
                Button(model.busy ? "Saving…" : "Save") { Task { await model.save() } }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(!model.canSave)
                    .accessibilityIdentifier("instructions-save")
            }
        }
    }
}

/// Use a separate undo history and plain text. Never share an editor with the chat composer.
private struct PreferencesTextView: NSViewRepresentable {
    @Binding var text: String

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        let history = UndoManager()
        init(_ text: Binding<String>) { self.text = text }
        func undoManager(for view: NSTextView) -> UndoManager? { history }
        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView, editor.isEditable {
                text.wrappedValue = editor.string
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollablePlainDocumentContentTextView()
        scroll.drawsBackground = false
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.delegate = context.coordinator
        editor.drawsBackground = false
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = CGSize(width: 9, height: 12)
        editor.isHorizontallyResizable = false
        editor.textContainer?.widthTracksTextView = true
        scroll.hasHorizontalScroller = false
        scroll.installAstraScrollers()
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        if #available(macOS 15, *) { editor.writingToolsBehavior = .none }
        editor.setAccessibilityIdentifier("instructions-editor")
        editor.setAccessibilityLabel("Personal instructions, AGENTS.md")
        editor.setAccessibilityHelp("Plain text up to 64 KB. Command-S saves changes.")
        DispatchQueue.main.async { [weak editor] in
            guard let editor, let window = editor.window, window.isKeyWindow else { return }
            window.makeFirstResponder(editor)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        if editor.isEditable != context.environment.isEnabled { editor.isEditable = context.environment.isEnabled }
        if !editor.hasMarkedText(), !editor.string.utf8.elementsEqual(text.utf8) { editor.string = text }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.delegate = nil
        coordinator.history.removeAllActions()
        editor.string = ""
    }
}
