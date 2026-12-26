import SwiftUI

private enum ModelSheetSelection: EnvironmentKey {
    static var defaultValue: Binding<ModelReview?>? { nil }
}

private extension EnvironmentValues {
    var modelSheetSelection: Binding<ModelReview?>? {
        get { self[ModelSheetSelection.self] }
        set { self[ModelSheetSelection.self] = newValue }
    }
}

/// Present from the stable container. Rows may move or disappear while the
/// picker is open, including when an answer arrives from another window.
private struct ModelRequestSheet: ViewModifier {
    let decisions: ModelDecisionState
    let selection: Binding<ModelReview?>?
    let onDismiss: (() -> Void)?
    @State private var local: ModelReview?

    func body(content: Content) -> some View {
        let presented = selection ?? $local
        content.environment(\.modelSheetSelection, presented)
            .sheet(item: presented, onDismiss: onDismiss) {
                ModelRequestPicker(review: $0, decisions: decisions)
            }
    }
}

extension View {
    func modelRequestSheet(decisions: ModelDecisionState, selection: Binding<ModelReview?>? = nil,
                           onDismiss: (() -> Void)? = nil) -> some View {
        modifier(ModelRequestSheet(decisions: decisions, selection: selection, onDismiss: onDismiss))
    }
}

/// Closing the sheet preserves the local draft. The pending batch stays
/// in the host snapshot and is reachable from both Chat and Inbox.
struct ModelRequestButton: View {
    let request: NativeModelRequest
    @ObservedObject var controller: ChatController
    var compact = false
    var inbox = false
    @Environment(\.modelSheetSelection) private var selection
    @State private var restoreIssue: String?

    var body: some View {
        let decisions = controller.modelDecisions
        if let parent = decisions.archivedParent(for: request) {
            let restoring = decisions.sending.contains(request)
            VStack(alignment: .leading, spacing: 6) {
                Text(request.title).font(.astra(.headline))
                Text("Restore \(parent.name) to choose models. Restoring the entry won’t start a turn.")
                Button(restoring ? "Restoring…" : "Restore entry") {
                    guard !decisions.sending.contains(request) else { return }
                    restoreIssue = nil
                    Task { restoreIssue = await decisions.restoreParent(for: request) }
                }
                .disabled(!controller.hasLiveSnapshot || restoring)
                .accessibilityIdentifier("model-restore-parent")
                if let restoreIssue { Text(restoreIssue).foregroundStyle(.secondary) }
            }
            .font(.astra(.body))
            .padding(12).frame(maxWidth: .infinity, alignment: .leading).astraCard()
        } else {
            chooseButton(ModelReview(request, in: controller.snapshot))
        }
    }

    private func chooseButton(_ current: ModelReview?) -> some View {
        Button {
            selection?.wrappedValue = current
        } label: {
            HStack(spacing: 10) {
                if inbox { Image(systemName: "questionmark.circle").accessibilityHidden(true) }
                else { AstraIcon("coding-agent") }
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.title).font(.astra(size: 13, weight: .semibold))
                    if !compact {
                        Text(verbatim: ([current?.sender].compactMap { $0 } + request.items.map { request.title(for: $0) })
                            .joined(separator: " · "))
                            .foregroundStyle(.secondary).lineLimit(2)
                    }
                    if inbox, let timestamp = request.createdAtMs {
                        Text(Date(timeIntervalSince1970: Double(timestamp) / 1000), format: .dateTime.hour().minute())
                            .font(.astra(.caption)).foregroundStyle(AstraStyle.muted)
                    }
                }
                Spacer(minLength: 4)
                if !inbox { AstraIcon("chevron-right", size: 14).foregroundStyle(AstraStyle.muted) }
            }
            .font(.astra(.body))
            .padding(.horizontal, 12).padding(.vertical, compact ? 8 : 12)
            .contentShape(Rectangle()).astraCard()
        }
        .buttonStyle(.plain)
        .disabled(current == nil || !controller.hasLiveSnapshot)
        .accessibilityIdentifier("choose-models")
    }
}

