import Combine
import Foundation
import Observation

typealias ApplicationValues = [String: ApplicationValue]

struct ApplicationRequest: Encodable, Sendable {
    let action: String
    var schema: [String: PreferenceDefinition]?
    var values: ApplicationValues?
    var revision: UInt64?
    var id: String?
    var allow: Bool?
}

struct ApplicationState: Decodable, Sendable {
    struct Proposal: Decodable, Sendable, Identifiable, Equatable {
        let id, actor, operation: String
        let summary: String?
        let arguments: ApplicationValues
        var conversationID, requesterID: String?

        enum CodingKeys: String, CodingKey {
            case id, actor, operation, summary, arguments
            case conversationID = "conversation_id", requesterID = "requester_id"
        }

        func matches(_ action: NativeApplicationAction) -> Bool {
            id == action.id && actor == action.actor && operation == action.operation
                && conversationID == action.conversationID && requesterID == action.requesterID
        }
    }

    struct Entry: Decodable, Sendable, Identifiable, Equatable {
        let id, actor, operation, status: String
        let timeMS: UInt64
        let undoable: Bool
        let before, after: ApplicationValues?

        enum CodingKeys: String, CodingKey {
            case id, actor, operation, status, undoable, before, after, timeMS = "time_ms"
        }
    }

    let revision: UInt64
    let values: ApplicationValues
    let pending: [Proposal]
    let history: [Entry]
}

/// A registration is scoped to this host and the exact set of current chats.
/// Only opaque preference IDs and bounded scalar values cross the bridge.
@MainActor
struct MacPreferenceCatalog {
    let homeID: String
    let ownerID: String
    let rootID: String?
    let chats: [String]
    private(set) var schema = [String: PreferenceDefinition]()
    private var bindings = [String: String]()
    private var widgets = [String: (WidgetKind, WidgetField)]()

    static func conversations(_ snapshot: NativeHostSnapshot) -> [String] {
        snapshot.agents.filter { !$0.archived && $0.target.taskID != "main" }
            .map { BusyFollowUp.preferenceKey(for: $0.target) }.sorted().prefix(128).map { $0 }
    }

