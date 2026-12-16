import AppKit
import Testing
@testable import Multplx

@MainActor
struct WidgetHandoffTests {
    @MainActor private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let gate = WidgetHandoff()
        lazy var notes = WidgetNotesStore(center: NotificationCenter(), handoff: gate)
        lazy var writes = CopyTrayWrites(handoff: gate)
        var file: NotesWidgetFile { NotesWidgetFile(home: root.appending(path: "Workspace"), homeID: "test") }
        var reads = 0
        lazy var tray = CopyTray(store: CopyTrayStore(home: root.appending(path: "Workspace"), homeID: "test"),
                                 writes: writes, clipboard: TrayClipboard { [weak self] in
            self?.reads += 1
            return .text("local")
        } write: { _, _, _ in Issue.record("Unexpected clipboard write"); return false } changeCount: { 0 })

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func pendingQuitKeepsAdmittedPasteAndThawsAfterCancellation() async throws {
        let f = try Fixture()
        defer { f.remove() }
        await f.tray.mount(collapsed: false)
        let accepted = try #require(f.tray.paste())
        let decision = f.gate.requestQuit {
            #expect(f.writes.busy)
            #expect(f.tray.paste() == nil)
            return .terminateCancel
        }
        #expect(decision == .terminateCancel)
        #expect(f.writes.accepting)
        await accepted.value
        let item = try #require(f.tray.items.first)
        #expect(f.reads == 1)
        f.tray.show(item)
        #expect(f.gate.requestQuit { .terminateLater } == .terminateLater)
        await Task.yield()
        #expect(f.tray.confirmRemoval(item) == nil)
        #expect(f.tray.items == [item])
        #expect(throws: CancellationError.self) { try f.writes.enqueue { Issue.record("Unexpected write") } }
        f.gate.cancelQuit()
        let removal = try #require(f.tray.confirmRemoval(item))
        await removal.value
        #expect(f.tray.items.isEmpty)
    }

    @Test func updateBlocksReentrantEditsUntilRollbackOrSuccessfulTransfer() async throws {
        let f = try Fixture()
        defer { f.remove() }
        await f.tray.mount(collapsed: false)
        let page = f.notes.page(for: f.file)
        await page.open()
        page.edit("accepted")
        do {
            try await f.gate.requestUpdate {
                #expect(f.notes.finishSaving())
                await Task.yield()
                page.edit("too late")
                #expect(!page.acceptsEdits)
                #expect(page.text == "accepted")
                #expect(!page.unsaved)
                #expect(f.tray.paste() == nil)
                #expect(f.reads == 0)
                let another = f.notes.page(for: NotesWidgetFile(home: f.root.appending(path: "Workspace"), homeID: "new"))
                await another.open()
                another.edit("also late")
                #expect(!another.unsaved)
                throw UpdateIssue.restored
            }
            Issue.record("Expected rollback")
        } catch UpdateIssue.restored {}
        #expect(page.acceptsEdits)
        page.edit("after rollback")
        let paste = try #require(f.tray.paste())
        await paste.value
        try await f.gate.requestUpdate {
            #expect(f.notes.finishSaving())
            await Task.yield()
            return true
        }
        #expect(!page.acceptsEdits)
        #expect(f.tray.paste() == nil)
        #expect(f.reads == 1)
        #expect(try f.file.read() == Data("after rollback".utf8))
    }

    @Test func saveFailureDefersUpdateWithoutDiscardingTheBuffer() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let page = f.notes.page(for: f.file)
        await page.open()
        page.edit("recover me")
        try f.file.save(Data("external".utf8), replacing: nil)
        try await f.gate.requestUpdate { f.notes.finishSaving() }
        #expect(page.acceptsEdits)
        #expect(page.unsaved)
        #expect(page.text == "recover me")
        #expect(page.problem == .changed)
        page.edit("retained")
        #expect(page.text == "retained")
        #expect(try f.file.read() == Data("external".utf8))
    }
}
