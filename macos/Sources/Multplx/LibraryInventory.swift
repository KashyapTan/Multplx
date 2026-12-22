import Foundation

/// An exclusion on a required integration applies to its children too.
/// A narrower project exception only restores the selected role and chat.
struct NativeExclusion: Decodable, Equatable, Sendable {
    let roles: [String]?
    let conversationID: String?
    let exceptRoles: [String]?
    let exceptConversationID: String?

    enum CodingKeys: String, CodingKey {
        case roles, conversationID = "conversation_id"
        case exceptRoles = "except_roles", exceptConversationID = "except_conversation_id"
    }

    func matches(_ agent: NativeAgent) -> Bool {
        func applies(_ roles: [String], _ id: String?) -> Bool {
            (roles.isEmpty || roles.contains(agent.role)) && (id == nil || id == agent.target.conversationID)
        }
        guard applies(roles ?? [], conversationID) else { return false }
        guard let exceptRoles else { return true }
        return !applies(exceptRoles, exceptConversationID)
    }

    var summary: String {
        func audience(_ roles: [String], _ id: String?) -> String {
            let role = roles.isEmpty ? "All roles" : LibraryAudience.names(roles)
            return id.map { role + " · Chat " + $0 } ?? role
        }
        let excluded = audience(roles ?? [], conversationID)
        guard let exceptRoles else { return excluded }
        return excluded + " except " + audience(exceptRoles, exceptConversationID)
    }
}

/// Provider availability and Multplx assignments are independent. A missing
/// provider answer must never be shown as an enforced exclusion.
struct LibraryNative: Decodable, Sendable {
    let provider: String
    let installed, enabled, authenticated, accessible: Bool?
    let restricted, selectable, partial: Bool
    let preview, excludable: Bool?
    let exclusions: [NativeExclusion]?
    let requiresInstallation: Bool?
    let invocation: String?

    enum CodingKeys: String, CodingKey {
        case provider, installed, enabled, authenticated, accessible, restricted, selectable, partial
        case preview, excludable, exclusions, invocation, requiresInstallation = "requires_installation"
    }

    var needsInstallation: Bool {
        if requiresInstallation == true { return true }
        guard installed == false else { return false }
        return requiresInstallation != false || authenticated != true || enabled != true || accessible != true || restricted
    }

    var hasExclusions: Bool { exclusions?.isEmpty == false }

    func excluded(for agent: NativeAgent) -> Bool {
        exclusions?.contains { $0.matches(agent) } == true
    }

    var canAssign: Bool {
        preview != true && !restricted && !needsInstallation && enabled != false && authenticated != false && accessible != false
    }

    var available: Bool { canAssign && accessible == true }

    var status: String {
        if preview == true { return "Discovering…" }
        if restricted { return "Restricted by policy" }
        if needsInstallation { return "Not installed" }
        if enabled == false { return "Off at provider" }
        if authenticated == false { return "Needs sign-in" }
        if accessible == false { return "Unavailable" }
        if hasExclusions { return "Check exclusions" }
        return available ? "Available natively" : "Unverified"
    }

    var recovery: String? {
        let name = LibraryAudience.label(provider)
        if restricted { return "Check the organization policy with your \(name) administrator." }
        if needsInstallation { return "Install this integration in \(name), then retry verification." }
        if enabled == false { return "Enable this integration in \(name), then retry verification." }
        if authenticated == false { return "Authorize this integration in \(name), then retry verification." }
        if !available { return "Check the connection and permissions in \(name), then retry verification." }
        if partial { return "Some details are missing. Retry discovery for the latest provider information." }
        return nil
    }

    var control: String {
        if excludable == true { return "The provider loads this by default. Multplx can request exclusion for future turns." }
        return selectable ? "Use requires a Multplx assignment and provider permission." :
            "The provider controls loading. Assignments guide agents and cannot block provider access."
    }

    var facts: [String] {
        [installed.map { $0 ? "Installed" : needsInstallation ? "Not installed" : "No installation required" } ?? "Installation unknown",
         enabled.map { $0 ? "Enabled at provider" : "Off at provider" } ?? "Activation unknown",
         authenticated.map { $0 ? "Authenticated" : "Sign-in required" } ?? "Authentication unknown"]
    }
}

