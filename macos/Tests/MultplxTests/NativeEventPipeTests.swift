import Foundation
import Testing
@testable import Multplx

@MainActor struct NativeEventPipeTests {
    @Test func realHostReadsGlobalAndScopedEventsWithoutChangingCursor() async throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["MX_TEST_PRIVATE_HOST"]
            ?? environment["MX_MAC_TEST_BUNDLE"].map { $0 + "/Contents/MacOS/multplx-host" })
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appending(path: "Workspace")
        let pipe = NativeHostPipe(home: home, executable: URL(filePath: path).resolvingSymlinksInPath())
        let host = NativeHostStore(home: home, transport: pipe)
        await host.refresh()
        let original = try #require(host.snapshot)
        let main = try #require(original.main)
        #expect(original.inboxCounts == NativeEventCounts())
        let scoped = host.events(for: main.target)
        await host.events.refresh()
        await scoped.refresh()
        #expect(host.events.isCurrent && scoped.isCurrent)
        #expect(host.events.problem == nil && scoped.problem == nil)
        await host.refresh()
        #expect(host.snapshot?.cursor == original.cursor)
        try await host.stopForQuit(target: main.target, cursor: original.cursor)
    }
}
