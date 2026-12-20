import PersonalShell
import SwiftUI

/// The workspace retains user sessions while their presentation is dismissed.
/// Nothing in this state is restored from disk or supplied to a provider.
@MainActor @Observable
final class CompanionToolsState {
    enum Tool: String, CaseIterable {
        case browser = "Browser"
        case terminal = "Terminal"
        case github = "GitHub"

        var icon: String {
            switch self {
            case .browser: "browser"
            case .terminal: "square-terminal"
            case .github: "git-pull-request"
            }
        }

        var detail: String {
            switch self {
            case .browser: "Private tabs"
            case .terminal: "This Mac · Manual session"
            case .github: "Read-only"
            }
        }
    }

    var visible = false
    var selection = Tool.browser
    let shells: PersonalShellTabs
    let browser = CompanionBrowserTabs()

    init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        shells = PersonalShellTabs(homeDirectory: homeDirectory)
    }

    /// Called only by the explicit tool action. Building or restoring a sheet is inert.
    func open(_ tool: Tool) {
        if tool == .terminal { shells.openIfEmpty() }
        selection = tool
        visible = true
    }

    func confirmClosingShells() -> Bool { shells.confirmClosingShells() }
}

extension Workspace {
    func showGitHubPanel() { showTool(.github) }

    func openBrowserLink(_ url: URL) {
        guard !demo, companionTools.browser.open(url) else { return }
        showTool(.browser)
    }
}

@MainActor
struct CompanionToolSheet: View {
    let workspace: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let tools = workspace.companionTools
        let tool = tools.selection
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                AstraIcon(tool.icon, size: 18)
                Text(tool.rawValue).font(.headline).accessibilityAddTraits(.isHeader)
                Text(tool.detail).font(.callout).foregroundStyle(.secondary)
                Spacer()
                AstraIconButton("Hide \(tool.rawValue)", icon: "x") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("companion.hide")
                    .accessibilityHint(tool == .terminal ? "Keeps shell sessions running" : "")
                    .help(tool == .terminal ? "Hide Terminal and keep sessions running" : "Hide \(tool.rawValue)")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            Divider()
            Group {
                switch tool {
                case .terminal:
                    PersonalShellView(directory: tools.shells.homeDirectory, tabs: tools.shells, onLastClose: { dismiss() })
                        .shellIcons { AstraResources.icon($0, size: $1) }
                        .shellStartFolder { directory in
                            Text("Start folder")
                            WorkspacePathButton(path: directory.path, actionLabel: "Copy terminal start folder path")
                        }
                case .browser:
                    CompanionBrowserView(tabs: tools.browser, workspace: workspace)
                case .github:
                    CompanionGitHubView(workspace: workspace)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(white: 0.11))
        .environment(\.colorScheme, .dark)
    }
}
