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
