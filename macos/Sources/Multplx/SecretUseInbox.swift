import Foundation
import Observation

/// Keep request state at the workspace level. Changing the Inbox filter or
/// closing a sheet must never authorize a request, repeat a claim or lose a
/// previously confirmed operation.
@MainActor @Observable final class SecretUseInbox {
    private var items: [SecretUseDecision] = []
    private var outcomes: [SecretUseReceipt] = []
    let presence: SecretUsePresence

    init() { presence = SecretUsePresence() }
    init(presence: SecretUsePresence) { self.presence = presence }

    var pending: [SecretUseTicket] {
        items.compactMap { $0.listed ? $0.ticket : nil }
    }

    func decision(for ticket: SecretUseTicket) -> SecretUseDecision? {
        items.first { $0.ticket == ticket && $0.visible }
    }

    func interrupted() {
        outcomes.removeAll()
        for item in items { item.deferIfPending() }
    }

    func recent(in host: NativeHostStore) -> [SecretUseReceipt] {
        guard presence.lease != nil else { return [] }
        return outcomes.filter { $0.matches(host) }
    }

    func deferred(_ ticket: SecretUseTicket) -> Bool {
        items.contains { $0.ticket == ticket && $0.stage == .deferred }
    }

    /// Only the explicitly labeled action can start a saved operation
    /// deferred while inactive. Ordinary activation and refresh cannot.
    func open(_ ticket: SecretUseTicket, runIfAllowed: Bool) async -> SecretUseDecision? {
        guard let item = items.first(where: { $0.ticket == ticket }), item.listed, item.ready,
              presence.resumeFromClick() else { return nil }
        if item.stage == .deferred {
            guard runIfAllowed else { return nil }
            await check(item, userIntent: true)
        }
        return decision(for: ticket)
    }

    private func check(_ item: SecretUseDecision, userIntent: Bool = false) async {
        guard let receipt = await item.checkSavedPermission(userIntent: userIntent) else { return }
        outcomes.insert(receipt, at: 0)
        if outcomes.count > 4 { outcomes.removeLast() }
        Task { [weak self, expires = receipt.expires, id = receipt.id] in
            try? await Task.sleep(until: expires, clock: .continuous)
            self?.outcomes.removeAll { $0.id == id }
        }
    }

    func invalidateReviews() {
        for item in items where item.replaceable { item.requireFreshReview() }
    }

    func observe(_ host: NativeHostStore, vault: WidgetSecretVault) {
        guard host.isReady, let snapshot = host.snapshot else { return }
        outcomes.removeAll { !$0.matches(host) }
        let ids = Set(snapshot.secretRequests.map(\.id))
        // Retain terminal decisions until the host confirms their absence.
        // A lagging snapshot cannot repeat a lost or rejected write.
        items.removeAll { !ids.contains($0.id) }
        for request in snapshot.secretRequests where request.phase == "pending" {
            guard let ticket = SecretUseTicket(request, in: host) else { continue }
            let previous = items.first { $0.id == request.id }
            if let previous {
                guard previous.ticket != ticket, previous.replaceable else { continue }
                // The main conversation can change while a worker waits. An
                // old review or automatic grant must not transfer to a new ticket.
                previous.invalidate()
                items.removeAll { $0 === previous }
            }
            guard let decision = SecretUseDecision(ticket, host: host, vault: vault, presence: presence,
                                                   requireReview: previous != nil) else { continue }
            items.append(decision)
        }
        for decision in items where decision.stage == .initial && presence.lease != nil {
            Task { await self.check(decision) }
        }
    }
}

@MainActor @Observable final class SecretUseDecision: Identifiable {
    enum Stage { case initial, deferred, checking, waiting, preparing, sending, closed }

    nonisolated let id: String
    let ticket: SecretUseTicket
    private let presence: SecretUsePresence
    private let host: NativeHostStore
    private let vault: WidgetSecretVault
    private let deadline: ContinuousClock.Instant
    private(set) var stage = Stage.initial
    private(set) var review: SecretActionReview?
    private(set) var pendingProgram: SecretLocalProgram?
    private(set) var unavailable = false
    private(set) var approving = false
    private(set) var outcome: SecretUseOutcome?

