import Foundation
import Observation

struct LibraryItem: Decodable, Identifiable, Sendable {
    let id, revision, name, source, kind: String
    let projectID, conversationID, sourcePath, plugin: String?
    let native: LibraryNative?
    let effective: [String: [String]]?
    let origin, nativeHint: String?
    let savedOnly: Bool?
    let liveChats: [String]?
    let alternateSources, alternatePlugins: [String]?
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
        case alternateSources = "alternate_sources", alternatePlugins = "alternate_plugins"
        case origin, effective, nativeHint = "native_hint", liveChats = "live_chats", savedOnly = "saved_only"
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
            if native.preview == true { return "Discovering…" }
            if blocked != nil && native.canAssign { return "Needs verification" }
            if native.hasExclusions { return native.status }
            if exclusionRequested { return "Exclusion requested" }
            if effective?["ambiguous"]?.isEmpty == false { return "Ambiguous provider name" }
            if let effective, effective.count == 1, effective["unknown"]?.isEmpty == false {
                return "Access unverified"
            }
            if native.selectable && native.available && !assigned {
                if effective?["limited"]?.isEmpty == false { return "Selected tools only" }
                if effective?["assigned"]?.isEmpty == false { return "Assigned through provider" }
                return "Needs assignment"
            }
            return native.status
        }
        if disabled { return "Disabled at source" }
        if providerPluginOnly { return "Provider plugin" }
        if blockedDestinations || configurationIssue { return "Needs changes" }
        if changed { return "Review changes" }
        if authentication != nil || serviceAuth == "required" { return "Needs sign-in" }
        if !imported { return "Available" }
        return active ? "Enabled" : "Off"
    }
}

struct LibraryAudience: Equatable, Sendable {
    static let providers = ["codex", "claude", "cursor"]
    static let roles = ["orchestrator", "coordinator", "sub-orchestrator", "researcher", "implementer", "worker", "reviewer"]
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
        case "worker": "Individual threads"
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

    func verified(_ provider: String) -> Bool {
        accounts[provider]?.state == "connected" && accounts[provider]?.account?.isEmpty == false
    }

    func waitingForAccount(_ provider: String, from previous: Self) -> Bool {
        previous.verified(provider) && !verified(provider)
    }

    func accountChanged(_ provider: String, from previous: Self) -> Bool {
        accounts[provider]?.account != previous.accounts[provider]?.account
    }
}

/// Share one outstanding request per account and discovery mode. A pending
/// receipt must be checked with the exact original payload and operation ID.
@MainActor @Observable final class LibraryDiscovery {
    private struct Request {
        let target: NativeTarget
        let account: String
        let id: String
        var task: Task<NativeReceipt, Error>?
    }

    @ObservationIgnored private var requests: [String: Request] = [:]
    private(set) var changes: UInt64 = 0
    func didChange() { changes &+= 1 }

    // One in-memory draft per host, including while visiting another settings pane.
    @ObservationIgnored lazy var library = LibraryModel()
    @ObservationIgnored lazy var mcp = MCPSettingsModel()
    var mcpFocus: String?
    var mcpRenewals = MCPDiscoverySchedule()
    private(set) var focusRequest: (id: String, projectID: String?)?

    func focus(id: String, projectID: String?) { focusRequest = (id, projectID) }
    func clearFocus() { focusRequest = nil }

    func refresh(host: NativeHostStore, target: NativeTarget, provider: String, account: String,
                 full: Bool = false) async throws -> NativeReceipt {
        let key = provider + (full ? "-full" : "-installed")
        let previous = requests[key]
        let same = previous?.target == target && previous?.account == account
        if same, let running = previous?.task { return try await running.value }
        let id = (same ? previous?.id : nil) ?? UUID().uuidString
        let task = Task {
            let deadline = ContinuousClock.now + .seconds(60)
            while true {
                guard ExtensionSettings.current(host) == target,
                      host.snapshot?.providers.contains(where: {
                          $0.id == provider && $0.account == account && $0.state == "connected"
                      }) == true else { throw NativeHostError.stale }
                let receipt = try await host.refreshUsage(target: target, provider: provider, account: account,
                                                          discovery: true, installedOnly: !full, id: id)
                if receipt.status != "pending" || ContinuousClock.now >= deadline { return receipt }
                try await Task.sleep(for: .seconds(1))
            }
        }
        requests[key] = Request(target: target, account: account, id: id, task: task)
        do {
            let receipt = try await task.value
            if requests[key]?.id == id {
                if receipt.status == "pending" { requests[key]?.task = nil }
                else { requests[key] = nil }
            }
            return receipt
        } catch {
            if requests[key]?.id == id { requests[key] = nil }
            throw error
        }
    }
}

struct LibraryCatalog: Decodable, Sendable {
    private(set) var items: [LibraryItem]
    private(set) var cachedIDs = Set<String>()
    let warnings: [String]
    let nativeObservedAt: [String: UInt64]?
    let nativeCursor: String?
    let nativeFullCatalog: [String: Bool]?
    let nativeCatalogObservedAt: [String: UInt64]?
    var nativeDiscovery: [String: String]?
    var nativeRevision: String?
    var fileWarningCount: Int?
    private(set) var observedVersion: LibraryVersion?
    private var observedContext: LibraryContext?
    private var observedProjectID: String?

