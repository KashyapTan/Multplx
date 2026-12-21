import SwiftUI

/// Closing the sheet only discards the local draft. The pending batch stays
/// in the host snapshot and is reachable from both Chat and Inbox.
struct ModelRequestButton: View {
    let request: NativeModelRequest
    @ObservedObject var controller: ChatController
    var compact = false
    @State private var review: ModelReview?

    var body: some View {
        let current = ModelReview(request, in: controller.snapshot)
        Button {
            review = current
        } label: {
            HStack(spacing: 10) {
                AstraIcon("coding-agent")
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.title).font(.system(size: 13, weight: .semibold))
                    if !compact {
                        Text(verbatim: ([current?.sender].compactMap { $0 } + request.items.map { request.title(for: $0) })
                            .joined(separator: " · "))
                            .foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
                AstraIcon("chevron-right", size: 14).foregroundStyle(AstraStyle.muted)
            }
            .padding(.horizontal, 12).padding(.vertical, compact ? 8 : 12)
            .contentShape(Rectangle()).astraCard()
        }
        .buttonStyle(.plain)
        .disabled(current == nil || !controller.isReady)
        .accessibilityIdentifier("choose-models")
        .sheet(item: $review) { ModelRequestPicker(review: $0, decisions: controller.modelDecisions) }
    }
}

struct ModelRequestPicker: View {
    let review: ModelReview
    let decisions: ModelDecisionState
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searching: Bool
    @State private var activeID: String?
    @State private var drafts: [String: ModelResponse.Choice] = [:]
    @State private var query = ""
    @State private var cursor = 0
    private var request: NativeModelRequest { review.request }
    private var sending: Bool { decisions.sending.contains(request) }
    private var pending: Bool { decisions.unconfirmed.contains(request) }
    private var ready: Bool { !sending && !pending && decisions.isCurrent(review) }
    private var active: NativeModelRequest.Item {
        request.items.first { $0.id == activeID } ?? request.items[0]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(request.title).font(.system(size: 18, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text(verbatim: "From \(review.sender)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            tasks
            if request.options.isEmpty {
                ContentUnavailableView {
                    AstraIcon("credentials", size: 32)
                    Text("No verified models")
                } description: {
                    Text("Check your accounts in Settings, then return to Inbox.")
                }
            } else {
                results
            }
            Divider()
            if pending || (!sending && !decisions.isCurrent(review)) {
                HStack {
                    Text(pending ? "Delivery is unconfirmed. Check before trying again."
                        : "This request changed or is offline. Reopen it from Inbox.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if pending {
                        Button("Check delivery") { Task { await decisions.reconcile(review) } }
                    }
                }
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
                .disabled(!ready || drafts.count != request.items.count)
                .accessibilityIdentifier("model-start")
            }
            .buttonStyle(AstraButtonStyle())
        }
        .padding(20).frame(width: 488, height: 458, alignment: .top)
        .foregroundStyle(AstraStyle.text).background(AstraStyle.base)
        .interactiveDismissDisabled(sending)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("model-picker")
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
            if let reason = review.prompt(for: active, choice: drafts[active.id]) {
                Text(verbatim: reason).font(.callout).foregroundStyle(.secondary)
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
                            .font(.caption).foregroundStyle(.secondary)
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
                    Image(systemName: "slider.horizontal.3")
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
                .pickerStyle(.menu).fixedSize()
                .accessibilityLabel("Effort for \(title)")
            }
        }
        .padding(.horizontal, 10).frame(height: 50)
        .background(current ? AstraStyle.selection : AstraStyle.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(current ? AstraStyle.muted : AstraStyle.line))
    }

    private var results: some View {
        let matches = review.matches(for: active, search: query)
        return VStack(spacing: 6) {
            HStack {
                AstraIcon("search").foregroundStyle(AstraStyle.muted)
                TextField("Search models or providers", text: $query)
                    .textFieldStyle(.plain).focused($searching)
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
                            modelRow(option, highlighted: searching && cursor == index).id(index)
                        }
                    }
                }
                .onChange(of: cursor) { _, index in proxy.scrollTo(index) }
                .onChange(of: query) { _, _ in proxy.scrollTo(0, anchor: .top) }
                .id(active.id)
            }
        }
        .disabled(sending)
    }

    private func modelRow(_ option: NativeModelRequest.Option, highlighted: Bool) -> some View {
        let selected = drafts[active.id]?.optionID == option.id
        return Button { pick(option) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: option.displayName).fontWeight(.medium)
                    Text(verbatim: review.detail(option)).font(.caption).foregroundStyle(.secondary)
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
        let choices = cancel ? [] : request.items.compactMap { drafts[$0.id] }
        Task {
            if await decisions.send(review, choices: choices, cancel: cancel) { dismiss() }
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
