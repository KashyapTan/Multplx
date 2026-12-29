import SwiftUI

struct AgentHandoffButton: View {
    let review: AgentHandoff
    @Environment(NativeHostStore.self) private var host
    @EnvironmentObject private var controller: ChatController
    @State private var presented: AgentHandoff?

    var body: some View {
        WorkspaceToolbarButton(symbol: "handoff", label: "Handoff") {
            presented = review
        }
        .foregroundStyle(AstraStyle.muted)
        .keyboardShortcut("h", modifiers: [.command, .control])
        .accessibilityHint("Choose a model to continue this task")
        .accessibilityIdentifier("agent-handoff")
        .disabled(!host.hasLiveSnapshot || review.current(in: host.snapshot) == nil ||
                  review.source.handoffPending || host.pendingTransfers.contains(review.id))
        .sheet(item: $presented) {
            AgentHandoffPicker(review: $0, host: host, controller: controller)
        }
    }
}

/// Choosing a model never writes preferences or interrupts a turn. The only
/// write is the single confirmed continuation, bound to the reviewed account.
struct AgentHandoffPicker: View {
    let review: AgentHandoff
    let host: NativeHostStore
    let controller: ChatController
    @Environment(\.dismiss) private var dismiss
    @State private var selection: AgentHandoff.Selection?
    @State private var note = ""
    @State private var outcome: MutationOutcome?
    @State private var error: String?
    @State private var checking = false
    @State private var submittedID: String?

    private var sending: Bool { outcome == .pending }
    private var locked: Bool { sending || outcome == .uncertain || outcome == .confirmed }
    private var live: NativeAgent? { review.current(in: host.snapshot) }
    private var tooLong: Bool {
        note.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count > AgentHandoff.noteLimit
    }

    var body: some View {
        let options = host.snapshot.map(review.destinations) ?? []
        let valid = selection.map { options.contains(where: $0.matches) } == true
        let count = options.reduce(0) { $0 + $1.models.count }
        let bounds = ModelEditor.Bounds(count: count, available: NSScreen.main?.visibleFrame.size ?? CGSize(width: 900, height: 720))
        VStack(alignment: .leading, spacing: 0) {
            heading
            Divider()
            if !options.isEmpty {
                ModelChoiceGroups(role: .current, options: options, choice: selection?.choice,
                                  preferred: CGSize(width: bounds.width - 40, height: max(106, bounds.height - 256)),
                                  select: choose)
                    .layoutPriority(-1)
                    .padding(.horizontal, 20).padding(.vertical, 16)
                    .disabled(locked)
            }
            if !options.isEmpty || !note.isEmpty {
                TextField("Direction for the new model (optional)", text: $note, axis: .vertical)
                    .accessibilityIdentifier("handoff-note")
                    .lineLimit(1...3).astraField()
                    .padding(.horizontal, 20)
                    .disabled(locked)
            }
            if let message = feedback(empty: options.isEmpty, valid: valid) {
                feedbackRow(message)
            } else {
                disclosure
            }
            Divider()
            footer(valid: valid)
        }
        .frame(minWidth: min(340, bounds.width), idealWidth: bounds.width, maxWidth: bounds.width)
        .frame(maxHeight: bounds.height)
        .astraPanel()
        .buttonStyle(AstraButtonStyle())
        .interactiveDismissDisabled(sending)
        .astraModalClose(disabled: sending)
    }

