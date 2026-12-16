import AppKit
import Testing
@testable import Multplx

struct NotesWidgetTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var file: NotesWidgetFile { NotesWidgetFile(home: root.appending(path: "Workspace"), homeID: "../test") }
        var directory: URL { root.appending(path: "Notes") }
        var url: URL { directory.appending(path: file.name) }
        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        func clean() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func onePrivatePagePerHostAndNoWritesOnLoad() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let file = fixture.file
        #expect(try file.read() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
        let text = Data("A\n🎵\r\n".utf8)
        try file.save(text, replacing: nil)
        #expect(try file.read() == text)
        let other = NotesWidgetFile(home: fixture.root.appending(path: "Workspace"), homeID: "test")
        #expect(try other.read() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path) == ["Notes"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path) == [file.name])
        for (url, permissions) in [(fixture.directory, 0o700), (fixture.url, 0o600)] {
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            #expect(Int(info.st_mode & 0o777) == permissions)
        }
    }

    @Test func rejectsLinksAndPublicPermissions() throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let file = fixture.file
        let bytes = Data("initial".utf8)
        try file.save(bytes, replacing: nil)
        let other = fixture.root.appending(path: "other")
        let manager = FileManager.default
        try manager.linkItem(at: fixture.url, to: other)
        #expect(throws: NotesWidgetFile.Failure.unavailable) { try file.read() }
        try manager.removeItem(at: fixture.url)
        try manager.createSymbolicLink(at: fixture.url, withDestinationURL: other)
        #expect(throws: NotesWidgetFile.Failure.unavailable) { try file.save(Data(), replacing: bytes) }
        #expect(try Data(contentsOf: other) == bytes)
        try manager.removeItem(at: fixture.url)
        try manager.moveItem(at: other, to: fixture.url)
        try #require(chmod(fixture.url.path, 0o644) == 0)
        #expect(throws: NotesWidgetFile.Failure.unavailable) { try file.read() }
        try #require(chmod(fixture.url.path, 0o600) == 0)
        try #require(chmod(fixture.directory.path, 0o755) == 0)
        #expect(throws: NotesWidgetFile.Failure.unavailable) { try file.read() }
        try #require(chmod(fixture.directory.path, 0o700) == 0)
        try manager.moveItem(at: fixture.directory, to: other)
        try manager.createSymbolicLink(at: fixture.directory, withDestinationURL: other)
        #expect(throws: NotesWidgetFile.Failure.unavailable) { try file.read() }
        #expect(throws: NotesWidgetFile.Failure.unavailable) { try file.save(Data(), replacing: bytes) }
    }

    @Test @MainActor func rapidEditsFlushInOrderAndRestoreAfterRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let store = WidgetNotesStore()
        let page = store.page(for: fixture.file)
        await page.open()
        for n in 0..<20 {
            page.edit("version \(n)")
            if n.isMultiple(of: 4) { page.flush() }
        }
        let value = "last\nline 🎵 e\u{301}"
        page.edit(value)
        #expect(page.summary == "Unsaved")
        #expect(store.page(for: fixture.file) === page)
        #expect(store.finishSaving())
        #expect(!page.unsaved)
        let restored = NotesWidgetPage(file: fixture.file)
        await restored.open()
        #expect(restored.text.utf8.elementsEqual(value.utf8))
        page.edit("")
        #expect(store.finishSaving())
        #expect(try fixture.file.read() == Data())
    }

    @Test @MainActor func typingAutosavesWithoutExplicitFlush() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let page = NotesWidgetPage(file: fixture.file)
        await page.open()
        page.edit("local text")
        let deadline = ContinuousClock.now + .seconds(3)
        while page.unsaved && page.problem == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!page.unsaved)
        #expect(try fixture.file.read() == Data("local text".utf8))
    }

    @Test @MainActor func failedLoadCannotReplaceDataAndConflictKeepsLocalEdits() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let file = fixture.file
        let store = WidgetNotesStore()
        let page = store.page(for: file)
        let invalid = Data([0xff])
        try file.save(invalid, replacing: nil)
        await page.open()
        #expect(page.phase == .unavailable)
        page.edit("ignored")
        #expect(store.finishSaving())
        #expect(try file.read() == invalid)

        let old = Data("original".utf8)
        try file.save(old, replacing: invalid)
        await page.open()
        #expect(page.text == "original")
        page.edit("private")
        let remote = Data("elsewhere".utf8)
        try file.save(remote, replacing: old)
        #expect(!store.finishSaving())
        #expect(page.problem == .changed)
        await page.open()
        #expect(page.text == "private")
        #expect(page.unsaved)
        #expect(try file.read() == remote)
        try file.save(old, replacing: remote)
        #expect(store.finishSaving())
        #expect(page.problem == nil)
        #expect(try file.read() == Data("private".utf8))
    }

    @Test @MainActor func oversizeInputRemainsEditableAfterSaveFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let store = WidgetNotesStore()
        let page = store.page(for: fixture.file)
        await page.open()
        let text = String(repeating: "a", count: NotesWidgetFile.limit + 1)
        page.edit(text)
        #expect(!store.finishSaving())
        #expect(page.problem == .tooLarge)
        #expect(page.text == text)
        #expect(try fixture.file.read() == nil)
        page.edit("shorter")
        #expect(store.finishSaving())
        #expect(try fixture.file.read() == Data("shorter".utf8))
    }

    @Test @MainActor func hideAndQuitFlushPendingChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let center = NotificationCenter()
        let store = WidgetNotesStore(center: center)
        let page = store.page(for: fixture.file)
        await page.open()
        page.edit("hide")
        center.post(name: NSApplication.didHideNotification, object: nil)
        let deadline = ContinuousClock.now + .seconds(3)
        while page.unsaved && page.problem == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try fixture.file.read() == Data("hide".utf8))
        page.edit("quit")
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        #expect(!page.unsaved)
        #expect(try fixture.file.read() == Data("quit".utf8))
    }

    @Test func notesStayOutsideChatAndProviderPaths() throws {
        let directory = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/Multplx")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("NotesWidget") && $0.hasSuffix(".swift") }
        try #require(!files.isEmpty)
        for file in files {
            let code = try String(contentsOf: directory.appending(path: file), encoding: .utf8)
            for route in ["URLSession", "URLRequest", "import Network", "workspace.chat", "ChatController",
                          "NativeHostTransport", "host.send", "UserDefaults", "Logger(", "print(", "NSLog("] {
                #expect(!code.contains(route), "Unexpected route in \(file)")
            }
        }
    }
}