    enum CodingKeys: String, CodingKey {
        case nativeDiscovery = "native_discovery", nativeRevision = "native_revision"
        case fileWarningCount = "file_warning_count"
        case items, warnings, nativeObservedAt = "native_observed_at", nativeCursor = "native_cursor"
        case nativeFullCatalog = "native_full_catalog", nativeCatalogObservedAt = "native_catalog_observed_at"
    }

    @MainActor static func read(host: NativeHostStore, target: NativeTarget, projectID: String?,
                                scan: Bool = false) async throws -> LibraryCatalog {
        let context = LibraryContext(host)
        for attempt in 0...2 {
            do {
                return try await readPages(host: host, target: target, projectID: projectID, scan: scan, context: context)
            } catch let error as NativeHostError {
                guard attempt < 2, error.code == "stale_target", !Task.isCancelled,
                      context == LibraryContext(host), target == ExtensionSettings.current(host) else { throw error }
            }
        }
        throw NativeHostError.stale
    }

    @MainActor private static func readPages(host: NativeHostStore, target: NativeTarget, projectID: String?,
                                             scan: Bool, context: LibraryContext) async throws -> LibraryCatalog {
        let version = LibraryVersion(host)
        var fileWarningCount: Int?
        var items: [LibraryItem] = []
        var warnings: [String] = []
        var progress: [String: String]?
        var revision: String?
        var observed: [String: UInt64]?
        var fullCatalog: [String: Bool]?
        var catalogObserved: [String: UInt64]?
        var cursor: String?
        var ids = Set<String>()
        var cursors = Set<String>()
        var waitedForProjection = false
        for _ in 0..<256 {
            guard ExtensionSettings.current(host) == target, context == LibraryContext(host) else {
                throw NativeHostError.stale
            }
            let action = LibraryRequest.Action(kind: cursor == nil ? (scan ? .scan : .list) : .page,
                                               projectID: projectID, cursor: cursor)
            let reply: LibraryRequest.Reply
            do {
                reply = try await host.request(
                    "settings", LibraryRequest(target: target, action: action), decodeInBackground: true
                )
            } catch let error as NativeHostError where cursor != nil && error.code == "invalid_state" {
                // A cursor is bound to a single inventory. Never combine
                // pages from two snapshots after a concurrent refresh.
                throw NativeHostError.stale
            }
            // A streaming turn can advance the host cursor while a valid page
            // decodes. Join one pending snapshot per attempt, then enforce all
            // the usual fences. Never wait indefinitely for a quiet stream.
            if !waitedForProjection, host.hasLiveSnapshot, !host.isReady,
               !Task.isCancelled, context == LibraryContext(host) {
                waitedForProjection = true
                await host.refresh()
            }
            if cursor == nil { fileWarningCount = reply.value.fileWarningCount }
            guard !Task.isCancelled, ExtensionSettings.current(host) == target, context == LibraryContext(host),
                  version == LibraryVersion(host) else {
                throw NativeHostError.stale
            }
            guard reply.value.items.allSatisfy({ ids.insert($0.id).inserted }) else { throw NativeHostError.invalidFrame }
            items += reply.value.items
            warnings += reply.value.warnings
            if progress == nil { progress = reply.value.nativeDiscovery }
            if revision == nil { revision = reply.value.nativeRevision }
            if observed == nil { observed = reply.value.nativeObservedAt }
            if fullCatalog == nil { fullCatalog = reply.value.nativeFullCatalog }
            if catalogObserved == nil { catalogObserved = reply.value.nativeCatalogObservedAt }
            cursor = reply.value.nativeCursor
            if let cursor, cursor.isEmpty || !cursors.insert(cursor).inserted { throw NativeHostError.invalidFrame }
            if cursor == nil {
                return LibraryCatalog(items: items, warnings: warnings, nativeObservedAt: observed,
                                      nativeCursor: nil, nativeFullCatalog: fullCatalog,
                                      nativeCatalogObservedAt: catalogObserved,
                                      nativeDiscovery: progress, nativeRevision: revision,
                                      fileWarningCount: fileWarningCount, observedVersion: version,
                                      observedContext: context, observedProjectID: projectID)
            }
        }
        throw NativeHostError.tooLarge
    }

    /// A provider refresh must never run local discovery a second time.
    /// Saved entries are authoritative, including edits, additions and
    /// removals. Only unsaved candidates require the original file scan.
    func updatingNative(from replacement: LibraryCatalog) async -> Self {
        let saved = replacement.items.filter { $0.native == nil }
        let ids = Set(replacement.items.map(\.id))
        let candidates = items.filter { $0.native == nil && !$0.imported && !ids.contains($0.id) }
        let native = replacement.items.filter { $0.native != nil }
        let files = Array(warnings.prefix(max(0, fileWarningCount ?? 0)))
        let notices = files + replacement.warnings.filter { !files.contains($0) }
        return Self(items: saved + candidates + native, warnings: notices,
                    nativeObservedAt: replacement.nativeObservedAt, nativeCursor: nil,
                    nativeFullCatalog: replacement.nativeFullCatalog,
                    nativeCatalogObservedAt: replacement.nativeCatalogObservedAt,
                    nativeDiscovery: replacement.nativeDiscovery, nativeRevision: replacement.nativeRevision,
                    fileWarningCount: files.count, observedVersion: replacement.observedVersion,
                    observedContext: observedContext, observedProjectID: observedProjectID)
    }

