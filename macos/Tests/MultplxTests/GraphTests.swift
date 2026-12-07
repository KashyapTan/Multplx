import CoreGraphics
import Foundation
import Testing
@testable import Multplx

@Test func graphKeepsActiveDescendantsThroughCompletedParents() {
    let branches: [GraphLayout.Branch] = [
        .init(id: "finished-coordinator", parentID: "root", isHistorical: true),
        .init(id: "active-worker", parentID: "finished-coordinator", isHistorical: false),
        .init(id: "finished-worker", parentID: "finished-coordinator", isHistorical: true),
        .init(id: "closed", parentID: "root", isHistorical: true),
        .init(id: "closed-child", parentID: "closed", isHistorical: true)
    ]
    let active = GraphLayout(rootID: "root", branches: branches)

    #expect(active.placements.map(\.id) == ["root", "finished-coordinator", "active-worker"])
    #expect(active["root"]?.hiddenHistory == 2)
    #expect(active["finished-coordinator"]?.hiddenHistory == 1)
    #expect(active["active-worker"]?.parentID == "finished-coordinator")

    let partiallyRevealed = GraphLayout(rootID: "root", branches: branches, revealedHistory: ["finished-coordinator"])
    #expect(partiallyRevealed["finished-worker"] != nil)
    #expect(partiallyRevealed["closed"] == nil)

    var collapsedBranches = Set<String>()
    #expect(GraphLayout.setCollapsed(true, branch: "finished-coordinator", in: &collapsedBranches))
    #expect(!GraphLayout.setCollapsed(true, branch: "finished-coordinator", in: &collapsedBranches))
    let collapsed = GraphLayout(rootID: "root", branches: branches, showHistory: true, collapsed: collapsedBranches)
    #expect(collapsed["finished-coordinator"]?.collapsedDescendants == 2)
    #expect(collapsed["active-worker"] == nil)
    #expect(collapsed["closed-child"] != nil)

    #expect(GraphLayout.setCollapsed(false, branch: "finished-coordinator", in: &collapsedBranches))
    #expect(!GraphLayout.setCollapsed(false, branch: "finished-coordinator", in: &collapsedBranches))
    let expanded = GraphLayout(rootID: "root", branches: branches, showHistory: true, collapsed: collapsedBranches)
    #expect(expanded["finished-coordinator"]?.collapsedDescendants == 0)
    #expect(expanded["active-worker"] != nil)
}

@Test func graphLaysOutDeepAndWideBranchesWithoutOverlap() throws {
    let chain = (0..<512).map { depth in
        GraphLayout.Branch(id: "deep-\(depth)", parentID: depth == 0 ? "root" : "deep-\(depth - 1)", isHistorical: false)
    }
    let peers = (0..<24).map { GraphLayout.Branch(id: "peer-\($0)", parentID: "root", isHistorical: false) }
    let layout = GraphLayout(rootID: "root", branches: chain + peers)

    #expect(layout.placements.count == 537)
    let root = try #require(layout["root"]?.frame)
    let first = try #require(layout["deep-0"]?.frame)
    let last = try #require(layout["peer-23"]?.frame)
    let deepest = try #require(layout["deep-511"]?.frame)
    #expect(root.midX == (first.midX + last.midX) / 2)
    #expect(deepest.maxY == layout.bounds.maxY)
    let levelOne = layout.placements.filter { $0.frame.minY == first.minY }
    for (left, right) in zip(levelOne, levelOne.dropFirst()) {
        #expect(left.frame.maxX < right.frame.minX)
    }
}

@Test func graphRecoversMissingParentAndCircularBranches() {
    let branches: [GraphLayout.Branch] = [
        .init(id: "missing-parent", parentID: "unknown", isHistorical: false),
        .init(id: "circular-a", parentID: "circular-b", isHistorical: false),
        .init(id: "circular-b", parentID: "circular-a", isHistorical: false),
        .init(id: "circular-a", parentID: "unknown", isHistorical: false),
        .init(id: "self-parent", parentID: "self-parent", isHistorical: false)
    ]
    let layout = GraphLayout(rootID: "root", branches: branches)

    #expect(layout.placements.map(\.id) == ["root", "missing-parent", "circular-a", "circular-b", "self-parent"])
    #expect(layout["missing-parent"]?.parentID == "root")
    #expect(layout["circular-a"]?.parentID == "root")
    #expect(layout["circular-b"]?.parentID == "circular-a")
    #expect(layout["self-parent"]?.parentID == "root")
}

@Test func graphZoomRemainsCenteredOnCursorAndFitsDeepContent() {
    let viewport = CGSize(width: 800, height: 600)
    let bounds = CGRect(x: 25, y: 45, width: 3_800, height: 19_500)
    var camera = GraphCamera.fit(bounds, in: viewport)
    #expect(camera.visibleRect(in: viewport).contains(bounds))

    let cursor = CGPoint(x: 123, y: 345)
    let initial = camera.graphPoint(cursor)
    camera.zoom(by: 100_000, around: cursor, minimumScale: 0.01)

    #expect(camera.scale == GraphCamera.maximumScale)
    let projected = camera.viewportPoint(initial)
    #expect(abs(projected.x - cursor.x) < 0.000_001)
    #expect(abs(projected.y - cursor.y) < 0.000_001)
}

