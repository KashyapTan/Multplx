import Foundation
import Observation

struct LibraryItem: Decodable, Identifiable, Sendable {
    let id, revision, name, source, kind: String
    let projectID: String?
    let summary, detail: String
    let warnings: [String]
    let conflicts: [String]
    let blocked: String?
    let incompatible: [String: String]
    let disabled, manual: Bool
    let environment: [String]
    let authentication, serviceAuth: String?
    let imported, changed: Bool
    let providers, roles: [String]
    let enabled, savedEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case id, revision, name, source, kind, summary, detail, warnings, conflicts, blocked, incompatible
        case disabled, manual, environment, authentication, imported, changed, providers, roles, enabled
        case projectID = "project_id", serviceAuth = "service_auth", savedEnabled = "saved_enabled"
    }

    var compatible: [String] {
        blocked == nil ? LibraryAudience.providers.filter { incompatible[$0] == nil } : []
    }
    var active: Bool { imported && enabled && !disabled && !changed && blocked == nil && authentication == nil && serviceAuth != "required" }
    var status: String {
        if disabled { return "Disabled at source" }
        if blocked != nil || compatible.isEmpty { return "Unsupported" }
        if changed { return "Review changes" }
        if authentication != nil || serviceAuth == "required" { return "Needs sign-in" }
        if !imported { return "Available" }
        return active ? "Enabled" : "Off"
    }
}

struct LibraryAudience: Equatable, Sendable {
    static let providers = ["codex", "claude", "cursor"]
    static let roles = ["orchestrator", "coordinator", "sub-orchestrator", "researcher", "implementer", "reviewer"]
    var destinations = Set(providers)
    var recipients = Set(roles)

    static func label(_ key: String) -> String {
        switch key {
        case "codex": "Codex"
        case "claude": "Claude Code"
        case "cursor": "Cursor Agent"
        case "shared": "Shared"
        case "orchestrator": "Main chat"
        case "sub-orchestrator": "Sub-orchestrator"
        default: key.capitalized
        }
    }

    static func names(_ keys: [String]) -> String {
        keys.map(label).joined(separator: ", ")
    }

    func choice(for item: LibraryItem, enable: Bool = true) -> LibraryChoice {
        LibraryChoice(id: item.id, revision: item.revision,
                      providers: item.compatible.filter(destinations.contains),
                      roles: Self.roles.filter(recipients.contains), enabled: enable && !item.disabled)
    }
}

struct LibraryChoice: Encodable, Equatable, Sendable {
    let id, revision: String
    let providers, roles: [String]
    let enabled: Bool
    var approveEnvironment = false

    var accessSummary: String {
        let destinations = providers == LibraryAudience.providers ? "All 3 providers" : LibraryAudience.names(providers)
        let recipients = roles == LibraryAudience.roles ? "All roles" : LibraryAudience.names(roles)
        return destinations + " · " + recipients
    }
}

struct LibraryCatalog: Decodable, Sendable {
    let items: [LibraryItem]
    let warnings: [String]
}

private struct LibraryRequest: Encodable, Sendable {
    let target: NativeTarget
    let action: Action

    struct Action: Encodable, Sendable {
        enum Kind: String, Encodable, Sendable {
            case scan = "library_scan", apply = "library_apply", remove = "library_remove"
        }
        let kind: Kind
        let projectID: String?
        var choices: [LibraryChoice]?
        var id, revision: String?
    }

    struct Reply: Decodable, Sendable { let value: LibraryCatalog }
}

@MainActor @Observable final class LibraryModel {
    private(set) var target: NativeTarget?
    private(set) var projectID: String?
    private(set) var catalog: LibraryCatalog?
    private(set) var busy = false
    private(set) var error: String?
    private(set) var result: String?
    private var scanID = UUID()
    var query = ""
    var source = ""
    var audience = LibraryAudience()
    private(set) var selected: [String: LibraryAudience] = [:]
    private(set) var reviewing = false
    var approvals: Set<String> = []
    var removing: LibraryItem?

