import Testing
import SwiftTerm
import Foundation
@testable import Multplx

struct SlashCommandTests {
    @Test func recognizesTheBorderlessCodexComposerLayout() {
        let prompt = "› Ask Codex to do anything\n\n  gpt-6.2-sol medium · ~/fixture\n  ← for agents · ? for shortcuts"
        #expect(SlashTerminalScreen(prompt, y: 0).isEmptyPrompt(provider: .codex, x: 2))
        #expect(!SlashTerminalScreen(prompt, y: 0).isEmptyPrompt(provider: .codex, x: 12))
        #expect(!SlashTerminalScreen("› Ask Codex to do anything\n\n  Select Approvals", y: 0).isEmptyPrompt(provider: .codex, x: 2))
    }

    @Test func recognizesOnlyActiveCodexModelPickerSteps() {
        let choices = "› 1. GPT-6.2-Sol\n  2. GPT-6.2-Astra"
        let submit = "enter select · esc back"
        let thinking = "enter default · s session · esc back"
        #expect(SlashTerminalScreen("Select Model and Effort\n\(choices)\n\(submit)\n", y: 0).codexPicker == .model)
        #expect(SlashTerminalScreen("Select Reasoning Level for GPT-6.2-Sol\n\(choices)\n\(thinking)\n", y: 0).codexPicker == .effort)
        #expect(SlashTerminalScreen("Advanced Reasoning\n\(choices)\n\(thinking)\n", y: 0).codexPicker == .advanced)
        #expect(SlashTerminalScreen("Select Model and Effort\n\(choices)\n\(submit)\n› Untouched draft", y: 3).codexPicker == nil)
        #expect(SlashTerminalScreen("Select Approvals\n\(choices)\n\(submit)\n", y: 0).codexPicker == nil)
        #expect(SlashTerminalScreen("Select Model and Effort\n\(submit)\n", y: 0).codexPicker == nil)
    }

    @Test @MainActor func borderlessWorkerCodexLeavesARealDraftAtTheBeginningUntouched() async throws {
        let fixture = try ChatProviderFixture()
        var environment = fixture.environment
        environment["MX_TEST_COMPOSER_VIZ"] = "1"
        environment["MX_TEST_WORKER_HERDR_TERMINAL"] = "term_fixture"
        environment["MX_HERDR_BIN"] = "/usr/bin/true"
        let route = ManagedChatRoute(task: "coordinator", ownerHome: fixture.home.path,
                                     ownerState: fixture.state.path, attempt: "attempt-coordinator",
                                     generation: 1, revision: 3, backend: "herdr", endpoint: "fixture:w1:p1")
        let pane = try await ManagedSlashPane.connect(route: route, provider: .codex, home: fixture.home,
                                                      environment: environment)
        let session = try await pane.session()
        let activate = try #require(session.activateInTerminal)
        var hasDraft = true
        var typed = ""
        var sent: [String] = []
        let input = SlashTerminalInput(snapshot: {
            let footer = "\n\n  gpt-6.2-sol medium · ~/fixture\n  ← for agents · ? for shortcuts"
            let suggestion = typed.isEmpty ? "" : "› /model  choose what model and reasoning effort to use\n\n"
            let content = hasDraft ? "Original draft" : (typed.isEmpty ? "Ask Codex to do anything" : typed)
            let screen = SlashTerminalScreen(suggestion + "› " + content + footer, y: typed.isEmpty ? 0 : 2)
            return (screen, 2 + typed.count, hasDraft)
        }, send: {
            sent.append($0)
            typed += $0
        })
        await #expect(throws: ChatFailure.self) { try await activate(SlashInvocation("/model"), input) }
        #expect(sent.isEmpty)
        hasDraft = false
        try await activate(SlashInvocation("/model"), input)
        #expect(sent == ["/model", "\r"])
    }
    @Test func commandsKeepArgumentsAndRejectTerminalControlCharacters() throws {
        let command = try SlashInvocation("  /skill:check.alpha  project A ")
        #expect(command.name == "skill:check.alpha")
        #expect(command.arguments == "project A")
        #expect(command.text == "/skill:check.alpha  project A")
        #expect(try SlashInvocation("/").isBrowser)
        #expect(!SlashInvocation.isCommand("/tmp/reports/recent.md"))
        #expect(!SlashInvocation.isCommand("Look at /status"))
        #expect(SlashInvocation.isCommand("/unknown-custom-command"))
        #expect(SlashInvocation.isCommand("/model\nother text"))
        #expect(throws: ChatFailure.self) { try SlashInvocation("/model\nother text") }
        #expect(throws: ChatFailure.self) { try SlashInvocation("/model \u{1B}[A") }
    }