    private var heading: some View {
        let recipient = selection?.choice.harness.settingsName ?? "another model"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Handoff").font(SettingsLayout.sectionFont.weight(.semibold)).fixedSize().accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if let provider = ChatHarness(rawValue: review.source.provider) {
                    model(provider, review.source.handoffModel)
                }
                if let choice = selection?.choice {
                    AstraIcon("arrow-right", size: 14).foregroundStyle(AstraStyle.muted)
                    model(choice.harness, choice.model)
                }
            }
            Text(review.stopsLiveTurn
                 ? "Stop the current turn and continue this task with \(recipient)."
                 : "Continue this task with \(recipient) in the same workspace.")
                .foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
    }

    private func model(_ provider: ChatHarness, _ model: String?) -> some View {
        let label = [provider.settingsName, model].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 6) {
            ProviderMark(provider: provider, size: 15)
            Text(verbatim: model ?? provider.settingsName)
                .font(SettingsLayout.secondaryFont).lineLimit(1).truncationMode(.middle)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(label).help(label)
    }

    private var disclosure: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("Shares the task brief, recent guidance and progress.")
                    .fixedSize(horizontal: false, vertical: true)
                AstraInfoButton("What gets shared?", detail:
                    "The new model also gets recent decisions, answers awaiting a reply and your note. Drafts, attachments, approvals and raw tool output stay out of the handoff. Project access stays the same. Multplx notifies the direct parent and the chat that started this branch.")
            }
            if live?.handoffAccountChanged == true, let selection, selection.provider.id == review.source.provider {
                let masked = ProviderAccount.maskedLabel(selection.provider.accountDisplay, provider: selection.provider.id)
                Text(verbatim: masked.map { "Different account · " + $0 } ?? "Uses a different connected account.")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("handoff-account")
            }
        }
        .font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
        .padding(.horizontal, 20).padding(.vertical, 10)
    }

    private func feedback(empty: Bool, valid: Bool) -> String? {
        guard !sending else { return nil }
        if outcome == .uncertain { return "Handoff unconfirmed. Check the latest activity before trying again." }
        guard host.hasLiveSnapshot else { return "Waiting for the workspace to reconnect." }
        guard let live else { return "This conversation changed. Reopen Handoff to review the current turn." }
        if live.handoffPending { return "Waiting for the current turn to stop." }
        if !live.canHandoff { return live.handoffUnavailable ?? "Handoff is unavailable for this task." }
        if empty { return "No other model is available for this task. Check Models & accounts in Settings." }
        if selection != nil && !valid { return "The available models or account changed. Choose a model again." }
        if tooLong { return "Shorten your direction to 4,096 bytes or fewer." }
        return error
    }

    private func feedbackRow(_ message: String) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: message).font(.astra(.callout)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("handoff-feedback")
            if !tooLong {
                Button(checking ? "Checking…" : "Check status", action: check)
                    .fixedSize().disabled(checking)
                    .accessibilityIdentifier("handoff-check")
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    private func footer(valid: Bool) -> some View {
        HStack(spacing: 10) {
            if valid, let selection {
                controls(selection).disabled(locked)
            }
            Spacer(minLength: 0)
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction).fixedSize()
                .disabled(sending).accessibilityIdentifier("handoff-cancel")
            Button(sending ? "Handing off…" : "Handoff", action: confirm)
                .buttonStyle(AstraButtonStyle(primary: true)).fixedSize()
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!valid || tooLong || locked || checking || !host.hasLiveSnapshot)
                .help("Handoff (⌘↩)")
                .accessibilityIdentifier("handoff-confirm")
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    @ViewBuilder private func controls(_ selected: AgentHandoff.Selection) -> some View {
        let choice = selected.choice
        let efforts = choice.efforts(in: selected.provider)
        if !efforts.isEmpty {
            ViewThatFits(in: .horizontal) {
                Text("Reasoning effort").fixedSize()
                Text("Effort").fixedSize()
                Color.clear.frame(width: 0, height: 0)
            }
            ModelEffortPicker(efforts: efforts, selection: choice.effort == "default" ? nil : choice.effort) { level in
                guard selection == selected, !locked else { return }
                selection?.choice.effort = level ?? "default"
            }
        }
        let controls = (selected.provider.controls[choice.model] ?? []).filter { !$0.isServiceTier && !$0.values.isEmpty }
        if !controls.isEmpty {
            AstraMenu("Model options", icon: "sliders-horizontal", style: .iconOnly, items: controls.flatMap { control in
                [AstraMenuItem.header(control.name)] + control.menuItems(selection: choice.options?[control.id]) { value in
                    guard selection == selected, !locked else { return }
                    selection?.choice.setOption(control.id, value)
                }
            })
            .accessibilityIdentifier("handoff-options")
        }
    }

    private func choose(_ choice: ModelChoice?, provider: NativeProviderInfo?) {
        guard !locked, let choice, let provider else { return }
        error = nil
        if selection?.choice.harness == choice.harness, selection?.choice.model == choice.model,
           selection?.provider.matchesModelReview(provider) == true { return }
        selection = AgentHandoff.Selection(choice: choice, provider: provider)
    }

    private func confirm() {
        guard let selection, !locked, !checking, host.hasLiveSnapshot, let snapshot = host.snapshot,
              review.request(selection, note: note, in: snapshot) != nil else { return }
        let id = UUID().uuidString
        let direction = note
        submittedID = id
        outcome = .pending
        error = nil
        Task {
            do {
                try await controller.handoff(review, selection: selection, note: direction, id: id)
                outcome = .confirmed
                dismiss()
            } catch {
                outcome = (error as? NativeHostError)?.code == "invalid_request" ? .failed : MutationOutcome.afterDispatch(error)
                self.error = error.localizedDescription
            }
        }
    }

    private func check() {
        guard !checking, !sending else { return }
        checking = true
        Task {
            defer { checking = false }
            await host.refresh()
            if let submittedID, host.hasLiveSnapshot,
               let live = host.snapshot?.agents.first(where: { $0.id == review.source.id }),
               live.handoffID == submittedID, live.receivedHandoff(from: review.source) {
                dismiss()
            } else if outcome != .uncertain {
                error = nil
            }
        }
    }
}
