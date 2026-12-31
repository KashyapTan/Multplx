import SwiftUI

struct OrbitInboxDetail: View {
    let workspace: Workspace
    let selection: InboxSelection
    let busy: Bool
    let mark: (NativeEvent, Bool) -> Void
    var resolved: (ApplicationHandoff?) -> Void = { _ in }

    @State private var recoveredReview: UUID?
    @State private var decisionIssue: String?
    @State private var originalProposal: ApplicationState.Proposal?
    @State private var navigationError: String?
    private var feed: NativeEventFeed { workspace.host.events }

    var body: some View {
        let displayed = selection.displayed(in: feed)
        let event = displayed ?? selection.event
        let available = displayed != nil && selection.acceptsTarget(event) && feed.hasLivePage
        let source = event.source(in: workspace.host.snapshot)
        let message = event.message(expanded: true)
        let text = event.status == "pending" ? (selection.question?.text ?? message) : message
        let review = selection.question.flatMap { CodexPermissionReview($0, provider: source?.provider) }
            ?? CodexPermissionReview(event, provider: source?.provider)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                PermissionRequestText(text: text, review: review)
                    .font(.astra(.body)).foregroundStyle(AstraStyle.muted)
                if review == nil, let reason = event.reviewReason(for: text) {
                    Text(verbatim: reason).font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                }
                InboxTime(event: event)
            }
            if let issue = decisionIssue {
                Text(verbatim: issue).foregroundStyle(.orange).textSelection(.enabled)
                Button("Refresh Inbox") {
                    Task {
                        if !workspace.host.isReady { await workspace.host.refresh() }
                        workspace.application.refresh()
                        await feed.refreshCurrentCategory()
                        if feed.isCurrent { decisionIssue = nil }
                    }
                }
            }
            if displayed == nil && feed.hasPage {
                Text("Saved copy. Check Inbox for updates.").foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    if let action = event.applicationAction {
                        application(event, action: action, available: available)
                    } else if event.category == "result" || event.category == "update" {
                        receipt(event, available: available)
                    } else {
                        decision(event, available: available)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let target = event.chatTarget(in: workspace.host.snapshot) {
                    AstraIconButton(event.finalMessageID == nil ? "Open conversation" : "Open original reply",
                                    icon: "arrow-up-right") {
                        navigationError = selection.openChat(for: event, target: target, in: workspace)
                    }
                    .disabled(displayed == nil || !feed.hasLivePage)
                    .accessibilityIdentifier("orbit-inbox-open-agent")
                }
            }
            if let navigationError {
                Text(verbatim: navigationError).foregroundStyle(.secondary)
            }
        }
        .font(.astra(.body))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit-inbox-detail")
        .onChange(of: recoverableReview, initial: true) { _, event in
            guard let event, event == recoverableReview else { return }
            recoveredReview = selection.id
            workspace.application.recoverReview(event)
        }
        .onChange(of: event.inboxOutcome) { _, outcome in
            if outcome != nil { AccessibilityNotification.Announcement(event.inboxLabel).post() }
        }
    }

    private var recoverableReview: NativeEvent? {
        guard !workspace.demo, recoveredReview != selection.id, decisionIssue == nil,
              let event = selection.current(in: feed), selection.acceptsTarget(event),
              workspace.application.canRecoverReview(event) else { return nil }
        return event
    }

    @ViewBuilder private func application(_ event: NativeEvent, action: NativeApplicationAction, available: Bool) -> some View {
        let model = workspace.application
        if event.status == "pending" {
            if let target = action.targetName {
                Text(verbatim: "Target · " + target).textSelection(.enabled)
            }
            // Never adopt another account or arguments across a transient
            // application refresh. The current projection is checked at click.
            let live = model.proposal(for: event)
            if let proposal = originalProposal ?? live {
                ApplicationProposalReview(model: model, proposal: proposal, validation: action.validation) { allow in
                    guard let current = selection.current(in: feed), current == event, selection.acceptsTarget(current),
                          model.proposal(for: current) == proposal else { return false }
                    return !allow || current.applicationAction?.validation == nil
                } completion: { handoff, issue in
                    decisionIssue = issue
                    if issue == nil { resolved(handoff) }
                }
                .onAppear { if originalProposal == nil { originalProposal = proposal } }
                .disabled(!available || workspace.demo || live != proposal)
                if !model.busy && feed.hasLivePage && (live != proposal || !selection.acceptsTarget(event)) {
                    Text("This request changed. Close it and review the current details before deciding.")
                        .foregroundStyle(.secondary)
                }
            } else if model.busy {
                ProgressView("Checking change…").controlSize(.small)
            } else {
                Text(verbatim: model.issue ?? "This request changed. Refresh to check its status.")
                    .foregroundStyle(.secondary).textSelection(.enabled)
                Button("Refresh request") { model.refresh() }
            }
        } else {
            history(event)
            if let validation = action.validation { Text(verbatim: validation).textSelection(.enabled) }
        }
    }

    @ViewBuilder private func decision(_ event: NativeEvent, available: Bool) -> some View {
        if event.category == "permission" && (event.status != "pending" || event.permissionAudit?.choice != nil
                                               || event.permissionAudit?.closedAtMs != nil) {
            history(event)
        } else if event.category == "question", event.status != "pending" {
            if let answer = event.answer {
                historyText(answer, id: "orbit-inbox-reply-history")
            }
            Text(verbatim: event.inboxStatus).font(.astra(.callout)).foregroundStyle(.secondary)
        } else if event.kind == "question", let source = event.source(in: workspace.host.snapshot),
                  source.target == event.target, let id = event.questionID,
                  !id.hasPrefix("codex-input."), let reason = source.reportingBlocker {
            Text(verbatim: reason).foregroundStyle(.secondary).textSelection(.enabled)
        } else if let question = selection.question, event.status == "pending", event.target == selection.event.target {
            // Keep the editor mounted during a refresh. Sending still requires
            // a current pin and the exact live prompt at the time of the action.
            let review = InboxReview(selection: selection, feed: feed)
            let canRespond = available && feed.displayedQuestion(for: event) == question && feed.matchesPinnedRecipient(event)
            if question.kind == "permission" {
                OrbitInboxPermission(question: question, controller: workspace.chat, review: review)
                    .disabled(!canRespond)
            } else {
                OrbitInboxReply(question: question, controller: workspace.chat, review: review)
                    .disabled(!canRespond)
            }
            if available && !canRespond {
                Text("This request or account changed. Reopen it before responding.").foregroundStyle(.secondary)
            }
        } else if available && event.status == "pending" {
            Text("This request changed. Reopen it before responding.").foregroundStyle(.secondary)
        }
    }

    private func history(_ event: NativeEvent) -> some View {
        let label = event.inboxOutcome == nil ? event.inboxStatus : event.inboxLabel
        return historyText(label, id: "orbit-inbox-permission-history")
    }

    private func historyText(_ value: String, id: String) -> some View {
        // Selectable Text drops its identifier in AppKit. Keep the selectable
        // view and expose the same verbatim value as a single static text.
        Text(verbatim: value).font(.astra(.body, weight: .medium)).textSelection(.enabled)
            .accessibilityRepresentation {
                Text(verbatim: value).accessibilityIdentifier(id)
            }
    }

    private func receipt(_ event: NativeEvent, available: Bool) -> some View {
        let label = event.category == "result" ? "Acknowledge result" : "Acknowledge update"
        return HStack {
            Toggle(label, isOn: Binding(get: { event.acknowledged }, set: { checked in
                guard checked, !event.acknowledged, !busy, available else { return }
                mark(event, true)
            }))
            .toggleStyle(.checkbox).astraControlHover().labelsHidden()
            .help(Text(verbatim: label))
            .accessibilityIdentifier("orbit-inbox-acknowledge")
            .disabled(!available || busy || event.acknowledged)
            AstraRefreshIndicator(refreshing: busy, label: "Saving…")
        }
        .frame(minHeight: 28)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit-inbox-" + event.category)
    }
}

struct InboxTime: View {
    let event: NativeEvent

    var body: some View {
        if let date = event.inboxDate {
            Text(verbatim: date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
                                          time: .shortened))
                .font(.astra(.caption)).foregroundStyle(AstraStyle.muted).help(date.formatted())
        }
    }
}
