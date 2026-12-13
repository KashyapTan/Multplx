import SwiftUI
import Testing
@testable import Multplx

/// Exercise the same CLI and profile across Settings panes without contacting a provider.
@MainActor
extension NativeSessionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_MACOS_EXECUTABLE"] != nil))
    func settingsUseTheWorkspaceAndLocalProviderProfile() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Settings \(UUID())")
        defer { try? files.removeItem(at: root) }
        let home = root.appendingPathComponent("workspace")
        let user = root.appendingPathComponent("user")
        let profile = user.appendingPathComponent(".codex")
        let runtime = root.appendingPathComponent("runtime")
        let source = root.appendingPathComponent("Downloads/audit")
        for directory in [home.appendingPathComponent("config"), home.appendingPathComponent("data"),
                          home.appendingPathComponent("state"), home.appendingPathComponent("projects"),
                          runtime.appendingPathComponent("bin"), source, profile.appendingPathComponent("sessions")] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let mx = try #require(ProcessInfo.processInfo.environment["MX_MACOS_EXECUTABLE"])
        let environment = ["MX_HOME": home.path, "MX_ROOT_OVERRIDE": runtime.path, "MX_MACOS_EXECUTABLE": mx,
                           "HOME": user.path, "CODEX_HOME": profile.path, "PATH": root.path + ":/usr/bin:/bin"]
        let cli = root.appendingPathComponent("codex")
        try """
            #!/bin/sh
            case "$*" in
              "login status") echo "Not logged in" >&2; exit 1 ;;
              login) touch "$HOME/requested"; exec /bin/sleep 15 ;;
              *) exit 64 ;;
            esac
            """.write(to: cli, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let config = profile.appendingPathComponent("config.toml")
        let server = "[mcp_servers.documents]\nurl = \"https://example.invalid/mcp\"\n"
        try server.write(to: config, atomically: true, encoding: .utf8)
        let now = Date().ISO8601Format()
        try """
            {"timestamp":"\(now)","type":"turn_context","payload":{"model":"gpt-5.4"}}
            {"timestamp":"\(now)","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100000,"cached_input_tokens":50000,"output_tokens":10000,"total_tokens":110000}}}}
            {"timestamp":"\(now)","type":"response_item","payload":{"type":"function_call","call_id":"one"}}

            """.write(to: profile.appendingPathComponent("sessions/test.jsonl"), atomically: true, encoding: .utf8)
        let original = source.appendingPathComponent("SKILL.md")
        let instructions = "---\nname: audit\ndescription: Check onboarding documents.\n---\nCheck the document.\n"
        try instructions.write(to: original, atomically: true, encoding: .utf8)

        let defaults = try await ModelDefaults.load(home: home, environment: environment)
        let worker = ModelChoice(harness: .codex, model: "gpt-5.4", effort: "high")
        let researcher = ModelChoice(harness: .claude, model: "sonnet", effort: "medium")
        let workers = try await defaults.saving(worker, for: .worker, home: home, environment: environment)
        _ = try await workers.saving(researcher, for: .researcher, home: home, environment: environment)

        let catalog = try await SkillCatalog.load(home: home, action: .add(source), environment: environment)
        let imported = try #require(catalog.skills.first { $0.name == "audit" })
        #expect(imported.source == "custom" && imported.enabled)

        let workspace = Workspace(demo: false, settingsEnvironment: environment)
        workspace.home = home
        let display = CGSize(width: 1440, height: 1000)
        let size = RuntimeSetup.size(on: display, scale: 1)
        let view = HostedView(RuntimeSetup(workspace: workspace, restoreStatusItem: { "" }, displayLimit: display),
                              width: size.width, height: size.height)
        defer { workspace.providerConnections.cancel(); view.close() }
        func pane() -> NSScrollView? {
            view.views(NSScrollView.self).first { $0.bounds.width > size.width / 2 }
        }
        try await view.wait(for: "settings navigation") { pane() != nil }
        // The wide rail places these four consecutive sections below the Projects divider.
        view.window.displayIfNeeded()
        try view.click(CGPoint(x: 70, y: 199))
        try await view.wait(for: "disconnected Codex fixture") { workspace.providerConnections.status(.codex) == .signedOut }
        view.window.displayIfNeeded()
        await Task.yield()
        let providers = try #require(pane())
        let area = providers.convert(providers.bounds, to: view.host)
        let signIn = CGPoint(x: area.minX + 70, y: area.minY + 112)
        try view.click(signIn)
        try await view.wait(for: "local login command") { files.fileExists(atPath: user.appendingPathComponent("requested").path) }
        #expect(workspace.providerConnections.active == .codex)
        try view.click(signIn)
        try await view.wait(for: "login cancellation") { workspace.providerConnections.active == nil }
        #expect(workspace.providerConnections.status(.codex) == .signedOut)

        try view.click(CGPoint(x: 70, y: 241))
        try await view.wait(for: "usage chart") {
            guard let chart = pane(), chart !== providers else { return false }
            return (chart.documentView?.bounds.height ?? 0) > 250
        }
        let report = try await workspace.usageCache.load(home: home, period: 7, environment: environment)
        let totals = report.series(providerID: "codex", period: 7).totals
        #expect(totals.tokens == 110_000)
        #expect(totals.cacheRead == 50_000)
        #expect(totals.tools == 1)

        try view.click(CGPoint(x: 70, y: 283))
        let inventory = try await MCPInventory.run("list", input: nil, home: home, environment: environment)
        #expect(inventory.servers.map(\.name) == ["documents"])
        try await view.wait(for: "MCP search") { view.views(NSTextField.self).contains { $0.isEditable } }

        try view.click(CGPoint(x: 70, y: 325))
        try await view.wait(for: "imported skill") {
            guard let list = pane() else { return false }
            return view.views(NSTextField.self).contains { $0.isEditable } && list.convert(list.bounds, to: view.host).minY > 160
        }
        let list = try #require(pane())
        let frame = list.convert(list.bounds, to: view.host)
        try view.click(CGPoint(x: frame.maxX - 38, y: frame.minY + 31))
        try await view.wait(for: "saved skill preference") {
            files.fileExists(atPath: home.appendingPathComponent("config/skills.json").path)
        }
        let refreshed = try await SkillCatalog.load(home: home, action: .list, environment: environment)
        #expect(refreshed.skills.first { $0.id == imported.id }?.enabled == false)
        #expect(try String(contentsOf: original, encoding: .utf8) == instructions)
        #expect(try String(contentsOf: config, encoding: .utf8) == server)
        let saved = try await ModelDefaults.load(home: home, environment: environment)
        #expect(saved.worker == worker && saved.researcher == researcher && saved.primary == nil)
    }
}
