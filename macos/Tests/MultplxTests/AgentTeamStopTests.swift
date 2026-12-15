import SwiftUI
import Testing
@testable import Multplx

/// The leaf stop is accepted at 2 and its terminal notification arrives
/// while the client is handing that receipt back to the reviewed batch.
private actor TeamStopPeer: NativeHostTransport {
    enum Change: CaseIterable { case unchanged, added, replacement, reassigned, moved, readOnly, disconnected }
    let change: Change
    private var cursor: UInt64 = 1
    private var notify: (@Sendable (NativeHostChange) -> Void)?
    private(set) var writes = [Data]()

    init(_ change: Change) { self.change = change }

    @MainActor func connect() async throws -> NativeHostStore {
        let host = NativeHostStore(home: AgentFixture.home, transport: self)
        await host.refresh()
        let announce = try #require(await notify)
        host.addObserver { current in
            if current.cursor == 2 { announce(.changed(owner: current.ownerID, cursor: 3)) }
        }
        return host
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        notify = observe
        let frame = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        switch frame?["op"] as? String {
        case "hello", "snapshot":
            if cursor == 3 && change == .disconnected { throw NativeHostError.disconnected }
            var snapshot = NativeHostSnapshot(ownerID: "owner", homeID: "home-main", cursor: cursor,
                service: "foreground", readOnly: cursor >= 3 && change == .readOnly, observedAtMs: 123_000)
            func member(_ name: String, _ parent: String?, _ state: String = "busy") -> NativeAgent {
                let turn = name == "scope" && cursor >= 3 && change == .replacement ? "new-turn" : "\(name)-turn"
                let generation: UInt64 = name == "scope" && cursor >= 3 && change == .reassigned ? 2 : 1
                let target = AgentFixture.target(name, generation: generation, turn: state == "interrupted" ? nil : turn)
                return NativeAgent(target: target, name: name, role: "coordinator", provider: "codex",
                                   state: state, parentID: parent)
            }
            snapshot.agents = [
                member("main", nil),
                member("scope", cursor >= 3 && change == .moved ? "other" : "main", cursor >= 4 ? "stopping" : "busy"),
                member("leaf", "scope", cursor == 1 ? "busy" : cursor == 2 ? "stopping" : "interrupted"),
                member("other", "main")
            ]
            if cursor >= 3 && change == .added { snapshot.agents.append(member("new", "scope")) }
            if cursor == 2 { cursor = 3 }
            let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
            return Data(#"{"v":1,"type":"snapshot","id":"\#(id)","snapshot":\#(json)}"#.utf8)
        case "stop":
            writes.append(request)
            cursor += 1
            return Data(#"{"v":1,"type":"receipt","id":"\#(id)","cursor":\#(cursor),"status":"saved","message":"Recorded"}"#.utf8)
        default:
            Issue.record("Unexpected command")
            throw NativeHostError.invalidFrame
        }
    }
}

@Test(arguments: TeamStopPeer.Change.allCases) @MainActor private func teamStopRechecksReviewedTargetsAcrossTerminalCursorGap(
    change: TeamStopPeer.Change
) async throws {
    let peer = TeamStopPeer(change)
    let host = try await peer.connect()
    let state = try #require(host.snapshot)
    let plan = try #require(AgentTeamStop(root: state.agents[1].target, in: state))
    #expect(plan.members.map(\.id) == ["scope", "leaf"])
    let outcomes = await plan.submit(host: host)
    let writes = await peer.writes
    let complete = change == .unchanged || change == .added
    let expected = complete ? Array(plan.members.reversed()) : [plan.members[1]]
    let targets = try writes.map { try JSONDecoder().decode(NativeTargetPayload.self, from: $0).target }
    #expect(targets.map(\.turnID) == expected.map(\.target.turnID))
    #expect(targets == expected.map(\.target))
    #expect(try writes.map { (try JSONSerialization.jsonObject(with: $0) as? [String: Any])?["id"] as? String }
        == expected.map(\.requestID))
    #expect(outcomes.count == 2)
    #expect(outcomes.first?.contains("Recorded") == true)
    #expect(outcomes.last?.contains(complete ? "Recorded" : "Skipped") == true)
}

private struct TeamStopDetails: View {
    let host: NativeHostStore
    let snapshot: PortfolioSnapshot

    var body: some View {
        if let scope = host.snapshot?.agents.first(where: { $0.id == "scope" }) {
            AgentInspection(agent: scope, snapshot: snapshot, readOnly: !host.isReady).environment(host)
        }
    }
}

@Test @MainActor private func teamStopPartialResultSurvivesRemovalOfReviewButton() async throws {
    let peer = TeamStopPeer(.readOnly)
    let host = try await peer.connect()
    let current = try #require(host.snapshot)
    let snapshot = try PortfolioSnapshot(native: current, home: AgentFixture.home)
    let view = HostedView(TeamStopDetails(host: host, snapshot: snapshot)
        .environment(\.accessibilityEnabled, true))
    defer { view.close() }
    view.window.setFrameOrigin(NSPoint(x: -12_000, y: -12_000))

    func button(_ id: String, in window: NSWindow) -> AnyObject? {
        func find(_ nodes: [Any]) -> AnyObject? {
            for node in nodes {
                let element = node as AnyObject
                if element.accessibilityRole?() == .button && element.accessibilityIdentifier?() == id { return element }
                if let item = find(element.accessibilityChildren?() ?? []) { return item }
            }
            return nil
        }
        window.contentView?.layoutSubtreeIfNeeded()
        return find(window.contentView?.accessibilityChildrenInNavigationOrder() ?? [])
    }
    let reviewID = "agent-review-team-stop"
    let confirmID = "agent-confirm-team-stop"
    try await view.wait(for: "review") { button(reviewID, in: view.window) != nil }
    try #require(button(reviewID, in: view.window)?.accessibilityPerformPress?() == true)
    try await view.wait(for: "confirmation") { view.window.attachedSheet != nil }
    let sheet = try #require(view.window.attachedSheet)
    sheet.ignoresMouseEvents = true
    sheet.alphaValue = 0
    try await view.wait(for: "confirm button") { button(confirmID, in: sheet) != nil }
    try #require(button(confirmID, in: sheet)?.accessibilityPerformPress?() == true)
    try await view.wait(for: "partial team result") {
        host.snapshot?.cursor == 3 && view.window.attachedSheet == nil
            && view.displayedText(matching: { $0.contains("scope · scope · Skipped") }) != nil
    }
    #expect(view.displayedText(matching: { $0.contains("leaf · leaf · Saved") }) != nil)
    #expect(button(reviewID, in: view.window) == nil)
    #expect(await peer.writes.count == 1)
}
