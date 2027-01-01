import Darwin
import Foundation
import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized)
struct SecretLocalProgramTests {
    private enum Failure: Error { case setup }

    private func workspace() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    private func build(in folder: URL, name: String = "SmokeProbe") throws -> URL {
        let source = folder.appending(path: "probe.c")
        let output = folder.appending(path: name)
        let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/SecretLocalProbe.c")
        try FileManager.default.copyItem(at: fixture, to: source)
        let compiler = Process()
        compiler.executableURL = URL(filePath: "/usr/bin/clang")
        compiler.currentDirectoryURL = folder
        compiler.environment = ["HOME": folder.path, "TMPDIR": folder.path, "PATH": "/usr/bin:/bin"]
        var options = ["-std=c11", "-o", name, "probe.c"]
        #if arch(x86_64)
        options.append("-Wl,-adhoc_codesign")
        #endif
        compiler.arguments = options
        compiler.standardInput = FileHandle.nullDevice
        compiler.standardOutput = FileHandle.nullDevice
        compiler.standardError = FileHandle.nullDevice
        try compiler.run()
        compiler.waitUntilExit()
        guard compiler.terminationStatus == 0, chmod(output.path, 0o700) == 0 else { throw Failure.setup }
        return output
    }

    @Test @MainActor func onlyApprovedPrivateInputReachesTheReviewedBuild() async throws {
        let folder = try workspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try build(in: folder)
        let program = try #require(SecretLocalProgram(selected: url))
        let good = try await SecretUseFixture(input: String(repeating: "Q", count: 4096))
        let result = try await good.approve(.local(program))
        #expect(result == "succeeded")
        let wrong = try await SecretUseFixture(input: String(repeating: "W", count: 4096))
        let failed = try await wrong.approve(.local(program))
        #expect(failed == "failed")
    }

    @Test func aReplacedOrModifiedFileRequiresNewReview() throws {
        let folder = try workspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try build(in: folder)
        let program = try #require(SecretLocalProgram(selected: url))
        #expect(program.isCurrent && program.isValid)
        #expect(String(reflecting: program) == "<private>")
        #expect(Mirror(reflecting: program).children.isEmpty)
        let data = try JSONEncoder().encode(program)
        #expect(try JSONDecoder().decode(SecretLocalProgram.self, from: data) == program)
        let copy = folder.appending(path: "Copy")
        try FileManager.default.copyItem(at: url, to: copy)
        #expect(SecretLocalProgram(selected: copy) == nil)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: copy, to: url)
        let replacement = try #require(SecretLocalProgram(selected: url))
        #expect(replacement.sha256 == program.sha256 && replacement != program)
        #expect(!program.isCurrent)
        let file = try FileHandle(forWritingTo: url)
        try file.write(contentsOf: Data(repeating: 0, count: 32))
        try file.close()
        #expect(!replacement.isCurrent)
        #expect(SecretLocalProgram(selected: url) == nil)
    }

    @Test @MainActor func choosingAProgramWhileThePanelReturnsFocusPreservesOnlyTheSelection() async throws {
        let folder = try workspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try build(in: folder)
        let program = try #require(SecretLocalProgram(selected: url))
        let fixture = try await SecretUseFixture(child: true)
        let decision = try await fixture.decision()
        let view = HostedView(SecretUseSheet(decision: decision).environment(\.accessibilityEnabled, true),
                              width: 488, height: 454)
        defer { view.close() }
        try await view.wait(for: "local program destination") {
            view.widgetElements().contains { $0.label == "Local program" }
        }
        let segment = try #require(view.widgetElements().first { $0.label == "Local program" }?.frame)
        let frame = view.host.convert(view.window.convertFromScreen(segment), from: nil)
        try view.click(CGPoint(x: frame.midX, y: frame.midY))
        try await view.wait(for: "local program picker") {
            view.widgetElements().contains { $0.id == "secret-local-program-picker" }
        }
        fixture.presence.interrupted(Notification(name: NSApplication.willResignActiveNotification))
        await decision.prepare(.local(program))
        #expect(decision.review == nil)
        fixture.presence.activated(Notification(name: NSWindow.didBecomeKeyNotification))
        #expect(decision.review == nil)
        #expect(await fixture.peer.calls.isEmpty)
        try await view.pressWidget("Review destination")
        try await view.wait(for: "review of exact program") { decision.review?.recipient == .local(program) }
        #expect(await fixture.peer.calls.isEmpty)
        decision.edit()
        try await view.wait(for: "selection cleared") {
            !view.widgetElements().contains { $0.id == "secret-use-review" }
        }
        await decision.deny()
        #expect(await fixture.peer.calls == ["decline"])
    }

    @Test func rejectsUnsafeSelectionsAndUntrustedDecodedMetadata() throws {
        let folder = try workspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try build(in: folder)
        let program = try #require(SecretLocalProgram(selected: url))
        let data = try JSONEncoder().encode(program)
        var metadata = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for path in ["relative", "/tmp/../Probe", "/tmp/ /Probe", "/tmp/zsh", "/tmp/python3.12",
                     "/tmp/osascript", "/tmp/Run\u{202E}", "/tmp/Run\nNow", "/tmp//Probe", "/tmp/Probe\0"] {
            metadata["path"] = path
            let body = try JSONSerialization.data(withJSONObject: metadata)
            #expect(try !JSONDecoder().decode(SecretLocalProgram.self, from: body).isValid)
        }
        metadata["path"] = program.path
        metadata["codeHash"] = String(repeating: "X", count: 40)
        let invalid = try JSONSerialization.data(withJSONObject: metadata)
        #expect(try !JSONDecoder().decode(SecretLocalProgram.self, from: invalid).isValid)
        let link = folder.appending(path: "LinkedProbe")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(SecretLocalProgram(selected: link) == nil)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.linkItem(at: url, to: link)
        #expect(SecretLocalProgram(selected: url) == nil)
        try FileManager.default.removeItem(at: link)
        try #require(chmod(url.path, 0o722) == 0)
        #expect(SecretLocalProgram(selected: url) == nil)
        try #require(chmod(url.path, 0o700) == 0)
        try #require(chmod(folder.path, 0o722) == 0)
        #expect(SecretLocalProgram(selected: url) == nil)
        try #require(chmod(folder.path, 0o700) == 0)
        let script = folder.appending(path: "Script")
        try Data(("#!" + String(repeating: "a", count: 96)).utf8).write(to: script)
        try #require(chmod(script.path, 0o700) == 0)
        #expect(SecretLocalProgram(selected: script) == nil)
    }
}
