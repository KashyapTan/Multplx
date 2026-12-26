import Foundation
import Observation
import Testing
import UserNotifications
@testable import Multplx

private actor ReviewPeer: NativeHostTransport {
    private struct Call: Decodable {
        let op: String
        let target: NativeTarget?
        let category: String?
        let scoped: Bool?
    }

    private struct Reply: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var page: NativeEventPage?
    }

    var cursor: UInt64 = 1
    var reads = 0
    var delivered = Set<String>()
    var read = false
    var extra = 0
    var state = "completed"
    var revision: UInt64 = 2
    var delayed = false
    var legacy = false
    func omitDeliveryBit() { legacy = true }
    var held: CheckedContinuation<Void, Never>?
    private var observer: (@Sendable (NativeHostChange) -> Void)?

    func update(_ delivered: Set<String>, read: Bool = false, extra: Int = 0,
                state: String = "completed", revision: UInt64 = 2, delay: Bool = false) {
        cursor += 1
        self.delivered = delivered
        self.read = read
        self.extra = extra
        self.state = state
        self.revision = revision
        delayed = delay
    }

    func disconnect() { observer?(.disconnected(.disconnected)) }
    func resume() { held?.resume(); held = nil }
    var waiting: Bool { held != nil }

    static func agent(_ name: String, state: String = "completed", revision: UInt64 = 2) -> NativeAgent {
        NativeAgent(target: AgentFixture.target(name, revision: revision), name: name, role: "worker",
                    provider: "test", state: state)
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        observer = observe
        let call = try JSONDecoder().decode(Call.self, from: request)
        var snapshot = NativeHostSnapshot(ownerID: "owner", homeID: "home-main", cursor: cursor,
                                          service: "foreground", readOnly: false, observedAtMs: 0)
        snapshot.agents = [Self.agent("main", state: "idle"), Self.agent("api"),
                           Self.agent("ui", state: state, revision: revision)]
        if !legacy {
            for index in snapshot.agents.indices {
                let id = snapshot.agents[index].id
                snapshot.agents[index].parentDelivered = delivered.contains(id)
            }
        }
        snapshot.inboxCounts = NativeEventCounts(questions: 1, approvals: 1,
            results: extra + (read ? 0 : state == "completed" ? 2 : 1))
        let encoder = JSONEncoder()
        if call.op == "hello" || call.op == "snapshot" {
            return try encoder.encode(Reply(id: id, type: "snapshot", snapshot: snapshot))
        }
        guard call.op == "read_events", call.scoped == true, call.category == "result",
              let target = call.target, let agent = snapshot.agents.first(where: { $0.target == target })
        else { Issue.record("Unexpected request"); throw NativeHostError.invalidFrame }
        reads += 1
        let done = agent.state == "completed"
        let accepted = delivered.contains(agent.id)
        let task = NativeEventTask(target: target, role: agent.role, name: agent.name, state: agent.state,
            evidenceID: done ? agent.id : nil, verified: done, delivered: accepted, dependencies: [])
        let result = NativeEvent(id: agent.id, origin: target, target: target, category: "result", kind: "result",
            status: accepted ? "delivered" : "verified", text: "Private report", actor: "agent",
            evidenceID: agent.id, verified: done, delivered: accepted, read: read)
        let page = NativeEventPage(ownerID: snapshot.ownerID, homeID: snapshot.homeID, cursor: cursor,
                                   counts: .init(), events: done ? [result] : [], task: task)
        if delayed {
            delayed = false
            await withCheckedContinuation { held = $0 }
        }
        return try encoder.encode(Reply(id: id, type: "events", page: page))
    }
}

@MainActor @Observable private final class ReviewFixture {
    let domain = "ReviewTests.\(UUID())"
    let peer = ReviewPeer()
    let host: NativeHostStore
    let defaults: UserDefaults
    var enabled = true
    var sent = [UNNotificationRequest]()
    var store: ReviewGroupsStore!
    var notices: Notices!
    let pins = ["api", "ui"].map { ReviewPin(AgentFixture.target($0)) }

    init() {
        host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                               transport: peer)
        defaults = UserDefaults(suiteName: domain)!
    }

    func start() async {
        notices = Notices(defaults: defaults, delivery: .init(available: true, authorize: { true },
            add: { [weak self] in self?.sent.append($0) }, remove: { _ in }))
        await notices.setEnabled(true)
        await host.refresh()
        store = ReviewGroupsStore(defaults: defaults)
        store.bind(host: host, notices: notices, enabled: { [weak self] in self?.enabled == true }, stale: { false })
    }

    func save() throws -> ReviewGroup {
        let key = try #require(store.storageKey)
        try #require(store.save(pins, replacing: nil, in: key))
        return try #require(store.groups.first)
    }

    func until(_ check: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !(await check()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(4))
        }
    }

    func clean() { defaults.removePersistentDomain(forName: domain) }
}