    @Test func completionUsesTheSelectedProvider() {
        func names(_ provider: ChatHarness, _ input: String) -> [String] {
            HarnessSlashCatalog.suggestions(for: provider, input: input).map(\.name)
        }
        #expect(names(.codex, "/eff") == ["effort"])
        #expect(names(.claude, "/eff") == ["effort"])
        #expect(names(.cursor, "/eff").isEmpty)
        #expect(names(.pi, "/th") == ["thinking"])
        #expect(!names(.pi, "/").contains("permissions"))
        #expect(names(.codex, "/model ").isEmpty)
        #expect(names(.pi, "/MODEL") == ["model"])
    }

    @Test func onlyProviderComposerAndSelectedExactCompletionAuthorizeSending() {
        let rule = "────────────────"
        let draft = SlashTerminalScreen("› /model  Choose model\n  /models\n\(rule)\n› /model\n\(rule)\nFooter", y: 3)
        #expect(draft.hasDraft("/model", provider: .codex))
        #expect(draft.selects("model", provider: .codex))
        #expect(!draft.selects("models", provider: .codex))
        #expect(!draft.isEmptyPrompt(provider: .codex, x: 8))
        #expect(!SlashTerminalScreen("$ \n\n", y: 0).isEmptyPrompt(provider: .codex, x: 2))
        #expect(SlashTerminalScreen("\(rule)\n❯ Try a task\n\(rule)", y: 1).isEmptyPrompt(provider: .claude, x: 2))
        #expect(SlashTerminalScreen("\(rule)\n\n\(rule)", y: 1).isEmptyPrompt(provider: .pi, x: 0))
        let pi = SlashTerminalScreen("\(rule)\n/thinking\n\(rule)\n→ thinking  Set thinking level", y: 1)
        #expect(pi.hasDraft("/thinking", provider: .pi))
        #expect(pi.selects("thinking", provider: .pi))
    }

    @Test func foregroundCheckRequiresExactPaneAncestryAndProviderProcessGroup() {
        let processes = "102 101 102 102\n101 100 101 102\n100 1 100 102\n103 100 103 102"
        #expect(PrimarySlashPane.hasPaneOwner(102, of: 100, processes: processes))
        #expect(!PrimarySlashPane.hasPaneOwner(102, of: 103, processes: processes))
        #expect(!PrimarySlashPane.hasPaneOwner(103, of: 100, processes: processes))
        #expect(PrimarySlashPane.hasPaneOwner(103, of: 100, processes: processes, requireForeground: false))
        #expect(!PrimarySlashPane.hasPaneOwner(103, of: 102, processes: processes, requireForeground: false))
    }

