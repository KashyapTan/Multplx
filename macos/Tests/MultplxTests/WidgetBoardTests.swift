import SwiftUI
import Testing
@testable import Multplx

@MainActor struct WidgetBoardTests {
    @Test func onlyBackgroundIsTranslucentAndAccessibilityOverridesIt() {
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            let normal = WidgetFrameMetrics.background(expanded: false, reduceTransparency: false, contrast: .standard)
            let enlarged = WidgetFrameMetrics.background(expanded: true, reduceTransparency: false, contrast: .standard)
            #expect(abs(normal.fill.resolve(in: environment).opacity - 0.25) < 0.001)
            #expect(normal.material == nil)
            #expect(enlarged.fill == normal.fill)
            #expect(enlarged.material != nil)
            let border = WidgetFrameMetrics.border(resizing: false, contrast: .standard)
            let strong = WidgetFrameMetrics.border(resizing: false, contrast: .increased)
            let active = WidgetFrameMetrics.border(resizing: true, contrast: .standard)
            #expect(abs(border.resolve(in: environment).opacity - 0.08) < 0.001)
            #expect(strong.resolve(in: environment).opacity >= 0.5)
            #expect(active.resolve(in: environment).opacity > strong.resolve(in: environment).opacity)
            #expect(AstraStyle.text.resolve(in: environment).opacity == 1)
            #expect(AstraStyle.muted.resolve(in: environment).opacity == 1)
            for (reduce, contrast) in [(true, ColorSchemeContrast.standard), (false, .increased), (true, .increased)] {
                for expanded in [false, true] {
                    let panel = WidgetFrameMetrics.background(expanded: expanded, reduceTransparency: reduce, contrast: contrast)
                    #expect(panel.fill.resolve(in: environment).opacity == 1)
                    #expect(panel.material == nil)
                }
            }
        }
    }

    @Test func timerDialFitsTwoMontserratDigitsAndFieldEditorAcrossRailSizes() {
        for width in stride(from: CGFloat(82), through: 480, by: 1) {
            let metrics = StayAwakeDialMetrics(width: width, preferred: 70)
            let controls: CGFloat = metrics.showsArrows ? 48 : 2
            let used = controls + 2 * metrics.fieldWidth + 0.35 * metrics.font
            #expect(used <= width + 0.001)
            #expect(metrics.fieldWidth >= 1.4 * metrics.font + 6)
        }
    }

    @Test func everyGridStepKeepsContentPositiveAndGrowthMonotonic() throws {
        let area = try #require(TaskTileArea(CGSize(width: 1440, height: 780)))
        var previousWidth = CGFloat.zero
        var count = 0
        for w in stride(from: 96, through: 480, by: 4) {
            var previousHeight = CGFloat.zero
            let width = CGFloat(w)
            let folded = WidgetFrameMetrics(TaskTilePlacement(width: width, height: 36), collapsed: true)
            #expect(folded.available.width >= 38 && folded.available.height == 24)
            for h in stride(from: 72, through: 756, by: 4) {
                let value = area.fitted(TaskTilePlacement(width: width, height: CGFloat(h)))
                let available = WidgetFrameMetrics(value, collapsed: false).available
                guard available.width >= 82, available.height >= 30,
                      available.width > previousWidth, available.height > previousHeight else {
                    Issue.record("Non-monotonic content at \(w) by \(h)")
                    return
                }
                previousHeight = available.height
                count += 1
            }
            previousWidth = WidgetFrameMetrics(TaskTilePlacement(width: width), collapsed: false).available.width
        }
        #expect(count == 97 * 172)
    }

    @Test func draggingAllCornersPreservesTheOppositeAnchorAcrossBothSides() throws {
        let area = try #require(TaskTileArea(CGSize(width: 1440, height: 780)))
        for right in [false, true] {
            let original = TaskTilePlacement(right: right, inset: 84, bottom: 112, width: 266, height: 320)
            let rect = area.frame(original)
            for corner in TaskTileCorner.allCases {
                for step in stride(from: -800, through: 800, by: 4) {
                    let delta = CGSize(width: step, height: step)
                    let next = area.frame(area.edit(original, by: delta, corner: corner))
                    guard next.width >= 96, next.height >= 72,
                          corner.left ? next.maxX == rect.maxX : next.minX == rect.minX,
                          corner.top ? next.maxY == rect.maxY : next.minY == rect.minY else {
                        Issue.record("Moved opposite edge for \(corner) by \(step)")
                        return
                    }
                }
            }
        }
    }

    @Test func selectedNotificationOpensItsOwnReviewAndAnUnknownOneFallsBackToInbox() throws {
        let workspace = Workspace(demo: true)
        let group = ReviewGroup(id: UUID(), pins: ["leaf", "scope"].map { ReviewPin(AgentFixture.target($0)) })
        let route = ReviewProgress.routePrefix + String(repeating: "1", count: 64)
        workspace.showReviewGroup(group, key: "local", noticeRoute: route)
        guard case .reviewGroup(let selected, let key, let selectedRoute) = workspace.sheet else {
            Issue.record("Expected a review comparison")
            return
        }
        #expect(selected == group)
        #expect(key == "local" && selectedRoute == route)
        workspace.openNotice(task: route)
        #expect(workspace.sheet?.id == WorkspaceSheet.activity.id)
    }

    @Test func copyTrayBlocksQuitOrUpdateEvenBeforeAWritingTaskStarts() async throws {
        let workspace = Workspace(demo: true)
        #expect(!workspace.copyTrayWrites.busy)
        let writing = try workspace.copyTrayWrites.enqueue { }
        #expect(workspace.copyTrayWrites.busy)
        await writing.value
        #expect(!workspace.copyTrayWrites.busy)
    }

    @Test func freshAndMigratedLayoutsOnlyOptIntoTasks() throws {
        #expect(SetupSection.navigation.filter { $0 == .widgets }.count == 1)
        #expect(SetupSection.widgets.identifier == "settings-widgets")
        #expect(!SetupSection.widgets.isLink)
        let layout = WidgetLayout()
        #expect(layout.visible.map(\.id) == [.tasks])
        #expect(layout[.tasks].placement == TaskTilePlacement())
        #expect(Set(WidgetKind.allCases.map(\.title)).count == WidgetKind.allCases.count)
        let previous = TaskTilePlacement(right: true, inset: 44, bottom: 68, width: 308, height: 244)
        let data = try JSONEncoder().encode(previous)
        for stored in [Data(), Data("[]".utf8), Data("corrupt".utf8)] {
            let restored = WidgetLayout(data: stored, legacy: data)
            #expect(restored[.tasks].placement == previous)
            #expect(restored.visible.map(\.id) == [.tasks])
        }
        let preUpgrade = try JSONEncoder().encode([layout[.tasks]])
        let upgraded = WidgetLayout(data: preUpgrade, legacy: data)
        #expect(upgraded == layout)
        let duplicate = try JSONEncoder().encode([layout[.tasks], layout[.tasks]])
        #expect(WidgetLayout(data: duplicate).visible.map(\.id) == [.tasks])
    }

    @Test func reviewGroupsRemainOptInAndHomeScopedWhileTheWindowIsClosed() throws {
        let name = "widgets-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let state = WorkspaceWidgets(defaults: defaults)
        state.activate("first")
        #expect(!state.groupsEnabled)
        var layout = WidgetLayout()
        layout.enable(.reviewGroups, true)
        layout[.reviewGroups].hidden = true
        defaults.set(layout.data, forKey: WidgetPreferences.key("first"))
        state.activate("first", layout: layout)
        #expect(state.groupsEnabled)
        state.activate("other")
        #expect(!state.groupsEnabled)
        state.activate("first")
        #expect(state.groupsEnabled)
        layout.enable(.reviewGroups, false)
        state.activate("first", layout: layout)
        #expect(!state.groupsEnabled)
    }

    @Test func enlargementPreservesTheVisibleInstanceAndOriginalPlacementAcrossPages() throws {
        let area = try #require(TaskTileArea(CGSize(width: 850, height: 300)))
        var layout = WidgetLayout()
        for kind in WidgetKind.allCases { layout.enable(kind, true) }
        let position = layout[.notes].placement
        let plan = WidgetBoardPlan(area: area, items: layout.items, page: 0)
        #expect(plan.pageCount > 1)
        let expanded = plan.including(.notes, items: layout.items)
        #expect(expanded.filter { $0.id == .notes }.count == 1)
        let enlarged = area.frame(WidgetBoardPlan.enlargement(in: area.size))
        #expect(enlarged.midX == area.size.width / 2)
        #expect(enlarged.midY == area.size.height / 2)
        #expect(enlarged.width > area.size.width * 0.9)
        #expect(layout[.notes].placement == position)
        layout.enable(.notes, false)
        let hidden = WidgetBoardPlan(area: area, items: layout.items, page: 0)
        #expect(!hidden.including(.notes, items: layout.items).contains { $0.id == .notes })
    }

    @Test func visibilityAndStorageKeepNoWorkspaceContent() throws {
        var model = WidgetLayout()
        for (index, kind) in WidgetKind.allCases.enumerated() {
            model.enable(kind, true)
            let moved = TaskTilePlacement(right: index.isMultiple(of: 2), inset: 60, bottom: 48,
                                          width: 344, height: 268)
            model.place(kind, at: moved)
            model[kind].collapsed = true
            model[kind].hidden = true
            #expect(model.visible.allSatisfy { $0.id != kind })
            #expect(model[kind].enabled)
            model.enable(kind, false)
            #expect(!model[kind].visible)
            model.enable(kind, true)
            #expect(model[kind].visible && model[kind].collapsed)
            #expect(model[kind].placement == moved)
            #expect(model.visible.first?.id == kind)
        }
        let data = try #require(model.data)
        #expect(WidgetLayout(data: data) == model)
        let records = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        for record in records {
            #expect(Set(record.keys) == ["id", "enabled", "hidden", "collapsed", "placement"])
            let placement = try #require(record["placement"] as? [String: Any])
            #expect(Set(placement.keys) == ["right", "inset", "bottom", "width", "height"])
        }
        model.resetPositions()
        #expect(model.visible.allSatisfy { $0.collapsed && $0.placement == $0.id.initial })
        #expect(model.items.map(\.id) == WidgetKind.allCases)
    }

    @Test func everyVisibleWidgetIsReachableWithoutCoveringAnotherOrTheComposer() throws {
        var model = WidgetLayout()
        for kind in WidgetKind.allCases { model.enable(kind, true) }
        for size in [CGSize(width: 656, height: 96), CGSize(width: 712, height: 140),
                     CGSize(width: 850, height: 360), CGSize(width: 1260, height: 729),
                     CGSize(width: 1920, height: 1120), CGSize(width: 3000, height: 1700)] {
            let area = try #require(TaskTileArea(size))
            for oneSide in [false, true] {
                var items = model.visible
                for i in items.indices {
                    if oneSide { items[i].placement.right = true }
                    items[i].collapsed = i.isMultiple(of: 3)
                    items[i].placement.inset = CGFloat(i * 24)
                    items[i].placement.bottom = CGFloat(i * 32)
                }
                let pages = WidgetBoardPlan(area: area, items: items, page: 0).pageCount
                #expect(WidgetBoardPlan.requiresPaging(items: items, area: area) == (pages > 1))
                var reached = Set<WidgetKind>()
                for page in 0..<pages {
                    let plan = WidgetBoardPlan(area: area, items: items, page: page)
                    var seen: [CGRect] = []
                    for slot in plan.slots {
                        reached.insert(slot.id)
                        let rect = area.frame(slot.placement)
                        #expect(CGRect(origin: .zero, size: size).insetBy(dx: 12, dy: 12).contains(rect))
                        #expect(rect.maxX <= size.width / 2 - 220 || rect.minX >= size.width / 2 + 220)
                        #expect(!seen.contains { $0.intersects(rect) })
                        #expect(rect.width >= 96)
                        #expect(slot.item.collapsed ? rect.height == 36 : rect.height >= 72)
                        seen.append(rect)
                    }
                }
                #expect(reached == Set(WidgetKind.allCases))
            }
        }
    }

    @Test func collapsedAndNarrowLayoutsNeverReplacePreferredExpandedSize() throws {
        let area = try #require(TaskTileArea(CGSize(width: 1440, height: 800)))
        let small = try #require(TaskTileArea(CGSize(width: 656, height: 112)))
        var model = WidgetLayout()
        model.place(.tasks, at: TaskTilePlacement(right: true, inset: 32, bottom: 80, width: 336, height: 232))
        let original = model[.tasks].placement
        model[.tasks].collapsed = true
        let tiny = try #require(WidgetBoardPlan(area: small, items: model.items, page: 0).slots.first)
        #expect(tiny.placement.width == 96 && tiny.placement.height == 36)
        for corner in TaskTileCorner.allCases {
            let next = small.edit(tiny.placement, by: CGSize(width: 4, height: -20), corner: corner, collapsed: true)
            #expect(next.height == 36)
        }
        model[.tasks].collapsed = false
        #expect(WidgetBoardPlan(area: area, items: model.items, page: 0).slots.first?.placement == original)
        model.enable(.tasks, false)
        #expect(WidgetBoardPlan(area: area, items: model.items, page: 0).slots.isEmpty)
    }
}
