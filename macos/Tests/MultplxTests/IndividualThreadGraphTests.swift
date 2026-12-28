import AppKit
import Testing
@testable import Multplx

struct IndividualThreadGraphTests {
    static func thread(_ number: Int, busy: Bool = false) -> NativeAgent {
        let id = "thread-\(number)"
        let target = NativeTarget(homeID: "home-main", ownerID: "owner", epoch: 1,
                                  conversationID: id, taskID: id, attemptID: "attempt-\(id)",
                                  generation: 1, revision: 1, executionID: busy ? "execution" : "",
                                  sessionID: nil, turnID: busy ? "turn" : nil)
        return NativeAgent(target: target, name: "Thread \(number)", role: "worker", provider: "codex",
                           state: busy ? "busy" : "idle")
    }

    @Test func emptyAndWorkingThreadsRemainSelectableOutsideTheMainBranch() throws {
        let empty = Self.thread(1)
        let busy = Self.thread(2, busy: true)
        var native = AgentFixture.snapshot()
        native.agents += [empty, busy]
        let model = GraphModel(try PortfolioSnapshot(native: native, home: AgentFixture.home))
        let root = GraphModel.rootID
        let emptyID = PortfolioTask.key(for: empty.target)
        let busyID = PortfolioTask.key(for: busy.target)
        let node = try #require(model.byID[emptyID])
        #expect(node.parentID == nil && !node.isRoot && !node.isHistorical)
        #expect(node.title == empty.name && node.subtitle == "Individual thread")
        #expect(node.chatRecipient != nil && node.hostAgent?.messages.isEmpty == true)
        #expect(!node.workingInOrbit && node.statusLabel == "Idle")
        #expect(model.byID[busyID]?.workingInOrbit == true)
        #expect(OrbitFilters.matches(model, query: "Individual thread").map(\.id) == [emptyID, busyID])

        let layout = GraphLayout(rootID: root, branches: model.nodes.map(\.branch))
        #expect(layout[root]?.visibleChildren == 2)
        #expect(layout.placements.suffix(2).map(\.id) == [emptyID, busyID])
        #expect(layout[emptyID]?.parentID == nil && layout[busyID]?.parentID == nil)
        let mainFrame = try #require(layout[root]?.frame)
        let threadFrame = try #require(layout[emptyID]?.frame)
        #expect(mainFrame.midY == threadFrame.midY && mainFrame.maxX < threadFrame.minX)

        let scene = OrbitFilters(collapsed: [root]).scene(model)
        #expect(scene.bodies.map(\.id) == [root, emptyID, busyID])
        #expect(scene.children[0].isEmpty)
        var camera = OrbitCamera()
        camera.pan = .init(10, 20)
        camera.magnify(1.25)
        let points = scene.project(at: 1.5, camera: camera, size: CGSize(width: 850, height: 327))
        for id in [emptyID, busyID] {
            let index = try #require(scene.indices[id])
            #expect(scene.bodies[index].parent == nil && scene.path(to: index) == [index])
            #expect(OrbitScene.hit(points[index].center, in: points) == index)
        }
        #expect(OrbitFilters(scope: emptyID).scene(model).bodies.map(\.id) == [emptyID])
    }

