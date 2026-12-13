import Foundation
import Testing
@testable import Multplx

struct ProviderNativeControlsTests {
    @Test func claudeCommandsComeFromTheLiveComposerRegion() throws {
        let rule = "────────────────"
        let live = SlashTerminalScreen("""
            ❯ /in-transcript  This is older output

            ❯ /add-dir        Add a working directory
              /fixture        Run a registered skill
            \(rule)
            ❯ /
            \(rule)
            auto mode on (shift+tab to cycle)
            """, y: 5)
        #expect(live.claudeBrowserCommands?.map(\.name) == ["add-dir", "fixture"])
        #expect(live.claudeBrowserCommands?.last?.detail == "Run a registered skill")
        #expect(SlashTerminalScreen(live.rows.joined(separator: "\n"), y: 4).claudeBrowserCommands == nil)
    }

    @Test func claudeHintExpiryOnlyAdmitsRecognizedIdleTransitions() {
        let undo = "ctrl+y to paste deleted text"
        let focus = "tmux focus-events off · add 'set -g focus-events on' to ~/.tmux.conf and reattach for focus tracking"
        let effort = "◐ medium · /effort"
        func frame(_ hint: String, draft: String = "", y: Int = 3, heading: String = "Claude") -> SlashTerminalScreen {
            SlashTerminalScreen("\(heading)\n\(hint)\n────────────\n❯ \(draft)\n────────────\nauto mode", y: y)
        }
        let initial = frame(undo)
        #expect(initial.onlyClaudeHintChanged(to: frame(focus), x: 2))
        #expect(initial.onlyClaudeHintChanged(to: frame(effort), x: 2))
        #expect(initial.onlyClaudeHintChanged(to: frame(""), x: 2))
        #expect(frame(focus).onlyClaudeHintChanged(to: frame(""), x: 2))
        #expect(frame(effort).onlyClaudeHintChanged(to: frame(""), x: 2))
        #expect(!initial.onlyClaudeHintChanged(to: frame("Run this command?"), x: 2))
        #expect(!initial.onlyClaudeHintChanged(to: frame(focus + " changed"), x: 2))
        #expect(!initial.onlyClaudeHintChanged(to: frame(effort, draft: "Preserve this draft"), x: 2))
        #expect(!initial.onlyClaudeHintChanged(to: frame(effort, y: 2), x: 2))
        #expect(!initial.onlyClaudeHintChanged(to: frame(effort), x: 3))
        #expect(!initial.onlyClaudeHintChanged(to: frame(effort, heading: "Another session"), x: 2))
        #expect(!frame(effort).onlyClaudeHintChanged(to: frame("○ low · /effort"), x: 2))
        #expect(!frame("User text").onlyClaudeHintChanged(to: frame(""), x: 2))
        #expect(!initial.onlyClaudeHintChanged(to: SlashTerminalScreen("❯", y: 0), x: 2))
    }