    /// Only missing rows from a still incomplete source survive, and only
    /// for display. Never carry a tool between accounts, targets or projects.
    func retainingPending(from previous: LibraryCatalog?, loading: Set<String>) async -> Self {
        guard let previous, let observedContext, previous.observedContext == observedContext,
              observedProjectID == previous.observedProjectID else { return self }
        let incomplete = ["discovering", "slow", "partial", "temporarily_unavailable", "failed"]
        var pending = loading
        for (provider, state) in nativeDiscovery ?? [:] {
            if incomplete.contains(state) { pending.insert(provider) }
            else { pending.remove(provider) }
        }
        guard !pending.isEmpty else { return self }
        var copy = self
        let present = Set(items.map(\.id))
        for item in previous.items where !present.contains(item.id) {
            guard let provider = item.native?.provider, pending.contains(provider) else { continue }
            copy.items.append(item)
            copy.cachedIDs.insert(item.id)
        }
        return copy
    }

    func directoryStatus(provider: String) -> String {
        if nativeDiscovery?[provider] == "partial" { return "Partial directory · Retry to check missing tools" }
        if let observed = nativeCatalogObservedAt?[provider] {
            let date = Date(timeIntervalSince1970: Double(observed) / 1000)
            let label = nativeFullCatalog?[provider] == true ? "Full directory" : "Cached directory"
            return "\(label) · \(date.formatted(date: .abbreviated, time: .shortened))"
        }
        if nativeObservedAt?[provider] != nil { return "Installed and authorized tools" }
        return "Directory not checked"
    }

    /// The composer can display cached items while asking only the selected
    /// provider for its first inventory since host restart.
    @MainActor func discoverIfMissing(host: NativeHostStore, target: NativeTarget, projectID: String?,
                                      provider: String, force: Bool = false) async throws -> LibraryCatalog {
        guard observedProjectID == projectID, observedContext == LibraryContext(host),
              ExtensionSettings.current(host) == target else {
            throw NativeHostError.stale
        }
        guard force || nativeObservedAt?[provider] == nil,
              let info = host.snapshot?.providers.first(where: { $0.id == provider && $0.state == "connected" }),
              let account = info.account, !account.isEmpty else { return self }
        try Task.checkCancellation()
        let receipt = try? await host.toolDiscovery.refresh(host: host, target: target, provider: provider,
                                                            account: account)
        guard observedProjectID == projectID, observedContext == LibraryContext(host),
              ExtensionSettings.current(host) == target else {
            throw NativeHostError.stale
        }
        if receipt?.status == "saved" {
            return try await Self.read(host: host, target: target, projectID: projectID)
        }
        let name = LibraryAudience.label(provider)
        let note = receipt?.status == "pending" ? "\(name) discovery is pending. Refresh to check again." :
            "\(name) discovery failed. Retry in Tool library."
        return Self(items: items, warnings: warnings + [note], nativeObservedAt: nativeObservedAt,
                    nativeCursor: nil, nativeFullCatalog: nativeFullCatalog,
                    nativeCatalogObservedAt: nativeCatalogObservedAt,
                    observedContext: observedContext, observedProjectID: projectID)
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
    private(set) var scanning = false
    private(set) var loadingProviders = Set<String>()
    private(set) var statuses: [String: String] = [:]
    private(set) var refreshingDirectory = false
    var refreshing: Bool { !loadingProviders.isEmpty }
    var discoverySummary: String? {
        let lines = statuses.keys.sorted().compactMap { key -> String? in
            guard let status = statuses[key], !["connected", "available"].contains(status),
                  loadingProviders.contains(key) || ["slow", "failed", "partial", "needs_authentication"].contains(status)
            else { return nil }
            return LibraryAudience.label(key) + " · " + LibraryProgress.label(status)
        }
        return lines.isEmpty ? nil : lines.joined(separator: "   ")
    }
    private var scanID = UUID()
    private var readID = UUID()
    private var progressTask: Task<Void, Never>?
    private(set) var held: [String: LibraryHeldSelection] = [:]
    private(set) var expanded = Set<String>()
    var accessExpanded = Set<String>()
    var reviewExpanded = Set<String>()
    var anchor: String?
    var reviewAnchor: String?
    // Keep the reviewed IDs in the same order while provider results arrive.
    private var reviewOrder: [String] = []
    var pendingFocus: String?
    var revealID: String?
    private(set) var lastChange: UInt64 = 0
    private var version: LibraryVersion?
    private var staleScan = false
    @ObservationIgnored private var drafts: [String?: LibraryDraft] = [:]
    @ObservationIgnored private var restoredItems: [String: LibraryItem] = [:]

    func reveal(_ item: LibraryItem) {
        expanded.insert(item.id)
        source = ""
        query = item.name
        filters = LibraryFilters(provider: item.native?.provider ?? "", type: item.typeLabel, origin: .native)
        Task {
            await waitForResults()
            guard query == item.name, let row = index.positions[item.id],
                  let position = matches.rows.firstIndex(of: row) else { return }
            page = position / LibraryResults.pageSize
            anchor = item.id
            revealID = item.id
        }
    }

    func toggleDetails(_ item: LibraryItem) {
        if !expanded.insert(item.id).inserted { expanded.remove(item.id) }
    }

    func displaysLive(_ host: NativeHostStore) -> Bool {
        target != nil && context == LibraryContext(host) && target == ExtensionSettings.liveTarget(host)
    }

    func current(_ host: NativeHostStore) -> Bool {
        !scanning && target != nil && target == ExtensionSettings.current(host)
            && context == LibraryContext(host) && version == LibraryVersion(host)
    }

    func item(id: String) -> LibraryItem? {
        guard let row = index.positions[id] else { return nil }
        return catalog?.items[row]
    }
    var query = "" { didSet { if oldValue != query { updateResults() } } }
    var source = "" { didSet { if oldValue != source { updateResults() } } }
    var filters = LibraryFilters() { didSet { if oldValue != filters { updateResults() } } }
    private(set) var index = LibraryIndex()
    private(set) var matches = LibraryResults()
    private(set) var searching = false
    private var searchTask: Task<Void, Never>?
    var page = 0
    func movePage(_ offset: Int) {
        guard (0..<matches.pages).contains(page + offset) else { return }
        page += offset
        anchor = pageItems.first?.id
    }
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
        guard let items = catalog?.items else { return [] }
        return matches.rows.sorted().map { items[$0] }
    }

