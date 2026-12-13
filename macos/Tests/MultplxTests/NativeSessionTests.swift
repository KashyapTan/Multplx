import Foundation
import Testing
@testable import Multplx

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
    let activity = try await pi.activitySource()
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
    try files.removeItem(at: lock)
    await #expect(throws: ChatFailure.self) { _ = try await pi.capabilities() }
}