extension LibraryItem {
    var typeLabel: String {
        switch kind {
        case "mcp": "MCP"
        case "app", "application": "App"
        default: kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    var sources: [String] { [source] + (alternateSources ?? []) }

    var originLabel: String {
        [typeLabel, LibraryAudience.names(sources), plugin.map { "Plugin · " + $0 }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    func nativeAssignmentLabel(project: String?) -> String {
        let inherited = project != nil && !imported
        if exclusionRequested { return inherited ? "Workspace exclusion" : "Exclusion requested" }
        if enabled { return inherited ? "Assigned by workspace" : "Assigned in Multplx" }
        if effective?["assigned"]?.isEmpty == false { return "Access inherited from an assignment" }
        if savedEnabled { return "Assignment needs review" }
        return "No active Multplx assignment"
    }

    /// The host stores one assignment per native item and scope. Keep an
    /// inherited preference distinct from the project slot being edited.
    func replacementNotice(_ choice: LibraryChoice, project: String?) -> String? {
        guard native != nil else { return nil }
        let scope = project == nil ? "workspace" : "project"
        if imported && (conversationID != choice.conversationID || Set(roles) != Set(choice.roles)) {
            let previous = conversationID.map { "chat " + $0 } ?? "the previous roles"
            return "This replaces the \(scope) assignment for \(previous). Only one assignment per tool is saved in this scope."
        }
        if project != nil && choice.conversationID != nil {
            return "This project assignment applies to one chat. Workspace exclusions still apply to other chats."
        }
        if project != nil && !imported {
            return "This project assignment leaves the workspace settings in place."
        }
        return nil
    }

    var configurationIssue: Bool {
        native == nil && authentication != nil && environment.isEmpty && serviceAuth != "required"
    }

    var authenticationState: LibraryFilters.Authentication {
        if configurationIssue { return .unknown }
        if native?.authenticated == false || authentication != nil || serviceAuth == "required" { return .required }
        if native?.authenticated == true || serviceAuth == "connected" { return .verified }
        return .unknown
    }
}

struct LibraryFilters: Equatable {
    enum Origin: String, CaseIterable {
        case native = "Provider", files = "Local files", plugin = "Plugin", workspace = "Multplx"
        case marketplace = "Not installed"
    }
    enum Activation: String, CaseIterable {
        case available = "Available", assigned = "Assigned", unassigned = "Unassigned"
        case off = "Off at source", excluded = "Exclusion requested", review = "Needs attention"
    }
    enum Authentication: String, CaseIterable {
        case verified = "Authenticated", required = "Sign-in required", unknown = "Not reported"
    }
    enum Compatibility: String, CaseIterable { case compatible = "Compatible", limited = "Limited", blocked = "Blocked" }

    var provider = ""
    var type = ""
    var origin: Origin?
    var activation: Activation?
    var authentication: Authentication?
    var compatibility: Compatibility?

    func matches(_ item: LibraryItem, term: String) -> Bool {
        guard provider.isEmpty || item.sources.contains(provider) || item.native?.provider == provider ||
                (item.native == nil && item.compatible.contains(provider)),
              type.isEmpty || type == item.typeLabel,
              authentication == nil || authentication == item.authenticationState else { return false }
        switch origin {
        case .marketplace where !item.isMarketplace,
             .native where item.native == nil,
             .files where item.native != nil || item.source == "multplx",
             .plugin where item.plugin == nil && item.kind != "plugin" && item.alternatePlugins?.isEmpty != false,
             .workspace where item.source != "multplx": return false
        default: break
        }
        let inherited = item.effective?["assigned"]?.isEmpty == false
        let available = item.effective?["available"]?.isEmpty == false || inherited
        let defaultAccess = item.native?.hasExclusions != true && (item.active || (item.native?.available == true &&
            item.native?.selectable == false && !item.exclusionRequested))
        let verified = item.effective?.isEmpty == false ? available : defaultAccess
        switch activation {
        case .assigned where !item.savedEnabled && !item.enabled && !inherited,
             .unassigned where item.savedEnabled || item.enabled || inherited,
             .available where !verified,
             .off where !item.disabled && item.native?.enabled != false,
             .excluded where !item.exclusionRequested && item.native?.hasExclusions != true,
             .review where !item.changed && !item.configurationIssue && !item.blockedDestinations && item.authenticationState != .required
                && item.native?.recovery == nil: return false
        default: break
        }
        switch compatibility {
        case .compatible where item.compatible.isEmpty,
             .limited where item.compatible.isEmpty || (item.incompatible.isEmpty && item.native == nil),
             .blocked where !item.compatible.isEmpty: return false
        default: break
        }
        return term.isEmpty || item.name.localizedCaseInsensitiveContains(term) ||
            item.summary.localizedCaseInsensitiveContains(term) || item.originLabel.localizedCaseInsensitiveContains(term) ||
            item.alternatePlugins?.contains { $0.localizedCaseInsensitiveContains(term) } == true
    }
}
