import SwiftUI

struct ChatMessageActions: View {
    let message: ChatMessage
    let unavailable: String?
    let onSend: (ChatReplay) async throws -> Void

    @State private var presentation: Presentation?

    private enum Action {
        case edit, retry

        var title: String { self == .edit ? "Edit message" : "Retry message" }
        var button: String { self == .edit ? "Send edited message" : "Send again" }
        var symbol: String { self == .edit ? "pencil" : "arrow.clockwise" }
        var identifier: String { self == .edit ? "chat-message-edit" : "chat-message-retry" }
    }

    private struct Presentation: Identifiable {
        let id = UUID()
        let action: Action
        let message: ChatMessage
        let send: (ChatReplay) async throws -> Void
    }

    var body: some View {
        HStack(spacing: 2) {
            actionButton(.edit)
            actionButton(.retry)
        }
        .popover(item: $presentation, arrowEdge: .bottom) { request in
            ReplayEditor(request: request) { presentation = nil }
        }
    }

    private func actionButton(_ action: Action) -> some View {
        Button {
            guard unavailable == nil, presentation == nil else { return }
            presentation = Presentation(action: action, message: message, send: onSend)
        } label: {
            Image(systemName: action.symbol)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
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
        @State private var sending = false
        @State private var uncertain = false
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
            !sending && !uncertain && (request.action == .retry || replay.hasEdits)
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                Label(request.action.title, systemImage: request.action.symbol)
                    .font(.headline)
                Text("Send a new turn and keep the original message. The provider may run the request again.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if request.action == .edit {
                    TextEditor(text: $draft)
                        .font(.system(size: textSize))
                        .padding(5)
                        .scrollContentBackground(.hidden)
                        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        .frame(height: 125)
                        .focused($editing)
                        .disabled(sending)
                        .accessibilityLabel("Edited message")
                        .accessibilityIdentifier("chat-message-edit-draft")
                } else if !request.message.text.isEmpty {
                    Text(request.message.text)
                        .font(.system(size: textSize))
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                if !request.message.attachments.isEmpty {
                    AttachmentRow(attachments: request.message.attachments)
                }
                ChatImageCount(count: request.message.historicalImages.count)
                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("chat-message-action-error")
                }
                HStack {
                    Spacer()
                    if sending { ProgressView().controlSize(.small) }
                    Button("Cancel", role: .cancel, action: close)
                        .keyboardShortcut(.cancelAction)
                        .disabled(sending)
                        .accessibilityIdentifier("chat-message-action-cancel")
                    Button(action: submit) {
                        Text(request.action.button).foregroundStyle(.white)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.accentColor)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!ready)
                    .accessibilityIdentifier("chat-message-action-send")
                }
                .controlSize(.regular)
                .buttonStyle(.bordered)
            }
            .padding(16)
            .frame(width: 410)
            .foregroundStyle(.primary)
            .interactiveDismissDisabled(sending)
            .onAppear { editing = request.action == .edit }
        }

        private func submit() {
            guard ready else { return }
            let action = replay
            sending = true
            error = nil
            Task { @MainActor in
                defer { sending = false }
                do {
                    try await request.send(action)
                    close()
                } catch {
                    self.error = error.localizedDescription
                    uncertain = (error as? ChatFailure)?.isDeliveryUnconfirmed == true
                }
            }
        }
    }
}
