import Foundation
import Observation

/// Home-wide metadata only. The visible canvas owns its live documents and
/// the preview queue keeps at most one transient candidate.
@MainActor @Observable final class WidgetExtensionRegistry {
    let data = WidgetExtensionData()
    private(set) var items: [WidgetExtensionItem] = []
    private var notice: String?
    private enum SaveWarning: String, CaseIterable { // One per kind, in display order.
        case unconfirmed = "Couldn’t confirm a widget save. Check your changes before trying again."
        case rejected = "A closed widget couldn’t save its edits because the saved copy changed."
    }
    private var saveWarnings: [SaveWarning: UUID] = [:]
    private var saveWarning: SaveWarning? { SaveWarning.allCases.first { saveWarnings[$0] != nil } }
    var displayedSaveID: UUID? { notice == nil ? saveWarning.flatMap { saveWarnings[$0] } : nil }
    private var stoppedGenerations: [String: UInt64] = [:]
    var error: String? {
        if let message = notice ?? saveWarning?.rawValue { return message }
        if attempted.values.contains(where: \.interrupted) {
            return "Couldn’t verify the widget update. Refresh to check its status."
        }
        guard !stoppedGenerations.isEmpty else { return nil }
        return "A widget stopped responding. Check its status in Settings."
    }
    private var changes: [String: (item: WidgetExtensionItem, action: WidgetExtensionAction)] = [:]
    var busy: Set<String> { Set(changes.keys) }
    private(set) var binding: WidgetExtensionScope?
    private(set) var proposal: WidgetExtensionProposal?
    private(set) var retry = UUID()
    private var verified = false
    var catalogLoaded: Bool { available && verified }

    @ObservationIgnored private let storagePeers = NSHashTable<WidgetExtensionSession>.weakObjects()
    @ObservationIgnored private let privatePeers = NSHashTable<WidgetExtensionSession>.weakObjects()
    @ObservationIgnored private var privateScope: WidgetSecretScope?
    let secretVault: WidgetSecretVault
    @ObservationIgnored private var gateway: WidgetExtensionHost?
    @ObservationIgnored private var loaded: UInt64 = 0
    @ObservationIgnored private var requested: UInt64 = 0
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var readAgain = false
    @ObservationIgnored private var catalogEpoch = UUID()
    @ObservationIgnored private var startupError: String?
    @ObservationIgnored private var mainVisible = false
    @ObservationIgnored private var canvases: Set<UUID> = []
    private var visible: Bool { mainVisible || !canvases.isEmpty }
    @ObservationIgnored private var preview: Task<Void, Never>?
    @ObservationIgnored private var validating: WidgetExtensionItem?
    private var attempted: [String: (revision: UInt64, interrupted: Bool)] = [:]
    @ObservationIgnored private var pending: WidgetExtensionReview?
    @ObservationIgnored private var reviewAfter = ContinuousClock.now
    @ObservationIgnored private var remountAfter = ContinuousClock.now
    @ObservationIgnored private let validate: @MainActor (WidgetExtensionSession) async throws -> Void

    init(secretVault: WidgetSecretVault = .shared,
         validate: @escaping @MainActor (WidgetExtensionSession) async throws -> Void = {
        try await WidgetExtensionSurface.validate($0)
    }) {
        self.secretVault = secretVault
        self.validate = validate
        NotificationCenter.default.addObserver(self, selector: #selector(privateAccessChanged(_:)),
                                               name: .widgetSecretVaultDidChange, object: secretVault)
    }

    func bind(_ host: NativeHostStore, handoff: WidgetHandoff, allowed: @escaping @MainActor () -> Bool) {
        gateway = WidgetExtensionHost(host, handoff: handoff, allowed: allowed)
        host.addObserver { [weak self, weak host] snapshot in
            guard let self, let host else { return }
            let scope = host.widgetSecretScope
            if privateScope != scope {
                privateScope = scope
                resetPrivateReaders()
            }
            observe(WidgetExtensionScope(host), revision: snapshot.widgetRevision ?? 0, failure: snapshot.widgetError)
        }
    }