    @Test @MainActor func workerSlashKeysRequireTheVerifiedTerminalAndLeaveAnExistingDraftAlone() async throws {
        let fixture = try ChatProviderFixture()
        var environment = fixture.environment
        environment["MX_TEST_COMPOSER_VIZ"] = "1"
        environment["MX_TEST_WORKER_HERDR_TERMINAL"] = "term_fixture"
        environment["MX_HERDR_BIN"] = "/usr/bin/true"
        let owner = fixture.home.appendingPathComponent("Coordinator Home")
        let route = ManagedChatRoute(task: "nested", ownerHome: owner.path,
                                     ownerState: owner.appendingPathComponent("state").path,
                                     attempt: "attempt-nested", generation: 1, revision: 3,
                                     backend: "herdr", endpoint: "fixture:w1:p1")
        let pane = try await ManagedSlashPane.connect(route: route, provider: .claude, home: fixture.home,
                                                       environment: environment)
        let session = try await pane.session()
        #expect(session.command?.arguments.last == "term_fixture")
        let activate = try #require(session.activateInTerminal)
        let rule = "────────────────"
        var draft = ""
        var existing = true
        var sent: [String] = []
        let input = SlashTerminalInput(snapshot: {
            let selected = draft.isEmpty ? "" : "❯ \(draft)  Select\n"
            let screen = SlashTerminalScreen("\(selected)\(rule)\n❯ \(draft)\n\(rule)",
                                             y: draft.isEmpty ? 1 : 2)
            return (screen, 2 + draft.count, existing)
        }, send: {
            sent.append($0)
            draft += $0
        })
        await #expect(throws: ChatFailure.self) { try await activate(SlashInvocation("/model"), input) }
        #expect(sent.isEmpty)
        existing = false
        try fixture.mark("worker-terminal-stale")
        await #expect(throws: ChatFailure.self) { try await activate(SlashInvocation("/model"), input) }
        #expect(sent.isEmpty)
        try fixture.unmark("worker-terminal-stale")
        try await activate(SlashInvocation("/model"), input)
        #expect(sent == ["/model", "\r"])
        #expect(fixture.calls("workspace-send").isEmpty)
    }

