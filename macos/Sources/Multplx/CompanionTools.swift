import PersonalShell
import SwiftUI

@MainActor @Observable
final class CompanionToolsState {
    enum Tool: String, CaseIterable {
        case browser = "Browser"
        case terminal = "Terminal"
        case github = "GitHub"
    }

    static let idealWidth: CGFloat = 480
    var visible = false
    var selection = Tool.browser
    let shells = PersonalShellTabs()

    func confirmClosingShells() -> Bool { shells.confirmClosingShells() }
}

extension Workspace {
    func showGitHubPanel() {
        companionTools.selection = .github
        companionTools.visible = true
    }
}

@MainActor
struct CompanionTools: View {
    let workspace: Workspace

    var body: some View {
        let tools = workspace.companionTools
        WorkspaceToolbarButton(symbol: "panels-top-left", label: "Tools",
                               help: "Browser, personal terminal and GitHub") {
            tools.visible.toggle()
        }
        .accessibilityIdentifier("tools-button")
        .accessibilityValue(tools.visible ? "Shown" : "Hidden")
    }
}

extension View {
    @MainActor
    func companionPanel(workspace: Workspace, minimum: CGSize, compact: Bool) -> some View {
        @Bindable var tools = workspace.companionTools
        // The window minimum includes both panes. Reserving it for the workspace alone
        // makes AppKit grow the window beyond compact displays when Tools opens.
        let inspectorMinimum: CGFloat = 340
        // Match TaskBrowser's minimum detail width when the sidebar is collapsed.
        let compactDetail = min(390 * workspace.zoom.scale, max(0, minimum.width - inspectorMinimum))
        let detail = compact ? compactDetail : minimum.width
        let available = compact ? minimum.width - detail : CompanionToolsState.idealWidth
        let ideal = max(inspectorMinimum, min(CompanionToolsState.idealWidth, available))
        return frame(minWidth: detail, maxWidth: .infinity)
            .inspector(isPresented: $tools.visible) {
                if tools.visible {
                    CompanionInspector(workspace: workspace, tools: tools)
                        // The first host snapshot resolves home asynchronously. It
                        // must not discard a private tab opened during startup.
                        .id(ObjectIdentifier(workspace))
                        .inspectorColumnWidth(min: inspectorMinimum, ideal: ideal, max: 960)
                }
            }
            .frame(minWidth: minimum.width, minHeight: minimum.height)
    }
}

@MainActor
private struct CompanionInspector: View {
    let workspace: Workspace
    @Bindable var tools: CompanionToolsState
    @State private var visited: Set<CompanionToolsState.Tool> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Tools", selection: $tools.selection) {
                    ForEach(CompanionToolsState.Tool.allCases, id: \.self) { tool in
                        Text(tool.rawValue).tag(tool)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("companion-tabs")
                Button("Hide tools", systemImage: "sidebar.right") { tools.visible = false }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Hide tools. Personal terminals keep running.")
            }
            .padding(12)
            Divider()
            ZStack {
                if tools.selection == .browser || visited.contains(.browser) {
                    CompanionBrowserView().activeTool(tools.selection == .browser)
                }
                if tools.selection == .github || visited.contains(.github) {
                    CompanionGitHubView(workspace: workspace).activeTool(tools.selection == .github)
                }
                // Shell views can detach entirely. Their PTYs and buffers belong to the workspace.
                if tools.selection == .terminal {
                    PersonalShellView(directory: FileManager.default.homeDirectoryForCurrentUser,
                                      tabs: tools.shells)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: tools.selection, initial: true) { _, selection in
            visited.insert(selection)
        }
    }
}

private extension View {
    func activeTool(_ active: Bool) -> some View {
        opacity(active ? 1 : 0)
            .disabled(!active)
            .accessibilityHidden(!active)
            .allowsHitTesting(active)
    }
}