    init?(_ ticket: SecretUseTicket, host: NativeHostStore, vault: WidgetSecretVault,
          presence: SecretUsePresence, requireReview: Bool = false) {
        guard ticket.request.phase == "pending", let remaining = ticket.request.remaining else { return nil }
        id = ticket.id
        self.ticket = ticket
        self.host = host
        self.presence = presence
        self.vault = vault
        deadline = .now.advanced(by: min(remaining, .seconds(120)))
        if requireReview { stage = .waiting }
        else if presence.lease == nil { stage = .deferred }
        Task { [weak self, deadline] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            if let self, self.stage != .sending { self.close() }
        }
    }

    private var current: Bool { ContinuousClock.now < deadline && ticket.displayed(in: host) }

    var ready: Bool { current && host.isReady }
    func deferIfPending() { if stage == .initial { stage = .deferred } }

    var replaceable: Bool { stage != .sending && stage != .closed }
    var listed: Bool { (stage == .deferred && current) || visible }

    func invalidate() { if replaceable { close() } }

    func requireFreshReview() {
        guard replaceable else { return }
        review = nil
        pendingProgram = nil
        stage = .waiting
    }

    var visible: Bool {
        (stage == .waiting || stage == .preparing) && current
    }

    private func close() {
        review = nil
        pendingProgram = nil
        stage = .closed
    }

    @discardableResult func checkSavedPermission(userIntent: Bool = false) async -> SecretUseReceipt? {
        guard stage == .initial || (stage == .deferred && userIntent) else { return nil }
        guard let lease = presence.lease else { stage = .deferred; return nil }
        guard current else { stage = .waiting; return nil }
        stage = .checking
        let saved = try? await vault.savedAgentAction(alias: ticket.request.alias, requestID: id,
                                                       requester: ticket.requester, in: ticket.owner)
        let refreshed = await ticket.ready(in: host)
        guard stage == .checking else { return nil }
        guard refreshed, lease.current, ready else { stage = .waiting; return nil }
        if let saved, ticket.accepts(saved) {
            if saved.requiredApproval == .saved {
                stage = .sending
                let result = await ticket.perform(saved, approval: .saved, vault: vault, in: host, lease: lease)
                close()
                let receipt = SecretUseReceipt(ticket: ticket, recipient: saved.recipient, outcome: result)
                guard lease.current, receipt.matches(host) else { return nil }
                return receipt
            }
            if saved.requiredApproval == nil { review = saved }
        }
        stage = .waiting
        return nil
    }

    func edit() {
        guard stage == .waiting, ready else { return }
        review = nil
        pendingProgram = nil
        unavailable = false
    }

    func prepare(_ recipient: SecretActionRecipient) async {
        guard stage == .waiting, review == nil, current else { return }
        switch recipient {
        case .https(let url):
            guard SecretActionReview.validDestination(url) else { return }
            pendingProgram = nil
        case .local(let program):
            guard ticket.localAllowed else { return }
            // A file panel can complete before the sheet regains key status.
            // Retain only the selection. A new click must obtain a fresh lease
            // and revalidate the executable if preparation was interrupted.
            pendingProgram = program
        }
        guard ready, let lease = presence.lease else { return }
        stage = .preparing
        let value = try? await vault.agentAction(alias: ticket.request.alias, recipient: recipient, requestID: id,
                                                requester: ticket.requester, in: ticket.owner)
        let refreshed = await ticket.ready(in: host)
        guard stage == .preparing else { return }
        guard refreshed, lease.current, ready else { stage = .waiting; return }
        pendingProgram = nil
        if let value, value.requiredApproval == nil, value.recipient == recipient, ticket.accepts(value) {
            review = value
        } else {
            unavailable = true
        }
        stage = .waiting
    }

    /// The button captures the displayed object. A different review with
    /// identical text cannot inherit that button's authorization.
    func allow(_ displayed: SecretActionReview, always: Bool) async {
        guard stage == .waiting, ready, review === displayed, displayed.requiredApproval == nil,
              let lease = presence.lease else { return }
        approving = true
        stage = .sending
        outcome = await ticket.perform(displayed, approval: always ? .always : .once,
                                       vault: vault, in: host, lease: lease)
        close()
    }

    func deny() async {
        guard stage == .waiting, ready, presence.lease != nil else { return }
        stage = .sending
        await ticket.reject(in: host, unavailable: false)
        close()
    }
}
