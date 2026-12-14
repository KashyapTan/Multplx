import Foundation
import Testing
@testable import Multplx

extension ChatProviderTests {
    @Test @MainActor func connectedManagedCodexResumesTheSelectedThreadAndStartsFresh() async throws {
        let fixture = try ChatProviderFixture()
        try fixture.mark("conversation-transition")
        try await fixture.bind(webSocket: false, managed: true)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.messages.count == 2 && controller.status.canSend })
        let original = try #require(controller.managedConversation)
        #expect(controller.conversationChangeUnavailable == nil)
        #expect(controller.isCurrentConversation(threadID: ChatProviderFixture.thread, codexHome: fixture.codexHome))

        // A connected history reader should follow the verified route, even if the GUI inherited another CODEX_HOME.
        var environment = fixture.environment
        environment["CODEX_HOME"] = fixture.root.appendingPathComponent("Wrong Codex Home").path
        let library = HistoryLibrary(environment: environment)
        defer { library.close() }
        await library.open(fixture.home)
        try #require(library.providerHome == fixture.codexHome)
        let older = try #require(library.threads.last?.id)
        #expect(older == ChatProviderFixture.olderThread)
        await library.read(older)
        #expect(library.messages.last?.text == "Saved answer")
        #expect(fixture.calls("thread/resume", transport: "stdio").isEmpty)

        try fixture.mark("codex-command-busy")
        controller.resume(threadID: older, codexHome: library.providerHome, managedCodex: true, replacing: original)
        try #require(await chatEventually { controller.error != nil })
        #expect(controller.error?.contains("pending approvals") == true)
        #expect(fixture.calls("managed-stop").isEmpty)
        #expect(controller.managedConversation == original)
        try fixture.unmark("codex-command-busy")

        try fixture.mark("transition-stop-refused")
        controller.resume(threadID: older, codexHome: library.providerHome, managedCodex: true, replacing: original)
        try #require(await chatEventually { controller.error == "Fixture owner has queued work" && controller.status.canSend })
        #expect(fixture.calls("new-session").isEmpty)
        try fixture.unmark("transition-stop-refused")
        let stillActive = try #require(controller.managedConversation)
        #expect(stillActive != original)
        controller.start(provider: .codex, replacing: original)
        #expect(controller.error == "The active conversation changed. Choose the conversation again.")
        #expect(fixture.calls("managed-stop").count == 1)

        controller.resume(threadID: older, codexHome: library.providerHome, managedCodex: true, replacing: stillActive)
        try #require(await chatEventually { controller.messages.map(\.text) == ["Resumed conversation response"] })
        #expect(controller.isCurrentConversation(threadID: older, codexHome: fixture.codexHome))
        let resumed = try #require(controller.managedConversation)
        controller.start(provider: .codex, replacing: resumed)
        try #require(await chatEventually { controller.status.canSend && controller.messages.isEmpty })
        #expect(!controller.isCurrentConversation(threadID: older, codexHome: fixture.codexHome))
        let stopped = fixture.calls("managed-stop").compactMap { $0["thread"] as? String }
        #expect(stopped == [ChatProviderFixture.thread, ChatProviderFixture.thread, older])
        let launches = fixture.calls("new-session").compactMap { $0["args"] as? [String] }
        #expect(launches.count == 2)
        #expect(Array(launches.first?.suffix(4) ?? []) == ["chat", "codex", "--mx-app-server", older])
        #expect(Array(launches.last?.suffix(3) ?? []) == ["chat", "codex", "--mx-app-server"])
        #expect(launches.allSatisfy { $0.contains("CODEX_HOME=\(fixture.codexHome.path)") })
    }

    @Test @MainActor func conversationHistoryFiltersPagesAndResumesWithTheSameProviderHome() async throws {
        let fixture = try ChatProviderFixture()
        let library = HistoryLibrary(environment: fixture.environment)
        defer { library.close() }
        await library.open(fixture.home)
        #expect(library.error == nil)
        #expect(!library.loading)
        #expect(library.providerHome == fixture.codexHome)
        #expect(library.threads.map(\.id) == [ChatProviderFixture.thread, ChatProviderFixture.olderThread])
        #expect(library.threads.map(\.title) == ["Latest conversation", "Orchestrator conversation"])
        #expect(library.threads.first?.date == Date(timeIntervalSince1970: 100))
        #expect(fixture.calls("thread/list", transport: "stdio").count == 3)

        try fixture.mark("hold-read")
        let first = Task { await library.read(ChatProviderFixture.thread) }
        try #require(await chatEventually { fixture.calls("thread/turns/list", transport: "stdio").count == 1 })
        await library.read(ChatProviderFixture.thread)
        await first.value
        #expect(!library.loading)
        #expect(library.error == nil)
        #expect(library.messages.map(\.id) == ["first", "last"])
        #expect(library.messages.map(\.text) == ["Saved request", "Saved answer"])
        #expect(fixture.calls("thread/turns/list", transport: "stdio").count == 3)
        #expect(fixture.calls("thread/resume").isEmpty)

        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status.canStart })
        controller.resume(threadID: "invalid", codexHome: library.providerHome)
        #expect(controller.error == "This saved Codex conversation does not have a valid thread ID.")
        #expect(fixture.calls("new-session").isEmpty)
        controller.resume(threadID: ChatProviderFixture.olderThread, codexHome: library.providerHome)
        try #require(await chatEventually { controller.status.hasConsoleRetry })
        #expect(controller.status.canStart)
        #expect(controller.status.needsTerminal)
        #expect(controller.status.detail == "The provider exited during startup. Retry in Console to see its error.")
        let detached = fixture.calls("new-session").first?["args"] as? [String]
        #expect(detached?.contains("CODEX_HOME=\(fixture.codexHome.path)") == true)
        #expect(detached?.contains("MX_HOME=\(fixture.home.path)") == true)

        let retry = try await controller.terminalCommand()
        #expect(retry.executable == fixture.launcher)
        #expect(retry.arguments == ["chat", "codex", "resume", ChatProviderFixture.olderThread, ChatRuntime.startupPrompt])
        #expect(retry.environment["CODEX_HOME"] == fixture.codexHome.path)
        #expect(retry.environment["MX_HOME"] == fixture.home.path)
        #expect(Array(detached?.suffix(retry.arguments.count) ?? []) == retry.arguments)
        do {
            try await ChatRuntime.command(retry.executable, retry.arguments, environment: retry.environment)
            Issue.record("The console retry should expose the provider error.")
        } catch { #expect(error.localizedDescription == "Fixture provider rejected startup") }
        #expect(fixture.calls("launch").first?["codexHome"] as? String == fixture.codexHome.path)
    }

    @Test @MainActor func managedConversationConsoleRetrySurvivesAStoppedOwner() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: false, managed: true)
        try await fixture.stopOwner()

        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status.canStart })
        controller.resume(threadID: ChatProviderFixture.thread, codexHome: fixture.codexHome, managedCodex: true)
        try #require(await chatEventually { controller.status.hasConsoleRetry })

        let retry = try await controller.terminalCommand()
        #expect(retry.executable == fixture.launcher)
        #expect(retry.arguments == ["chat", "codex", "resume", ChatProviderFixture.thread, ChatRuntime.startupPrompt])
        #expect(retry.environment["CODEX_HOME"] == fixture.codexHome.path)
        #expect(retry.environment["MX_HOME"] == fixture.home.path)

        try fixture.mark("console-owned")
        let attached = try await controller.terminalCommand()
        #expect(attached.executable.lastPathComponent == "tmux")
        #expect(attached.arguments == ["-L", ChatRuntime.socketName(fixture.home), "attach-session", "-t", "=orchestrator"])
    }

    @Test @MainActor func managedResumeRemainsStartingUntilTheLiveOwnerPublishesReadiness() async throws {
        let fixture = try ChatProviderFixture()
        try await fixture.bind(webSocket: false, managed: true)
        try fixture.unmark("live")
        try fixture.writeOwnerLock(valid: false)

        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status.canStart })
        let consoleChecks = fixture.calls("has-session").count
        try fixture.mark("console-owned")
        controller.resume(threadID: ChatProviderFixture.thread, codexHome: fixture.codexHome, managedCodex: true)
        try #require(await chatEventually {
            !fixture.calls("new-session").isEmpty && fixture.calls("has-session").count > consoleChecks
        })

        try fixture.mark("live")
        // Wait for the controller to consume a live Codex observation, then
        // require another poll while the startup owner still lacks the lock.
        try #require(await chatEventually { controller.primaryProvider == .codex })
        #expect(controller.status == .starting)
        let observed = fixture.calls("primary-observation").count
        try #require(await chatEventually { fixture.calls("primary-observation").count > observed })
        #expect(controller.status == .starting)

        try fixture.writeOwnerLock(valid: true)
        try #require(await chatEventually { controller.status == .ready })
    }

    @Test @MainActor func conversationHistoryCloseInvalidatesPendingOpenAndRejectsRepeatedCursors() async throws {
        let fixture = try ChatProviderFixture()
        let library = HistoryLibrary(environment: fixture.environment)
        defer { library.close() }
        try fixture.mark("hold-list")
        let pending = Task { await library.open(fixture.home) }
        try #require(await chatEventually { fixture.calls("thread/list").count == 1 })
        library.close()
        #expect(!library.loading)
        #expect(library.providerHome == nil)
        await pending.value
        #expect(library.error == nil)
        #expect(library.threads.isEmpty)

        try fixture.unmark("hold-list")
        try fixture.mark("repeat-cursor")
        await library.open(fixture.home)
        #expect(!library.loading)
        #expect(library.error == "Codex history pagination repeated a page.")
        #expect(fixture.calls("thread/list").count == 3)
    }

    @Test @MainActor func conversationHistoryUsesTheLaunchersExactWorkspacePath() async throws {
        let fixture = try ChatProviderFixture()
        let reportedHome = fixture.root.appendingPathComponent("Workspace alias")
        try FileManager.default.createSymbolicLink(at: reportedHome, withDestinationURL: fixture.home)
        try fixture.mark("strict-history-path")
        var environment = fixture.environment
        environment["MX_TEST_CHAT_HOME"] = reportedHome.path
        let library = HistoryLibrary(environment: environment)
        defer { library.close() }

        await library.open(fixture.home)

        #expect(library.error == nil)
        #expect(library.threads.map(\.id) == [ChatProviderFixture.thread, ChatProviderFixture.olderThread])
        let paths = fixture.calls("thread/list").compactMap { call in
            (fixture.request(call)?["params"] as? ChatObject)?["cwd"] as? String
        }
        #expect(paths.contains(reportedHome.path))
    }

    @Test @MainActor func chatAlternateProviderUsesDetachedLaunchAndNativeConsole() async throws {
        let fixture = try ChatProviderFixture()
        let config = fixture.home.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try "claude\n".write(to: config.appendingPathComponent("primary-harness"), atomically: true, encoding: .utf8)
        let controller = ChatController(environment: fixture.environment)
        defer { controller.configure(home: nil) }
        controller.configure(home: fixture.home)
        try #require(await chatEventually { controller.status.canStart })
        controller.start(provider: "claude")
        try #require(await chatEventually { controller.status.hasConsoleRetry })
        let launchArgs = try #require(fixture.calls("new-session").first?["args"] as? [String])
        #expect(Array(launchArgs.suffix(4)) == [fixture.launcher.path, "chat", "claude", ChatRuntime.startupPrompt])
        #expect(launchArgs.contains("CODEX_HOME=\(fixture.codexHome.path)"))

        try fixture.mark("live")
        try fixture.mark("console-provider")
        controller.reconnect()
        try #require(await chatEventually { controller.status.label == "Connected via console" })
        #expect(controller.inlineProvider == .claude)
        #expect(!controller.status.canSend)
        #expect(controller.status.needsTerminal)
        #expect(fixture.calls("initialize").isEmpty)
        controller.resume(provider: .pi)
        #expect(fixture.calls("new-session").count == 1)
        let foreground = try await controller.terminalCommand()
        #expect(foreground.executable == fixture.launcher)
        #expect(foreground.arguments == ["chat", "claude"])
        try fixture.mark("console-owned")
        let attached = try await controller.terminalCommand()
        #expect(attached.executable.lastPathComponent == "tmux")
        #expect(attached.arguments == ["-L", ChatRuntime.socketName(fixture.home), "attach-session", "-t", "=orchestrator"])
    }
}
