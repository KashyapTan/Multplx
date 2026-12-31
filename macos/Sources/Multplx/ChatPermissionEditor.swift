import SwiftUI

/// Only the reviewed conversation can change here. Its model, effort and
/// provider options pass through unchanged, including during queue recovery.
struct ChatPermissionEditor: View {
    let host: NativeHostStore
    let review: AgentSettings
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ChatPermissionDraft
    @State private var confirmExpansion = false
    @State private var confirmDiscard = false
    @State private var submission: MutationOutcome?
    @State private var issue: String?

    init(host: NativeHostStore, review: AgentSettings) {
        self.host = host
        self.review = review
        _draft = State(initialValue: ChatPermissionDraft(review))
    }

    private var saving: Bool { submission == .pending }
    private var changed: Bool {
        draft.permission != draft.original || (draft.pinReadOnly && draft.workers?.limit != .readOnly)
    }

    private var valid: Bool {
        guard let choice = review.choice, let permission = draft.permission else { return false }
        return review.matchesSelection(choice, permission: permission, host: host)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Conversation permissions").font(SettingsLayout.sectionFont).accessibilityAddTraits(.isHeader)
                Spacer()
                AstraIconButton("Close", icon: "x", action: close).disabled(saving)
            }
            Text(verbatim: review.name + " · Future turns").foregroundStyle(AstraStyle.muted)
                .lineLimit(2).truncationMode(.middle)
            choices
            details
            Divider()
            HStack {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("chat-permission-cancel")
                Spacer()
                Button(saving ? "Saving…" : "Save") {
                    if draft.permission?.expands(draft.original) == true { confirmExpansion = true }
                    else { Task { await save() } }
                }
                .buttonStyle(AstraButtonStyle(primary: true)).keyboardShortcut(.defaultAction)
                .disabled(!changed || !valid || submission == .uncertain)
                .accessibilityIdentifier("chat-permission-save")
            }.disabled(saving)
        }
        .font(.astra(.body)).padding(22).frame(width: 460)
        .astraPanel().buttonStyle(AstraButtonStyle())
        .interactiveDismissDisabled(saving || changed)
        .astraModalClose(disabled: saving) { close() }
        .astraAlert("Discard changes?", isPresented: $confirmDiscard) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard changes", role: .destructive) { dismiss() }
        }
        .astraAlert(draft.permission == .fullAccess ? "Allow full access?" : "Allow workspace edits?",
                    isPresented: $confirmExpansion, presenting: draft.permission) { permission in
            Button("Cancel", role: .cancel) {}
            Button(permission == .fullAccess ? "Allow full access and save" : "Allow edits and save") {
                Task { await save(confirmed: permission) }
            }
        } message: { permission in
            Text("\(review.name) · Future turns\n\n\(permission.detail)")
        }
    }

    private var choices: some View {
        HStack(spacing: 1) {
            ForEach(review.availablePermissions) { value in
                AstraSegment(title: value.title, selected: value == draft.permission) {
                    draft.select(value)
                }
                .disabled(review.reductionOnly && value == .fullAccess)
                .help(value.detail)
                .accessibilityIdentifier("chat-permission-" + value.rawValue)
            }
        }
        .padding(3).astraCard(radius: 11)
        .disabled(saving || submission == .uncertain)
        .accessibilityElement(children: .contain).accessibilityLabel("Access for this conversation")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let permission = draft.permission { Text(permission.detail) }
            if let summary = draft.workerSummary {
                Text(verbatim: summary).accessibilityIdentifier("chat-permission-workers")
            }
            if draft.canLimitWorkers {
                Button("Limit new workers to Read only") { draft.select(.readOnly) }
                    .astraButtonStyle(.link).disabled(saving || submission == .uncertain)
                    .accessibilityIdentifier("chat-permission-limit-workers")
            }
            if review.reductionOnly {
                Text("Choose a lower level. Saving leaves messages paused until you select Resume queue.")
            } else if let notice = review.permissionNotice {
                Text(notice).foregroundStyle(AstraStyle.muted)
            }
            if let issue {
                Text(issue).textSelection(.enabled)
            } else if changed && !valid && !saving {
                Text("The conversation changed. Reopen Permissions to review the current access.")
            }
        }
        .font(.astra(.callout)).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func close() {
        guard !saving else { return }
        if changed { confirmDiscard = true } else { dismiss() }
    }

    private func save(confirmed: AgentPermission? = nil) async {
        guard !saving, submission != .uncertain, changed, valid,
              let choice = review.choice, let permission = draft.permission,
              !permission.expands(draft.original) || confirmed == permission else { return }
        submission = .pending
        issue = nil
        guard await host.readySnapshot(for: review.id) != nil, valid else {
            submission = .cancelled
            issue = "The conversation changed. Reopen Permissions before trying again."
            return
        }
        do {
            try await review.save(choice, permission: permission, allowEditing: confirmed == permission,
                                  pinReadOnly: draft.pinReadOnly, permissionOnly: true, host: host)
            submission = .confirmed
            dismiss()
        } catch {
            submission = MutationOutcome.afterDispatch(error)
            issue = submission == .uncertain
                ? "Save unconfirmed. Close this editor and refresh Settings to check access."
                : "Couldn’t save permissions. Reopen Settings to check the conversation and account."
        }
    }
}