    @Test @MainActor func tmuxWorkerCommandsReadAndWriteTheVerifiedPaneWithoutAnAttachedClient() async throws {
        let fixture = try ChatProviderFixture()
        let console = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/console-provider.py")
        let executable = fixture.root.appendingPathComponent("slash-tmux")
        try FileManager.default.copyItem(at: console, to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var environment = fixture.environment
        environment["MX_TEST_COMPOSER_VIZ"] = "1"
        environment["MX_TMUX_BIN"] = executable.path
        let owner = fixture.home.appendingPathComponent("Coordinator Home")
        let route = ManagedChatRoute(task: "nested", ownerHome: owner.path,
                                     ownerState: owner.appendingPathComponent("state").path,
                                     attempt: "attempt-nested", generation: 1, revision: 3,
                                     backend: "tmux", endpoint: "session:mx-nested")
        let pane = try await ManagedSlashPane.connect(route: route, provider: .claude, home: fixture.home,
                                                       environment: environment)
        let session = try await pane.session()
        let activate = try #require(session.activate)
        try await activate(SlashInvocation("/model"))
        let command = try #require(fixture.calls("worker-slash").last)
        #expect(command["command"] as? String == "/model")
        #expect(command["pane"] as? String == "%101")
        #expect(fixture.calls("workspace-send").isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_TEST_WORKER_HERDR_TERMINAL"] != nil))
    @MainActor func workerSlashUsesTheRealHerdrEmbeddedTerminalAndCodexPicker() async throws {
        let live = ProcessInfo.processInfo.environment
        let sessionName = try #require(live["MX_TEST_WORKER_HERDR_SESSION"])
        let paneID = try #require(live["MX_TEST_WORKER_HERDR_PANE"])
        let fixture = try ChatProviderFixture()
        var environment = fixture.environment
        for key in ["HOME", "TMPDIR", "XDG_CONFIG_HOME", "XDG_RUNTIME_DIR", "HERDR_CONFIG_PATH",
                    "MX_TEST_WORKER_HERDR_TERMINAL", "MX_HERDR_BIN"] {
            environment[key] = live[key]
        }
        environment["MX_TEST_COMPOSER_VIZ"] = "1"
        environment["TERM"] = "xterm-256color"
        let route = ManagedChatRoute(task: "coordinator", ownerHome: fixture.home.path,
                                     ownerState: fixture.state.path, attempt: "attempt-coordinator",
                                     generation: 1, revision: 3, backend: "herdr",
                                     endpoint: "\(sessionName):\(paneID)")
        let pane = try await ManagedSlashPane.connect(route: route, provider: .codex, home: fixture.home,
                                                       environment: environment)
        let session = try await pane.session()
        let command = try #require(session.command)
        let terminal = LocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 960, height: 600))
        defer { terminal.terminate() }
        terminal.startProcess(executable: command.executable.path, args: command.arguments,
                              environment: command.environment.map { "\($0.key)=\($0.value)" })
        let input = SlashTerminalInput(terminal: terminal)
        let ready = try await chatEventually {
            guard let start = input.snapshot() else { return false }
            return start.screen.isEmptyPrompt(provider: .codex, x: start.x) && !start.hasDraft
        }
        if !ready {
            let state = terminal.terminalStateSnapshot()
            print("Worker console ready=\(ready) running=\(terminal.process.running) cursor=\(state.cursor) input=\(String(describing: input.snapshot()))")
            print(state.visibleRows.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        try #require(ready)
        let activate = try #require(session.activateInTerminal)
        do {
            try await activate(SlashInvocation("/model"), input)
        } catch {
            if let snapshot = input.snapshot() {
                print(snapshot.screen.rows.filter { !$0.isEmpty }.joined(separator: "\n"))
            }
            throw error
        }
        try #require(await chatEventually {
            input.snapshot()?.screen.rows.contains("Select Model and Effort") == true
        })
        input.send("\r")
        try #require(await chatEventually {
            input.snapshot()?.screen.rows.contains { $0.hasPrefix("Select Reasoning Level") } == true
        })
        input.send("\u{1B}")
        input.send("\u{1B}")
        input.send("\u{02}q")
    }

    @Test @MainActor func nativeModelAndEffortChangeTheVerifiedThreadWithoutSendingATurn() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready && controller.primaryProvider == .codex })
        let alias = fixture.root.appendingPathComponent("Workspace Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.home)
        let context = try #require(controller.slashContext(for: .orchestrator, workspaceHome: alias.path))
        #expect(controller.slashContext(for: .orchestrator, workspaceHome: fixture.root.path) == nil)
        let result = try await context.execute(SlashInvocation("/model"))
        guard case .model(let request) = result else { Issue.record("Expected native model selection"); return }
        #expect(request.models.map(\.id) == ["fixture-primary", "fixture-alternate"])
        #expect(request.currentModel == "fixture-primary")
        #expect(request.currentEffort == "medium")
        #expect(fixture.calls("model/list").count == 2)
        let model = try #require(request.models.last)
        try await request.apply(model, "xhigh")
        let modelCall = fixture.request(fixture.calls("thread/settings/update").last)?["params"] as? ChatObject
        #expect(modelCall?["threadId"] as? String == ChatProviderFixture.thread)
        #expect(modelCall?["model"] as? String == "fixture-alternate")
        #expect(modelCall?["effort"] as? String == "xhigh")

        let effortResult = try await context.execute(SlashInvocation("/effort"))
        guard case .model(let effortRequest) = effortResult else { Issue.record("Expected native effort selection"); return }
        #expect(effortRequest.effortOnly)
        #expect(effortRequest.currentEffort == "xhigh")
        #expect(effortRequest.models.map(\.id) == ["fixture-alternate"])
        try await effortRequest.apply(model, "low")
        let effortCall = fixture.request(fixture.calls("thread/settings/update").last)?["params"] as? ChatObject
        #expect(effortCall?["model"] == nil)
        #expect(effortCall?["effort"] as? String == "low")
        await #expect(throws: ChatFailure.self) { try await controller.send("/custom", attachments: []) }

        try fixture.writeOwnerLock(valid: false)
        await #expect(throws: ChatFailure.self) { try await effortRequest.apply(model, "xhigh") }
        #expect(fixture.calls("thread/settings/update").count == 3)
        #expect(fixture.calls("turn/start").isEmpty)
        #expect(fixture.calls("thread/queue/add").isEmpty)
    }

    @Test @MainActor func olderAppServerUsesTheExactProviderConsoleForModelCommands() async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark("thread-settings-unavailable")
        try await fixture.bind(webSocket: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status == .ready && controller.primaryProvider == .codex })
        let context = try #require(controller.primarySlashContext)
        for name in ["/model", "/effort"] {
            let result = try await context.execute(SlashInvocation(name))
            guard case .console(let request) = result else { Issue.record("Expected provider console selection"); return }
            #expect(request.invocation.text == name)
        }
        #expect(fixture.calls("thread/settings/update").count == 1)
        #expect(fixture.calls("turn/start").isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_MAC_TEST_LIVE_CODEX_ROOT"] != nil))
    @MainActor func detachedCodexUsesTheRealPickerWithoutTouchingAProviderDraft() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MX_MAC_TEST_LIVE_CODEX_ROOT"])
        let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        try #require(root.lastPathComponent.hasPrefix("mx-managed-slash."))
        try #require(FileManager.default.fileExists(atPath: root.appendingPathComponent(".slash-fixture").path))
        let home = root.appendingPathComponent("data/multplx/home")
        let environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                           "HOME": root.appendingPathComponent("user").path,
                           "MX_MACOS_EXECUTABLE": root.appendingPathComponent("bin/mx").path]
        let route = try await ChatRuntime.primarySlashConsole(provider: .codex, home: home, environment: environment)
        let command = try #require(route.command)
        let activate = try #require(route.activate)
        let closePicker = try #require(route.closeOwnedPicker)
        let pane = try #require(command.arguments.last)
        let socket = Array(command.arguments.prefix(2))
        func tmux(_ arguments: [String]) async throws -> String {
            let bytes = try await ChatRuntime.command(command.executable, socket + arguments, environment: environment)
            return String(decoding: bytes, as: UTF8.self)
        }
        func press(_ key: String) async throws {
            _ = try await tmux(["send-keys", "-t", pane, key])
            try await Task.sleep(for: .milliseconds(180))
        }
        func snapshot() async throws -> String { try await tmux(["capture-pane", "-p", "-t", pane]) }

        _ = try await tmux(["copy-mode", "-t", pane])
        _ = try await ChatRuntime.existingPrimaryConsole(provider: .codex, home: home, environment: environment)
        await #expect(throws: ChatFailure.self) { try await activate(SlashInvocation("/model")) }
        _ = try await tmux(["send-keys", "-t", pane, "-X", "cancel"])

        _ = try await tmux(["send-keys", "-t", pane, "-l", "--", "Untouched fixture draft"])
        try await press("C-a")
        await #expect(throws: ChatFailure.self) { try await activate(SlashInvocation("/model")) }
        await closePicker()
        let draft = try await snapshot()
        #expect(draft.contains("› Untouched fixture draft"))
        #expect(!draft.contains("Select Model and Effort"))
        try await press("C-k")

        for name in ["/model", "/effort"] {
            try await activate(SlashInvocation(name))
            try await Task.sleep(for: .milliseconds(250))
            #expect(try await snapshot().contains("Select Model and Effort"))
            if name == "/model" {
                try await press("Enter")
                #expect(try await snapshot().contains("Select Reasoning Level"))
            }
            await closePicker()
            try await Task.sleep(for: .milliseconds(180))
            let closed = try await snapshot()
            #expect(!closed.contains("Select Model and Effort"))
            #expect(!closed.contains("Select Reasoning Level"))
        }
        try await activate(SlashInvocation("/"))
        try await Task.sleep(for: .milliseconds(200))
        let live = try await snapshot()
        #expect(live.contains("/model"))
        #expect(live.contains("choose what model and reasoning effort to use"))
        try await press("C-u")
    }
}