    var visible: [LibraryItem] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (catalog?.items ?? []).filter { item in
            (source.isEmpty || item.source == source) &&
            (term.isEmpty || item.name.localizedCaseInsensitiveContains(term) ||
             item.summary.localizedCaseInsensitiveContains(term))
        }
    }

    var review: [(item: LibraryItem, choice: LibraryChoice)] {
        (catalog?.items ?? []).compactMap { item in
            guard let audience = selected[item.id] else { return nil }
            var choice = audience.choice(for: item)
            choice.approveEnvironment = choice.enabled && !item.environment.isEmpty && approvals.contains(item.id)
            return (item, choice)
        }
    }

    var commonAccess: LibraryChoice? {
        let entries = review
        guard entries.count > 1, let first = entries.first?.choice,
              entries.allSatisfy({ $0.choice.providers == first.providers && $0.choice.roles == first.roles }) else {
            return nil
        }
        return first
    }

    var serverPermissions: String? {
        let servers = review.filter { $0.item.kind == "mcp" && $0.choice.enabled }
        guard !servers.isEmpty else { return nil }
        var notice = "Agents can start approved servers and list tools on demand. Every tool call needs separate permission."
        if servers.contains(where: { !["HTTPS server", "Loopback HTTP server"].contains($0.item.summary) }) {
            notice += " Local commands require Full Access."
        }
        if servers.contains(where: { $0.item.summary != "Local command" }) {
            notice += " HTTP servers require Workspace Edit or Full Access."
        }
        return notice
    }

    var issue: String? {
        let entries = review
        if entries.count > 128 { return "Select up to 128 items at a time." }
        var destinations: [String: Set<String>] = [:]
        for (item, choice) in entries {
            if choice.providers.isEmpty || choice.roles.isEmpty {
                return "Choose a compatible destination and a role for \(item.name)."
            }
            if choice.enabled {
                for id in item.conflicts {
                    if let prior = destinations[id], !prior.isDisjoint(with: choice.providers) {
                        return "Choose one copy of \(item.name) or its conflicting tool per destination."
                    }
                }
                destinations[item.id] = Set(choice.providers)
            }
        }
        return nil
    }

    var canApply: Bool {
        reviewing && !busy && !selected.isEmpty && issue == nil &&
        review.allSatisfy { item, choice in
            !choice.enabled || item.environment.isEmpty || choice.approveEnvironment
        }
    }

    func select(_ item: LibraryItem, _ value: Bool) {
        guard !reviewing, !busy, !item.compatible.isEmpty else { return }
        if value && item.imported {
            selected[item.id] = LibraryAudience(destinations: Set(item.providers), recipients: Set(item.roles))
        } else {
            selected[item.id] = value ? audience : nil
        }
        result = nil
    }

    func selectCompatible() {
        for item in visible where !item.imported && !audience.destinations.isDisjoint(with: item.compatible) {
            select(item, true)
        }
    }

    func customize(_ value: LibraryAudience, item: LibraryItem? = nil) {
        guard !reviewing, !busy else { return }
        if let item {
            selected[item.id] = value
        } else {
            let previous = audience
            audience = value
            for id in selected.keys {
                if value.destinations != previous.destinations { selected[id]?.destinations = value.destinations }
                if value.recipients != previous.recipients { selected[id]?.recipients = value.recipients }
            }
        }
    }

    func beginReview() {
        guard !busy, !selected.isEmpty, issue == nil else { return }
        approvals = []
        reviewing = true
    }

    func back(clear: Bool = false) {
        approvals = []
        if clear { selected = [:] }
        reviewing = false
        removing = nil
    }

    func scan(host: NativeHostStore, project: String? = nil, saved: String? = nil, serviceNotice: String? = nil) async {
        let id = UUID()
        let previous = target
        let pending = saved == nil && project == projectID ? review : []
        scanID = id
        busy = true
        error = nil
        result = serviceNotice ?? saved
        back(clear: true)
        catalog = nil
        target = nil
        if project != projectID { source = ""; query = "" }
        projectID = project
        if !host.isReady { await host.refresh() }
        guard scanID == id else { return }
        defer { if scanID == id { busy = false } }
        guard let expected = ExtensionSettings.current(host) else {
            error = "Connect the workspace and rescan to manage tools."
            return
        }
        do {
            let request = LibraryRequest(target: expected, action: .init(kind: .scan, projectID: project))
            let reply: LibraryRequest.Reply = try await host.request("settings", request)
            guard scanID == id else { return }
            guard ExtensionSettings.current(host) == expected else { throw NativeHostError.stale }
            target = expected
            catalog = reply.value
            // Reuse selections only within the same host and scope, never
            // approval of a changed revision or access to environment values.
            if !pending.isEmpty && previous?.homeID == expected.homeID && previous?.ownerID == expected.ownerID {
                for (item, choice) in pending {
                    guard let fresh = reply.value.items.first(where: { $0.id == item.id && $0.revision == item.revision }),
                          fresh.compatible == item.compatible else { continue }
                    selected[item.id] = LibraryAudience(destinations: Set(choice.providers), recipients: Set(choice.roles))
                }
                if selected.count != pending.count && serviceNotice == nil {
                    result = "Some tools changed. Select them again to review the new versions."
                }
            }
            if !reply.value.items.contains(where: { $0.source == source }) { source = "" }
        } catch {
            guard scanID == id else { return }
            self.error = "Couldn’t read your tools. Check the workspace and rescan."
        }
    }

    func apply(host: NativeHostStore) async {
        guard canApply else { return }
        let choices = review.map(\.choice)
        await save(.init(kind: .apply, projectID: projectID, choices: choices), host: host,
                   message: choices.count == 1 ? "Saved 1 item." : "Saved \(choices.count) items.")
    }

    func disable(_ item: LibraryItem, host: NativeHostStore) async {
        guard item.imported, item.savedEnabled else { return }
        let choice = LibraryChoice(id: item.id, revision: item.revision, providers: item.providers,
                                   roles: item.roles, enabled: false)
        await save(.init(kind: .apply, projectID: projectID, choices: [choice]), host: host,
                   message: "Disabled \(item.name).")
    }

    func remove(host: NativeHostStore) async {
        guard let item = removing, item.imported else { return }
        await save(.init(kind: .remove, projectID: projectID, id: item.id, revision: item.revision),
                   host: host, message: "Removed the Multplx copy of \(item.name).")
    }

    private func save(_ action: LibraryRequest.Action, host: NativeHostStore, message: String) async {
        guard !busy, let target, ExtensionSettings.current(host) == target else { return }
        let id = scanID
        busy = true
        do {
            let receipt: NativeReceipt = try await host.request("settings", LibraryRequest(target: target, action: action))
            guard scanID == id else { return }
            guard receipt.status == "saved" else { throw NativeHostError.invalidFrame }
            await scan(host: host, project: projectID, saved: message)
        } catch {
            guard scanID == id else { return }
            busy = false
            back(clear: true)
            self.target = nil
            catalog = nil
            result = nil
            if let hostError = error as? NativeHostError, hostError.code == "invalid_state" {
                self.error = hostError.message + " Rescan before trying again."
            } else {
                self.error = "Change unconfirmed. Rescan to check what was saved."
            }
        }
    }
}