struct ModelRequestPicker: View {
    private var review: ModelReview { drafts.review }
    let decisions: ModelDecisionState
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searching: Bool
    @State private var activeID: String?
    @State private var drafts: ModelPickerDraft
    @State private var checking = false
    @State private var outcome: String?
    @State private var needsReview = false
    @State private var query = ""
    @State private var cursor = 0

    init(review: ModelReview, decisions: ModelDecisionState) {
        self.decisions = decisions
        _drafts = State(initialValue: decisions.draft(for: review))
        _activeID = State(initialValue: review.request.items.first?.id)
    }

    private var request: NativeModelRequest { review.request }
    private var sending: Bool { decisions.sending.contains(request) }
    private var pending: Bool { decisions.unconfirmed.contains(request) }
    private var ready: Bool { !sending && !pending && decisions.isCurrent(review) }
    private var active: NativeModelRequest.Item {
        request.items.first { $0.id == activeID } ?? request.items[0]
    }

    var body: some View {
        let status = outcome.map(ModelRequestStatus.closed) ?? decisions.status(for: review)
        Group {
            if case .closed(let message) = status, !sending {
                VStack(spacing: 16) {
                    AstraIcon("inbox", size: 32)
                    Text(verbatim: message).font(.astra(.headline)).accessibilityIdentifier("model-outcome")
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(AstraButtonStyle())
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                picker
            }
        }
        .onChange(of: status, initial: true) { _, current in
            if case .closed(let message) = current { outcome = message }
            guard case .open(let updated) = current else { return }
            let wasComplete = drafts.choices.count == request.items.count
            drafts.reconcile(updated)
            if !updated.request.items.contains(where: { $0.id == activeID }) ||
                (wasComplete && drafts.choices.count < updated.request.items.count) {
                activeID = updated.request.items.first(where: { drafts[$0.id] == nil })?.id
                    ?? updated.request.items.first?.id
            }
        }
        .font(.astra(.body))
        .padding(20).frame(width: 488, height: 458, alignment: .top)
        .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
        .interactiveDismissDisabled(sending)
        .astraModalClose(disabled: sending)
        .onDisappear { decisions.postpone(drafts) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("model-picker")
    }

    private var picker: some View {
        let ready = self.ready
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(request.title).font(.astra(size: 18, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text(verbatim: "From \(review.sender)").font(.astra(.callout)).foregroundStyle(.secondary).lineLimit(1)
            }
            tasks
            if let reason = review.startBlocker {
                VStack(alignment: .leading, spacing: 6) {
                    Text(request.items.count == 1 ? "Can’t start this task" : "Can’t start these tasks").font(.astra(.headline))
                    Text(verbatim: reason).foregroundStyle(.secondary).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .accessibilityIdentifier("model-start-blocker")
            } else if !request.options.contains(where: review.available) {
                ContentUnavailableView {
                    AstraIcon("credentials", size: 32)
                    Text("No verified models").font(.astra(.headline))
                } description: {
                    Text("Waiting for available models. You can review your accounts in Settings.")
                        .font(.astra(.body))
                }
            } else {
                results
            }
            Divider()
            if !sending && (pending || decisions.offline) {
                HStack {
                    Text(pending ? "Delivery is unconfirmed. Check before trying again."
                        : "Waiting for the workspace. Your choices are kept here.")
                        .font(.astra(.callout)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button(checking ? "Checking…" : (pending ? "Check delivery" : "Retry")) {
                        checking = true
                        Task {
                            await decisions.reconcile(review)
                            checking = false
                        }
                    }.disabled(checking)
                }
            } else if needsReview && !sending && review.startBlocker == nil {
                Text("The request changed. Review the latest choices and try again.")
                    .font(.astra(.callout)).foregroundStyle(.secondary)
            }
            HStack {
                Button(request.items.count == 1 ? "Cancel task" : "Cancel tasks", role: .destructive) {
                    submit(cancel: true)
                }
                .disabled(!ready)
                .help("Cancel only the tasks listed here")
                .accessibilityIdentifier("model-cancel")
                Spacer()
                Button("Later") { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(sending)
                    .help("Leave this request in Inbox").accessibilityIdentifier("model-later")
                Button(sending ? "Saving…" : (request.items.count == 1 ? "Start task" : "Start tasks")) {
                    submit(cancel: false)
                }
                .buttonStyle(AstraButtonStyle(primary: true))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!ready || review.startBlocker != nil || drafts.choices.count != request.items.count)
                .accessibilityIdentifier("model-start")
            }
            .buttonStyle(AstraButtonStyle())
        }
    }

    private var tasks: some View {
        VStack(alignment: .leading, spacing: 7) {
            ScrollViewReader { proxy in
                AstraScrollView {
                    VStack(spacing: 4) {
                        ForEach(request.items) { item in taskRow(item).id(item.id) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: CGFloat(min(request.items.count, 3)) * 54 - 4)
                .onChange(of: activeID) { _, id in if let id { proxy.scrollTo(id) } }
            }
            if let reason = drafts.changes[active.id]?.prompt ?? review.prompt(for: active, choice: drafts[active.id]) {
                Text(verbatim: reason).font(.astra(.callout)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(sending)
    }

    private func taskRow(_ item: NativeModelRequest.Item) -> some View {
        let title = request.title(for: item)
        let selected = drafts[item.id]
        let option = request.options.first { $0.id == selected?.optionID }
        let current = active.id == item.id
        return HStack(spacing: 6) {
            Button { activate(item) } label: {
                HStack {
                    AstraIcon(option == nil ? "circle" : "circle-check")
                        .foregroundStyle(current ? AstraStyle.text : AstraStyle.muted)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: title).fontWeight(.medium).truncationMode(.middle)
                        Text(verbatim: option.map { $0.displayName + " · " + $0.provider.capitalized } ?? review.roleAndMatch(for: item))
                            .font(.astra(.caption)).foregroundStyle(.secondary)
                    }.lineLimit(1)
                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityAddTraits(current ? .isSelected : [])
            .help(title + " · " + item.role.capitalized)
            if let option, let controls = option.controls, !controls.isEmpty {
                Menu {
                    Text("Model options can affect cost.")
                    ForEach(controls) { control in
                        Menu(control.name) {
                            ModelOptionItems(control: control, selection: selected?.options?[control.id]) { value in
                                guard drafts[item.id]?.optionID == option.id else { return }
                                drafts[item.id]?.setOption(control.id, value)
                            }
                        }
                    }
                } label: {
                    // AppKit extracts this image when bridging the menu.
                    // A native symbol follows the control’s size and tint.
                    Image(systemName: "slider.horizontal.3").imageScale(.small)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel("Model options for \(title)")
                .accessibilityIdentifier("model-options-" + item.id)
            }
            if let option, !option.efforts.isEmpty {
                Picker("Effort", selection: Binding<String?>(get: { selected?.effort }, set: { effort in
                    guard drafts[item.id]?.optionID == option.id else { return }
                    drafts[item.id]?.effort = effort
                })) {
                    Text("Provider default").tag(String?.none)
                    ForEach(option.efforts, id: \.self) { effort in
                        Text(ModelChoice.effortName(effort)).tag(Optional(effort))
                    }
                }
                .font(.astra(.body)).pickerStyle(.menu).fixedSize()
                .accessibilityLabel("Effort for \(title)")
            }
        }
        .padding(.horizontal, 10).frame(minHeight: 50)
        .background(current ? AstraStyle.selection : AstraStyle.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(current ? AstraStyle.muted : AstraStyle.line))
    }

    private var results: some View {
        let matches = review.matches(for: active, search: query)
        return VStack(spacing: 6) {
            HStack {
                AstraIcon("search").foregroundStyle(AstraStyle.muted)
                TextField("Search models or providers", text: $query)
                    .font(.astra(.body)).textFieldStyle(.plain).focused($searching)
                    .accessibilityIdentifier("model-search")
                    .onAppear { searching = true }
                    .onChange(of: query) { _, _ in cursor = 0 }
                    .onKeyPress(.downArrow) { cursor = min(cursor + 1, max(0, matches.count - 1)); return .handled }
                    .onKeyPress(.upArrow) { cursor = max(0, cursor - 1); return .handled }
                    .onSubmit { if matches.indices.contains(cursor) { pick(matches[cursor]) } }
                if !query.isEmpty {
                    AstraIconButton("Clear search", icon: "circle-x", size: 12) { query = ""; searching = true }
                }
            }
            .padding(9).astraCard(radius: 9)
            ScrollViewReader { proxy in
                AstraScrollView {
                    LazyVStack(spacing: 2) {
                        if matches.isEmpty { Text("No matching models").foregroundStyle(.secondary).padding() }
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, option in
                            modelRow(option, highlighted: searching && cursor == index).id(option.id)
                        }
                    }
                }
                .onChange(of: cursor) { _, index in
                    if matches.indices.contains(index) { proxy.scrollTo(matches[index].id) }
                }
                .onChange(of: matches.map(\.id)) { before, after in
                    if before.indices.contains(cursor) { cursor = after.firstIndex(of: before[cursor]) ?? 0 }
                    else { cursor = 0 }
                }
                .onChange(of: query) { _, _ in
                    if let first = matches.first { proxy.scrollTo(first.id, anchor: .top) }
                }
                .id(active.id)
            }
        }
        .disabled(sending)
    }

    private func modelRow(_ option: NativeModelRequest.Option, highlighted: Bool) -> some View {
        let selected = drafts[active.id]?.optionID == option.id
        return Button { pick(option) } label: {
            HStack {
                if let provider = ChatHarness(rawValue: option.provider) {
                    ProviderMark(provider: provider)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: option.displayName).font(.astra(.body, weight: .medium))
                    Text(verbatim: review.detail(option)).font(.astra(.caption)).foregroundStyle(.secondary)
                }.fixedSize(horizontal: false, vertical: true)
                Spacer()
                if selected { AstraIcon("check") }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(highlighted ? AstraStyle.hover : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(option.model)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func activate(_ item: NativeModelRequest.Item) {
        activeID = item.id
        query = ""
        cursor = 0
        searching = true
    }

    private func pick(_ option: NativeModelRequest.Option) {
        needsReview = false
        let task = active.id
        if drafts[task]?.optionID != option.id { drafts[task] = active.initialChoice(for: option) }
        if let next = request.items.first(where: { drafts[$0.id] == nil }) {
            activate(next)
        } else {
            cursor = review.matches(for: active, search: query).firstIndex(of: option) ?? 0
        }
    }

    private func submit(cancel: Bool) {
        guard ready else { return }
        // Capture the exact review and choices from the click before yielding.
        let submitted = review
        let choices = cancel ? [] : drafts.choices
        needsReview = false
        Task {
            if await decisions.send(submitted, choices: choices, cancel: cancel) {
                dismiss()
            } else if !pending && !sending && !decisions.offline {
                needsReview = true
            }
        }
    }
}

private extension NativeModelRequest.Option {
    // Display only. Search and hover details keep the exact catalog ID.
    var displayName: String {
        let parts = model.split(separator: "-")
        guard let first = parts.first, ["gpt", "claude", "opus", "sonnet", "haiku"].contains(first) else {
            return model
        }
        return parts.map { $0 == "gpt" ? "GPT" : $0.capitalized }.joined(separator: " ")
    }
}

extension ModelReview {
    func prompt(for item: NativeModelRequest.Item, choice: ModelResponse.Choice?) -> String? {
        guard let choice, choice.taskID == item.id,
              request.options.contains(where: { $0.id == choice.optionID }) else { return item.reason }
        return nil
    }

    // Suggestions come from the host. A shared catalog match is not an
    // exact quotation of the user's request.
    func roleAndMatch(for item: NativeModelRequest.Item) -> String {
        let role = item.role.capitalized
        guard let suggested = item.suggested, !suggested.isEmpty else { return role }
        let ids = Set(suggested)
        let matches = request.options.filter { ids.contains($0.id) }
        guard matches.count == ids.count, let first = matches.first,
              matches.allSatisfy({ $0.model == first.model }) else { return role }
        return role + " · Matches " + first.displayName
    }
}
