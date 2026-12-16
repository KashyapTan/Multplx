import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Multplx

@MainActor private extension HostedView {
    // SwiftUI omits some static text from scroll area children. Sample the
    // leading edge of the laid-out document at sub-line intervals. The
    // inspector below is narrow enough to stack both results in one column.
    func documentText() -> Set<String> {
        guard let document = views(NSScrollView.self).first?.documentView else { return [] }
        let rect = document.visibleRect
        let step = NSFont.systemFontSize / 2
        var lines = Set<String>()
        for y in stride(from: rect.minY + step, to: rect.maxY, by: step) {
            let point = document.convert(CGPoint(x: rect.minX + step, y: y), to: nil)
            guard let node = host.accessibilityHitTest(window.convertPoint(toScreen: point)) as AnyObject?,
                  node.accessibilityRole?() == .staticText,
                  let text = (node.accessibilityValue?() as Any?) as? String else { continue }
            lines.insert(text)
        }
        return lines
    }

    // The raster is decorative, so check its actual rendering on this view.
    func displaysRedImage() -> Bool {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)
        else { return false }
        return color.redComponent > 0.8 && color.greenComponent < 0.4 && color.blueComponent < 0.4
    }
}

@Suite(.serialized) @MainActor
struct WidgetDetailTests {
    @Test func copyTrayTilesAndPreviewsCopyOriginalsAndDismiss() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CopyTrayStore(home: root.appending(path: "demo"), homeID: "fixture")
        var copies = [(data: Data, type: String)]()
        let tray = CopyTray(store: store, writes: CopyTrayWrites(), clipboard: TrayClipboard {
            Issue.record("Unexpected paste")
            return nil
        } write: { data, type, expected in
            guard expected == copies.count else { return false }
            copies.append((data, type))
            return true
        } changeCount: { copies.count })
        let red = Color(.sRGB, red: 1, green: 0, blue: 0)
        let picture = try #require(ImageRenderer(content: red.frame(width: 512, height: 256)).cgImage)
        let png = try #require(NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]))
        let text = String(repeating: "Text beyond the thumbnail limit. ", count: 20) + "End 👋"
        try await store.save(.image(png))
        try await store.save(.text(text))
        await tray.mount(collapsed: false)
        try #require(Set(tray.items.map(\.kind)) == [.image, .text])

        for height: CGFloat in [30, 52, 72] {
            let strip = HostedView(CopyTrayStrip(tray: tray, height: height, tileWidth: 100)
                .environment(\.accessibilityEnabled, true), width: 145, height: height)
            defer { strip.close() }
            let area = try #require(strip.views(NSScrollView.self).first)
            try await strip.wait(for: "strip controls") {
                strip.widgetElements().contains { $0.label.hasPrefix("Copy full") }
            }
            #expect(area.contentView.frame.height >= 26)
            #expect((area.documentView?.frame.height ?? 0) <= area.contentView.frame.height)
            #expect(area.hasHorizontalScroller == (height >= 52))
        }

        for item in tray.items {
            let kind = item.kind.rawValue
            let copy = "Copy full \(kind) to the clipboard"
            let original = item.kind == .image ? png : Data(text.utf8)
            let type: UTType = item.kind == .image ? .png : .utf8PlainText
            let tile = HostedView(CopyTrayTile(tray: tray, item: item, height: 108)
                .environment(\.accessibilityEnabled, true), width: 200, height: 108)
            defer { tile.close() }
            if item.kind == .image {
                try await tile.wait(for: "red thumbnail") { tile.displaysRedImage() }
            }
            let before = copies.count
            try await tile.pressWidget(copy)
            try await tile.wait(for: "tile copy feedback") {
                tile.widgetElements().contains { $0.label == copy && $0.value == "Copied \(item.label)" }
            }
            #expect(tray.preview == nil)
            #expect(copies.count == before + 1)
            #expect(copies.last?.data == original)
            #expect(copies.last?.type == type.identifier)

            try await tile.pressWidget("Preview saved \(kind)")
            try await tile.wait(for: "preview selection") { tray.preview == item }
            let preview = HostedView(CopyTrayPreview(tray: tray, item: item).environment(\.accessibilityEnabled, true))
            defer { preview.close() }
            if item.kind == .image {
                try await preview.wait(for: "full image") { preview.displaysRedImage() }
                let document = try #require(preview.views(NSScrollView.self).first?.documentView)
                let fitted = document.frame.size
                let zoom = try #require(preview.widgetElements().first { $0.help == "Zoom in on the image" })
                #expect(zoom.role == .button && zoom.label == "Zoom in on image")
                try zoom.press()
                try await preview.wait(for: "larger image") {
                    document.frame.width > fitted.width && document.frame.height > fitted.height
                }
                let fit = try #require(preview.widgetElements().first { $0.help == "Fit the image to the preview" })
                #expect(fit.role == .button && fit.label == "Fit image to preview")
                try fit.press()
                try await preview.wait(for: "image fits again") { document.frame.size == fitted }
            } else {
                try await preview.wait(for: "complete saved text") { preview.documentText().contains(text) }
            }
            #expect(copies.count == before + 1)
            try await preview.pressWidget(copy)
            try await preview.wait(for: "preview copy") { copies.count == before + 2 }
            #expect(copies.last?.data == original)
            #expect(copies.last?.type == type.identifier)
            try await preview.pressWidget("Close Copy Tray preview")
            try await preview.wait(for: "dismissal") { tray.preview == nil }
        }
        #expect(try await store.list() == tray.items)
    }

    @Test func damagedTextIsUnavailableAndCannotReplaceClipboard() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CopyTrayStore(home: root.appending(path: "demo"), homeID: "fixture")
        let clipboard = TrayClipboard(read: { nil }, write: { _, _, _ in
            Issue.record("Corrupt entry reached clipboard")
            return false
        }, changeCount: { 0 })
        let tray = CopyTray(store: store, writes: CopyTrayWrites(), clipboard: clipboard)
        try await store.save(.text("original"))
        await tray.mount(collapsed: false)
        let item = try #require(tray.items.first)
        let url = store.directory.appending(path: item.name)
        let corrupt = Data([0xff])
        try corrupt.write(to: url)
        tray.show(item)
        let preview = HostedView(CopyTrayPreview(tray: tray, item: item).environment(\.accessibilityEnabled, true))
        defer { preview.close() }
        try await preview.wait(for: "corrupt content warning") {
            preview.widgetElements().contains { $0.role == .staticText && $0.value == "Unavailable" }
        }
        try await preview.pressWidget("Close Copy Tray preview")
        try await preview.wait(for: "dismissal") { tray.preview == nil }
        await tray.copy(item)?.value
        #expect(tray.problem == CopyTrayError.unreadable.errorDescription)
        #expect(tray.copied == nil)
        #expect(try Data(contentsOf: url) == corrupt)
    }
}