    var pageItems: [LibraryItem] {
        guard let items = catalog?.items else { return [] }
        return matches.page(page).map { items[$0] }
    }

    private func updateResults() {
        searchTask?.cancel()
        searchTask = nil
        page = 0
        anchor = nil
        searching = false
        if catalog == nil { matches = LibraryResults() }
        guard let items = catalog?.items else { return }
        if items.count <= 256 {
            matches = LibraryResults.search(items, source: source, query: query, filters: filters)
            return
        }
        searching = true
        searchTask = Task { [weak self, source, query, filters] in
            let results = await LibraryResults.backgroundSearch(items, source: source, query: query, filters: filters)
            guard !Task.isCancelled else { return }
            self?.matches = results
            self?.searching = false
        }
    }

    func waitForResults() async { await searchTask?.value }

    /// A matching name is a navigation hint only. Access, assignments and
    /// credentials remain independent even when the two names coincide.
    func nativeMatch(for local: LibraryItem) -> LibraryItem? {
        guard local.native == nil else { return nil }
        // An unimported file only appears in the initial scan. When native
        // discovery finishes later, its counterpart can be on any page.
        let key = LibraryIndex.Name(provider: local.source, kind: local.kind, name: local.name)
        guard let rows = index.nativeNames[key], rows.count == 1,
              let match = catalog?.items[rows[0]], catalog?.cachedIDs.contains(match.id) == false,
              local.nativeHint == nil || local.nativeHint == match.id else { return nil }
        return match
    }

