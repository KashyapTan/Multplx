import SwiftUI

struct OrbitInboxDetail: View {
    let workspace: Workspace
    let selection: InboxSelection
    let busy: Bool
    let mark: (NativeEvent, Bool) -> Void
    var resolved: (ApplicationHandoff?) -> Void = { _ in }

    @State private var submitted = false
    @State private var recoveredReview: UUID?
    @State private var decisionIssue: String?
    @State private var originalProposal: ApplicationState.Proposal?

    @State private var artifact: PortfolioArtifact?
    @State private var navigationError = false
    @State private var copied = false
    private var feed: NativeEventFeed { workspace.host.events }

    var body: some View {
        let displayed = selection.displayed(in: feed)
        let event = displayed ?? selection.event
        let available = displayed != nil && selection.acceptsTarget(event)
            && workspace.host.hasLiveSnapshot && feed.problem == nil
        let source = event.source(in: workspace.host.snapshot)
        AstraScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text(verbatim: event.applicationAction?.actor ?? source?.name ?? event.origin.taskID).font(.headline)
                    Text(verbatim: event.inboxStatus).foregroundStyle(.secondary)
                    Spacer()
                    if let date = event.inboxDate {
                        Text(date, format: .dateTime.month().day().hour().minute()).foregroundStyle(.secondary)
                    }
                    AstraIconButton(copied ? "Copied" : "Copy message", icon: copied ? "check" : "copy") {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(event.text, forType: .string)
                    }
                }
                if let issue = decisionIssue ?? workspace.host.problem?.message ?? feed.problem?.message {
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
                    Text("Saved copy. Check Inbox for updates.")
                        .foregroundStyle(.secondary)
                }
                if let action = event.applicationAction {
                    application(event, action: action, available: available)
                } else if event.category == "result" {
                    OrbitInboxResult(event: event, snapshot: workspace.host.snapshot)
                    if let file = event.artifact(in: workspace.store.snapshot) {
                        Button {
                            guard selection.current(in: feed) == event, !workspace.store.isStale,
                                  event.artifact(in: workspace.store.snapshot) == file else {
                                navigationError = true
                                return
                            }
                            navigationError = false
                            artifact = file
                        } label: {
                            AstraLabel("Open evidence", icon: "file-text")
                        }
                        .buttonStyle(AstraButtonStyle())
                        .disabled(!available || workspace.store.isStale)
                        .accessibilityIdentifier("orbit-inbox-artifact")
                    }
                } else {
                    PermissionRequestText(text: event.status == "unavailable" ? event.text : (selection.question?.text ?? event.text),
                                          review: CodexPermissionReview(event, provider: source?.provider))
                        .font(.system(size: 17, weight: .medium))
                }
                if event.applicationAction == nil && (event.category == "question" || event.category == "permission") {
                    decision(event, available: available)
                } else if event.category == "result" || event.category == "update" {
                    receipt(event, available: available)
                }
                Divider()
                HStack(alignment: .top) {
                    AstraDisclosure("Event details") {
                        InboxEventMetadata(event: event).padding(.vertical, 6)
                    }
                    .accessibilityIdentifier("orbit-inbox-event-details")
                    Spacer(minLength: 8)
                    if let target = event.target, target == selection.event.target, target == source?.target {
                        AstraIconButton("Open conversation", icon: "message-square") {
                            navigationError = selection.current(in: feed) != event || !workspace.showAgent(target)
                        }
                        .disabled(!available)
                        .accessibilityIdentifier("orbit-inbox-open-agent")
                    }
                }
                if navigationError { Text("Activity has changed. Check this item and try again.").foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 8).padding(.vertical, 14)
            .frame(maxWidth: 790, alignment: .leading).frame(maxWidth: .infinity)
        }
        .onChange(of: recoverableReview, initial: true) { _, event in
            guard let event, event == recoverableReview else { return }
            recoveredReview = selection.id
            workspace.application.recoverReview(event)
        }
        .onChange(of: responseConfirmed) { _, confirmed in
            if confirmed { resolved(nil) }
        }
        .sheet(item: $artifact) { ArtifactReader(artifact: $0, store: workspace.store) }
    }

    private var recoverableReview: NativeEvent? {
        guard !workspace.demo, recoveredReview != selection.id, decisionIssue == nil,
              let event = selection.current(in: feed), selection.acceptsTarget(event),
              workspace.application.canRecoverReview(event) else { return nil }
        return event
    }

    private var responseConfirmed: Bool {
        guard submitted, let question = selection.question, workspace.host.isReady,
              let snapshot = workspace.host.snapshot,
              question.target.ownerID == snapshot.ownerID else { return false }
        return !snapshot.questions.contains(question)
    }

    @ViewBuilder private func application(_ event: NativeEvent, action: NativeApplicationAction, available: Bool) -> some View {
        let model = workspace.application
        Text(verbatim: event.text).font(.system(size: 17, weight: .medium)).textSelection(.enabled)
        if let reason = action.reason { Text(verbatim: reason).foregroundStyle(.secondary) }
        if let target = action.targetName {
            Text(verbatim: "Target · " + target).textSelection(.enabled)
        }
        if event.status == "pending" {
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
                if !model.busy && feed.isCurrent && (live != proposal || !selection.acceptsTarget(event)) {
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
            if let validation = action.validation { Text(verbatim: validation).textSelection(.enabled) }
            if let time = action.decidedAtMs {
                Text(verbatim: "Decision · " + Date(timeIntervalSince1970: Double(time) / 1_000).formatted())
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func decision(_ event: NativeEvent, available: Bool) -> some View {
        if event.status == "pending", event.kind == "question",
           let source = event.source(in: workspace.host.snapshot), source.target == event.target,
           let id = event.questionID, !id.hasPrefix("codex-input."), let reason = source.reportingBlocker {
            Text(verbatim: reason).foregroundStyle(.secondary).textSelection(.enabled)
        } else if let audit = event.permissionAudit, event.kind == "permission",
           audit.choice != nil || audit.closedAtMs != nil {
            InboxPermissionHistory(audit: audit)
        } else if let question = selection.question, event.status == "pending", event.target == selection.event.target {
            // Keep the editor mounted during a refresh. Sending still requires
            // a current pin and the exact live prompt at the time of the action.
            let review = InboxReview(selection: selection, feed: feed, submitted: { submitted = true })
            let canRespond = available && feed.displayedQuestion(for: event) == question && feed.matchesPinnedRecipient(event)
            if question.kind == "permission" {
                Text(verbatim: "Request \(question.id) · Execution \(question.target.executionID)")
                    .font(.callout).textSelection(.enabled)
                OrbitInboxPermission(question: question, controller: workspace.chat, review: review)
                    .disabled(!canRespond)
            } else {
                Text(verbatim: "Answer \(event.source(in: workspace.host.snapshot)?.name ?? event.origin.taskID) directly")
                    .foregroundStyle(.secondary)
                OrbitInboxReply(question: question, controller: workspace.chat, review: review)
                    .disabled(!canRespond)
            }
            if available && !canRespond {
                Text("This request or account changed. Reopen it before responding.").foregroundStyle(.secondary)
            }
        } else if available && event.status == "pending" {
            Text("This request changed. Reopen it before responding.").foregroundStyle(.secondary)
        }
        ForEach(event.responses(in: feed.rows)) { response in
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: response.author(in: workspace.host.snapshot)).font(.headline)
                Text(verbatim: response.text).textSelection(.enabled)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading).astraCard()
        }
    }

    @ViewBuilder private func receipt(_ event: NativeEvent, available: Bool) -> some View {
        HStack(spacing: 12) {
            if busy {
                ProgressView("Saving…").controlSize(.small)
            } else if event.acknowledged {
                AstraLabel("Acknowledged by you", icon: "circle-check").foregroundStyle(.secondary)
            } else {
                if event.category == "result" && !event.read {
                    Button("Mark read") { mark(event, false) }
                }
                Button("Acknowledge") { mark(event, true) }
                    .accessibilityIdentifier("orbit-inbox-acknowledge")
                    .help("Record your acknowledgement without sending a message")
            }
        }
        .buttonStyle(AstraButtonStyle())
        .disabled(!available || busy)
    }
}

private struct InboxPermissionHistory: View {
    let audit: NativePermissionAudit

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
            InboxFact("Your choice", audit.decision ?? "No decision recorded")
            if let time = audit.decidedAtMs {
                InboxFact("Decided", Date(timeIntervalSince1970: Double(time) / 1_000).formatted())
            }
            if let time = audit.closedAtMs {
                InboxFact("Request closed", Date(timeIntervalSince1970: Double(time) / 1_000).formatted())
            }
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit-inbox-permission-history")
    }
}

