import SwiftUI
import Testing
@testable import Multplx

@MainActor struct WidgetExtensionBoardTests {
    private func installation(_ id: String = "tasks", name: String = "Counter", revision: UInt64 = 1,
                              enabled: Bool = true, state: String = "active", active: Bool = true,
                              placements: [String] = ["widget"], permissions: [String] = [],
                              sources: [WidgetExtensionSource]? = nil, grants: [String] = [],
                              previous: UInt64? = nil, surfaces: [String] = ["widget", "expanded", "sidebar"]) -> WidgetExtensionItem {
        let manifest = WidgetExtensionManifest(id: id, name: name, sdkVersion: 1,
                                              surfaces: surfaces,
                                              permissions: permissions, sources: sources)
        let release = WidgetExtensionRelease(version: revision, manifest: manifest)
        return WidgetExtensionItem(id: id, revision: revision, generation: 1, enabled: enabled, state: state,
                                   active: active ? release : nil, candidate: state == "active" ? nil : release,
                                   previous: previous, error: nil, grants: grants, placements: placements,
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

    @Test(arguments: ["two", "three"])
    func wideningAStackedWidgetPreservesItsPreferredHeightAndBottom(_ id: String) throws {
        let widgets = [installation("one"), installation("two"), installation("three")]
        var layout = WidgetLayout()
        // The first and third default to the right and have no saved position.
        var middle = try #require(layout.board(widgets).first { $0.id == .custom("two") })
        middle.placement.right = true
        layout.update(middle, priority: false)
        let original = layout
        let short = try #require(TaskTileArea(CGSize(width: 1291, height: 520)))
        let plan = MixedWidgetPlan(area: short, items: layout.board(widgets), page: 0)
        let slot = try #require(plan.slots.first { $0.id == .custom(id) })
        #expect(slot.placement.height == 160 && slot.placement.bottom != slot.item.placement.bottom)
        let wider = short.edit(slot.placement, by: CGSize(width: -4, height: 0), corner: .topLeft)
        let resize = try #require(slot.preferredResize(to: wider, in: short))
        var changed = slot.item
        changed.placement = resize.placement
        layout.update(changed, priority: resize.priority)
        let replanned = MixedWidgetPlan(area: short, items: layout.board(widgets), page: 0)
        #expect(replanned.slots.map(\.id) == plan.slots.map(\.id))
        #expect(replanned.slots.map(\.placement.bottom) == plan.slots.map(\.placement.bottom))
        #expect(replanned.slots.first { $0.id == slot.id }?.placement == wider)

        let restored = WidgetLayout(data: try #require(layout.data), custom: try JSONEncoder().encode(layout.custom))
        let large = try #require(TaskTileArea(CGSize(width: 1291, height: 900)))
        let next = MixedWidgetPlan(area: large, items: restored.board(widgets), page: 0)
        let target = try #require(next.slots.first { $0.id == slot.id })
        #expect(target.item.placement == TaskTilePlacement(right: true, width: 316, height: 244))
        #expect(target.placement.width == 316 && target.placement.height == 244)
        #expect(restored.custom.priority == original.custom.priority)
        #expect(restored.items == original.items)
        for other in widgets where other.id != id {
            #expect(restored.custom.positions[other.id] == original.custom.positions[other.id])
        }
    }

    @Test func tallerSideBySideWidgetKeepsItsHorizontalSlot() throws {
        let widgets = [installation("one"), installation("two")]
        var layout = WidgetLayout()
        for var item in layout.board(widgets) where item.registration != nil {
            item.placement = TaskTilePlacement(right: true, width: 120, height: 180)
            layout.update(item, priority: false)
        }
        let area = try #require(TaskTileArea(CGSize(width: 1291, height: 900)))
        let plan = MixedWidgetPlan(area: area, items: layout.board(widgets), page: 0)
        let slot = try #require(plan.slots.first { $0.id == .custom("two") })
        #expect(slot.placement.inset == 160)
        let taller = area.edit(slot.placement, by: CGSize(width: 0, height: -4), corner: .topLeft)
        let resize = try #require(slot.preferredResize(to: taller, in: area))
        var changed = slot.item
        changed.placement = resize.placement
        layout.update(changed, priority: resize.priority)
        let next = MixedWidgetPlan(area: area, items: layout.board(widgets), page: 0)
        #expect(next.slots.first { $0.id == slot.id }?.placement == taller)
        #expect(changed.placement.inset == 32 && changed.placement.height == 184)

        let both = area.edit(slot.placement, by: CGSize(width: -4, height: -4), corner: .topLeft)
        let diagonal = try #require(slot.preferredResize(to: both, in: area))
        #expect(diagonal.priority && diagonal.placement == both)
    }

    @Test func clampedResizeMakesNoEditAndFoldedResizeKeepsExpandedHeight() throws {
        let area = try #require(TaskTileArea(CGSize(width: 900, height: 800)))
        var entry = try #require(WidgetLayout().board([installation()]).last)
        let fitted = area.fitted(entry.placement)
        let slot = MixedWidgetPlan.Slot(item: entry, placement: fitted)
        let clamped = area.edit(fitted, by: CGSize(width: -4, height: 0), corner: .topLeft)
        #expect(fitted.width == 218 && fitted.inset == 12)
        #expect(slot.preferredResize(to: clamped, in: area)?.placement == nil)
        let diagonal = area.edit(fitted, by: CGSize(width: -4, height: -4), corner: .topLeft)
        let resize = try #require(slot.preferredResize(to: diagonal, in: area))
        #expect(resize.placement == TaskTilePlacement(right: true, width: 312, height: 248))
        #expect(resize.priority)

        entry.collapsed = true
        let folded = MixedWidgetPlan.Slot(item: entry, placement: area.fitted(entry.placement, collapsed: true))
        let shrink = area.edit(folded.placement, by: CGSize(width: 8, height: 12), corner: .topLeft, collapsed: true)
        let result = try #require(folded.preferredResize(to: shrink, in: area))
        #expect(result.placement == TaskTilePlacement(right: true, inset: 12, width: 210, height: 244))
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
        #expect(installation(state: "failed").settingsIssue == "Update failed")
        #expect(installation(state: "failed", active: false).settingsIssue == "Failed")
        for state in ["active", "disabled", "pending", "staging", "rejected"] {
            #expect(installation(state: state).settingsIssue == nil)
        }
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

    @Test func locationChecksReflectPlacementIndependentlyOfPowerAndOpenActions() {
        let locations = WidgetLocation.allCases
        let all = installation(placements: ["widget", "chat", "inspector"], surfaces: locations.map(\.rawValue))
        #expect(WidgetLocation.supported(by: all) == locations)
        #expect(locations.filter { !$0.opens } == [.widget, .sidebar, .chat, .composer])
        #expect(locations.filter(\.opens) == [.inspector, .workspace, .window])
        #expect(locations.filter { $0.selected(in: all) == true } == [.widget, .chat])
        #expect(locations.filter { $0.selected(in: all) == nil } == [.inspector, .workspace, .window])
        #expect(all.onBoard(false) == .place(["chat", "inspector"]))
        let disabled = installation(enabled: false)
        #expect(WidgetLocation.widget.selected(in: disabled) == true)
        #expect(!disabled.mounted(on: "widget"))
        let hidden = installation(placements: [])
        #expect(WidgetLocation.supported(by: hidden) == [.widget, .sidebar])
        #expect(WidgetLocation.widget.selected(in: hidden) == false)
        #expect(hidden.onBoard(true) == .place(["widget"]))
        #expect(hidden.mounted(on: "expanded"))
        #expect(WidgetLocation.supported(by: installation(active: false)).isEmpty)
    }

    @Test func retiredSourceDoesNotTurnOffAWidgetOrRequestAProject() throws {
        let item = installation("calendar", name: "Schedule", permissions: ["retired.events"],
                                grants: ["retired.events"])
        let data = try JSONEncoder().encode(item)
        let restored = try JSONDecoder().decode(WidgetExtensionItem.self, from: data)
        #expect(restored.enabled)
        #expect(!restored.needsProject([]))
        #expect(restored.onBoard(false) == .place([]))
        #expect(WidgetLocation.supported(by: restored) == [.widget, .sidebar])
        #expect(try WidgetExtensionAction.remove.change(for: restored).id == restored.id)
        let registry = SettingsRegistry(demo: false, widgets: [restored])
        #expect(registry.search("Schedule").contains { $0.id == SettingsRegistry.widgetID(restored.id) })
        #expect(registry.search("retired events").isEmpty)
    }

    @Test func settingsSearchIndexesNamesAcrossStatesWithoutIndexingUrlsOrGrants() {
        let source = WidgetExtensionSource(name: "public.weather", url: "https://example.org/specialfeed")
        let widgets = [
            installation(state: "pending", active: false, permissions: [source.name], sources: [source]),
            installation("failed", name: "Schedule", state: "failed", active: false),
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

    @Test func onlyEnabledGitWidgetsWithoutTheirProjectNeedAChoice() {
        let project = NativeProject(id: "checkout", name: "Demo", path: "/fixture/demo")
        let sameName = NativeProject(id: "other", name: project.name, path: "/fixture/other")
        #expect(!installation().needsProject([]))
        #expect(!installation(enabled: false, permissions: ["git.changes"]).needsProject([project]))
        #expect(!installation(state: "failed", active: false, permissions: ["git.changes"]).needsProject([project]))
        var revoked = installation(permissions: ["git.changes"])
        revoked.projectID = project.id
        #expect(revoked.needsProject([project]))
        var item = installation(permissions: ["git.changes"], grants: ["git.changes"])
        #expect(item.needsProject([]))
        #expect(item.needsProject([project]))
        item.projectID = project.id
        #expect(!item.needsProject([project]))
        #expect(item.needsProject([sameName]))
        let moved = NativeProject(id: project.id, name: project.name, path: "/fixture/moved")
        #expect(!item.needsProject([moved]))
        #expect(item.needsProject([moved], bindingMissing: true))
        #expect(!installation().needsProject([moved], bindingMissing: true))
    }

    @Test func recoveryRequiresAnEarlierVersionAndNoReplacementInProgress() {
        #expect(!installation().canRollBack)
        #expect(installation(revision: 3, previous: 2).canRollBack)
        #expect(installation(revision: 3, state: "failed", previous: 1).canRollBack)
        for state in ["pending", "staging"] {
            #expect(!installation(revision: 3, state: state, previous: 2).canRollBack)
        }
    }
}
