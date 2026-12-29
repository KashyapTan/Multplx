import SwiftUI
import Testing
@testable import Multplx

@MainActor struct WidgetExtensionBoardTests {
    private func installation(_ id: String = "tasks", name: String = "Counter", revision: UInt64 = 1,
                              enabled: Bool = true, state: String = "active", active: Bool = true,
                              placements: [String] = ["widget"], permissions: [String] = [],
                              sources: [WidgetExtensionSource]? = nil, grants: [String] = []) -> WidgetExtensionItem {
        let manifest = WidgetExtensionManifest(id: id, name: name, sdkVersion: 1,
                                              surfaces: ["widget", "expanded", "sidebar"],
                                              permissions: permissions, sources: sources)
        let release = WidgetExtensionRelease(version: revision, manifest: manifest)
        return WidgetExtensionItem(id: id, revision: revision, generation: 1, enabled: enabled, state: state,
                                   active: active ? release : nil, candidate: state == "active" ? nil : release,
                                   previous: nil, error: nil, grants: grants, placements: placements,
                                   projectID: nil, shared: false)
    }

    @Test func layoutKeepsNativeDefaultsSeparateFromCustomPlacementAndUpdates() throws {
        var layout = WidgetLayout()
        #expect(layout.items.count == 17)
        #expect(layout.visible.map(\.id) == [.tasks])
        let first = installation()
        var entry = try #require(layout.board([first]).last)
        #expect(entry.id == .custom("tasks"))
        #expect(entry.rawValue != WidgetKind.tasks.rawValue)
        let placement = TaskTilePlacement(right: false, inset: 64, bottom: 36, width: 300, height: 260)
        entry.placement = placement
        entry.collapsed = true
        layout.update(entry, priority: true)
        #expect(layout.items == WidgetLayout().items)
        let encoded = try JSONEncoder().encode(layout.custom)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(first.name))
        let data = try #require(layout.data)
        var restored = WidgetLayout(data: data, custom: encoded)
        #expect(restored == layout)
        let changed = installation(name: "Tally", revision: 2)
        let latest = try #require(restored.board([changed]).first)
        #expect(latest.title == "Tally")
        #expect(latest.placement == placement)
        #expect(latest.placementName(expanded: false) == nil)
        #expect(latest.placementName(expanded: true) == "expanded")
        restored.place(.tasks, at: TaskTilePlacement())
        #expect(restored.board([changed]).first?.id == .native(.tasks))
        restored.custom.remove(first.id)
        #expect(restored.custom == WidgetExtensionLayout())
        #expect(restored.board([]).map(\.id) == [.native(.tasks)])
        #expect(WidgetPreferences.extensionKey("a") != WidgetPreferences.extensionKey("b"))
        #expect(WidgetPreferences.extensionKey("a") != WidgetPreferences.key("a"))
        #expect(WidgetLayout(data: data, custom: Data("invalid".utf8)).items == layout.items)
    }

    @Test func onlyActivePlacedWidgetsRenderAndChangesPreserveOtherSurfaces() throws {
        let layout = WidgetLayout()
        let shown = installation(placements: ["widget", "sidebar"])
        let hidden = installation(placements: ["sidebar"])
        #expect(shown.onBoard(false) == .place(["sidebar"]))
        #expect(hidden.onBoard(true) == .place(["sidebar", "widget"]))
        let second = installation("second")
        let before = try #require(layout.board([shown, second]).last)
        let after = try #require(layout.board([hidden, second]).last)
        #expect(before.placement == after.placement)
        #expect(after.placementName(expanded: false) == "widget")
        for item in [hidden, installation(enabled: false), installation(state: "pending", active: false),
                     installation(state: "failed", active: false), installation(state: "rejected", active: false)] {
            #expect(layout.board([item]).map(\.id) == [.native(.tasks)])
        }
        for state in ["pending", "staging", "failed", "rejected"] {
            let original = installation(state: state)
            #expect(layout.board([original]).map(\.id) == [.native(.tasks), .custom("tasks")])
        }
        #expect(installation(state: "pending").statusLabel == "Review access")
        #expect(installation(state: "failed").statusLabel == "Update failed")
        #expect(installation(state: "rejected").statusLabel == "Update rejected")
    }

    @Test func oneHundredRegistrationsPageAndEnlargeWithoutChangingNativeFootprints() throws {
        let registrations = (0..<100).map { installation("counter-\($0)") }
        let layout = WidgetLayout()
        let entries = layout.board(registrations)
        let area = try #require(TaskTileArea(CGSize(width: 1030, height: 340)))
        let first = MixedWidgetPlan(area: area, items: entries, page: 0)
        #expect(first.pageCount > 1)
        #expect(first.slots.count < entries.count)
        var reached = Set<WidgetBoardID>()
        for page in 0..<first.pageCount {
            let plan = MixedWidgetPlan(area: area, items: entries, page: page)
            #expect(plan.page == page)
            var frames = [CGRect]()
            for slot in plan.slots {
                let rect = area.frame(slot.placement)
                #expect(!frames.contains { $0.intersects(rect) })
                #expect(rect.maxX <= area.size.width / 2 - 220 || rect.minX >= area.size.width / 2 + 220)
                frames.append(rect)
                reached.insert(slot.id)
            }
        }
        #expect(reached == Set(entries.map(\.id)))
        let offPage = WidgetBoardID.custom("counter-99")
        #expect(!first.slots.contains { $0.id == offPage })
        #expect(first.including(offPage, items: entries).filter { $0.id == offPage }.count == 1)
        let compact = MixedWidgetPlan(area: TaskTileArea(overlay: CGSize(width: 410, height: 210)), items: [], page: 0)
        #expect(compact.slots.isEmpty)
        #expect(compact.including(offPage, items: entries).map(\.id) == [offPage])
        #expect(layout[.tasks].placement == WidgetKind.tasks.initial)
    }

    @Test func clippedFramesRespectNativePreviewAtFractionalZoom() {
        let viewport = CGSize(width: 700.5, height: 260.25)
        let content = CGRect(x: 15.25, y: 47.5, width: 200, height: 240)
        func slot(_ id: WidgetBoardID?, rect: CGRect = content) -> WidgetExtensionSlot? {
            WidgetBoardAnchors.slot(id: "counter", placement: "widget", frame: rect, size: viewport,
                                    preview: id.map { ($0, content) })
        }
        #expect(slot(nil)?.frame.maxY == viewport.height)
        #expect(slot(.native(.tasks)) == nil)
        #expect(slot(.custom("other")) == nil)
        #expect(slot(.custom("counter")) == slot(nil))
        #expect(slot(nil, rect: content.offsetBy(dx: 800, dy: 0)) == nil)
    }

    @Test func accessReviewRequiresEveryGrantExactSourceRevisionAndCurrentProject() {
        let source = WidgetExtensionSource(name: "public.weather", url: "https://example.org/weather?city=denver")
        let permissions = ["git.changes", "public.weather", "storage"]
        let item = installation(state: "pending", permissions: permissions, sources: [source])
        let project = NativeProject(id: "checkout", name: "Demo", path: "/fixture/demo")
        var review = WidgetAccessReview(reviewed: item)
        review.checked = ["storage"]
        #expect(review.approval(for: item, projects: [project]) == nil)
        review.checked = Set(permissions)
        #expect(review.approval(for: item, projects: [project]) == nil)
        review.project = project
        #expect(review.approval(for: item, projects: []) == nil)
        #expect(review.approval(for: item, projects: [project]) == .approve(projectID: "checkout"))
        let other = WidgetExtensionSource(name: source.name, url: "https://example.org/news")
        let changed = installation(revision: 2, state: "pending", permissions: permissions, sources: [other])
        #expect(review.approval(for: changed, projects: [project]) == nil)
        for invalid in [installation(state: "pending", permissions: ["unknown"]),
                        installation(state: "pending", permissions: [source.name]),
                        installation(state: "pending", permissions: [source.name], sources: [source, source])] {
            var selection = WidgetAccessReview(reviewed: invalid)
            selection.checked = Set(invalid.candidate?.manifest.permissions ?? [])
            #expect(selection.approval(for: invalid, projects: []) == nil)
        }
    }

    @Test func settingsSearchIndexesNamesAcrossStatesWithoutIndexingUrlsOrGrants() {
        let source = WidgetExtensionSource(name: "public.weather", url: "https://example.org/specialfeed")
        let widgets = [
            installation(state: "pending", active: false, permissions: [source.name], sources: [source]),
            installation("failed", name: "Score table", state: "failed", active: false),
            installation("disabled", name: "Whiteboard", enabled: false)
        ]
        let registry = SettingsRegistry(demo: false, widgets: widgets)
        for item in widgets {
            #expect(registry.search(item.name).contains { $0.id == SettingsRegistry.widgetID(item.id) })
        }
        #expect(registry.search("specialfeed").isEmpty)
        #expect(registry.search("public weather").isEmpty)
        #expect(SettingsRegistry(demo: true, widgets: widgets).search("Whiteboard").isEmpty)
        #expect(Set(registry.entries.map(\.id)).count == registry.entries.count)
    }
}

