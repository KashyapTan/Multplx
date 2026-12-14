import SwiftUI

struct ChatPromptView: View {
    let question: NativeQuestion
    let agent: NativeAgent
    @ObservedObject var controller: ChatController
    @State private var answer = ""
    @State private var error: String?
    @State private var uncertain = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(agent.name) · \(agent.provider.capitalized) · Brief \(question.target.revision)")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Text(verbatim: question.text)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(verbatim: error).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
            }
            if question.status != "pending" || uncertain {
                HStack {
                    Text(uncertain ? "Delivery unconfirmed" : question.status.capitalized)
                    Button("Check delivery") {
                        Task {
                            await controller.refresh()
                            if controller.isReady && controller.snapshot?.questions.contains(question) == true {
                                uncertain = false
                                error = nil
                            }
                        }
                    }
                }
            } else {
                controls.disabled(!controller.canManageQueue(question.target))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .astraCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-prompt")
        .onAppear { answer = controller.replyDraft(for: question) }
        .onChange(of: answer) { _, text in controller.saveReplyDraft(text, for: question) }
    }

    @ViewBuilder private var controls: some View {
        if question.kind == "permission" {
            HStack {
                Button("Decline") { submit { try await controller.decide(question, allow: false) } }
                    .accessibilityIdentifier("chat-decline")
                Button("Allow") { submit { try await controller.decide(question, allow: true) } }
                    .accessibilityIdentifier("chat-allow")
            }
            .buttonStyle(AstraButtonStyle())
        } else {
            HStack {
                TextField("Your answer", text: $answer, axis: .vertical)
                    .lineLimit(1...5).accessibilityIdentifier("chat-answer-field")
                Button("Answer") { submit { try await controller.answer(question, text: answer) } }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("chat-answer")
            }
        }
    }

    private func submit(_ operation: @escaping @MainActor () async throws -> Void) {
        error = nil
        Task {
            do { try await operation() }
            catch {
                self.error = error.localizedDescription
                uncertain = (error as? ChatFailure)?.isDeliveryUnconfirmed == true
            }
        }
    }
}