    var review: [(item: LibraryItem, choice: LibraryChoice)] {
        guard let items = catalog?.items, !selected.isEmpty else { return [] }
        let rows = reviewOrder.isEmpty ? selected.keys.compactMap { index.positions[$0] }.sorted()
            : reviewOrder.compactMap { index.positions[$0] }
        return rows.compactMap { row in
            let item = items[row]
            guard catalog?.cachedIDs.contains(item.id) == false, held[item.id] == nil, let audience = selected[item.id] else { return nil }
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
        var notice = "Full access allows shared tool calls after validation. Read only blocks them. Provider and organization rules still apply."
        if servers.contains(where: { $0.item.isLocal }) {
            notice += " Local commands need Full access."
        }
        if servers.contains(where: { !$0.item.isLocal }) {
            notice += " Workspace edit requires approval for each HTTP call."
        }
        return notice
    }

    var selectionLimit: String? {
        let entries = review
        let saved = index.savedFiles
        if saved + entries.filter({ $0.item.native == nil && !$0.item.imported }).count > 128 {
            return "A workspace can hold 128 tools. Select fewer items or remove an existing copy."
        }
        if entries.filter({ $0.item.native != nil }).count > 2048 {
            return "Review up to 2,048 provider items at a time."
        }
        return nil
    }

    var conflicts: [String: String] {
        let entries = review
        let destinations = Dictionary(uniqueKeysWithValues: entries.compactMap { item, choice in
            choice.enabled ? (item.id, Set(choice.providers)) : nil
        })
        var reasons = [String: String]()
        for (item, choice) in entries {
            if item.compatible.isEmpty {
                reasons[item.id] = "Review \(item.name) or remove its saved assignment."
            } else if choice.providers.isEmpty || choice.roles.isEmpty {
                reasons[item.id] = "Choose a compatible destination and a role for \(item.name)."
            } else if choice.enabled {
                for id in item.conflicts where id != item.id {
                    if let other = destinations[id], !other.isDisjoint(with: choice.providers) {
                        let message = "Choose one copy of \(item.name) per destination."
                        reasons[id] = message
                        reasons[item.id] = message
                    }
                }
            }
        }
        return reasons
    }

    var issue: String? {
        if let selectionLimit { return selectionLimit }
        let reasons = conflicts
        return review.lazy.compactMap { reasons[$0.item.id] }.first
    }

    var pendingApproval: LibraryItem? {
        review.first { item, choice in
            choice.enabled && ((item.requiresApproval && !choice.approveEnvironment)
                || (item.envFile != nil && choice.approveEnvFile == nil))
        }?.item
    }

    var canApply: Bool {
        reviewing && !busy && !scanning && target != nil && !review.isEmpty && issue == nil && pendingApproval == nil
    }

    func select(_ item: LibraryItem, _ value: Bool) {
        guard !reviewing, !busy, !value || item.imported || !item.compatible.isEmpty else { return }
        if value {
            guard catalog?.cachedIDs.contains(item.id) == false, selected[item.id] == nil,
                  self.item(id: item.id)?.change(from: item) == nil, index.positions[item.id] != nil else { return }
            selected[item.id] = initialAudience(for: item)
        } else {
            discard(item.id)
        }
        error = nil
        result = nil
    }

    func discard(_ id: String) {
        selected[id] = nil
        held[id] = nil
        clearConsent(id)
    }

    private func clearConsent(_ id: String) {
        approvals.remove(id)
        fileApprovals.remove(id)
        startup.remove(id)
        exclusions.remove(id)
    }

    func canReviewHeld(_ id: String) -> Bool {
        guard !busy, catalog?.cachedIDs.contains(id) == false, let context, let pending = held[id], let item = item(id: id), !item.compatible.isEmpty,
              let intended = selected[id], !pending.excluding || item.native?.excludable == true else { return false }
        let providers = pending.original.native.map { [$0.provider] } ?? intended.choice(for: pending.original).providers
        return !providers.contains { context.waitingForAccount($0, from: pending.binding) }
    }

    func includeForReview(_ id: String) {
        guard canReviewHeld(id), let pending = held[id] else { return }
        held[id] = nil
        if held.isEmpty { discoveryNotice = nil }
        if pending.excluding { exclusions.insert(id) }
        if reviewing { reviewAnchor = id }
    }

    private func initialAudience(for item: LibraryItem) -> LibraryAudience {
        if item.imported || (item.native != nil && (item.enabled || item.exclusionRequested)) {
            return LibraryAudience(destinations: Set(item.providers), recipients: Set(item.roles),
                                   conversationID: item.conversationID)
        }
        return audience
    }

    func selectAll() { selectMatches(compatibleOnly: false) }

    func selectCompatible() { selectMatches(compatibleOnly: true) }

    private func selectMatches(compatibleOnly: Bool) {
        guard let items = catalog?.items, !reviewing, !busy, !searching else { return }
        var updated = selected
        var nativeCount = review.filter { $0.item.native != nil }.count
        for row in matches.selectable {
            let item = items[row]
            guard catalog?.cachedIDs.contains(item.id) == false else { continue }
            guard selected[item.id] == nil else {
                if held[item.id] != nil && target != nil && !scanning &&
                    (!compatibleOnly || !audience.destinations.isDisjoint(with: item.compatible)) {
                    includeForReview(item.id)
                }
                continue
            }
            if compatibleOnly && (item.imported || audience.destinations.isDisjoint(with: item.compatible)) { continue }
            if item.native != nil { nativeCount += 1 }
            guard nativeCount <= 2048 else {
                error = "More than 2,048 provider tools match. Narrow the search or select one page at a time."
                return
            }
            updated[item.id] = initialAudience(for: item)
        }
        error = nil
        result = nil
        selected = updated
    }

    func showsCheckmark(_ item: LibraryItem) -> Bool {
        item.alreadyAvailable && selected[item.id] == nil && !(filters.activation == .assigned && item.imported)
    }

    func canSelect(_ item: LibraryItem) -> Bool {
        selected[item.id] != nil || (!showsCheckmark(item) && catalog?.cachedIDs.contains(item.id) == false &&
            (item.imported || !item.compatible.isEmpty))
    }

    var selectablePage: [LibraryItem] { pageItems.filter(canSelect) }

    func selectPage(_ value: Bool = true) {
        guard !reviewing, !busy, !searching else { return }
        for item in selectablePage where (selected[item.id] != nil) != value { select(item, value) }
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
            let previous = audience
            audience = value
            for id in selected.keys {
                guard var next = selected[id], held[id] == nil else { continue }
                if value.destinations != previous.destinations { next.destinations = value.destinations }
                if value.recipients != previous.recipients { next.recipients = value.recipients }
                if value.conversationID != previous.conversationID { next.conversationID = value.conversationID }
                if selected[id] != next {
                    selected[id] = next
                    approvals.remove(id)
                    fileApprovals.remove(id)
                }
            }
        }
    }

    func beginReview(of item: LibraryItem? = nil) {
        guard !busy, !reviewing else { return }
        if let item {
            guard (selected.isEmpty || (selected.count == 1 && selected[item.id] != nil)), !item.compatible.isEmpty else { return }
            select(item, true)
        }
        guard !review.isEmpty else { return }
        directReview = item != nil
        reviewOrder = selected.keys.sorted { (index.positions[$0] ?? .max) < (index.positions[$1] ?? .max) }
        approvals = []
        fileApprovals = []
        exclusions.formUnion(review.map(\.item).filter(\.exclusionRequested).map(\.id))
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
        if clear {
            selected = [:]
            held = [:]
            discoveryNotice = nil
        }
        reviewAnchor = nil
        reviewOrder = []
        reviewExpanded.removeAll()
        directReview = false
        reviewing = false
        removing = nil
        removingSelection = false
    }