@Test func graphUsesHomeQualifiedAndVerifiedParents() throws {
    let payload = """
    {"snapshot":{
      "mx_home":"/main",
      "descendants":{"records":[
        {"home":"/scope","validated_home":"/scope","parent_task_key":"main:coordinator","valid":true,"ownership_verified":true},
        {"home":"/other","validated_home":"/other","parent_task_key":"main:coordinator","valid":true,"ownership_verified":false}
      ]},
      "portfolio":{"schema":"mx-portfolio.v1","tasks":[
        {"key":"main:coordinator","id":"coordinator","role":"coordinator","owner":{"home":"/main"}},
        {"key":"scope:coordinator","id":"coordinator","owner":{"home":"/scope"}},
        {"key":"scope:worker","id":"worker","parent_id":"coordinator","owner":{"home":"/scope"}},
        {"key":"explicit:worker","id":"worker","parent_id":"coordinator","owner":{"home":"/scope","parent_home":"/main"}},
        {"key":"other:worker","id":"worker","owner":{"home":"/other"}},
        {"key":"main:question","id":"question","owner":{"home":"/main"},"state":"waiting-human",
         "brief":{"revision":4},"decisions":[{"id":"D1","source":"coordination","state":"open","brief_revision":4,
          "workflow_revision":"flow-2","question":"Which checkout?","answer":null}]}
      ],"native_children":{"records":[
        {"key":"native-parent","child_id":"session-a","parent_task_key":"scope:worker","current_attempt":true,"state":"started"},
        {"key":"native-child","child_id":"session-b","parent_task_key":"scope:worker","parent_native_key":"native-parent",
         "current_attempt":true,"state":"result"}
      ]}}
    }}
    """
    let snapshot = try PortfolioSnapshot.decode(Data(payload.utf8))
    let model = GraphModel(snapshot)

    #expect(model.byID["scope:coordinator"]?.parentID == "main:coordinator")
    #expect(model.byID["scope:worker"]?.parentID == "scope:coordinator")
    #expect(model.byID["explicit:worker"]?.parentID == "main:coordinator")
    #expect(model.byID["other:worker"]?.parentID == GraphModel.rootID)
    #expect(model.byID["native-parent"]?.parentID == "scope:worker")
    #expect(model.byID["native-child"]?.parentID == "native-parent")
    #expect(model.byID["native-child"]?.isHistorical == true)

    let question = try #require(model.byID["main:question"]?.attention.first)
    #expect(GraphQuestionIdentity(question).brief == 4)
    #expect(GraphQuestionIdentity(question).workflow == "flow-2")
    #expect(model.byID["main:question"]?.statusLabel == "Answer needed")
}

@Test func graphDoesNotLinkToAmbiguousHomeOrTaskOwners() throws {
    let data = Data("""
    {"snapshot":{
      "mx_home":"/main",
      "descendants":{"records":[
        {"validated_home":"/scope","parent_task_key":"owner:a","valid":true,"ownership_verified":true},
        {"validated_home":"/scope","parent_task_key":"owner:b","valid":true,"ownership_verified":true}
      ]},
      "portfolio":{"schema":"mx-portfolio.v1","tasks":[
        {"key":"owner:a","id":"coordinator","owner":{"home":"/main"}},
        {"key":"owner:b","id":"coordinator","owner":{"home":"/main"}},
        {"key":"worker","id":"worker","parent_id":"coordinator","owner":{"home":"/scope","parent_home":"/main"}},
        {"key":"owned-here","id":"parent","owner":{"home":"/scope"}},
        {"key":"local-worker","id":"local-worker","parent_id":"parent","owner":{"home":"/scope"}}
      ]}
    }}
    """.utf8)
    let model = GraphModel(try PortfolioSnapshot.decode(data))

    #expect(model.byID["worker"]?.parentID == GraphModel.rootID)
    #expect(model.byID["local-worker"]?.parentID == "owned-here")
}

@Test func graphMessageTargetsOnlyTheSelectedManagedEndpoint() throws {
    let data = Data("""
    {"snapshot":{
      "mx_home":"/main",
      "portfolio":{"schema":"mx-portfolio.v1","tasks":[
        {"key":"/main#task:review","id":"review","title":"Root review","state":"running","role":"coordinator",
         "owner":{"home":"/main","state":"/main/state"},"brief":{"revision":2},
         "attempt":{"id":"attempt-main","generation":1},
         "sessions":[{"provider":"tmux","endpoint":"session:main-review","current":true,"attempt_id":"attempt-main"}]},
        {"key":"/scope#task:review","id":"review","title":"Nested review","state":"running","parent_id":"review",
         "owner":{"home":"/scope","state":"/scope/state","parent_home":"/main"},"brief":{"revision":3},
         "attempt":{"id":"attempt-scope","generation":1},
         "sessions":[{"provider":"tmux","endpoint":"session:scope-review","current":true,"attempt_id":"attempt-scope"}]}
      ],
      "native_children":{"records":[
        {"key":"observed","child_id":"native","parent_task_key":"/scope#task:review","current_attempt":true,"state":"started"}
      ]}}
    }}
    """.utf8)
    let model = GraphModel(try PortfolioSnapshot.decode(data))
    let root = try #require(model.byID[GraphModel.rootID]?.chatRecipient)
    guard case .orchestrator = root else {
        Issue.record("The root should message its orchestrator")
        return
    }
    let worker = try #require(model.byID["/scope#task:review"])
    let recipient = try #require(worker.chatRecipient)
    guard case .managedTask(let target) = recipient else {
        Issue.record("The nested node should carry its managed route")
        return
    }
    #expect(worker.parentID == "/main#task:review")
    #expect(target.key == "/scope#task:review")
    #expect(target.chatRoute?.ownerState == "/scope/state")
    #expect(target.chatRoute?.endpoint == "session:scope-review")
    let native = try #require(model.byID["observed"])
    #expect(native.chatRecipient == nil)
}
