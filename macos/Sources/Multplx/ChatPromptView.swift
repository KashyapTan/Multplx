import SwiftUI

struct ChatPromptView: View {
    let prompt: ChatPrompt
    @ObservedObject var controller: ChatController
    let openConsole: () -> Void
    @State private var answers: [String: String] = [:]
    @State private var customAnswers: Set<String> = []

    private var icon: String {
        switch prompt.kind {
        case .approval: "shield-check"
        case .questions: "circle-help"
        case .console: "square-terminal"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AstraLabel(prompt.title, icon: icon).font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if let detail = prompt.detail, !detail.isEmpty {
                ViewThatFits(in: .vertical) {
                    detailText(detail).fixedSize(horizontal: false, vertical: true)
                    ScrollView { detailText(detail) }
                }.frame(maxHeight: 138)
            }
            switch prompt.kind {
            case .approval(let allowsAccept):
                HStack {
                    Spacer()
                    Button("Decline") { controller.resolve(prompt, approve: false) }
                    if allowsAccept {
                        Button("Approve Once") { controller.resolve(prompt, approve: true) }
                            .buttonStyle(AstraButtonStyle(primary: true))
                    } else {
                        Button("Review in Console", action: openConsole)
                    }
                }
            case .questions(let questions):
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(questions) { question in
                            Text(verbatim: question.text).font(.system(size: 14))
                            ForEach(question.choices) { choice in
                                let selected = answers[question.id] == choice.label && !customAnswers.contains(question.id)
                                Button {
                                    customAnswers.remove(question.id)
                                    answers[question.id] = choice.label
                                } label: {
                                    AstraLabel(choice.label, icon: selected ? "circle-dot" : "circle")
                                        .padding(7).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .astraSelection(selected)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .help(choice.detail)
                            }
                            if question.allowsOther {
                                let binding = Binding(get: { customAnswers.contains(question.id) ? answers[question.id] ?? "" : "" },
                                    set: { value in customAnswers.insert(question.id); answers[question.id] = value })
                                if question.isSecret {
                                    SecureField("Answer", text: binding).astraField()
                                } else {
                                    TextField(question.choices.isEmpty ? "Answer" : "Other answer", text: binding).astraField()
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 150)
                Button("Send Answers") { controller.resolve(prompt, answers: answers) }
                    .buttonStyle(AstraButtonStyle(primary: true))
                    .disabled(questions.contains { answers[$0.id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false })
                    .frame(maxWidth: .infinity, alignment: .trailing)
            case .console:
                Button("Review in Console", action: openConsole)
            }
        }
        .buttonStyle(AstraButtonStyle())
        .foregroundStyle(AstraStyle.text)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .astraCard(radius: 14)
    }

    private func detailText(_ detail: String) -> some View {
        Text(verbatim: detail).font(.system(size: 12, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
    }
}