    /// A scan replaces the rendered catalog only once its index and filtered
    /// results are ready. Nothing snapshots the user's edits across an await.
    func scan(host: NativeHostStore, project: String? = nil, saved: String? = nil,
              serviceNotice: String? = nil, approved: [String: String] = [:]) async {
        guard !busy || saved != nil else { return }
        let id = UUID()
        let previous = target
        let previousContext = context
        scanID = id
        readID = id
        progressTask?.cancel()
        loadingProviders.removeAll()
        refreshingDirectory = false
        scanning = true
        error = nil
        result = serviceNotice ?? saved
        staleScan = false
        if project != projectID { switchProject(to: project) }
        if pendingFocus != nil && !reviewing && removals.isEmpty {
            source = ""
            query = ""
            filters = LibraryFilters()
        }
        defer { if scanID == id { scanning = false } }
        guard let expected = ExtensionSettings.current(host) else {
            invalidateConnection()
            return
        }
        if let owner = context?.target, owner.homeID != expected.homeID {
            drafts.removeAll()
            resetScope()
        }
        let scope = LibraryContext(host)
        do {
            var snapshot = try await LibraryCatalog.read(host: host, target: expected, projectID: project, scan: true)
            guard scanID == id else { return }
            // A saved choice authorizes the exact source and revision only.
            // Never forward consent to another service seen on the rescan.
            if !approved.isEmpty, previous == expected, previousContext == scope {
                let ids = snapshot.items.filter { approved[$0.id] == $0.revision && $0.native == nil }.map(\.id)
                let update = await LibraryBindings.changed(host: host, target: expected, projectID: project,
                                                           ids: ids, items: snapshot.items)
                guard scanID == id else { return }
                if let notice = update.notice { result = [result, notice].compactMap { $0 }.joined(separator: " ") }
                if update.needsRefresh {
                    snapshot = try await LibraryCatalog.read(host: host, target: expected, projectID: project, scan: true)
                }
            }
            guard scanID == id else { return }
            try await install(snapshot, host: host, scope: scope, read: id)
        } catch {
            guard scanID == id else { return }
            invalidateConnection()
            staleScan = (error as? NativeHostError)?.code == "stale_target"
            self.error = error as? NativeHostError == .tooLarge
                ? "The tool inventory exceeded the transfer limit. Refresh discovery to try again."
                : "Couldn’t verify the latest tools. Rescan before applying changes."
        }
    }

    private func switchProject(to project: String?) {
        if let context {
            var originals = restoredItems
            for id in selected.keys {
                if let item = item(id: id) { originals[id] = item }
            }
            drafts[projectID] = LibraryDraft(
                context: context, originals: originals, selected: selected, held: held,
                audience: audience, query: query, source: source, filters: filters,
                expanded: expanded, accessExpanded: accessExpanded, reviewExpanded: reviewExpanded,
                exclusions: exclusions, anchor: anchor, reviewAnchor: reviewAnchor, reviewOrder: reviewOrder, page: page,
                reviewing: reviewing, directReview: directReview
            )
        }
        resetScope()
        projectID = project
        guard let draft = drafts.removeValue(forKey: project) else { return }
        context = draft.context
        restoredItems = draft.originals
        selected = draft.selected
        held = draft.held
        audience = draft.audience
        query = draft.query
        source = draft.source
        filters = draft.filters
        expanded = draft.expanded
        accessExpanded = draft.accessExpanded
        reviewExpanded = draft.reviewExpanded
        exclusions = draft.exclusions
        anchor = draft.anchor
        reviewAnchor = draft.reviewAnchor
        reviewOrder = draft.reviewOrder
        page = draft.page
        reviewing = draft.reviewing
        directReview = draft.directReview
    }

    private func resetScope() {
        restoredItems.removeAll()
        back(clear: true)
        invalidateConnection()
        context = nil
        catalog = nil
        updateResults()
        index = LibraryIndex()
        statuses.removeAll()
        expanded.removeAll()
        accessExpanded.removeAll()
        discoveryNotice = nil
        source = ""
        query = ""
        filters = LibraryFilters()
        audience = LibraryAudience()
    }

    private func invalidateConnection() {
        // Keep intentions, never permissions to send secrets or start a service.
        target = nil
        approvals.removeAll()
        fileApprovals.removeAll()
        startup.removeAll()
    }

    private func install(_ incoming: LibraryCatalog, host: NativeHostStore, scope: LibraryContext, read: UUID) async throws {
        let pending = loadingProviders.filter { statuses[$0] != "available" && statuses[$0] != "connected" }
        let snapshot = await incoming.retainingPending(from: catalog, loading: pending)
        let currentIndex = await LibraryIndex.build(snapshot.items)
        var results: LibraryResults
        while true {
            let search = query
            let activeFilters = filters
            let selectedSource = source
            results = await LibraryResults.backgroundSearch(snapshot.items, source: selectedSource,
                                                           query: search, filters: activeFilters,
                                                           previous: context == scope && !searching ? catalog : nil,
                                                           order: matches.rows)
            guard readID == read, !Task.isCancelled, scope == LibraryContext(host),
                  let expected = scope.target, expected == ExtensionSettings.current(host) else {
                throw NativeHostError.stale
            }
            if query == search && activeFilters == filters && source == selectedSource { break }
        }
        searchTask?.cancel()
        searching = false
        let top = anchor
        if let old = context {
            reconcile(snapshot, currentIndex, previous: old, scope: scope)
        }
        context = scope
        target = scope.target
        version = snapshot.observedVersion
        restoredItems.removeAll()
        index = currentIndex
        catalog = snapshot
        matches = results
        if let progress = snapshot.nativeDiscovery { statuses = progress }
        if held.isEmpty && !selected.isEmpty { discoveryNotice = nil }
        if let id = pendingFocus, let row = index.positions[id], !reviewing, removals.isEmpty {
            pendingFocus = nil
            expanded.insert(id)
            if let position = results.rows.firstIndex(of: row) {
                page = position / LibraryResults.pageSize
                anchor = id
                revealID = id
                return
            }
        }
        if let top, let row = index.positions[top], let position = results.rows.firstIndex(of: row) {
            page = position / LibraryResults.pageSize
        } else {
            page = min(page, max(0, results.pages - 1))
            anchor = nil
        }
    }

