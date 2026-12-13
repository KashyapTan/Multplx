import Foundation
import Testing
@testable import Multplx

private final class ConnectionFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("provider " + UUID().uuidString)
    var environment: [String: String] { ["HOME": directory.path, "PATH": directory.path] }

    init() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false) }
    deinit { try? FileManager.default.removeItem(at: directory) }

    func command(_ name: String, script: String) throws {
        let url = directory.appendingPathComponent(name)
        try ("#!/bin/sh\nset -eu\necho \"\(name) $*\" >> \"$HOME/calls\"\n" + script)
            .write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    var calls: [String] {
        let log = try? String(contentsOf: directory.appendingPathComponent("calls"), encoding: .utf8)
        return (log ?? "").split(separator: "\n").map(String.init)
    }
}

@MainActor private func waitForConnection(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(6)
    while !condition() {
        try #require(ContinuousClock.now < deadline)
        try await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor @Test func providerConnectionsReadOnlyStatusAndCatalogs() async throws {
    let cli = try ConnectionFixture()
    try cli.command("codex", script: #"""
        case "$*" in
        "login status") echo "Logged in using ChatGPT" >&2 ;;
        "debug models --bundled") echo '{"models":[{"slug":"core","visibility":"list"},{"slug":"hidden","visibility":"hide"}]}' ;;
        *) exit 99 ;;
        esac
        """#)
    try cli.command("claude", script: #"echo '{"loggedIn":true,"email":"private@example.com","loginExpiresAt":null}'"#)
    try cli.command("cursor-agent", script: #"""
        if test "$*" = "models"; then
            echo "Available models"
            echo "selected - A model (default)"
            echo "selected - Duplicate"
            echo "not valid - Bad"
        else
            echo '{"status":"authenticated","isAuthenticated":true}'
        fi
        """#)
    try cli.command("pi", script: #"""
        echo "provider model context max-out thinking images"
        echo "openai-codex core 100K 10K yes yes"
        echo "anthropic example 50K 10K no yes"
        """#)
    let connections = ProviderConnections(environment: cli.environment)
    await connections.refresh()
    for provider in ChatHarness.allCases {
        #expect(connections.status(provider) == .connected)
        #expect(connections.message(provider) == nil)
    }
    #expect(connections.models(.codex) == ["core"])
    #expect(connections.models(.claude).contains("opus"))
    #expect(connections.models(.cursor) == ["selected"])
    #expect(connections.models(.pi) == ["openai-codex/core", "anthropic/example"])
    #expect(cli.calls.sorted() == ["codex login status", "codex debug models --bundled", "claude auth status --json",
                                   "cursor-agent status --format json", "cursor-agent models",
                                   "pi --list-models --no-extensions"].sorted())
}

@MainActor @Test func providerConnectionsDoNotAssumeExitZeroMeansSignedIn() async throws {
    let cli = try ConnectionFixture()
    try cli.command("codex", script: "echo 'Not logged in' >&2; exit 1")
    try cli.command("claude", script: #"echo '{"loggedIn":true,"loginExpiresAt":"2020-01-01T01:00:00.000Z"}'"#)
    try cli.command("agent", script: #"echo '{"status":"partially-authenticated","isAuthenticated":false}'"#)
    try cli.command("pi", script: "echo 'No models available. Use /login.'")
    let connections = ProviderConnections(environment: cli.environment)
    await connections.refresh()
    for provider in ChatHarness.allCases { #expect(connections.status(provider) == .signedOut) }
    try cli.command("claude", script: "echo 'secret-123'; exit 42")
    await connections.refresh()
    #expect(connections.status(.claude) == .unknown)
    #expect(connections.message(.claude)?.contains("secret-123") == false)
}

@MainActor @Test(arguments: [ChatHarness.codex, .claude, .cursor, .pi])
func providerConnectionsInstallThenSignInIsTwoExplicitActions(provider: ChatHarness) async throws {
    let cli = try ConnectionFixture()
    let name = provider == .cursor ? "agent" : provider.rawValue
    let package: String = switch provider {
    case .codex: "--cask codex"
    case .claude: "--cask claude-code"
    case .cursor: "--cask cursor-cli"
    case .pi: "pi-coding-agent"
    }
    let login: String = switch provider {
    case .codex, .cursor: "login"
    case .pi: "auth login google-ai-ultra"
    case .claude: "auth login"
    }
    try cli.command("uninstalled", script: #"""
        if test "$*" = "\#(login)"; then
            test -t 0 && test -t 1 && test -t 2 || exit 99
            echo "https://untrusted.invalid/login?token=secret"
            echo "signed in" > "$HOME/connected"
        elif ! test -f "$HOME/connected"; then
            case "$*" in
            "login status") echo "Not logged in" >&2; exit 1 ;;
            "auth status --json") echo '{"loggedIn":false}'; exit 1 ;;
            "status --format json") echo '{"status":"unauthenticated","isAuthenticated":false}' ;;
            "--list-models --no-extensions") echo 'No models available.' ;;
            *) exit 99 ;;
            esac
        else
            case "$*" in
            "login status") echo 'Logged in using ChatGPT' >&2 ;;
            "auth status --json") echo '{"loggedIn":true}' ;;
            "status --format json") echo '{"status":"authenticated","isAuthenticated":true}' ;;
            "--list-models --no-extensions") echo "provider model context max-out thinking images"
                echo "google-ai-ultra core 100K 10K yes yes" ;;
            esac
        fi
        """#)
    let connections = ProviderConnections(environment: cli.environment)
    await connections.refresh()
    #expect(connections.status(provider) == .missing)
    #expect(connections.needsHomebrew(provider))
    try cli.command("brew", script: #"/bin/mv "$HOME/uninstalled" "$HOME/\#(name)""#)
    #expect(cli.calls.isEmpty)
    #expect(ProviderConnections.installDescription(provider).contains(package))
    connections.install(provider)
    connections.install(provider)
    try await waitForConnection { connections.active == nil }
    #expect(connections.status(provider) == .signedOut)
    #expect(cli.calls.first == "brew install " + package)
    #expect(cli.calls.count == 2)
    connections.signIn(provider, piProvider: .google)
    try await waitForConnection { connections.active == nil }
    #expect(connections.status(provider) == .connected)
    #expect(connections.message(provider) == nil)
    #expect(cli.calls.filter { $0 == "uninstalled " + login }.count == 1)
}

@MainActor @Test func providerConnectionsCancelTimeoutAndRetry() async throws {
    let cli = try ConnectionFixture()
    try cli.command("codex", script: #"""
        if test "$*" = "login"; then /bin/sleep 15; fi
        echo "Not logged in" >&2; exit 1
        """#)
    let connections = ProviderConnections(environment: cli.environment, loginTimeout: .milliseconds(400))
    await connections.refresh()
    connections.signIn(.codex)
    try await waitForConnection { cli.calls.contains("codex login") }
    connections.cancel()
    try await waitForConnection { connections.active == nil }
    #expect(connections.message(.codex)?.contains("Cancelled") == true)
    connections.signIn(.codex)
    try await waitForConnection { connections.active == nil }
    #expect(connections.message(.codex)?.contains("expired") == true)
    try cli.command("codex", script: "echo 'https://example.invalid/?token=secret'; exit 12")
    connections.signIn(.codex)
    try await waitForConnection { connections.active == nil }
    #expect(connections.message(.codex)?.contains("secret") == false)
    #expect(connections.status(.codex) == .unknown)
}
