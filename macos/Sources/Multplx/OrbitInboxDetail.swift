import SwiftUI

struct OrbitInboxDetail: View {
    let workspace: Workspace
    let selection: InboxSelection
    let busy: Bool
    let mark: (NativeEvent, Bool) -> Void

    @State private var artifact: PortfolioArtifact?
    @State private var navigationError = false
    @State private var copied = false
    private var feed: NativeEventFeed { workspace.host.events }

    var body: some View {
        let displayed = selection.displayed(in: feed)
        let event = displayed ?? selection.event
        let available = displayed != nil && event.target == selection.event.target
            && workspace.host.hasLiveSnapshot && feed.problem == nil
        let source = event.source(in: workspace.host.snapshot)
        AstraScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text(verbatim: source?.name ?? event.origin.taskID).font(.headline)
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
                Text(verbatim: "\(event.origin.taskID) · Brief \(event.origin.revision) · \(event.author(in: workspace.host.snapshot))")
                    .foregroundStyle(.secondary).textSelection(.enabled)
                if displayed == nil && feed.hasPage {
                    Text("Saved copy. Check Inbox for updates.")
                        .foregroundStyle(.secondary)
                }
                if event.category == "result" {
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
                    PermissionRequestText(text: selection.question?.text ?? event.text,
                                          review: CodexPermissionReview(event, provider: source?.provider))
                        .font(.system(size: 17, weight: .medium))
                }
                if event.category == "question" || event.category == "permission" {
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
        .sheet(item: $artifact) { ArtifactReader(artifact: $0, store: workspace.store) }
    }

    @ViewBuilder private func decision(_ event: NativeEvent, available: Bool) -> some View {
        if let question = selection.question, event.status == "pending", event.target == selection.event.target {
            // Keep the editor mounted during a refresh. Sending still requires
            // a current pin and the exact live prompt at the time of the action.
            let review = InboxReview(selection: selection, feed: feed)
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
            if event.acknowledged {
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

/// The host's verification, recorded delivery by the direct parent and the
/// user's personal reading state are independent observations.
struct OrbitInboxResult: View {
    let event: NativeEvent
    let snapshot: NativeHostSnapshot?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: event.text).font(.system(size: 16))
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
                InboxFact("Evidence", event.verified ? "Verified" : "Unverified")
                InboxFact("Parent review", event.delivered ? "Accepted by parent" : "No acceptance recorded")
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
