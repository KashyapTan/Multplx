import SwiftUI

struct PersonalInstructionsSettings: View {
    @Bindable var model: PersonalInstructions
    let showAccounts: () -> Void
    @State private var confirmDiscard = false
    @Environment(\.settingsPageActive) private var active

    var body: some View {
        SettingsPage(.instructions) {
            VStack(alignment: .leading, spacing: 14) {
                if model.profileChanged {
                    Text("Codex profile changed or disconnected. Reconnect the original profile to see your draft, or discard it.")
                        .accessibilityIdentifier("instructions-profile-changed")
                    Button(model.hasUnsavedChanges ? "Discard draft…" : "Close file") {
                        if model.hasUnsavedChanges { confirmDiscard = true } else { model.cancel() }
                    }
                    .disabled(model.busy)
                    .accessibilityIdentifier("instructions-cancel")
                } else if let message = model.unavailableReason {
                    Text(verbatim: message)
                    Button("Models & accounts", action: showAccounts)
                        .accessibilityIdentifier("instructions-accounts")
                } else if let profile = model.profile {
                    if let issue = model.issue {
                        AstraLabel(issue, icon: "triangle-alert")
                            .accessibilityIdentifier("instructions-error")
                    }
                    if model.editing {
                        editor
                        footer(profile.source)
                    } else if model.busy {
                        ProgressView("Opening…").controlSize(.small)
                    } else {
                        Button("Open instructions") { Task { await model.open() } }
                            .disabled(!model.canOpen)
                            .accessibilityIdentifier("instructions-open")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } actions: {
            AstraInfoButton("About personal instructions") {
                Text("Codex uses this AGENTS.md for the orchestrator and workers across projects. Existing chats may keep earlier instructions.")
                Text("Multplx still controls roles, permissions and approvals.")
                Text("Codex may send these instructions to the model. Leave out passwords and other secrets.")
                if let profile = model.profile, !model.profileChanged {
                    Text(profile.source == .cli
                         ? "Saving also changes Codex CLI instructions outside Multplx."
                         : "This file applies only to Multplx.")
                }
            }
            .accessibilityIdentifier("instructions-info")
        }
        .astraAlert("Discard changes to personal instructions?", isPresented: $confirmDiscard) {
            Button("Keep draft", role: .cancel) {}
            Button("Discard changes", role: .destructive) {
                guard model.profileChanged, !model.busy else { return }
                model.cancel()
            }
        } message: {
            Text("You can reconnect the original Codex profile to continue editing this draft.")
        }
        .task(id: active ? model.profile : nil) {
            guard active, model.canOpen, model.issue == nil else { return }
            await model.open()
        }
    }

    @ViewBuilder private var editor: some View {
        PreferencesTextView(text: $model.draft)
            .disabled(model.busy || !active)
            .privacySensitive()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AstraStyle.base, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AstraStyle.line))
            .settingsTarget("instructions.editor")
        if let error = model.validationError {
            Text(error).foregroundStyle(.red).font(SettingsLayout.secondaryFont)
        } else if model.needsPrivateApproval {
            Text(model.draft.isEmpty
                 ? "Saving approves this file for Codex in Multplx and leaves it empty."
                 : "Save to let Codex use these preferences in Multplx.")
                .font(SettingsLayout.secondaryFont)
        } else if model.draft.isEmpty {
            Text(model.newFile
                 ? "Save your instructions to create AGENTS.md."
                 : "Saving an empty file clears your personal instructions.")
                .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
        }
    }

    private func footer(_ source: ProviderSignIn) -> some View {
        HStack(spacing: 10) {
            if source == .cli {
                Text("Shared with Codex CLI")
                    .accessibilityIdentifier("instructions-scope")
            }
            if model.saved {
                AstraLabel("Saved", icon: "check").accessibilityIdentifier("instructions-saved")
            }
            let size = model.draft.utf8.count
            if size >= model.limit * 9 / 10 {
                Text("\(size.formatted()) / \(model.limit.formatted()) bytes")
                    .monospacedDigit().accessibilityLabel("\(size) of \(model.limit) bytes")
            }
            Spacer(minLength: 0)
            Button("Revert") { Task { await model.revert() } }
                .disabled(model.busy || (!model.hasUnsavedChanges && !model.conflict))
                .accessibilityIdentifier("instructions-revert")
                .settingsTarget("instructions.revert")
            Button(model.busy ? "Saving…" : "Save") { Task { await model.save() } }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(AstraButtonStyle(primary: true))
                .disabled(!model.canSave || !active)
                .accessibilityIdentifier("instructions-save")
                .settingsTarget("instructions.save")
        }
        .font(SettingsLayout.secondaryFont).foregroundStyle(AstraStyle.muted)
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
        scroll.focusRingType = .none
        scroll.drawsBackground = false
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.focusRingType = .none
        editor.delegate = context.coordinator
        editor.drawsBackground = false
        editor.font = .astra(ofSize: 14)
        editor.textContainerInset = CGSize(width: 17, height: 22)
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
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        if editor.isEditable != context.environment.isEnabled { editor.isEditable = context.environment.isEnabled }
        // AppKit can report the plain text view and its scroll view as
        // disabled even while the editor accepts keyboard input.
        editor.setAccessibilityEnabled(editor.isEditable)
        scroll.setAccessibilityEnabled(editor.isEditable)
        if !editor.hasMarkedText(), !editor.string.utf8.elementsEqual(text.utf8) {
            context.coordinator.history.removeAllActions()
            editor.string = text
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.delegate = nil
        coordinator.history.removeAllActions()
        editor.string = ""
    }
}
