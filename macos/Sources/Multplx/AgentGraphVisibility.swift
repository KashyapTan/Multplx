import SwiftUI

private extension NativeAgent {
    // Individual threads have graph controls but no assignment lifecycle.
    var supportsGraphVisibility: Bool {
        target.taskID != "main" && (isIndividual || hasLifecycleProjection)
    }
}

/// A visual preference never mutates the agent or its task record locally.
/// Share pending intent between Tasks and Home until a refreshed snapshot
/// confirms it. Host writes always bind the entire selected target.
@MainActor @Observable final class AgentGraphVisibility {
    private(set) var pending: [NativeTarget: Bool] = [:]
    private(set) var errors: [NativeTarget: String] = [:]

    func canChange(_ agent: NativeAgent, host: NativeHostStore) -> Bool {
        guard agent.supportsGraphVisibility,
              host.hasLiveSnapshot, let snapshot = host.snapshot, snapshot.ownerID == agent.target.ownerID,
              pending[agent.target] == nil else { return false }
        return snapshot.agents.contains {
            $0.target == agent.target && $0.supportsGraphVisibility && $0.graphHidden == agent.graphHidden
        }
    }

    @discardableResult
    func toggle(_ agent: NativeAgent, host: NativeHostStore) -> Task<Void, Never>? {
        guard canChange(agent, host: host) else { return nil }
        let target = agent.target
        let hidden = !agent.graphHidden
        pending[target] = hidden
        errors[target] = nil
        return Task {
            defer { pending[target] = nil }
            do {
                guard let reviewed = await host.readySnapshot(for: target),
                      reviewed.agents.contains(where: {
                          $0.target == target && $0.supportsGraphVisibility && $0.graphHidden == agent.graphHidden
                      }) else { throw NativeHostError.stale }
                let operation = hidden ? "hide_from_graph" : "restore_to_graph"
                let receipt: NativeReceipt = try await host.request(operation, NativeTargetPayload(target: target))
                guard receipt.status == "saved", host.isReady, let snapshot = host.snapshot, snapshot.cursor >= receipt.cursor,
                      snapshot.ownerID == target.ownerID,
                      let current = snapshot.agents.first(where: { $0.target.belongsToAssignment(target) }),
                      current.graphHidden == hidden else {
                    errors[target] = "Graph change unconfirmed. Check delivery before trying again."
                    return
                }
            } catch {
                errors[target] = error.localizedDescription
            }
        }
    }
}

struct AgentGraphControl: View {
    let agent: NativeAgent
    let readOnly: Bool
    var compact = false
    @Environment(NativeHostStore.self) private var host

    var body: some View {
        if agent.supportsGraphVisibility {
            let visibility = host.graphVisibility
            let desired = visibility.pending[agent.target]
            let hidden = desired ?? agent.graphHidden
            let title = desired == nil
                ? (hidden ? "Restore to graph" : "Hide from graph")
                : (hidden ? "Hiding from graph…" : "Restoring to graph…")
            let hint = hidden
                ? "Restore normal visibility. Use Search agents to find earlier work."
                : agent.isIndividual ? "Hide only this node. The thread stays available in Chat."
                : "Hide only this node. Work continues and remains available in Tasks. Decisions stay in Inbox."
            let icon = desired == nil ? (hidden ? "eye" : "eye-off") : "clock-3"
            Group {
                if compact {
                    WorkspaceToolbarButton(symbol: icon, label: title, help: hint) {
                        visibility.toggle(agent, host: host)
                    }
                } else {
                    Button { visibility.toggle(agent, host: host) } label: {
                        AstraLabel(title, icon: icon)
                    }
                    .buttonStyle(AstraButtonStyle())
                    .help(hint)
                }
            }
            .disabled(readOnly || !visibility.canChange(agent, host: host))
            .accessibilityIdentifier(compact ? "agent-toolbar-visibility" : "agent-graph-visibility")
            .accessibilityLabel(title)
            .accessibilityHint(hint)
            if !compact {
                Text(hint).font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
                if let failure = visibility.errors[agent.target] {
                    AgentDisclosure(text: failure, subject: "graph change")
                }
            }
        }
    }
}