private actor ComparisonHost: NativeHostTransport {
    private struct Call: Decodable {
        let op: String
        let target: NativeTarget?
        let category: String?
        let scoped: Bool?
    }

    private struct Reply: Encodable {
        let v = 1
        let id, type: String
        var snapshot: NativeHostSnapshot?
        var page: NativeEventPage?
    }

    private var cursor: UInt64 = 1
    private var delivered = false
    private var docsRevision: UInt64 = 2

    func deliver() {
        delivered = true
        cursor += 1
    }

    func reviseDocs() {
        docsRevision += 1
        cursor += 1
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let call = try JSONDecoder().decode(Call.self, from: request)
        var snapshot = NativeHostSnapshot(ownerID: "owner", homeID: "home-main", cursor: cursor,
                                          service: "foreground", readOnly: false, observedAtMs: 0)
        snapshot.agents = ["main", "api", "ui", "docs"].map {
            let target = AgentFixture.target($0, revision: $0 == "docs" ? docsRevision : 2)
            return NativeAgent(target: target, name: $0.uppercased(), role: "worker",
                               provider: "test", state: "completed", parentDelivered: $0 != "ui" || delivered)
        }
        let encoder = JSONEncoder()
        if call.op == "hello" || call.op == "snapshot" {
            return try encoder.encode(Reply(id: id, type: "snapshot", snapshot: snapshot))
        }
        guard call.op == "read_events", call.scoped == true, call.category == "result",
              let target = call.target, let agent = snapshot.agents.first(where: { $0.target == target }) else {
            Issue.record("Unexpected host request \(call.op)")
            throw NativeHostError.invalidFrame
        }
        let accepted = agent.parentDelivered == true
        let evidence = "proof-\(agent.id)"
        let task = NativeEventTask(target: target, role: agent.role, name: agent.name, state: agent.state,
            evidenceID: evidence, verified: true, delivered: accepted, dependencies: [])
        let row = NativeEvent(id: agent.id, origin: target, target: target, category: "result", kind: "result",
            status: accepted ? "delivered" : "verified", text: "\(agent.name) report", actor: "agent",
            evidenceID: evidence, verified: true, delivered: accepted, read: agent.id == "api")
        let page = NativeEventPage(ownerID: snapshot.ownerID, homeID: snapshot.homeID, cursor: snapshot.cursor,
                                   counts: .init(), events: [row], task: task)
        return try encoder.encode(Reply(id: id, type: "events", page: page))
    }
}

