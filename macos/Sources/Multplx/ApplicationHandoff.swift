import Foundation

/// A handoff is an approved request to use a Mac-only control. It never
/// carries credentials, arbitrary input, or executable paths.
enum ApplicationHandoff: Equatable {
    case section(SetupSection)
    case recenter, restoreMenuBar, githubSignIn
    case githubDisconnect(CompanionGitHubReader.Connection)
    case githubRefresh(CompanionGitHubReader.Connection)
    case personal(PersonalInstructions.Profile)
    case exportDiagnostics, chooseUpdate, inspectLegacy
    case background(Bool)
    case connection(ChatHarness), session(NativeTarget)
    case unavailable

    @MainActor
    init?(_ proposal: ApplicationState.Proposal, github: CompanionGitHubReader.Connection?,
          profile: PersonalInstructions.Profile? = nil, snapshot: NativeHostSnapshot? = nil) {
        switch proposal.operation {
        case "open_settings", "open_tool":
            let tool = proposal.operation == "open_tool"
            guard case .string(let key) = proposal.arguments[tool ? "tool" : "section"],
                  let section = SetupSection.handoffSections.first(where: { String(describing: $0) == key }),
                  !tool || section == .github else {
                self = .unavailable
                return
            }
            self = .section(section)
        case "recenter_graph": self = .recenter
        case "restore_menu_bar": self = .restoreMenuBar
        case "github_sign_in": self = github == nil ? .githubSignIn : .unavailable
        case "github_disconnect": self = github.map(Self.githubDisconnect) ?? .unavailable
        case "github_refresh_access": self = github.map(Self.githubRefresh) ?? .unavailable
        case "edit_personal_instructions": self = profile.map(Self.personal) ?? .unavailable
        case "export_diagnostics": self = .exportDiagnostics
        case "choose_app_update": self = .chooseUpdate
        case "inspect_legacy": self = .inspectLegacy
        // Retired proposals can still be declined. Returning nil would allow approval.
        case "review_history": self = .unavailable
        case "review_connection":
            guard case .string(let name) = proposal.arguments["provider"], let provider = ChatHarness(rawValue: name) else {
                self = .unavailable
                return
            }
            self = .connection(provider)
        case "review_session":
            guard case .string(let id) = proposal.arguments["conversation_id"],
                  let agent = snapshot?.agents.first(where: { $0.id == id }) else {
                self = .unavailable
                return
            }
            self = .session(agent.target)
        case "set_background":
            if case .boolean(let enabled) = proposal.arguments["enabled"] { self = .background(enabled) }
            else { self = .unavailable }
        default: return nil
        }
    }
}