    private func reconcile(_ snapshot: LibraryCatalog, _ fresh: LibraryIndex,
                           previous: LibraryContext, scope: LibraryContext) {
        if target != scope.target {
            approvals.removeAll()
            fileApprovals.removeAll()
            startup.removeAll()
        }
        func replacement(_ id: String) -> LibraryItem? { fresh.positions[id].map { snapshot.items[$0] } }
        if let removing, replacement(removing.id)?.change(from: removing) != nil || replacement(removing.id) == nil {
            self.removing = nil
            error = "The assignment changed. Review it again before removal."
        }
        for (id, intended) in selected {
            guard let original = held[id]?.original ?? restoredItems[id] ?? item(id: id) else { continue }
            let binding = held[id]?.binding ?? previous
            let affected = original.native.map { [$0.provider] } ?? intended.choice(for: original).providers
            let waiting = affected.contains { scope.waitingForAccount($0, from: binding) }
            let accountChanged = affected.contains { scope.accountChanged($0, from: binding) }
            if accountChanged, let provider = original.native?.provider, scope.verified(provider) {
                discard(id)
                discoveryNotice = "The provider account changed. Select its tools again for this account."
                continue
            }
            // A saved rule can precede provider discovery after a restart.
            // Keep the last verified row and binding through every placeholder.
            let current = snapshot.cachedIDs.contains(id) ? nil : replacement(id)
            let verifying = current?.native != nil && (current?.savedOnly == true || current?.native?.preview == true)
            if let pending = held[id] {
                if pending.interrupted && !waiting && accountChanged {
                    held[id] = LibraryHeldSelection(item: original, binding: binding,
                                                    reason: "A destination account changed.", excluding: pending.excluding)
                    continue
                }
                guard pending.interrupted, !waiting, !accountChanged, !verifying, let new = current else { continue }
                if let reason = new.change(from: original) {
                    held[id] = LibraryHeldSelection(item: original, binding: binding, reason: reason, excluding: pending.excluding)
                } else {
                    held[id] = nil
                    if pending.excluding { exclusions.insert(id) }
                }
                continue
            }
            let reason: String?
            if waiting { reason = "Waiting for account verification." }
            else if accountChanged { reason = "A destination account changed." }
            else if verifying { reason = "Waiting for provider verification." }
            else if let current { reason = current.change(from: original) }
            else { reason = "Not in the latest inventory. Retry this source." }
            if let reason {
                let unavailable = current == nil || verifying
                held[id] = LibraryHeldSelection(item: original, binding: binding, reason: reason,
                                               excluding: exclusions.contains(id) || (!reviewing && original.exclusionRequested),
                                               interrupted: waiting || (!accountChanged && unavailable))
                clearConsent(id)
                discoveryNotice = "Tool access changed. Check the items set aside for review."
            }
        }
        if selected.isEmpty && reviewing { back() }
        if removingSelection && removals.isEmpty { removingSelection = false }
    }

    /// Provider tasks publish independently. A lightweight progress probe lets
    /// provisional rows appear while a slow provider is still enumerating.
    func discover(host: NativeHostStore, force: Bool, provider: String? = nil, full: Bool = false) async {
        guard !busy, !scanning, let expected = target, expected == ExtensionSettings.current(host),
              context == LibraryContext(host) else { return }
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let id = scanID
        var jobs = [Task<Void, Never>]()
        for info in host.snapshot?.providers ?? [] where provider == nil || info.id == provider {
            guard info.state == "connected", let account = info.account, !account.isEmpty else {
                statuses[info.id] = ["needs_authentication", "signed_out"].contains(info.state)
                    ? "needs_authentication" : "temporarily_unavailable"
                continue
            }
            if !force, let observed = catalog?.nativeObservedAt?[info.id],
               observed <= now && now - observed < 300_000 { continue }
            guard loadingProviders.insert(info.id).inserted else { continue }
            statuses[info.id] = "discovering"
            if full { refreshingDirectory = true }
            jobs.append(Task {
                let receipt = try? await host.toolDiscovery.refresh(host: host, target: expected, provider: info.id,
                                                                    account: account, full: full)
                guard scanID == id else { return }
                defer {
                    loadingProviders.remove(info.id)
                    if full { refreshingDirectory = false }
                    if !refreshing { progressTask?.cancel(); progressTask = nil }
                }
                if receipt?.status == "saved" {
                    statuses[info.id] = "available"
                    await refreshNative(host: host)
                } else {
                    statuses[info.id] = receipt?.status == "pending" ? "slow" : "failed"
                    if catalog?.nativeRevision != nil { await refreshNative(host: host) }
                }
            })
        }
        guard !jobs.isEmpty else { return }
        if progressTask == nil || progressTask?.isCancelled == true {
            progressTask = Task {
                while !Task.isCancelled && scanID == id && refreshing {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let progress = try? await LibraryProgress.read(host: host, target: expected),
                          !Task.isCancelled, scanID == id, refreshing else { continue }
                    if statuses != progress.nativeDiscovery { statuses = progress.nativeDiscovery }
                    if catalog?.nativeRevision != progress.nativeRevision { await refreshNative(host: host) }
                }
            }
        }
        for job in jobs { await job.value }
    }