@MainActor struct ReviewGroupsWidgetTests {
    @Test func previewOnlyOffersComparisonAfterAllResultsArrive() {
        let target = AgentFixture.target("api")
        let result = NativeEvent(id: "a", origin: target, category: "result", kind: "result", status: "delivered",
                                 text: "Result", actor: "agent", verified: true, delivered: true)
        let ready = ReviewMember(status: "Verified and delivered", result: result)
        let waiting = ReviewMember(status: "Running")
        let missing = ReviewMember(status: "Unavailable", unavailable: true)
        #expect(ReviewProgress(members: [ready, ready]).previewAction == "Compare 2 results")
        #expect(ReviewProgress(members: [waiting, waiting]).previewAction == "Waiting for 2 results")
        #expect(ReviewProgress(members: [waiting, ready]).previewAction == "Waiting for 1 result")
        #expect(ReviewProgress(members: [missing, ready]).previewAction == "Check task status")
    }

    @Test func exactDeliveriesAlertOnceWithUnreadOriginalsAndUnrelatedResults() async throws {
        let f = ReviewFixture()
        defer { f.clean() }
        await f.peer.update(["api"], read: true, state: "busy")
        await f.start()
        let group = try f.save()
        try await f.until { f.store.status(group)?.finished == 1 }
        await f.peer.update(["api"], extra: 1)
        await f.host.refresh()
        try await f.until { f.store.status(group)?.groupedUnread.count == 2 && f.sent.count == 1 }
        #expect(f.host.events.counts == .init(questions: 1, approvals: 1, results: 3))
        #expect(f.sent.first?.identifier == WorkspaceNotice.results(home: "home-main").key)
        let safety = ["question", "permission", "failed"].map {
            WorkspaceNotice(key: $0, title: $0, body: $0, task: nil)
        }
        f.notices.update(safety)
        try await f.until { f.sent.count == 4 }
        #expect(Set(f.sent.dropFirst().map(\.identifier)) == Set(safety.map(\.key)))
        await f.peer.update(["api", "ui"], extra: 1)
        await f.host.refresh()
        try await f.until { f.sent.count == 5 }
        #expect(f.store.status(group)?.ready == true)
        #expect(f.store.status(group)?.members.map { $0.result?.read } == [false, false])
        let alert = try #require(f.sent.last)
        #expect(alert.identifier == "review-group-" + group.id.uuidString)
        #expect(alert.content.sound == nil && !alert.content.body.contains("Private"))
        let route = try #require(alert.content.userInfo["task"] as? String)
        #expect(f.store.destination(for: route)?.id == group.id)
        await f.peer.disconnect()
        try await f.until { !f.host.isReady && f.store.status(group) == nil }
        await f.host.refresh()
        try await f.until { f.store.status(group)?.ready == true }
        await f.start()
        try await f.until { f.store.status(group)?.ready == true }
        #expect(f.sent.count == 5)
    }

    @Test func readBeforeDeliveryAndNoRetroactiveNotification() async throws {
        let f = ReviewFixture()
        defer { f.clean() }
        await f.peer.update(["api", "ui"], read: true)
        await f.start()
        let past = try f.save()
        try await f.until { f.store.status(past)?.ready == true }
        #expect(f.sent.isEmpty)
        f.store.remove(past)
        await f.peer.update(["api"], read: true)
        await f.host.refresh()
        let group = try f.save()
        try await f.until { f.store.status(group)?.finished == 1 }
        await f.peer.update(["api", "ui"], read: true)
        await f.host.refresh()
        try await f.until { f.sent.count == 1 }
        #expect(f.sent.first?.identifier == "review-group-" + group.id.uuidString)
    }

    @Test(arguments: ["failed", "cancelled", "retired", "revised"])
    func brokenGroupsReleaseNormalResultAlerts(reason: String) async throws {
        let f = ReviewFixture()
        defer { f.clean() }
        await f.peer.update(["api"], read: true)
        await f.start()
        let group = try f.save()
        try await f.until { f.store.status(group)?.finished == 1 }
        await f.peer.update(["api"], state: reason == "revised" ? "busy" : reason, revision: reason == "revised" ? 3 : 2)
        await f.host.refresh()
        try await f.until { f.store.status(group)?.unavailable == true && !f.sent.isEmpty }
        #expect(f.store.status(group)?.groupedUnread.isEmpty == true)
        #expect(f.sent.map(\.identifier) == [WorkspaceNotice.results(home: "home-main").key])
        #expect(!f.store.save(f.pins, replacing: group, in: try #require(f.store.storageKey)))
    }