    init(_ snapshot: NativeHostSnapshot) {
        homeID = snapshot.homeID
        ownerID = snapshot.ownerID
        rootID = snapshot.main?.id
        chats = Self.conversations(snapshot)
        for setting in MacPreference.allCases {
            let definition = setting.definition
            bindings[definition.key] = setting.rawValue
            schema[definition.key] = definition
        }
        let conversationIDs = Dictionary(uniqueKeysWithValues: snapshot.agents.filter {
            !$0.archived && $0.target.taskID != "main"
        }.map { (BusyFollowUp.preferenceKey(for: $0.target), $0.target.conversationID) })
        for chat in chats {
            var definition = MacPreference.busyFollowUp.definition
            definition.key = "chat." + chat.suffix(64) + ".when_busy"
            definition.scope = "workspace"
            if let id = conversationIDs[chat], id.utf8.count <= 128,
               id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }) {
                definition.description = "Conversation " + id + ". " + definition.description
            }
            bindings[definition.key] = chat
            schema[definition.key] = definition
        }
        for kind in WidgetKind.allCases {
            for field in WidgetField.allCases {
                let definition = field.definition(kind)
                schema[definition.key] = definition
                widgets[definition.key] = (kind, field)
            }
        }
    }

    func matches(_ snapshot: NativeHostSnapshot) -> Bool {
        snapshot.ownerID == ownerID && snapshot.homeID == homeID
            && snapshot.main?.id == rootID && chats == Self.conversations(snapshot)
    }

    private var legacyKey: String { "orbit.tasks.layout." + homeID }
    private var syncKey: String { "application.baseline.v1." + homeID }

    /// Compare against the last acknowledged values across restarts. In
    /// particular, an offline opt-out must survive the next registration.
    func acknowledged(_ defaults: UserDefaults) -> ApplicationValues {
        guard let data = defaults.data(forKey: syncKey),
              let previous = try? JSONDecoder().decode(ApplicationValues.self, from: data) else { return [:] }
        var result = ApplicationValues()
        for (key, value) in previous { result[key] = schema[key]?.validated(value) }
        return result
    }

    func remember(_ values: ApplicationValues, defaults: UserDefaults) {
        guard let validated = try? validated(values), validated != acknowledged(defaults),
              let data = try? JSONEncoder().encode(validated) else { return }
        defaults.set(data, forKey: syncKey)
    }

    private func layout(_ defaults: UserDefaults) -> WidgetLayout {
        WidgetLayout(data: defaults.data(forKey: WidgetPreferences.key(homeID)) ?? Data(),
                     legacy: defaults.data(forKey: legacyKey) ?? Data(),
                     custom: defaults.data(forKey: WidgetPreferences.extensionKey(homeID)) ?? Data())
    }

    func values(_ defaults: UserDefaults) -> ApplicationValues {
        let layout = layout(defaults)
        var result = ApplicationValues()
        for (key, storage) in bindings {
            result[key] = schema[key]?.read(defaults, key: storage)
        }
        for (key, (kind, field)) in widgets {
            result[key] = schema[key]?.validated(field.value(layout[kind])) ?? schema[key]?.default
        }
        return result
    }

    func validated(_ values: ApplicationValues) throws -> ApplicationValues {
        var result = ApplicationValues()
        for (key, definition) in schema {
            guard let raw = values[key], let valid = definition.validated(raw) else {
                throw WorkspaceFailure("Check the saved value for " + key + " before syncing preferences.")
            }
            result[key] = valid
        }
        return result
    }

    func apply(_ changes: ApplicationValues, workspace: Workspace) async {
        let defaults = workspace.widgetDefaults
        var layout = layout(defaults)
        var alerts: Bool?
        var moved = Set<WidgetKind>()
        // Enabling from the controls clears the hidden state. An explicit
        // hidden field in the same patch still takes precedence.
        for (key, value) in changes {
            guard let (kind, field) = widgets[key], field == .enabled, case .boolean(let enabled) = value else { continue }
            layout.enable(kind, enabled)
        }
        for (key, value) in changes {
            if let storage = bindings[key] {
                switch (storage, value) {
                case (MacPreference.alertsEnabled.rawValue, .boolean(let flag)): alerts = flag
                case (MacPreference.notificationSounds.rawValue, .boolean(let flag)): workspace.notices.setSoundsEnabled(flag)
                case (MacPreference.workspaceZoom.rawValue, .integer(let percent)): workspace.zoom.set(percent)
                default: defaults.set(value.scalar, forKey: storage)
                }
            } else if let (kind, field) = widgets[key], field != .enabled {
                let original = layout[kind].placement
                field.apply(value, to: &layout[kind])
                if original != layout[kind].placement { moved.insert(kind) }
            }
        }
        for kind in WidgetKind.allCases where moved.contains(kind) {
            layout.place(kind, at: layout[kind].placement)
        }
        if layout != self.layout(defaults), let data = layout.data {
            if !moved.isEmpty, !layout.custom.positions.isEmpty, let custom = try? JSONEncoder().encode(layout.custom) {
                defaults.set(custom, forKey: WidgetPreferences.extensionKey(homeID))
            }
            defaults.set(data, forKey: WidgetPreferences.key(homeID))
            workspace.updateWidgets(in: homeID, layout: layout)
            if let legacy = try? JSONEncoder().encode(layout[.tasks].placement) {
                defaults.set(legacy, forKey: legacyKey)
            }
        }
        // The host can request a change, but macOS still decides authorization.
        if let alerts, alerts != workspace.notices.enabled || (!alerts && workspace.notices.requestingAuthorization) {
            await workspace.notices.setEnabled(alerts)
        }
    }
}

