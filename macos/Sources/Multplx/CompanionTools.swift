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
            HStack(spacing: 12) {
                Text(tool.rawValue).font(.headline)
                Spacer()
                Text(tool.detail).font(.callout).foregroundStyle(.secondary)
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .medium))
                        .frame(width: 32, height: 32)
                        .background(.primary.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Hide \(tool.rawValue)")
                .accessibilityIdentifier("companion.hide")
                .help(tool == .terminal ? "Hide Terminal and keep sessions running" : "Hide \(tool.rawValue)")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()
            Group {
                switch tool {
                case .terminal:
                    PersonalShellView(directory: tools.shells.homeDirectory, tabs: tools.shells, onLastClose: { dismiss() })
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
