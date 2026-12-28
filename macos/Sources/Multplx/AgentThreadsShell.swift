import SwiftUI

struct AgentThreadControls {
    let avatar: Int
    let openThreads: (() -> Void)?
    let openRail: (() -> Void)?
    let interceptsEscape: Bool
    let toggleSideChat: (() -> Void)?
    let askInSideChat: ((String) -> Void)?
    let sideChatOpen: Bool
}

/// Side Chat temporarily replaces the right panel, leaving both visibility
/// preferences intact. A different selection can never inherit the open pane.
struct AgentThreadPanels {
    enum Drawer { case threads, rail }
    var showThreads = true
    var showRail = true
    var drawer: Drawer?
    var sideChat: UUID?

    func layout(width: CGFloat, parent: UUID?, preferredWidth: CGFloat = 0) -> AgentThreadLayout {
        AgentThreadLayout(width: width, showThreads: showThreads, showRail: showRail,
                          sideChat: sideChat != nil && sideChat == parent, preferredWidth: preferredWidth, drawer: drawer)
    }

    mutating func open(_ panel: Drawer, width: CGFloat, parent: UUID?) {
        if panel == .threads { showThreads = true } else { showRail = true }
        let fit = layout(width: width, parent: parent)
        let docked = panel == .threads ? fit.threads : fit.rail
        drawer = docked ? nil : panel
    }

    mutating func closeSideChat(for parent: UUID) -> Bool {
        guard sideChat == parent else { return false }
        sideChat = nil
        return true
    }

    mutating func closeTasks() {
        if drawer == .rail { drawer = nil }
        else { showRail = false }
    }
}

/// Mount the conversation once per selection. Resizing, toggling a sidebar
/// and inspecting a pull request must leave the current editor in place.
struct AgentThreadsShell<Conversation: View>: View {
    let workspace: Workspace
    let scope: AgentWorkspaceScope
    let selection: GraphAgentSelection
    @ViewBuilder let conversation: (AgentThreadControls) -> Conversation

    @AppStorage(MacPreference.agentTaskRailWidth.rawValue) private var taskWidth = 0
    @AppStorage(MacPreference.agentSideChatWidth.rawValue) private var sideWidth = 0
    @State private var panels = AgentThreadPanels()
    @State private var sideFocus = WorkspaceOverlayFocus()
    @State private var railInspector: WidgetInspector?
    @State private var navigation = AgentThreadNavigation()
    @State private var failed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var parent: UUID? {
        selection.workspaceTab == .transcript && !scope.changed ? selection.id : nil
    }

    var body: some View {
        GeometryReader { area in
            let width = max(0, area.size.width)
            let side = panels.sideChat == selection.id && parent != nil
            let layout = panels.layout(width: width, parent: parent, preferredWidth: CGFloat(side ? sideWidth : taskWidth))
            AgentThreadSplit(layout: layout, dismiss: side ? closeSideChat : closeTasks,
                             preferredWidth: side ? $sideWidth : $taskWidth) {
                HStack(spacing: 0) {
                    if layout.threads {
                        threads(width: layout.threadsWidth, covered: layout.railDrawer)
                        Divider()
                    }
                    conversation(controls(width: width, layout: layout))
                        .agentPanelCovered(layout.coversConversation, identifier: "agent-conversation")
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                }
            } panel: {
                rail(layout: layout, width: width)
            }
            .environment(\.sideChatPresented, layout.sideChat)
            .disabled(layout.threadsDrawer)
            .allowsHitTesting(!layout.threadsDrawer)
            .accessibilityHidden(layout.threadsDrawer)
            .overlay(alignment: .leading) {
                if layout.threadsDrawer {
                    AstraModalBackdrop { panels.drawer = nil }
                    threads(width: layout.threadsWidth)
                }
            }
            .onChange(of: layout) {
                if !layout.coversConversation { panels.drawer = nil }
            }
            .onChange(of: parent) {
                panels.sideChat = nil
                sideFocus.clear()
            }
            .onChange(of: workspace.threadSearchRequest) {
                guard railInspector == nil, workspace.sheet?.agent === selection else { return }
                panels.open(.threads, width: width, parent: parent)
                navigation.searching = true
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: panels.drawer)
        }
        .astraPanel()
        .agentThreadInspector($railInspector, workspace: workspace)
        .astraAlert("Couldn’t switch conversations", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check that your draft is saved and the selected assignment is still current.")
        }
    }

