import Foundation
import Testing
@testable import Multplx

@Test(.enabled(if: ProcessInfo.processInfo.environment["MX_MAC_TEST_RUNTIME_HOME"] != nil))
@MainActor func packagedRuntimeFeedsPortfolioAndRecoversVizConnection() async throws {
    let environment = PortfolioRuntime.environment
    let home = try #require(environment["MX_MAC_TEST_RUNTIME_HOME"])
    let nestedHome = try #require(environment["MX_MAC_TEST_NESTED_HOME"])
    let executable = try PortfolioRuntime.defaultExecutable()
    let client = PortfolioClient()
    let store = PortfolioStore(client: client)

    await store.refresh()
    #expect(store.error == nil)
    let first = try #require(store.snapshot)
    #expect(first.home == home)
    #expect(first.statePath == home + "/state")
    #expect(!store.isStale)
    #expect(store.observationAge != nil)

    let coordinator = try #require(first.tasks.first { $0.taskID == "domain" })
    let nested = try #require(first.tasks.first { $0.taskID == "nested" })
    let worker = try #require(first.tasks.first { $0.taskID == "work" })
    let docs = try #require(first.tasks.first { $0.taskID == "docs" })
    #expect(worker.ownerHome == nestedHome)
    #expect(worker.key == nestedHome + "#task:work")
    #expect(first.domains.contains { $0.coordinatorKey == nested.key && $0.validatedHome == nestedHome })
    let graph = GraphModel(first)
    #expect(graph.byID[coordinator.key]?.parentID == GraphModel.rootID)
    #expect(graph.byID[nested.key]?.parentID == coordinator.key)
    #expect(graph.byID[worker.key]?.parentID == nested.key)

    #expect(worker.project.id != docs.project.id)
    #expect(first.projects.contains { $0.id == docs.project.id })
    #expect(first.tasks.filter(TaskFilter(project: docs.project.id).matches).map(\.key) == [docs.key])

    let brief = try #require(worker.artifacts.first { $0.kind == "brief" })
    #expect(brief.sourcePath == nestedHome + "/state/brief-revisions/work-1.md")
    #expect(brief.route?.hasPrefix("/artifact/ref/") == true)
    #expect(TaskFilter(project: worker.project.id, search: brief.title.uppercased()).matches(worker))
    #expect(try await store.readArtifact(brief) == "# Accepted brief\n\nRender this exact accepted child-home brief.\n")
    let uncatalogued = PortfolioArtifact(title: brief.title, kind: brief.kind, sourcePath: brief.sourcePath,
                                         route: "/artifact/ref/" + String(repeating: "0", count: 64))
    await #expect(throws: PortfolioError.self) { try await store.readArtifact(uncatalogued) }

    let unchanged = try await client.poll()
    #expect(unchanged.snapshot == nil)
    #expect(unchanged.observationAge != nil)
    let clock = ContinuousClock()
    let staleDeadline = clock.now + .seconds(5)
    var observedStale = unchanged.isStale
    while !observedStale && clock.now < staleDeadline {
        try await Task.sleep(for: .milliseconds(100))
        observedStale = try await client.poll().isStale
    }
    #expect(observedStale)

    let backlog = """
    # Backlog

    ## In flight

    - [ ] docs - Verify a separate project (repo: docs-site, kind: delivery)
    - [ ] followup - Check refresh of this project (repo: docs-site, kind: delivery)

    """
    try backlog.write(toFile: home + "/data/backlog.md", atomically: true, encoding: .utf8)
    let deadline = clock.now + .seconds(10)
    await store.refresh()
    while clock.now < deadline && store.snapshot?.tasks.contains(where: { $0.taskID == "followup" }) != true {
        try await Task.sleep(for: .milliseconds(100))
        await store.refresh()
    }
    let updated = try #require(store.snapshot)
    #expect(updated.tasks.contains { $0.taskID == "followup" })
    #expect(!store.isStale)

    _ = try await ChatRuntime.command(executable, ["viz", "stop"], environment: environment)
    await store.refresh()
    #expect(store.error != nil)
    #expect(store.isStale)
    #expect(store.snapshot?.tasks.map(\.key) == updated.tasks.map(\.key))

    await store.refresh()
    #expect(store.error == nil)
    #expect(!store.isStale)
    #expect(store.snapshot?.tasks.map(\.key) == updated.tasks.map(\.key))
    #expect(try await store.readArtifact(brief).hasPrefix("# Accepted brief"))
}