@MainActor @Observable
final class ApplicationPreferences {
    private struct Action: Encodable, Sendable {
        let kind = "application"
        let request: ApplicationRequest
    }
    private struct Payload: Encodable, Sendable {
        let target: NativeTarget
        let action: Action
    }
    private struct Reply: Decodable, Sendable { let value: ApplicationState }

    @ObservationIgnored private weak var workspace: Workspace?
    @ObservationIgnored private var subscription: AnyCancellable?
    @ObservationIgnored private var catalog: MacPreferenceCatalog?
    @ObservationIgnored private var baseline = ApplicationValues()
    @ObservationIgnored private var queued = false
    @ObservationIgnored private var forceRead = false
    private(set) var state: ApplicationState?
    private(set) var issue: String?
    private(set) var busy = false
    private(set) var unconfirmed: String?
    private var staleReadTarget: NativeTarget?
    private(set) var menuBarAttention = true

    var host: NativeHostStore? { workspace?.host }
    var available: Bool { host?.snapshot?.applicationRevision != nil }
    var pendingCount: Int { state?.pending.count ?? 0 }
    func pendingCount(for target: NativeTarget) -> Int {
        guard let snapshot = host?.snapshot, let state,
              snapshot.ownerID == target.ownerID, snapshot.agents.contains(where: { $0.target == target }),
              state.revision == snapshot.applicationRevision, catalog?.matches(snapshot) == true else { return 0 }
        return state.pending.filter {
            $0.conversationID == target.conversationID || $0.requesterID == target.conversationID
        }.count
    }

    func proposal(for event: NativeEvent) -> ApplicationState.Proposal? {
        guard event.kind == "application", event.category == "permission", event.status == "pending",
              let action = event.applicationAction, action.id == event.correlationID,
              let snapshot = host?.snapshot, event.target == snapshot.main?.target,
              catalog?.matches(snapshot) == true, let state, state.revision == snapshot.applicationRevision else { return nil }
        let proposals = state.pending.filter { $0.id == action.id }
        guard proposals.count == 1, let proposal = proposals.first, proposal.matches(action) else { return nil }
        return proposal
    }

    var canSubmit: Bool {
        guard !busy, let host, host.hasLiveSnapshot, let snapshot = host.snapshot, !snapshot.readOnly,
              let main = snapshot.main, !main.archived, let state else { return false }
        return state.revision == snapshot.applicationRevision && catalog?.matches(snapshot) == true
    }

    var current: Bool { canSubmit && host?.isReady == true }