    @Test func independentDelegationsKeepTheirOwnPathsAndHitTargets() throws {
        var native = AgentFixture.snapshot()
        let first = Self.thread(1), second = Self.thread(2)
        native.agents[1].parentID = first.id
        native.agents[3].parentID = second.id
        let mainChild = NativeAgent(target: AgentFixture.target("main-child"), name: "Main child",
                                    role: "tester", provider: "codex", state: "idle", parentID: "main")
        native.agents += [second, first, mainChild]
        let snapshot = try PortfolioSnapshot(native: native, home: AgentFixture.home)
        let model = GraphModel(snapshot)
        let firstID = PortfolioTask.key(for: first.target), secondID = PortfolioTask.key(for: second.target)
        let scope = PortfolioTask.key(for: native.agents[1].target)
        let leaf = PortfolioTask.key(for: native.agents[2].target)
        let other = PortfolioTask.key(for: native.agents[3].target)
        let direct = PortfolioTask.key(for: mainChild.target)
        let root = GraphModel.rootID
        let layout = GraphLayout(rootID: root, branches: model.nodes.map(\.branch))
        #expect(layout[root]?.visibleChildren == 1 && layout[direct]?.parentID == root)
        #expect(layout[firstID]?.parentID == nil && layout[scope]?.parentID == firstID)
        #expect(layout[secondID]?.parentID == nil && layout[other]?.parentID == secondID)
        #expect(layout[scope]?.visibleChildren == 1 && layout[leaf]?.parentID == scope)
        let scene = OrbitFilters().scene(model)
        let child = try #require(scene.indices[leaf])
        let peer = try #require(scene.indices[other])
        #expect(Set(scene.path(to: child).map { scene.bodies[$0].id }) == [firstID, scope, leaf])
        #expect(Set(scene.path(to: peer).map { scene.bodies[$0].id }) == [secondID, other])
        var camera = OrbitCamera()
        camera.pan = .init(10, 14)
        camera.magnify(1.15)
        for time in [0.0, 1.5, 100, 500] {
            let points = scene.project(at: time, camera: camera, size: CGSize(width: 850, height: 327))
            for index in points.indices {
                #expect(OrbitScene.hit(points[index].center, in: points) == index)
            }
        }
        let folded = OrbitFilters(collapsed: [root, firstID]).scene(model)
        #expect(Set(folded.indices.keys) == [root, firstID, secondID, other])
        let focused = OrbitFilters(scope: firstID).scene(model)
        #expect(focused.bodies.map(\.id) == [firstID, scope, leaf])

        // Removing a worker from the graph never links its children to Main,
        // even when Main is collapsed. Only the visible edges survive.
        let hidden = GraphModel(snapshot, visibility: [first.target: true])
        let detached = GraphLayout(rootID: root, branches: hidden.displayedNodes.map(\.branch), collapsed: [root])
        #expect(detached[scope]?.parentID == nil && detached[leaf]?.parentID == scope)
        let visible = OrbitFilters(collapsed: [root]).scene(hidden)
        let detachedChild = try #require(visible.indices[leaf])
        #expect(Set(visible.path(to: detachedChild).map { visible.bodies[$0].id }) == [scope, leaf])
        #expect(visible.indices[firstID] == nil && visible.indices[direct] == nil)
    }

    @Test func earlierDelegationCanBeRevealedUnderItsArchivedWorker() throws {
        var native = AgentFixture.snapshot()
        var thread = Self.thread(1)
        thread.archived = true
        native.agents[3].parentID = thread.id
        native.agents[3].archived = true
        native.agents.append(thread)
        let model = GraphModel(try PortfolioSnapshot(native: native, home: AgentFixture.home))
        let root = GraphModel.rootID
        let worker = PortfolioTask.key(for: thread.target)
        let child = PortfolioTask.key(for: native.agents[3].target)
        var filters = OrbitFilters(collapsed: [root, worker])
        #expect(filters.scene(model).indices[worker] == nil)
        filters.reveal(child, in: model)
        let scene = filters.scene(model)
        #expect(filters.collapsed == [root] && !filters.includeHistory)
        #expect(scene.bodies.map(\.id) == [root, worker, child])
        #expect(scene.bodies.last?.parent == scene.indices[worker])
        #expect(scene.children[0].isEmpty)
    }

    @Test func historyAndVisibilityKeepStandaloneTopology() throws {
        var archived = Self.thread(1)
        archived.archived = true
        let key = PortfolioTask.key(for: archived.target)
        var native = AgentFixture.snapshot()
        native.agents.append(archived)
        let snapshot = try PortfolioSnapshot(native: native, home: AgentFixture.home)
        let model = GraphModel(snapshot)
        var filters = OrbitFilters(collapsed: [GraphModel.rootID])
        #expect(filters.scene(model).indices[key] == nil)
        filters.reveal(key, in: model)
        #expect(filters.collapsed == [GraphModel.rootID])
        let scene = filters.scene(model)
        let index = try #require(scene.indices[key])
        #expect(scene.bodies[index].parent == nil)
        let hidden = GraphModel(snapshot, visibility: [archived.target: true])
        #expect(filters.scene(hidden).indices[key] == nil)
        #expect(OrbitFilters.matches(hidden, query: "Thread 1").map(\.id) == [key])
    }

