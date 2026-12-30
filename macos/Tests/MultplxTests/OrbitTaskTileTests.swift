import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct OrbitTaskTileTests {
    private let size = CGSize(width: 1440, height: 780)

    @Test func anchorsBottomLeftAndKeepsComposerClearAcrossWindowSizes() throws {
        let initial = TaskTilePlacement()
        let area = try #require(TaskTileArea(size))
        let frame = area.frame(area.fitted(initial))
        #expect(frame.minX == 32)
        #expect(frame.maxY == size.height - 24)
        #expect(initial.visibleRows == 4)
        #expect(initial.description.contains("Left"))
        #expect(TaskTileArea(CGSize(width: 650, height: 780)) == nil)
        #expect(TaskTileArea(CGSize(width: 1440, height: 95)) == nil)
        for size in [CGSize(width: 656, height: 96), CGSize(width: 750, height: 120), size,
                     CGSize(width: 3000, height: 1800)] {
            let area = try #require(TaskTileArea(size))
            for right in [true, false] {
                let fitted = area.fitted(TaskTilePlacement(right: right, inset: 999, bottom: -50,
                                                          width: .greatestFiniteMagnitude, height: 9000))
                let rect = area.frame(fitted)
                #expect(right ? rect.minX >= size.width / 2 + 220 : rect.maxX <= size.width / 2 - 220)
                #expect(CGRect(origin: .zero, size: size).insetBy(dx: 12, dy: 12).contains(rect))
                #expect(rect.width >= 96 && rect.height >= 72)
            }
        }
    }

    @Test func invisibleCornersHoldOppositeAnchorEvenAtLimits() throws {
        let area = try #require(TaskTileArea(size))
        for right in [true, false] {
            let start = TaskTilePlacement(right: right, inset: 92, bottom: 100)
            let before = area.frame(start)
            for corner in TaskTileCorner.allCases {
                _ = corner.cursor
                for amount in [-2000.0, -16, 16, 2000] {
                    let delta = CGSize(width: corner.left ? -amount : amount, height: corner.top ? -amount : amount)
                    let result = area.edit(start, by: delta, corner: corner)
                    let frame = area.frame(result)
                    #expect(corner.left ? before.maxX == frame.maxX : before.minX == frame.minX)
                    #expect(corner.top ? before.maxY == frame.maxY : before.minY == frame.minY)
                    #expect(result == area.fitted(result))
                    if amount == 16 {
                        #expect(result.width == start.width + 16)
                        #expect(result.height == start.height + 16)
                    }
                    if amount == -2000 {
                        #expect(result.width == 96 && result.height == 72)
                        #expect(result.visibleRows == 0)
                    }
                }
            }
        }
    }

    @Test func movingMirrorsToOtherSideAndRestoresOnlyGeometry() throws {
        let area = try #require(TaskTileArea(size))
        let start = TaskTilePlacement()
        let moved = area.edit(start, by: CGSize(width: 1161, height: -19), corner: nil)
        #expect(moved.right && moved.inset == start.inset && moved.bottom == 44)
        #expect(moved.description.contains("Right"))
        let data = try JSONEncoder().encode(moved)
        #expect(TaskTilePlacement.restore(data) == moved)
        #expect(TaskTilePlacement.restore(Data("broken".utf8)) == start)
        let small = try #require(TaskTileArea(CGSize(width: 710, height: 100)))
        #expect(small.fitted(moved) != moved)
        #expect(area.fitted(TaskTilePlacement.restore(data)) == moved)
        #expect(area.edit(moved, by: CGSize(width: -1160, height: 20), corner: nil) == start)
    }

    @Test func hostedTileOpensExactTaskAndLeavesGraphClickable() async throws {
        let suite = "orbit-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let task = try #require(snapshot.active.first)
        var taps = 0
        let view = HostedView(ZStack {
            Button { taps += 1 } label: { Color.gray }.buttonStyle(.plain)
            OrbitTaskTile(workspace: workspace, snapshot: snapshot)
        }.defaultAppStorage(defaults), width: size.width, height: size.height)
        defer { view.close() }
        let area = try #require(TaskTileArea(size))
        let frame = area.frame(TaskTilePlacement())
        try view.click(CGPoint(x: size.width / 2, y: size.height / 2))
        try await view.wait(for: "graph hit testing") { taps == 1 }
        try view.click(CGPoint(x: frame.midX, y: frame.minY + 51))
        try await view.wait(for: "selected task") { workspace.selected == task.key }
        #expect(taps == 1)
    }

    @Test func compactSummaryStillOpensTasks() async throws {
        let suite = "orbit-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let view = HostedView(OrbitTaskTile(workspace: workspace, snapshot: snapshot)
            .defaultAppStorage(defaults), width: 656, height: 96)
        defer { view.close() }
        try view.click(CGPoint(x: 60, y: 64))
        try await view.wait(for: "compact task browser") { workspace.tab == .tasks }
    }

    private func dragHandle<Content: View>(in view: HostedView<Content>, from start: CGPoint, to end: CGPoint) throws {
        // The synthetic window never takes key status. Use its actual
        // hit-tested surface for the whole drag, as AppKit does on capture.
        let hit = try #require(view.host.hitTest(view.host.convert(start, to: view.host.superview)))
        try #require(hit !== view.host && hit.acceptsFirstMouse(for: nil))
        for (type, point) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, end),
                              (.leftMouseUp, end)] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: view.host.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            switch type {
            case .leftMouseDown: hit.mouseDown(with: event)
            case .leftMouseDragged: hit.mouseDragged(with: event)
            default: hit.mouseUp(with: event)
            }
        }
    }

    @Test func heightOnlyDragPreservesPreferredTaskWidthAndInset() async throws {
        let suite = "orbit-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(demo: true, welcomeDefaults: defaults)
        let snapshot = try #require(workspace.store.snapshot)
        let small = try #require(TaskTileArea(CGSize(width: 760, height: 500)))
        let view = HostedView(OrbitTaskTile(workspace: workspace, snapshot: snapshot)
            .defaultAppStorage(defaults), width: small.size.width, height: small.size.height)
        defer { view.close() }
        view.host.layoutSubtreeIfNeeded()
        let rect = small.frame(small.fitted(TaskTilePlacement()))
        #expect(rect.width == 148 && rect.minX == 12)
        let start = CGPoint(x: rect.maxX - 7, y: rect.minY + 7)
        try dragHandle(in: view, from: start, to: CGPoint(x: start.x, y: start.y - 16))
        let key = WidgetPreferences.key("preview")
        try await view.wait(for: "saved height") {
            WidgetLayout(data: defaults.data(forKey: key) ?? Data())[.tasks].placement.height == 184
        }
        let data = try #require(defaults.data(forKey: key))
        let restored = WidgetLayout(data: data)
        let large = try #require(TaskTileArea(size))
        let slot = try #require(WidgetBoardPlan(area: large, items: restored.items, page: 0).slots.first)
        #expect(slot.placement == TaskTilePlacement(height: 184))
        #expect(TaskTilePlacement.restore(defaults.data(forKey: "orbit.tasks.layout.preview") ?? Data()) == slot.placement)
    }

    @Test func wideningAnUpperTaskCardKeepsItsSlotAfterRelease() async throws {
        let suite = "orbit-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = WidgetPreferences.key("preview")
        var layout = WidgetLayout()
        let preferred = TaskTilePlacement(right: true, width: 312, height: 244)
        layout.enable(.questions, true)
        layout.place(.tasks, at: preferred)
        layout.place(.questions, at: preferred)
        let encoded: Data = try #require(layout.data)
        defaults.set(encoded, forKey: key)
        let workspace = Workspace(demo: true, welcomeDefaults: defaults)
        let snapshot = try #require(workspace.store.snapshot)
        let area = try #require(TaskTileArea(CGSize(width: 1291, height: 900)))
        let view = HostedView(OrbitTaskTile(workspace: workspace, snapshot: snapshot)
            .defaultAppStorage(defaults), width: area.size.width, height: area.size.height)
        defer { view.close() }
        view.host.layoutSubtreeIfNeeded()
        let plan = MixedWidgetPlan(area: area, items: layout.board([]), page: 0)
        let task = try #require(plan.slots.first { $0.id == .native(.tasks) })
        #expect(task.placement.bottom == 276)
        let rect = area.frame(task.placement)
        let start = CGPoint(x: rect.minX + 7, y: rect.minY + 7)
        try dragHandle(in: view, from: start, to: CGPoint(x: start.x - 4, y: start.y))
        try await view.wait(for: "saved width") {
            WidgetLayout(data: defaults.data(forKey: key) ?? Data())[.tasks].placement.width == 316
        }
        let restored = WidgetLayout(data: try #require(defaults.data(forKey: key)))
        #expect(restored[.tasks].placement == TaskTilePlacement(right: true, width: 316, height: 244))
        let larger = try #require(TaskTileArea(CGSize(width: 1440, height: 1000)))
        for viewport in [area, larger] {
            let next = MixedWidgetPlan(area: viewport, items: restored.board([]), page: 0)
            #expect(next.slots.map(\.id) == plan.slots.map(\.id))
            #expect(next.slots.map(\.placement.bottom) == [24, 276])
        }
    }

    @Test func hostedTitleMoveAndCornerDragsKeepTaskClosed() async throws {
        let suite = "orbit-test-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let area = try #require(TaskTileArea(size))
        let view = HostedView(OrbitTaskTile(workspace: workspace, snapshot: snapshot)
            .defaultAppStorage(defaults), width: size.width, height: size.height)
        defer { view.close() }
        view.host.layoutSubtreeIfNeeded()
        var current = TaskTilePlacement()
        for corner in TaskTileCorner.allCases.map(Optional.some) + [nil] {
            let rect = area.frame(current)
            let start = corner.map {
                CGPoint(x: $0.left ? rect.minX + 7 : rect.maxX - 7, y: $0.top ? rect.minY + 7 : rect.maxY - 7)
            } ?? CGPoint(x: rect.minX + 42, y: rect.minY + 24)
            let change = corner.map {
                CGSize(width: $0.left ? 20 : -20, height: $0.top ? 16 : -16)
            } ?? CGSize(width: 1080, height: -32)
            let end = CGPoint(x: start.x + change.width, y: start.y + change.height)
            let expected = area.edit(current, by: change, corner: corner)
            try dragHandle(in: view, from: start, to: end)
            try await view.wait(for: "tile move or resize") {
                TaskTilePlacement.restore(defaults.data(forKey: "orbit.tasks.layout.preview") ?? Data()) == expected
            }
            current = expected
            view.host.layoutSubtreeIfNeeded()
        }
        #expect(current.right)
        #expect(workspace.selected == nil)
        #expect(workspace.sheet == nil)
    }
}