    func bind(_ workspace: Workspace) {
        self.workspace = workspace
        updateIndicator(workspace.widgetDefaults)
        subscription = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification,
                                                             object: workspace.widgetDefaults)
            .sink { [weak self] _ in
                Task { @MainActor in self?.localEdit() }
            }
        workspace.host.addObserver { [weak self] snapshot in
            guard let self else { return }
            if let catalog, catalog.rootID != snapshot.main?.id || catalog.ownerID != snapshot.ownerID
                || catalog.homeID != snapshot.homeID {
                state = nil
                unconfirmed = nil
                staleReadTarget = nil
                issue = nil
            }
            guard snapshot.applicationRevision != nil else { return }
            if queued || state?.revision != snapshot.applicationRevision || catalog?.matches(snapshot) != true {
                schedule()
            }
        }
    }

    private func updateIndicator(_ defaults: UserDefaults) {
        let key = MacPreference.menuBarAttention.rawValue
        menuBarAttention = defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
    }

    private func localEdit() {
        guard let workspace else { return }
        updateIndicator(workspace.widgetDefaults)
        guard let catalog, catalog.values(workspace.widgetDefaults) != baseline else { return }
        schedule()
    }

    func refresh() {
        forceRead = true
        schedule()
    }

    // Only a rejected application read can offer automatic recovery. The
    // pending event identifies the proposal, never the private arguments.
    func canRecoverReview(_ event: NativeEvent) -> Bool {
        guard !busy, unconfirmed == nil, let staleReadTarget, let host,
              let target = ExtensionSettings.current(host), target == event.target,
              Self.sameSource(target, staleReadTarget), let snapshot = host.snapshot,
              snapshot.applicationRevision != nil, catalog?.matches(snapshot) == true,
              event.kind == "application", event.status == "pending",
              let action = event.applicationAction, action.id == event.correlationID else { return false }
        return proposal(for: event) == nil
    }

    func recoverReview(_ event: NativeEvent) {
        guard canRecoverReview(event), let target = event.target else { return }
        busy = true
        Task { await synchronize(review: target) }
    }

    private func schedule() {
        queued = true
        guard !busy, available, host?.isReady == true else { return }
        busy = true
        Task { await synchronize() }
    }

    func reviewDetail(for key: String) -> String? {
        guard let definition = catalog?.schema[key], definition.sensitive else { return nil }
        return definition.description
    }

    func handoff(_ proposal: ApplicationState.Proposal) -> ApplicationHandoff? {
        guard let workspace else { return nil }
        let profile = PersonalInstructions(host: workspace.host, demo: workspace.demo).profile
        return ApplicationHandoff(proposal, github: workspace.github.connection, profile: profile,
                                  snapshot: workspace.host.snapshot)
    }

    func decide(_ proposal: ApplicationState.Proposal, allow: Bool,
                reviewed: ApplicationHandoff? = nil, completion: @escaping (String?) -> Void = { _ in }) {
        guard unconfirmed != proposal.id, state?.pending.contains(proposal) == true,
              !allow || !proposal.hasHiddenServerArguments,
              !allow || !proposal.needsToolReview || ReviewedTool.validated(proposal) != nil,
              !allow || (reviewed == handoff(proposal) && reviewed != .unavailable) else {
            completion("This change is no longer available. Check the request in Inbox.")
            return
        }
        submit(ApplicationRequest(action: "decide", id: proposal.id, allow: allow), validate: {
            self.state?.pending.contains(proposal) == true && self.unconfirmed != proposal.id
                && (!allow || (reviewed == self.handoff(proposal) && reviewed != .unavailable))
        }) { [weak self] issue in
            if let issue { completion(issue); return }
            // A missing proposal alone is not evidence of this choice. It
            // could also have been revoked, replaced or aged out of history.
            let entries = self?.state?.history.filter { $0.id == proposal.id } ?? []
            guard entries.count == 1, let entry = entries.first, entry.operation == proposal.operation else {
                completion("The decision is unconfirmed. Refresh Inbox to check its status.")
                return
            }
            let verified: Bool
            if !allow {
                verified = entry.status == "denied"
            } else if let reviewed {
                verified = entry.status == "handoff" && self?.handoff(proposal) == reviewed
            } else {
                verified = entry.status == "applied" || (proposal.operation != "set" && entry.status == "approved")
            }
            if entry.status == "failed" {
                completion("The workspace could not apply this change. Check the updated details before requesting it again.")
            } else {
                completion(verified ? nil : "The decision is unconfirmed. Refresh Inbox to check its status.")
            }
        }
    }

    func undo(_ entry: ApplicationState.Entry) {
        guard entry.undoable, let state, state.history.contains(entry) else { return }
        submit(ApplicationRequest(action: "undo", revision: state.revision, id: entry.id))
    }

    func access(_ key: String, enabled: Bool) {
        guard ["application.worker_access", "application.worker_mcp_proposals", "application.cli_access"].contains(key),
              let state, key != "application.worker_mcp_proposals" || state.values["application.worker_access"] == .boolean(true)
        else { return }
        submit(ApplicationRequest(action: "set", values: [key: .boolean(enabled)], revision: state.revision))
    }

    private func submit(_ request: ApplicationRequest, validate: @escaping () -> Bool = { true },
                        completion: @escaping (String?) -> Void = { _ in }) {
        guard canSubmit, let host, let target = host.snapshot?.main?.target, let revision = state?.revision else {
            completion("The workspace changed. Check the request before trying again.")
            return
        }
        busy = true
        Task {
            guard let snapshot = await host.readySnapshot(for: target), !snapshot.readOnly,
                  ExtensionSettings.current(host) == target, catalog?.matches(snapshot) == true,
                  revision == snapshot.applicationRevision, state?.revision == revision, validate() else {
                busy = false
                issue = "The workspace changed. Review the latest settings and try again."
                completion(issue)
                if queued { schedule() }
                return
            }
            do {
                let receipt = try await save(request, host: host, target: target)
                queued = true
                let deciding = request.action == "decide"
                if deciding { forceRead = true }
                await synchronize(confirming: deciding ? target : nil)
                guard deciding else { completion(issue); return }
                guard let latest = host.snapshot, host.hasLiveSnapshot, latest.cursor >= receipt.cursor,
                      let main = latest.main, !main.archived, Self.sameSource(main.target, target),
                      let state, state.revision == latest.applicationRevision, catalog?.matches(latest) == true,
                      !state.pending.contains(where: { $0.id == request.id }) else {
                    if state?.pending.contains(where: { $0.id == request.id }) == true { unconfirmed = request.id }
                    completion(issue ?? "The change is unconfirmed. Refresh Inbox to check its status.")
                    return
                }
                completion(issue)
            } catch {
                busy = false
                if request.action == "decide",
                   !["invalid_state", "unsupported", "not_sent", "stale_target"].contains((error as? NativeHostError)?.code ?? "") {
                    unconfirmed = request.id
                    forceRead = true
                    issue = "The decision is unconfirmed. Refresh Inbox before trying again."
                } else {
                    issue = ExtensionSettings.message(error, writing: true)
                }
                completion(issue)
                if queued { schedule() }
            }
        }
    }

    // A turn may finish while Inbox is open. Only the same main assignment,
    // execution, owner and session can confirm the receipt.
    private static func sameSource(_ latest: NativeTarget, _ reviewed: NativeTarget) -> Bool {
        latest.belongsToAssignment(reviewed) && latest.ownerID == reviewed.ownerID && latest.epoch == reviewed.epoch
            && latest.executionID == reviewed.executionID && latest.sessionID == reviewed.sessionID
    }

    @discardableResult
    private func save(_ request: ApplicationRequest, host: NativeHostStore, target: NativeTarget) async throws -> NativeReceipt {
        let payload = Payload(target: target, action: Action(request: request))
        let receipt: NativeReceipt = try await host.request("settings", payload)
        guard receipt.status == "saved" else { throw NativeHostError.stale }
        return receipt
    }

    /// Serialize both directions. Preserve edits made while a read or write is
    /// in flight and publish only the changed keys against the reviewed revision.
    private func synchronize(confirming source: NativeTarget? = nil, review: NativeTarget? = nil) async {
        defer { busy = false }
        guard let workspace else { return }
        let host = workspace.host
        let defaults = workspace.widgetDefaults
        issue = nil
        var reconciled = false
        staleReadTarget = nil
        var reviewRead = review != nil
        // One registration, one catch-up, one audit read and one pass for
        // local edits. A newer cursor or invalidated read consumes a pass
        // too. Never hold the decision callback until all workers go idle.
        var confirmationPasses = 4
        while queued || reviewRead, let snapshot = host.snapshot, let revision = snapshot.applicationRevision {
            if let review {
                // Exactly one read. Never register, write defaults back to
                // the host, or retry a decision from a mounted review.
                guard reviewRead, ExtensionSettings.current(host) == review,
                      catalog?.matches(snapshot) == true else { return }
                reviewRead = false
            }
            if source != nil {
                guard confirmationPasses > 0 else {
                    // Leave the dirty state for the next host projection. If
                    // it already arrived, resume ordinary sync separately.
                    if host.isReady { Task { [weak self] in self?.schedule() } }
                    return
                }
                confirmationPasses -= 1
            }
            if let source, !host.isReady, host.hasLiveSnapshot, let main = snapshot.main,
               Self.sameSource(main.target, source), state?.revision != revision || forceRead {
                // A later event can overtake the saved receipt before we read
                // its audit entry. Join the host's projection without sending
                // another decision.
                await host.refresh()
                guard host.isReady || (host.snapshot?.cursor ?? 0) > snapshot.cursor else { return }
                continue
            }
            guard let target = ExtensionSettings.current(host) else { return }
            if review == nil { queued = false }
            var reading = false
            do {
                if catalog?.matches(snapshot) != true {
                    let next = MacPreferenceCatalog(snapshot)
                    let initial = next.values(defaults)
                    try await save(ApplicationRequest(action: "register", schema: next.schema, values: initial),
                                   host: host, target: target)
                    let previous = catalog?.homeID == next.homeID ? baseline : next.acknowledged(defaults)
                    baseline = initial.merging(previous.filter { initial[$0.key] != nil }) { _, prior in prior }
                    catalog = next
                    state = nil
                    queued = true
                    continue
                }
                guard let catalog else { return }
                if review != nil || state?.revision != revision || forceRead {
                    reading = true
                    forceRead = false
                    let payload = Payload(target: target, action: Action(request: .init(action: "read")))
                    let reply: Reply = try await host.request("settings", payload)
                    guard ExtensionSettings.current(host) == target, let latest = host.snapshot,
                          catalog.matches(latest), reply.value.revision == latest.applicationRevision else {
                        if review == nil && (host.snapshot != snapshot || (source != nil && host.hasLiveSnapshot && !host.isReady)) {
                            queued = true
                            if source != nil { forceRead = true }
                            continue
                        }
                        throw NativeHostError.stale
                    }
                    let remote = try catalog.validated(reply.value.values)
                    let local = catalog.values(defaults)
                    let changes = remote.filter { local[$0.key] == baseline[$0.key] && local[$0.key] != $0.value }
                    state = reply.value
                    unconfirmed = nil
                    workspace.notices.updateApplications(reply.value.pending.map {
                        WorkspaceNotice.application(home: latest.homeID, id: $0.id)
                    })
                    baseline = remote
                    await catalog.apply(changes, workspace: workspace)
                    catalog.remember(remote, defaults: defaults)
                    if changes[MacPreference.alertsEnabled.definition.key] != nil,
                       let message = workspace.notices.issue { issue = message }
                    if review != nil {
                        // Preserve independent edits made during the read.
                        if queued || catalog.values(defaults) != baseline {
                            Task { [weak self] in self?.schedule() }
                        }
                        return
                    }
                    queued = true
                    continue
                }
                let local = catalog.values(defaults)
                let edits = local.filter { baseline[$0.key] != $0.value }
                if !edits.isEmpty {
                    try await save(.init(action: "set", values: edits, revision: revision), host: host, target: target)
                    baseline = local
                    catalog.remember(local, defaults: defaults)
                    queued = true
                }
            } catch {
                // Only retry a known rejection. A lost reply must first be
                // reconciled against the new host projection on reconnect.
                if review == nil, !reconciled, let failure = error as? NativeHostError,
                   ["stale_target", "conflict"].contains(failure.code) {
                    reconciled = true
                    queued = true
                    forceRead = true
                    await host.refresh()
                    continue
                }
                if reading, source == nil, (error as? NativeHostError)?.code == "stale_target" {
                    staleReadTarget = target
                }
                if !host.isReady { queued = true; forceRead = true }
                issue = ExtensionSettings.message(error, writing: false)
                return
            }
        }
    }
}