    @Test func disablingAndDisconnectCancelReadsWithoutForgettingSelection() async throws {
        let f = ReviewFixture()
        defer { f.clean() }
        f.enabled = false
        await f.peer.update(["api"], read: true)
        await f.start()
        #expect(f.store.storageKey == nil)
        f.enabled = true
        try await f.until { f.store.storageKey != nil }
        let group = try f.save()
        try await f.until { f.store.status(group)?.finished == 1 }
        await f.peer.update(["api", "ui"], read: true, delay: true)
        await f.host.refresh()
        try await f.until { await f.peer.waiting }
        f.enabled = false
        try await f.until { f.store.storageKey == nil }
        await f.peer.resume()
        let prior = await f.peer.reads
        await f.host.refresh()
        #expect(await f.peer.reads == prior)
        #expect(f.sent.isEmpty)
        await f.peer.update(["api", "ui"], read: true, delay: true)
        await f.host.refresh()
        f.enabled = true
        try await f.until { await f.peer.waiting }
        await f.peer.disconnect()
        try await f.until { !f.host.isReady }
        await f.peer.resume()
        #expect(f.store.status(group) == nil && f.sent.isEmpty)
        await f.host.refresh()
        try await f.until { f.store.status(group)?.ready == true && f.sent.count == 1 }
    }

    @Test func supersededReadCannotReleaseAlertAndUnchangedCursorNeedsNoNewReads() async throws {
        let f = ReviewFixture()
        defer { f.clean() }
        await f.peer.update(["api"], read: true)
        await f.start()
        let group = try f.save()
        try await f.until { f.store.status(group)?.finished == 1 }
        await f.peer.update(["api", "ui"], delay: true)
        await f.host.refresh()
        try await f.until { await f.peer.waiting }
        #expect(f.store.status(group) == nil)
        #expect(f.store.displayedStatus(group)?.finished == 1)
        await f.peer.update(["api"])
        await f.host.refresh()
        await f.peer.resume()
        try await f.until { f.store.status(group)?.groupedUnread.count == 2 }
        #expect(f.sent.isEmpty)
        let prior = await f.peer.reads
        await f.host.refresh()
        await Task.yield()
        #expect(await f.peer.reads == prior)
        await f.notices.setEnabled(false)
        await f.peer.update(["api", "ui"])
        await f.host.refresh()
        try await f.until { f.store.status(group)?.ready == true }
        #expect(f.sent.isEmpty)
        #expect(f.host.events.counts.results == 2)
        await f.notices.setEnabled(true)
        try await f.until { f.sent.count == 1 }
        #expect(f.sent.first?.identifier == "review-group-" + group.id.uuidString)
    }

    @Test(arguments: ["busy", "completed"])
    func unfinishedSelectionSurvivesRestartBeforeFirstPageReturns(state: String) async throws {
        let f = ReviewFixture()
        defer { f.clean() }
        await f.peer.update(["api"], read: true, state: state, delay: true)
        await f.start()
        let original = try f.save()
        try await f.until { await f.peer.waiting }
        f.store = nil
        await f.peer.update(["api", "ui"], read: true)
        await f.start()
        await f.peer.resume()
        try await f.until { f.sent.count == 1 }
        let alert = try #require(f.sent.first)
        #expect(alert.content.title.contains(original.code))
        let route = try #require(alert.content.userInfo["task"] as? String)
        #expect(f.store.destination(for: route)?.id == original.id)
    }

    @Test func lastDeliveryBetweenSaveAndFirstReadIsAnnouncedExactlyOnce() async throws {
        let f = ReviewFixture()
        defer { f.clean() }
        await f.peer.update(["api"], read: true, delay: true)
        await f.start()
        let group = try f.save()
        try await f.until { await f.peer.waiting }
        await f.peer.update(["api", "ui"])
        await f.host.refresh()
        await f.peer.resume()
        try await f.until { f.store.status(group)?.ready == true && !f.sent.isEmpty }
        await f.host.refresh()
        #expect(f.sent.map(\.identifier) == ["review-group-" + group.id.uuidString])
        #expect(f.host.events.counts.results == 2)
        let route = try #require(f.sent.first?.content.userInfo["task"] as? String)
        #expect(f.store.destination(for: route)?.id == group.id)
    }

    @Test func legacyAmbiguousFirstReadPreservesOrdinaryResultAlerts() async throws {
        let f = ReviewFixture()
        defer { f.clean() }
        await f.peer.omitDeliveryBit()
        await f.peer.update(["api"], read: true, delay: true)
        await f.start()
        let group = try f.save()
        try await f.until { await f.peer.waiting }
        await f.peer.update(["api", "ui"])
        await f.host.refresh()
        await f.peer.resume()
        try await f.until { f.store.status(group)?.ready == true }
        try await f.until { !f.sent.isEmpty }
        #expect(f.sent.map(\.identifier) == [WorkspaceNotice.results(home: "home-main").key])
    }