    @Test func atlasPacksIndependentRootsWithoutDrawingWires() throws {
        var native = AgentFixture.snapshot()
        native.agents = [native.agents[0]] + (1...24).map { Self.thread($0) }
        native.questions = []
        let model = GraphModel(try PortfolioSnapshot(native: native, home: AgentFixture.home))
        let layout = GraphLayout(rootID: GraphModel.rootID, branches: model.nodes.map(\.branch))
        let tree = GraphOrbitLayout(layout)
        #expect(tree.positions.count == 25 && Set(tree.positions).count == 25)
        #expect(tree.parents.allSatisfy { $0 == -1 })
        let scene = GraphAtlasScene(tree)
        let cards = try layout.placements.map { placement in
            GraphCardContent(try #require(model.byID[placement.id]), placement: placement)
        }
        let camera = GraphUniforms(orientation: .init(0, 0, 0, 1), frame: .init(850, 400, 0, 0),
                                   view: .init(1600, 0.25, 1, 0), options: .init(-1, 1, Float(cards.count), 0))
        scene.project(camera, cards, Array(repeating: 140, count: cards.count))
        #expect(scene.wires.isEmpty && scene.activePath == [1])
    }
}

extension NativeSessionTests {
    @Test @MainActor func individualThreadButtonOpensItsExactTargetWithoutAReportingLabel() throws {
        _ = NSApplication.shared
        var native = AgentFixture.snapshot()
        let thread = IndividualThreadGraphTests.thread(1)
        native.agents.append(thread)
        let model = GraphModel(try PortfolioSnapshot(native: native, home: AgentFixture.home))
        let scene = OrbitFilters().scene(model)
        let surface = OrbitSurface(frame: CGRect(x: 0, y: 0, width: 850, height: 327))
        defer { surface.stop() }
        var opened: NativeTarget?
        surface.open = { opened = $0.hostAgent?.target }
        surface.update(model: model, scene: scene, paused: false, reduced: true, focus: nil, resetSequence: 0)
        let buttons = try #require(surface.accessibilityChildren() as? [NSAccessibilityElement])
        let id = "orbit-node-" + PortfolioTask.key(for: thread.target)
        let button = try #require(buttons.first { $0.accessibilityIdentifier() == id })
        let label = try #require(button.accessibilityLabel())
        #expect(label.contains("Individual thread") && label.contains("Worker") && !label.contains("Reports to"))
        #expect(button.accessibilityPerformPress())
        #expect(opened == thread.target)
    }
}

@Test func individualLeaseDoesNotExemptMalformedRootsOrDuplicateDelegates() throws {
    func target(home: String, task: String = "thread-bad") -> NativeTarget {
        NativeTarget(homeID: home, ownerID: "owner", epoch: 1, conversationID: "thread-bad",
                     taskID: task, attemptID: "a", generation: 1, revision: 1,
                     executionID: "pending", sessionID: nil, turnID: nil)
    }
    let valid = target(home: "home-main")
    for (binding, role, parent) in [(valid, "worker", "main" as String?), (valid, "reviewer", nil),
                                     (target(home: "different"), "worker", nil)] {
        var snapshot = AgentFixture.snapshot()
        snapshot.agents.append(NativeAgent(target: binding, name: "Invalid", role: role,
                                           provider: "codex", state: "idle", parentID: parent))
        #expect(throws: NativeHostError.self) { try snapshot.validate() }
    }
    var collision = AgentFixture.snapshot()
    collision.agents.append(NativeAgent(target: target(home: "home-leaf", task: "other"), name: "Other",
                                        role: "researcher", provider: "codex", state: "idle", parentID: "main"))
    #expect(throws: PortfolioError.self) { try PortfolioSnapshot(native: collision, home: AgentFixture.home) }
}
