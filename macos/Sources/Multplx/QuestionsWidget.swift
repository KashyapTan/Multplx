import SwiftUI

@MainActor struct QuestionsWidget: View {
    let context: WidgetContext

    var body: some View {
        let workspace = context.workspace
        let host = workspace.host
        let rows = QuestionsWidgetItem.open(in: host.snapshot)
        let review = workspace.questionsWidgetReview
        let stale = context.stale || !host.isReady
        let count = stale ? "Updating" : "\(rows.count) open"
        Group {
            if context.collapsed {
                Text(context.size.width < 68 && !stale ? String(rows.count) : count)
                    .lineLimit(1)
                    .help("Questions, \(count)")
                    .accessibilityLabel("Questions, \(count)")
            } else {
                AstraScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if stale {
                            Text("Updating questions…").foregroundStyle(.secondary)
                        } else if rows.isEmpty && review.resumeAction == nil {
                            Text("No open questions").foregroundStyle(.secondary)
                        }
                        if let action = review.resumeAction {
                            Button { openReview() } label: {
                                HStack(spacing: 6) {
                                    WidgetSymbol(.review, label: action)
                                    Text(action)
                                }.frame(minHeight: 22)
                            }
                            .help(action)
                            .accessibilityLabel(action)
                            .accessibilityIdentifier("widget-questions-review")
                        }
                        if !stale {
                            ForEach(rows) { row in
                                prompt(row, single: rows.count == 1 && review.resumeAction == nil)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .widgetCount(stale || rows.count < 2 ? 0 : rows.count, label: "Open questions")
    }

    private func prompt(_ row: QuestionsWidgetItem, single: Bool) -> some View {
        let fullAction = single && context.size.width >= 150 && context.size.height >= 90
        return Button { openReview(row.id) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: row.question.text).fontWeight(.medium)
                        .lineLimit(context.expanded ? 8 : (fullAction ? 3 : 2))
                    if !fullAction {
                        Spacer(minLength: 0)
                        WidgetSymbol(.answer, label: "Review and answer")
                    }
                }
                Text(verbatim: row.previewOrigin).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if fullAction {
                    HStack(spacing: 6) {
                        WidgetSymbol(.answer, label: "Review and answer")
                        Text("Answer").font(.callout.weight(.medium))
                    }
                    .padding(.horizontal, 8).frame(minHeight: 26)
                    .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .contentShape(Rectangle())
        }
        .help(Text(verbatim: "Review and answer this question from \(row.name)"))
        .accessibilityLabel(Text(verbatim: "\(row.question.text) \(row.previewOrigin)"))
        .accessibilityHint("Open this question to review and answer it")
        .accessibilityIdentifier("widget-question-review")
    }

    private func openReview(_ focus: NativeQuestion.ChatIdentity? = nil) {
        let workspace = context.workspace
        context.showInspector { close in
            QuestionsWidgetInspector(workspace: workspace, controller: workspace.chat,
                                     review: workspace.questionsWidgetReview, focus: focus, close: close)
        }
    }
}

@MainActor struct QuestionsWidgetInspector: View {
    let workspace: Workspace
    @ObservedObject var controller: ChatController
    @Bindable var review: QuestionsWidgetReview
    let focus: NativeQuestion.ChatIdentity?
    let close: () -> Void

    var body: some View {
        let available = QuestionsWidgetItem.open(in: controller.snapshot)
        let rows = available.filter { $0.id == focus } + available.filter { $0.id != focus }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Questions").font(.headline)
                Spacer()
                AstraIconButton("Close questions", icon: "x", action: close)
            }
            AstraScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !controller.isReady || workspace.store.isStale {
                        Text("Waiting for the latest questions.").foregroundStyle(.secondary)
                    } else if rows.isEmpty {
                        Text("No open questions.")
                    }
                    if !rows.isEmpty { Text("Choose questions to answer").font(.subheadline.weight(.medium)) }
                    ForEach(rows) { row in
                        let selected = review.selected.contains { $0.id == row.id }
                        Toggle(isOn: Binding(get: { selected }, set: { _ in review.toggle(row) })) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: row.title).fontWeight(.medium)
                                Text(verbatim: row.question.text)
                            }
                        }
                        .toggleStyle(.checkbox).disabled(review.submitting)
                        .help(selected ? "Remove this question from review" : "Select this question for review")
                        .accessibilityLabel(Text(verbatim: "\(row.title), \(row.question.text)"))
                        .accessibilityIdentifier("widget-question-select")
                    }
                    if !review.selected.isEmpty || !review.draft.isEmpty { editor }
                    if !review.results.isEmpty {
                        Divider()
                        Text("Last submission").font(.headline)
                        ForEach(review.results) { result in
                            VStack(alignment: .leading) {
                                let question = result.item.question
                                Text(verbatim: "\(result.item.title) · \(question.target.conversationID) · \(question.id)")
                                    .fontWeight(.medium)
                                Text(verbatim: result.message).textSelection(.enabled)
                            }.accessibilityElement(children: .combine)
                        }
                    }
                    Button("Open Inbox") {
                        close()
                        workspace.showInbox()
                    }.buttonStyle(AstraButtonStyle()).disabled(review.submitting)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .onDisappear { review.stopRemaining() }
    }

    private var editor: some View {
        let count = review.selected.count
        return VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text(count == 1 ? "Review one question" : "Review \(count) questions").font(.headline)
            ForEach(review.selected) { row in
                recipient(row)
                Divider()
            }
            if let choices = review.sharedChoices {
                if choices.isEmpty {
                    Text("No shared choice. Answer individually here or in Inbox.")
                } else {
                    Text(count > 1 ? "Choose a shared option" : "Choose or write your own answer")
                    ForEach(AstraStringItem.rows(choices)) { item in
                        let choice = item.text
                        Button { review.draft = choice } label: {
                            Text(verbatim: choice).multilineTextAlignment(.leading)
                        }.buttonStyle(AstraButtonStyle())
                        .help("Fill the draft without sending it")
                        .accessibilityLabel(Text(verbatim: "Use answer choice \(choice)"))
                    }
                }
            }
            TextField("Your answer", text: $review.draft, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(2...8)
                .accessibilityIdentifier("widget-questions-answer")
            if !review.draft.isEmpty {
                Text("Exact answer for each selected question").font(.caption)
                Text(verbatim: review.draft).textSelection(.enabled)
            }
            Button(review.submitting ? "Submitting…" : "Answer \(count) selected") {
                guard !workspace.store.isStale else { return }
                review.submit(via: controller)
            }
            .buttonStyle(AstraButtonStyle(primary: true))
            .disabled(workspace.store.isStale || !review.ready(via: controller))
            .help("Send this answer to each selected question")
            .accessibilityIdentifier("widget-questions-submit")
        }.disabled(review.submitting)
    }

    private func recipient(_ row: QuestionsWidgetItem) -> some View {
        let target = row.question.target
        return VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: row.title).fontWeight(.medium)
            let account = row.reviewedAccount(in: controller.snapshot)
            if let account {
                Text(verbatim: account).foregroundStyle(.secondary)
            } else {
                Text("Account unverified. Review the original account in Models & accounts, then reselect this question.")
                    .foregroundStyle(.orange).textSelection(.enabled)
                    .accessibilityIdentifier("widget-question-account-review")
            }
            AstraDisclosure("Recipient details") {
                VStack(alignment: .leading) {
                    Text(verbatim: "Task \(target.taskID), brief \(target.revision)")
                    Text(verbatim: "Conversation \(target.conversationID)")
                    Text(verbatim: "Question \(row.question.id)")
                    Text(verbatim: "Attempt \(target.attemptID), generation \(target.generation)")
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.font(.caption).foregroundStyle(.secondary)
            Text(verbatim: row.question.text).textSelection(.enabled)
            ForEach(AstraStringItem.rows(row.question.choices)) { choice in
                Text(verbatim: "• " + choice.text).foregroundStyle(.secondary)
            }
            if let current = controller.snapshot?.questions.first(where: { $0.chatIdentity == row.id }),
               let reason = current.answerBlocker(for: controller.agent(for: target)) {
                Text(verbatim: reason).foregroundStyle(.orange).textSelection(.enabled)
            } else if account != nil && !review.submitting && !row.canAnswer(via: controller) {
                Text("Unavailable or changed. Check delivery in Inbox or remove and review again.")
                    .foregroundStyle(.orange)
            }
            Button("Remove") { review.toggle(row) }
                .help("Remove this question from review")
                .accessibilityLabel(Text(verbatim: "Remove \(row.title), \(row.question.id) from review"))
        }
    }
}
