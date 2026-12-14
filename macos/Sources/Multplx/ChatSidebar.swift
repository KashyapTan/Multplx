import SwiftUI

/// Reuse the graph's validated parent links, including native children and
/// detached/circular branches. Filtering a parent out promotes the child.
struct ChatSidebarRow: Identifiable {
    var id: String { node.id }
    let node: GraphNode
    let depth: Int
    let expandable: Bool

    static func rows(snapshot: PortfolioSnapshot, project: String?, collapsed: Set<String>) -> [Self] {
        let model = GraphModel(snapshot)
        let branches = model.nodes.filter { node in
            guard let project, !node.isRoot else { return true }
            let task = node.task ?? node.native.flatMap { model.byID[$0.parentTaskKey]?.task }
            return task?.project.id == project
        }.map(\.branch)
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: branches, collapsed: collapsed)
        var depths = [String: Int]()
        return layout.placements.compactMap { item in
            guard let node = model.byID[item.id], !node.isRoot else { return nil }
            let depth = item.parentID.flatMap { depths[$0] }.map { $0 + 1 } ?? 0
            depths[item.id] = depth
            return Self(node: node, depth: depth, expandable: item.visibleChildren + item.collapsedDescendants > 0)
        }
    }
}

struct ChatSidebar: View {
    let snapshot: PortfolioSnapshot?
    let selection: String?
    @Binding var project: String?
    let select: (WorkerChatTarget?) -> Void
    let showTask: (String) -> Void
    let showAgents: (String?) -> Void
    let refresh: () async -> Void
    let newTask: () -> Void
    @State private var collapsed = Set<String>()
    @State private var choosingProject = false

    var body: some View {
        let rows = snapshot.map { ChatSidebarRow.rows(snapshot: $0, project: project, collapsed: collapsed) } ?? []
        VStack(spacing: 0) {
            HStack {
                Text("Agents")
                    .font(.system(size: 12, weight: .medium))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("chat-agents-heading")
                Spacer()
                Button { showAgents(nil) } label: {
                    AstraIcon("network", size: 15).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .accessibilityLabel("See hierarchy").help("See hierarchy")
                .accessibilityIdentifier("chat-hierarchy")
                .disabled(snapshot == nil)
            }
            .foregroundStyle(AstraStyle.muted)
            .padding(.horizontal, 12)
            .padding(.top, 13)
            .padding(.bottom, 9)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    Button { select(nil) } label: {
                        HStack(spacing: 10) {
                            AstraAvatar(role: "Orchestrator", id: GraphModel.rootID)
                            Text("Orchestrator")
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 46).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("chat-orchestrator")
                    .accessibilityAddTraits(selection == nil ? .isSelected : [])
                    .astraSelection(selection == nil)
                    if rows.isEmpty {
                        Text("No agents are running")
                            .font(.callout).foregroundStyle(AstraStyle.muted).padding(10)
                    }
                    ForEach(rows) { row in agentRow(row) }
                }
                .font(.system(size: 14, weight: .regular))
                .padding(.horizontal, 12)
            }
            Divider().padding(.horizontal, 12).opacity(0.6)
            VStack(spacing: 4) {
                Button(action: newTask) {
                    HStack(spacing: 10) {
                        AstraIcon("plus")
                        Text("New task")
                        Spacer()
                        AstraIcon("chevron-right", size: 12)
                    }.padding(9).contentShape(Rectangle())
                }
                .disabled(snapshot == nil)
                .accessibilityIdentifier("chat-new-task")
                .astraSelection(false)
                Button { choosingProject = true } label: {
                    HStack(spacing: 10) {
                        AstraIcon("folder")
                        Text(snapshot?.projects.first { $0.id == project }?.label(in: snapshot?.projects ?? []) ?? "All projects")
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        AstraIcon("chevrons-up-down", size: 13)
                    }.padding(9).contentShape(Rectangle())
                }
                .astraSelection(false)
                .accessibilityIdentifier("chat-project-picker")
                .disabled(snapshot == nil)
                .popover(isPresented: $choosingProject) {
                    ProjectChooser(projects: snapshot?.projects ?? [], selection: $project, readOnly: false, refresh: refresh)
                }
            }
            .font(.system(size: 13))
            .padding(12)
        }
        .buttonStyle(.plain)
    }

