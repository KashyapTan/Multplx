import SwiftUI

@MainActor struct DecisionHistoryWidget: View {
    let context: WidgetContext
    @State private var feed = DecisionHistoryWidgetFeed()
    @State private var projectID: String?
    @State private var request = Request()

    private struct Request: Equatable {
        var before: String?
        var id = UUID()
    }

    private struct Read: Equatable {
        let scope: DecisionHistoryWidgetFeed.Scope?
        let request: Request
    }

    var body: some View {
        let host = context.workspace.host
        let live = host.hasLiveSnapshot && !context.stale ? host.snapshot : nil
        if context.collapsed {
            if let live {
                let count = live.answeredCount(projectID: projectID)
                let summary = count == 1 ? "1 reply" : "\(count) replies"
                Text(context.size.width < 68 ? String(count) : summary)
                    .lineLimit(1)
                    .help("\(count) answers with a linked reply")
                    .accessibilityLabel("\(count) answers with a linked reply in the current snapshot")
            } else {
                Text("Updating").lineLimit(1)
            }
        } else {
            let scope = DecisionHistoryWidgetFeed.Scope(live, projectID: projectID)
            let read = Read(scope: scope, request: request)
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if projectID != nil || !context.compact { filter(live) }
                    if let scope, let live {
                        if !scope.canDisplay(feed.scope) {
                            Text("Loading…").foregroundStyle(.secondary)
                        } else {
                            records(feed.scope ?? scope, in: live)
                        }
                    } else {
                        Text("History unavailable").foregroundStyle(.secondary)
                    }
                    if projectID == nil && context.compact { filter(live) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .task(id: read) {
                let earlier = read.request.before != nil && read.request.before == feed.next
                await feed.read(scope, earlier: earlier) { before in
                    guard let live, let scope else { throw NativeHostError.stale }
                    do {
                        return try await host.decisionPage(snapshot: live, projectID: scope.projectID, before: before)
                    } catch let error as NativeHostError where error == .stale && host.hasLiveSnapshot && !host.isReady {
                        // The next cursor restarts this task. Only suppress the
                        // superseded read, never a real rejection at this cursor.
                        throw CancellationError()
                    }
                }
            }
        }
    }

    @ViewBuilder private func filter(_ snapshot: NativeHostSnapshot?) -> some View {
        if let snapshot, !snapshot.projects.isEmpty || projectID != nil {
            let selected = projectID.map(snapshot.decisionProjectLabel) ?? "All projects"
            Menu {
                Button("All projects") { select(nil) }
                ForEach(snapshot.projects) { project in
                    Button { select(project.id) } label: {
                        Text(verbatim: snapshot.decisionProjectLabel(project.id))
                    }
                }
            } label: {
                Text(verbatim: selected).lineLimit(1)
                    .font(.astra(.callout)).frame(minHeight: 22)
            }
            .menuStyle(.borderlessButton)
            .help("Filter decision history by project")
            .accessibilityLabel("Filter decision history by project")
            .accessibilityValue(Text(verbatim: selected))
        }
    }

    private func select(_ id: String?) {
        projectID = id
        request = Request()
    }

    @ViewBuilder private func records(_ scope: DecisionHistoryWidgetFeed.Scope, in snapshot: NativeHostSnapshot) -> some View {
        ForEach(feed.rows, id: \.decision.id) { row in
            let source = row.historySource(in: snapshot)
            if row.decision.id != feed.rows.first?.decision.id { Divider() }
            Button {
                let host = context.workspace.host
                context.showInspector { close in
                    DecisionHistoryWidgetInspector(row: row, source: source, scope: scope, host: host, close: close)
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: row.question.text)
                        .lineLimit(context.expanded ? 6 : 2)
                    HStack(alignment: .top, spacing: 6) {
                        WidgetSymbol(.answer, label: "Your answer")
                        Text(verbatim: row.previewAnswer).fontWeight(.medium)
                            .lineLimit(context.expanded ? 10 : (context.compact ? 2 : 4))
                    }
                    if row.question.status == "superseded" {
                        Text("Earlier assignment").font(.astra(.caption)).foregroundStyle(.secondary)
                    } else if context.size.height >= 150 && !row.taskName.isEmpty {
                        Text(verbatim: row.taskName).font(.astra(.caption)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .contentShape(Rectangle())
            }
            .help("Read the original question, answer and any linked reply")
            .accessibilityLabel(Text(verbatim: row.question.text))
            .accessibilityValue(Text(verbatim: "Your answer, " + row.previewAnswer))
            .accessibilityHint("Open the decision to check delivery and any reply")
            .accessibilityIdentifier("widget-history-record")
        }
        if let problem = feed.problem {
            Text(problem).foregroundStyle(.secondary)
            Button("Retry") { request = Request(before: feed.next) }
                .help("Retry loading decision history")
                .accessibilityLabel("Retry loading decision history")
        } else if feed.loadingEarlier {
            if !feed.rows.isEmpty { Text("Loading earlier answers…") }
        } else if feed.next != nil {
            Button("Earlier answers") { request = Request(before: feed.next) }
                .accessibilityIdentifier("widget-history-earlier")
        } else if feed.rows.isEmpty {
            Text("No recorded answers").foregroundStyle(.secondary)
        }
    }
}

@MainActor private struct DecisionHistoryWidgetInspector: View {
    let row: NativeDecision
    let source: String
    let scope: DecisionHistoryWidgetFeed.Scope
    let host: NativeHostStore
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Decision History").font(.astra(.headline))
                Spacer()
                AstraIconButton("Close decision history", icon: "x", action: close)
            }
            AstraScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !host.hasLiveSnapshot || DecisionHistoryWidgetFeed.Scope(host.snapshot, projectID: scope.projectID) != scope {
                        Text("Earlier snapshot. Reopen the decision for the latest status.").foregroundStyle(.orange)
                    }
                    Text(row.historyStage).font(.astra(.headline))
                    Text(verbatim: row.historyTask).fontWeight(.medium)
                    Text(verbatim: source)
                    Text(verbatim: "Brief \(row.question.origin.revision) · \(row.question.questionID ?? "")")
                        .font(.astra(.caption)).foregroundStyle(.secondary)
                    event("Original question", row.question)
                    if !row.choices.isEmpty {
                        AstraDisclosure("Original choices (\(row.choices.count))") {
                            ForEach(AstraStringItem.rows(row.choices)) { choice in
                                Text(verbatim: "• " + choice.text).foregroundStyle(.secondary)
                            }
                        }
                    }
                    event("Saved answer", row.decision)
                    if row.submitted {
                        Text("Submission time unavailable").font(.astra(.caption)).foregroundStyle(.secondary)
                    } else { Text("No submission receipt recorded.") }
                    if let reply = row.reply {
                        event("Linked reply", reply)
                    } else {
                        Text("No linked reply recorded.").foregroundStyle(.secondary)
                    }
                }
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding()
    }

    private func event(_ label: String, _ event: NativeEvent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            Text(label).fontWeight(.medium)
            Text(event.historyTime).font(.astra(.caption)).foregroundStyle(.secondary)
            Text(verbatim: event.text)
        }
    }
}
