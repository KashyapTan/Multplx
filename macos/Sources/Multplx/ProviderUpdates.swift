import Foundation

/// One operation at a time. Only the live host may offer an automatic step.
/// Installing software always requires a separate, reviewed button press.
@MainActor final class ProviderUpdates {
    struct Offer: Equatable, Sendable, Decodable {
        let channel, expected: String

        func installer(for provider: ChatHarness) -> String? {
            guard expected.utf8.count == 64, expected.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            switch channel {
            case "homebrew": return ProviderScan.location(channel)
            case "codex_native" where provider == .codex: return "Codex"
            case "claude_native" where provider == .claude: return "Claude Code"
            case "cursor_native" where provider == .cursor: return "Cursor"
            default: return nil
            }
        }
    }

    struct Review: Equatable {
        let provider: ChatHarness
        let target: NativeTarget
        let account, source, version: String?
        let offer: Offer
        let installer: String
    }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let provider: String
        var account: String?
        var expected: String?
    }

    // Do not treat routine cursor advances, usage readings or a new chat
    // turn as permission to repeat an uncertain write.
    private struct Binding: Equatable {
        let home, owner, conversation: String
        let session, account, source: String?
        init(_ snapshot: NativeHostSnapshot, _ target: NativeTarget, _ info: NativeProviderInfo) {
            home = target.homeID
            owner = target.ownerID
            conversation = target.conversationID
            session = snapshot.workspaceSessionID
            account = info.account
            source = info.authSource
        }
    }

    private struct Step: Equatable {
        let binding: Binding
        let action: String
        let version, expected: String?
    }

    private struct Outcome {
        let step: Step
        let message: String
        var refused: Refusal?
        var superseding: Step?
        var waitForPath: ArchiveRetry?
    }

    private struct ArchiveRetry {
        let target: NativeTarget
        let before: UUID
    }

    private struct Refusal {
        let cursor: UInt64
        let count: Int
        let notSent: Bool
        let archiveRetried: Bool
        let at = ContinuousClock.now
    }

    private weak var connections: ProviderConnections?
    private var outcomes: [ChatHarness: Outcome] = [:]
    private(set) var working: ChatHarness?
    private var activation: Task<Void, Never>?
    var observePath: (@escaping @MainActor @Sendable (CursorArchivePath.Status) -> Void) -> AnyObject = { CursorArchivePath($0) }
    private var pathObservation: AnyObject?
    private var pathAllowed = false
    private var outage = UUID()
    private var pathID = UUID()
    private var delayed: [ChatHarness: Task<Void, Never>] = [:]

    init(_ connections: ProviderConnections) { self.connections = connections }

    func becameActive() async {
        guard let host = connections?.host, host.hasLiveSnapshot else { return }
        if let activation { return await activation.value }
        let refresh = Task<Void, Never> {
            defer { activation = nil }
            await host.refreshAfterProviderChange()
            observe(foreground: true)
        }
        activation = refresh
        await refresh.value
    }

    private func archiveAllowed(_ provider: ChatHarness, _ action: String) -> Bool {
        guard provider == .cursor, action == "adopt" else { return true }
        if pathObservation == nil {
            let id = UUID()
            pathID = id
            pathObservation = observePath { [weak self] status in
                guard let self, self.pathID == id else { return }
                let wasAvailable = self.pathAllowed
                if status == .offline { self.outage = UUID() }
                self.pathAllowed = status == .available
                guard self.pathObservation != nil, self.pathAllowed != wasAvailable else { return }
                self.connections?.objectWillChange.send()
                if self.pathAllowed { Task { await self.becameActive() } }
            }
        }
        return pathAllowed
    }

    private func step(_ provider: ChatHarness) -> Step? {
        guard let host = connections?.host, host.hasLiveSnapshot, let snapshot = host.snapshot,
              let target = snapshot.main?.target, let info = connections?.info(provider),
              let action = info.automaticUpdate, ["adopt", "recover", "verify"].contains(action),
              info.canUseCLI, info.authSource == "cli", info.account?.isEmpty == false, info.connectID == nil else { return nil }
        return Step(binding: Binding(snapshot, target, info), action: action,
                    version: info.version, expected: info.recoveryExpected)
    }

    func busy(_ provider: ChatHarness) -> Bool {
        guard let snapshot = connections?.host?.snapshot else { return true }
        if snapshot.modelRequests.contains(where: { $0.target.taskID == "main" }) { return true }
        return snapshot.chatAgents.contains {
            $0.provider == provider.rawValue && !$0.archived &&
                ($0.target.turnID != nil || ["starting", "busy", "stopping"].contains($0.state))
        }
    }

    func message(_ provider: ChatHarness) -> String? {
        if provider == .cursor, step(provider)?.action == "adopt", pathObservation != nil, !pathAllowed {
            return "Waiting for an unrestricted connection to verify the Cursor release."
        }
        guard let host = connections?.host, host.hasLiveSnapshot,
              let snapshot = host.snapshot, let target = snapshot.main?.target,
              let info = connections?.info(provider), let result = outcomes[provider],
              result.step.binding == Binding(snapshot, target, info),
              working == provider || result.step.action != "install" ||
                (info.version == result.step.version && result.step.expected == info.providerUpdate?.expected) else { return nil }
        return result.message
    }

    func review(_ provider: ChatHarness) -> Review? {
        guard let host = connections?.host, host.hasLiveSnapshot,
              let target = host.snapshot?.main?.target, let info = connections?.info(provider),
              info.automaticUpdate == nil, info.connectID == nil, info.canUseCLI,
              !info.needsPackage, info.version?.isEmpty == false,
              let offer = info.providerUpdate, let installer = offer.installer(for: provider) else { return nil }
        return Review(provider: provider, target: target, account: info.account, source: info.authSource,
                      version: info.version, offer: offer, installer: installer)
    }

    func canInstall(_ provider: ChatHarness) -> Bool {
        working == nil && connections?.canUpdateProvider(provider) == true && !busy(provider)
    }

    // Foreground, discovery and cursor notifications converge here. No polling.
    func observe(foreground: Bool = false, excluding: ChatHarness? = nil) {
        guard working == nil, let host = connections?.host, host.isReady, let snapshot = host.snapshot else { return }
        if pathObservation != nil, step(.cursor)?.action != "adopt" {
            pathID = UUID()
            pathObservation = nil
            pathAllowed = false
        }
        for provider in ChatHarness.allCases where provider != excluding {
            guard let current = step(provider) else {
                // A pending probe or another recovery can temporarily hide
                // an offer. Absence alone cannot resolve a lost receipt.
                if let old = outcomes[provider], let info = connections?.info(provider), info.state != "connecting" {
                    let resolved = old.step.action == "install" ? message(provider) == nil :
                        (!info.executionBlocked || info.account == nil)
                    if resolved { outcomes[provider] = nil }
                }
                continue
            }
            guard canInstall(provider), archiveAllowed(provider, current.action) else { continue }
            if let old = outcomes[provider] {
                guard old.superseding != current else { continue }
                if let wait = old.waitForPath {
                    guard current.binding == old.step.binding else { continue }
                    // A manual repair can supersede an offline comparison.
                    // Only repeating that comparison requires a new route.
                    if current.action == "adopt" {
                        guard current == old.step, snapshot.main?.target == wait.target, wait.before != outage else { continue }
                    }
                } else if old.step == current {
                    guard let refusal = old.refused,
                          refusal.cursor < snapshot.cursor || (refusal.notSent && excluding == nil) ||
                            (foreground && refusal.at.duration(to: .now) >= .seconds(2)) else { continue }
                    if waitingToRetry(provider, refusal) { continue }
                }
            }
            guard let target = snapshot.main?.target else { return }
            run(provider, target: target, initial: current, install: nil)
            return
        }
    }

    // Other sessions can still own the CLI after the foreground agent
    // finishes. Coalesce newer events without polling a busy host.
    private func waitingToRetry(_ provider: ChatHarness, _ refusal: Refusal) -> Bool {
        guard refusal.count > 1 else { return false }
        let deadline = refusal.at.advanced(by: .milliseconds(refusal.count == 2 ? 250 : 3_000))
        guard deadline > .now else { return false }
        if delayed[provider] == nil {
            delayed[provider] = Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled else { return }
                self?.delayed[provider] = nil
                self?.observe(foreground: true)
            }
        }
        return true
    }

    func install(_ reviewed: Review) {
        let provider = reviewed.provider
        guard canInstall(provider), let host = connections?.host, host.isReady,
              review(provider) == reviewed, let snapshot = host.snapshot, let info = connections?.info(provider)
        else { return }
        let current = Step(binding: Binding(snapshot, reviewed.target, info), action: "install",
                           version: reviewed.version, expected: reviewed.offer.expected)
        run(provider, target: reviewed.target, initial: current, install: reviewed)
    }

    private func run(_ provider: ChatHarness, target: NativeTarget, initial: Step, install: Review?) {
        let previous = outcomes[provider]?.step == initial ? outcomes[provider] : nil
        let retryingArchive = previous?.waitForPath != nil || previous?.refused?.archiveRetried == true
        let refusals = previous?.refused?.count ?? 0
        delayed.removeValue(forKey: provider)?.cancel()
        working = provider
        outcomes[provider] = Outcome(step: initial, message: install == nil ? "Checking the updated CLI…" : "Updating the CLI…")
        connections?.objectWillChange.send()
        Task {
            var reconsider = false
            defer {
                working = nil
                connections?.objectWillChange.send()
                observe(excluding: reconsider ? nil : provider)
            }
            guard let host = connections?.host, host.isReady, host.snapshot?.main?.target == target else {
                outcomes[provider] = nil
                return
            }
            var current = initial
            var submittedCursor: UInt64 = 0
            var priorOutage = outage
            var seen = Set<String>()
            do {
                while true {
                    let manual = current.action == "install"
                    guard !busy(provider), connections?.canUpdateProvider(provider) == true,
                          manual || archiveAllowed(provider, current.action) else {
                        outcomes[provider] = nil
                        return
                    }
                    guard seen.insert(current.action).inserted,
                          (manual ? review(provider) == install : step(provider) == current) else {
                        outcomes[provider] = Outcome(step: current, message: "Check this CLI in Updates & recovery.")
                        return
                    }
                    submittedCursor = host.snapshot?.cursor ?? 0
                    priorOutage = outage
                    let id = UUID().uuidString
                    let request = Request(target: target, provider: provider.rawValue,
                                          account: manual ? nil : current.binding.account,
                                          expected: manual ? current.expected : nil)
                    let receipt: NativeReceipt = try await host.request(manual ? "update_provider_cli" : "sync_provider",
                                                                       request, id: id)
                    guard receipt.id == id, receipt.status == "saved",
                          let latest = await host.readySnapshot(for: target), latest.main?.target == target,
                          latest.cursor >= receipt.cursor, let info = connections?.info(provider),
                          Binding(latest, target, info) == initial.binding else { throw NativeHostError.stale }
                    guard let next = step(provider) else {
                        if install != nil {
                            let result = Step(binding: initial.binding, action: "install",
                                              version: info.version, expected: info.providerUpdate?.expected)
                            let message = info.executionBlocked || info.version == nil
                                ? "Update finished. Review the CLI connection."
                                : (info.version == initial.version ? "No newer CLI was installed." : "CLI update finished.")
                            outcomes[provider] = Outcome(step: result, message: message)
                        } else {
                            outcomes[provider] = nil
                        }
                        return
                    }
                    current = next
                    outcomes[provider] = Outcome(step: current, message: "Checking the updated CLI…")
                    connections?.objectWillChange.send()
                }
            } catch {
                let code = (error as? NativeHostError)?.code
                // This fault exclusively means the public comparison failed
                // before publication. A fresh route alone is insufficient:
                // require an observed outage and the original reviewed target.
                if provider == .cursor, current.action == "adopt", code == "verification_offline",
                   !retryingArchive, step(provider) == current, host.snapshot?.main?.target == target {
                    outcomes[provider] = Outcome(step: current,
                        message: "Couldn’t verify Cursor. Reconnect or check the installation in Updates & recovery.",
                        waitForPath: ArchiveRetry(target: target, before: priorOutage))
                    if outage != priorOutage && pathAllowed { Task { await self.becameActive() } }
                    return
                }
                let notSent = code == "not_sent" || code == "overloaded"
                let safe = (code == "busy" || notSent) && current.action != "install"
                let message = safe ? "Waiting to check the updated CLI." : code == "busy"
                    ? "Finish active work before updating this CLI."
                    : "Couldn’t confirm the CLI update. Check the installation in Updates & recovery."
                reconsider = safe && (host.snapshot?.cursor ?? 0) > submittedCursor
                let refusal = safe ? Refusal(cursor: submittedCursor,
                    count: current == initial ? refusals + 1 : 1, notSent: notSent, archiveRetried: retryingArchive) : nil
                let latest = step(provider)
                outcomes[provider] = Outcome(step: current, message: message, refused: refusal,
                    superseding: latest != current ? latest : nil)
            }
        }
    }
}