extension OrbitTaskTileTests {
    @Test func resizeGridsUseOnlyTheFullNativeRailExtents() throws {
        for size in [CGSize(width: 656, height: 96), CGSize(width: 1120, height: 600),
                     CGSize(width: 3000, height: 1500)] {
            let area = try #require(TaskTileArea(size))
            let left = area.rail(right: false)
            let right = area.rail(right: true)
            #expect(left.minX == 12 && right.maxX == size.width - 12)
            #expect(left.minY == 12 && right.maxY == size.height - 12)
            #expect(left.size == right.size && left.width == area.width && left.width <= 480)
            #expect(right.minX - left.maxX >= 440)
            for side in [false, true] {
                for corner in TaskTileCorner.allCases {
                    let initial = area.fitted(TaskTilePlacement(right: side))
                    let edit = area.edit(initial, by: CGSize(width: 16, height: -4), corner: corner)
                    #expect(area.rail(right: side).contains(area.frame(edit)))
                }
            }
        }
    }

    @Test func resizeFeedbackIsTransientAndCancellationCannotWriteOrResumeOnMouseUp() async throws {
        let suite = "tile-preview-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let area = try #require(TaskTileArea(size))
        let rect = area.frame(TaskTilePlacement())
        let view = HostedView(OrbitTaskTile(workspace: workspace, snapshot: snapshot)
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true),
                              width: size.width, height: size.height)
        defer { view.close() }
        let point = CGPoint(x: rect.maxX - 7, y: rect.minY + 7)
        let destination = CGPoint(x: point.x + 17, y: point.y - 11)
        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: view.host.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        func label() -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == "widget-resize-size" }
        }
        let key = WidgetPreferences.key("preview")
        for reason in ["cancel", "resign", "escape", "commit"] {
            view.host.layoutSubtreeIfNeeded()
            let hit = try #require(view.host.hitTest(view.host.convert(point, to: view.host.superview)))
            hit.mouseDown(with: try event(.leftMouseDown, at: point))
            hit.mouseDragged(with: try event(.leftMouseDragged, at: destination))
            try await view.wait(for: "Snapped size preview") { label() != nil }
            let badge = try #require(label())
            #expect([badge.value, badge.label].contains("232 by 180 points"))
            #expect(defaults.data(forKey: key) == nil)
            switch reason {
            case "cancel": hit.cancelOperation(nil)
            case "resign": NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: view.window)
            case "escape":
                let keyDown = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: view.window.windowNumber, context: nil, characters: "\u{1b}",
                    charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
                ))
                NSApplication.shared.sendEvent(keyDown)
            default: break
            }
            if reason != "commit" { try await view.wait(for: "Cancelled before release") { label() == nil } }
            hit.mouseUp(with: try event(.leftMouseUp, at: destination))
            try await view.wait(for: "Hidden size preview") { label() == nil }
            if reason == "commit" {
                let layout = WidgetLayout(data: try #require(defaults.data(forKey: key)))
                #expect(layout[.tasks].placement == TaskTilePlacement(width: 232, height: 180))
            } else {
                #expect(defaults.data(forKey: key) == nil)
                #expect(defaults.data(forKey: "orbit.tasks.layout.preview") == nil)
            }
        }
    }
}
