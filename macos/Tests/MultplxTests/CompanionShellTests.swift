import SwiftUI
import Testing
@testable import PersonalShell
@testable import Multplx

@MainActor
struct CompanionShellTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url.resolvingSymlinksInPath()
    }

    @Test func testOpeningPanelAndRestoringStateAreInert() async throws {
        let state = CompanionToolsState()
        #expect(!state.visible)
        state.visible = true
        for item in CompanionToolsState.Tool.allCases { state.selection = item }
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = NSApplication.shared
        let panel = NSHostingView(rootView: PersonalShellView(directory: directory, tabs: state.shells))
        panel.frame = NSRect(x: 0, y: 0, width: 440, height: 380)
        panel.layoutSubtreeIfNeeded()
        #expect(state.shells.sessions.isEmpty)
        #expect(state.shells.current == nil)
        #expect(state.confirmClosingShells())
        #expect(CompanionToolsState().shells.current == nil)
    }

    @Test func testPasteRequiresPermissionAndOriginalFocus() async {
        for newline in ["\n", "\r", "\r\n", "\u{2028}"] {
            let text = "first" + newline + "second"
            #expect(!ShellTerminal.permitPaste(text, focused: { true }, confirm: { false }))
            #expect(ShellTerminal.permitPaste(text, focused: { true }, confirm: { true }))
            var focused = true
            #expect(!ShellTerminal.permitPaste(text, focused: { focused }, confirm: {
                focused = false
                return true
            }))
        }
        #expect(ShellTerminal.permitPaste("plain", focused: { true }, confirm: { Issue.record("Unexpected confirmation"); return false }))
        #expect(!ShellTerminal.permitPaste("text", focused: { false }, confirm: { true }))
        #expect(!ShellTerminal.permitPaste("\u{1b}[201~", focused: { true }, confirm: { true }))
        #expect(!ShellTerminal.permitPaste("a\u{03}b", focused: { true }, confirm: { true }))
        #expect(!ShellTerminal.permitPaste(String(repeating: "x", count: ShellProcess.inputLimit), focused: { true }, confirm: { true }))
        let options = ShellTerminal.configuration
        #expect(!options.enableOsc8Hyperlinks)
        #expect(!options.enableRectangularAreaChecksum)
        #expect(options.kittyClipboardPolicy.isEmpty)
        #expect(options.kittyGraphics.localMediaPolicy.isEmpty)
        #expect(options.scrollback == 4_000)
    }

    @Test func tabSelectionAndCanceledClosePreserveBothSessions() async throws {
        _ = NSApplication.shared
        let home = try folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let other = try folder()
        defer { try? FileManager.default.removeItem(at: other) }
        let tabs = PersonalShellTabs()
        defer { tabs.shutdown() }
        try tabs.open(ShellLaunch(directory: home, home: home))
        let one = try #require(tabs.current)
        try tabs.open(ShellLaunch(directory: other, home: home))
        let two = try #require(tabs.current)
        #expect(one.process.pid != two.process.pid)
        #expect(one.directory == home)
        #expect(two.directory == other)
        #expect(one.terminal !== two.terminal)
        #expect(one.terminal.isAccessibilityElement())
        #expect(one.terminal.accessibilityRole() == .textArea)
        #expect(one.terminal.accessibilityIdentifier() == "terminal-view")
        #expect(one.terminal.accessibilityLabel() == "Shell 1")
        #expect(two.terminal.accessibilityLabel() == "Shell 2")
        #expect(one.terminal.accessibilityValue() == nil)
        #expect(!one.terminal.acceptsInput)
        #expect(!one.terminal.isSelected())
        #expect(two.terminal.isSelected())
        #expect(one.clipboardRead(source: one.terminal) == nil)
        tabs.select(one.id)
        tabs.select(UUID())
        #expect(tabs.current === one)
        #expect(one.terminal.isSelected())
        #expect(!two.terminal.isSelected())
        tabs.close(one) { _ in false }
        #expect(tabs.sessions.count == 2)
        #expect(!one.process.closed)
        tabs.close(one) { $0 == one.title }
        #expect(one.process.closed)
        #expect(tabs.current === two)
        #expect(!two.process.closed)
        tabs.shutdown()
        #expect(two.process.closed)
        #expect(tabs.current == nil)
    }

    @Test func missingFolderNeverFallsBackToTheAppDirectory() async throws {
        let home = try folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let launch = ShellLaunch(directory: home.appendingPathComponent("absent"), home: home)
        let shell = try ShellProcess(launch: launch, columns: 80, rows: 24)
        defer { shell.close() }
        let ended = ShellEvent("Missing folder launch rejected")
        shell.ended = { status in
            #expect(status >> 8 == 126)
            ended.fulfill()
        }
        try await ended.wait()
        #expect(shell.closed)
        #expect(!shell.send([13]))
    }

    @Test func testCleanInteractiveShellHasPrivateSessionAndNoAmbientFiles() async throws {
        let home = try folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let cwd = home.appendingPathComponent("work $ (project)")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false)
        for profile in [".zshenv", ".zshrc", ".zprofile"] {
            try "print PROFILE_RAN".write(to: home.appendingPathComponent(profile), atomically: true, encoding: .utf8)
        }
        let inherited = open("/dev/null", O_RDONLY)
        let sentinel = fcntl(inherited, F_DUPFD, 90)
        try #require(sentinel >= 90)
        defer { Darwin.close(inherited); Darwin.close(sentinel) }
        let launch = ShellLaunch(directory: cwd, home: home)
        #expect(Set(launch.environment.map { $0.split(separator: "=")[0] }) ==
                       ["HOME", "PATH", "SHELL", "LANG", "TERM", "COLORTERM", "HISTFILE", "SAVEHIST"])
        let process = try ShellProcess(launch: launch, columns: 93, rows: 28)
        defer { process.close() }
        var text = ""
        let done = ShellEvent("Clean session exited")
        process.output = { text += String(decoding: $0, as: UTF8.self) }
        process.ended = { status in #expect(status == 0); done.fulfill() }
        process.resize(columns: 105, rows: 41)
        let command = """
        print -r -- "$PWD|$HOME|$HISTFILE|$options[monitor]|$COLUMNS|$LINES|$$"
        [[ -e /dev/fd/\(sentinel) ]] && exit 9
        exit 0
        """
        #expect(process.send(Array((command + "\n").utf8)[...]))
        try await done.wait()
        #expect(!text.contains("PROFILE_RAN"))
        #expect(text.contains("\(cwd.path)|\(home.path)|/dev/null|on|105|41|\(process.pid)"), "\(text)")
        #expect(!process.send([3]))
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".zsh_history").path))
    }

    @Test func closingAnActiveTerminalEndsItsForegroundJob() async throws {
        let directory = try folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let shell = try ShellProcess(launch: ShellLaunch(directory: directory, home: directory),
                                     columns: 80, rows: 24)
        defer { shell.close() }
        let started = ShellEvent("Foreground process attached to private PTY")
        let shellExit = ShellEvent("Shell exited")
        let jobExit = ShellEvent("Foreground process exited")
        var text = ""
        shell.output = { bytes in
            text += String(decoding: bytes, as: UTF8.self)
            if text.contains("-readyZ") { started.fulfill() }
        }
        // Split the marker in the command so its echo cannot satisfy the expectation.
        let command = "/bin/zsh -dfc 'end=Z; print job-$$-ready$end; exec /bin/sleep 10'\n"
        try #require(shell.send(Array(command.utf8)[...]))
        try await started.wait()
        let match = try #require(text.range(of: #"job-[0-9]+-readyZ"#, options: .regularExpression))
        let job = try #require(Int32(text[match].dropFirst(4).dropLast(7)))
        try #require(getsid(job) == shell.pid)
        let jobWatcher = DispatchSource.makeProcessSource(identifier: job, eventMask: .exit, queue: .main)
        jobWatcher.setEventHandler { jobExit.fulfill() }
        jobWatcher.activate()
        let shellWatcher = DispatchSource.makeProcessSource(identifier: shell.pid, eventMask: .exit, queue: .main)
        shellWatcher.setEventHandler { shellExit.fulfill() }
        shellWatcher.activate()
        defer { jobWatcher.cancel(); shellWatcher.cancel() }
        shell.close()
        shell.close()
        try await jobExit.wait()
        try await shellExit.wait()
        #expect(!shell.send([13]))
    }

    @Test func testIndependentInputResizeInterruptCrashAndFreshLaunch() async throws {
        let home = try folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let launch = ShellLaunch(directory: home, home: home)
        let one = try ShellProcess(launch: launch, columns: 73, rows: 20)
        let two = try ShellProcess(launch: launch, columns: 88, rows: 25)
        defer { one.close(); two.close() }
        var first = "", second = ""
        let started = ShellEvent("Foreground job started")
        let interrupted = ShellEvent("Interrupted shell still responds")
        let crashed = ShellEvent("One shell died")
        let completed = ShellEvent("Other shell exits normally")
        one.output = { bytes in
            let before = first
            first += String(decoding: bytes, as: UTF8.self)
            if first.contains("busy-\(one.pid)") && !before.contains("busy-\(one.pid)") { started.fulfill() }
            if first.contains("after-\(one.pid)") && !before.contains("after-\(one.pid)") { interrupted.fulfill() }
        }
        two.output = { second += String(decoding: $0, as: UTF8.self) }
        one.ended = { status in #expect(status == SIGKILL); crashed.fulfill() }
        two.ended = { status in #expect(status == 0); completed.fulfill() }
        #expect(one.send(Array("PS1=\"after-$$ \"; /bin/zsh -dfc 'print busy-$PPID; exec /bin/sleep 10'\n".utf8)[...]))
        #expect(two.send(Array("print private-$$-$COLUMNS-$LINES\n".utf8)[...]))
        try await started.wait()
        #expect(getsid(one.pid) == one.pid)
        #expect(getsid(two.pid) == two.pid)
        one.resize(columns: 81, rows: 26)
        #expect(one.send([3]))
        try await interrupted.wait()
        try #require(!one.closed)
        try #require(kill(one.pid, SIGKILL) == 0)
        try await crashed.wait()
        #expect(!one.send([3]))
        #expect(two.send(Array("print alive-$$-$COLUMNS-$LINES; exit 0\n".utf8)[...]))
        try await completed.wait()
        #expect(second.contains("private-\(two.pid)-88-25"), "\(second)")
        #expect(second.contains("alive-\(two.pid)-88-25"), "\(second)")
        #expect(!second.contains("busy-"))
        #expect(!first.contains("private-"))
        let fresh = try ShellProcess(launch: launch, columns: 80, rows: 24)
        defer { fresh.close() }
        let relaunched = ShellEvent("Fresh session has no history")
        var history = ""
        fresh.output = { history += String(decoding: $0, as: UTF8.self) }
        fresh.ended = { _ in relaunched.fulfill() }
        #expect(fresh.send(Array("history; exit\n".utf8)[...]))
        try await relaunched.wait()
        #expect(!history.contains("busy-"))
        #expect(!history.contains("private-"))
    }
}

@MainActor
private final class ShellEvent {
    private let stream = AsyncStream<Void>.makeStream()
    private let name: String

    init(_ name: String) { self.name = name }

    func fulfill() { stream.continuation.yield(()) }

    func wait() async throws {
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            stream.continuation.finish()
        }
        defer { timeout.cancel() }
        var iterator = stream.stream.makeAsyncIterator()
        let signaled = await iterator.next() != nil
        try #require(signaled, "Timed out waiting for \(name)")
    }
}