    private func controls(width: CGFloat, layout: AgentThreadLayout) -> AgentThreadControls {
        let canOpen = parent != nil && workspace.canOpenSideChat(for: scope)
        return AgentThreadControls(
            avatar: scope.changed ? -1 : scope.model.orbitIndex(for: scope.node.id),
            openThreads: layout.threads ? nil : { panels.open(.threads, width: width, parent: parent) },
            openRail: layout.rail || layout.sideChat ? nil : { panels.open(.rail, width: width, parent: parent) },
            interceptsEscape: layout.interceptsEscape || railInspector != nil,
            toggleSideChat: layout.sideChat ? closeSideChat : (canOpen ? { openSideChat(nil) } : nil),
            askInSideChat: canOpen && !layout.coversConversation && railInspector == nil ? { openSideChat($0) } : nil,
            sideChatOpen: layout.sideChat
        )
    }

    private func openSideChat(_ text: String?) {
        guard let parent, workspace.sheet?.agent === selection, railInspector == nil,
              panels.drawer == nil, workspace.openSideChat(for: scope, selection: text) else { return }
        if panels.sideChat == nil {
            sideFocus.anchor = workspace.overlayFocus.anchor
            sideFocus.remember()
        }
        panels.sideChat = parent
    }

    private func closeSideChat() {
        if panels.closeSideChat(for: selection.id) { sideFocus.restore() }
    }

    private func closeTasks() {
        panels.closeTasks()
    }

    private func select(_ target: NativeTarget) {
        guard workspace.openThread(target, from: selection, in: scope.snapshot) else {
            failed = true
            return
        }
        reveal(target)
    }

    private func reveal(_ target: NativeTarget) {
        // Creation opens a new selection after a host refresh. Its row
        // cannot be in the snapshot that initiated the command.
        let key = PortfolioTask.key(for: target)
        let selected = workspace.sheet?.agent?.node
        let task = scope.model.byID[key] ?? (selected?.id == key ? selected : nil)
        navigation.reveal(group: task.map { AgentThreadStatus(node: $0, state: workspace.host.snapshot) })
        panels.drawer = nil
    }

    private func threads(width: CGFloat, covered: Bool = false) -> some View {
        AgentThreadsSidebar(workspace: workspace, scope: scope, source: selection, navigation: $navigation,
                            select: select, onCreate: reveal, covered: covered) {
            if panels.drawer == .threads { panels.drawer = nil } else { panels.showThreads = false }
        }
        .frame(width: width)
    }

    private func rail(layout: AgentThreadLayout, width: CGFloat) -> some View {
        let side = layout.sideChat
        return ZStack(alignment: .trailing) {
            // Keep existing filters and scroll positions. Disable the covered
            // widget so its live GitHub reader pauses while Side Chat is open.
            let tasks = panels.layout(width: width, parent: nil, preferredWidth: CGFloat(taskWidth))
            if !side || panels.showRail {
                AgentThreadRail(workspace: workspace, scope: scope, inspector: $railInspector,
                                select: select, covered: side || layout.threadsDrawer, close: closeTasks)
                    .frame(width: side ? tasks.railWidth : nil)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
                    .opacity(side ? 0 : 1)
            }
            if side {
                SideChatPane(workspace: workspace, scope: scope, docked: layout.rail,
                             covered: layout.threadsDrawer, close: closeSideChat)
            }
        }
    }
}
