import SwiftUI

struct GraphInlineAnswer: View {
    @State private var consoleDraft: ConsoleDraft?
    let item: PortfolioAttention
    let isReadOnly: Bool
    let submitted: Bool
    let onAnswer: (PortfolioAttention, String) async throws -> Void

    @Binding var draft: String
    @State private var sending = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            AstraLabel("Answer needed", icon: "message-alert")
                .font(.system(size: 11, weight: .semibold))
            Text(item.text)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if submitted {
                Label("Sent to orchestrator", systemImage: "checkmark.circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            } else if !isReadOnly {
                GraphTextInput(text: $draft, placeholder: "Write an answer…")
                    .frame(height: 72)
                    .disabled(sending)

                if let error { Text(error).font(.caption).textSelection(.enabled) }

                HStack {
                    Spacer()
                    if sending { ProgressView().controlSize(.small) }
                    Button("Send answer", action: send)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.12), lineWidth: 1) }
        .consoleDraft($consoleDraft)
    }

    private func send() {
        let answer = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, !sending else { return }
        sending = true
        error = nil
        Task { @MainActor in
            defer { sending = false }
            do {
                try await onAnswer(item, answer)
                draft = ""
            } catch {
                consoleDraft = error as? ConsoleDraft
                self.error = error.localizedDescription
            }
        }
    }
}

enum GraphComposeMode {
    case message, task
    var title: String { self == .task ? "New task" : "New message" }
    var placeholder: String { self == .task ? "Describe the task…" : "Write a message…" }

    func message(for draft: String) -> String {
        switch self {
        case .message: draft
        case .task: "Please start a new task for this request.\n\n\(draft)"
        }
    }
}

struct GraphComposeRequest: Identifiable {
    let id = UUID()
    let mode: GraphComposeMode
    let recipient: ChatRecipient
    let title: String
    let symbol: String
}

private struct GraphTextInput: View {
    @Binding var text: String
    let placeholder: String

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: 12))
            .scrollContentBackground(.hidden)
            .padding(5)
            .background(.background, in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 10)
                        .padding(.top, 6)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.16), lineWidth: 1).allowsHitTesting(false) }
            .accessibilityLabel(placeholder)
            .accessibilityIdentifier("agent-answer")
    }
}
