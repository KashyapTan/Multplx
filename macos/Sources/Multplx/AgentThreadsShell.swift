import SwiftUI

/// The proposal is already in logical points, including workspace zoom.
struct AgentThreadLayout: Equatable {
    let threadsWidth, railWidth: CGFloat
    let threads, rail: Bool

    init(width: CGFloat, showThreads: Bool, showRail: Bool) {
        threadsWidth = min(width, min(336, max(263, (width * 0.203).rounded())))
        railWidth = min(width, min(340, max(270, (width * 0.211).rounded())))
        threads = showThreads && width - threadsWidth >= 540
        rail = showRail && width - (threads ? threadsWidth + 1 : 0) - railWidth >= 540
    }
}

struct AgentThreadControls {
    let avatar: Int
    let openThreads: (() -> Void)?
    let openRail: (() -> Void)?
    let interceptsEscape: Bool
}

/// Mount the conversation once per selection. Resizing, toggling a sidebar
/// and inspecting a pull request must leave the current editor in place.
struct AgentThreadsShell<Conversation: View>: View {
    let workspace: Workspace
    let scope: AgentWorkspaceScope
    let selection: GraphAgentSelection
    @ViewBuilder let conversation: (AgentThreadControls) -> Conversation

    private enum Drawer { case threads, rail }
    @State private var showThreads = true
    @State private var showRail = true
    @State private var drawer: Drawer?
    @State private var railInspector: WidgetInspector?
    @State private var navigation = AgentThreadNavigation()
    @State private var failed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { area in
            let width = max(0, area.size.width)
            let layout = AgentThreadLayout(width: width, showThreads: showThreads, showRail: showRail)
            let overlay = layout.threads && drawer == .threads || layout.rail && drawer == .rail ? nil : drawer
            HStack(spacing: 0) {
                if layout.threads {
                    threads(width: layout.threadsWidth)
                    Divider()
                }
                conversation(AgentThreadControls(
                    avatar: scope.changed ? -1 : scope.model.orbitIndex(for: scope.node.id),
                    openThreads: layout.threads ? nil : { open(.threads, width: width) },
                    openRail: layout.rail ? nil : { open(.rail, width: width) },
                    interceptsEscape: overlay != nil || railInspector != nil
                ))
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                if layout.rail {
                    Divider()
                    rail(width: layout.railWidth)
                }
            }
            .disabled(overlay != nil)
            .allowsHitTesting(overlay == nil)
            .accessibilityHidden(overlay != nil)
            .overlay {
                if let overlay {
                    AstraModalBackdrop { drawer = nil }
                    HStack(spacing: 0) {
                        if overlay == .threads {
                            threads(width: layout.threadsWidth)
                            Spacer(minLength: 0)
                        } else {
                            Spacer(minLength: 0)
                            rail(width: layout.railWidth)
                        }
                    }
                    .transition(.opacity)
                }
            }
            .onChange(of: layout) {
                if overlay == nil { drawer = nil }
            }
            .onChange(of: workspace.threadSearchRequest) {
                guard railInspector == nil, workspace.sheet?.agent === selection else { return }
                open(.threads, width: width)
                navigation.searching = true
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: overlay)
        }
        .astraPanel()
        .agentThreadInspector($railInspector, workspace: workspace)
        .astraAlert("Couldn’t switch conversations", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check that your draft is saved and the selected assignment is still current.")
        }
    }

    private func open(_ panel: Drawer, width: CGFloat) {
        if panel == .threads { showThreads = true } else { showRail = true }
        let layout = AgentThreadLayout(width: width, showThreads: showThreads, showRail: showRail)
        let docked = panel == .threads ? layout.threads : layout.rail
        drawer = docked ? nil : panel
    }

    private func select(_ target: NativeTarget) {
        guard workspace.openThread(target, from: selection, in: scope.snapshot) else {
            failed = true
            return
        }
        let task = scope.model.byID[PortfolioTask.key(for: target)]
        navigation.reveal(group: task.map { AgentThreadStatus(node: $0, state: workspace.host.snapshot) })
        drawer = nil
    }

    private func threads(width: CGFloat) -> some View {
        AgentThreadsSidebar(workspace: workspace, scope: scope, navigation: $navigation, select: select) {
            if drawer == .threads { drawer = nil } else { showThreads = false }
        }
        .frame(width: width)
    }

    private func rail(width: CGFloat) -> some View {
        AgentThreadRail(workspace: workspace, scope: scope, inspector: $railInspector, select: select) {
            if drawer == .rail { drawer = nil } else { showRail = false }
        }
        .frame(width: width)
    }
}
