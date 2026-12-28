import ScrollChrome
import SwiftUI

/// Failed submissions belong to the outbox. Only historical messages may
/// open the replay editor, which intentionally starts a separate turn.
struct ConversationMessageActions: View {
    @ObservedObject var controller: ChatController
    let agent: NativeAgent
    let message: ChatMessage

    var body: some View {
        if let delivery = message.localDelivery {
            switch delivery {
            case .failed:
                failureActions
            case .uncertain:
                Button("Check delivery") { controller.checkDelivery(message, for: agent) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("chat-delivery-check")
            case .queued, .accepted:
                Button {
                    controller.checkDelivery(message, for: agent)
                } label: {
                    AstraIcon("refresh", size: 12)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .astraSelection(false)
                .help("Check delivery")
                .accessibilityLabel("Check delivery")
                .accessibilityIdentifier("chat-delivery-check")
            case .pending, .sending, .checking:
                EmptyView()
            }
        } else if controller.canDisplaySend(agent) {
            ChatMessageActions(message: message, unavailable: ChatReplay.unavailableReason(for: message)) {
                try controller.replay($0, to: agent.target)
            }
            .disabled(!controller.hasLiveSnapshot)
        }
    }

    private var failureActions: some View {
        let drafts = controller.drafts.drafts(for: agent.target)
        return HStack(spacing: 12) {
            Button("Retry") { controller.retry(message, for: agent) }
                .disabled(!controller.canDisplaySend(agent) || message.hasUnrestorableInput)
                .help(message.hasUnrestorableInput ? "Edit to replace missing attachments." : "Queue this message for a new turn")
                .accessibilityIdentifier("chat-delivery-retry")
            Button("Edit") { controller.editFailed(message, for: agent) }
                .disabled(drafts.edit != nil || drafts.draft.busy || drafts.managing)
                .help("Move this message to the composer")
                .accessibilityIdentifier("chat-delivery-edit")
            Button("Remove", role: .destructive) { controller.removeFailed(message, for: agent) }
                .help("Discard this failed submission and its attachments")
                .accessibilityIdentifier("chat-delivery-remove")
        }
        .buttonStyle(.borderless)
    }
}

struct ChatMessageActions: View {
    let message: ChatMessage
    let unavailable: String?
    let onSend: (ChatReplay) throws -> Void

    @State private var presentation: Presentation?

    private enum Action {
        case edit, retry

        var title: String { self == .edit ? "Edit message" : "Retry message" }
        var button: String { self == .edit ? "Send edited message" : "Send again" }
        var symbol: String { self == .edit ? "pencil" : "retry" }
        var identifier: String { self == .edit ? "chat-message-edit" : "chat-message-retry" }
    }

    private struct Presentation: Identifiable {
        let id = UUID()
        let action: Action
        let message: ChatMessage
        let send: (ChatReplay) throws -> Void
    }

    var body: some View {
        HStack(spacing: 2) {
            actionButton(.edit)
            actionButton(.retry)
        }
        .preference(key: ChatRowInteraction.self, value: presentation != nil)
        .astraPopover(item: $presentation, arrowEdge: .bottom) { request in
            ReplayEditor(request: request) { presentation = nil }
        }
    }

    private func actionButton(_ action: Action) -> some View {
        Button {
            guard unavailable == nil, presentation == nil else { return }
            presentation = Presentation(action: action, message: message, send: onSend)
        } label: {
            AstraIcon(action.symbol, size: 14)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .astraSelection(false)
        .help(unavailable ?? action.title)
        .disabled(unavailable != nil)
        .accessibilityLabel(action.title)
        .accessibilityHint(unavailable ?? "Sends a new turn to this conversation.")
        .accessibilityIdentifier(action.identifier)
    }

    private struct ReplayEditor: View {
        let request: Presentation
        let close: () -> Void
        @Environment(\.chatTextSize) private var textSize
        @State private var draft: String
        @State private var submitted = false
        @State private var error: String?
        @FocusState private var editing: Bool

        init(request: Presentation, close: @escaping () -> Void) {
            self.request = request
            self.close = close
            _draft = State(initialValue: request.message.text)
        }

        private var replay: ChatReplay {
            ChatReplay(original: request.message, editedText: request.action == .edit ? draft : nil)
        }

        private var ready: Bool {
            !submitted && (request.action == .retry || replay.hasEdits)
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                AstraLabel(request.action.title, icon: request.action.symbol)
                    .font(.astra(size: 17, weight: .semibold))
                Text("Send a new turn and keep the original message. The provider may run the request again.")
                    .font(.astra(.callout))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if request.action == .edit {
                    TextEditor(text: $draft).astraScrollbars()
                        .font(.astra(size: textSize))
                        .padding(5)
                        .scrollContentBackground(.hidden)
                        .astraCard()
                        .frame(height: 125)
                        .focused($editing)
                        .disabled(submitted)
                        .accessibilityLabel("Edited message")
                        .accessibilityIdentifier("chat-message-edit-draft")
                } else if !request.message.text.isEmpty {
                    ViewThatFits(in: .vertical) {
                        retryText.fixedSize(horizontal: false, vertical: true)
                        AstraScrollView { retryText }
                    }
                    .frame(maxHeight: 160)
                }
                if !request.message.attachments.isEmpty || !request.message.chatReferences.isEmpty {
                    AttachmentRow(attachments: request.message.attachments, chats: request.message.chatReferences)
                }
                if let error {
                    AstraLabel(error, icon: "circle-alert")
                        .font(.astra(.callout))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("chat-message-action-error")
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel, action: close)
                        .keyboardShortcut(.cancelAction)
                        .disabled(submitted)
                        .accessibilityIdentifier("chat-message-action-cancel")
                    Button(action: submit) {
                        Text(request.action.button)
                    }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!ready)
                    .accessibilityIdentifier("chat-message-action-send")
                }
                .controlSize(.regular)
                .buttonStyle(AstraButtonStyle())
            }
            .padding(20)
            .frame(width: 450)
            .astraPanel()
            .onAppear { editing = request.action == .edit }
        }

        private var retryText: some View {
            Text(verbatim: request.message.text)
                .font(.astra(size: textSize))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }

        private func submit() {
            guard ready else { return }
            // A staged replay has its own transcript row. Keep the editor
            // open only for validation failures before that handoff.
            submitted = true
            do {
                try request.send(replay)
                close()
            } catch {
                submitted = false
                self.error = error.localizedDescription
            }
        }
    }
}
