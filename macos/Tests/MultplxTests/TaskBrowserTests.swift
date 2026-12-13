import AppKit
import Testing
@testable import Multplx

struct TaskBrowserTests {
    let snapshot = PortfolioSnapshot.preview

    @Test func separatesOpenQuestionsAndReviewFromArchivedRecords() throws {
        let sections = TaskSections(snapshot: snapshot, filter: TaskFilter(), history: false)
        #expect(sections.current(selected: nil, history: false)?.taskID == "checkout")
        #expect(sections.urgent.map(\.taskID) == ["checkout", "inventory"])
        #expect(sections.urgent.map(TaskSections.icon) == ["circle-question-mark", "git-pull-request"])
        #expect(sections.active.map(\.taskID) == ["commerce", "library", "deploy"])
        #expect(sections.archived.map(\.taskID) == ["docs"])
        let key = try #require(sections.archived.first?.id)
        let project = TaskFilter(project: "studio")
        let hidden = TaskSections(snapshot: snapshot, filter: project, history: false)
        #expect(hidden.current(selected: key, history: false)?.taskID == "library")
        #expect(hidden.urgent.isEmpty)
        let visible = TaskSections(snapshot: snapshot, filter: project, history: true)
        #expect(visible.current(selected: key, history: true)?.taskID == "docs")
        let other = TaskSections(snapshot: snapshot, filter: TaskFilter(project: "ops"), history: true)
        #expect(other.current(selected: key, history: true)?.taskID == "deploy")
        #expect(other.archived.isEmpty)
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

@Test @MainActor func largeTaskHistoryIsDeferredAndPollsStayConditional() async throws {
    let fixture = try ChatProviderFixture()
    try fixture.mark("large-history")
    let server = Process()
    server.executableURL = fixture.executable
    server.arguments = ["serve-composer-viz"]
    server.environment = fixture.environment
    try server.run()
    defer { if server.isRunning { server.terminate() } }
    let address = fixture.root.appendingPathComponent("composer-viz-url")
    try #require(await chatEventually { FileManager.default.fileExists(atPath: address.path) })
    let url = try #require(URL(string: String(contentsOf: address, encoding: .utf8)))
    let client = PortfolioClient(endpoint: url)
    let initial = try await client.poll()
    let snapshot = try #require(initial.snapshot)
    #expect(snapshot.tasks.count == 1002)
    #expect(snapshot.artifacts.count == 1000)
    let collapsed = TaskSections(snapshot: snapshot, filter: TaskFilter(), history: false)
    #expect(collapsed.archived.count == 1)
    #expect(collapsed.archived.first?.artifacts.count == 1000)
    #expect(collapsed.urgent.first?.taskID == "coordinator")
    let sections = await PortfolioWork.run {
        #expect(!Thread.isMainThread)
        return TaskSections(snapshot: snapshot, filter: TaskFilter(project: "reports"), history: true)
    }
    #expect(sections.archived.count == 1000)
    #expect(sections.active.isEmpty && sections.urgent.isEmpty)
    let last = try #require(sections.archived.last)
    #expect(sections.current(selected: last.id, history: true)?.taskID == "history-0999")
    #expect(sections.current(selected: last.id, history: false) == nil)
    let search = TaskFilter(search: "report-0999.md")
    let matching = TaskSections(snapshot: snapshot, filter: search, history: true)
    #expect(matching.archived.map(\.taskID) == ["history-0000"])
    let answer = try snapshot.answerMessage(for: #require(snapshot.attention.first), text: "Use the final report")
    #expect(answer.contains("decision fixture-answer"))
    #expect(answer.contains("brief 3"))

    let oversized = try #require(snapshot.artifacts.first { $0.route == "/artifact/data/report-0002.md" })
    do {
        _ = try await client.artifactPreview(oversized)
        Issue.record("Accepted oversized response without Content-Length")
    } catch PortfolioError.responseTooLarge {}

    let unchanged = try await client.poll()
    #expect(unchanged.snapshot == nil)
    try fixture.mark("poll-stale")
    let stale = try await client.poll()
    #expect(stale.isStale && stale.revalidating)
    #expect(stale.snapshot == nil && stale.observationAge == 2.6)
    var warning = PortfolioFreshnessWarning()
    let now = ContinuousClock.now
    let start = warning.update(stale, now: now)
    #expect(!start)
    let prolonged = warning.update(stale, now: now + .seconds(4))
    #expect(prolonged)
    let recovered = warning.update(unchanged, now: now + .seconds(5))
    #expect(!recovered)
    try fixture.unmark("poll-stale")
    func history(_ stage: String) async throws {
        var request = URLRequest(url: url.appendingPathComponent("test-fixture/large-history/" + stage))
        request.httpMethod = "POST"
        let (_, result) = try await URLSession.shared.data(for: request)
        try #require((result as? HTTPURLResponse)?.statusCode == 200)
    }
    let store = PortfolioStore(client: PortfolioClient(endpoint: url))
    await store.refresh()
    try #require(store.snapshot?.tasks.count == 1002)
    try await history("failed")
    let failed = try await client.poll()
    #expect(failed.error == "Fixture unavailable")
    let failure = warning.update(failed, now: now + .seconds(6))
    #expect(failure)
    await store.refresh()
    #expect(store.isStale && store.showsStaleWarning)
    #expect(store.error == "Fixture unavailable")
    #expect(store.snapshot?.tasks.count == 1002)
    try await history("1")
    await store.refresh()
    #expect(!store.isStale && !store.showsStaleWarning && store.error == nil)
    #expect(store.snapshot?.tasks.count == 1002)
    try fixture.mark("poll-redirect")
    do {
        _ = try await client.poll()
        Issue.record("Unexpected redirect accepted")
    } catch PortfolioError.serviceUnavailable(let reason) {
        #expect(reason.contains("302"))
    }
}