extension WidgetDetailTests {
    @Test func groupComparesCurrentResultsAndEditsMembership() async throws {
        let domain = "ReviewInspector.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let peer = ComparisonHost()
        let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                   transport: peer)
        await host.refresh()
        let power = StayAwakePower(acquire: { _, _ in nil }, release: { _ in false })
        let workspace = Workspace(demo: true, host: host, welcomeDefaults: defaults, awake: StayAwakeSession(power: power))
        let notices = Notices(defaults: defaults, delivery: .init(available: false, authorize: { false },
                                                                  add: { _ in }, remove: { _ in }))
        let store = workspace.reviewGroups
        store.bind(host: host, notices: notices, enabled: { true }, stale: { false })
        let key = try #require(store.storageKey)
        let snapshot = try #require(workspace.store.snapshot)
        var inspector: WidgetContext.Inspector?
        let size = CGSize(width: 520, height: 300)
        let context = WidgetContext(workspace: workspace, snapshot: snapshot, size: size, collapsed: false,
                                    stale: false, present: { inspector = $0 })
        let board = HostedView(ReviewGroupsWidget(context: context).environment(\.accessibilityEnabled, true),
                               width: size.width, height: size.height)
        defer { board.close() }
        var closed = false
        func open(_ button: String) async throws -> HostedView<AnyView> {
            inspector = nil
            closed = false
            try await board.pressWidget(button)
            try await board.wait(for: "inspector presentation") { inspector != nil }
            let present = try #require(inspector)
            let content = present { closed = true }
            return HostedView(AnyView(content.environment(\.accessibilityEnabled, true)), width: 388, height: 760)
        }
        func toggle(_ name: String, in view: HostedView<AnyView>) async throws {
            func option() -> HostedWidgetElement? {
                view.widgetElements().first { $0.role == .checkBox && $0.label.hasPrefix(name + ",") }
            }
            try await view.wait(for: name) { option() != nil }
            try #require(option()).press()
        }

        let picker = try await open("Create a review group")
        defer { picker.close() }
        try await toggle("API", in: picker)
        try await picker.wait(for: "minimum two tasks") {
            picker.widgetElements().contains { $0.label == "Save group (1)" && !$0.isEnabled }
        }
        #expect(!picker.widgetElements().contains { $0.role == .checkBox && $0.label.hasPrefix("MAIN,") })
        try await toggle("UI", in: picker)
        try await picker.pressWidget("Save group (2)")
        try await board.wait(for: "waiting group") {
            closed && board.widgetElements().contains { $0.value == "Waiting for 1 result" }
        }
        let group = try #require(store.groups.first)
        #expect(group.pins == ["api", "ui"].map { ReviewPin(AgentFixture.target($0)) })
        let row = try #require(board.widgetElements().first { $0.value == "Waiting for 1 result" })
        #expect(row.label.contains(group.code))
        let detail = try await open(row.label)
        defer { detail.close() }
        let waiting: Set<String> = ["Waiting · 1 of 2 delivered", "API report", "UI report", "proof-api", "proof-ui",
                                    "api · r2", "ui · r2", "Read", "Unread", "Verified · Awaiting delivery"]
        try await detail.wait(for: "both original reports and delivery status") {
            waiting.isSubset(of: detail.documentText())
        }
        await peer.deliver()
        await host.refresh()
        try await detail.wait(for: "delivered comparison") { detail.documentText().contains("Ready to review") }
        #expect(!detail.documentText().contains("Verified · Awaiting delivery"))
        try await board.wait(for: "ready group") { board.widgetElements().contains { $0.value == "Compare 2 results" } }
        #expect(store.status(group)?.members.map { $0.result?.read } == [true, false])

        try await detail.pressWidget("Change tasks")
        try await toggle("DOCS", in: detail)
        try await detail.wait(for: "three selected tasks") {
            detail.widgetElements().contains { $0.label == "Save group (3)" && $0.isEnabled }
        }
        // Two valid selections remain, but the third was revised mid-edit.
        await peer.reviseDocs()
        await host.refresh()
        try await detail.wait(for: "stale selection blocks save") {
            detail.widgetElements().contains { $0.label == "Save group (2)" && !$0.isEnabled }
        }
        try await detail.pressWidget("Remove unavailable selections")
        try await detail.wait(for: "valid selection restored") {
            detail.widgetElements().contains { $0.label == "Save group (2)" && $0.isEnabled }
        }
        try await toggle("UI", in: detail)
        try await detail.wait(for: "removed UI") { detail.widgetElements().contains { $0.label == "Save group (1)" } }
        try await toggle("DOCS", in: detail)
        try await detail.pressWidget("Save group (2)")
        try await board.wait(for: "replacement saved") { closed && store.groups.first?.id != group.id }
        let replacement = try #require(store.groups.first)
        let expected = [ReviewPin(AgentFixture.target("api")), ReviewPin(AgentFixture.target("docs", revision: 3))]
        #expect(replacement.pins == expected)
        let saved = try #require(defaults.data(forKey: key))
        #expect(try JSONDecoder().decode([ReviewGroup].self, from: saved) == [replacement])
        try await detail.wait(for: "old comparison invalidated") {
            detail.widgetElements().contains { $0.label == "Open Inbox" }
                && !detail.widgetElements().contains { $0.role == .checkBox }
        }

        try await board.wait(for: "new group row") {
            board.widgetElements().contains { $0.label.contains(replacement.code) }
        }
        let newRow = try #require(board.widgetElements().first { $0.label.contains(replacement.code) })
        let updated = try await open(newRow.label)
        defer { updated.close() }
        try await updated.wait(for: "current revision") {
            updated.documentText().isSuperset(of: ["docs · r3", "DOCS report", "Ready to review"])
        }
        try await updated.pressWidget("Remove review group \(replacement.code)")
        try await board.wait(for: "removed group") { closed && store.groups.isEmpty }
        #expect(host.snapshot?.agents.map(\.id) == ["main", "api", "ui", "docs"])
    }
}
