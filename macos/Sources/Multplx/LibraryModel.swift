import Foundation
import Observation

struct LibraryItem: Decodable, Identifiable, Sendable {
    let id, revision, name, source, kind: String
    let projectID, conversationID, sourcePath, plugin: String?
    let native: LibraryNative?
    let summary, detail: String
    let warnings: [String]
    let conflicts: [String]
    let blocked: String?
    let incompatible: [String: String]
    let disabled, manual: Bool
    let environment: [String]
    let authentication, serviceAuth: String?
    let sourceValues, localStdio, autostart: Bool?
    let startupStatus: String?
    let envFile: String?
    let envFileExternal: Bool?
    let skillExecutableIndices: [Int]?
    let imported, changed: Bool
    let providers, roles: [String]
    let enabled, savedEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case id, revision, name, source, kind, summary, detail, warnings, conflicts, blocked, incompatible
        case disabled, manual, environment, authentication, imported, changed, providers, roles, enabled
        case projectID = "project_id", serviceAuth = "service_auth", savedEnabled = "saved_enabled"
        case sourceValues = "source_values", localStdio = "local_stdio", autostart, startupStatus = "startup_status"
        case envFile = "env_file", envFileExternal = "env_file_external"
        case native, plugin, sourcePath = "source_path", conversationID = "conversation_id"
        case skillExecutableIndices = "skill_executable_indices"
    }

    var compatible: [String] {
        guard blocked == nil else { return [] }
        if let native { return native.canAssign ? [native.provider] : [] }
        return LibraryAudience.providers.filter { incompatible[$0] == nil }
    }
    var isLocal: Bool { native == nil && kind == "mcp" && localStdio == true }
    var allowsAutostart: Bool { isLocal && projectID == nil && !disabled && !compatible.isEmpty }
    var requiresApproval: Bool { native == nil && (sourceValues == true || !environment.isEmpty) }
    var approvalLabel: String {
        var inputs: [String] = []
        if sourceValues == true && source != "multplx" {
            inputs.append("settings from \(LibraryAudience.label(source))")
        }
        if !environment.isEmpty { inputs.append("\(environment.formatted()) from the app environment") }
        return "Allow \(name) to use \(inputs.formatted())"
    }
    var blockedDestinations: Bool { compatible.isEmpty || (enabled && Set(providers).isDisjoint(with: compatible)) }
    var exclusionRequested: Bool {
        native?.excludable == true && !savedEnabled && (imported || !roles.isEmpty)
    }
    var assigned: Bool { enabled && !disabled && !changed && !blockedDestinations }
    var active: Bool {
        (native == nil ? imported : native?.available == true) && enabled && !disabled && !changed && !blockedDestinations
            && authentication == nil && serviceAuth != "required"
    }
    var status: String {
        if let native {
            if exclusionRequested { return "Exclusion requested" }
            if native.selectable && native.available && !assigned { return "Needs assignment" }
            return native.status
        }
        if disabled { return "Disabled at source" }
        if blockedDestinations { return "Needs changes" }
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
    var conversationID: String?

    static func label(_ key: String) -> String {
        switch key {
        case "codex": "Codex"
        case "claude": "Claude Code"
        case "cursor": "Cursor Agent"
        case "shared": "Shared"
        case "multplx": "Multplx"
        case "grok": "Grok Build"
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
                      roles: Self.roles.filter(recipients.contains), enabled: enable && !item.disabled,
                      conversationID: conversationID)
    }
}

struct LibraryChoice: Encodable, Equatable, Sendable {
    let id, revision: String
    let providers, roles: [String]
    let enabled: Bool
    var approveEnvironment = false
    var autostart = false
    var approveEnvFile: String?
    var conversationID: String?

    var accessSummary: String {
        let destinations = providers == LibraryAudience.providers ? "All 3 providers" : LibraryAudience.names(providers)
        let recipients = roles == LibraryAudience.roles ? "All roles" :
            roles.count > 1 ? "\(roles.count) roles" : LibraryAudience.names(roles)
        return destinations + " · " + recipients + (conversationID == nil ? "" : " · One chat")
    }
}

