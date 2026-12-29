import AppKit
import Combine

@MainActor final class ProviderConnections: ObservableObject {
    // A chat stream advances the host cursor on every frame. Only changes
    // to the reviewed connection or its availability affect these controls.
    private struct Presentation: Equatable {
        let providers: [NativeProviderInfo]
        let recipient: String?
        let target: NativeTarget?
        let live: Bool
        let problem: NativeHostError?
    }
    private var lastPresentation: Presentation?
    private(set) lazy var updates = ProviderUpdates(self)
    private var updatesAllowed: @MainActor () -> Bool = { true }

    func canUpdateProvider(_ provider: ChatHarness) -> Bool {
        updatesAllowed() && active == nil && !changingPlan && !signingOut && pendingSignOut == nil && refreshingUsage == nil &&
            recovering == nil && lookup[provider] == nil && reviewedProviders.isEmpty
    }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let provider: String
        var path: String?
        var expectedVersion: String?
        var installWithHomebrew: Bool?
        var authSource: String?
        var preview: Bool?
        var connectID: String?
        var account: String?
    }

    struct AccountReview: Identifiable, Equatable {
        let id = UUID().uuidString
        fileprivate let target: NativeTarget
        fileprivate let account: String
        fileprivate let version: String
        let source: ProviderSignIn
        let display: String
        let provider: ChatHarness
        let planApproved: Bool
    }

    private struct Login {
        let target: NativeTarget
        let provider: ChatHarness
        let id: String
        let version: String
        let source: ProviderSignIn
        var authorization: URL?
    }

    enum Browser { case ready, waiting, failed }
    enum Discovery: Equatable {
        case checking, complete(ProviderScan), failed

        var scan: ProviderScan? {
            if case .complete(let scan) = self { return scan }
            return nil
        }
    }
    @Published private(set) var browser: Browser?
    @Published private var discoveries: [ChatHarness: Discovery] = [:]
    private var lookupTarget: [ChatHarness: NativeTarget] = [:]
    private var lookup: [ChatHarness: Task<Void, Never>] = [:]
    private var lastLookup: Task<Void, Never>?
    private let choose: @MainActor (ChatHarness) async -> URL?
    @Published private(set) var refreshingUsage: ChatHarness?
    @Published private(set) var recovering: ChatHarness?
    @Published private(set) var verifying: AccountReview?
    @Published private var usageFailure: [ChatHarness: String] = [:]
    private var pendingUsage: [ChatHarness: AccountReview] = [:]
    @Published private(set) var changingPlan = false
    @Published private(set) var signingOut = false
    @Published private(set) var pendingSignOut: AccountReview?
    @Published private(set) var active: ChatHarness?
    @Published private(set) var reviewedProviders: [ChatHarness] = []
    private var remaining: [ProviderSetup] = []
    @Published private var messages: [ChatHarness: String] = [:]
    private(set) weak var host: NativeHostStore?
    private let open: @MainActor (URL) -> Bool
    private let loginTimeout: Duration
    private var preparation: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var login: Login?
    private var cancelled = false

    init(loginTimeout: Duration = .seconds(300),
         choose: @escaping @MainActor (ChatHarness) async -> URL? = { await ProviderPrompt.pickPackage($0) },
         open: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.loginTimeout = loginTimeout
        self.choose = choose
        self.open = open
    }

    func bind(host: NativeHostStore, updatesAllowed: @escaping @MainActor () -> Bool = { true }) {
        guard self.host == nil else { return }
        self.host = host
        self.updatesAllowed = updatesAllowed
        host.addObserver { [weak self] snapshot in
            guard let self, let host = self.host else { return }
            let presentation = Presentation(providers: snapshot.providers, recipient: snapshot.main?.provider,
                                            target: snapshot.main?.target,
                                            live: host.hasLiveSnapshot, problem: host.problem)
            if self.lastPresentation != presentation {
                self.lastPresentation = presentation
                self.objectWillChange.send()
            }
            self.observeLogin()
            self.reconcileSignOut()
            self.updates.observe()
            for harness in ChatHarness.allCases { self.discover(harness) }
        }
    }

    // Serialize registry checks. Each provider gets one non-interactive preview
    // per host attachment. A disconnect or failed check never starts login.
    private func discover(_ harness: ChatHarness, again: Bool = false) {
        guard let host, host.isReady, let target = host.snapshot?.main?.target,
              let original = info(harness), original.canUseCLI, original.automaticUpdate == nil,
              updates.working != harness else { return }
        if let previous = lookupTarget[harness],
           previous.homeID == target.homeID && previous.ownerID == target.ownerID && !again { return }
        guard lookup[harness] == nil else { return }
        lookupTarget[harness] = target
        guard original.needsPackage || original.canPreview else { return }
        discoveries[harness] = .checking
        let previous = lastLookup
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer {
                self.lookup[harness] = nil
                self.updates.observe()
                if self.discoveries[harness] == .checking { self.discoveries[harness] = .failed }
                // A new host attachment gets its own scan. A changed chat or
                // revision must never silently redirect this one.
                if let current = host.snapshot?.main?.target, current.ownerID != target.ownerID {
                    self.discover(harness)
                }
            }
            guard await self.discoveryIsCurrent(harness, original: original, target: target) else { return }
            var scan = ProviderScan(candidate: nil)
            do {
                if original.needsPackage {
                    scan = try await ProviderCandidate.detect(harness, host: host, target: target)
                    guard await self.discoveryIsCurrent(harness, original: original, target: target) else {
                        throw NativeHostError.stale
                    }
                    guard original.account == nil, let candidate = scan.candidate, candidate.requiresDownload != true else {
                        self.discoveries[harness] = .complete(scan)
                        return
                    }
                    try await self.adopt(harness, target: target, path: candidate.path, expected: candidate.version)
                }
                if self.info(harness)?.canPreview == true {
                    try await self.checkAccount(harness, target: target)
                } else if original.needsPackage && self.info(harness)?.accountSource == .cli {
                    self.messages[harness] = "Review the new CLI in Updates & recovery. Messages stay paused until verification."
                }
                self.discoveries[harness] = .complete(scan)
            } catch {
                if host.snapshot?.main?.target == target {
                    self.discoveries[harness] = scan.candidate == nil ? .failed : .complete(scan)
                    self.messages[harness] = (error as? NativeHostError)?.message ?? "Couldn’t check the CLI. Try again."
                }
            }
        }
        lookup[harness] = task
        lastLookup = task
    }

    private func discoveryIsCurrent(_ provider: ChatHarness, original: NativeProviderInfo, target: NativeTarget) async -> Bool {
        guard let host, host.hasLiveSnapshot else { return false }
        if !host.isReady { await host.refresh() }
        guard host.snapshot?.main?.target == target, info(provider) == original else { return false }
        if host.isReady { return true }
        // Another notification can overtake that refresh while discovery is
        // queued or scanning. Join the scheduled snapshot and recheck both
        // inputs before proceeding. Never repeat adoption or an account check.
        guard let current = await host.readySnapshot(for: target) else { return false }
        return current.main?.target == target && current.providers.first(where: { $0.id == provider.rawValue }) == original
    }

    func preview(_ provider: ChatHarness) {
        guard active == nil, !signingOut, pendingSignOut == nil,
              !changingPlan, refreshingUsage == nil, info(provider)?.canPreview == true else { return }
        messages[provider] = nil
        discover(provider, again: true)
    }

    func previewFinished(_ provider: ChatHarness) async {
        await lookup[provider]?.value
    }

    private func checkAccount(_ provider: ChatHarness, target: NativeTarget) async throws {
        guard let host, host.isReady, host.snapshot?.main?.target == target, info(provider)?.canPreview == true
        else { throw NativeHostError.stale }
        let request = Request(target: target, provider: provider.rawValue, authSource: "cli", preview: true)
        let receipt: NativeReceipt = try await host.request("connect", request)
        guard receipt.status == "saved", host.snapshot?.main?.target == target else { throw NativeHostError.stale }
    }

    private func adopt(_ provider: ChatHarness, target: NativeTarget, path: String, expected: String? = nil,
                       install: Bool = false) async throws {
        guard let host, host.isReady, host.snapshot?.main?.target == target,
              let original = info(provider), original.canChoosePackage else { throw NativeHostError.stale }
        let request = Request(target: target, provider: provider.rawValue, path: path, expectedVersion: expected,
                              installWithHomebrew: install ? true : nil)
        let receipt: NativeReceipt = try await host.request("adopt_provider", request)
        // An unrelated account check can advance the cursor while the adoption
        // snapshot is in flight. Join the scheduled read, then verify that the
        // entire adopted record and its target survived. Never repeat the write.
        guard receipt.status == "saved", let adopted = host.snapshot, adopted.cursor >= receipt.cursor,
              adopted.main?.target == target, let current = info(provider), current.account == original.account,
              current.canPreview || (current.accountSource == .cli && current.account != nil),
              expected == nil || expected == "unversioned" || current.version == expected,
              let confirmed = await host.readySnapshot(for: target), confirmed.main?.target == target,
              confirmed.providers.first(where: { $0.id == provider.rawValue }) == current else {
            throw NativeHostError(code: "unconfirmed", message: "The installation changed. Check the CLI again.")
        }
    }

    var setup: ProviderSetup { setup(for: .codex) }
    var currentProvider: ChatHarness {
        host?.snapshot?.main.flatMap { ChatHarness(rawValue: $0.provider) } ?? .codex
    }
    var availableProviders: [ChatHarness] {
        ChatHarness.allCases.filter { info($0)?.supportsSetup == true && info($0)?.state != "unavailable" }
    }

    func setup(for harness: ChatHarness) -> ProviderSetup {
        ProviderSetup(target: host?.hasLiveSnapshot == true ? host?.snapshot?.main?.target : nil,
                      provider: info(harness), discovery: discoveries[harness] ?? .failed,
                      browser: active == harness ? browser : nil, active: active == harness,
                      cancelling: cancelled,
                      notice: notice(harness), hostError: host?.problem?.message,
                      harness: harness, blocked: active != nil && active != harness,
                      recovering: recovering == harness)
    }

    func connectDisplayedAccounts(_ reviews: [ProviderSetup]) {
        guard let first = reviews.first, let target = first.target, let host else { return }
        if host.isReady { connectSelected(reviews); return }
        Task {
            guard await host.readySnapshot(for: target) != nil,
                  reviews.allSatisfy({ setup(for: $0.harness) == $0 }) else {
                messages[first.harness] = "Review the current accounts and try again."
                return
            }
            connectSelected(reviews)
        }
    }

    func connectSelected(_ reviews: [ProviderSetup]) {
        let providers = reviews.map(\.harness)
        guard updates.working == nil, reviewedProviders.isEmpty, active == nil, !changingPlan, !signingOut, refreshingUsage == nil,
              pendingSignOut == nil, host?.isReady == true, reviews.count > 1,
              Set(providers).count == reviews.count,
              reviews.allSatisfy({ $0.canConnectTogether && setup(for: $0.harness) == $0 }) else { return }
        reviewedProviders = providers
        remaining = reviews
        connectNext()
    }

    // Each host request has its own receipt and completion snapshot. A failed
    // provider never grants a replacement account or suppresses another CLI.
    private func connectNext() {
        while !remaining.isEmpty {
            let review = remaining.removeFirst()
            let provider = review.harness
            if setup(for: provider) == review {
                prepare(provider, action: .connect)
                if active != nil { return }
            }
            messages[provider] = "The workspace or CLI account changed. Review the current account before connecting."
        }
    }

    func endReview() {
        guard active == nil else { return }
        remaining.removeAll()
        reviewedProviders.removeAll()
        updates.observe()
    }

    // Presentation tolerates cursor lag only. The action path below requires
    // both a fresh projection and the identical reviewed setup.
    func showsAction(_ action: ProviderSetup.Action, from review: ProviderSetup) -> Bool {
        let provider = review.harness
        guard updates.working == nil, !changingPlan, !signingOut, pendingSignOut == nil, refreshingUsage == nil else { return false }
        switch action {
        case .cancel, .open: return active == provider
        case .guide: return true
        case .check: return active == nil
        default: break
        }
        guard host?.hasLiveSnapshot == true, active == nil, recovering == nil else { return false }
        switch action {
        case .verifyAccount: return displayedAccount(provider)?.source == .cli
        case .approvePlan: return provider == .cursor && displayedAccount(provider) != nil
        case .refreshUsage: return showsRefreshUsage(provider)
        case .recoverInstallation: return review.recovery != nil
        default: return true
        }
    }

    func canSelect(_ action: ProviderSetup.Action, from review: ProviderSetup) -> Bool {
        guard showsAction(action, from: review) else { return false }
        switch action {
        case .cancel, .guide: return true
        case .check: return host?.isReady == true || host?.hasLiveSnapshot != true
        default: return host?.isReady == true
        }
    }

    func selectDisplayedAction(_ action: ProviderSetup.Action, from review: ProviderSetup) {
        guard setup(for: review.harness) == review, review.offers(action), showsAction(action, from: review) else { return }
        if canSelect(action, from: review) { select(action, from: review); return }
        guard let host, let target = review.target else { return }
        Task {
            guard await host.readySnapshot(for: target) != nil,
                  setup(for: review.harness) == review, canSelect(action, from: review) else {
                if active == nil { messages[review.harness] = "Check the latest connection and try again." }
                return
            }
            select(action, from: review)
        }
    }

    func select(_ action: ProviderSetup.Action, from review: ProviderSetup) {
        let harness = review.harness
        guard setup(for: harness) == review, review.offers(action), canSelect(action, from: review) else { return }
        switch action {
        case .recoverInstallation:
            // Needs a separate confirmation bound to the exact review.
            return
        case .recheckInstallation:
            Task { await self.updateInstallation(review, confirmed: false) }
        case .refreshUsage:
            guard let account = reviewAccount(harness) else { return }
            Task {
                guard self.setup(for: harness) == review else { return }
                self.messages[harness] = "Refreshing usage…"
                let confirmed = await self.refreshUsage(harness, reviewed: account)
                guard self.matches(account) else {
                    self.messages[harness] = "Usage refresh could not be confirmed. Check the current connection."
                    return
                }
                if confirmed {
                    self.messages[harness] = self.info(harness)?.reason ?? "Usage refreshed."
                } else {
                    self.messages[harness] = self.usageMessage(harness) ?? "Usage refresh could not be confirmed. Try again."
                }
            }
        case .verifyAccount:
            guard let account = reviewAccount(harness) else { return }
            Task {
                guard self.setup(for: harness) == review else { return }
                if !(await self.verify(account)), self.verifying == nil, self.notice(harness) == nil {
                    self.messages[harness] = "Verification could not start. Check the current connection."
                }
            }
        case .approvePlan:
            guard let account = reviewSignOut(.cursor) else { return }
            Task { await self.changePlan(account, approved: true) }
        case .open: openSignIn()
        case .guide:
            if let url = harness.installGuide, open(url) { return }
            messages[harness] = "Couldn’t open the installer in your browser. Try again or choose an installed CLI."

        case .check:
            messages[harness] = nil
            if host?.isReady == true, let info = info(harness), info.needsPackage || info.canPreview {
                discover(harness, again: true)
            } else {
                Task { await self.refresh() }
            }
        case .cancel: cancel()
        case .connect, .review, .choose, .install: prepare(harness, action: action)
        }
    }

    func updateInstallation(_ review: ProviderSetup, confirmed: Bool) async {
        let provider = review.harness
        guard let target = review.target, await host?.readySnapshot(for: target) != nil else {
            messages[provider] = "Review the current installation and try again."
            return
        }
        guard updates.working == nil, recovering == nil, active == nil, !signingOut, pendingSignOut == nil,
              !changingPlan, refreshingUsage == nil, let host, host.isReady,
              host.snapshot?.main?.target == target else { return }
        guard setup(for: provider) == review else {
            messages[provider] = "The installation or saved work changed. Review the current status."
            return
        }
        let action: UpdateRequest.Action
        if confirmed {
            guard let request = review.recovery, request.target == target else { return }
            action = request.action.confirmed()
        } else {
            guard review.offers(.recheckInstallation) else { return }
            action = .init(kind: "recheck")
        }
        recovering = provider
        messages[provider] = confirmed ? "Verifying the installation and saved work…" : "Rechecking the installation…"
        defer { recovering = nil; updates.observe() }
        do {
            let receipt: NativeReceipt = try await host.request("update", UpdateRequest(target: target, action: action))
            guard host.isReady, host.snapshot?.main?.target == target, let current = info(provider),
                  review.stillBound(to: current, target: target) else { throw NativeHostError.stale }
            if receipt.status == "pending" {
                messages[provider] = "Verification is pending. Check Updates & recovery before resuming."
            } else if receipt.status != "saved" {
                messages[provider] = "Recovery is unconfirmed. Check Updates & recovery before resuming."
            } else if current.executionHold?.installationHold == true {
                messages[provider] = "Installation checked. Further review is required."
            } else if current.executionBlocked {
                messages[provider] = current.reason ?? "Review the remaining provider requirements before resuming."
            } else {
                messages[provider] = "Installation verified. Review the queue before resuming saved work."
            }
        } catch {
            if host.isReady { await host.refresh() }
            guard host.snapshot?.main?.target == target else {
                messages[provider] = nil
                return
            }
            messages[provider] = (error as? NativeHostError)?.message
                ?? "Couldn’t confirm the installation. Check Updates & recovery before resuming."
        }
    }

    func info(_ provider: ChatHarness) -> NativeProviderInfo? {
        host?.snapshot?.providers.first { $0.id == provider.rawValue }
    }

    func status(_ provider: ChatHarness) -> ProviderStatus {
        guard let host, host.snapshot != nil else { return .checking }
        return host.hasLiveSnapshot ? ProviderAccount(info(provider)).status : .unknown
    }

    func models(_ provider: ChatHarness) -> [String] {
        status(provider) == .connected && info(provider)?.executionBlocked != true ? ProviderAccount(info(provider)).models : []
    }

    func notice(_ provider: ChatHarness) -> String? { messages[provider] }

    func message(_ provider: ChatHarness) -> String? {
        notice(provider) ?? host?.problem?.message ?? info(provider)?.reason
    }

    func refresh(rescan: Bool = false) async {
        await host?.refresh()
        if active == nil && !signingOut && pendingSignOut == nil {
            messages.removeAll()
            if rescan {
                for harness in ChatHarness.allCases where lookup[harness] == nil {
                    discover(harness, again: true)
                }
            }
        }
    }

    func reviewAccount(_ provider: ChatHarness = .codex) -> AccountReview? {
        guard host?.isReady == true else { return nil }
        return displayedAccount(provider)
    }

    /// Keeps the account controls mounted during a routine cursor refresh.
    /// Every action rechecks readiness and the reviewed account at submission.
    func displayedAccount(_ provider: ChatHarness) -> AccountReview? {
        guard updates.working != provider, !changingPlan, !signingOut, active == nil, pendingSignOut == nil, refreshingUsage == nil, recovering != provider,
              let host, host.hasLiveSnapshot,
              let target = host.snapshot?.main?.target, let original = info(provider),
              original.state == "connected" || status(provider) == .verificationRequired,
              let source = original.accountSource, original.allows(source) || original.needsMigration,
              let account = original.account, !account.isEmpty,
              let version = original.version, !version.isEmpty else { return nil }
        return AccountReview(target: target, account: account, version: version, source: source,
                             display: ProviderAccount(original).display, provider: provider, planApproved: original.planApproved)
    }

    func reviewSignOut(_ provider: ChatHarness = .codex) -> AccountReview? { reviewAccount(provider) }

    func changePlan(_ review: AccountReview, approved: Bool) async {
        struct Plan: Encodable, Sendable {
            let target: NativeTarget
            let provider, account, authSource: String
            let approved: Bool
        }
        guard review.provider == .cursor, review.source == .cli, review.planApproved != approved,
              reviewAccount(.cursor) != nil, matches(review), let host,
              status(.cursor) == (approved ? .planReview : .connected) else { return }
        changingPlan = true
        defer { changingPlan = false; updates.observe() }
        messages[.cursor] = nil
        do {
            let plan = Plan(target: review.target, provider: "cursor", account: review.account,
                            authSource: review.source.rawValue, approved: approved)
            let receipt: NativeReceipt = try await host.request("approve_plan", plan)
            guard receipt.status == "saved", host.isReady, host.snapshot?.main?.target == review.target,
                  let current = info(.cursor), current.account == review.account, current.accountSource == review.source,
                  current.version == review.version, current.planApproved == approved,
                  status(.cursor) == (approved ? .connected : .planReview) else { throw NativeHostError.stale }
        } catch {
            messages[.cursor] = "Couldn’t confirm Cursor plan access. Check the account and finish active work before trying again."
        }
    }

    func clearUsage(_ provider: ChatHarness) {
        pendingUsage[provider] = nil
        usageFailure[provider] = nil
    }

    func showsRefreshUsage(_ provider: ChatHarness) -> Bool {
        info(provider)?.executionHold?.installationHold != true &&
            [.connected, .planReview].contains(status(provider)) && displayedAccount(provider) != nil
    }

    func canRefreshUsage(_ provider: ChatHarness) -> Bool {
        host?.isReady == true && showsRefreshUsage(provider)
    }

    func refreshDisplayedUsage(_ review: AccountReview) async {
        guard await host?.readySnapshot(for: review.target) != nil, matches(review) else {
            usageFailure[review.provider] = "Review the current account and check usage again."
            return
        }
        _ = await refreshUsage(review.provider, reviewed: review)
    }

    func stopUsingPlan(_ review: AccountReview) async {
        guard await host?.readySnapshot(for: review.target) != nil, matches(review) else {
            messages[review.provider] = "Review the current account before changing plan access."
            return
        }
        await changePlan(review, approved: false)
    }

    func disconnectDisplayedAccount(_ review: AccountReview) async {
        guard await host?.readySnapshot(for: review.target) != nil else {
            messages[review.provider] = "Review the current connection before disconnecting."
            return
        }
        await signOut(review)
    }

    func usageMessage(_ provider: ChatHarness) -> String? {
        usageFailure[provider]
    }

    func refreshUsage(_ provider: ChatHarness) async {
        _ = await refreshUsage(provider, reviewed: nil)
    }

    private func refreshUsage(_ provider: ChatHarness, reviewed: AccountReview?) async -> Bool {
        guard canRefreshUsage(provider), let host, let current = reviewAccount(provider),
              reviewed.map({ matches($0) }) != false else { return false }
        let review = pendingUsage[provider] ?? current
        guard matches(review) else {
            pendingUsage[provider] = nil
            usageFailure[provider] = "The account or workspace changed. Check usage again."
            return false
        }
        refreshingUsage = provider
        defer { refreshingUsage = nil; updates.observe() }
        let previous = info(provider)?.usage?.observedAtMs
        do {
            let response = try await host.refreshUsage(target: review.target, provider: provider.rawValue,
                                                       account: review.account, discovery: false, id: review.id)
            if response.status == "pending" {
                pendingUsage[provider] = review
                usageFailure[provider] = "Usage refresh is pending. Check again for the result."
                return false
            }
            clearUsage(provider)
            guard response.status == "saved", matches(review) else { throw NativeHostError.stale }
            if let sample = info(provider)?.usage {
                guard sample.observedAtMs >= (previous ?? 0) else { throw NativeHostError.stale }
                if sample.allowed == nil && sample.primary == nil && sample.secondary == nil && sample.details?.hasUsage != true {
                    usageFailure[provider] = "The provider didn’t report account limits. Check the provider dashboard."
                    return false
                }
                if reviewed != nil && sample.observedAtMs == previous {
                    usageFailure[provider] = "No newer usage reading was reported. Check the provider dashboard for limits."
                    return false
                }
                return true
            } else {
                usageFailure[provider] = "The provider didn’t report current usage. Check your provider dashboard for limits."
            }
        } catch {
            pendingUsage[provider] = nil
            usageFailure[provider] = "Couldn’t refresh usage. Check provider diagnostics before relying on an earlier reading."
            await host.refresh()
        }
        return false
    }

    /// For SwiftUI identity only. A verifying host replaces the account with
    /// its probe ID until the receipt. Never treat this as a live binding.
    func diagnosticsAccount(_ provider: ChatHarness) -> String? {
        guard let current = info(provider) else { return nil }
        guard current.state == "connecting", current.account == nil,
              let verifying, verifying.provider == provider, verifying.id == current.connectID,
              verifying.target == host?.snapshot?.main?.target,
              verifying.version == current.version, verifying.source == current.accountSource else {
            return current.account
        }
        return verifying.account
    }

    @discardableResult
    func verify(_ review: AccountReview) async -> Bool {
        let provider = review.provider
        guard updates.working != provider, let host, !changingPlan, active == nil, refreshingUsage == nil, pendingSignOut == nil, !signingOut,
              recovering != provider, info(provider)?.executionHold?.installationHold != true,
              review.source == .cli, [.connected, .verificationRequired, .planReview].contains(status(provider)), matches(review) else { return false }
        verifying = review
        refreshingUsage = provider
        messages[provider] = "Checking the original account…"
        defer {
            verifying = nil
            refreshingUsage = nil
            updates.observe()
        }
        do {
            let receipt: NativeReceipt = try await host.request("verify_account",
                Request(target: review.target, provider: provider.rawValue, account: review.account), id: review.id)
            // Cursor drops plan permission when the login becomes uncertain.
            // Verifying the original identity never authorizes charges.
            guard receipt.status == "saved", host.isReady, status(provider) == .connected || (provider == .cursor && status(provider) == .planReview),
                  let current = info(provider), current.version == review.version,
                  current.accountSource == review.source, host.snapshot?.main?.target == review.target,
                  current.account == review.account || (provider == .claude && current.verifiedFrom == review.account &&
                      current.account?.isEmpty == false && current.state == "connected") else {
                throw NativeHostError.stale
            }
            messages[provider] = nil
            clearUsage(provider)
            return true
        } catch {
            await host.refresh()
            messages[provider] = info(provider)?.reason ?? "Couldn’t verify the original account. Check the sign-in or disconnect it in Settings."
            return false
        }
    }

    private func matches(_ review: AccountReview) -> Bool {
        guard let host, host.isReady, review.target == host.snapshot?.main?.target,
              let current = info(review.provider), current.version == review.version else { return false }
        return current.account == review.account && current.accountSource == review.source &&
            ProviderAccount(current).display == review.display && current.planApproved == review.planApproved
    }

    private func reconcileSignOut() {
        guard !signingOut, let pendingSignOut, let host, host.isReady else { return }
        let current = info(pendingSignOut.provider)
        if pendingSignOut.target != host.snapshot?.main?.target ||
            (current?.account != nil && !matches(pendingSignOut)) {
            self.pendingSignOut = nil
            messages[pendingSignOut.provider] = "The workspace or account changed. Check the current account before continuing."
        }
    }

    /// Only an explicit pending receipt permits checking the same request again.
    /// Never create a second operation to check an uncertain result.
    func signOut(_ review: AccountReview) async {
        guard updates.working != review.provider, !changingPlan, !signingOut, active == nil, refreshingUsage == nil, let host, host.isReady else { return }
        if let pendingSignOut {
            guard review == pendingSignOut, host.snapshot?.main?.target == review.target else { return }
        } else {
            guard matches(review), info(review.provider)?.state == "connected" ||
                    status(review.provider) == .verificationRequired else {
                messages[review.provider] = "The workspace or account changed. Review the current account before disconnecting."
                return
            }
        }
        clearUsage(review.provider)
        signingOut = true
        defer { signingOut = false; updates.observe() }
        messages[review.provider] = "Disconnecting…"
        do {
            let response: NativeReceipt = try await host.request("disconnect",
                Request(target: review.target, provider: review.provider.rawValue, account: review.account), id: review.id)
            if response.status == "pending" {
                pendingSignOut = review
                messages[review.provider] = "Disconnect is pending. Check again before connecting another account."
                return
            }
            pendingSignOut = nil
            guard response.status == "saved", host.isReady, let current = info(review.provider),
                  host.snapshot?.main?.target == review.target, current.account == nil, current.authSource == nil,
                  current.models.isEmpty, ["signed_out", "installed"].contains(current.state)
            else { throw NativeHostError.stale }
            messages[review.provider] = "Disconnected from Multplx. Your CLI sign-in is unchanged."
        } catch {
            pendingSignOut = nil
            messages[review.provider] = "Disconnect couldn’t be confirmed. Check your account and finish active work before trying again."
        }
    }

    private func prepare(_ provider: ChatHarness, action: ProviderSetup.Action) {
        guard !changingPlan, active == nil, !signingOut, refreshingUsage == nil, pendingSignOut == nil,
              let host, host.isReady, let target = host.snapshot?.main?.target,
              let original = info(provider), original.canUseCLI else { return }
        clearUsage(provider)
        active = provider
        cancelled = false
        messages[provider] = nil
        preparation = Task { [self] in
            defer { preparation = nil }
            do {
                guard !cancelled else { throw CancellationError() }
                if action != .connect {
                    let path: String
                    var expected: String?
                    switch action {
                    case .install: path = ""
                    case .review(let copy):
                        path = copy.path
                        expected = copy.version
                    case .choose:
                        guard let url = await choose(provider), url.isFileURL else { throw CancellationError() }
                        path = url.path
                    default: throw NativeHostError.stale
                    }
                    guard !cancelled, original == info(provider) else { throw NativeHostError.stale }
                    messages[provider] = action == .install ? "Installing \(provider.packageName)…" : "Verifying \(provider.packageName)…"
                    try await adopt(provider, target: target, path: path, expected: expected, install: action == .install)
                    // The scan describes the former executable after a manual choice.
                    discoveries[provider] = .complete(ProviderScan(candidate: nil))
                    guard !cancelled else { throw CancellationError() }
                    if info(provider)?.canPreview == true {
                        try await checkAccount(provider, target: target)
                        finish(nil)
                    } else {
                        finish("Review the new CLI in Updates & recovery. Messages stay paused until verification.")
                    }
                    return
                }
                guard let version = original.version, !version.isEmpty else { throw NativeHostError.stale }
                let id = UUID().uuidString
                messages[provider] = "Connecting \(provider.packageName)…"
                let receipt = try await host.connect(original, target: target, id: id)
                guard receipt.status == "saved", receipt.id == id else { throw NativeHostError.stale }
                login = Login(target: target, provider: provider, id: id, version: version, source: .cli)
                if cancelled { endLogin("Connection cancelled.") }
                else {
                    deadline = Task { [weak self, loginTimeout] in
                        do { try await Task.sleep(for: loginTimeout) } catch { return }
                        self?.endLogin("Sign-in expired. Connect again when ready.")
                    }
                    observeLogin()
                }
            } catch {
                let failure = (error as? NativeHostError)?.message ?? "Couldn’t verify the CLI. Check the installation and try again."
                finish(cancelled || error is CancellationError ? "Connection cancelled." : failure)
            }
        }
    }

    private func observeLogin() {
        guard let login else { return }
        if let host, host.hasLiveSnapshot && !host.isReady { return }
        guard let host, host.isReady, host.snapshot?.main?.target == login.target,
              let current = info(login.provider), current.version == login.version else {
            finish("The workspace or provider changed. Check the connection again.")
            return
        }
        if current.state != "connecting" {
            finish([.connected, .planReview].contains(status(login.provider)) ? nil : current.reason ?? "Couldn’t verify the account and model list.")
            return
        }
        guard current.connectID == login.id else {
            finish("The sign-in request changed. Check the connection again.")
            return
        }
        guard current.accountSource == login.source else {
            endLogin("The requested sign-in method couldn’t be confirmed.")
            return
        }
        guard let raw = current.loginURL else {
            if browser != nil { browser = nil }
            return
        }
        guard let url = ProviderAccount.authorizationURL(raw, provider: login.provider),
              login.authorization == nil || login.authorization == url else {
            endLogin("The sign-in page couldn’t be verified. Start again.")
            return
        }
        if browser == nil {
            self.login?.authorization = url
            browser = .ready
            messages[login.provider] = "Continue in your browser to sign in to ChatGPT."
        }
    }

    private func openSignIn() {
        guard let login, login.source == .cli, let url = login.authorization, browser != nil, !cancelled,
              let host, host.isReady, host.snapshot?.main?.target == login.target,
              let current = info(login.provider), current.state == "connecting", current.accountSource == .cli,
              current.connectID == login.id, current.version == login.version,
              current.loginURL == url.absoluteString else { return }
        if open(url) {
            browser = .waiting
            messages[login.provider] = "Checking your sign-in… This page updates automatically."
        } else {
            browser = .failed
            messages[login.provider] = "Couldn’t open your browser. Try opening auth.openai.com again."
        }
    }

    func cancel() {
        guard let active, !cancelled else { return }
        remaining.removeAll()
        cancelled = true
        if login != nil { endLogin("Connection cancelled.") }
        else { messages[active] = "Cancelling setup… Waiting for the current check to finish." }
    }

    private func endLogin(_ message: String) {
        guard let login else { return }
        cancelled = true
        self.login = nil
        browser = nil
        deadline?.cancel()
        messages[login.provider] = "Cancelling sign-in…"
        Task {
            guard let host, host.isReady, host.snapshot?.main?.target == login.target,
                  info(login.provider)?.connectID == login.id,
                  let reply: NativeReceipt = try? await host.request("cancel_login",
                    Request(target: login.target, provider: login.provider.rawValue, connectID: login.id)),
                  reply.status == "saved" else {
                finish("Cancellation is unconfirmed. Check the account again.")
                return
            }
            if login.provider != .codex {
                finish("Stopped checking sign-in. Close any browser sign-in window separately.")
            } else {
                finish(message)
            }
        }
    }

    private func finish(_ message: String?) {
        deadline?.cancel()
        deadline = nil
        login = nil
        browser = nil
        if let active { messages[active] = message }
        active = nil
        if !remaining.isEmpty { connectNext() }
        updates.observe()
    }
}
