import SwiftUI

struct DraftCounts: Sendable, Equatable {
    var count = 0
    var heldID: String?
    var storageProblem = false
}

struct DraftArchiveRequest: Sendable, Equatable {
    let directory: URL
    let keys: [ChatDraftKey]

    func read() async throws -> [ChatDraftKey: DraftCounts] {
        var result = [ChatDraftKey: DraftCounts]()
        for key in keys {
            try Task.checkCancellation()
            result[key] = ChatDrafts.counts(for: key, in: directory)
        }
        return result
    }
}

struct DraftsQueuesRow: Identifiable {
    let target: NativeTarget
    let name: String
    let drafts, queued, held, replies, routed, unknown: Int
    let paused, storageProblem, detachedEdit: Bool
    var id: String { target.conversationID }

    // Join once on the exact target. Settled questions have no reply
    // draft and never require a lookup in the controller.
    static func replyCounts(_ questions: [NativeQuestion], hasDraft: (NativeQuestion) -> Bool) -> [NativeTarget: Int] {
        var replies = [NativeTarget: Int]()
        for question in questions where question.status == "pending" && hasDraft(question) {
            replies[question.target, default: 0] += 1
        }
        return replies
    }

    init(agent: NativeAgent, counts: DraftCounts, replies: Int) {
        target = agent.target
        name = agent.name
        queued = agent.queue.count
        routed = agent.queue.filter { $0.routed == true }.count
        unknown = agent.queue.filter { $0.routed == nil }.count
        held = agent.queue.filter(\.held).count
        paused = agent.paused && queued > 0
        self.replies = replies
        storageProblem = counts.storageProblem
        // While held, the edit buffer and its pending item are one entry.
        detachedEdit = counts.heldID.map { token in
            !agent.queue.contains { $0.held && $0.id == token }
        } ?? false
        drafts = counts.count + replies + (detachedEdit ? 1 : 0)
    }

    static func summary(drafts: Int, queued: Int) -> String {
        let parts = [drafts > 0 ? (drafts == 1 ? "1 draft" : "\(drafts) drafts") : nil,
                     queued > 0 ? "\(queued) queued" : nil].compactMap { $0 }
        return parts.isEmpty ? "No pending messages" : parts.joined(separator: ", ")
    }

    var notes: [String] {
        [storageProblem ? "Check unsaved changes" : nil,
         detachedEdit ? "Edit left the queue" : nil,
         paused ? "Queue paused" : nil,
         held > 0 ? (held == 1 && queued == 1 ? "Held for editing" : "\(held) held for editing") : nil,
         routed > 0 ? "\(routed) routed" : nil, unknown > 0 ? "\(unknown) with unknown source" : nil,
         replies > 0 ? (replies == 1 ? "1 reply draft" : "\(replies) reply drafts") : nil]
            .compactMap { $0 }
    }

    var detail: String {
        let totals = drafts + queued > 0 ? [Self.summary(drafts: drafts, queued: queued)] : []
        return (totals + notes).joined(separator: ", ")
    }
}

@MainActor struct DraftsQueuesWidget: View {
    let context: WidgetContext
    @State private var archives = [ChatDraftKey: DraftCounts]()
    @State private var problem: String?
    private var workspace: Workspace { context.workspace }

    var body: some View {
        if let state = workspace.host.snapshot {
            let shelf = workspace.chat.drafts
            // New individual threads stay local until their first send. The
            // composer list includes these only in the current session.
            let recipients = state.composerRecipients
            let request = shelf.unreadArchives(recipients.map { ChatDraftKey($0.target) })
            let replies = DraftsQueuesRow.replyCounts(state.questions) { !workspace.chat.replyDraft(for: $0).isEmpty }
            let rows = recipients.compactMap { agent -> DraftsQueuesRow? in
                let key = ChatDraftKey(agent.target)
                let counts = shelf.loadedCounts(key) ?? archives[key] ?? DraftCounts()
                let row = DraftsQueuesRow(agent: agent, counts: counts, replies: replies[agent.target] ?? 0)
                return row.drafts + row.queued > 0 || row.storageProblem ? row : nil
            }
            content(rows, loading: request.keys.contains { archives[$0] == nil }, previews: state.threadPreviews, recipients: recipients)
                // The controller resolves reply drafts for the selected session.
                // Re-read counts on returning from Inbox or an agent sheet.
                .disabled(workspace.sheet != nil)
                .task(id: request) {
                    do {
                        let counts = try await request.read()
                        try Task.checkCancellation()
                        archives = counts
                    } catch { return }
                }
        } else {
            Text("Chats unavailable")
        }
    }