    private func agentRow(_ row: ChatSidebarRow) -> some View {
        let node = row.node
        let task = node.task
        let canRead = task?.chatRoute != nil || task?.provider?.lowercased().contains("codex") == true
        let hasQuestion = node.attention.contains { $0.kind == .question }
        return HStack(spacing: 0) {
            Button {
                if let task {
                    if canRead {
                        select(WorkerChatTarget(task: task, statePath: snapshot?.statePath))
                    } else {
                        showTask(node.id)
                    }
                } else {
                    showAgents(node.id)
                }
            } label: {
                HStack(spacing: 10) {
                    AstraAvatar(role: node.role, id: node.id)
                    Text(verbatim: node.title).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 10)
                .frame(height: 45).contentShape(Rectangle())
            }
            .accessibilityIdentifier((canRead ? "worker-chat-" : "chat-inspect-") + node.id)
            .accessibilityValue(node.statusLabel)
            .accessibilityAddTraits(selection == node.id ? .isSelected : [])
            .help("\(node.title) · \(node.statusLabel)")
            if hasQuestion {
                Button { showTask(node.id) } label: {
                    AstraIcon("circle-question-mark", size: 15).frame(width: 24, height: 30).contentShape(Rectangle())
                }
                .accessibilityLabel("Review question for \(node.title)")
            }
            if row.expandable {
                let closed = collapsed.contains(node.id)
                Button {
                    _ = GraphLayout.setCollapsed(!closed, branch: node.id, in: &collapsed)
                } label: {
                    AstraIcon(closed ? "chevron-right" : "chevron-down", size: 14)
                        .frame(width: 24, height: 30).contentShape(Rectangle())
                }
                .accessibilityLabel(closed ? "Expand \(node.title)" : "Collapse \(node.title)")
                .accessibilityIdentifier("chat-branch-" + node.id)
            }
        }
        .padding(.trailing, 5)
        .astraSelection(selection == node.id)
        .contextMenu {
            if task != nil { Button("Open task details") { showTask(node.id) } }
            Button("Show in hierarchy") { showAgents(node.id) }
        }
        .overlay(alignment: .leading) {
            if row.depth > 0 {
                Path { path in
                    path.move(to: CGPoint(x: -10, y: -2))
                    path.addLine(to: CGPoint(x: -10, y: 15))
                    path.addQuadCurve(to: CGPoint(x: -3, y: 22), control: CGPoint(x: -10, y: 22))
                    path.addLine(to: CGPoint(x: 4, y: 22))
                }
                .stroke(AstraStyle.line, lineWidth: 1)
                .allowsHitTesting(false)
            }
        }
        .padding(.leading, CGFloat(min(row.depth, 3)) * 24)
    }
}

extension View {
    func astraSelection(_ selected: Bool) -> some View { modifier(SidebarHighlight(selected: selected)) }
}

private struct SidebarHighlight: ViewModifier {
    let selected: Bool
    @State private var hovered = false
    func body(content: Content) -> some View {
        content
            .background(selected ? AstraStyle.selection : hovered ? AstraStyle.hover : .clear,
                        in: RoundedRectangle(cornerRadius: 10))
            .onHover { hovered = $0 }
    }
}

struct SidebarBrand: View {
    let scope: String

    var body: some View {
        let mark = AppBrand.workspaceMark
        let markHeight: CGFloat = 22
        return HStack(spacing: 8) {
            Image(nsImage: mark)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(.primary)
                .frame(width: markHeight * mark.size.width / mark.size.height, height: markHeight)
                .accessibilityLabel("Multplx Orbit")
                .accessibilityIdentifier("\(scope)-brand-mark")
            Text("Multplx")
                .font(.title3.weight(.semibold))
                .accessibilityIdentifier("\(scope)-brand-title")
        }
    }
}
