import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Multplx

extension SecretEntryField {
    @MainActor func editTestDestination(_ text: String) throws {
        try #require(window?.makeFirstResponder(self) == true)
        let editor = try #require(currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try #require(byteCount == text.utf8.count)
    }
}

@MainActor struct SecretUseTests {
    private let destination = SecretActionRecipient.https("https://api.example.org/stats")
    private let sequence = ["claim", "private_https_execute", "finish"]

    @Test func switchingBackToHTTPSStartsWithAFreshEditor() async throws {
        let f = try await SecretUseFixture()
        let decision = try await f.decision()
        let view = HostedView(SecretUseSheet(decision: decision).environment(\.accessibilityEnabled, true),
                              width: 488, height: 454)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        func press(_ label: String) throws {
            let tab = try #require(view.widgetElements(scanVisibleContent: true).first { $0.label == label }?.frame)
            let rect = view.host.convert(view.window.convertFromScreen(tab), from: nil)
            try view.click(CGPoint(x: rect.midX, y: rect.midY))
        }
        try await view.wait(for: "HTTPS editor") { !view.views(SecretEntryField.self).isEmpty }
        try #require(view.views(SecretEntryField.self).first).submit?()
        try await view.wait(for: "invalid field") {
            view.widgetElements(scanVisibleContent: true).contains { $0.id == "secret-use-invalid-address" }
        }
        try press("Local program")
        try await view.wait(for: "local picker") { view.views(SecretEntryField.self).isEmpty }
        try press("HTTPS GET")
        try await view.wait(for: "fresh field") { !view.views(SecretEntryField.self).isEmpty }
        #expect(!view.widgetElements(scanVisibleContent: true).contains { $0.id == "secret-use-invalid-address" })
        #expect(await f.peer.calls.isEmpty)
    }

    @Test func correctedAddressStillRequiresReviewAndExplicitApproval() async throws {
        let f = try await SecretUseFixture()
        let decision = try await f.decision()
        let view = HostedView(SecretUseSheet(decision: decision).environment(\.accessibilityEnabled, true),
                              width: 488, height: 454)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        func warning() -> Bool {
            view.widgetElements(scanVisibleContent: true).contains { $0.id == "secret-use-invalid-address" }
        }
        try await view.wait(for: "agent address field") { !view.views(SecretEntryField.self).isEmpty }
        let field = try #require(view.views(SecretEntryField.self).first)
        field.submit?()
        try await view.wait(for: "empty agent destination") { warning() }
        try field.editTestDestination("https://api.example.org/stats")
        try await view.wait(for: "cleared agent warning") { !warning() }
        #expect(decision.review == nil)
        field.submit?()
        try await view.wait(for: "explicit agent review") { decision.review?.recipient == destination }
        #expect(await f.peer.calls.isEmpty)
    }

