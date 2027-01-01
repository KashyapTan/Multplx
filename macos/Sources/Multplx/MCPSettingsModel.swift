import Foundation
import Observation

struct MCPDraft {
    struct Argument: Identifiable {
        let id = UUID()
        var value: String
        init(_ value: String = "") { self.value = value }
    }

    var name = ""
    var remote = true
    var address = ""
    var command = ""
    var arguments: [Argument] = []
    var targets = Set(ChatHarness.allCases)
    var enableCodex = false
    var workspaceSettings = false
    var cwd = ""
    var environment = ""
    var audience = LibraryAudience()
    var autostart = false
    var editing: MCPInventory.Server?
    var enableLocal = false

    var usesLibrary: Bool { !remote && !workspaceSettings }

    var providers: [ChatHarness] { ChatHarness.allCases.filter { targets.contains($0) } }

    static func identifier(_ value: String) -> Bool {
        guard (1...128).contains(value.utf8.count), value != ".", value != "..",
              value.utf8.allSatisfy({ byte in
                  switch byte {
                  case 45, 46, 48...57, 65...90, 95, 97...122: true
                  default: false
                  }
              }) else { return false }
        let lower = value.lowercased()
        return !["sk-", "ghp_", "github_pat_", "xoxb-", "xoxp-", "akia", "eyj"].contains(where: lower.hasPrefix)
    }

    struct Server: Encodable, Sendable {
        let name, transport: String
        let targets: [String]
        let url, command: String?
        let args: [String]?
        let enableCodex: Bool?
    }

    func request(existing names: [String]) throws -> Server {
        func key(_ value: String) -> String { value.lowercased().replacingOccurrences(of: "-", with: "_") }
        guard name.wholeMatch(of: #/[a-zA-Z0-9_-]{1,64}/#) != nil, Self.identifier(name),
              !["multplx_status", "__proto__", "prototype", "constructor"].contains(key(name)) else {
            throw WorkspaceFailure("Choose an unreserved name with 1–64 ASCII letters, numbers, hyphens or underscores.")
        }
        guard !names.contains(where: { key($0) == key(name) }) else {
            throw WorkspaceFailure("A server already uses this name. Choose a different one.")
        }
        guard !targets.isEmpty else { throw WorkspaceFailure("Choose at least one provider.") }
        let args = arguments.map(\.value)
        if remote {
            guard address.utf8.count <= 2048, let url = URLComponents(string: address, encodingInvalidCharacters: false),
                  let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil, url.scheme == "https" ||
                    (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)) else {
                throw WorkspaceFailure("Enter an HTTPS URL without credentials, a query or a fragment. Localhost also supports HTTP.")
            }
        } else {
            guard command.hasPrefix("/"), command.utf8.count <= 1024 else {
                throw WorkspaceFailure("Choose an executable by absolute path. Add each argument separately.")
            }
            guard args.count <= 64, ([command] + args).allSatisfy({ value in
                !value.isEmpty && value.utf8.count <= 4096 && value.rangeOfCharacter(from: .controlCharacters) == nil
                    && !value.hasPrefix("~/") && !value.contains("$") && !value.contains("`")
            }) else {
                throw WorkspaceFailure("Use up to 64 literal arguments without empty values, expansions or control characters.")
            }
        }
        let server = Server(name: name, transport: remote ? "http" : "stdio",
            targets: providers.map(\.rawValue), url: remote ? address : nil,
            command: remote ? nil : command, args: remote ? nil : args,
            enableCodex: enableCodex && targets.contains(.codex) ? true : nil)
        guard try JSONEncoder().encode(server).count <= 65_536 else { throw WorkspaceFailure("Shorten the server arguments and try again.") }
        return server
    }
}

@MainActor @Observable final class MCPSettingsModel {
    enum Screen {
        case list, add, confirmAdd(MCPDraft), confirmLocal(MCPLocalReview)
        case remove(MCPInventory.Server), changeCodex(MCPInventory.Server, MCPInventory.Review?)
    }

