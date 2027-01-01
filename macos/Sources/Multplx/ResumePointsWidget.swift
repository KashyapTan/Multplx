import SwiftUI

@MainActor struct ResumePointsWidget: View {
    let context: WidgetContext
    @State private var problem: String?
    private var workspace: Workspace { context.workspace }

    var body: some View {
        content.onDisappear { workspace.resumePoints.clearCache() }
    }

    @ViewBuilder private var content: some View {
        if let state = workspace.host.snapshot {
            let points = workspace.resumePoints.points(in: state, defaults: workspace.widgetDefaults)
            if points.isEmpty {
                Text(context.collapsed ? "No positions" : "Close a conversation to save its position.")
                    .foregroundStyle(.secondary)
            } else if context.collapsed, let latest = points.first {
                let name = context.distinctThreadTitles[latest.0.target] ?? latest.0.name
                let project = latest.0.projectID.map(state.decisionProjectLabel)
                let label = [name, project].compactMap { $0 }.joined(separator: " in ")
                Text(verbatim: context.size.width < 68 ? String(points.count) :
                     (context.stale ? "Stale, " : "") + label)
                    .lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel("\(points.count) saved positions. Last visited \(name)")
                    .help(Text(verbatim: "\(points.count) saved positions. Last visited \(label)"))
            } else {
                let titles = context.distinctThreadTitles
                AstraScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if context.stale { Text("Reconnect to return").foregroundStyle(.secondary) }
                        if let problem { Text(problem).foregroundStyle(.orange) }
                        ForEach(points, id: \.1.id) { agent, point in
                            let name = titles[agent.target] ?? agent.name
                            let available = agent.target.ownerID == state.ownerID && point.recordedTab(in: agent) != nil
                            let project = agent.projectID.map(state.decisionProjectLabel)
                            let tab = point.destinationTab?.rawValue ?? "Unavailable"
                            let place = project.map { "\(tab) tab in \($0)" } ?? "\(tab) tab"
                            Button { open(agent.target, point) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 5) {
                                        WidgetSymbol(available ? .resume : .warning,
                                                     label: available ? "Return to saved position" : "Position unavailable")
                                        Text(verbatim: name).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                                    }
                                    Text(verbatim: place).lineLimit(2)
                                    if !context.compact || points.count == 1 {
                                        Text(point.date.formatted(date: .abbreviated, time: .shortened))
                                            .font(.astra(.caption)).foregroundStyle(.secondary)
                                    }
                                    if !available {
                                        Text("Saved message unavailable").foregroundStyle(.orange).font(.astra(.caption))
                                    } else if !context.compact, let id = point.message,
                                              let message = agent.messages.first(where: { $0.id == id }) {
                                        Text(message.recordedDate.map { "Message from " + $0.formatted() } ?? "Saved message")
                                            .font(.astra(.caption)).foregroundStyle(.secondary)
                                    }
                                }
                                .multilineTextAlignment(.leading).padding(.vertical, 3)
                                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading).contentShape(Rectangle())
                            }
                            .disabled(!available || context.stale)
                            .help(Text(verbatim: "\(name)\n\(place)\n\(point.date.formatted())\n" + (available
                                ? "Return to the saved position without sending a message."
                                : "The saved message is unavailable.")))
                            .accessibilityLabel(Text(verbatim: name))
                            .accessibilityValue(Text(verbatim: "\(place), \(point.date.formatted())\(available ? "" : ", saved message unavailable")"))
                            .accessibilityHint("Return to this local position without sending anything")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            Text("History unavailable")
        }
    }

    private func open(_ target: NativeTarget, _ point: ResumePoint) {
        problem = !context.stale && point.open(target, in: workspace)
            ? nil : "Saved position unavailable. Check the current assignment."
    }
}

extension ResumePoint {
    @MainActor func open(_ target: NativeTarget, in workspace: Workspace) -> Bool {
        guard workspace.resumePointsEnabled, workspace.host.isReady, !workspace.store.isStale,
              let state = workspace.host.snapshot,
              let agent = state.agents.first(where: { $0.target == target }),
              let tab = resolve(in: state, agent: agent),
              workspace.showAgent(target), let selection = workspace.sheet?.agent else { return false }
        selection.resumeVisit = ResumePointsVisit(id: id, message: message)
        selection.workspaceTab = tab
        return true
    }
}