/// Verification, recorded acceptance and personal reading state are independent.
struct OrbitInboxResult: View {
    let event: NativeEvent
    let snapshot: NativeHostSnapshot?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: event.text).font(.system(size: 16))
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
                InboxFact("Evidence", event.verified ? "Verified" : "Unverified")
                InboxFact("Acceptance", event.acceptanceLabel)
                if let evidence = event.evidence(in: snapshot) {
                    InboxFact("Summary", evidence.summary)
                }
            }
            if let id = event.evidenceID {
                AstraDisclosure("Evidence details") {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                        InboxFact("Evidence ID", id)
                        if let path = PortfolioArtifact.filePath(event.evidence(in: snapshot)?.path) {
                            GridRow {
                                Text("File").foregroundStyle(.secondary)
                                HStack(spacing: 6) {
                                    Text(verbatim: WorkspaceLocation.pathLabel(path))
                                    WorkspacePathButton(path: path, actionLabel: "Copy artifact path")
                                }
                            }
                        }
                    }
                    .font(.callout)
                }
            }
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit-inbox-result")
    }
}

private struct InboxEventMetadata: View {
    let event: NativeEvent

    var body: some View {
        let target = event.origin
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
            InboxFact("Event", event.id)
            InboxFact("Task", target.taskID)
            InboxFact("Brief", String(target.revision))
            if let action = event.applicationAction {
                InboxFact("Operation", action.operation)
                InboxFact("Proposal", action.id)
            }
            InboxFact("Conversation", target.conversationID)
            InboxFact("Attempt", target.attemptID)
            InboxFact("Generation", String(target.generation))
            InboxFact("Execution", target.executionID)
            if let turn = target.turnID { InboxFact("Turn", turn) }
            if let parent = event.parentID { InboxFact("Parent", parent) }
            if let request = event.questionID { InboxFact("Request", request) }
            if let correlation = event.correlationID { InboxFact("Correlation", correlation) }
        }
        .font(.callout).textSelection(.enabled)
    }
}

private struct InboxFact: View {
    let label, value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }

    var body: some View {
        GridRow {
            Text(verbatim: label).foregroundStyle(.secondary)
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
        }
    }
}