    @Test func claudePickerRequiresSessionOnlyFooterAndCursorOnTheSelectedRow() throws {
        let menu = """
            ▔▔▔▔▔▔▔▔▔▔▔
            Select model
            Your pick is the default for new sessions. For other models, use --model.

              1. Default (recommended) ✔  Use the default model
            ❯ 2. Sonnet                   Sonnet · tasks

            ● High effort ←/→ to adjust

            s to use this session only · Enter to save · Esc to cancel
            """
        let picker = try #require(SlashTerminalScreen(menu, y: 5).claudeModelMenu)
        #expect(picker.current == "Default (recommended)")
        #expect(picker.selected == "Sonnet")
        #expect(picker.effort == "High")
        #expect(SlashTerminalScreen(menu, y: 4).claudeModelMenu == nil)
        #expect(SlashTerminalScreen(menu + "\n❯ drafted message", y: 10).claudeModelMenu == nil)
        #expect(SlashTerminalScreen(menu.replacingOccurrences(of: "s to use this session only · ", with: ""), y: 5)
            .claudeModelMenu == nil)
    }

    @Test @MainActor func piReceiptMatchesOnlyTheCurrentHomeAndOwner() throws {
        let home = URL(fileURLWithPath: "/private/tmp/multplx-fixture")
        let receipt = ProviderNativeSession.Receipt(schema: "mx-pi-native-control.v1", pid: 42, home: home.path,
                                                    sessionID: UUID().uuidString, token: UUID(), socketPath: "/tmp/mxpi-a1b2c3/s")
        #expect(receipt.matches(home: home, pid: 42))
        #expect(!receipt.matches(home: home, pid: 43))
        #expect(!receipt.matches(home: home.deletingLastPathComponent(), pid: 42))
        #expect(!receipt.hasPrivateSocket)
    }

    @Test func cursorCompletionUsesTheVisibleMenuBeneathItsComposer() throws {
        let idle = """
            Earlier output
            → Plan, search, build anything


            GPT-5
            /private/tmp/cursor-fixture
            """
        #expect(SlashTerminalScreen(idle, y: 5).cursorIdlePrompt(cwd: "/private/tmp/cursor-fixture") == 1)
        #expect(SlashTerminalScreen(idle + "\nType to confirm", y: 6).cursorIdlePrompt(cwd: "/private/tmp/cursor-fixture") == nil)
        let open = """
            /transcript  Earlier output
            → /


            → /model [filter]        Select model (Tab to edit)
              /goal [objective]      Start a durable goal that continues while idle
              /ask                   Toggle ask mode
              ↓ more below
            """
        let menu = try #require(SlashTerminalScreen(open, y: 7).cursorCompletions(draft: "/"))
        #expect(menu.selected == "model")
        #expect(menu.commands.map(\.name) == ["model", "goal", "ask"])
        #expect(SlashTerminalScreen(open, y: 7).cursorCompletions(draft: "/model") == nil)
        #expect(SlashTerminalScreen(open + "\nWorkspace Trust Required", y: 8).cursorCompletions(draft: "/") == nil)
    }

    @Test func cursorModelMenuRequiresStyledCurrentAndHighlightedRows() throws {
        let screen = """
            → Plan, search, build anything


            Available models

            Filter:

                GPT-5
             →  GPT-5.1

            Type to filter • Enter to select • Tab to edit
            """
        let styled = screen.replacingOccurrences(of: "    GPT-5\n", with: "    \u{001b}[32mGPT-5\u{001b}[39m\n")
            .replacingOccurrences(of: " →  GPT-5.1", with: " \u{001b}[36m→ \u{001b}[39m \u{001b}[36mGPT-5.1\u{001b}[39m")
        let menu = try #require(SlashTerminalScreen(screen, y: 10).cursorModelMenu(styled: styled))
        #expect(menu.current?.title == "GPT-5")
        #expect(menu.selected?.title == "GPT-5.1")
        #expect(SlashTerminalScreen(screen, y: 10).cursorModelMenu(styled: screen) == nil)
        #expect(SlashTerminalScreen(screen + "\nRun this command?", y: 11).cursorModelMenu(styled: styled) == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_MAC_TEST_LIVE_CLAUDE"] == "1"))
    @MainActor func claudeControlsKeepTheLiveDraftAndApplyOnlyInTheCurrentSession() async throws {
        let fixture = try ChatProviderFixture()
        let installed = PortfolioRuntime.environment
        let claude = try #require(ChatRuntime.findExecutable("claude", environment: installed))
        let tmux = try #require(ChatRuntime.findExecutable("tmux", environment: installed))
        let socketDirectory = URL(fileURLWithPath: "/tmp/mxc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: socketDirectory) }
        let socket = socketDirectory.appendingPathComponent("s").path
        let providerHome = fixture.root.appendingPathComponent("ProviderHome")
        try FileManager.default.createDirectory(at: providerHome, withIntermediateDirectories: false)
        var environment = fixture.environment
        environment["PATH"] = tmux.deletingLastPathComponent().path + ":" + (environment["PATH"] ?? "")
        environment["HOME"] = providerHome.path
        environment["CLAUDE_CONFIG_DIR"] = providerHome.path
        environment["ANTHROPIC_API_KEY"] = "mx-local-fixture"
        environment["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:9"
        environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        environment["TERM"] = "xterm-256color"
        try fixture.mark("live")
        try fixture.mark("console-provider")
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let runtime = repo.appendingPathComponent("target/release/mx")
        try #require(FileManager.default.isExecutableFile(atPath: runtime.path))
        let wrapper = fixture.root.appendingPathComponent("live-mx")
        let fixtureMX = try #require(environment["MX_MACOS_EXECUTABLE"])
        try """
        #!/bin/sh
        if [ "$1" = primitive ]; then exec \(ChatRuntime.quote(runtime.path)) "$@"; fi
        exec \(ChatRuntime.quote(fixtureMX)) "$@"

        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        environment["MX_MACOS_EXECUTABLE"] = wrapper.path

        func run(_ arguments: [String]) async throws -> String {
            String(decoding: try await ChatRuntime.command(tmux, ["-S", socket] + arguments, environment: environment), as: UTF8.self)
        }
        func wait(_ label: String) async throws {
            var screen = ""
            for _ in 0..<40 {
                screen = try await run(["capture-pane", "-p"])
                if screen.contains(label) { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            Issue.record("Expected Claude fixture terminal to show \(label). Last screen: \(screen)")
            throw ChatFailure.unavailable("The Claude fixture did not reach the expected prompt.")
        }
        func keys(_ values: String...) async throws {
            _ = try await run(["send-keys"] + values)
            try await Task.sleep(for: .milliseconds(160))
        }
        var phase = "launch"
        do {
            _ = try await run(["new-session", "-d", "-x", "114", "-y", "35", "-c", fixture.home.path,
                               "/bin/sh", "-c", "exec \(ChatRuntime.quote(claude.path))"])
            try await wait("Choose the text style")
            try await keys("Enter")
            try await wait("Detected a custom API key")
            try await keys("Up")
            try await keys("Enter")
            try await wait("Security notes")
            try await keys("Enter")
            try await wait("Yes, I trust this folder")
            try await keys("Down")
            try await keys("Enter")
            try await wait("shift+tab to cycle")
            let row = try await run(["display-message", "-p", "#{pane_id} #{pane_pid}"])
            let fields = row.split(whereSeparator: \.isWhitespace)
            try #require(fields.count == 2)
            let pid = try #require(UInt32(fields[1]))
            let canonicalHome = try ChatRuntime.canonicalSlashHome(fixture.home)
            let state: ChatObject = ["schema": "mx-workspace-connection.v1", "home": canonicalHome.path,
                                     "state": canonicalHome.appendingPathComponent("state").path, "harness": "claude", "backend": "tmux",
                                     "pane": String(fields[0]), "tmux_socket": socket,
                                     "owner": ["pid": pid, "started": "fixture-process-lifetime"]]
            try JSONSerialization.data(withJSONObject: state).write(to: fixture.state.appendingPathComponent("workspace-connection.json"))
            let paired = try await PrimarySlashPane.connect(provider: .claude, home: fixture.home, environment: environment)
            _ = try await paired.verify()
            try await keys("-l", "--", "Preserve this fixture draft")
            try await wait("Preserve this fixture draft")
            await #expect(throws: ChatFailure.self) {
                _ = try await ChatRuntime.claudeTerminalCommands(home: fixture.home, environment: environment)
            }
            try await wait("Preserve this fixture draft")
            try await keys("C-u")
            try await Task.sleep(for: .milliseconds(180))
            phase = "command discovery"
            let commands = try await ChatRuntime.claudeTerminalCommands(home: fixture.home, environment: environment)
            #expect(commands?.commands.contains(where: { $0.name == "add-dir" }) == true)
            phase = "model discovery"
            let result = try await ChatRuntime.claudeTerminalSetting(SlashInvocation("/model"), home: fixture.home, environment: environment)
            guard case .setting(let request) = result else { throw ChatFailure.unavailable("Missing Claude model choices.") }
            let option = try #require(request.sections.first?.options.first { !$0.isSelected && $0.title == "Sonnet" })
            phase = "model application"
            try await request.apply(option.id)
            try await wait("for this session only")
            phase = "effort discovery"
            let effort = try await ChatRuntime.claudeTerminalSetting(SlashInvocation("/effort"), home: fixture.home, environment: environment)
            guard case .setting(let request) = effort else { throw ChatFailure.unavailable("Missing Claude reasoning choices.") }
            let next = try #require(request.sections.first?.options.first { !$0.isSelected })
            phase = "effort application"
            try await request.apply(next.id)
            _ = try await run(["kill-server"])
        } catch {
            let screen = try? await run(["capture-pane", "-p"])
            Issue.record("Claude fixture failed in \(phase). Last screen: \(screen ?? "unavailable")")
            _ = try? await run(["kill-server"])
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_MAC_TEST_LIVE_CURSOR"] == "1"))
    @MainActor func cursorReadsItsLiveCommandsAndOpensItsProviderModelPicker() async throws {
        let fixture = try ChatProviderFixture()
        let installed = PortfolioRuntime.environment
        let cursor = try #require(ChatRuntime.findExecutable("cursor-agent", environment: installed))
        let tmux = try #require(ChatRuntime.findExecutable("tmux", environment: installed))
        let providerHome = fixture.root.appendingPathComponent("CursorHome")
        try FileManager.default.createDirectory(at: providerHome, withIntermediateDirectories: false)
        let server = Process()
        server.executableURL = URL(fileURLWithPath: installed["MX_TEST_CHAT_PYTHON"] ?? "/usr/bin/python3")
        let fixtureScript = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/cursor-loopback.py")
        let portFile = providerHome.appendingPathComponent("port")
        server.arguments = [fixtureScript.path, portFile.path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        try #require(await chatEventually { FileManager.default.fileExists(atPath: portFile.path) })
        let port = try #require(UInt16(String(contentsOf: portFile, encoding: .utf8)))

        let socketDirectory = URL(fileURLWithPath: "/tmp/mxcu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: socketDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: socketDirectory) }
        let socket = socketDirectory.appendingPathComponent("s").path
        let wrapper = fixture.root.appendingPathComponent("verify-cursor")
        try """
        #!/bin/sh
        [ "$1" = primary-observation ] || exit 1
        printf '%s\\n' '{"status":"live","reason":"Fixture owner","provider":"cursor","identity_verified":true}'

        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let environment = ["PATH": tmux.deletingLastPathComponent().path + ":/usr/bin:/bin", "TERM": "xterm-256color",
                           "HOME": providerHome.path, "CURSOR_CONFIG_DIR": providerHome.path,
                           "CURSOR_DATA_DIR": providerHome.path, "AGENT_CLI_CREDENTIAL_STORE": "file",
                           "NO_OPEN_BROWSER": "1", "CURSOR_API_ENDPOINT": "http://127.0.0.1:\(port)",
                           "CURSOR_WEBSITE_URL": "http://127.0.0.1:\(port)", "CURSOR_API_KEY": "fixture-key",
                           "npm_config_offline": "true", "MX_MACOS_EXECUTABLE": wrapper.path]

        func run(_ arguments: [String]) async throws -> String {
            String(decoding: try await ChatRuntime.command(tmux, ["-S", socket] + arguments, environment: environment), as: UTF8.self)
        }
        func wait(_ label: String) async throws {
            for _ in 0..<70 {
                if try await run(["capture-pane", "-p"]).contains(label) { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw ChatFailure.unavailable("The Cursor fixture did not reach \(label).")
        }
        var phase = "launch"
        do {
            _ = try await run(["new-session", "-d", "-x", "112", "-y", "32", "-c", fixture.home.path,
                               "/bin/sh", "-c", "exec \(ChatRuntime.quote(cursor.path)) --model gpt-5"])
            try await wait("Workspace Trust Required")
            _ = try await run(["send-keys", "Enter"])
            try await wait("Plan, search, build anything")
            let row = try await run(["display-message", "-p", "#{pane_id} #{pane_pid}"])
            let fields = row.split(whereSeparator: \.isWhitespace)
            try #require(fields.count == 2)
            let home = try ChatRuntime.canonicalSlashHome(fixture.home)
            let receipt: ChatObject = ["schema": "mx-workspace-connection.v1", "home": home.path,
                                       "state": home.appendingPathComponent("state").path, "harness": "cursor",
                                       "backend": "tmux", "pane": String(fields[0]), "tmux_socket": socket,
                                       "owner": ["pid": try #require(UInt32(fields[1])), "started": "fixture-process-lifetime"]]
            try JSONSerialization.data(withJSONObject: receipt).write(to: fixture.state.appendingPathComponent("workspace-connection.json"))

            _ = try await run(["send-keys", "-l", "--", "Plan, search, build anything"])
            try await Task.sleep(for: .milliseconds(160))
            await #expect(throws: ChatFailure.self) {
                _ = try await ChatRuntime.cursorTerminalCommands(home: home, environment: environment)
            }
            _ = try await run(["send-keys", "C-u"])
            try await Task.sleep(for: .milliseconds(160))
            phase = "command discovery"
            let capabilities = try await ChatRuntime.cursorTerminalCommands(home: home, environment: environment)
            #expect(capabilities?.commands.contains { $0.name == "model" } == true)
            phase = "read-only permission status"
            let permissions = try await ChatRuntime.cursorTerminalSetting(SlashInvocation("/permissions"), home: home, environment: environment)
            guard case .setting(let readOnly) = permissions else { throw ChatFailure.unavailable("Cursor did not expose permission status.") }
            let permissionOptions = try #require(readOnly.sections.first?.options)
            #expect(permissionOptions.map(\.id) == ["sandbox", "auto-review", "run-everything"])
            #expect(permissionOptions.allSatisfy { !$0.isEnabled })
            #expect(permissionOptions.first?.detail.contains("Sandbox") == true)
            await #expect(throws: ChatFailure.self) { try await readOnly.apply("sandbox") }
            phase = "native model discovery"
            let native = try await ChatRuntime.cursorTerminalSetting(SlashInvocation("/model"), home: home, environment: environment)
            guard case .setting(let model) = native else { throw ChatFailure.unavailable("Cursor did not expose model options.") }
            let options = try #require(model.sections.first?.options)
            #expect(options.map(\.title) == ["GPT-5", "GPT-5.1"])
            #expect(options.first?.isSelected == true)
            let choice = try #require(options.last)
            #expect(choice.confirmation?.contains("default") == true)
            phase = "native model application"
            try await model.apply(choice.id)
            let updated = try await ChatRuntime.cursorTerminalSetting(SlashInvocation("/model"), home: home, environment: environment)
            guard case .setting(let confirmed) = updated else { throw ChatFailure.unavailable("Cursor did not report its selected model.") }
            #expect(confirmed.sections.first?.options.last?.isSelected == true)
            await #expect(throws: ChatFailure.self) { try await model.apply(choice.id) }
            let console = try await ChatRuntime.primarySlashConsole(provider: .cursor, home: home, environment: environment)
            let activate = try #require(console.activate)
            phase = "model picker activation"
            try await activate(SlashInvocation("/model"))
            try await wait("Available models")
            _ = try await run(["kill-server"])
        } catch {
            let screen = try? await run(["capture-pane", "-p"])
            let position = try? await run(["display-message", "-p", "#{cursor_x} #{cursor_y}"])
            let styled = try? await run(["capture-pane", "-p", "-e"]).components(separatedBy: "\n")
                .filter { $0.contains("Plan, search") }
            Issue.record("Cursor fixture failed in \(phase). Cursor: \(position ?? "unavailable"). Style: \(String(describing: styled)). Last screen: \(screen ?? "unavailable")")
            _ = try? await run(["kill-server"])
            throw error
        }
    }
}