    func trackPrivateReader(_ session: WidgetExtensionSession) -> Bool {
        guard binding == session.binding, gateway === session.gateway else { return false }
        privatePeers.add(session)
        return true
    }

    @objc private func privateAccessChanged(_ notification: Notification) {
        resetPrivateReaders(for: notification.userInfo?["sources"] as? [WidgetSecretSource])
    }

    // Drop opaque child frames as well as pending replies. The next canvas
    // update remounts only readers, including those waiting for first setup.
    private func resetPrivateReaders(for sources: [WidgetSecretSource]? = nil) {
        let readers = privatePeers.allObjects.filter { peer in
            guard let sources else { return true }
            return peer.item.privateReadOptions.contains { sources.contains($0.source) }
        }
        guard !readers.isEmpty else { return }
        for reader in readers { reader.disposed() }
        retry = UUID()
    }

    var available: Bool { binding != nil && gateway?.available == true }

    private func observe(_ scope: WidgetExtensionScope?, revision: UInt64, failure: String?) {
        if binding != scope {
            data.retain([])
            storagePeers.removeAllObjects()
            loading?.cancel()
            loading = nil
            cancelPreview()
            finishReview(false)
            requested = 0
            loaded = 0
            attempted = [:]
            stoppedGenerations = [:]
            changes = [:]
            items = []
            notice = nil
            saveWarnings = [:]
            startupError = nil
            verified = scope != nil && revision == 0 && failure == nil
            binding = scope
        }
        guard scope != nil else { return }
        if failure != startupError {
            startupError = failure
            if let failure {
                catalogEpoch = UUID()
                verified = false
                notice = failure
                replaceItems([])
                return
            }
            notice = nil
            requested = revision
            scheduleRead()
            return
        }
        guard failure == nil, revision > loaded, revision > requested else { return }
        requested = revision
        scheduleRead()
    }

    func refresh(dismissingSave id: UUID? = nil) async {
        if let id, id == displayedSaveID, let saveWarning { saveWarnings[saveWarning] = nil }
        if id == nil { notice = nil }
        attempted = validating.map { [$0.id: ($0.revision, false)] } ?? [:]
        retry = UUID()
        scheduleRead()
        await loading?.value
    }