    private(set) var target: NativeTarget?
    private(set) var inventory: MCPInventory?
    private var pendingReview: UUID?
    private var saving = false
    var busy: Bool { saving || pendingReview != nil }
    private(set) var error: String?
    private(set) var result: String?
    private(set) var screen = Screen.list
    var approveEnvironment = false
    var draft = MCPDraft() {
        didSet {
            // An error or a late preview applies only to the fields reviewed.
            guard case .add = screen else { return }
            pendingReview = nil
            approveEnvironment = false
            error = nil
        }
    }
    private(set) var suspendedDraft: MCPDraft?
    var search = ""
    var filters = MCPFilters()
    private(set) var waitingForCursor = false
    var expandedID: String?
    private(set) var index: MCPIndex?
    private(set) var scope: MCPScope?
    private(set) var loading = false
    private(set) var discovering = Set<String>()
    private(set) var discoveryFailures = Set<String>()
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var explicitPending = false
    @ObservationIgnored var active = true
    @ObservationIgnored var milliseconds: () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) }

    var expanded: Int? {
        get { index?.rows.firstIndex { $0.id == expandedID } }
        set {
            guard let rows = index?.rows, let newValue, rows.indices.contains(newValue) else {
                expandedID = nil
                return
            }
            expandedID = rows[newValue].id
        }
    }

    var visibleRows: [MCPServerRow] {
        guard let rows = index?.rows else { return [] }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if filters.count == 0 && query.isEmpty { return rows }
        return rows.filter { filters.includes($0) && $0.matches(query) }
    }

    var browsing: Bool {
        if case .list = screen { return !busy }
        return false
    }

    func editable(_ host: NativeHostStore) -> Bool {
        !busy && inventory != nil && target != nil && target == ExtensionSettings.liveTarget(host)
            && scope?.library == LibraryContext(host)
    }

    private func readyTarget(_ host: NativeHostStore) async throws -> NativeTarget {
        guard let target, let binding = scope?.library, binding == LibraryContext(host),
              await host.readySnapshot(for: target) != nil, binding == LibraryContext(host),
              target == ExtensionSettings.current(host), target == self.target else {
            throw NativeHostError.stale
        }
        return target
    }

    enum ReviewAction {
        case edit(MCPInventory.Server), changeCodex(MCPInventory.Server), local
    }

    // Reserve the click before yielding to the main actor. Closing or replacing
    // the pane must also retire a review whose task has not started yet.
    @discardableResult
    func enqueueReview(_ action: ReviewAction, host: NativeHostStore) -> Task<Void, Never>? {
        guard !busy else { return nil }
        let id = UUID()
        let context = LibraryContext(host)
        pendingReview = id
        return Task {
            guard pendingReview == id else { return }
            pendingReview = nil
            guard !Task.isCancelled, context == LibraryContext(host) else { return }
            switch action {
            case .edit(let server): await edit(server, host: host)
            case .changeCodex(let server): await reviewCodex(server, host: host)
            case .local: await reviewLocal(host: host)
            }
        }
    }

    // A preview can finish after the pane has reopened or a newer read has started.
    // Let the exchange drain. Only its original intent may present a result or error.
    private func readForReview<Value>(host: NativeHostStore,
                                      read: @MainActor (NativeTarget) async throws -> Value,
                                      present: (Value) -> Void) async {
        let id = UUID()
        let context = LibraryContext(host)
        pendingReview = id
        defer { if pendingReview == id { pendingReview = nil } }
        error = nil
        func current() -> Bool {
            pendingReview == id && !Task.isCancelled && context == LibraryContext(host)
        }
        do {
            let target = try await readyTarget(host)
            guard current() else { return }
            let value = try await read(target)
            guard current() else { return }
            present(value)
        } catch {
            guard current() else { return }
            self.error = ExtensionSettings.message(error, writing: false)
        }
    }

    // Preserve input on closing Settings, never an armed confirmation.
    func close() {
        active = false
        expandedID = nil
        guard !saving else { return }
        pendingReview = nil
        switch screen {
        case .confirmAdd, .confirmLocal: show(.add)
        case .changeCodex, .remove: show(.list)
        case .add, .list: break
        }
    }

    // A Settings search result may point at a list control while the editor
    // is mounted. Preserve the fields, never consent or a pending action.
    func revealList() {
        guard !saving else { return }
        pendingReview = nil
        switch screen {
        case .add, .confirmAdd, .confirmLocal: suspendedDraft = draft
        case .list: return
        case .changeCodex, .remove: break
        }
        show(.list)
    }

    func show(_ screen: Screen) {
        guard !saving else { return }
        pendingReview = nil
        if case .add = screen, case .list = self.screen, let suspendedDraft {
            draft = suspendedDraft
            self.suspendedDraft = nil
        }
        self.screen = screen
        approveEnvironment = false
        error = nil
        result = nil
        if case .list = screen { draft = MCPDraft() }
    }

    func edit(_ server: MCPInventory.Server, host: NativeHostStore) async {
        guard browsing, server.canEdit, editable(host),
              inventory?.servers.contains(server) == true else { return }
        guard suspendedDraft == nil else {
            error = "Resume or cancel your server draft before editing another server."
            return
        }
        result = nil
        await readForReview(host: host) { target in
            guard inventory?.servers.contains(server) == true else { throw NativeHostError.stale }
            let value = try await MCPDraft.read(server, host: host, target: target)
            guard inventory?.servers.contains(server) == true else { throw NativeHostError.stale }
            return value
        } present: { value in
            draft = value
            approveEnvironment = false
            screen = .add
        }
    }

    private func server(_ draft: MCPDraft) throws -> MCPDraft.Server {
        if let original = draft.editing {
            guard original.canManageSettings, original.name == draft.name, !draft.enableCodex,
                  !draft.usesLibrary, inventory?.servers.contains(original) == true else {
                throw NativeHostError.stale
            }
        }
        let providers = Set(draft.providers.map(\.rawValue))
        let configured = inventory?.servers.filter { server in
            server.identity != draft.editing?.identity &&
                (server.managed || ((server.origin == nil || server.origin == "settings")
                    && server.harnesses.contains { providers.contains($0.harness) }))
        } ?? []
        return try draft.request(existing: configured.map(\.name))
    }

    func reviewLocal(host: NativeHostStore) async {
        guard !busy, case .add = screen, draft.usesLibrary else { return }
        approveEnvironment = false
        await readForReview(host: host) { target in
            if let original = draft.editing, inventory?.servers.contains(original) != true { throw NativeHostError.stale }
            return try await MCPLocalReview.preview(draft, host: host, target: target)
        } present: { review in
            screen = .confirmLocal(review)
        }
    }

    func review() {
        guard !busy, case .add = screen, !draft.usesLibrary else { return }
        do {
            _ = try server(draft)
            show(.confirmAdd(draft))
        } catch {
            self.error = ExtensionSettings.message(error, writing: false)
        }
    }

    func refresh(host: NativeHostStore, explicit: Bool = false) async {
        guard !busy else { return }
        result = nil
        refreshPending = true
        await synchronize(host: host, force: explicit)
    }

    func checkFiles(host: NativeHostStore) async {
        guard active, browsing, !loading, host.isReady else { return }
        refreshPending = true
        await synchronize(host: host, periodic: true)
    }

    /// Never cancel an in-flight pipe exchange. Coalesce racing invalidations
    /// and publish the complete paged result only to its original account.
    func synchronize(host: NativeHostStore, force: Bool = false, periodic: Bool = false) async {
        let current = MCPScope(host)
        let invalidated = scope?.library != current.library || !current.live
        if invalidated { pendingReview = nil }
        guard !busy else { return }
        if !browsing {
            guard invalidated else { return }
            screen = .list
            if draft.editing != nil { draft = MCPDraft() }
            approveEnvironment = false
        }
        if force { explicitPending = true }
        guard explicitPending || scope != current || refreshPending || waitingForCursor ||
              host.toolDiscovery.mcpFocus != nil else { return }
        guard !loading else { refreshPending = true; return }
        loading = true
        defer { loading = false }
        repeat {
            let manual = explicitPending
            explicitPending = false
            refreshPending = false
            let previous = scope
            let files = index?.providerFiles
            await load(host: host, refreshFiles: manual)
            let contextChanged = previous?.library != scope?.library || previous?.live != scope?.live
                || previous?.sources != scope?.sources
            if waitingForCursor {
                explicitPending = manual || explicitPending
                break
            }
            if manual || periodic || contextChanged || files != index?.providerFiles {
                discover(host: host, force: manual, bounded: !contextChanged && !manual)
            }
        } while refreshPending && browsing
    }

    private func load(host: NativeHostStore, refreshFiles: Bool = false) async {
        let expected = MCPScope(host)
        if let scope, !scope.sameIdentity(as: expected) {
            target = nil
            index = nil
            inventory = nil
            expandedID = nil
            if suspendedDraft?.editing != nil { suspendedDraft = nil }
            result = nil
            discoveryFailures = []
        }
        let projectsChanged = scope?.projects != expected.projects
        scope = expected
        waitingForCursor = false
        if host.hasLiveSnapshot && !host.isReady {
            waitingForCursor = true
            return
        }
        guard let current = ExtensionSettings.current(host) else {
            target = nil
            inventory = nil
            error = "Reconnect to the workspace to refresh MCP settings."
            return
        }
        do {
            let value = try await MCPInventory.read(host: host, target: current, refreshFiles: refreshFiles)
            let changed = value != inventory || index == nil || projectsChanged
            let next = changed ? await MCPIndex.build(value, projects: expected.projects) : nil
            guard ExtensionSettings.current(host) == current, expected.library == LibraryContext(host) else {
                throw NativeHostError.stale
            }
            guard case .list = screen else { refreshPending = true; return }
            if let next {
                for provider in discoveryFailures where value.nativeDiscovery?[provider] == "available"
                    && value.nativeObservedAt?[provider] != inventory?.nativeObservedAt?[provider] {
                    discoveryFailures.remove(provider)
                }
                inventory = value
                index = next
                if !next.rows.contains(where: { $0.id == expandedID }) { expandedID = nil }
            }
            if let id = host.toolDiscovery.mcpFocus {
                host.toolDiscovery.mcpFocus = nil
                if let row = index?.rows.first(where: { $0.server.libraryID == id }) {
                    search = row.name
                    expandedID = row.id
                } else {
                    result = "The selected command is no longer in the workspace."
                }
            }
            target = current
            error = nil
        } catch {
            guard case .list = screen else { refreshPending = true; return }
            if host.hasLiveSnapshot && !host.isReady && expected.library == LibraryContext(host) {
                waitingForCursor = true
                return
            }
            inventory = nil
            target = nil
            self.error = ExtensionSettings.message(error, writing: false)
        }
    }

    func retryDiscovery(_ server: MCPInventory.Server, host: NativeHostStore) {
        guard browsing, let provider = server.discoveryProvider,
              inventory?.servers.contains(server) == true else { return }
        discover(host: host, force: true, only: provider)
    }

    private func discover(host: NativeHostStore, force: Bool, only: String? = nil, bounded: Bool = false) {
        guard active, browsing, let target, let inventory, let scope, editable(host),
              !bounded || discovering.isEmpty else { return }
        for info in host.snapshot?.providers ?? [] {
            let provider = info.id
            guard only == nil || only == provider, let source = MCPSource(info),
                  scope.sources[provider] == source, !discovering.contains(provider),
                  host.toolDiscovery.mcpRenewals.start(
                    provider, source: source, files: index?.providerFiles[provider] ?? [],
                    inventory: inventory, now: milliseconds(), force: force) else { continue }
            discovering.insert(provider)
            discoveryFailures.remove(provider)
            Task {
                guard active, browsing, host.snapshot?.providers.contains(where: {
                    $0.id == provider && MCPSource($0) == source
                }) == true else {
                    host.toolDiscovery.mcpRenewals.abandon(provider, source: source)
                    discovering.remove(provider)
                    return
                }
                let receipt = try? await host.toolDiscovery.refresh(
                    host: host, target: target, provider: provider, account: source.account)
                let saved = receipt?.status == "saved"
                if scope.library == LibraryContext(host) {
                    if !saved { discoveryFailures.insert(provider) }
                    refreshPending = true
                    if active { await synchronize(host: host) }
                }
                host.toolDiscovery.mcpRenewals.finish(provider, source: source, now: milliseconds(),
                    saved: saved, status: self.inventory?.nativeDiscovery?[provider])
                discovering.remove(provider)
                if scope.library != LibraryContext(host) { discover(host: host, force: false) }
            }
            if bounded { break }
        }
    }

    var trackingProgress: Bool {
        browsing && (!discovering.isEmpty || inventory?.nativeDiscovery?.values.contains {
            $0 == "slow" || $0 == "discovering"
        } == true)
    }

    var discoveryStatus: String {
        var statuses = inventory?.nativeDiscovery ?? [:]
        for provider in discovering where statuses[provider] != "slow" { statuses[provider] = "discovering" }
        for provider in discoveryFailures where statuses[provider] != "needs_authentication" {
            statuses[provider] = "failed"
        }
        return statuses.keys.sorted().compactMap { provider -> String? in
            guard let status = statuses[provider], status != "available" else { return nil }
            return LibraryAudience.label(provider) + " · " + LibraryProgress.label(status)
        }.joined(separator: "   ")
    }

    func checkProgress(host: NativeHostStore) async {
        guard active, let target, browsing, !loading, editable(host),
              let progress = try? await LibraryProgress.read(host: host, target: target),
              progress.nativeRevision != inventory?.nativeRevision ||
              progress.nativeDiscovery != inventory?.nativeDiscovery else { return }
        refreshPending = true
        await synchronize(host: host)
    }

    func reviewCodex(_ server: MCPInventory.Server, host: NativeHostStore) async {
        guard !busy, case .list = screen, server.canChangeCodex else { return }
        result = nil
        await readForReview(host: host) { target -> MCPInventory.Review? in
            guard inventory?.servers.contains(server) == true else { throw NativeHostError.stale }
            if server.codexEnabled == true { return nil }
            let review: MCPInventory.Review = try await ExtensionSettings.read(.mcp, host: host, target: target, review: server)
            guard inventory?.servers.contains(server) == true else { throw NativeHostError.stale }
            guard review.validates(server) else { throw NativeHostError.invalidFrame }
            return review
        } present: { review in
            screen = .changeCodex(server, review)
        }
    }

    func confirm(host: NativeHostStore) async {
        guard !busy else { return }
        saving = true
        defer { saving = false }
        error = nil
        do {
            let target = try await readyTarget(host)
            let change: ExtensionSettings.Change?
            let notice: String
            var editedName, editedLibraryID: String?
            switch screen {
            case .list, .add: return
            case .confirmLocal(let review):
                guard !review.requiresApproval || approveEnvironment else { return }
                if let original = review.editing, inventory?.servers.contains(original) != true { throw NativeHostError.stale }
                let message = try await review.add(host: host, target: target, approved: approveEnvironment)
                if review.editing != nil { editedLibraryID = review.item.id }
                change = nil
                let saved = review.editing == nil ? "Added \(review.server.name) to Tool library."
                    : (review.choice.enabled ? "Updated \(review.server.name)." : "Updated \(review.server.name). It’s disabled.")
                notice = saved + (message.map { " " + $0 } ?? "")
            case .confirmAdd(let draft):
                let payload = try server(draft)
                if let original = draft.editing, let revision = original.revision {
                    change = .editMCP(original.name, revision, payload)
                    notice = "Updated \(draft.name)." + (draft.targets.contains(.codex) ? " It’s off in Codex." : "")
                } else {
                    change = .addMCP(payload)
                    notice = "Added \(draft.name)."
                }
                if draft.editing != nil { editedName = draft.name }
            case .changeCodex(let server, let review):
                guard server.canChangeCodex, let revision = server.revision, let wasEnabled = server.codexEnabled,
                      inventory?.servers.contains(server) == true else { throw NativeHostError.stale }
                if wasEnabled {
                    change = .setMCPEnabled(server.name, revision, false)
                } else {
                    // Consent binds the precise executable inspected by the host.
                    guard let review, review.validates(server) else { throw NativeHostError.stale }
                    change = .setMCPEnabled(server.name, review.revision, true)
                }
                notice = wasEnabled ? "Disabled \(server.name) in Codex." : "Enabled \(server.name) in Codex."
            case .remove(let server):
                guard server.canManageSettings, let revision = server.revision,
                      inventory?.servers.contains(server) == true else { throw NativeHostError.stale }
                change = .removeMCP(server.name, revision)
                notice = "Removed \(server.name)."
            }
            if let change { try await ExtensionSettings.save(change, host: host, target: target) }
            // A receipt settles the edit even if the catalog read below fails.
            screen = .list
            draft = MCPDraft()
            expandedID = nil
            host.toolDiscovery.didChange()
            result = notice
            await load(host: host)
            if let editedName {
                expandedID = inventory?.servers.first { $0.managed && $0.name == editedName }?.identity
            } else if let editedLibraryID {
                expandedID = inventory?.servers.first { $0.libraryID == editedLibraryID }?.identity
            }
        } catch {
            // Unknown delivery must never leave a second confirmation armed.
            // Retain input for explicit review after a fresh catalog read.
            screen = .list
            if draft.editing != nil { draft = MCPDraft() }
            inventory = nil
            target = nil
            self.error = ExtensionSettings.message(error, writing: true)
        }
    }
}
