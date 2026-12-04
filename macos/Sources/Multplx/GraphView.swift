import OSLog
import SwiftUI

struct AgentGraphView: View {
    private static let branchLog = Logger(subsystem: "com.kashyaptan.multplx", category: "Sample graph")

    let snapshot: PortfolioSnapshot
    var focusedTask: String? = nil
    var isReadOnly = false
    var isStale = false
    let onMessage: (String) async throws -> Void
    let onAnswer: (PortfolioAttention, String) async throws -> Void
    var onOpenTask: ((String) -> Void)? = nil

    @State private var selectedID: String?
    @State private var focusRequest: GraphFocusRequest?
    @State private var revealedHistory: Set<String> = []
    @State private var collapsed: Set<String> = []
    @State private var showHistory = false
    @State private var composing: GraphComposeMode?
    @State private var messageContext: PortfolioTask?
    @State private var submitted: Set<GraphQuestionIdentity> = []

    var body: some View {
        let model = GraphModel(snapshot)
        let branches = model.nodes.map(\.branch)
        let layout = GraphLayout(
            rootID: GraphModel.rootID, branches: branches, showHistory: showHistory,
            revealedHistory: revealedHistory, collapsed: collapsed
        )
        VStack(spacing: 0) {
            heading(model)
            Divider()
            HStack(spacing: 0) {
                GraphViewport(
                    layout: layout, nodes: model.byID, selectedID: selectedID, focus: focusRequest,
                    footnote: footnote(shown: layout.placements.count, total: model.nodes.count),
                    revealedHistory: showHistory ? [] : revealedHistory,
                    onSelect: { selectedID = $0 },
                    onSetBranchCollapsed: { id, desired in
                        let changed = GraphLayout.setCollapsed(desired, branch: id, in: &collapsed)
                        if isReadOnly {
                            Self.branchLog.notice("Branch action requested collapsed=\(desired, privacy: .public), changed=\(changed, privacy: .public)")
                        }
                        return changed
                    },
                    onRevealHistory: { toggle($0, in: &revealedHistory) }
                )
                .id(snapshot.home)

                if let selectedID, let node = model.byID[selectedID] {
                    Divider()
                    GraphInspector(
                        node: node, isReadOnly: isReadOnly, submitted: submitted,
                        onClose: { self.selectedID = nil },
                        onFocus: { revealAndFocus(selectedID, branches: branches) },
                        onCompose: { mode in
                            messageContext = node.task
                            composing = mode
                        },
                        onAnswer: submit,
                        onOpenTask: onOpenTask
                    )
                    .frame(width: 308)
                    .id(selectedID)
                }
            }
        }
        .sheet(item: $composing, onDismiss: { messageContext = nil }) { mode in
            GraphComposeSheet(mode: mode, context: messageContext, onSend: onMessage)
        }
        .onAppear { revealAndFocus(focusedTask, branches: branches) }
        .onChange(of: focusedTask) { _, key in revealAndFocus(key, branches: branches) }
        .onChange(of: snapshot.home) { _, _ in
            selectedID = nil
            focusRequest = nil
            revealedHistory.removeAll()
            collapsed.removeAll()
            submitted.removeAll()
            showHistory = false
            composing = nil
            revealAndFocus(focusedTask, branches: branches)
        }
        .onChange(of: branches) { _, _ in
            if let selectedID, model.byID[selectedID] == nil { self.selectedID = nil }
        }
        .onChange(of: showHistory) { _, showing in
            if !showing { revealedHistory.removeAll() }
        }
    }