    // An edit may race with a read already past the host's snapshot boundary.
    // Join that read, then issue one follow-up for the entire burst.
    private func scheduleRead() {
        guard let gateway, let binding, binding == gateway.scope else { return }
        verified = false
        readAgain = true
        guard loading == nil else { return }
        loading = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { loading = nil } }
            while readAgain && !Task.isCancelled {
                readAgain = false
                let epoch = catalogEpoch
                do {
                    guard let catalog = try await gateway.send(.init(action: "catalog"), in: binding,
                                                               as: WidgetExtensionCatalog.self),
                          catalog.revision >= loaded, catalog.items.count <= 128,
                          Set(catalog.items.map(\.id)).count == catalog.items.count
                    else { throw NativeHostError.invalidFrame }
                    guard !Task.isCancelled, self.binding == binding else { return }
                    guard epoch == catalogEpoch else { continue }
                    if catalog.revision < requested {
                        if readAgain { continue }
                        throw NativeHostError.stale
                    }
                    loaded = catalog.revision
                    verified = !readAgain
                    replaceItems(catalog.items)
                    if verified { reconcileStops(with: catalog) }
                    if let warning = catalog.warning { self.notice = warning }
                    stageNext()
                } catch {
                    guard !Task.isCancelled, self.binding == binding else { return }
                    guard epoch == catalogEpoch else { continue }
                    verified = false
                    replaceItems([])
                    self.notice = "Couldn’t refresh widgets. Check the workspace connection and try again."
                }
            }
        }
    }

    // Staging clears the item error before the replacement has passed preview.
    // Only a verified catalog can confirm a healthy successor or removal.
    private func reconcileStops(with catalog: WidgetExtensionCatalog) {
        guard !stoppedGenerations.isEmpty else { return }
        stoppedGenerations = stoppedGenerations.filter { id, generation in
            guard let item = catalog.items.first(where: { $0.id == id }) else {
                return catalog.warning != nil
            }
            return item.generation == generation || item.state != "active" || !item.enabled ||
                item.active == nil || item.error != nil
        }
    }

    private func replaceItems(_ entries: [WidgetExtensionItem]) {
        if items != entries {
            data.retain(entries)
            items = entries
            attempted = attempted.filter { id, attempt in
                items.contains { $0.id == id && $0.revision == attempt.revision && $0.enabled && $0.state == "staging" }
            }
        }
        if let pending, !pending.session.current { finishReview(false) }
        if let validating, !items.contains(validating) { cancelPreview() }
    }

    /// Invalidate reads already past the commit boundary. Drop uncertain
    /// entries immediately, especially on revoke, removal and disable.
    private func reconcile(_ item: WidgetExtensionItem, receipt: WidgetExtensionItem?) async {
        catalogEpoch = UUID()
        verified = false
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            var entries = items
            if let receipt {
                if receipt.revision >= entries[index].revision { entries[index] = receipt }
            } else if entries[index].revision <= item.revision {
                entries.remove(at: index)
            }
            replaceItems(entries)
        }
        scheduleRead()
        await loading?.value
    }

    func canRetainWindow(_ item: WidgetExtensionItem) -> Bool {
        guard let change = changes[item.id] else { return true }
        switch change.action {
        case .rollback:
            return item.retainsMount(of: change.item, on: "window")
        case .selectProject, .restore, .disable, .enable, .remove, .revoke, .place:
            return false
        }
    }

    @discardableResult
    func perform(_ action: WidgetExtensionAction, on item: WidgetExtensionItem) async -> Bool {
        guard let gateway, let binding, available, items.contains(item), changes[item.id] == nil,
              gateway.current(action) else { return false }
        changes[item.id] = (item, action)
        defer { if self.binding == binding { changes[item.id] = nil } }
        notice = nil
        do {
            let change = try action.change(for: item)
            let result = try await gateway.send(.init(action: "manage", request: change),
                                                in: binding, as: WidgetExtensionItem.self) {
                self.items.contains(item) && gateway.current(action)
            }
            guard self.binding == binding else { return false }
            guard action == .remove ? result == nil : result?.id == item.id else { throw NativeHostError.invalidFrame }
            await reconcile(item, receipt: result)
            guard !Task.isCancelled, self.binding == binding, catalogLoaded else { return false }
            return items.first(where: { $0.id == item.id }) == result
        } catch {
            guard self.binding == binding else { return false }
            self.notice = (error as? WidgetExtensionFailure)?.message ??
                "The widget change is unconfirmed. Review the latest settings before trying again."
            await reconcile(item, receipt: nil)
            return false
        }
    }

    func workspaceVisible(_ value: Bool) {
        mainVisible = value
        reconcileVisibility()
    }

    func canvas(_ id: UUID, visible: Bool) {
        if visible { canvases.insert(id) } else { canvases.remove(id) }
        reconcileVisibility()
    }

    private func reconcileVisibility() {
        guard visible else { cancelPreview(); return }
        if requested > loaded && loading == nil { scheduleRead() }
        stageNext()
    }

    private func cancelPreview() {
        if let validating { attempted.removeValue(forKey: validating.id) }
        preview?.cancel()
        // Retain the task until the renderer has torn down the document.
    }

    private func stageNext() {
        guard visible, catalogLoaded, preview == nil, let gateway, let binding,
              let item = items.first(where: { $0.enabled && $0.state == "staging" && attempted[$0.id]?.revision != $0.revision }),
              let surface = item.candidate?.manifest.surfaces.first else { return }
        attempted[item.id] = (item.revision, false)
        validating = item
        preview = Task { [weak self] in
            guard let self else { return }
            defer {
                validating = nil
                preview = nil
                stageNext()
            }
            do {
                let session = try await mount(item, on: surface, preview: true)
                var consumed = false
                defer { if !consumed { release(session, failed: false) } }
                var success = false
                do {
                    try await validate(session)
                    success = session.initialized
                } catch { /* Only the fixed failure category crosses the host boundary. */ }
                session.disposed()
                guard !Task.isCancelled, self.binding == binding, visible, items.contains(item) else { return }
                guard !session.startupInterrupted else { throw NativeHostError.stale }
                guard let result = try await gateway.send(
                    .init(action: "preview_result", token: session.token, ok: success),
                    in: binding, as: WidgetExtensionItem.self,
                    current: { self.visible && self.items.contains(item) }
                ), result.id == item.id else { throw NativeHostError.invalidFrame }
                consumed = true
                scheduleRead()
            } catch {
                guard !Task.isCancelled, self.binding == binding, items.contains(item) else { return }
                attempted[item.id]?.interrupted = true
                scheduleRead()
            }
        }
    }

    func mount(_ item: WidgetExtensionItem, on surface: String, preview: Bool = false) async throws -> WidgetExtensionSession {
        guard let gateway, let binding, available, item.enabled, items.contains(item),
              let release = preview ? item.candidate : item.active,
              preview ? item.state == "staging" && release.manifest.surfaces.contains(surface) : item.mounted(on: surface)
        else { throw NativeHostError.stale }
        let request = WidgetExtensionHost.Request(action: "mount", id: item.id, revision: item.revision,
                                                   surface: surface, preview: preview)
        guard let artifact = try await gateway.send(request, in: binding, as: WidgetExtensionArtifact.self,
                                                   current: { self.items.contains(item) })
        else { throw NativeHostError.invalidFrame }
        let session = WidgetExtensionSession(registry: self, gateway: gateway, binding: binding, item: item,
                                             placement: surface, artifact: artifact)
        guard !Task.isCancelled, !artifact.token.isEmpty, artifact.id == item.id,
              artifact.generation == item.generation, artifact.revision == item.revision,
              artifact.version == release.version, artifact.manifest == release.manifest,
              release.manifest.privateSources?.isEmpty != false || artifact.release_digest == release.release_digest,
              artifact.preview == preview, artifact.html.utf8.count <= 192 * 1024,
              preview || Set(artifact.grants) == Set(item.grants), session.current else {
            self.release(session, failed: false)
            throw NativeHostError.stale
        }
        if !preview, item.grants.contains("storage"), release.manifest.permissions.contains("storage") {
            storagePeers.add(session)
        }
        return session
    }

    func detach(_ session: WidgetExtensionSession) {
        storagePeers.remove(session)
        privatePeers.remove(session)
    }

    func storageWritten(_ revision: UInt64, by writer: WidgetExtensionSession) {
        // An admitted save may finish after the writer closed. Authority
        // still applies to that receipt and to every live recipient.
        guard !writer.preview, writer.authorized, writer.binding == binding,
              writer.item.grants.contains("storage"),
              writer.item.active?.manifest.permissions.contains("storage") == true else { return }
        for peer in storagePeers.allObjects where peer !== writer && peer.binding == writer.binding &&
            peer.item.id == writer.item.id && peer.item.generation == writer.item.generation &&
            peer.item.active == writer.item.active && peer.current {
            peer.storage.receive(revision, in: peer)
        }
    }

    func interruptedStartup(_ session: WidgetExtensionSession) {
        guard session.authorized else { return }
        notice = "Couldn’t confirm widget startup. Refresh to try again."
        scheduleRead()
    }

    func saveConflictAfterClose(in scope: WidgetExtensionScope) {
        guard binding == scope else { return }
        saveWarnings[.rejected] = UUID()
    }

    func unconfirmedSave(in scope: WidgetExtensionScope) {
        guard binding == scope else { return }
        saveWarnings[.unconfirmed] = UUID()
    }

    func dismissReview(for session: WidgetExtensionSession) {
        if pending?.session === session {
            // Dismantling NSViewRepresentable may be inside a SwiftUI update.
            Task { [weak self] in
                if self?.pending?.session === session { self?.finishReview(false) }
            }
        }
    }

    func release(_ session: WidgetExtensionSession, failed: Bool) {
        Task { [weak self] in
            let gateway = session.gateway
            let binding = session.binding
            if failed && session.authorized {
                do {
                    try await gateway.reportFailure(session)
                    guard let self, self.binding == binding else { return }
                    stoppedGenerations[session.item.id] = session.item.generation
                    scheduleRead()
                    return
                } catch {
                    if let self, self.binding == binding {
                        self.notice = "Couldn’t confirm recovery after a widget stopped. Check its status in Settings."
                        scheduleRead()
                    }
                }
            }
            do {
                try await gateway.releaseMount(session.token, in: binding)
            } catch {
                if let self, self.binding == binding {
                    self.notice = "Couldn’t confirm that the widget stopped. Reconnect the workspace."
                }
            }
        }
    }

    func expired(_ session: WidgetExtensionSession) {
        guard session.current else { return }
        guard ContinuousClock.now >= remountAfter else { session.failed(); return }
        remountAfter = ContinuousClock.now.advanced(by: .seconds(30))
        session.disposed()
        retry = UUID()
    }

    func checkReviewAvailability() throws {
        guard pending == nil else { throw NativeHostError.overloaded }
        let remaining = ContinuousClock.now.duration(to: reviewAfter)
        if remaining > .zero {
            let (seconds, fraction) = remaining.components
            throw WidgetReviewDelay(seconds: Int(seconds) + (fraction > 0 ? 1 : 0))
        }
    }

    func review(_ session: WidgetExtensionSession, method: String, data: Data) async throws -> Bool {
        guard session.current else { throw NativeHostError.overloaded }
        try checkReviewAvailability()
        let text = try JSONDecoder().decode(WidgetExtensionReview.Arguments.self, from: data).text
        let request = WidgetExtensionProposal(id: UUID(), item: session.item, method: method,
                                              text: text, placement: session.placement)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending = WidgetExtensionReview(session, data, continuation)
                proposal = request
                pending?.timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(45)) } catch { return }
                    if self?.proposal == request { self?.finishReview(false) }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.proposal == request { self?.finishReview(false) }
            }
        }
    }

    func resolve(_ proposal: WidgetExtensionProposal, accepted: Bool, apply: @MainActor () -> Bool = { true }) async -> Bool {
        guard self.proposal == proposal, let pending else { return false }
        guard accepted, pending.session.current else { finishReview(false); return false }
        guard !pending.resolving else { return false }
        pending.resolving = true
        let response = try? await pending.session.call(proposal.method, arguments: String(decoding: pending.data, as: UTF8.self))
        guard self.pending === pending else { return false }
        pending.applying = response == pending.data && pending.session.current && !Task.isCancelled
        let result = pending.applying && apply()
        finishReview(result)
        return result
    }

    /// Only the confirmed native effect can capture this check. Delivery
    /// may run after a source review changes the catalog revision.
    func notificationCheck(_ reviewed: WidgetExtensionProposal, target: NativeTarget) -> (@MainActor () -> Bool)? {
        guard proposal == reviewed, pending?.applying == true, let binding, gateway?.current(target) == true,
              reviewed.method == "notifications.propose", reviewed.item.grants.contains(reviewed.method),
              reviewed.item.active?.manifest.permissions.contains(reviewed.method) == true else { return nil }
        return { [weak self] in
            guard let self, self.binding == binding, self.gateway?.scope == binding, self.catalogLoaded,
                  self.gateway?.current(target) == true,
                  let entry = self.items.first(where: { $0.id == reviewed.item.id }) else { return false }
            return entry.retainsMount(of: reviewed.item, on: reviewed.placement)
        }
    }

    private func finishReview(_ accepted: Bool) {
        guard let pending else { return }
        self.pending = nil
        reviewAfter = ContinuousClock.now.advanced(by: .seconds(accepted ? 2 : 30))
        proposal = nil
        pending.timeout?.cancel()
        pending.continuation.resume(returning: accepted)
    }
}