/// Pretend this test-only window has keyboard focus. Never order it on screen
/// or post events to the shared application or another program.
@MainActor private final class OffscreenTerminalWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

extension CompanionShellTests {
    @Test func terminalShortcutRetainsFocusBoundaryAndForegroundJob() async throws {
        _ = NSApplication.shared
        let home = try folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let tools = CompanionToolsState(homeDirectory: home)
        defer { tools.shells.shutdown() }
        tools.open(.browser)
        tools.open(.github)
        #expect(tools.shells.current == nil)
        tools.open(.terminal)
        let tab = try #require(tools.shells.current)
        let window = OffscreenTerminalWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 400),
                                             styleMask: [.borderless], backing: .buffered, defer: true)
        defer { window.contentView = nil }
        func focus() throws {
            window.contentView = tab.terminal
            try #require(window.makeFirstResponder(tab.terminal))
            try #require(!window.isVisible)
            try #require(tab.terminal.acceptsInput)
        }
        func control(_ letter: String) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0,
                windowNumber: 0, context: nil, characters: letter == "z" ? "\u{1a}" : "\u{03}",
                charactersIgnoringModifiers: letter, isARepeat: false, keyCode: letter == "z" ? 6 : 8
            ))
            tab.terminal.keyDown(with: event)
        }
        var text = ""
        let output = tab.process.output
        let ended = tab.process.ended
        let finished = ShellEvent("Shell exited")
        tab.process.ended = { status in ended?(status); finished.fulfill() }
        func observe(_ marker: String) -> ShellEvent {
            let event = ShellEvent(marker)
            text = ""
            tab.process.output = { bytes in
                output?(bytes)
                text += String(decoding: bytes, as: UTF8.self)
                if text.contains(marker) { event.fulfill() }
            }
            return event
        }

        try focus()
        let started = observe("-\(tab.process.pid)")
        tab.terminal.send(txt: "PS1=\"prompt-$$>\"; /bin/zsh -dfc 'print busy-$$-$PPID; exec /bin/sleep 15'\r")
        try await started.wait()
        let match = try #require(text.range(of: #"busy-[0-9]+-"#, options: .regularExpression))
        let job = try #require(Int32(text[match].dropFirst(5).dropLast()))
        try #require(getsid(job) == tab.process.pid)

        tools.visible = false
        TerminalSurface.dismantleNSView(tab.terminal, coordinator: ())
        window.contentView = nil
        #expect(!tab.terminal.acceptsInput)
        try control("c")
        await Task.yield()
        tools.open(.terminal)
        try #require(tools.shells.current === tab)
        #expect(tools.shells.sessions.count == 1)
        try focus()
        let suspended = observe("prompt-\(tab.process.pid)>")
        try control("z")
        try await suspended.wait()
        try #require(text.contains("suspended"))
        let warning = observe("suspended jobs")
        tab.terminal.send(txt: "exit\r")
        try await warning.wait()
        #expect(!tab.process.closed)
        let listed = observe("suspended")
        tab.terminal.send(txt: "jobs -l\r")
        try await listed.wait()
        #expect(text.contains("\(job)"))
        let resumed = observe("continued")
        tab.terminal.send(txt: "fg\r")
        try await resumed.wait()
        let interrupted = observe("prompt-\(tab.process.pid)>")
        try control("c")
        try await interrupted.wait()
        #expect(getsid(job) != tab.process.pid)
        tab.terminal.send(txt: "exit 0\r")
        try await finished.wait()
        #expect(tab.exitMessage == "Shell exited with status 0.")
        #expect(tools.shells.current === tab)
        tools.shells.close(tab) { _ in Issue.record("An ended tab does not need confirmation"); return false }
        #expect(tools.shells.sessions.isEmpty)
    }
}