/// In-memory equality only. The opaque account binding is never displayed,
/// persisted, or substituted with a display name.
struct LibraryContext: Equatable {
    private struct Connection: Equatable {
        let state: String
        let account, version: String?
    }

    let target: NativeTarget?
    private let accounts: [String: Connection]

    @MainActor init(_ host: NativeHostStore) {
        target = host.snapshot?.main?.target
        accounts = Dictionary(uniqueKeysWithValues: (host.snapshot?.providers ?? []).map {
            ($0.id, Connection(state: $0.state, account: $0.account, version: $0.version))
        })
    }

    func sameAccounts(as other: Self) -> Bool { accounts == other.accounts }
}

struct LibraryCatalog: Decodable, Sendable {
    let items: [LibraryItem]
    let warnings: [String]
    let nativeObservedAt: [String: UInt64]?
    let nativeCursor: String?

    enum CodingKeys: String, CodingKey {
        case items, warnings, nativeObservedAt = "native_observed_at", nativeCursor = "native_cursor"
    }

    @MainActor static func read(host: NativeHostStore, target: NativeTarget, projectID: String?,
                                scan: Bool = false) async throws -> LibraryCatalog {
        let context = LibraryContext(host)
        var items: [LibraryItem] = []
        var warnings: [String] = []
        var observed: [String: UInt64]?
        var cursor: String?
        var ids = Set<String>()
        for _ in 0..<64 {
            guard ExtensionSettings.current(host) == target, context == LibraryContext(host) else {
                throw NativeHostError.stale
            }
            let action = LibraryRequest.Action(kind: cursor == nil ? (scan ? .scan : .list) : .page,
                                               projectID: projectID, cursor: cursor)
            let reply: LibraryRequest.Reply = try await host.request("settings", LibraryRequest(target: target, action: action))
            guard ExtensionSettings.current(host) == target, context == LibraryContext(host) else {
                throw NativeHostError.stale
            }
            guard reply.value.items.allSatisfy({ ids.insert($0.id).inserted }) else { throw NativeHostError.invalidFrame }
            items += reply.value.items
            warnings += reply.value.warnings
            if observed == nil { observed = reply.value.nativeObservedAt }
            cursor = reply.value.nativeCursor
            if cursor == nil {
                return LibraryCatalog(items: items, warnings: warnings, nativeObservedAt: observed, nativeCursor: nil)
            }
        }
        throw NativeHostError.tooLarge
    }
}

private struct LibraryRequest: Encodable, Sendable {
    let target: NativeTarget
    let action: Action

    struct Action: Encodable, Sendable {
        enum Kind: String, Encodable, Sendable {
            case scan = "library_scan", list = "library_list", page = "native_page"
            case apply = "library_apply", remove = "library_remove"
        }
        let kind: Kind
        let projectID: String?
        var choices: [LibraryChoice]?
        var id, revision, cursor: String?
    }

    struct Reply: Decodable, Sendable { let value: LibraryCatalog }
}

/// Native mutations have a distinct wire contract. They never carry file,
/// startup, service, or environment permissions.
private struct NativeAssignmentRequest: Encodable, Sendable {
    let target: NativeTarget
    let action: Action

    struct Action: Encodable, Sendable {
        let kind = "native_apply"
        let projectID: String?
        let choices: [Choice]
    }

    struct Choice: Encodable, Sendable {
        let id, revision: String
        let providers, roles: [String]
        let enabled: Bool
        let conversationID: String?
        let remove: Bool

        init(_ choice: LibraryChoice, remove: Bool) {
            id = choice.id
            revision = choice.revision
            providers = choice.providers
            roles = choice.roles
            enabled = choice.enabled
            conversationID = choice.conversationID
            self.remove = remove
        }
    }
}