extension WidgetExtensionBoardTests {
    @Test func tallAndZoomedBoardsPageAtTheRenderLimitAndKeepEveryInstallationReachable() throws {
        var model = WidgetLayout()
        for kind in WidgetKind.allCases { model.enable(kind, true) }
        let registrations = (0..<100).map { installation("counter-\($0)") }
        for height: CGFloat in [1600, 3480.5, 9600] {
            let area = try #require(TaskTileArea(CGSize(width: 2720, height: height)))
            for oneSide in [false, true] {
                var entries = model.board(registrations)
                // A low-priority native card or folded web card still fits past
                // the active frame limit when its lane has physical space.
                entries.reverse()
                for i in entries.indices where entries[i].registration != nil {
                    if oneSide { entries[i].placement.right = true }
                    entries[i].collapsed = i.isMultiple(of: 11)
                }
                let first = MixedWidgetPlan(area: area, items: entries, page: 0)
                #expect(first.pageCount > 1)
                #expect(MixedWidgetPlan.requiresPaging(items: entries, area: area))
                if height >= 3480 {
                    #expect(first.slots.filter { $0.item.needsWebFrame }.count == 32)
                    if !oneSide || height >= 9600 {
                        #expect(first.slots.filter { $0.item.native != nil }.count == 17)
                        #expect(first.slots.filter { $0.item.collapsed }.count == 10)
                    }
                }
                var reached = Set<WidgetBoardID>()
                for index in 0..<first.pageCount {
                    let plan = MixedWidgetPlan(area: area, items: entries, page: index)
                    let web = plan.slots.filter { $0.item.needsWebFrame }
                    #expect(web.count <= 32)
                    #expect(Set(plan.slots.map(\.id)).count == plan.slots.count)
                    reached.formUnion(plan.slots.map(\.id))
                }
                #expect(reached == Set(entries.map(\.id)))
                let next = try #require(entries.first { entry in
                    entry.needsWebFrame && !first.slots.contains { $0.id == entry.id }
                })
                let expanded = first.including(next.id, items: entries)
                #expect(expanded.filter { $0.id == next.id }.count == 1)
                #expect(next.placementName(expanded: true) == "expanded")
            }
        }
    }

    @Test func frameLimitCountsOnlyUnfoldedWebContentAndSharesUnusedCapacity() throws {
        let area = try #require(TaskTileArea(CGSize(width: 1920, height: 3600)))
        let registrations = (0..<33).map { installation("item-\($0)") }
        var entries = WidgetLayout().board(registrations)
        for index in entries.indices { entries[index].placement.right = index < 7 }
        #expect(MixedWidgetPlan.requiresPaging(items: entries, area: area))
        let first = MixedWidgetPlan(area: area, items: entries, page: 0)
        #expect(first.slots.filter { $0.item.needsWebFrame }.count == 32)
        #expect(first.pageCount == 2)
        entries[32].collapsed = true
        #expect(!MixedWidgetPlan.requiresPaging(items: entries, area: area))
        let single = MixedWidgetPlan(area: area, items: entries, page: 1)
        #expect(single.pageCount == 1 && single.page == 0)
        #expect(single.slots.count == 34)
    }

    @Test func regrantOnlyReviewsRevokedActiveCodeAndNeverBypassesPendingChanges() {
        let project = NativeProject(id: "checkout", name: "Demo", path: "/fixture/demo")
        let source = WidgetExtensionSource(name: "public.weather", url: "https://example.org/news")
        let permissions = ["storage", "git.changes", "public.weather"]
        for state in ["active", "disabled", "failed", "rejected"] {
            let item = installation(revision: 5, enabled: state != "disabled", state: state,
                                    permissions: permissions, sources: [source])
            #expect(item.restorableRelease == item.active)
            var review = WidgetAccessReview(reviewed: item)
            #expect(review.approval(for: item, projects: [project]) == nil)
            review.checked = Set(permissions)
            #expect(review.approval(for: item, projects: [project]) == nil)
            review.project = project
            #expect(review.approval(for: item, projects: [project]) == .regrant(projectID: "checkout", jiraPin: nil))
            let replacement = installation(revision: 6, permissions: permissions, sources: [source])
            #expect(review.approval(for: replacement, projects: [project]) == nil)
        }
        for state in ["pending", "staging", "unknown"] {
            #expect(installation(state: state, permissions: permissions).restorableRelease == nil)
        }
        #expect(installation(permissions: permissions, sources: [source], grants: permissions).restorableRelease == nil)
        #expect(installation(permissions: ["storage"]).restorableRelease == nil)
        #expect(installation(state: "failed", active: false, permissions: permissions).restorableRelease == nil)
    }

    @Test func jiraApprovalAndRestorationRequireTheReviewedConnection() {
        let pin = String(repeating: "a", count: 64)
        for state in ["pending", "active"] {
            let item = installation(state: state, permissions: ["jira.assigned"])
            var review = WidgetAccessReview(reviewed: item)
            review.checked = ["jira.assigned"]
            #expect(review.approval(for: item, projects: []) == nil)
            review.jira = WidgetExtensionJiraReview(pin: "invalid", destination: "https://example.org",
                                                     name: nil, identity: nil)
            #expect(review.approval(for: item, projects: []) == nil)
            review.jira = WidgetExtensionJiraReview(pin: pin, destination: "https://example.org",
                                                     name: "widget-jira", identity: "sample")
            let expected: WidgetExtensionAction = state == "pending" ? .approve(projectID: nil, jiraPin: pin)
                                                                    : .regrant(projectID: nil, jiraPin: pin)
            #expect(review.approval(for: item, projects: []) == expected)
            review.clearConnector()
            #expect(review.checked.isEmpty)
            #expect(review.approval(for: item, projects: []) == nil)
        }
    }
}
