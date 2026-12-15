import Foundation
import Testing
@testable import Multplx

private struct EventCall: Decodable, Sendable {
    let id, op: String
    let target, origin: NativeTarget?
    let before, marker, category, eventID: String?
    let scoped: Bool?
    let limit: Int?
    struct Pin: Decodable, Sendable { let id: String; let origin: NativeTarget }
    let selected: Pin?
    enum CodingKeys: String, CodingKey {
        case id, op, target, origin, before, marker, category, scoped, limit, selected
        case eventID = "event_id"
    }
}

private actor EventPeer: NativeHostTransport {
    struct Response: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var page: NativeEventPage?
    }

    static let main = AgentFixture.target("main")
    static let child = AgentFixture.target("leaf")
    static let question = NativeQuestion(id: "q", target: child, kind: "question", text: "Date?",
                                         status: "pending", choices: ["Monday", "Tuesday"])
    static let permission = NativeQuestion(id: "q", target: main, kind: "permission", text: "Read?", status: "pending")
    static let counts = NativeEventCounts(questions: 1, approvals: 1, results: 4)
    static let result = NativeEvent(id: "fact", origin: child, target: child, category: "result", kind: "result",
                                    status: "verified", text: "Report", actor: "agent", actorID: "leaf",
                                    evidenceID: "e2", verified: true)
    static let update = NativeEvent(id: "note", origin: child, target: child, category: "update", kind: "note",
                                    status: "reported", text: "Awaiting reply", actor: "agent")
    static func pending(_ question: NativeQuestion) -> NativeEvent {
        NativeEvent(id: question.kind, origin: question.target, target: question.target,
                    category: question.kind, kind: question.kind, status: question.status, text: question.text,
                    actor: "agent", questionID: question.id)
    }

    var snapshot: NativeHostSnapshot
    var calls = [EventCall]()
    private var listener: (@Sendable (NativeHostChange) -> Void)?
    private var delay = false
    private var hold: CheckedContinuation<Void, Never>?
    private var broken: String?
    private var marked: Set<String> = []

    init(legacy: Bool = false) {
        var snapshot = AgentFixture.snapshot()
        snapshot.questions = [Self.question, Self.permission]
        snapshot.inboxCounts = legacy ? nil : Self.counts
        self.snapshot = snapshot
    }

    func delayOneRead() { delay = true }
    var waiting: Bool { hold != nil }
    func release() { hold?.resume(); hold = nil }
    func damage(_ fault: String?) { broken = fault }

    func advance(notify: Bool = true) {
        var next = NativeHostSnapshot(ownerID: snapshot.ownerID, homeID: snapshot.homeID, cursor: snapshot.cursor + 1,
                                      service: "foreground", readOnly: false, observedAtMs: 42)
        next.agents = snapshot.agents
        next.questions = snapshot.questions
        next.inboxCounts = snapshot.inboxCounts
        snapshot = next
        if notify { listener?(.changed(owner: next.ownerID, cursor: next.cursor)) }
    }

    func disconnect() { listener?(.disconnected(.disconnected)) }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        listener = observe
        let call = try JSONDecoder().decode(EventCall.self, from: request)
        calls.append(call)
        let encoder = JSONEncoder()
        switch call.op {
        case "hello", "snapshot":
            return try encoder.encode(Response(id: id, type: "snapshot", snapshot: snapshot))
        case "read_events":
            if broken == "cancel" { throw CancellationError() }
            let leaf = Self.child
            var result = Self.result
            result.read = marked.contains(result.id)
            var update = Self.update
            update.acknowledged = marked.contains(update.id)
            var events = [Self.pending(Self.question), Self.pending(Self.permission), result, update]
            if call.scoped == true { events = events.filter { $0.origin == call.target } }
            if let category = call.category { events = events.filter { $0.category == category } }
            if let before = call.before {
                #expect(before == "older")
                if broken != "repeat" {
                    events = [NativeEvent(id: "history", origin: leaf, category: "update",
                                          kind: "progress", status: "historical", text: "Earlier", actor: "host")]
                }
            }
            if broken == "scope" { events.append(Self.pending(Self.permission)) }
            if broken == "target" { events[0].target = Self.main }
            if broken == "old-prompt" {
                let previous = AgentFixture.target("main", execution: "previous", turn: "previous-turn")
                events = [NativeEvent(id: "permission", origin: previous, target: Self.main, category: "permission",
                                      kind: "permission", status: "pending", text: Self.permission.text,
                                      actor: "provider", questionID: Self.permission.id)]
            }
            if broken == "duplicate" { events.append(events[0]) }
            let task = NativeEventTask(target: leaf, parentID: "scope", role: "reviewer", name: "Details",
                                       text: "Review import", projectID: "shop", acceptedAtMs: 4_200, state: "blocked",
                                       evidenceID: "e2", verified: true, delivered: false, dependencies: [Self.main])
            let page = NativeEventPage(ownerID: broken == "owner" ? "previous" : snapshot.ownerID,
                                       homeID: snapshot.homeID, cursor: snapshot.cursor,
                                       counts: snapshot.inboxCounts ?? Self.counts, events: events,
                                       nextBefore: call.before == nil && call.category == nil ? "older" : nil,
                                       task: call.scoped == true ? task : nil)
            if delay {
                delay = false
                await withCheckedContinuation { hold = $0 }
            }
            return try encoder.encode(Response(id: id, type: "events", page: page))
        case "mark_event":
            if broken == "disconnect" { throw NativeHostError.disconnected }
            if let key = call.eventID {
                marked.insert(key)
                if key == Self.result.id { snapshot.inboxCounts?.results = 3 }
            }
            advance(notify: false)
            return try encoder.encode(NativeMutationReceipt(id: id, cursor: snapshot.cursor))
        default: throw NativeHostError.invalidFrame
        }
    }
}

