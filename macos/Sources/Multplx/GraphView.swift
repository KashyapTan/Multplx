import AppKit
import OSLog
import SwiftUI

let sampleGraphLog = Logger(subsystem: "com.kashyaptan.multplx", category: "Sample graph")

struct AgentGraphView: View {
    let snapshot: PortfolioSnapshot
    var focusedTask: String? = nil
    var scale: CGFloat = 1
    var isReadOnly = false
    var isStale = false
    let onMessage: (String, ChatRecipient, [ChatAttachment]) async throws -> Void
    let onAnswer: (PortfolioAttention, String) async throws -> Void
    var onOpenTask: ((String) -> Void)? = nil

    @Environment(NativeHostStore.self) private var host: NativeHostStore?
    @State var spatial = false
    @State private var selectedID: String?
    @State private var opened: GraphAgentSelection?
    @State private var drafts: [String: GraphAgentSelection] = [:]
    @State private var overlayFocus = WorkspaceOverlayFocus()
    @State private var focusRequest: GraphFocusRequest?
    @State private var revealedHistory: Set<String> = []
    @State private var collapsed: Set<String> = []
    @State private var showHistory = false
    @State private var submissions = GraphAnswerSubmissions()

    var body: some View {
        let model = GraphModel(snapshot, visibility: host?.graphVisibility.pending ?? [:])
        let branches = model.displayedNodes.map(\.branch)
        let layout = GraphLayout(
            rootID: GraphModel.rootID, branches: branches, showHistory: showHistory,
            revealedHistory: revealedHistory, collapsed: collapsed
        )
        VStack(spacing: 0) {
            heading(model)
            Divider()
            GraphViewport(
                spatial: $spatial, layout: layout, nodes: model.byID, selectedID: selectedID, focus: focusRequest,
                footnote: footnote(shown: layout.placements.count, total: branches.count),
                revealedHistory: showHistory ? [] : revealedHistory,
                onSelect: { show($0, in: model) },
                onSetBranchCollapsed: { id, desired in
                    let changed = GraphLayout.setCollapsed(desired, branch: id, in: &collapsed)
                    if isReadOnly {
                        sampleGraphLog.notice("Branch action requested collapsed=\(desired, privacy: .public), changed=\(changed, privacy: .public)")
                    }
                    return changed
                },
                onRevealHistory: { toggle($0, in: &revealedHistory) },
                onNavigate: { selectedID = $0 }
            )
            .id(snapshot.home)
        }
        .disabled(opened != nil)
        .allowsHitTesting(opened == nil)
        .accessibilityElement(children: opened == nil ? .contain : .ignore)
        .accessibilityHidden(opened != nil)
        .background(AstraPresentationFocus(onMount: { overlayFocus.anchor = $0 }).allowsHitTesting(false))
        .onChange(of: opened == nil) { if opened == nil { overlayFocus.restore() } }
        .overlay {
            if let selection = opened {
                AgentModal(selection: selection, current: model.byID[selection.node.id], model: model,
                           snapshot: snapshot, readOnly: isReadOnly, stale: isStale,
                           submissions: submissions, send: onMessage, answer: onAnswer,
                           focus: { revealAndFocus(selection.node.id, branches: branches) },
                           openTask: onOpenTask, onClose: { if opened === selection { opened = nil } })
                    .font(.astra(.body))
                    .agentWindow(scale: scale)
                    .id(selection.id)
            }
        }
        .onAppear {
            revealAndFocus(focusedTask, branches: branches)
            show(focusedTask, in: model)
        }
        .onChange(of: focusedTask) { _, key in
            revealAndFocus(key, branches: branches)
            show(key, in: model)
        }
        .onChange(of: snapshot.home) { _, _ in
            selectedID = nil
            opened = nil
            drafts.removeAll()
            focusRequest = nil
            revealedHistory.removeAll()
            collapsed.removeAll()
            submissions = GraphAnswerSubmissions()
            spatial = false
            showHistory = false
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
        let live = model.displayedNodes.filter { !$0.isRoot && !$0.isHistorical }
        let questions = snapshot.attention.filter { $0.kind == .question }.count
        let messageNode = model.byID[selectedID ?? GraphModel.rootID]
        return HStack(alignment: .center, spacing: 12) {
            Image(nsImage: AppBrand.workspaceMark)
                .renderingMode(.template).resizable().scaledToFit().frame(width: 28, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Agent hierarchy")
                    .font(.astra(size: 17, weight: .semibold))
                    .tracking(-0.6)
                Text(overview(active: live.count, questions: questions))
                    .font(.astra(size: 12))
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

            Button {
                show(messageNode?.id, in: model)
            } label: {
                AstraLabel("Message", icon: "message-square")
            }
            .buttonStyle(AstraButtonStyle())
            .accessibilityIdentifier("graph-message")
            .help(messageNode.map { "Message \($0.title)" } ?? "Message")
            .disabled(isReadOnly || messageNode?.chatRecipient == nil)
        }
        .controlSize(.regular)
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(AstraStyle.base)
    }

    private func show(_ id: String?, in model: GraphModel) {
        selectedID = id
        guard let id, let node = model.byID[id] else { opened = nil; return }
        drafts = drafts.filter { $0.value.hasDraft }
        let selection = drafts[id] ?? GraphAgentSelection(node: node)
        drafts[id] = selection
        if opened == nil { overlayFocus.remember() }
        opened = selection
    }

    private func overview(active: Int, questions: Int) -> String {
        let agents = switch active {
        case 0: "No active agents"
        case 1: "1 active agent"
        default: "\(active) active agents"
        }
        if questions == 0 { return agents }
        let waiting = questions == 1 ? "1 open question" : "\(questions) open questions"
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
        if byID[key]?.isIndividual == true, byID[key]?.isHistorical == true {
            revealedHistory.insert(key)
        }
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

    private var foreground: Color { AstraStyle.text }
    private var background: Color {
        colorScheme == .dark ? Color(white: node.isRoot ? 0.19 : 0.145) : .white
    }

    var body: some View {
        let card = GraphCardContent(node, placement: placement)
        let shape = RoundedRectangle(cornerRadius: 13)
        ZStack(alignment: .topTrailing) {
            Button(action: onSelect) {
                if compact {
                    HStack(spacing: 12) {
                        AstraIcon(card.icon, size: 30)
                        Text(card.title).font(.astra(size: 20, weight: .semibold)).lineLimit(1)
                        if node.status == .attention { AstraIcon(card.statusIcon, size: 21) }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(shape)
                } else {
                    VStack(alignment: .leading, spacing: 11) {
                        HStack(spacing: 10) {
                            AstraIcon(card.icon, size: 19)
                                .foregroundStyle(node.isRoot ? AstraStyle.base : foreground)
                                .frame(width: 34, height: 34)
                                .background(node.isRoot ? foreground : AstraStyle.hover, in: RoundedRectangle(cornerRadius: 9))
                                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(AstraStyle.line))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(card.title).font(.astra(size: 14.5, weight: .semibold)).lineLimit(1)
                                Text(card.subtitle).font(.astra(size: 12)).foregroundStyle(AstraStyle.muted).lineLimit(1)
                            }
                        }
                        .padding(.trailing, hasBranchControl ? 22 : 0)
                        Divider()
                        HStack(spacing: 6) {
                            AstraIcon(card.statusIcon, size: 13)
                            Text(card.status).lineLimit(1).layoutPriority(1)
                            Spacer(minLength: 2)
                            if !showingHistory && placement.hiddenHistory == 0 {
                                ViewThatFits(in: .horizontal) {
                                    Text(card.detail).fixedSize()
                                    Color.clear.frame(width: 0, height: 0)
                                }
                            }
                        }
                        .font(.astra(size: 12))
                        .foregroundStyle(node.status == .attention ? foreground : AstraStyle.muted)
                        .padding(.trailing, placement.hiddenHistory > 0 || showingHistory ? 77 : 0)
                    }
                    .padding(.horizontal, 15)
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
                        .font(.astra(size: 9.5, weight: .medium))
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
                GraphDisclosureButton(
                    isCollapsed: placement.collapsedDescendants > 0,
                    label: "\(branchHelp) for \(node.title)", identifier: "agent-branch-\(node.id)",
                    tint: foreground, action: onToggleBranch
                )
                .frame(width: 38, height: 38)
                .background {
                    RoundedRectangle(cornerRadius: 5).fill(foreground.opacity(0.07))
                        .frame(width: 22, height: 22).allowsHitTesting(false)
                }
            }
        }
        .overlay {
            shape.strokeBorder(Color.primary.opacity(selected ? 0.78 : hovered ? 0.56 : node.isRoot ? 0.31 : 0.16), lineWidth: selected ? 2 : 1)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .top) {
            if placement.parentID != nil { port.offset(y: -3.5) }
        }
        .overlay(alignment: .bottom) {
            if placement.visibleChildren > 0 { port.offset(y: 3.5) }
        }
        .shadow(color: .black.opacity(node.isRoot ? 0.13 : 0.055), radius: 8, y: 3)
        .onHover { if hovered != $0 { hovered = $0 } }
    }

    private var port: some View {
        Circle().fill(AstraStyle.base).overlay(Circle().stroke(AstraStyle.muted, lineWidth: 1))
            .frame(width: 7, height: 7).allowsHitTesting(false)
    }

    private var hasBranchControl: Bool { placement.visibleChildren > 0 || placement.collapsedDescendants > 0 }

    private var branchHelp: String {
        if placement.collapsedDescendants > 0 { "Expand branch (\(placement.collapsedDescendants) hidden)" }
        else { "Collapse branch" }
    }
}

private struct GraphDisclosureButton: NSViewRepresentable {
    let isCollapsed: Bool
    let label: String
    let identifier: String
    let tint: Color
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSButton {
        let button = DisclosureButton(frame: .zero)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.setButtonType(.momentaryChange)
        button.target = context.coordinator
        button.action = #selector(Coordinator.activate(_:))
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        // An unrelated snapshot may rebuild the branch. Keep the native
        // disclosure's tracking and focus intact when only the closure changes.
        let coordinator = context.coordinator
        coordinator.action = action
        if button.isEnabled != isEnabled { button.isEnabled = isEnabled }
        if coordinator.collapsed != isCollapsed {
            coordinator.collapsed = isCollapsed
            button.image = AstraResources.icon(isCollapsed ? "chevron-right" : "chevron-down", size: 12)
            button.setAccessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
        }
        if coordinator.tint != tint {
            coordinator.tint = tint
            button.contentTintColor = NSColor(tint)
        }
        if button.toolTip != label {
            button.toolTip = label
            button.setAccessibilityLabel(label)
        }
        if coordinator.identifier != identifier {
            coordinator.identifier = identifier
            button.setAccessibilityIdentifier(identifier)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        var collapsed: Bool?
        var identifier: String?
        var tint: Color?
        var action: (() -> Void)?
        @objc func activate(_ sender: NSButton) { action?() }
    }

    private final class DisclosureButton: NSButton {
        override func mouseDown(with event: NSEvent) {
            if CommandLine.arguments.contains("--demo") {
                let point = convert(event.locationInWindow, from: nil)
                sampleGraphLog.notice("Native branch mouse down inside=\(self.bounds.contains(point), privacy: .public)")
            }
            super.mouseDown(with: event)
        }
    }
}
