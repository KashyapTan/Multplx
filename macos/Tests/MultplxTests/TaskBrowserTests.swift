import AppKit
import Testing
@testable import Multplx

struct TaskBrowserTests {
    let snapshot = PortfolioSnapshot.preview

    @Test func groupsByCurrentStateAndKeepsProjectSearchAndHistoryTogether() throws {
        let board = TaskBoard(snapshot: snapshot)
        #expect(board.lanes.map(\.id) == [.queued, .working, .needsAnswer, .needsReview, .completed])
        #expect(board.lanes.map { $0.tasks.map(\.taskID) } ==
            [["deploy"], ["commerce", "library"], ["checkout"], ["inventory"], ["docs"]])
        let key = try #require(board.lanes.last?.tasks.first?.id)
        let studio = TaskBoard(snapshot: snapshot, filter: TaskFilter(project: "studio"))
        #expect(studio.lanes.map(\.id) == [.working, .completed])
        #expect(studio.lane(for: key)?.id == .completed)
        #expect(studio.lane(for: nil) == nil)
        let other = TaskBoard(snapshot: snapshot, filter: TaskFilter(project: "ops"))
        #expect(other.lane(for: key) == nil)
        #expect(other.lanes.map(\.id) == [.queued])
        #expect(other.lanes.first?.tasks.first?.taskID == "deploy")
        let none = TaskBoard(snapshot: snapshot, filter: TaskFilter(project: "ops", search: "invoice"))
        #expect(none.lanes.isEmpty)
    }

    @Test func approvalIsScopedAndNeverBecomesAnAnswerableQuestionOrBlocker() throws {
        var state = AgentFixture.snapshot()
        let target = AgentFixture.target("other")
        state.questions.append(NativeQuestion(id: "permission", target: target, kind: "permission",
                                               text: "Continue?", status: "pending"))
        state.questions.append(NativeQuestion(id: "old", target: AgentFixture.target("leaf", revision: 1),
                                               kind: "permission", text: "Stale", status: "pending"))
        state.questions.append(NativeQuestion(id: "closed", target: AgentFixture.target("scope"),
                                               kind: "permission", text: "Closed", status: "answered"))
        state.agents.append(NativeAgent(target: AgentFixture.target("blocker"), name: "Blocked", role: "researcher",
                                        provider: "fixture", state: "blocked"))
        let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
        let board = TaskBoard(snapshot: snapshot)
        #expect(board.lanes.map(\.id) == [.needsAnswer, .needsApproval, .blocked, .idle])
        #expect(board.lanes.flatMap(\.tasks).compactMap { $0.nativeAgent?.id } == ["leaf", "other", "blocker", "scope"])
        #expect(snapshot.attention.map(\.nativeQuestion?.id) == ["q1"])
        #expect(TaskBoard(snapshot: snapshot, filter: .init(search: "Needs approval")).lanes.map(\.id) == [.needsApproval])
        #expect(TaskBoardStatus.needsApproval.symbol != TaskBoardStatus.needsAnswer.symbol)
    }

    @Test @MainActor func boardWidgetAndAgentSearchShareTheCurrentApprovalState() throws {
        let worker = ChatFixture.agent("design", state: "blocked", turn: nil)
        let request = NativeQuestion(id: "read", target: worker.target, kind: "permission",
                                     text: "Allow access?", status: "pending")
        let key = PortfolioTask.key(for: worker.target)
        for pending in [true, false] {
            // An approval can settle while the worker still reports blocked.
            let state = ChatFixture.projection([ChatFixture.agent(), worker], questions: pending ? [request] : [],
                                               cursor: pending ? 2 : 3)
            let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
            let expected: TaskBoardStatus = pending ? .needsApproval : .blocked
            let widgetTask = try #require(snapshot.active.first(where: { $0.key == key }))
            #expect(widgetTask.boardStatus == expected)
            #expect(widgetTask.boardStatusLabel == expected.label)
            let board = TaskBoard(snapshot: snapshot, filter: TaskFilter(search: expected.label))
            #expect(board.lane(for: key)?.id == expected)
            let graph = GraphModel(snapshot)
            let search = OrbitFilters.matches(graph, query: expected.label)
            #expect(search.first(where: { $0.id == key })?.task?.boardStatus == expected)
            #expect(OrbitFilters.matches(graph, query: "Needs approval").contains { $0.id == key } == pending)
            #expect(TaskFilter(search: "Needs approval").matches(widgetTask) == pending)
        }
    }

    @Test func typedReportsAndApplicationApprovalsOnlyChangeLiveTaskLanes() throws {
        var state = AgentFixture.snapshot()
        state.questions = []
        let main = try #require(state.main)
        func worker(_ id: String, state: String = "idle", owner: String = "owner", turn: String? = nil) -> NativeAgent {
            let target = AgentFixture.target(id, owner: owner, turn: turn)
            return NativeAgent(target: target, name: id, role: "researcher", provider: "fixture", state: state,
                               reportedBlocker: true, pendingApplicationApproval: false)
        }
        var review = worker("review")
        review.pendingApplicationApproval = true
        var past = worker("past", owner: "past-owner")
        past.pendingApplicationApproval = true
        var archived = worker("archived")
        archived.archived = true
        archived.pendingApplicationApproval = true
        var queued = worker("queued")
        queued.queue = [.init(id: "new", text: "Continue", held: false)]
        var progress = worker("progress")
        progress.reportedBlocker = false
        progress.messages = [.init(id: "msg", role: "assistant", text: "Blocked earlier", status: "completed")]
        state.agents = [main, worker("idle"), review, past, archived, queued, progress,
                        worker("resumed", state: "busy", turn: "next"), worker("closed", state: "cancelled")]
        let data = try JSONEncoder().encode(state)
        let wire = String(decoding: data, as: UTF8.self)
        #expect(wire.contains("\"reported_blocker\"") && wire.contains("\"pending_application_approval\""))
        let snapshot = try PortfolioSnapshot(native: JSONDecoder().decode(NativeHostSnapshot.self, from: data),
                                             home: AgentFixture.home)
        let board = TaskBoard(snapshot: snapshot)
        func status(_ id: String) -> TaskBoardStatus? {
            let task = snapshot.tasks.first { $0.title == id }
            return board.lane(for: task?.id)?.id
        }
        #expect(status("idle") == .blocked)
        #expect(status("review") == .needsApproval)
        #expect(status("past") == .archived)
        #expect(status("archived") == .archived)
        #expect(status("queued") == .queued)
        #expect(status("progress") == .idle)
        #expect(status("resumed") == .working)
        #expect(status("closed") == .cancelled)
        #expect(snapshot.attention.isEmpty)
    }

    @Test func completionsUseCurrentRevisionDatesAndPageWithoutLosingDeepLinks() throws {
        var state = AgentFixture.snapshot()
        state.agents = Array(state.agents.prefix(1))
        state.questions = []
        for index in 0...24 {
            let target = AgentFixture.target("worker-\(index)")
            var agent = NativeAgent(target: target, name: "Same title", role: "reviewer", provider: "fixture",
                                    state: "completed", parentDelivered: true, hasPendingEffects: false)
            agent.completedAtMs = index == 0 ? nil : UInt64(index)
            agent.messages = [NativeMessage(id: "last", role: "assistant", text: "Update", status: "completed",
                                            timestampMs: UInt64(1000 - index))]
            state.agents.append(agent)
        }
        let data = try JSONEncoder().encode(state)
        #expect(String(decoding: data, as: UTF8.self).contains("\"completed_at_ms\""))
        let snapshot = try PortfolioSnapshot(native: JSONDecoder().decode(NativeHostSnapshot.self, from: data),
                                             home: AgentFixture.home)
        let board = TaskBoard(snapshot: snapshot)
        #expect(board.lanes.map(\.id) == [.completed])
        let completed = try #require(board.lanes.first)
        let page = completed.visible(limit: TaskBoard.pageSize, selected: nil)
        #expect(page.compactMap { $0.nativeAgent?.completedAtMs } == Array((UInt64(15)...24).reversed()))
        let more = completed.visible(limit: page.count + TaskBoard.pageSize, selected: nil)
        #expect(more.count == 20)
        #expect(more.prefix(10).map(\.id) == page.map(\.id))
        #expect(completed.visible(limit: 30, selected: nil).count == 25)
        let oldest = PortfolioTask.key(for: AgentFixture.target("worker-0"))
        #expect(completed.visible(limit: 10, selected: oldest).last?.id == oldest)
        #expect(completed.visible(limit: 10, selected: "other").count == 10)
    }

    @Test func taskCardsShowOnlyTheReportedModelAndNeverInferTheProvider() throws {
        func metadata(_ provider: String, state: String = "idle", actual: String? = nil) throws -> TaskCardModel {
            var worker = ChatFixture.agent("worker", state: state, turn: nil, provider: provider)
            worker.requestedModel = "requested-only"
            worker.actualModel = actual
            let state = ChatFixture.projection([ChatFixture.agent(), worker])
            let snapshot = try PortfolioSnapshot(native: state, home: AgentFixture.home)
            return TaskCardModel(try #require(snapshot.tasks.first))
        }
        let actual = try metadata("claude", actual: "reported")
        #expect(actual.provider == .claude && actual.model == "reported")
        let unknown = try metadata("fixture", actual: "gpt-5")
        #expect(unknown.provider == nil && unknown.label == "Provider unknown, gpt-5")
        #expect(try metadata("codex", actual: "  ").label == "Codex, Model not reported")
        #expect(try metadata("pending", state: "blocked").model == "Unassigned")
        #expect(try metadata("cursor", state: "queued").model == "Queued")
    }

    @Test func searchesDisplayNamesArtifactPathsAndProjectAliases() throws {
        let selection = TaskFilter(search: "   CHECKOUT/brief.md  ")
        #expect(snapshot.tasks.filter(selection.matches).map(\.taskID) == ["checkout"])
        #expect(snapshot.tasks.filter(TaskFilter(search: "Accepted brief").matches).map(\.taskID) == ["checkout"])
        let project = PortfolioProject(id: "shop", name: "Store", path: "/data/store", aliases: ["Retail"],
                                       checkouts: ["/data/sandbox"], registered: true)
        #expect(project.matches("RETAIL"))
        #expect(project.matches("sandbox"))
        #expect(!project.matches("studio"))
        let files = snapshot.artifacts(in: "commerce")
        #expect(files.count == 2)
        #expect(snapshot.artifacts(in: "studio").isEmpty)
        #expect(PortfolioArtifact.results(files + files, search: " Markdown ").count == 2)
        #expect(PortfolioArtifact.results(files, search: "checkout").first?.format.icon == "file-text")
        #expect(PortfolioArtifact.results(files, search: "video").isEmpty)
    }

    @Test func recordsObservedTimeWithoutBorrowingTheWorkspaceTimestamp() throws {
        let data = Data("""
        {"snapshot":{"mx_home":"/sample","portfolio":{"schema":"mx-portfolio.v1",
        "generated":"2026-01-01T00:00:00Z","tasks":[
          {"key":"first","id":"first","state":"working","latest_change":{"summary":"Layout","observed_at":"2025-12-31T23:00:00Z"}},
          {"key":"second","id":"second","state":"working","latest_change":{"observed_at":null}}
        ]}}}
        """.utf8)
        let snapshot = try PortfolioSnapshot.decode(data)
        let task = try #require(snapshot.tasks.first)
        let time = try #require(task.updatedAt)
        #expect(snapshot.generatedAt?.timeIntervalSince(time) == 3600)
        #expect(snapshot.tasks.last?.updatedAt == nil)
        #expect(TaskFilter(search: "Layout").matches(task))
    }

    @MainActor @Test func previewsImagesOnlyFromTheVerifiedCatalogAndBoundsThumbnailSize() async throws {
        let denied = PortfolioArtifact(title: "Unknown", kind: "image", sourcePath: "/private.png",
                                       route: "/artifact/data/uncatalogued.png")
        let store = PortfolioStore(preview: true)
        await #expect(throws: PortfolioError.self) { try await store.artifactPreview(denied) }
        #expect(throws: PortfolioError.self) { try ArtifactPreview.thumbnail(Data("# Text".utf8)) }
        let pixels = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4096, pixelsHigh: 32,
                                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(pixels.representation(using: .png, properties: [:]))
        guard case .image(let image) = try ArtifactPreview.thumbnail(png) else {
            Issue.record("Image was not rendered")
            return
        }
        #expect(image.width == 2048)
        #expect(image.height == 16)
    }
}

@Test @MainActor func largeTaskHistorySharesOneProjectionAndRetainsRecordsOnFailure() async throws {
    let peer = NativePortfolioPeer(count: 1002)
    let host = NativeHostStore(transport: peer)
    let store = PortfolioStore(host: host)
    await store.refresh()
    let first = try #require(store.snapshot)
    #expect(first.tasks.count == 1002)
    #expect(first.active.count == 1)
    #expect(first.tasks.filter(\.isHistory).count == 1001)
    #expect(await peer.calls == ["hello"])
    await peer.fail(.disconnected)
    await store.refresh()
    #expect(store.snapshot?.revision == first.revision)
    #expect(store.isStale && store.showsStaleWarning)
    await peer.fail(nil)
    await store.refresh()
    #expect(!store.isStale && store.error == nil)
    #expect(store.snapshot?.tasks.count == 1002)
}