private struct NativeMutationReceipt: Encodable {
    let v = 1
    let type = "receipt", status = "saved", message = "Recorded"
    let id: String
    let cursor: UInt64
}

@MainActor struct NativeEventBridgeTests {
    private func store(_ peer: EventPeer) async -> NativeHostStore {
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        return host
    }

    private func until(_ predicate: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while !(await predicate()) {
            try #require(ContinuousClock.now < end)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func legacyCountsAndChoicesUseOnlyTheCurrentAddress() async throws {
        let peer = EventPeer(legacy: true)
        let host = await store(peer)
        #expect(host.events.counts == .init(questions: 1, approvals: 1))
        #expect(host.events(for: EventPeer.child).counts == .init(questions: 1))
        #expect(await peer.calls.map(\.op) == ["hello"])
        await host.events.refresh()
        let rows = host.events.rows
        try #require(rows.count == 4)
        #expect(host.events.question(for: rows[0])?.choices == ["Monday", "Tuesday"])
        #expect(host.events.question(for: rows[1])?.choices.isEmpty == true)
        #expect(host.events.question(for: rows[2]) == nil)
        var redirected = rows[0]
        redirected.target = EventPeer.main
        #expect(host.events.question(for: redirected) == nil)
        #expect(host.events.counts == EventPeer.counts)
        await #expect(throws: NativeHostError.stale) { try await host.events.acknowledge(rows[1]) }
        #expect(await peer.calls.map(\.op) == ["hello", "read_events"])
    }

    @Test func retainedPermissionCannotAuthorizeTheNextExecutionOrAnotherQuestion() async throws {
        let peer = EventPeer()
        let host = await store(peer)
        await peer.damage("old-prompt")
        await host.events.refresh()
        let old = try #require(host.events.rows.first)
        #expect(old.origin.conversationID == old.target?.conversationID)
        #expect(host.events.question(for: old) == nil)
        await peer.damage("duplicate")
        await host.events.refresh()
        #expect(host.events.problem == .invalidFrame)
        #expect(!host.events.isCurrent)
        #expect(await peer.calls.map(\.op) == ["hello", "read_events", "read_events"])
    }

    @Test func taskDetailsAndPagesStayWithinTheirSubject() async throws {
        let peer = EventPeer()
        let host = await store(peer)
        let feed = host.events(for: EventPeer.child)
        #expect(feed === host.events(for: EventPeer.child))
        await feed.refresh()
        #expect(feed.task?.acceptedAtMs == 4_200)
        #expect(feed.task?.dependencies == [EventPeer.main])
        #expect(feed.rows.allSatisfy { $0.origin == EventPeer.child })
        #expect(feed.hasMore)
        await feed.loadMore()
        #expect(feed.rows.last?.id == "history")
        #expect(!feed.hasMore)
        await feed.loadMore()
        let calls = await peer.calls
        #expect(calls.count == 3 && calls.last?.target == EventPeer.child)
        #expect(calls.last?.scoped == true && calls.last?.before == "older")
        await feed.refresh()
        await peer.damage("repeat")
        await feed.loadMore()
        #expect(feed.problem == .invalidFrame)
        #expect(!feed.isCurrent)
        for failure in ["owner", "scope", "target", "cancel"] {
            await peer.damage(failure)
            await feed.refresh()
            #expect(!feed.isCurrent && host.isReady)
        }
        await peer.damage(nil)
        await feed.refresh()
        #expect(feed.isCurrent && feed.problem == nil)
    }

    @Test func filterRaceAndLatePagesCannotReplaceANewerProjection() async throws {
        let peer = EventPeer()
        let host = await store(peer)
        let feed = host.events
        await peer.delayOneRead()
        let superseded = Task { await feed.refresh(category: "question") }
        try await until { await peer.waiting }
        await feed.refresh(category: "permission")
        await peer.release()
        await superseded.value
        #expect(feed.rows.map(\.category) == ["permission"])
        #expect(!feed.isLoading && feed.isCurrent)

        await feed.refresh()
        await peer.delayOneRead()
        let oldPage = Task { await feed.loadMore() }
        try await until { await peer.waiting }
        await peer.advance()
        try await until { host.snapshot?.cursor == 2 }
        await peer.release()
        await oldPage.value
        #expect(!feed.rows.contains { $0.id == "history" })
        #expect(feed.problem == .stale)
        await peer.advance(notify: false)
        await feed.refresh()
        #expect(host.snapshot?.cursor == 3 && feed.isCurrent)
    }

    @Test func followUsesInvalidationsOnlyWhileVisible() async throws {
        let peer = EventPeer()
        let host = await store(peer)
        let feed = host.events
        let visible = Task { await feed.follow() }
        defer { visible.cancel() }
        try await until { feed.isCurrent }
        await host.refresh()
        await peer.advance()
        try await until { host.snapshot?.cursor == 2 && feed.isCurrent }
        visible.cancel()
        await visible.value
        #expect(!feed.following)
        await peer.advance()
        try await until { host.snapshot?.cursor == 3 }
        #expect(!feed.isCurrent)
        #expect(await peer.calls.filter { $0.op == "read_events" }.count == 2)
        await peer.disconnect()
        try await until { !host.isReady }
        await feed.refresh()
        #expect(feed.problem == .disconnected)
        #expect(feed.counts == .init())
    }

    @Test func cancelledFilterAndRepliesFromAnEarlierConnectionCannotInvalidateTheNewSession() async throws {
        let peer = EventPeer()
        let host = await store(peer)
        let feed = host.events
        await peer.delayOneRead()
        let dismissed = Task { await feed.refresh() }
        try await until { await peer.waiting }
        dismissed.cancel()
        await peer.release()
        await dismissed.value
        #expect(host.isReady && feed.rows.isEmpty && !feed.isLoading)

        await peer.delayOneRead()
        let delayed = Task { await feed.refresh() }
        try await until { await peer.waiting }
        await peer.disconnect()
        try await until { !host.isReady }
        await host.refresh()
        await feed.refresh(category: "result")
        await peer.release()
        await delayed.value
        #expect(host.isReady && feed.isCurrent)
        #expect(feed.rows == [EventPeer.result])
    }

    @Test func markersUseMainAuthorityAndImmutableOriginWithNoAutomaticReplay() async throws {
        let peer = EventPeer()
        let host = await store(peer)
        let feed = host.events(for: EventPeer.child)
        await feed.refresh()
        let result = try #require(feed.rows.first { $0.category == "result" })
        let receipt = try await feed.markRead(result)
        #expect(receipt.status == "saved")
        #expect(host.events.counts.results == 3)
        await #expect(throws: NativeHostError.stale) { try await feed.markRead(result) }
        let update = try #require(feed.rows.first { $0.category == "update" })
        await peer.damage("disconnect")
        await #expect(throws: NativeHostError.disconnected) { try await feed.acknowledge(update) }
        #expect(!host.isReady)
        await peer.damage(nil)
        await host.refresh()
        await feed.refresh()
        #expect(await peer.calls.filter { $0.op == "mark_event" }.count == 2)
        try await feed.acknowledge(update)
        let writes = await peer.calls.filter { $0.op == "mark_event" }
        try #require(writes.count == 3)
        #expect(writes.map(\.marker) == ["read", "acknowledged", "acknowledged"])
        #expect(writes.allSatisfy { $0.target == EventPeer.main && $0.origin == EventPeer.child })
        #expect(writes[1].id == writes[2].id && writes[0].id != writes[1].id)
        #expect(feed.rows.contains { $0.id == update.id && $0.acknowledged })
        #expect(feed.rows.contains { $0.id == result.id && $0.read && !$0.delivered })
    }

    @Test func wireDecodesPreferencesAndCountsWithoutFillingMissingData() throws {
        let wire = #"""
        {"owner_id":"owner","home_id":"root","cursor":2,"service":"foreground","read_only":false,"observed_at_ms":1,
        "inbox_counts":{"questions":1,"approvals":2,"unread_results":3},
        "agents":[{"target":{"home_id":"root","owner_id":"owner","epoch":1,"conversation_id":"main",
        "task_id":"main","attempt_id":"a","generation":1,"revision":1,"execution_id":"e"},
        "name":"Main","role":"orchestrator","provider":"test","state":"idle",
        "preferences":{"model":"next","permission":"read_only","permissions":["read_only"],"editable":true,"revision":8}}]}
        """#
        let projection = try JSONDecoder().decode(NativeHostSnapshot.self, from: Data(wire.utf8))
        #expect(projection.inboxCounts == .init(questions: 1, approvals: 2, results: 3))
        #expect(projection.main?.preferences?.model == "next")
        #expect(projection.main?.actualModel == nil && projection.main?.preferences?.effort == nil)
        let bad = wire.replacingOccurrences(of: #""unread_results":3"#, with: #""unread_results":-1"#)
        #expect(throws: NativeHostError.invalidFrame) {
            _ = try JSONDecoder().decode(NativeHostSnapshot.self, from: Data(bad.utf8))
        }
    }
}

private actor PagedEventPeer: NativeHostTransport {
    private let frameLimit: Int
    private var cursor: UInt64 = 1
    private var events: [NativeEvent]
    private var questions = [EventPeer.permission]
    private(set) var reads = 0
    private(set) var writes = 0
    private var reversedOrigin = false
    private var delay = false
    private var held: CheckedContinuation<Void, Never>?
    var waiting: Bool { held != nil }
    func holdRead() { delay = true }
    func release() { held?.resume(); held = nil }
    func swapOrigin() { reversedOrigin = true }

    init(frameLimit: Int = 100, depth: Int = 110) {
        self.frameLimit = frameLimit
        events = (0..<depth).map { i in
            NativeEvent(id: "event-\(i)", origin: EventPeer.child, target: EventPeer.child,
                        category: "update", kind: "progress", status: "reported", text: "Earlier", actor: "agent")
        } + [EventPeer.result, EventPeer.pending(EventPeer.permission)]
    }

    func advance(removing id: String? = nil, supersedePermission: Bool = false) {
        cursor += 1
        events.insert(NativeEvent(id: "new-\(cursor)", origin: EventPeer.main, target: EventPeer.main,
                                  category: "update", kind: "progress", status: "reported",
                                  text: "Other work", actor: "agent"), at: 0)
        if let id { events.removeAll { $0.id == id } }
        if supersedePermission {
            questions = []
            events.removeAll { $0.id == "permission" }
            events.append(NativeEvent(id: "permission", origin: EventPeer.main, category: "permission",
                                      kind: "permission", status: "resolved", text: EventPeer.permission.text,
                                      actor: "provider", questionID: EventPeer.permission.id))
        }
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let call = try JSONDecoder().decode(EventCall.self, from: request)
        let encoder = JSONEncoder()
        let source = AgentFixture.snapshot()
        switch call.op {
        case "snapshot", "hello":
            var copy = NativeHostSnapshot(ownerID: source.ownerID, homeID: source.homeID, cursor: cursor,
                                         service: "foreground", readOnly: false, observedAtMs: 1)
            copy.agents = source.agents
            copy.questions = questions
            return try encoder.encode(EventPeer.Response(id: id, type: "snapshot", snapshot: copy))
        case "read_events":
            reads += 1
            let rows = events.filter { call.category == nil || $0.category == call.category }
            let start = try call.before.map { key in try #require(rows.firstIndex { $0.id == key }) + 1 } ?? 0
            let pageRows = Array(rows.dropFirst(start).prefix(min(frameLimit, call.limit ?? 40)))
            let next = start + pageRows.count == rows.count ? nil : pageRows.last?.id
            var selected = rows.first { $0.id == call.selected?.id && $0.origin == call.selected?.origin }
            if reversedOrigin, let row = selected {
                selected = NativeEvent(id: row.id, origin: EventPeer.main, category: row.category,
                                       kind: row.kind, status: row.status, text: row.text, actor: row.actor)
            }
            let page = NativeEventPage(ownerID: source.ownerID, homeID: source.homeID, cursor: cursor,
                                       counts: .init(), events: pageRows, nextBefore: next, selected: selected)
            if delay {
                delay = false
                await withCheckedContinuation { held = $0 }
            }
            return try encoder.encode(EventPeer.Response(id: id, type: "events", page: page))
        case "mark_event":
            writes += 1
            let index = try #require(events.firstIndex { $0.id == call.eventID && $0.origin == call.origin })
            events[index].read = true
            events[index].acknowledged = call.marker == "acknowledged"
            cursor += 1
            return try encoder.encode(NativeMutationReceipt(id: id, cursor: cursor))
        default: throw NativeHostError.invalidFrame
        }
    }
}

extension NativeEventBridgeTests {
    private func deepInbox(_ peer: PagedEventPeer) async throws -> NativeHostStore {
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let feed = host.events
        await feed.refresh()
        for _ in 0..<5 where feed.hasMore { await feed.loadMore() }
        try #require(feed.isCurrent && !feed.hasMore)
        return host
    }

    @Test func selectedResultBeyondOneHundredRemainsActionableAfterReading() async throws {
        let peer = PagedEventPeer()
        let host = try await deepInbox(peer)
        let feed = host.events
        let result = try #require(feed.rows.first { $0.category == "result" })
        #expect(feed.rows.firstIndex(of: result) == 110)
        feed.pin(result)
        try await feed.markRead(result)
        #expect(!feed.rows.contains { $0.id == result.id })
        let current = try #require(feed.detail)
        #expect(current.read && !current.acknowledged)
        #expect(current.origin == result.origin && current.target == result.target)
        #expect(current.verified && current.evidenceID == result.evidenceID)
        await #expect(throws: NativeHostError.stale) { try await feed.acknowledge(result) }
        try await feed.acknowledge(current)
        #expect(feed.detail?.acknowledged == true)
        #expect(await peer.writes == 2)
        feed.pin(nil)
        #expect(feed.detail == nil)
    }

    @Test func frameBoundariesAndUnrelatedUpdatesPreserveOnlyLivePermission() async throws {
        let peer = PagedEventPeer(frameLimit: 3, depth: 8)
        let host = try await deepInbox(peer)
        let feed = host.events
        let permission = try #require(feed.rows.last)
        feed.pin(permission)
        await peer.advance()
        await host.refresh()
        #expect(feed.question(for: permission) == nil)
        #expect(feed.displayedQuestion(for: permission) == EventPeer.permission)
        await feed.refresh()
        #expect(feed.rows.count == 3)
        #expect(feed.question(for: permission) == EventPeer.permission)
        await peer.advance(supersedePermission: true)
        await host.refresh()
        #expect(feed.displayedQuestion(for: permission) == nil)
        await feed.refresh()
        #expect(feed.displayedDetail?.status == "resolved")
        #expect(feed.question(for: permission) == nil)
        #expect(feed.detail?.status == "resolved")
        #expect(await peer.writes == 0)
    }

    @Test func removalOrMismatchedOriginCannotAuthorizeAStaleMarker() async throws {
        for removed in [true, false] {
            let peer = PagedEventPeer(frameLimit: 3, depth: 8)
            let host = try await deepInbox(peer)
            let feed = host.events
            feed.pin(EventPeer.result)
            if removed { await peer.advance(removing: EventPeer.result.id) }
            else { await peer.swapOrigin() }
            await host.refresh()
            await feed.refresh()
            #expect(feed.detail == nil)
            #expect(feed.problem == (removed ? nil : .invalidFrame))
            await #expect(throws: NativeHostError.stale) { try await feed.acknowledge(EventPeer.result) }
            #expect(await peer.writes == 0)
        }
    }

    @Test func cursorBurstCoalescesToOneCurrentPinReadWithNoReplay() async throws {
        let peer = PagedEventPeer(frameLimit: 3, depth: 8)
        let host = try await deepInbox(peer)
        let feed = host.events
        let previous = await peer.reads
        feed.pin(EventPeer.result)
        await peer.holdRead()
        let visible = Task { await feed.follow() }
        defer { visible.cancel() }
        try await until { await peer.waiting }
        for _ in 0..<20 {
            await peer.advance()
            await host.refresh()
        }
        #expect(feed.detail == nil)
        await #expect(throws: NativeHostError.stale) { try await feed.markRead(EventPeer.result) }
        await peer.release()
        try await until { feed.isCurrent && feed.detail == EventPeer.result }
        visible.cancel()
        await visible.value
        #expect(await peer.reads == previous + 2)
        #expect(await peer.writes == 0)
    }

    @Test func pinChangeDuringRefreshChecksNewSelectionExactlyOnceAndSurvivesMatchingCategory() async throws {
        let peer = PagedEventPeer(frameLimit: 3, depth: 8)
        let host = try await deepInbox(peer)
        let feed = host.events
        let previous = await peer.reads
        let permission = try #require(feed.rows.last)
        feed.pin(EventPeer.result)
        await peer.holdRead()
        let delayed = Task { await feed.refresh() }
        try await until { await peer.waiting }
        feed.pin(permission)
        #expect(feed.detail == nil)
        await peer.holdRead()
        await peer.release()
        try await until { await peer.waiting }
        #expect(feed.displayedDetail == permission)
        #expect(feed.detail == nil)
        #expect(feed.question(for: permission) == nil)
        await peer.release()
        await delayed.value
        #expect(feed.detail == permission)
        #expect(await peer.reads == previous + 2)
        await feed.refresh(category: "permission")
        #expect(feed.detail == permission)
        await feed.refresh(category: "result")
        #expect(feed.detail == nil)
        await feed.refresh()
        #expect(feed.detail == nil)
    }
}