    @Test func preexistingUnreadDeliveriesDoNotRepeatAfterGrouping() async throws {
        let f = ReviewFixture()
        defer { f.clean() }
        await f.peer.update(["api", "ui"])
        await f.start()
        try await f.until { f.sent.count == 1 }
        let group = try f.save()
        try await f.until { f.store.status(group)?.ready == true }
        f.store.remove(group)
        await Task.yield()
        #expect(f.sent.map(\.identifier) == [WorkspaceNotice.results(home: "home-main").key])
    }

    @Test func noticeResolvesOnlyTheOriginalLiveGroupInThisWorkspace() async throws {
        let f = ReviewFixture()
        defer { f.clean() }
        await f.peer.update(["api"], read: true)
        await f.start()
        let original = try f.save()
        try await f.until { f.store.status(original)?.finished == 1 }
        await f.peer.update(["api", "ui"])
        await f.host.refresh()
        try await f.until { f.sent.count == 1 }
        let route = try #require(f.sent.first?.content.userInfo["task"] as? String)
        #expect(InboxCategory(route: route) == .result)
        #expect(route.count == ReviewProgress.routePrefix.count + 64)
        #expect(!route.contains(original.id.uuidString) && !route.contains("api"))
        let group = try #require(f.store.destination(for: route))
        #expect(group.id == original.id && group.pins == original.pins)
        #expect(f.store.destination(for: route) == group)
        let key = try #require(f.store.storageKey)
        let progress = try #require(f.store.status(group))
        let foreign = try #require(progress.alert(for: group, storageKey: key + "-other")?.inboxRoute)
        #expect(f.store.destination(for: foreign) == nil)
        let replacement = ReviewGroup(id: UUID(), pins: group.pins, watched: true)
        let other = try #require(progress.alert(for: replacement, storageKey: key)?.inboxRoute)
        #expect(f.store.destination(for: other) == nil)
        var changed = progress.members
        changed[0].result?.evidenceID = "new-evidence"
        let superseded = try #require(ReviewProgress(members: changed).alert(for: group, storageKey: key)?.inboxRoute)
        #expect(f.store.destination(for: superseded) == nil)
        await f.peer.update(["api", "ui"], read: true, delay: true)
        await f.host.refresh()
        try await f.until { await f.peer.waiting }
        #expect(f.store.destination(for: route) == nil)
        await f.peer.resume()
        try await f.until { f.store.destination(for: route) == group }
        await f.peer.update(["api", "ui"], read: true, revision: 3)
        await f.host.refresh()
        try await f.until { f.store.status(group)?.unavailable == true }
        #expect(f.store.destination(for: route) == nil)
        f.enabled = false
        #expect(f.store.destination(for: route) == nil)
        #expect(f.sent.count == 1)
    }

    @Test func scopeAndCurrentEvidenceAreRequired() throws {
        let home = AgentFixture.home
        let key = ReviewGroup.storageKey(home: home, homeID: "a", user: 1)
        #expect(key != ReviewGroup.storageKey(home: home, homeID: "b", user: 1))
        #expect(key != ReviewGroup.storageKey(home: home, homeID: "a", user: 2))
        #expect(key != ReviewGroup.storageKey(home: home.appending(path: "other"), homeID: "a", user: 1))
        var snapshot = AgentFixture.snapshot()
        let agent = ReviewPeer.agent("api")
        snapshot.agents.append(agent)
        let target = agent.target
        let pin = ReviewPin(target)
        #expect(pin != ReviewPin(AgentFixture.target("api", generation: 2)))
        #expect(pin == ReviewPin(AgentFixture.target("api", owner: "new", execution: "next")))
        #expect(!ReviewGroup.valid([ReviewGroup(id: UUID(), pins: [pin, pin])]))
        let task = NativeEventTask(target: target, role: "worker", name: "api", state: "completed", evidenceID: "e",
                                   verified: true, delivered: true, dependencies: [])
        var row = NativeEvent(id: "r", origin: target, target: target, category: "result", kind: "result",
                              status: "delivered", text: "", actor: "agent", evidenceID: "e", verified: true, delivered: true)
        func check() -> Bool { ReviewMember.evaluate(pin, in: snapshot, task: task, rows: [row]).ready }
        #expect(check())
        row.verified = false
        #expect(!check())
        row.verified = true
        row.evidenceID = "old"
        #expect(!check())
        row.evidenceID = "e"
        row.target = AgentFixture.target("api", revision: 3)
        #expect(!check())
    }
}
