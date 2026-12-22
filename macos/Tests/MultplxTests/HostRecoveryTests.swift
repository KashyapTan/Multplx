import Foundation
import HostBridge
import Testing
@testable import Multplx

private actor RecoveryPeer: NativeHostTransport {
    private(set) var calls: [String] = []
    private var observers: [@Sendable (NativeHostChange) -> Void] = []
    private var held: CheckedContinuation<Void, Never>?
    private var gateNext = false
    var waiting: Bool { held != nil }
    func holdNextSnapshot() { gateNext = true }
    func release() {
        held?.resume()
        held = nil
    }
    var healthTimeout = false
    private var activeTurn: String?
    private var loseStop = false
    private(set) var stopTargets: [NativeTarget] = []
    func stream(_ turn: String, loseStop: Bool = false) {
        activeTurn = turn
        self.loseStop = loseStop
    }
    private var overtakes = 0
    func overtakeNext(_ count: Int) { overtakes = count }
    var blocked = false
    var cursor: UInt64 = 1
    var home = "home"
    var generation: UInt64 = 1
    var time: UInt64 = 100
    let service: String

    init(_ service: String = "foreground") { self.service = service }
    func block() { blocked = true }
    func advance() { cursor += 1 }
    func tick() { time += 100 }
    func loseHealth() { healthTimeout = true }
    func replace(home: String = "home") {
        self.home = home
        generation += 1
        cursor += 1
        observers.last?(.disconnected(.disconnected))
    }
    func signal(first: Bool = false) {
        (first ? observers.first : observers.last)?(.changed(owner: "owner-\(generation)", cursor: cursor))
    }

    func exchange(_ request: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let policy = HostOperation(nil, ordinary: 15, request: request)
        calls.append(policy.name)
        observers.append(observe)
        let owner = "owner-\(generation)"
        switch policy.name {
        case "hello", "snapshot":
            if blocked {
                blocked = false
                throw NativeHostError.exited(75, signalled: false)
            }
            let turn = activeTurn.map { "\"\($0)\"" } ?? "null"
            let state = activeTurn == nil ? "idle" : "busy"
            let image = Data(#"""
            {"v":1,"id":"\#(id)","type":"snapshot","snapshot":{
              "owner_id":"\#(owner)","home_id":"\#(home)","cursor":\#(cursor),"observed_at_ms":\#(time),
              "service":"\#(service)","read_only":false,"agents":[{"name":"Main","role":"main","provider":"codex",
              "state":"\#(state)","target":{"owner_id":"\#(owner)","home_id":"\#(home)","epoch":\#(generation),
              "turn_id":\#(turn),
              "conversation_id":"main","task_id":"main","attempt_id":"a","generation":1,"revision":1,"execution_id":"x"}}]}}
            """#.utf8)
            if gateNext {
                gateNext = false
                await withCheckedContinuation { held = $0 }
            }
            if policy.name == "snapshot" && overtakes > 0 {
                overtakes -= 1
                cursor += 1
                observe(.changed(owner: owner, cursor: cursor))
                // Give the invalidation a turn before delivering this page.
                try await Task.sleep(for: .milliseconds(10))
            }
            return image
        case "read_performance":
            return Data(#"{"v":1,"id":"\#(id)","type":"performance","available":true}"#.utf8)
        case "health":
            if healthTimeout { throw NativeHostError.timedOut }
            return Data(#"{"v":1,"id":"\#(id)","type":"settings","value":{"home_id":"\#(home)","owner_id":"\#(owner)","cursor":\#(cursor)}}"#.utf8)
        case "settings.library_scan", "send": throw NativeHostError.timedOut
        case "stop", "quit_confirmed":
            if policy.name == "stop" {
                let target = try JSONDecoder().decode(NativeTargetPayload.self, from: request).target
                stopTargets.append(target)
                if loseStop { throw NativeHostError.timedOut }
                if target.turnID != activeTurn {
                    return Data(#"{"v":1,"id":"\#(id)","type":"error","code":"stale_target","message":"Turn changed"}"#.utf8)
                }
            }
            return Data(#"{"v":1,"id":"\#(id)","type":"receipt","message":"Saved","status":"saved","cursor":\#(cursor)}"#.utf8)
        default: throw NativeHostError.invalidFrame
        }
    }
}

@MainActor struct HostRecoveryTests {
    private func wait(for predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(predicate())
    }

    @Test(arguments: ["foreground", "background"])
    func restartResubscribesAndRejectsCallbacksFromPreviousSession(_ service: String) async throws {
        let peer = RecoveryPeer(service)
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let token = UUID()
        let listener = host.eventChanges(token)
        defer { host.stopEventChanges(token) }
        var signals = 0
        let follow = Task {
            for await _ in listener { signals += 1 }
        }
        defer { follow.cancel() }
        try await wait { signals == 1 }
        await peer.replace()
        try await wait { host.connectionState == .recovering }
        #expect(!host.isReady && host.snapshot?.ownerID == "owner-1")
        try await wait { host.isReady && signals >= 3 }
        #expect(host.snapshot?.ownerID == "owner-2")
        #expect(host.snapshot?.service == service)
        await peer.advance()
        await peer.signal(first: true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await peer.calls == ["hello", "hello"])
        await peer.signal()
        try await wait { host.snapshot?.cursor == 3 }
        #expect(await peer.calls == ["hello", "hello", "snapshot"])
    }

    @Test func contentionWakeHealthAndQuitKeepOneWriter() async throws {
        let peer = RecoveryPeer()
        await peer.block()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        #expect(host.connectionState == .recovering && host.problem?.exitStatus == 75)
        try await wait { host.isReady }
        await host.becameActive()
        #expect(await peer.calls == ["hello", "hello"])
        await peer.advance()
        await host.checkHealth()
        #expect(host.snapshot?.cursor == 2)
        await host.revalidateAfterWake()
        #expect(host.isReady)
        let snapshot = try #require(host.snapshot)
        let target = try #require(snapshot.main?.target)
        try await host.stopForQuit(target: target, cursor: snapshot.cursor)
        await host.becameActive()
        await host.revalidateAfterWake()
        await host.checkHealth()
        await host.refresh()
        #expect(host.connectionState == .shuttingDown)
        #expect(await peer.calls == ["hello", "hello", "health", "snapshot", "snapshot", "quit_confirmed"])
    }

    @Test func wakingDuringAnOlderSnapshotRequiresAFreshRead() async throws {
        let peer = RecoveryPeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        await peer.holdNextSnapshot()
        let older = Task { await host.refresh() }
        for _ in 0..<100 where !(await peer.waiting) { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await peer.waiting)
        await peer.advance()
        let wake = Task { await host.revalidateAfterWake() }
        for _ in 0..<100 where host.isReady { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!host.isReady)
        await peer.release()
        await older.value
        await wake.value
        #expect(host.isReady && host.snapshot?.cursor == 2)
        #expect(await peer.calls == ["hello", "snapshot", "snapshot"])
    }

    @Test func realHostCannotBeReplacedUntilItsLeaseIsReleased() async throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["MX_TEST_PRIVATE_HOST"]
            ?? environment["MX_MAC_TEST_BUNDLE"].map { $0 + "/Contents/MacOS/multplx-host" })
        let executable = URL(filePath: path).resolvingSymlinksInPath()
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let first = NativeHostStore(home: home, transport: NativeHostPipe(home: home, executable: executable))
        let second = NativeHostStore(home: home, transport: NativeHostPipe(home: home, executable: executable))
        await first.refresh()
        let before = try #require(first.snapshot)
        await second.refresh()
        #expect(!second.isReady && second.problem?.exitStatus == 75)
        await first.checkHealth()
        #expect(first.isReady && first.snapshot?.ownerID == before.ownerID)
        let oldMain = try #require(before.main?.target)
        try await first.stopForQuit(target: oldMain, cursor: before.cursor)
        try await wait { second.isReady }
        let after = try #require(second.snapshot)
        #expect(after.homeID == before.homeID && after.ownerID != before.ownerID)
        let newMain = try #require(after.main?.target)
        #expect(newMain.epoch > oldMain.epoch)
        try await second.stopForQuit(target: newMain, cursor: after.cursor)
    }

    @Test func receiptReturnsAtItsOwnCursorWhileEveryProjectionIsOvertaken() async throws {
        struct Counters: Decodable, Sendable { let available: Bool }
        let peer = RecoveryPeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let main = try #require(host.snapshot?.main?.target)
        let payload = NativeTargetPayload(target: main)
        await peer.advance()
        await peer.overtakeNext(8)
        let result: NativeReceipt = try await host.request("stop", payload)
        #expect(result.cursor == 2 && host.snapshot?.cursor == result.cursor)
        #expect(host.hasLiveSnapshot && !host.isReady)
        #expect(await peer.calls == ["hello", "stop", "snapshot"])
        let counters: Counters = try await host.request("read_performance", payload)
        #expect(counters.available)
        await #expect(throws: NativeHostError.stale) {
            let _: NativeReceipt = try await host.request("stop", payload)
        }
        try await wait { host.isReady && host.snapshot?.cursor == 10 }
        #expect(await peer.calls.filter { $0 == "stop" }.count == 1)
    }

    @Test(arguments: ["foreground", "background"])
    func exactTurnStopSurvivesContinuousOvertakesWithoutRelaxingOtherWrites(_ service: String) async throws {
        let peer = RecoveryPeer(service)
        let host = NativeHostStore(transport: peer)
        await peer.stream("current")
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        await peer.overtakeNext(12)
        await host.refresh()
        try #require(host.hasLiveSnapshot && !host.isReady)
        for operation in ["stop", "send", "resume"] {
            await #expect(throws: NativeHostError.stale) {
                let _: NativeReceipt = try await host.request(operation, NativeTargetPayload(target: target))
            }
        }
        let receipt = try await host.stopCurrentTurn(target)
        #expect(receipt.status == "saved")
        #expect(host.hasLiveSnapshot && !host.isReady)
        #expect(await peer.stopTargets == [target])
        host.finishSession()
        await #expect(throws: NativeHostError.stale) { _ = try await host.stopCurrentTurn(target) }
        #expect(await peer.stopTargets == [target])
    }

    @Test(arguments: ["idle", "starting", "stopping", "uncertain", "archived", "readOnly", "missingTurn", "emptyTurn"])
    func exactTurnStopRejectsIneligibleTargets(_ condition: String) async throws {
        let turn: String? = condition == "missingTurn" ? nil : condition == "emptyTurn" ? "" : "turn"
        let state = ["idle", "starting", "stopping", "uncertain"].contains(condition) ? condition : "busy"
        var agent = ChatFixture.agent(state: state, turn: turn)
        agent.archived = condition == "archived"
        let peer = ChatPeer(ChatFixture.projection([agent], readOnly: condition == "readOnly"))
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        await #expect(throws: NativeHostError.stale) { _ = try await host.stopCurrentTurn(target) }
        #expect(await peer.writes.isEmpty)
    }

    @Test func rejectedStopNeverFollowsTheReplacementTurn() async throws {
        let peer = RecoveryPeer()
        let host = NativeHostStore(transport: peer)
        await peer.stream("original")
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        // A new provider turn has started in the host but is not yet visible.
        await peer.stream("replacement")
        await peer.advance()
        await #expect(throws: NativeHostError.self) { _ = try await host.stopCurrentTurn(target) }
        #expect(host.snapshot?.main?.target.turnID == "replacement")
        await #expect(throws: NativeHostError.stale) { _ = try await host.stopCurrentTurn(target) }
        #expect(await peer.stopTargets == [target])
    }

    @Test func anUnconfirmedStopOnlyTriggersReads() async throws {
        let peer = RecoveryPeer()
        let host = NativeHostStore(transport: peer)
        await peer.stream("active", loseStop: true)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        await peer.overtakeNext(3)
        await host.refresh()
        try #require(!host.isReady)
        await #expect(throws: NativeHostError.self) { _ = try await host.stopCurrentTurn(target) }
        try await wait { host.isReady }
        #expect(await peer.stopTargets == [target])
        #expect(await peer.calls.last == "snapshot")
    }

    @Test func receiptJoiningAnOlderReadGetsOneFreshProjection() async throws {
        let peer = RecoveryPeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let main = try #require(host.snapshot?.main?.target)
        await peer.holdNextSnapshot()
        let prior = Task { await host.refresh() }
        for _ in 0..<100 where !(await peer.waiting) { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await peer.waiting)
        await peer.advance()
        let stop = Task {
            try await host.request("stop", NativeTargetPayload(target: main)) as NativeReceipt
        }
        for _ in 0..<100 where host.isReady { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!host.isReady)
        await peer.release()
        await prior.value
        let receipt = try await stop.value
        #expect(host.snapshot?.cursor == receipt.cursor && host.isReady)
        #expect(await peer.calls == ["hello", "snapshot", "stop", "snapshot"])
    }

    @Test func aSingleMissedProbeDoesNotInvalidateTheSession() async throws {
        let peer = RecoveryPeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        await peer.loseHealth()
        await host.checkHealth()
        #expect(host.isReady)
        await host.checkHealth()
        #expect(host.connectionState == .recovering && !host.isReady)
        host.finishSession()
        try await Task.sleep(for: .milliseconds(700))
        #expect(await peer.calls == ["hello", "health", "health"])
    }

    @Test func aChangedHomeCannotReplaceLiveTargets() async throws {
        let peer = RecoveryPeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        await peer.replace(home: "other")
        try await wait { !host.isReady }
        await host.refresh()
        #expect(host.snapshot?.homeID == "home" && !host.isReady)
        #expect(host.problem?.code == "workspace_changed")
        #expect(host.connectionState == .interventionRequired)
    }

    @Test func timeoutsStayLocalAndDiagnosticsAreBounded() async throws {
        struct Action: Encodable, Sendable {
            let kind = "library_scan", provider = "codex", secret = "never-copy"
        }
        struct Scan: Encodable, Sendable { let target: NativeTarget; let action = Action() }
        let peer = RecoveryPeer()
        let host = NativeHostStore(transport: peer)
        await host.refresh()
        let main = try #require(host.snapshot?.main?.target)
        for index in 0..<26 {
            do {
                let _: NativeReceipt = try await host.request("settings", Scan(target: main), id: "never-copy-\(index)")
                Issue.record("Expected timeout")
            } catch let failure as NativeHostError {
                #expect(failure.code == "timeout")
                #expect(failure.message.contains("90 seconds"))
            }
        }
        #expect(host.isReady && host.problem == nil)
        #expect(host.diagnostics.count == 24)
        for diagnostic in host.diagnostics {
            #expect(diagnostic.summary.contains("settings.library_scan · codex · timeout"))
            #expect(!diagnostic.summary.contains("never-copy"))
        }
        let payload = NativeTargetPayload(target: main)
        let stopped: NativeReceipt = try await host.request("stop", payload)
        #expect(stopped.status == "saved")
        await #expect(throws: NativeHostError.self) {
            let _: NativeReceipt = try await host.request("send", payload)
        }
        await host.refresh()
        #expect(host.isReady)
        let calls = await peer.calls
        #expect(calls.filter { $0 == "send" }.count == 1)
        #expect(calls.filter { $0 == "hello" }.count == 1)
        #expect(calls.last == "snapshot")
    }

    @Test func unchangedContentUpdatesObservationWithoutRepublishing() async {
        let peer = RecoveryPeer()
        let host = NativeHostStore(transport: peer)
        var updates = 0
        host.addObserver { _ in updates += 1 }
        await host.refresh()
        await peer.tick()
        await host.refresh()
        #expect(host.lastObservation == Date(timeIntervalSince1970: 0.2))
        #expect(updates == 1)
    }

    @Test func boundedBackoffAndPermanentFailures() {
        for attempt in 0...20 {
            let delay = NativeHostStore.delay(at: attempt)
            #expect(delay >= min(30, 0.4 * pow(2, Double(attempt))))
            #expect(delay <= 30)
        }
        for status: Int32 in [65, 76, 77, 78] {
            #expect(!NativeHostError.exited(status, signalled: false).canRecover)
        }
        #expect(NativeHostError.exited(9, signalled: true).canRecover)
    }
}

struct PipeIsolationTests {
    @Test(arguments: [false, true])
    func lateAndCancelledRepliesCannotWinOrDisconnectOtherCalls(_ cancel: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let peer = folder.appending(path: "peer")
        let script = #"""
        #!/bin/sh
        set -eu
        read -r hello
        echo '{"v":1,"id":"one","type":"receipt","cursor":1}'
        read -r slow
        echo '{"v":1,"type":"event","owner_id":"owner","cursor":2}'
        read -r quick
        echo '{"v":1,"id":"two","type":"receipt","cursor":2}'
        echo '{"v":1,"id":"three","type":"receipt","cursor":3}'
        read -r retry
        echo '{"v":1,"id":"two","type":"receipt","cursor":4}'
        """#
        try script.write(to: peer, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: peer.path)
        let pipe = NativeHostPipe(home: folder, executable: peer, timeout: 1)
        _ = try await pipe.exchange(Data(#"{"op":"hello"}"#.utf8), id: "one", observe: { _ in })
        let admitted = AsyncStream<Void>.makeStream()
        let read = Data(#"{"op":"read_events"}"#.utf8)
        let slow = Task {
            defer { admitted.continuation.finish() }
            return try await pipe.exchange(read, id: "two") { _ in admitted.continuation.yield(()) }
        }
        for await _ in admitted.stream { break }
        if cancel {
            slow.cancel()
            await #expect(throws: CancellationError.self) { try await slow.value }
        } else {
            await #expect(throws: NativeHostError.timedOut) { try await slow.value }
        }
        await #expect(throws: NativeHostError.unresolved) {
            try await pipe.exchange(read, id: "two", observe: { _ in })
        }
        let quick = try await pipe.exchange(read, id: "three", observe: { _ in })
        #expect(try NativeFrame.decode(quick).cursor == 3)
        let retry = try await pipe.exchange(read, id: "two", observe: { _ in })
        #expect(try NativeFrame.decode(retry).cursor == 4)
        try await pipe.waitForShutdown()
    }
}

#if DEBUG
struct HostFixtureIsolationTests {
    @Test func profileMustBeAPrivateDisposableSiblingEvenAtLaunch() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        let home = root.appending(path: "Workspace")
        let user = root.appending(path: "user")
        let alternate = root.appending(path: "other")
        let unused = root.appending(path: "helper")
        for directory in [root, home, user, alternate] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        }
        defer { try? manager.removeItem(at: root) }
        #expect(throws: NativeHostError.invalidFrame) {
            try NativeHostPipe(home: home, executable: unused, fixtureProfile: alternate)
        }
        let peer = root.appending(path: "peer")
        let script = #"""
        #!/bin/sh
        set -eu
        test "$4" = "--require-library-fixture"
        test "$HOME" = "$MULTPLX_LIBRARY_FIXTURE_HOME"
        test "$HOME" = "$(/usr/bin/dirname "$2")/user"
        test "$HOME" = "$(cd -P "$HOME" && pwd -P)"
        test "$2" = "$(cd -P "$2" && pwd -P)"
        test -z "$(/usr/bin/printenv MULTPLX_DISCOVERY_PROFILES || true)"
        read -r hello
        echo '{"v":1,"id":"one","type":"receipt","cursor":1}'
        """#
        try script.write(to: peer, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: peer.path)
        let pipe = try NativeHostPipe(home: home, executable: peer, fixtureProfile: user)
        let hello = Data(#"{"op":"hello"}"#.utf8)
        let reply = try await pipe.exchange(hello, id: "one", observe: { _ in })
        #expect(try NativeFrame.decode(reply).cursor == 1)
        try await pipe.waitForShutdown()
        try manager.removeItem(at: user)
        try manager.createSymbolicLink(at: user, withDestinationURL: alternate)
        await #expect(throws: NativeHostError.invalidFrame) {
            try await pipe.exchange(hello, id: "one", observe: { _ in })
        }
    }
}
#endif