@MainActor @Observable final class LibraryModel {
    private(set) var target: NativeTarget?
    private(set) var context: LibraryContext?
    private(set) var projectID: String?
    private(set) var catalog: LibraryCatalog?
    private(set) var busy = false
    private(set) var error: String?
    private(set) var result: String?
    private(set) var discoveryNotice: String?
    private(set) var refreshing = false
    private var pendingRefresh: [String: (target: NativeTarget, account: String, id: String)] = [:]
    private var scanID = UUID()
    var query = ""
    var source = ""
    var filters = LibraryFilters()
    var audience = LibraryAudience()
    private(set) var selected: [String: LibraryAudience] = [:]
    private(set) var reviewing = false
    private(set) var directReview = false
    var approvals: Set<String> = []
    var startup: Set<String> = []
    var exclusions: Set<String> = []
    private(set) var fileApprovals: Set<String> = []
    var removing: LibraryItem?
    var removingSelection = false
    var removals: [LibraryItem] {
        if let removing { return [removing] }
        guard removingSelection else { return [] }
        return review.map(\.item).filter(\.imported)
    }

    var visible: [LibraryItem] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return (catalog?.items ?? []).filter { item in
            (source.isEmpty || item.source == source) && filters.matches(item, term: term)
        }
    }

    /// A matching name is a navigation hint only. Access, assignments and
    /// credentials remain independent even when the two names coincide.
    func nativeMatch(for local: LibraryItem) -> LibraryItem? {
        guard local.native == nil else { return nil }
        return catalog?.items.first {
            $0.native?.provider == local.source && $0.kind == local.kind && $0.name == local.name
        }
    }

    var review: [(item: LibraryItem, choice: LibraryChoice)] {
        (catalog?.items ?? []).compactMap { item in
            guard let audience = selected[item.id] else { return nil }
            let excluding = item.native?.excludable == true && exclusions.contains(item.id)
            var choice = audience.choice(for: item, enable: !excluding)
            choice.approveEnvironment = choice.enabled && item.requiresApproval && approvals.contains(item.id)
            choice.autostart = choice.enabled && item.allowsAutostart && startup.contains(item.id)
            if choice.enabled && fileApprovals.contains(item.id) { choice.approveEnvFile = item.envFile }
            return (item, choice)
        }
    }

    var commonAccess: LibraryChoice? {
        let entries = review
        guard entries.count > 1, let first = entries.first?.choice,
              entries.allSatisfy({ $0.choice.providers == first.providers && $0.choice.roles == first.roles && $0.choice.conversationID == first.conversationID }) else {
            return nil
        }
        return first
    }

    var serverPermissions: String? {
        let servers = review.filter { $0.item.native == nil && $0.item.kind == "mcp" && $0.choice.enabled }
        guard !servers.isEmpty else { return nil }
        var notice = "Each tool call needs approval."
        if servers.contains(where: { $0.item.isLocal }) {
            notice += " Local commands need Full access."
        }
        if servers.contains(where: { !$0.item.isLocal }) {
            notice += " HTTP servers need Workspace edit or Full access."
        }
        return notice
    }

    var issue: String? {
        let entries = review
        let saved = catalog?.items.filter { $0.native == nil && $0.imported }.count ?? 0
        if saved + entries.filter({ $0.item.native == nil && !$0.item.imported }).count > 128 {
            return "A workspace can hold 128 tools. Select fewer items or remove an existing copy."
        }
        if entries.filter({ $0.item.native != nil }).count > 2048 {
            return "Review up to 2,048 provider items at a time."
        }
        var destinations: [String: Set<String>] = [:]
        for (item, choice) in entries {
            if item.compatible.isEmpty { return "Review \(item.name) or remove its saved assignment." }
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

    var pendingApproval: LibraryItem? {
        review.first { item, choice in
            choice.enabled && ((item.requiresApproval && !choice.approveEnvironment)
                || (item.envFile != nil && choice.approveEnvFile == nil))
        }?.item
    }

    var canApply: Bool {
        reviewing && !busy && !selected.isEmpty && issue == nil && pendingApproval == nil
    }

    func select(_ item: LibraryItem, _ value: Bool) {
        guard !reviewing, !busy, item.imported || !item.compatible.isEmpty else { return }
        if value && (item.imported || (item.native != nil && (item.enabled || item.exclusionRequested))) {
            selected[item.id] = LibraryAudience(destinations: Set(item.providers), recipients: Set(item.roles), conversationID: item.conversationID)
        } else {
            selected[item.id] = value ? audience : nil
        }
        result = nil
    }

    func selectAll() {
        for item in visible where selected[item.id] == nil { select(item, true) }
    }

    func selectCompatible() {
        for item in visible where !item.imported && !audience.destinations.isDisjoint(with: item.compatible) {
            select(item, true)
        }
    }

    func customize(_ value: LibraryAudience, item: LibraryItem? = nil) {
        guard !busy else { return }
        if let item {
            guard selected[item.id] != nil else { return }
            if selected[item.id] != value {
                approvals.remove(item.id)
                fileApprovals.remove(item.id)
            }
            selected[item.id] = value
        } else {
            guard !reviewing else { return }
            let previous = audience
            audience = value
            for id in selected.keys {
                if value.destinations != previous.destinations { selected[id]?.destinations = value.destinations }
                if value.recipients != previous.recipients { selected[id]?.recipients = value.recipients }
                if value.conversationID != previous.conversationID { selected[id]?.conversationID = value.conversationID }
            }
        }
    }

    func beginReview(of item: LibraryItem? = nil) {
        guard !busy, !reviewing else { return }
        if let item {
            guard selected.isEmpty, !item.compatible.isEmpty else { return }
            select(item, true)
        }
        guard !selected.isEmpty, issue == nil || item != nil else { return }
        directReview = item != nil
        approvals = []
        fileApprovals = []
        exclusions = Set(review.map(\.item).filter(\.exclusionRequested).map(\.id))
        startup = Set(review.compactMap { item, choice in
            choice.enabled && item.enabled && !item.changed && item.allowsAutostart && item.autostart == true
                ? item.id : nil
        })
        reviewing = true
    }

    func approveFile(for item: LibraryItem, path: String?) -> Bool {
        guard reviewing, !busy, let expected = item.envFile,
              review.contains(where: { $0.choice.enabled && $0.item.id == item.id && $0.item.revision == item.revision })
        else { return false }
        fileApprovals.remove(item.id)
        guard let path else { return true }
        guard path.utf8.elementsEqual(expected.utf8)
            || LibraryValueFile.systemPath(path).utf8.elementsEqual(expected.utf8) else { return false }
        fileApprovals.insert(item.id)
        return true
    }

    func back(clear: Bool = false) {
        approvals = []
        fileApprovals = []
        startup = []
        exclusions = []
        if clear || directReview { selected = [:] }
        directReview = false
        reviewing = false
        removing = nil
        removingSelection = false
    }

    func scan(host: NativeHostStore, project: String? = nil, saved: String? = nil,
              serviceNotice: String? = nil, approved: [String] = []) async {
        let id = UUID()
        let previous = target
        let previousContext = context
        let pending = saved == nil && project == projectID ? review : []
        scanID = id
        busy = true
        error = nil
        result = serviceNotice ?? saved
        back(clear: true)
        catalog = nil
        target = nil
        context = nil
        if project != projectID { source = ""; query = ""; filters = LibraryFilters() }
        projectID = project
        if !host.isReady { await host.refresh() }
        guard scanID == id else { return }
        defer { if scanID == id { busy = false } }
        guard let expected = ExtensionSettings.current(host) else {
            error = "Connect the workspace and rescan to manage tools."
            return
        }
        let scope = LibraryContext(host)
        if let previousContext, !previousContext.sameAccounts(as: scope) {
            pendingRefresh.removeAll()
            discoveryNotice = nil
            result = nil
            query = ""
            source = ""
            filters = LibraryFilters()
        }
        do {
            var snapshot = try await LibraryCatalog.read(host: host, target: expected, projectID: project, scan: true)
            guard scanID == id else { return }
            guard ExtensionSettings.current(host) == expected else { throw NativeHostError.stale }
            // Only a successful approval can bind named inputs. Discovery by
            // itself must never send credentials or start an imported tool.
            if !approved.isEmpty, previous == expected, previousContext == scope {
                let update = await LibraryBindings.changed(host: host, target: expected, projectID: project,
                                                           ids: approved, items: snapshot.items)
                guard scanID == id else { return }
                guard ExtensionSettings.current(host) == expected else { throw NativeHostError.stale }
                if let notice = update.notice { result = [result, notice].compactMap { $0 }.joined(separator: " ") }
                if update.needsRefresh {
                    snapshot = try await LibraryCatalog.read(host: host, target: expected, projectID: project, scan: true)
                    guard scanID == id else { return }
                    guard ExtensionSettings.current(host) == expected else { throw NativeHostError.stale }
                }
            }
            guard scope == LibraryContext(host) else { throw NativeHostError.stale }
            target = expected
            context = scope
            catalog = snapshot
            // Reuse selections only within the same host and scope, never
            // approval of a changed revision or access to environment values.
            if !pending.isEmpty, previousContext?.sameAccounts(as: scope) == true,
               previous?.homeID == expected.homeID, previous?.ownerID == expected.ownerID {
                for (item, choice) in pending {
                    guard let fresh = snapshot.items.first(where: { $0.id == item.id && $0.revision == item.revision }),
                          fresh.compatible == item.compatible else { continue }
                    selected[item.id] = LibraryAudience(destinations: Set(choice.providers), recipients: Set(choice.roles), conversationID: choice.conversationID)
                }
                if selected.count != pending.count && serviceNotice == nil {
                    result = "Some tools changed. Select them again to review the new versions."
                }
            }
            if !snapshot.items.contains(where: { $0.source == source }) { source = "" }
        } catch {
            guard scanID == id else { return }
            self.error = "Couldn’t read your tools. Check the workspace and rescan."
        }
    }

    /// Refresh only the accounts bound to the current workspace. Never let a
    /// slow provider replace an open review or delay browsing local files.
    func discover(host: NativeHostStore, force: Bool, provider: String? = nil) async {
        guard !refreshing, !busy, let expected = target, expected == ExtensionSettings.current(host),
              context == LibraryContext(host) else { return }
        let providers = host.snapshot?.providers ?? []
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let id = scanID
        refreshing = true
        discoveryNotice = nil
        defer { refreshing = false }
        var notices: [String] = []
        var changed = false
        for info in providers where info.state == "connected" && (provider == nil || info.id == provider) {
            guard let account = info.account, !account.isEmpty else { continue }
            if !force, let observed = catalog?.nativeObservedAt?[info.id],
               observed <= now && now - observed < 300_000 { continue }
            guard id == scanID, !busy, ExtensionSettings.current(host) == expected,
                  context == LibraryContext(host) else { return }
            let name = LibraryAudience.label(info.id)
            let previous = pendingRefresh[info.id]
            let request = previous?.target == expected && previous?.account == account ? previous?.id : nil
            let requestID = request ?? UUID().uuidString
            do {
                let receipt = try await host.refreshUsage(target: expected, provider: info.id, account: account,
                                                         discovery: true, id: requestID)
                if receipt.status == "pending" {
                    pendingRefresh[info.id] = (expected, account, requestID)
                    notices.append("\(name) discovery is pending. Refresh to check again.")
                } else {
                    pendingRefresh[info.id] = nil
                    guard receipt.status == "saved" else { throw NativeHostError.invalidFrame }
                    changed = true
                }
            } catch {
                notices.append("\(name) discovery failed. Check Models & accounts and retry verification.")
            }
        }
        guard id == scanID, expected == ExtensionSettings.current(host), context == LibraryContext(host) else { return }
        if let provider, !providers.contains(where: {
            $0.id == provider && $0.state == "connected" && $0.account?.isEmpty == false
        }) {
            notices.append("Connect this provider in Models & accounts, then retry verification.")
        }
        if changed {
            if reviewing || !removals.isEmpty || busy {
                notices.append("Provider tools changed. Refresh after reviewing.")
            } else {
                await scan(host: host, project: projectID)
            }
        }
        discoveryNotice = notices.isEmpty ? nil : notices.joined(separator: " ")
    }

    func apply(host: NativeHostStore) async {
        guard canApply else { return }
        let count = selected.count
        await save(review, host: host, message: count == 1 ? "Saved 1 item." : "Saved \(count) items.")
    }

    private func disabledChoice(_ item: LibraryItem) -> LibraryChoice {
        LibraryChoice(id: item.id, revision: item.revision, providers: item.providers,
                      roles: item.roles, enabled: false, conversationID: item.conversationID)
    }

    func disable(_ item: LibraryItem, host: NativeHostStore) async {
        guard item.native?.excludable != true,
              (item.imported && item.savedEnabled) || (item.native != nil && item.enabled) else { return }
        await save([(item, disabledChoice(item))], host: host,
                   message: item.native == nil ? "Disabled \(item.name)." : "Turned off the assignment for \(item.name).")
    }

    func remove(host: NativeHostStore) async {
        let entries = removals.filter(\.imported)
        guard !entries.isEmpty else { return }
        await save(entries.map { ($0, disabledChoice($0)) }, host: host, remove: true,
                   message: entries.count == 1 ? "Removed \(entries[0].name) from Multplx." : "Removed \(entries.count) assignments.")
    }

    private func save(_ entries: [(item: LibraryItem, choice: LibraryChoice)], host: NativeHostStore,
                      remove: Bool = false, message: String) async {
        guard !busy, let target, ExtensionSettings.current(host) == target, context == LibraryContext(host) else { return }
        let id = scanID
        busy = true
        var confirmed = 0
        var notices = [message]
        do {
            let native = entries.filter { $0.item.native != nil }.map {
                NativeAssignmentRequest.Choice($0.choice, remove: remove)
            }
            if !native.isEmpty {
                let request = NativeAssignmentRequest(target: target, action: .init(projectID: projectID, choices: native))
                let receipt: NativeReceipt = try await host.request("settings", request)
                guard receipt.status == "saved" else { throw NativeHostError.invalidFrame }
                confirmed += native.count
            }
            let local = entries.filter { $0.item.native == nil }.map(\.choice)
            var actions: [LibraryRequest.Action] = []
            if remove {
                actions = local.map { .init(kind: .remove, projectID: projectID, id: $0.id, revision: $0.revision) }
            } else if !local.isEmpty {
                actions = [.init(kind: .apply, projectID: projectID, choices: local)]
            }
            for action in actions {
                guard scanID == id, ExtensionSettings.current(host) == target, context == LibraryContext(host) else {
                    throw NativeHostError.stale
                }
                let receipt: NativeReceipt = try await host.request("settings", LibraryRequest(target: target, action: action))
                guard receipt.status == "saved" else { throw NativeHostError.invalidFrame }
                let ids = action.choices?.map(\.id) ?? [action.id].compactMap { $0 }
                confirmed += ids.count
                if let notice = await LibraryBindings.invalidate(home: target.homeID, ids: ids) { notices.append(notice) }
            }
            guard scanID == id else { return }
            let approved = local.filter(\.approveEnvironment).map(\.id)
            await scan(host: host, project: projectID, saved: notices.joined(separator: " "), approved: approved)
        } catch {
            guard scanID == id else { return }
            busy = false
            back(clear: true)
            self.target = nil
            context = nil
            catalog = nil
            result = nil
            let progress = confirmed == 0 ? "" : "\(confirmed) of \(entries.count) changes confirmed. "
            if let hostError = error as? NativeHostError, hostError.code == "invalid_state" {
                self.error = progress + hostError.message + " Rescan before trying again."
            } else {
                self.error = progress + "Change unconfirmed. Rescan to check what was saved."
            }
        }
    }
}
