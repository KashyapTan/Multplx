import Testing
@testable import Multplx

struct ProjectDirectoryTests {
    private let alpha = NativeProject(id: "a", name: "/src/app", path: "/src/app")
    private let beta = NativeProject(id: "b", name: "app", path: "/archive/client")
    private let docs = NativeProject(id: "d", name: "Manual", path: "/workspace/docs")
    private let groups = [
        NativeProjectGroup(id: "one", name: "Design", projectIDs: ["b", "a"]),
        NativeProjectGroup(id: "two", name: "Development", projectIDs: ["a"]),
        NativeProjectGroup(id: "three", name: "Empty", projectIDs: [])
    ]

    private func directory(_ filter: ProjectDirectory.Filter = .all, _ query: String = "") -> ProjectDirectory {
        ProjectDirectory(projects: [beta, docs, alpha], groups: groups, selectedID: beta.id,
                         search: query, filter: filter)
    }

    @Test func countsDistinctCheckoutsAndShowsPathsOnlyForDuplicates() {
        let visible = directory()
        #expect(visible.projects == [alpha, beta, docs])
        #expect(visible.sections.map(\.projects) == [[alpha, beta], [alpha], [], [docs]])
        #expect(visible.sections.map(\.id) == ["one", "two", "three", nil])
        #expect(visible.disambiguation(docs) == nil)
        #expect(visible.disambiguation(alpha) == alpha.path)
        #expect(visible.disambiguation(beta) == beta.path)
    }

    @Test func combinesAliasPathAndGroupSearchWithLocalFilters() {
        #expect(directory(.selected).projects == [beta])
        #expect(directory(.ungrouped, "  MAN  ").projects == [docs])
        #expect(directory(.grouped, "Manual").sections.isEmpty)
        #expect(directory(.group("one"), "Archive/").projects == [beta])
        #expect(directory(.group("two")).sections.map(\.name) == ["Development"])
        #expect(directory(.all, "deSign").projects == [alpha, beta])
        #expect(directory(.grouped).projects == [alpha, beta])
        #expect(directory(.all, "missing").sections.isEmpty)
        #expect(directory(.all, "client").disambiguation(beta) == beta.path)
    }

    @Test @MainActor func filtersRevealResultsAndRestoreIndependentCollapseState() {
        let model = ProjectSettingsModel()
        model.toggle("one")
        model.toggle(nil)
        #expect(model.isCollapsed("one") && model.isCollapsed(nil))
        #expect(!model.isCollapsed("two"))
        model.search = "manual"
        #expect(!model.isCollapsed(nil))
        model.toggle("two")
        model.search = ""
        #expect(!model.isCollapsed("two"))
        model.filter = .group("one")
        #expect(!model.isCollapsed("one"))
        model.filter = .all
        #expect(model.isCollapsed("one") && model.isCollapsed(nil))
    }
}
