import SwiftUI

/// A separate, explicitly reviewed list. Neither Stop turn nor Steer uses
/// this planner. New turns or descendants can never join a confirmed list.
struct AgentTeamStop: Identifiable {
    struct Member: Identifiable {
        let target: NativeTarget
        let name: String
        let parentID: String?
        let requestID = UUID().uuidString
        var id: String { target.conversationID }
    }

    let id = UUID()
    let root: NativeTarget
    let members: [Member]

    init?(root: NativeTarget, in snapshot: NativeHostSnapshot) {
        guard let members = Self.activeTurns(root: root, in: snapshot),
              members.contains(where: { $0.target != root }) else { return nil }
        self.root = root
        self.members = members
    }

    // After a child stops, the remaining coordinator may be the only
    // active member. Revalidate it even when a new review is unavailable.
    private static func activeTurns(root: NativeTarget, in snapshot: NativeHostSnapshot) -> [Member]? {
        guard !snapshot.readOnly, snapshot.ownerID == root.ownerID,
              let first = snapshot.agents.first(where: { $0.target == root }),
              !first.archived, first.allowsConversation,
              Set(snapshot.agents.map(\.id)).count == snapshot.agents.count else { return nil }
        let children = Dictionary(grouping: snapshot.agents, by: \.parentID)
        var pending = [first]
        var visited = Set<String>()
        var members = [Member]()
        while let agent = pending.popLast() {
            guard visited.insert(agent.id).inserted else { return nil }
            guard agent.target.ownerID == root.ownerID, !agent.archived else { continue }
            if agent.target.taskID == "main" && agent.id != first.id { return nil }
            if AgentAction.available(for: agent.target, in: snapshot).contains(.stop) {
                members.append(Member(target: agent.target, name: agent.name, parentID: agent.parentID))
            }
            pending.append(contentsOf: (children[agent.id] ?? []).reversed())
        }
        return members
    }

    /// Check the selected branch again before each operation. Request the
    /// root last so its own Stop cannot invalidate the remaining targets.
    @MainActor func submit(host: NativeHostStore) async -> [String] {
        var outcomes: [String] = []
        for member in members.reversed() {
            let label = "\(member.name) · \(member.id)"
            // A terminal notification can overtake the preceding receipt.
            // Join that read only. Never retry a stop or expand the review.
            guard let current = await host.readySnapshot(for: member.target),
                  Self.activeTurns(root: root, in: current)?.contains(where: {
                      $0.target == member.target && $0.parentID == member.parentID
                  }) == true else {
                outcomes.append("\(label) · Skipped. The turn, owner or team changed.")
                continue
            }
            do {
                let receipt = try await AgentAction.stop.perform(on: member.target, host: host, id: member.requestID)
                outcomes.append("\(label) · \(GraphModel.display(receipt.status)) · \(receipt.message)")
            } catch let error as NativeHostError where ["blocked", "invalid_state", "stale_target"].contains(error.code) {
                outcomes.append("\(label) · Stop declined. \(error.message)")
            } catch {
                outcomes.append("\(label) · Stop unconfirmed. \(error.localizedDescription)")
            }
        }
        return outcomes
    }
}

struct AgentTeamStopButton: View {
    let root: NativeTarget
    var readOnly = false
    @Environment(NativeHostStore.self) private var host
    @State private var review: AgentTeamStop?
    @State private var outcomes = [String]()
    @State private var sending = false

    var body: some View {
        // Keep the presentation and its results mounted when the trigger
        // disappears during a refresh or after the last descendant stops.
        VStack(alignment: .leading, spacing: 10) {
            if !readOnly, let snapshot = host.snapshot, let team = AgentTeamStop(root: root, in: snapshot) {
                Button("Stop Team…") { outcomes = []; review = team }
                    .buttonStyle(AstraButtonStyle())
                    .disabled(!host.hasLiveSnapshot || sending)
                    .accessibilityIdentifier("agent-review-team-stop")
            }
            if !outcomes.isEmpty {
                Text("Team stop requests").font(.astra(.headline))
                ForEach(outcomes.indices, id: \.self) { index in
                    Text(verbatim: outcomes[index]).textSelection(.enabled)
                }
            }
        }
        .sheet(item: $review) { team in
            VStack(alignment: .leading, spacing: 12) {
                Text("Stop these active turns?").font(.astra(.headline))
                Text("Only the listed turns will receive a stop request. Their queues will pause. Other agents, saved work and open questions remain separate.")
                AstraScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(team.members) { member in
                            Text(verbatim: "\(member.name) · \(member.id)").font(.astra(.body, weight: .medium))
                            Text(verbatim: member.target.turnID ?? "Starting · \(member.target.executionID)")
                                .foregroundStyle(AstraStyle.muted)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                if sending {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Requesting stops for the reviewed turns…")
                    }.accessibilityElement(children: .combine)
                } else {
                    Text("Each request is independent. A saved request does not confirm the turn stopped.")
                }
                HStack {
                    Spacer()
                    Button("Cancel") { review = nil }.keyboardShortcut(.cancelAction)
                    Button("Stop Team", role: .destructive) {
                        guard !sending, !readOnly, host.hasLiveSnapshot, team.root == root else { return }
                        sending = true
                        Task {
                            outcomes = await team.submit(host: host)
                            sending = false
                            review = nil
                        }
                    }
                    .disabled(readOnly || !host.hasLiveSnapshot || team.root != root)
                    .accessibilityIdentifier("agent-confirm-team-stop")
                }.disabled(sending)
            }
            .padding(24).frame(width: 460, height: 400).astraPanel()
            .interactiveDismissDisabled(sending)
            .astraModalClose(disabled: sending) { review = nil }
        }
    }
}
