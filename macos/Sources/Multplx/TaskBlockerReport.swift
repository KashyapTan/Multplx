import SwiftUI

/// A report describes the assignment. The execution can separately be idle.
/// Acknowledging an update does not mean its blocker was resolved.
struct TaskBlockerReport: View {
    let report: NativeEvent

    static func latest(_ rows: [NativeEvent], for agent: NativeAgent) -> NativeEvent? {
        let target = agent.target
        guard !agent.archived, agent.queue.isEmpty, target.turnID == nil,
              agent.state == "idle" || agent.state == "blocked",
              // The host orders reports newest first. Do not search past a
              // newer progress report, failure or result for an older blocker.
              let row = rows.first(where: { $0.category == "update" || $0.category == "result" }),
              row.category == "update", row.kind == "blocked", row.status == "reported",
              row.actor == "agent", row.actorID == agent.id, row.target == target,
              row.origin.belongsToAssignment(target), row.origin.ownerID == target.ownerID,
              row.origin.epoch == target.epoch, row.origin.executionID == target.executionID,
              row.origin.sessionID == target.sessionID, !row.text.isEmpty else { return nil }
        return row
    }

    static func current(_ feed: NativeEventFeed, for agent: NativeAgent) -> NativeEvent? {
        guard feed.isCurrent, let task = feed.task, task.target == agent.target,
              !task.verified, !task.delivered else { return nil }
        return latest(feed.rows, for: agent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                Text("Latest report · Blocked").font(.headline)
                if let date = report.agentDate {
                    Text(date, format: .dateTime.month().day().hour().minute())
                        .font(.callout).foregroundStyle(AstraStyle.muted)
                }
            }
            // A public mx_report summary is bounded to 300 characters. Show it
            // intact so a dependency at the end remains visible.
            Text(verbatim: report.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}
