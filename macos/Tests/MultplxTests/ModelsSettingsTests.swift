import SwiftUI
import Testing
@testable import Multplx

@Test func modelChoicesRestrictEffortAndInvalidIDs() throws {
    #expect(ModelChoice(harness: .cursor).efforts.isEmpty)
    #expect(ModelChoice(harness: .cursor, model: "auto[effort=low]").efforts.isEmpty)
    #expect(ModelChoice(harness: .cursor, model: "composer").efforts.contains("high"))
    #expect(ModelChoice(harness: .pi).efforts.contains("off"))
    #expect(ModelChoice(harness: .claude).efforts.contains("max"))
    #expect(ModelChoice(harness: .codex).efforts.contains("minimal"))
    for bad in ["", "bad id", "hidden\n", "-option", String(repeating: "x", count: 513)] {
        #expect(!ModelChoice(harness: .codex, model: bad).validModel)
    }
    let id = "my-provider/custom-v2"
    #expect(ModelChoice(harness: .pi, model: id).validModel)
    let read = try JSONDecoder().decode(ModelDefaults.self, from: Data(#"{"primary":null,"worker":null}"#.utf8))
    #expect(read == ModelDefaults())
}

/// No provider command or shared home is used. Model reads and writes exercise the same process
/// boundary as the app. A CLI from the current build can also be supplied for the round trip.
private struct ModelFixture {
    let home: URL
    let environment: [String: String]
    static let choices = ModelDefaults(
        primary: ModelChoice(harness: .codex, model: "gpt-5.4", effort: "high"),
        worker: ModelChoice(harness: .claude, model: "sonnet", effort: "medium"),
        researcher: ModelChoice(harness: .codex, model: "gpt-5.4-mini"))

    init(home: URL, mx: String? = nil) throws {
        self.home = home
        let config = home.appendingPathComponent("config")
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let executable = home.appendingPathComponent("model-fixture")
        try """
        #!/bin/sh
        [ "$1" = models ] && [ -n "$MX_HOME" ] || exit 1
        [ "$MX_CONFIG_OVERRIDE" = "$MX_HOME/config" ] || exit 5
        file="$MX_HOME/config/models.json"
        case $2 in
          get) touch "$MX_HOME/opened" ;;
          set)
            [ "$4" = --expected ] && [ -n "$5" ] || exit 2
            if [ -f "$MX_HOME/conflict" ]; then echo 'Models changed' >&2; exit 3; fi
            printf '%s' "$3" > "$file" ;;
          *) exit 4 ;;
        esac
        if [ -f "$file" ]; then cat "$file"; else echo '{}'; fi

        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        environment = ["MX_ROOT_OVERRIDE": home.path, "PATH": "/usr/bin:/bin", "HOME": home.path,
                       "MX_CONFIG_OVERRIDE": home.appendingPathComponent("different").path,
                       "MX_MACOS_EXECUTABLE": mx ?? executable.path]
    }

    var opened: Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent("opened").path) }

    func load() async throws -> ModelDefaults {
        try await ModelDefaults.load(home: home, environment: environment)
    }

    func save(_ defaults: ModelDefaults, _ role: ModelRole, _ choice: ModelChoice?) async throws -> ModelDefaults {
        try await defaults.saving(choice, for: role, home: home, environment: environment)
    }
}

@Test func modelsRoundTripSeparateRolesAndDetectStaleSaves() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let fixture = try ModelFixture(home: home, mx: ProcessInfo.processInfo.environment["MX_MODEL_TEST_EXECUTABLE"])
    var current = try await fixture.load()
    let original = current
    for role in ModelRole.allCases {
        current = try await fixture.save(current, role, ModelFixture.choices[role])
    }
    #expect(try await fixture.load() == ModelFixture.choices)
    try Data().write(to: home.appendingPathComponent("conflict"))
    do {
        _ = try await fixture.save(original, .primary, nil)
        Issue.record("The CLI accepted stale settings")
    } catch {
        #expect(try await fixture.load() == current)
    }
    try FileManager.default.removeItem(at: home.appendingPathComponent("conflict"))
    let cleared = try await fixture.save(current, .researcher, nil)
    #expect(cleared.researcher == nil)
    #expect(cleared.worker == current.worker)
    #expect(cleared.primary == current.primary)
}

extension ChatProviderTests {
    @Test @MainActor func modelsChangeOnlyFutureLaunches() async throws {
        let provider = try ChatProviderFixture()
        let fixture = try ModelFixture(home: provider.home)
        try await provider.bind(webSocket: false, managed: true)
        let chat = ChatController(environment: provider.environment)
        defer { chat.configure(home: nil) }
        chat.configure(home: provider.home)
        try #require(await chatEventually { chat.status.canSend })
        let session = try #require(chat.managedConversation)
        let messages = chat.messages
        let models = await chat.modelsForSettings(home: provider.home)
        #expect(models.map(\.id) == ["fixture-primary", "fixture-alternate"])
        #expect(provider.calls("thread/settings/update").isEmpty)
        let choice = ModelChoice(harness: .claude, model: "sonnet")
        let old = try #require(chat.prepareNewChat())
        _ = try await fixture.save(ModelDefaults(), .primary, choice)
        let request = try #require(chat.prepareNewChat())
        #expect(request.current == session)
        #expect(request.provider == .claude)
        #expect(request.preferred == choice)
        chat.confirmNewChat(old)
        #expect(chat.error?.contains("default model changed") == true)
        #expect(chat.preferredModel == choice)
        #expect(chat.suggestedHarness == .claude)
        #expect(chat.managedConversation == session)
        #expect(chat.messages == messages)
        #expect(provider.calls("managed-stop").isEmpty)
        let launch = try ChatRuntime.launchCommand(home: provider.home, environment: provider.environment)
        #expect(launch.provider == .claude)
        let oneOff = try ChatRuntime.launchCommand(home: provider.home, provider: "pi", environment: provider.environment)
        #expect(oneOff.provider == .pi)
        let resume = try ChatRuntime.launchCommand(home: provider.home, threadID: ChatProviderFixture.thread,
                                                  managedCodex: true, environment: provider.environment)
        #expect(resume.provider == .codex)
    }
}

@MainActor
extension NativeSessionTests {
    private func captureModels(_ name: String, _ host: NSView) throws {
        guard let directory = ProcessInfo.processInfo.environment["MX_MODEL_SCREENSHOTS"] else { return }
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        try #require(image.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    // The signed app extends PATH to include Homebrew locations. Simulate a
    // genuinely missing CLI only in a host with a closed, temporary search path.
    @Test func modelsInstallRequiresConfirmationAndSurfacesFailure() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try ModelFixture(home: home)
        let brew = home.appendingPathComponent("brew")
        let calls = home.appendingPathComponent("calls")
        try """
        #!/bin/sh
        echo "$*" >> "$HOME/calls"
        exit 1

        """.write(to: brew, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: brew.path)
        let connections = ProviderConnections(environment: ["HOME": home.path, "PATH": home.path])
        let pane = ModelsPane(home: home, connections: connections, chat: ChatController(environment: fixture.environment),
                              environment: fixture.environment)
        let view = HostedView(pane.padding(20), width: 1010, height: 810)
        defer { view.close() }
        try await view.wait(for: "provider discovery") { fixture.opened && connections.status(.codex) == .missing }
        try #require(!connections.needsHomebrew(.codex))
        let scroll = try #require(view.views(NSScrollView.self).first)
        let frame = scroll.convert(scroll.bounds, to: view.host)
        let codex = CGPoint(x: frame.minX + 110, y: frame.minY + 96)

        func button(_ title: String, in root: NSView?) -> NSButton? {
            guard let root else { return nil }
            if let button = root as? NSButton, button.title == title { return button }
            for child in root.subviews {
                if let found = button(title, in: child) { return found }
            }
            return nil
        }
        for action in ["Cancel", "Install"] {
            try view.click(codex)
            try await view.wait(for: "install confirmation") {
                button(action, in: view.window.attachedSheet?.contentView)?.isEnabled == true
            }
            #expect(!FileManager.default.fileExists(atPath: calls.path))
            let choice = try #require(button(action, in: view.window.attachedSheet?.contentView))
            choice.performClick(nil)
            try await view.wait(for: "install confirmation dismissal") { view.window.attachedSheet == nil }
        }
        try await view.wait(for: "failed installation") {
            connections.active == nil && connections.message(.codex)?.contains("couldn’t install Codex") == true
        }
        #expect(connections.status(.codex) == .missing)
        #expect(try String(contentsOf: calls, encoding: .utf8) == "install --cask codex\n")
    }

    @Test func modelsPaneDisplaysProvidersAndOpensRoleEditor() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try ModelFixture(home: home)
        try JSONEncoder().encode(ModelFixture.choices).write(to: home.appendingPathComponent("config/models.json"))
        let connections = ProviderConnections(statuses: [
            .codex: .connected, .claude: .connected, .cursor: .missing, .pi: .signedOut
        ], models: [.codex: ["gpt-5.4", "gpt-5.4-mini"], .claude: ["sonnet"]])
        for compact in [false, true] {
            let pane = ModelsPane(home: home, connections: connections, chat: ChatController(environment: fixture.environment),
                                  environment: fixture.environment)
            let view = HostedView(pane.buttonStyle(AstraButtonStyle()).astraPanel().padding(20).background(AstraStyle.base),
                                  width: compact ? 575 : 1010, height: compact ? 380 : 810)
            defer { view.close() }
            try await view.wait(for: "model settings CLI") { fixture.opened }
            try await Task.sleep(for: .milliseconds(350))
            for dark in [false, true] {
                view.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                try await Task.sleep(for: .milliseconds(120))
                try captureModels("models-" + (compact ? "compact-" : "wide-") + (dark ? "dark" : "light"), view.host)
            }
            let scroll = try #require(view.views(NSScrollView.self).first)
            #expect(scroll.documentView?.bounds.width ?? 0 <= view.host.bounds.width)
            try FileManager.default.removeItem(at: home.appendingPathComponent("opened"))
            if !compact {
                let frame = scroll.convert(scroll.bounds, to: view.host)
                try view.click(CGPoint(x: frame.minX + 72, y: frame.minY + 224))
                try await view.wait(for: "role editor") { fixture.opened }
                try await Task.sleep(for: .milliseconds(300))
                let sheet = try #require(view.window.attachedSheet)
                try captureModels("model-editor", try #require(sheet.contentView))
                view.window.endSheet(sheet)
                try FileManager.default.removeItem(at: home.appendingPathComponent("opened"))
            }
        }
    }
}

@Test func modelsChangeOnlyFutureLaunchesWithScopedTransport() async throws {
    let fixture = try ChatProviderFixture()
    try """
    #!/bin/sh
    printf '%s\\n' "$MX_HOME" "$MX_CONFIG_OVERRIDE" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR" "$PI_CODING_AGENT_DIR"

    """.write(to: fixture.launcher, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.launcher.path)
    let profiles = ["CODEX_HOME", "CLAUDE_CONFIG_DIR", "PI_CODING_AGENT_DIR"]
    let stale = Dictionary(uniqueKeysWithValues: (profiles + ["MX_HOME", "MX_CONFIG_OVERRIDE"]).map { ($0, "/stale") })
    let home = fixture.home.path
    for custom in [true, false] {
        var environment = fixture.environment
        environment["MX_CONFIG_OVERRIDE"] = "/wrong"
        environment["ANTHROPIC_API_KEY"] = "test-secret"
        for key in profiles {
            environment[key] = custom ? "\(home)/\(key) Kyle's $(whoami)" : nil
        }
        if !custom { environment["PI_CODING_AGENT_DIR"] = "" }
        let launch = try ChatRuntime.launchCommand(home: fixture.home, provider: "claude", environment: environment)
        #expect(launch.environment["MX_CONFIG_OVERRIDE"] == home + "/config")
        #expect(!launch.terminalInvocation.contains("test-secret"))
        #expect(!launch.detachedArguments.contains { $0.contains("test-secret") })
        let command = launch.detachedArguments
        let index = try #require(command.firstIndex(of: "/usr/bin/env"))
        let detached = try await ChatRuntime.command(URL(fileURLWithPath: command[index]),
                                                      Array(command.dropFirst(index + 1)), environment: stale)
        let terminal = try await ChatRuntime.command(URL(fileURLWithPath: "/bin/sh"),
                                                      ["-c", launch.terminalInvocation], environment: stale)
        let expected = [home, home + "/config"] + profiles.map { environment[$0] ?? "" }
        #expect(String(decoding: detached, as: UTF8.self) == expected.joined(separator: "\n") + "\n")
        #expect(detached == terminal)
    }
    for key in profiles {
        var invalid = fixture.environment
        invalid[key] = "relative/path"
        #expect(throws: ChatFailure.self) {
            try ChatRuntime.launchCommand(home: fixture.home, provider: "pi", environment: invalid)
        }
    }
}
