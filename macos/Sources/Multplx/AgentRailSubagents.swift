import SwiftUI

/// Tasks span the session. Subagents belong only to the selected parent.
struct ChatChild: Identifiable {
    let id: String
    let title: String
    let model: String
    let status: AgentThreadStatus
    let avatar: Int
    let open: () -> Void

    @MainActor static func rows(scope: AgentWorkspaceScope, state: NativeHostSnapshot?,
                                select: @escaping (NativeTarget) -> Void) -> [Self] {
        scope.children.compactMap { node in
            guard let child = node.hostAgent, child.role != "side_chat", !child.isIndividual else { return nil }
            return Self(id: node.id, title: scope.recipient(node),
                        model: child.actualModel ?? child.requestedModel ?? child.provider,
                        status: AgentThreadStatus(node: node, state: state), avatar: scope.model.orbitIndex(for: node.id)) {
                select(child.target)
            }
        }
    }
}

struct AgentRailSubagents: View {
    let children: [ChatChild]
    @Binding var expanded: Bool
    let stale: Bool

    static func height(count: Int, expanded: Bool, available: CGFloat) -> CGFloat {
        let heading: CGFloat = 48
        guard expanded else { return heading }
        return heading + min(CGFloat(count) * 55 + 8, max(55, available * 0.32 - heading))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack {
                    AgentRailHeading(title: "Subagents", icon: "coding-agent", count: children.count)
                    Spacer(minLength: 4)
                    AstraIcon(expanded ? "chevron-down" : "chevron-right", size: 13)
                        .foregroundStyle(AstraStyle.muted).padding(.trailing, 8)
                }
                .frame(height: 48).contentShape(Rectangle())
            }
            .astraButtonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("chat-subagents")
            if expanded {
                AstraScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(children) { row($0) }
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .padding(.horizontal, 12)
    }

    private func row(_ child: ChatChild) -> some View {
        Button(action: child.open) {
            HStack(spacing: 10) {
                OrbitAvatar(index: child.avatar, size: 27)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: child.title).font(.astra(size: 12.5, weight: .medium))
                    Text(verbatim: child.model).font(.astra(size: 11.5)).foregroundStyle(AstraStyle.muted)
                }.lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                AgentThreadMark(status: child.status).frame(width: 16, height: 16)
                AstraIcon("chevron-right", size: 12).foregroundStyle(AstraStyle.muted)
            }
            .padding(.horizontal, 8).frame(height: 55).contentShape(Rectangle())
        }
        .astraButtonStyle(.plain).astraSelection(false)
        .disabled(stale)
        .accessibilityIdentifier("chat-subagent-" + child.id)
        .accessibilityLabel(Text(verbatim: "Open \(child.title) in Chat"))
        .accessibilityValue(Text(verbatim: "\(child.model), \(child.status.rawValue)"))
        .help(Text(verbatim: "Open \(child.title) in Chat\n\(child.model) · \(child.status.rawValue)"))
    }
}