    @Test func resultKeepsTheReviewedThreadNameWhenItsTurnEnds() async throws {
        struct Review: View {
            let decision: SecretUseDecision
            let title: String
            var body: some View {
                // Once the turn ends, its exact target leaves the portfolio.
                SecretUseSheet(decision: decision, threadTitle: decision.outcome == nil ? title : nil)
            }
        }
        let f = try await SecretUseFixture()
        await f.peer.requestFromMatchingThreads()
        await f.host.refresh()
        let decision = try await f.decision()
        let snapshot = try PortfolioSnapshot(native: #require(f.host.snapshot), home: AgentFixture.home)
        let title = try #require(decision.ticket.threadTitle(in: snapshot))
        await decision.prepare(destination)
        let view = HostedView(Review(decision: decision, title: title).environment(\.accessibilityEnabled, true),
                              width: 488, height: 454)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        func text() -> String {
            view.widgetElements(scanVisibleContent: true).map { $0.label + " " + $0.value }.joined(separator: " ")
        }
        try await view.wait(for: "thread-specific approval") { text().contains(title) }
        let confirm = try #require(view.widgetElements().first { $0.id == "secret-use-once" })
        try confirm.press()
        try await view.wait(for: "action result") { text().contains("The action succeeded") }
        #expect(text().contains(title))
        #expect(await f.peer.calls == sequence)
    }

    @Test func duplicateThreadNameIdentifiesTheExactRequesterWithoutChangingPermission() async throws {
        let f = try await SecretUseFixture()
        await f.peer.requestFromMatchingThreads()
        await f.host.refresh()
        let decision = try await f.decision()
        var display = try #require(f.host.snapshot)
        let portfolio = try PortfolioSnapshot(native: display, home: AgentFixture.home)
        #expect(decision.ticket.threadTitle(in: portfolio) == "New conversation · 98CD")
        display.agents.removeLast()
        let stale = try PortfolioSnapshot(native: display, home: AgentFixture.home)
        #expect(decision.ticket.threadTitle(in: stale) == nil)
        await decision.prepare(destination)
        let review = try #require(decision.review)
        #expect(review.requester.name == "New conversation")
        #expect(review.requester == decision.ticket.requester)
        #expect(await f.peer.calls.isEmpty)
    }

    @Test func matchingDelegatesUseTheirChatLabelsOnlyForDisplay() async throws {
        let fixture = try await SecretUseFixture(child: true)
        let decision = try await fixture.decision()
        var display = try #require(fixture.host.snapshot)
        display.agents.append(NativeAgent(target: AgentFixture.target("chat-1234"), name: "Delegate",
                                          role: "implementer", provider: "two", state: "idle", parentID: "main"))
        let snapshot = try PortfolioSnapshot(native: display, home: AgentFixture.home)
        #expect(decision.ticket.threadTitle(in: snapshot) == "Delegate · hild")
        display.agents.removeAll { $0.target == decision.ticket.request.target }
        let stale = try PortfolioSnapshot(native: display, home: AgentFixture.home)
        #expect(decision.ticket.threadTitle(in: stale) == nil)
        #expect(decision.ticket.requester.name == "Delegate")
        #expect(await fixture.peer.calls.isEmpty)
    }

    @Test func reviewDeadlineUsesTheOriginalHostExpiryAcrossReopens() async throws {
        let f = try await SecretUseFixture()
        await f.peer.changePhase("pending", lifetime: 32_125)
        await f.host.refresh()
        f.presence.interrupted(Notification(name: NSApplication.willResignActiveNotification))
        let inbox = SecretUseInbox(presence: f.presence)
        inbox.observe(f.host, vault: f.vault)
        let ticket = try #require(inbox.pending.first)
        let expected = Date(timeIntervalSince1970: Double(ticket.request.deadline_ms) / 1_000)
        #expect(SecretReviewDeadline(ticket.request)?.expires == expected)
        let decision = try #require(await inbox.open(ticket, runIfAllowed: true))
        #expect(SecretReviewDeadline(decision)?.expires == expected)
        await decision.prepare(destination)
        let reopened = try #require(await inbox.open(ticket, runIfAllowed: false))
        #expect(SecretReviewDeadline(reopened)?.expires == expected)
        let displayed = try #require(reopened.review)
        await reopened.allow(displayed, always: false)
        #expect(SecretReviewDeadline(reopened)?.expires == nil)
    }

    @Test(arguments: [false, true])
    func shortReviewFitsWhileLongDestinationsScrollBeforeApproval(_ long: Bool) async throws {
        let fixture = try await SecretUseFixture()
        let decision = try await fixture.decision()
        let path = long ? String(repeating: "reports/", count: 24) : ""
        let address = "https://api.example.org/" + path + "stats"
        await decision.prepare(.https(address))
        let review = try #require(decision.review)
        #expect(review.recipient.reviewDestination == address)

        let sheet = SecretUseSheet(decision: decision)
        let host = NSHostingView(rootView: sheet)
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        func viewport(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.compactMap { viewport(in: $0) }.first
        }
        let scroll = try #require(viewport(in: host))
        // A detached scroll view can report a zero-size document. Measure its
        // actual content independently at the same width and text style.
        let width = scroll.bounds.width - SecretUseSheet.reviewGutter.width
        let document = NSHostingView(rootView: sheet.reviewDocument.frame(width: width)
            .font(.astra(.body)).buttonStyle(AstraButtonStyle()))
        let height = document.fittingSize.height
        #expect(host.window == nil && document.window == nil)
        #expect(height > 0 && scroll.bounds.height > 0)
        #expect((height > scroll.bounds.height) == long)
        #expect(await fixture.peer.calls.isEmpty)
    }

    @Test(arguments: [true, false])
    func onceRequiresFreshReviewAndNeverCarriesDestinationInDecisions(_ child: Bool) async throws {
        let fixture = try await SecretUseFixture(permission: "workspace_edit", child: child)
        let decision = try await fixture.decision()
        #expect(decision.visible)
        #expect(!decision.ticket.localAllowed)
        #expect((decision.ticket.actor != decision.ticket.owner) == child)
        await decision.prepare(.https("https://api.example.org/stats?invalid"))
        #expect(decision.review == nil)
        await decision.prepare(destination)
        let old = try #require(decision.review)
        decision.edit()
        #expect(decision.review == nil)
        await decision.prepare(destination)
        let displayed = try #require(decision.review)
        await decision.allow(old, always: true)
        #expect(await fixture.peer.calls.isEmpty)
        await decision.allow(displayed, always: false)
        await decision.allow(displayed, always: true)
        #expect(decision.outcome == .succeeded)
        #expect(await fixture.peer.calls == sequence)
        await fixture.peer.next(permission: "workspace_edit")
        await fixture.host.refresh()
        let another = try await fixture.decision()
        #expect(another.visible)
        #expect(another.review?.recipient == destination)
        await another.deny()
        #expect(await fixture.peer.calls == sequence + ["decline"])
    }

    @Test func alwaysNeedsFreshClaimAndOnlyMatchesThisExactRequester() async throws {
        let fixture = try await SecretUseFixture(child: true)
        #expect(try await fixture.approve(destination, always: true) == "succeeded")
        await fixture.peer.next()
        await fixture.host.refresh()
        let automatic = try await fixture.decision()
        await automatic.checkSavedPermission()
        #expect(!automatic.visible)
        #expect(await fixture.peer.calls == sequence + sequence)

        await fixture.peer.next(principal: "b")
        await fixture.host.refresh()
        let other = try await fixture.decision()
        #expect(other.visible && other.review == nil)
        await fixture.peer.next(permission: "workspace_edit")
        await fixture.host.refresh()
        let lesser = try await fixture.decision()
        #expect(lesser.visible && lesser.review == nil)
        #expect(await fixture.peer.calls == sequence + sequence)
    }

    @Test func settingsCanRequireReviewAgainAndRevokeTheDisplayedSuggestion() async throws {
        let f = try await SecretUseFixture()
        #expect(try await f.approve(destination, always: true) == "succeeded")
        let record = try #require(try await f.vault.list(in: f.owner).first)
        let permission = try #require(try await f.vault.listAgentPermissions(for: record, in: f.owner).first)
        try await f.vault.setMode(.ask, for: permission, record: record, in: f.owner)
        await f.peer.next()
        await f.host.refresh()
        let decision = try await f.decision()
        let displayed = try #require(decision.review)
        let updated = try #require(try await f.vault.list(in: f.owner).first)
        let ask = try #require(try await f.vault.listAgentPermissions(for: updated, in: f.owner).first)
        try await f.vault.revoke(ask, record: updated, in: f.owner)
        await decision.allow(displayed, always: true)
        #expect(await f.peer.calls == sequence + ["unavailable"])
        #expect(decision.outcome == .unavailable)
    }

    @Test func approvalLimitIsVisibleAndNeverFallsBackToExecuting() async throws {
        let f = try await SecretUseFixture()
        for principal in "0123456789abcdef" {
            await f.peer.next(principal: String(principal))
            await f.host.refresh()
            let outcome = try await f.approve(destination, always: true)
            #expect(outcome == "succeeded")
        }
        await f.peer.next(principal: "ab")
        await f.host.refresh()
        let full = try await f.decision()
        await full.prepare(destination)
        let proposed = try #require(full.review)
        await full.allow(proposed, always: true)
        #expect(full.outcome == .permissionLimit)
        #expect(await f.peer.calls.filter { $0 == "private_https_execute" }.count == 16)
        await f.peer.next(principal: "ab")
        await f.host.refresh()
        let once = try await f.approve(destination)
        #expect(once == "succeeded")
    }

    @Test func rotationBreaksAutomaticAccessAndInvalidatesCurrentReview() async throws {
        let f = try await SecretUseFixture()
        let decision = try await f.decision()
        await decision.prepare(destination)
        let displayed = try #require(decision.review)
        let original = try #require(try await f.vault.list(in: f.owner).first)
        try await f.vault.rotate(original, input: WidgetSecretInput(UUID().uuidString), in: f.owner)
        await decision.allow(displayed, always: true)
        #expect(await f.peer.calls == ["unavailable"])
        await f.peer.next()
        await f.host.refresh()
        let next = try await f.decision()
        #expect(next.visible && next.review == nil)
    }

    @Test func automaticDriverClaimsOnlyOnceWithoutOpeningInbox() async throws {
        let f = try await SecretUseFixture()
        let status = try await f.approve(destination, always: true)
        #expect(status == "succeeded")
        let inbox = SecretUseInbox(presence: f.presence)
        f.host.addObserver { [weak host = f.host, weak inbox, vault = f.vault] _ in
            if let host { inbox?.observe(host, vault: vault) }
        }
        await f.peer.next()
        await f.host.refresh()
        inbox.observe(f.host, vault: f.vault)
        inbox.observe(f.host, vault: f.vault)
        for _ in 0..<200 {
            if await f.peer.outcome != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(inbox.pending.isEmpty)
        #expect(await f.peer.outcome == "succeeded")
        #expect(await f.peer.calls == sequence + sequence)
    }

    @Test func dormantAutomaticRequestRequiresFreshLabeledForegroundIntent() async throws {
        let f = try await SecretUseFixture()
        #expect(try await f.approve(destination, always: true) == "succeeded")
        f.presence.interrupted(Notification(name: NSApplication.willResignActiveNotification))
        let inbox = SecretUseInbox(presence: f.presence)
        await f.peer.next()
        await f.host.refresh()
        inbox.observe(f.host, vault: f.vault)
        #expect(inbox.pending.count == 1)
        #expect(await f.peer.calls == sequence)
        f.presence.activated(Notification(name: NSApplication.didBecomeActiveNotification))
        inbox.observe(f.host, vault: f.vault)
        let ticket = try #require(inbox.pending.first)
        #expect(inbox.deferred(ticket))
        _ = await inbox.open(ticket, runIfAllowed: false)
        #expect(await f.peer.calls == sequence)
        _ = await inbox.open(ticket, runIfAllowed: true)
        _ = await inbox.open(ticket, runIfAllowed: true)
        for _ in 0..<200 {
            if await f.peer.outcome != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await f.peer.outcome == "succeeded")
        #expect(await f.peer.calls == sequence + sequence)
    }

    @Test func foregroundLossAfterClaimDoesNotStoreOrExecute() async throws {
        let f = try await SecretUseFixture()
        let decision = try await f.decision()
        await decision.prepare(destination)
        let displayed = try #require(decision.review)
        f.presence.interrupted(Notification(name: NSApplication.willResignActiveNotification))
        await decision.allow(displayed, always: true)
        #expect(await f.peer.calls.isEmpty)
        f.presence.activated(Notification(name: NSApplication.didBecomeActiveNotification))
        await f.peer.beforeClaimReply { [presence = f.presence] in
            await MainActor.run {
                presence.interrupted(Notification(name: NSApplication.willResignActiveNotification))
                presence.activated(Notification(name: NSApplication.didBecomeActiveNotification))
            }
        }
        await decision.allow(displayed, always: true)
        #expect(await f.peer.calls == ["claim", "finish"])
        #expect(await f.peer.outcome == "unavailable")
        let record = try #require(try await f.vault.list(in: f.owner).first)
        #expect(try await f.vault.listAgentPermissions(for: record, in: f.owner).isEmpty)
    }

    @Test func interruptedWorkerRequestGetsFreshReviewOnlyAfterWake() async throws {
        let f = try await SecretUseFixture(child: true)
        let inbox = SecretUseInbox(presence: f.presence)
        inbox.observe(f.host, vault: f.vault)
        for _ in 0..<200 {
            if let ticket = inbox.pending.first, inbox.decision(for: ticket) != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let ticket = try #require(inbox.pending.first)
        let old = try #require(inbox.decision(for: ticket))
        await old.prepare(destination)
        let displayed = try #require(old.review)
        f.presence.interrupted(Notification(name: .widgetSecretSessionDidLock))
        inbox.invalidateReviews()
        await f.host.revalidateAfterWake()
        // Same key window, no new didBecomeActive event after display sleep.
        inbox.observe(f.host, vault: f.vault)
        await old.allow(displayed, always: true)
        let replacement = try #require(inbox.pending.first)
        #expect(replacement.id == ticket.id)
        #expect(replacement != ticket)
        let current = try #require(await inbox.open(replacement, runIfAllowed: false))
        #expect(current.review == nil)
        #expect(await f.peer.calls.isEmpty)
        await current.deny()
        #expect(await f.peer.calls == ["decline"])
    }

    @Test func unknownAliasAndInvalidModesCannotExecute() async throws {
        let f = try await SecretUseFixture()
        await f.peer.next(alias: "personal")
        await f.host.refresh()
        let missing = try await f.decision()
        await missing.prepare(destination)
        #expect(missing.unavailable && missing.review == nil)
        await missing.deny()
        for mode in ["read_only", "unknown"] {
            await f.peer.next(permission: mode)
            await f.host.refresh()
            let request = try #require(f.host.snapshot?.secretRequests.first)
            #expect(SecretUseTicket(request, in: f.host) == nil)
        }
        #expect(await f.peer.calls == ["decline"])
    }

    @Test(arguments: ["main", "actor", "role", "claimed", "removed", "expired", "wake", "disconnected"])
    func projectionOrAuthorityChangesInvalidateOpenReview(_ change: String) async throws {
        let f = try await SecretUseFixture(child: true)
        let decision = try await f.decision()
        await decision.prepare(destination)
        let review = try #require(decision.review)
        switch change {
        case "main": await f.peer.replaceAccount(0)
        case "actor": await f.peer.replaceAccount(1)
        case "role": await f.peer.setActorRole("reviewer")
        case "claimed": await f.peer.changePhase("claimed", lifetime: 20_000)
        case "removed": await f.peer.remove()
        case "expired": await f.peer.changePhase("pending", lifetime: 0)
        case "wake": await f.host.revalidateAfterWake()
        default: f.host.finishSession()
        }
        await f.host.refresh()
        if change == "claimed" {
            let claimed = try #require(f.host.snapshot?.secretRequests.first)
            #expect(SecretReviewDeadline(claimed)?.expires == nil)
        }
        await decision.allow(review, always: true)
        #expect(!decision.visible)
        #expect(await f.peer.calls.isEmpty)
    }

    @Test(arguments: [SecretUsePeer.Fault.lostClaim, .lostExecution, .lostFinish, .replacedClaim, .expireClaim, .staleAccount])
    func noReplayOrSuccessAfterAnUnconfirmedOrStaleClaim(_ failure: SecretUsePeer.Fault) async throws {
        let f = try await SecretUseFixture()
        let decision = try await f.decision()
        await decision.prepare(destination)
        let displayed = try #require(decision.review)
        await f.peer.interrupt(failure)
        await decision.allow(displayed, always: false)
        await decision.allow(displayed, always: true)
        if failure == .lostExecution || failure == .lostFinish {
            #expect(await f.peer.calls == sequence)
            #expect(decision.outcome == .unconfirmed)
        } else {
            #expect(await f.peer.calls == ["claim"])
            #expect(decision.outcome == .unavailable)
        }
        for diagnostic in f.host.diagnostics {
            #expect(!diagnostic.summary.contains("example.org"))
            #expect(!diagnostic.summary.contains(decision.id))
        }
    }

    @Test func sameCursorEventsReachApprovalsAndNeverBecomeOfflinePrompts() async throws {
        let f = try await SecretUseFixture()
        await f.peer.remove()
        await f.host.refresh()
        let inbox = SecretUseInbox(presence: f.presence)
        f.host.addObserver { [weak host = f.host, vault = f.vault] _ in
            if let host { inbox.observe(host, vault: vault) }
        }
        await f.peer.next()
        await f.peer.announce()
        for _ in 0..<200 where inbox.pending.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let ticket = try #require(inbox.pending.first)
        let snapshot = try #require(f.host.snapshot)
        #expect(snapshot.cursor == 1)
        #expect(snapshot.questions.isEmpty)
        for category in InboxCategory.allCases {
            let items = InboxListProjection(category: category, search: "work", rows: [], requests: [],
                                            snapshot: snapshot, secrets: inbox.pending)
            #expect(items.entries.count == (category == .permission || category == .all ? 1 : 0))
        }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = NativeHostCache(home: root.appending(path: "home"))
        await cache.save(snapshot)
        let offline = try #require(await cache.load())
        #expect(offline.secretRequests.isEmpty)
        let data = try Data(contentsOf: root.appending(path: "History/last-workspace.json"))
        #expect(data.range(of: Data(ticket.id.utf8)) == nil)
        let item = try #require(inbox.decision(for: ticket))
        await item.deny()
        #expect(inbox.pending.isEmpty)
        #expect(await f.peer.calls == ["decline"])
    }

    private func waitForRead(_ fixture: SecretUseFixture) async throws {
        for _ in 0..<200 {
            if await fixture.peer.held { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeHostError.timedOut
    }

    @Test(arguments: [false, true])
    func cursorLagRetainsReviewWithoutAuthority(_ invalidate: Bool) async throws {
        let f = try await SecretUseFixture(child: true)
        let decision = try await f.decision()
        await decision.prepare(destination)
        let displayed = try #require(decision.review)
        await f.peer.advanceCursor(invalidate: invalidate)
        try await waitForRead(f)
        #expect(decision.visible)
        #expect(!decision.ready)
        #expect(decision.review === displayed)
        await decision.allow(displayed, always: false)
        #expect(await f.peer.calls.isEmpty)
        await f.peer.release()
        await f.host.refresh()
        #expect(decision.visible == !invalidate)
        await decision.allow(displayed, always: false)
        let expected = invalidate ? [] : sequence
        #expect(await f.peer.calls == expected)
    }

    @Test(arguments: [false, true])
    func finishWaitsForProjectionAndRechecksTheClaim(_ invalidate: Bool) async throws {
        let f = try await SecretUseFixture(child: true)
        let decision = try await f.decision()
        await decision.prepare(destination)
        let displayed = try #require(decision.review)
        await f.peer.delayFinish(invalidate: invalidate)
        let send = Task { await decision.allow(displayed, always: false) }
        try await waitForRead(f)
        try await Task.sleep(for: .milliseconds(40))
        #expect(await f.peer.calls == ["claim", "private_https_execute"])
        #expect(decision.outcome == nil)
        #expect(SecretReviewDeadline(decision)?.expires == nil)
        await f.peer.release()
        await send.value
        let expected = invalidate ? ["claim", "private_https_execute"] : sequence
        #expect(await f.peer.calls == expected)
        #expect(decision.outcome == (invalidate ? .unconfirmed : .succeeded))
    }

    @Test(arguments: ["success", "failure", "ambiguous", "missing", "stale"])
    func savedOutcomeIsBriefNativeAndBoundToItsViewer(_ example: String) async throws {
        let f = try await SecretUseFixture(child: true)
        #expect(try await f.approve(destination, always: true) == "succeeded")
        let inbox = SecretUseInbox(presence: f.presence)
        #expect(inbox.recent(in: f.host).isEmpty)
        await f.peer.next()
        await f.host.refresh()
        switch example {
        case "failure": await f.peer.interrupt(.rejected)
        case "ambiguous": await f.peer.interrupt(.ambiguous)
        case "missing": await f.peer.interrupt(.lostFinish)
        case "stale": await f.peer.interrupt(.staleAccount)
        default: break
        }
        inbox.observe(f.host, vault: f.vault)
        for _ in 0..<200 {
            if !inbox.recent(in: f.host).isEmpty || f.host.snapshot?.widgetSecretScope != f.owner { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let recent = inbox.recent(in: f.host)
        if example == "stale" {
            #expect(recent.isEmpty)
            return
        }
        let receipt = try #require(recent.first)
        #expect(recent.count == 1)
        #expect(receipt.heading == "Automatic secret use · HTTPS GET")
        let expected: SecretUseOutcome = example == "success" ? .succeeded : example == "failure" ? .failed : .unconfirmed
        #expect(receipt.outcome == expected)
        #expect((receipt.outcome.caution != nil) == (example != "success"))
        #expect(!receipt.matches(f.host, now: receipt.expires))
        let items = InboxListProjection(category: .permission, search: "", rows: [], requests: [],
                                        snapshot: f.host.snapshot, outcomes: recent)
        #expect(items.entries.count == 1)
        #expect(inbox.pending.isEmpty)
        await f.peer.replaceAccount(1)
        await f.host.refresh()
        #expect(inbox.recent(in: f.host).isEmpty)
    }
}
