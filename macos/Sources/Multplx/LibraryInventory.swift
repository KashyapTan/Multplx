import Foundation

/// Provider availability and Multplx assignments are independent. A missing
/// provider answer must never be shown as an enforced exclusion.
struct LibraryNative: Decodable, Sendable {
    let provider: String
    let installed, enabled, authenticated, accessible: Bool?
    let restricted, selectable, partial: Bool
    let excludable: Bool?
    let invocation: String?

    var canAssign: Bool {
        !restricted && installed != false && enabled != false && authenticated != false && accessible != false
    }

    var available: Bool { canAssign && accessible == true }

    var status: String {
        if restricted { return "Restricted by policy" }
        if installed == false { return "Not installed" }
        if enabled == false { return "Off at provider" }
        if authenticated == false { return "Needs sign-in" }
        if accessible == false { return "Unavailable" }
        return available ? "Available natively" : "Unverified"
    }

    var recovery: String? {
        let name = LibraryAudience.label(provider)
        if restricted { return "Check the organization policy with your \(name) administrator." }
        if installed == false { return "Install this integration in \(name), then retry verification." }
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
        [installed.map { $0 ? "Installed" : "Not installed" } ?? "Installation unknown",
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

    var originLabel: String {
        [typeLabel, LibraryAudience.label(native?.provider ?? source), plugin.map { "Plugin · " + $0 }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var authenticationState: LibraryFilters.Authentication {
        if native?.authenticated == false || authentication != nil || serviceAuth == "required" { return .required }
        if native?.authenticated == true || serviceAuth == "connected" { return .verified }
        return .unknown
    }
}

struct LibraryFilters: Equatable {
    enum Origin: String, CaseIterable { case native = "Provider", files = "Local files", plugin = "Plugin", workspace = "Multplx" }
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
        guard provider.isEmpty || item.native?.provider == provider ||
                (item.native == nil && item.compatible.contains(provider)),
              type.isEmpty || type == item.typeLabel,
              authentication == nil || authentication == item.authenticationState else { return false }
        switch origin {
        case .native where item.native == nil,
             .files where item.native != nil || item.source == "multplx",
             .plugin where item.plugin == nil && item.kind != "plugin",
             .workspace where item.source != "multplx": return false
        default: break
        }
        switch activation {
        case .assigned where !item.savedEnabled && !item.enabled,
             .unassigned where item.savedEnabled || item.enabled,
             .available where !item.active && (item.native?.available != true ||
                item.native?.selectable == true || item.exclusionRequested),
             .off where !item.disabled && item.native?.enabled != false,
             .excluded where !item.exclusionRequested,
             .review where !item.changed && !item.blockedDestinations && item.authenticationState != .required
                && item.native?.recovery == nil: return false
        default: break
        }
        switch compatibility {
        case .compatible where item.compatible.isEmpty,
             .limited where item.compatible.isEmpty || (item.incompatible.isEmpty && item.native == nil),
             .blocked where !item.compatible.isEmpty: return false
        default: break
        }
        return term.isEmpty || [item.name, item.summary, item.originLabel].contains { $0.localizedCaseInsensitiveContains(term) }
    }
}