    private func heading(_ model: GraphModel) -> some View {
        let live = model.nodes.filter { !$0.isRoot && !$0.isHistorical }
        let questions = snapshot.attention.filter { $0.kind == .question }.count
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Agent hierarchy")
                    .font(.system(size: 24, weight: .semibold))
                    .tracking(-0.6)
                Text(overview(active: live.count, questions: questions))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Picker("Displayed agents", selection: $showHistory) {
                Text("Active").tag(false)
                Text("All").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Include completed and archived work")

            Divider().frame(height: 24).padding(.horizontal, 2)

            Button { composing = .message } label: {
                Label("Message", systemImage: "bubble.left")
            }
            .help("Message the orchestrator")
            .disabled(isReadOnly)

            Button { composing = .task } label: {
                Label("New task", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .help("Describe a new task for the orchestrator")
            .disabled(isReadOnly)
        }
        .controlSize(.regular)
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(.background)
    }

    private func overview(active: Int, questions: Int) -> String {
        let agents = switch active {
        case 0: "No active agents"
        case 1: "1 active agent"
        default: "\(active) active agents"
        }
        if questions == 0 { return agents }
        let waiting = questions == 1 ? "1 question awaiting you" : "\(questions) questions awaiting you"
        return "\(agents) · \(waiting)"
    }

    private func footnote(shown: Int, total: Int) -> String? {
        let folded = total - shown
        if isStale { return "Snapshot stale" }
        if snapshot.freshness.partial { return "Partial snapshot" }
        if ["stale", "unavailable", "unknown"].contains(snapshot.freshness.status) {
            return "Snapshot \(snapshot.freshness.status)"
        }
        if folded > 0 { return "\(shown) shown · \(folded) folded" }
        return nil
    }

    private func toggle(_ key: String, in keys: inout Set<String>) {
        if !keys.insert(key).inserted { keys.remove(key) }
    }

    private func revealAndFocus(_ key: String?, branches: [GraphLayout.Branch]) {
        guard let key else { return }
        let full = GraphLayout(rootID: GraphModel.rootID, branches: branches, showHistory: true)
        let byID = Dictionary(branches.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard full[key] != nil else { return }
        var current = key
        while let parent = full[current]?.parentID {
            collapsed.remove(parent)
            if byID[current]?.isHistorical == true { revealedHistory.insert(parent) }
            current = parent
        }
        selectedID = key
        focus(on: key)
    }

    private func focus(on key: String) {
        focusRequest = GraphFocusRequest(nodeID: key, sequence: (focusRequest?.sequence ?? 0) + 1)
    }

    private func submit(_ item: PortfolioAttention, _ answer: String) async throws {
        try await onAnswer(item, answer)
        submitted.insert(GraphQuestionIdentity(item))
    }
}

struct GraphNodeCard: View {
    let node: GraphNode
    let placement: GraphLayout.Placement
    let selected: Bool
    let compact: Bool
    let showingHistory: Bool
    let onSelect: () -> Void
    let onToggleBranch: () -> Void
    let onRevealHistory: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered = false

    private var foreground: Color {
        if node.isRoot { colorScheme == .dark ? Color(white: 0.12) : Color(white: 0.98) }
        else { .primary }
    }

    private var background: Color {
        if node.isRoot { colorScheme == .dark ? Color(white: 0.90) : Color(white: 0.125) }
        else { colorScheme == .dark ? Color(white: 0.145) : .white }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11)
        ZStack(alignment: .topTrailing) {
            Button(action: onSelect) {
                if compact {
                    RoundedRectangle(cornerRadius: 11)
                        .fill(foreground.opacity(node.isRoot || node.status == .attention ? 0.2 : 0.06))
                        .overlay(alignment: .leading) {
                            Image(systemName: node.symbol).font(.system(size: 29, weight: .semibold)).padding(.leading, 19)
                        }
                        .overlay(alignment: .trailing) {
                            if node.status == .attention { Image(systemName: node.status.symbol).font(.system(size: 28)).padding(.trailing, 19) }
                        }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .center, spacing: 10) {
                            Image(systemName: node.symbol)
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 32, height: 32)
                                .background(foreground.opacity(0.075), in: RoundedRectangle(cornerRadius: 7))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(node.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Text(node.subtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(foreground.opacity(0.64))
                                    .lineLimit(1)
                            }
                        }

                        Label(node.statusLabel, systemImage: node.status.symbol)
                            .font(.system(size: 10.5, weight: node.status == .attention ? .semibold : .medium))
                            .foregroundStyle(foreground.opacity(node.status == .attention ? 0.93 : 0.68))
                            .lineLimit(1)
                            .padding(.trailing, placement.hiddenHistory > 0 || showingHistory ? 77 : 0)
                    }
                    .padding(.horizontal, 11)
                    .padding(.trailing, hasBranchControl ? 19 : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(shape)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(node.title), \(node.subtitle), \(node.statusLabel)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(node.title)

            if !compact && (placement.hiddenHistory > 0 || showingHistory) && placement.collapsedDescendants == 0 {
                Button(action: onRevealHistory) {
                    Text(showingHistory ? "Hide history" : "+\(placement.hiddenHistory) history")
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(foreground.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .help(showingHistory ? "Hide completed work in this branch" : "Show completed work in this branch")
                .frame(maxHeight: .infinity, alignment: .bottom)
                .padding([.trailing, .bottom], 10)
            }
        }
        .foregroundStyle(foreground)
        .frame(width: placement.frame.width, height: placement.frame.height)
        .background(background, in: shape)
        .overlay(alignment: .topTrailing) {
            if !compact && hasBranchControl {
                let isCollapsed = placement.collapsedDescendants > 0
                Button(action: onToggleBranch) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .background(foreground.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(foreground)
                .help(branchHelp)
                .accessibilityLabel("\(branchHelp) for \(node.title)")
                .accessibilityIdentifier("agent-branch-\(node.id)")
                .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
                .id(isCollapsed)
            }
        }
        .overlay {
            shape.strokeBorder(Color.primary.opacity(selected ? 0.78 : hovered ? 0.36 : 0.17), lineWidth: selected ? 2 : 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(node.isRoot ? 0.13 : 0.055), radius: 8, y: 3)
        .onHover { hovered = $0 }
    }

    private var hasBranchControl: Bool { placement.visibleChildren > 0 || placement.collapsedDescendants > 0 }

    private var branchHelp: String {
        if placement.collapsedDescendants > 0 { "Expand branch (\(placement.collapsedDescendants) hidden)" }
        else { "Collapse branch" }
    }
}