    /// While visible, refresh expiring provider inventories and lightweight
    /// runtime evidence not accompanied by a workspace projection change.
    func checkForChanges(host: NativeHostStore) async {
        guard !busy, !scanning, !refreshing, let expected = ExtensionSettings.current(host) else { return }
        if staleScan {
            await scan(host: host, project: projectID)
            return
        }
        guard target == expected, context == LibraryContext(host) else { return }
        let id = scanID
        if !current(host) {
            await refreshNative(host: host)
        } else if let revision = catalog?.nativeRevision,
                  let progress = try? await LibraryProgress.read(host: host, target: expected),
                  id == scanID, progress.nativeRevision != revision {
            await refreshNative(host: host)
        }
        guard !Task.isCancelled, id == scanID, !refreshing else { return }
        await discover(host: host, force: false)
    }

    func refreshNative(host: NativeHostStore) async {
        guard !busy, !scanning, let expected = target, expected == ExtensionSettings.current(host),
              let context, context == LibraryContext(host), let current = catalog else { return }
        if version?.application != host.snapshot?.applicationRevision {
            await scan(host: host, project: projectID)
            return
        }
        let id = UUID()
        readID = id
        do {
            let replacement = try await LibraryCatalog.read(host: host, target: expected, projectID: projectID)
            guard readID == id, !busy else { return }
            let updated = await current.updatingNative(from: replacement)
            try await install(updated, host: host, scope: context, read: id)
        } catch {
            guard readID == id, !Task.isCancelled else { return }
            discoveryNotice = "Couldn’t update provider tools. Refresh to check access again."
        }
    }

    func notifyChange(_ host: NativeHostStore) {
        host.toolDiscovery.didChange()
        lastChange = host.toolDiscovery.changes
    }

    func apply(host: NativeHostStore) async {
        guard canApply else { return }
        let count = review.count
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

    /// Only dismiss a single-tool inspector when a confirmed removal and a
    /// fresh scan agree. A discoverable tool still has live details to show.
    @discardableResult
    func remove(host: NativeHostStore) async -> String? {
        let detail = removing?.id
        let entries = removals.filter(\.imported)
        guard !entries.isEmpty else { return nil }
        if entries.filter({ $0.native != nil }).count > 2048 {
            back()
            error = "Remove up to 2,048 provider assignments at a time."
            return nil
        }
        let saved = await save(entries.map { ($0, disabledChoice($0)) }, host: host, remove: true,
                   message: entries.count == 1 ? "Removed \(entries[0].name) from Multplx." : "Removed \(entries.count) assignments.")
        guard saved, let detail, current(host), catalog != nil, item(id: detail) == nil else { return nil }
        return detail
    }

    @discardableResult
    private func save(_ entries: [(item: LibraryItem, choice: LibraryChoice)], host: NativeHostStore,
                      remove: Bool = false, message: String) async -> Bool {
        guard !busy, let target, let binding = context, !entries.isEmpty, displaysLive(host),
              entries.allSatisfy({ catalog?.cachedIDs.contains($0.item.id) == false &&
                  item(id: $0.item.id)?.change(from: $0.item) == nil && held[$0.item.id] == nil &&
                  item(id: $0.item.id)?.revision == $0.choice.revision }) else { return false }
        let id = scanID
        readID = UUID()
        busy = true
        var confirmed = 0
        defer {
            busy = false
            if confirmed > 0 { notifyChange(host) }
        }
        guard await host.readySnapshot(for: target) != nil, scanID == id, current(host),
              !reviewing || entries.map(\.choice) == review.map(\.choice) else {
            error = "The workspace changed. Check the selection and try again."
            return false
        }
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
            guard scanID == id else { return false }
            let approved = Dictionary(uniqueKeysWithValues: local.filter(\.approveEnvironment).map { ($0.id, $0.revision) })
            for entry in entries { discard(entry.item.id) }
            back()
            await scan(host: host, project: projectID, saved: notices.joined(separator: " "), approved: approved)
            return context == binding && error == nil
        } catch {
            guard scanID == id else { return false }
            busy = false
            if confirmed == 0, error as? NativeHostError == .tooLarge {
                back()
                self.error = "The change exceeds the 1 MB request limit. Review fewer tools at once."
                return false
            }
            for (item, _) in entries where selected[item.id] != nil {
                held[item.id] = LibraryHeldSelection(item: item, binding: binding,
                                                     reason: "Save unconfirmed. Check the latest assignment.",
                                                     excluding: exclusions.contains(item.id))
            }
            directReview = false
            back()
            invalidateConnection()
            result = nil
            let progress = confirmed == 0 ? "" : "\(confirmed) of \(entries.count) changes confirmed. "
            if error as? NativeHostError == .tooLarge {
                self.error = progress + "The change exceeds the 1 MB request limit. Rescan and review fewer tools at once."
            } else if let hostError = error as? NativeHostError, hostError.code == "invalid_state" {
                self.error = progress + "The source or assignment changed. Rescan before trying again."
            } else {
                self.error = progress + "Change unconfirmed. Rescan to check what was saved."
            }
            return false
        }
    }
}