    private func titles(for previews: [NativeAgent], among recipients: [NativeAgent]) -> [NativeTarget: String] {
        var titles = context.distinctThreadTitles
        guard !previews.isEmpty else { return titles }
        // Several previews can have the same provisional name. Use their
        // identities, never the private draft or its attachment names.
        let suffixes = PortfolioSnapshot.threadSuffixes(recipients)
        for preview in previews {
            if let suffix = suffixes[preview.id] {
                titles[preview.target] = preview.name + " · " + suffix
            }
        }
        return titles
    }

    @ViewBuilder private func content(_ rows: [DraftsQueuesRow], loading: Bool,
                                      previews: [NativeAgent], recipients: [NativeAgent]) -> some View {
        let drafts = rows.reduce(0) { $0 + $1.drafts }
        let queued = rows.reduce(0) { $0 + $1.queued }
        let partial = rows.contains(where: \.storageProblem)
        if context.collapsed {
            let full = DraftsQueuesRow.summary(drafts: drafts, queued: queued)
            let title = loading ? "Checking drafts…" : partial ? "Check saved drafts" : full
            let short = loading ? "…" : partial ? "Check" : String(drafts + queued)
            if !loading && !partial && !context.stale && (drafts > 0) != (queued > 0) {
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: full).lineLimit(1).fixedSize()
                    HStack(spacing: 3) {
                        WidgetSymbol(drafts > 0 ? .draft : .queue, label: full)
                        Text(verbatim: short).lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                .monospacedDigit()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: full)).help(full)
            } else {
                WidgetRecordSummary(value: short, label: title, stale: context.stale)
            }
        } else {
            AstraScrollView {
                LazyVStack(alignment: .leading, spacing: context.compact ? 6 : 9) {
                    if context.stale { Text("Last known counts").foregroundStyle(.secondary) }
                    if let problem { Text(problem).foregroundStyle(.orange) }
                    if loading { Text("Checking drafts…").foregroundStyle(.secondary) }
                    else if rows.isEmpty { Text("No drafts or queued messages").foregroundStyle(.secondary) }
                    let titles = self.titles(for: previews, among: recipients)
                    ForEach(rows) { row in
                        let title = titles[row.target] ?? row.name
                        Button { open(row) } label: {
                            VStack(alignment: .leading, spacing: context.compact ? 2 : 5) {
                                Text(verbatim: title).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                                if row.drafts > 0 {
                                    HStack(spacing: 6) {
                                        WidgetSymbol(.draft, label: "Unsent draft")
                                        Text(row.drafts == 1 ? "Draft" : "\(row.drafts) drafts")
                                    }
                                }
                                if row.queued > 0 {
                                    HStack(spacing: 6) {
                                        WidgetSymbol(.queue, label: "Queued messages")
                                        Text(row.queued == 1 ? "Queued" : "\(row.queued) queued")
                                    }
                                }
                                let notes = row.notes
                                if !notes.isEmpty {
                                    Text(notes.joined(separator: ", "))
                                        .foregroundStyle(row.storageProblem || row.detachedEdit ? Color.orange : .secondary)
                                        .font(.astra(.caption)).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .multilineTextAlignment(.leading).padding(.vertical, context.compact ? 1 : 3)
                            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading).contentShape(Rectangle())
                        }
                        .disabled(context.stale)
                        .help(Text(verbatim: "\(title)\n\(row.detail)\nOpen the chat to review pending messages."))
                        .accessibilityLabel(Text(verbatim: title))
                        .accessibilityValue(Text(verbatim: row.detail))
                        .accessibilityHint("Open this chat to review drafts or manage pending messages")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func open(_ row: DraftsQueuesRow) {
        // Only the existing transcript can hold, edit or delete. No queue
        // token, draft body or send intent is captured by the widget.
        guard !context.stale, workspace.host.isReady, !workspace.store.isStale,
              let agent = workspace.host.snapshot?.composerRecipients.first(where: { $0.target == row.target }),
              workspace.showAgent(agent.target), let selection = workspace.sheet?.agent else {
            problem = "Chat changed. Check the current assignment."
            return
        }
        problem = nil
        selection.workspaceTab = .transcript
        if !agent.queue.isEmpty { workspace.chat.drafts.drafts(for: agent.target).expanded = true }
    }
}
