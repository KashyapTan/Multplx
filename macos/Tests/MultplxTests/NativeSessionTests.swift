import Foundation
import Testing
@testable import Multplx

/// These tests mount AppKit windows, start terminal subprocesses or attach a fixture controller.
/// Limit startup pressure on the main run loop without serializing the rest of SwiftPM.
@Suite(.serialized)
struct NativeSessionTests {
    @Test @MainActor func piRejectsStalePickersUnconfirmedUpdatesAndChangesOfOwner() async throws {
        let fixture = try ChatProviderFixture()
        let home = try ChatRuntime.canonicalSlashHome(fixture.home)
        let folder = URL(fileURLWithPath: "/tmp/mxpi-" + UUID().uuidString.prefix(6))
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let server = Process()
        server.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MX_TEST_CHAT_PYTHON"] ?? "/usr/bin/python3")
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/pi-native.py")
        server.arguments = [script.path, home.path, folder.appendingPathComponent("s").path]
        server.environment = fixture.environment
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        let lock = fixture.state.appendingPathComponent(".lock")
        try #require(await chatEventually { (try? String(contentsOf: lock, encoding: .utf8)) == String(server.processIdentifier) })

        let observer = fixture.root.appendingPathComponent("observe-pi")
        try """
        #!/bin/sh
        [ "$1" = primary-observation ] || exit 1
        echo '{"status":"live","provider":"pi","identity_verified":true,"reason":"Fixture owner"}'

        """.write(to: observer, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: observer.path)
        var environment = fixture.environment
        environment["MX_MACOS_EXECUTABLE"] = observer.path
        let connection = try await ProviderNativeSession.connect(provider: .pi, home: home, environment: environment)
        let pi = try #require(connection)
        let capabilities = try await pi.capabilities()
        #expect(capabilities.commands.map(\.name) == ["effort", "thinking", "model", "todo"])
        let (activity, telemetry) = try await pi.activity()
        #expect(telemetry.contextLimit == 32768 && telemetry.model == "a" && telemetry.effort == "low")
        #expect(activity?.session == capabilities.sessionID)
        #expect(activity?.leaf == "leaf")
        #expect(activity?.url.path == home.path + "/activity.jsonl")

        func picker(_ command: String) async throws -> NativeSettingRequest {
            guard case .setting(let setting) = try await pi.execute(SlashInvocation(command)) else {
                throw WorkspaceFailure("Missing picker for " + command)
            }
            return setting
        }
        let model = try await picker("/model")
        let stale = try await picker("/thinking")
        await #expect(throws: ChatFailure.self) { try await model.apply("not-listed") }
        try await model.apply("b")
        await #expect(throws: ChatFailure.self) { try await stale.apply("high") }
        let current = try await picker("/effort")
        let marker = fixture.state.appendingPathComponent("unconfirmed")
        try Data().write(to: marker)
        await #expect(throws: ChatFailure.self) { try await current.apply("high") }
        try files.removeItem(at: marker)
        try await current.apply("high")
        let refreshed = try await picker("/thinking")
        #expect(refreshed.sections.first?.options.filter(\.isSelected).map(\.id) == ["high"])
        // The provider can still be live while the app switches workspaces. An old
        // settings popover must not be able to apply its choice after that switch.
        let controller = ChatController(environment: environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: home)
        try #require(await chatEventually { controller.primaryProvider == .pi })
        try #require(await chatEventually { controller.agentPrimaryBinding == pi.agentBinding })
        let destination = try #require(controller.agentPrimaryBinding)
        try await exercisePrimarySheet(fixture, controller: controller, provider: .pi)
        let calls = fixture.state.appendingPathComponent("received")
        let confirmed = try JSONSerialization.jsonObject(with: Data(contentsOf: calls)) as? ChatObject
        #expect(confirmed?["text"] as? String == "Review the invoice")
        #expect(confirmed?["sessionID"] as? String == capabilities.sessionID)
        await #expect(throws: WorkspaceFailure.self) {
            try await controller.sendAgentPrimary("/model", attachments: [], to: destination, workspace: fixture.home.resolvingSymlinksInPath())
        }
        try Data().write(to: marker)
        do {
            try await controller.sendAgentPrimary("Do not retry", attachments: [], to: destination, workspace: fixture.home.resolvingSymlinksInPath())
            Issue.record("An unconfirmed send was silently accepted")
        } catch let failure as ChatFailure {
            #expect(failure.isDeliveryUnconfirmed)
        }
        #expect(try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").count == 2)
        try files.removeItem(at: marker)
        let available = try await controller.inlineCommandCapabilities(for: .pi)
        #expect(available?.sessionID == capabilities.sessionID)
        await controller.refreshMCP(home: home)
        #expect(controller.liveMCP.servers.first?.tools == ["search"])
        #expect(controller.liveMCP.servers.first?.status == "unknown")
        #expect(!controller.canReloadMCP)
        let commands = try #require(controller.primarySlashContext)
        guard case .setting(let connected) = try await commands.execute(SlashInvocation("/model")) else {
            throw WorkspaceFailure("Missing connected Pi model picker")
        }
        try await connected.apply("a")
        let updated = try await picker("/model")
        #expect(updated.sections.first?.options.filter(\.isSelected).map(\.id) == ["a"])
        guard case .setting(let pending) = try await commands.execute(SlashInvocation("/thinking")) else {
            throw WorkspaceFailure("Missing connected Pi thinking picker")
        }
        controller.configure(home: nil)
        await #expect(throws: WorkspaceFailure.self) {
            try await controller.sendAgentPrimary("Stale", attachments: [], to: destination, workspace: fixture.home.resolvingSymlinksInPath())
        }
        await #expect(throws: ChatFailure.self) { try await pending.apply("low") }
        #expect(controller.liveMCP.servers.isEmpty)
        let unchanged = try await picker("/thinking")
        #expect(unchanged.sections.first?.options.filter(\.isSelected).map(\.id) == ["high"])
        try files.removeItem(at: lock)
        await #expect(throws: ChatFailure.self) { _ = try await pi.capabilities() }
    }

    @Test(.enabled(if: ChatRuntime.findExecutable("tmux", environment: PortfolioRuntime.environment) != nil))
    @MainActor func verifiedPanePreservesDraftsBacksOutOfOwnedPickersAndRejectsChangedRoutes() async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark("live")
        let home = try ChatRuntime.canonicalSlashHome(fixture.home)
        let tmux = try #require(ChatRuntime.findExecutable("tmux", environment: PortfolioRuntime.environment))
        let directory = URL(fileURLWithPath: "/tmp/mxslash-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("s").path
        var environment = fixture.environment
        environment["HOME"] = home.path
        environment["PATH"] = tmux.deletingLastPathComponent().path + ":/usr/bin:/bin"
        environment["LC_ALL"] = "en_US.UTF-8"
        func run(_ args: [String]) async throws -> String {
            let data = try await ChatRuntime.command(tmux, ["-S", socket, "-f", "/dev/null"] + args, environment: environment)
            return String(decoding: data, as: UTF8.self)
        }
        func wait(_ text: String) async throws {
            for _ in 0..<60 {
                if try await run(["capture-pane", "-p"]).contains(text) { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw ChatFailure.unavailable("The private tmux pane did not display " + text)
        }
        // Run a local terminal transcript, with a real foreground PID, cursor and key stream.
        // Any extra input (including an Escape sent to a user's draft) fails the transcript.
        let script = #"""
        set -eu
        stty raw -echo
        read_keys() { [[ "$(dd bs=1 count="${#1}" 2>/dev/null)" == "$1" ]]; }
        prompt() { printf '\033[2J\033[H%s\r\n──────────\r\n› %s\r\n──────────\033[3;3H' "$1" "$2"; }
        prompt Initial 'Existing draft'
        read_keys x
        prompt Ready ''
        read_keys /model
        prompt '› /model  Open picker' /model
        read_keys $'\r'
        printf '\033[2J\033[HSelect Reasoning Level for Test\r\n› 1. Low\r\nenter default · s session · esc back'
        read_keys $'\033'
        printf '\033[2J\033[HSelect Model and Effort\r\n› 1. Test\r\nenter select · esc back'
        read_keys $'\033'
        prompt Returned ''
        read_keys /
        prompt Browser /
        read_keys z
        prompt Finished ''
        sleep 30
        """#
        do {
            let answer = try await run(["new-session", "-d", "-P", "-F", "#{pane_id} #{pane_pid}", "-c", home.path,
                                        "/bin/bash", "--noprofile", "--norc", "-c", script])
            let fields = answer.split(whereSeparator: \.isWhitespace)
            try #require(fields.count == 2)
            let record = fixture.state.appendingPathComponent("workspace-connection.json")
            let receipt: ChatObject = ["schema": "mx-workspace-connection.v1", "home": home.path,
                                       "state": home.appendingPathComponent("state").path, "harness": "codex",
                                       "backend": "tmux", "pane": String(fields[0]), "tmux_socket": socket,
                                       "owner": ["pid": try #require(UInt32(fields[1])), "started": "fixture"]]
            try JSONSerialization.data(withJSONObject: receipt).write(to: record)
            try await wait("Existing draft")
            let route = try await ChatRuntime.primarySlashConsole(provider: .codex, home: home, environment: environment)
            let activate = try #require(route.activate)
            let close = try #require(route.closeOwnedPicker)
            await #expect(throws: ChatFailure.self) { try await activate(SlashInvocation("/model")) }
            await close()
            _ = try await run(["send-keys", "x"])
            try await wait("Ready")
            await #expect(throws: ChatFailure.self) { try await activate(SlashInvocation("/effort high")) }
            try await activate(SlashInvocation("/effort"))
            try await wait("Select Reasoning Level")
            await close()
            try await wait("Returned")
            try await activate(SlashInvocation("/"))
            try await wait("Browser")
            await close()
            var changed = receipt
            changed["owner"] = ["pid": 123, "started": "replacement"]
            try JSONSerialization.data(withJSONObject: changed).write(to: record)
            await #expect(throws: ChatFailure.self) { try await activate(SlashInvocation("/model")) }
            _ = try await run(["send-keys", "z"])
            try await wait("Finished")
            _ = try await run(["kill-server"])
        } catch {
            _ = try? await run(["kill-server"])
            throw error
        }
    }

    @Test @MainActor func disposableInventoryFollowsTheHighlightedListAndInvalidatesReplacedExecutables() async throws {
        let fixture = try ChatProviderFixture()
        let probe = fixture.root.appendingPathComponent("menu-probe")
        // A private PTY prints two overlapping pages, then wraps to the first item.
        // Only a slash and down arrows may be sent to this display-only process.
        let script = #"""
        #!/bin/bash
        set -eu
        [[ "$HOME" == "$TMPDIR" && "$CODEX_HOME" == "$HOME/codex" && "$PWD" == "$HOME/work" ]]
        [[ -r "$CODEX_HOME/config.toml" ]]
        stty raw -echo
        printf 'OpenAI Codex\r\n~/work\r\n──────────\r\n› \r\n──────────\033[4;3H'
        IFS= read -r -n 1 key
        [[ "$key" == / ]]
        menu() {
          printf '\033[2J\033[H\033[7m› /%s  First\033[0m\r\n  /%s  Second\r\n\r\n› /' "$1" "$2"
          IFS= read -r -n 3 key
          [[ "$key" == $'\033[B' ]]
        }
        menu alpha beta
        menu beta gamma
        menu alpha beta
        """#
        func install(_ text: String) throws {
            try text.write(to: probe, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: probe.path)
        }
        try install(script)
        let first = await CodexTUIInventory.commands(executable: probe)
        #expect(first.map(\.name) == ["alpha", "beta", "gamma"])
        #expect(await CodexTUIInventory.commands(executable: probe) == first)
        try install(script.replacingOccurrences(of: "alpha", with: "replacement"))
        let updated = await CodexTUIInventory.commands(executable: probe)
        #expect(updated.map(\.name) == ["replacement", "beta", "gamma"])
        try FileManager.default.removeItem(at: probe)
        #expect(await CodexTUIInventory.commands(executable: probe).isEmpty)
    }
}
