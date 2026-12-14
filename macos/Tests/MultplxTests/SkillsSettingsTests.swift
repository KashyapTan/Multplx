import SwiftUI
import Testing
@testable import Multplx

private struct SkillsFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var home: URL { root.appendingPathComponent("Workspace with spaces") }
    var file: URL { root.appendingPathComponent("Local tools/SKILL.md") }
    var global: URL { root.appendingPathComponent(".agents/skills/accessibility/SKILL.md") }
    var environment: [String: String] {
        ["HOME": root.path, "MX_MACOS_EXECUTABLE": root.appendingPathComponent("mx").path,
         "PATH": "/bin:/usr/bin", "FIXTURE_FILE": file.path, "FIXTURE_HOME": home.path]
    }

    init(namesakes: Bool = false) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "Existing skill".write(to: file, atomically: true, encoding: .utf8)
        func item(_ name: String, _ source: String, _ description: String, enabled: Bool = true,
                  reason: String = "") -> [String: Any] {
            ["id": "id-\(name)", "name": name, "source": source, "description": description,
             "enabled": enabled, "available": reason.isEmpty, "reason": reason, "explicitOnly": source == "custom",
             "path": source == "global" ? global.path : home.appendingPathComponent("\(name)/SKILL.md").path,
             "providers": ["codex", "claude", "cursor", "pi"], "nativeProviders": source == "global" ? ["codex", "cursor"] : [],
             "project": root.appendingPathComponent("Storefront").path,
             "aliases": source == "global" ? ["/linked/other-name/SKILL.md"] : []]
        }
        var skills = [
            item("accessibility", "global", "Review keyboard navigation and screen reader support."),
            item("catchup", "builtin", "Summarize ongoing tasks and unresolved decisions."),
            item("changelog", "project", "Draft release notes from the commits since the last tag."),
            item("design-review", "claude", "Review screenshots against the design system.", enabled: false),
            item("documents", "codex", "Create, edit and format documents."),
            item("migration-guide", "home", "Prepare a migration checklist.", enabled: false, reason: "Unreadable SKILL.md"),
            item("performance", "cursor", "Compare startup timings across builds."),
            item("release-checklist", "custom", "Prepare distribution notes and verify published assets."),
            item("task-delivery", "builtin", "Verify completion evidence and attach results.")
        ]
        if namesakes {
            skills = ["east", "west"].map { region in
                let checkout = root.appendingPathComponent(region + "/Storefront")
                var skill = item("changelog", "project", "Prepare a changelog.")
                skill["project"] = checkout.path
                skill["path"] = checkout.appendingPathComponent(".agents/skills/changelog/SKILL.md").path
                skill["id"] = region
                return skill
            }
        }
        func write(_ name: String, warnings: [String] = []) throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "skills": skills, "warnings": warnings,
                "notice": "Changes apply on next managed launch. Project skills apply in their own checkout. Provider menus, trust settings and existing sessions may differ."
            ])
            try data.write(to: root.appendingPathComponent(name))
        }
        try write("list")
        skills[0]["enabled"] = false
        try write("disabled")
        skills.append(item("local-tools", "custom", "Check development dependencies."))
        try write("added", warnings: ["One skill folder could not be read."])
        let script = #"""
        #!/bin/sh
        set -eu
        test "$1" = skills
        test "$MX_HOME" = "$FIXTURE_HOME"
        action=$2
        shift 2
        case "$action" in
          list) result=list ;;
          enable|disable)
            test "$1" = id-accessibility || test "$1" = east
            shift
            if test "$action" = enable; then result=list; else result=disabled; fi ;;
          add)
            if test "$1" != "$FIXTURE_FILE"; then echo "Missing SKILL.md" >&2; exit 1; fi
            shift
            result=added ;;
        esac
        test "$#" = 3
        test "$1" = --json
        test "$2" = --home
        test "$3" = "$MX_HOME"
        cat "$HOME/$result"
        """#
        let executable = root.appendingPathComponent("mx")
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }
}

@MainActor
extension NativeSessionTests {
    private func captureSkills(_ name: String, host: NSView) async throws {
        guard let path = ProcessInfo.processInfo.environment["MX_SKILLS_SCREENSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    @Test func skillsSettingsFilterAndRejectStaleMutations() async throws {
        let fixture = try SkillsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = SkillsSettingsModel(environment: fixture.environment)
        await model.run(home: nil)
        #expect(model.error?.contains("Connect") == true)
        await model.run(home: fixture.home)
        try #require(model.error == nil)
        #expect(model.catalog?.enabledCount == 7)
        #expect(model.visible.filter { $0.explicitOnly == true }.map(\.name) == ["release-checklist"])
        model.source = "Global"
        #expect(model.visible.map(\.name) == ["accessibility"])
        model.search = "  OTHER-name "
        #expect(model.visible.count == 1)
        model.search = "KEYBOARD"
        #expect(model.visible.count == 1)
        model.search = "unknown"
        #expect(model.visible.isEmpty)
        model.resetFilters()
        model.filter = .enabled
        #expect(model.visible.count == 7)
        model.filter = .unavailable
        #expect(model.visible.map(\.name) == ["migration-guide"])
        model.filter = .disabled
        #expect(model.visible.map(\.name) == ["design-review"])
        await model.run(home: fixture.home, action: .add(fixture.root))
        #expect(model.error == "Missing SKILL.md")
        #expect(model.catalog?.skills.count == 9)
        await model.run(home: fixture.root, action: .set("id-accessibility", false))
        #expect(model.error?.contains("Refresh") == true)
        #expect(model.catalog == nil)
        await model.run(home: fixture.home, action: .add(fixture.file))
        #expect(model.catalog == nil && !model.busy)
    }

    @Test func skillsSettingsDistinguishSameNamedSkillsAndCheckouts() async throws {
        let fixture = try SkillsFixture(namesakes: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let model = SkillsSettingsModel(environment: fixture.environment)
        await model.run(home: fixture.home)
        let labels = model.checkoutLabels
        #expect(Set(labels.values).count == 2)
        #expect(labels.values.allSatisfy { $0.hasPrefix("Storefront · ") && !$0.contains("/") })
        model.search = "east"
        let selected = try #require(model.visible.first)
        #expect(selected.id == "east" && model.visible.count == 1)
        await model.run(home: fixture.home, action: .set(selected.id, false))
        #expect(model.error == nil)
        model.resetFilters()
        #expect(model.checkoutLabels == labels)
        #expect(model.visible.filter(\.enabled).map(\.id) == ["west"])
        model.filter = .disabled
        #expect(model.visible.map(\.id) == ["east"])
    }

    @Test func skillsSettingsToggleCopyAndImport() async throws {
        let fixture = try SkillsFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let workspace = Workspace(demo: false, settingsEnvironment: fixture.environment)
        workspace.home = fixture.home
        let model = SkillsSettingsModel(environment: workspace.settingsEnvironment)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let view = HostedView(SkillsSettings(workspace: workspace, model: model, pasteboard: board, chooseSkill: { fixture.file })
            .buttonStyle(AstraButtonStyle()).astraPanel().font(.system(size: 14)), width: 970, height: 770)
        defer { view.close() }
        view.window.appearance = NSAppearance(named: .aqua)
        try await view.wait(for: "skill catalog") { model.catalog != nil || model.error != nil }
        try #require(model.error == nil)
        try await captureSkills("skills-light", host: view.host)
        try await view.wait(for: "global skill row") {
            view.views(NSScrollView.self).contains { $0.bounds.height > 500 }
        }
        let list = try #require(view.views(NSScrollView.self).max(by: { $0.bounds.height < $1.bounds.height }))
        let frame = list.convert(list.bounds, to: view.host)
        #expect(frame.height > 500)
        let rowY = frame.minY + 32
        try view.click(CGPoint(x: frame.maxX - 37, y: rowY))
        try await view.wait(for: "disabled global skill") { model.catalog?.skills.first?.enabled == false }
        // Let SwiftUI re-enable the control after the asynchronous command.
        try await Task.sleep(for: .milliseconds(80))
        try view.click(CGPoint(x: frame.maxX - 37, y: rowY))
        try await view.wait(for: "enabled global skill") { model.catalog?.skills.first?.enabled == true }
        try view.click(CGPoint(x: frame.maxX - 80, y: rowY))
        try await view.wait(for: "global skill path") { board.string(forType: .string) == fixture.global.path }
        try view.click(CGPoint(x: frame.minX + 48, y: rowY))
        try await view.wait(for: "expanded skill details") {
            (list.documentView?.bounds.height ?? 0) > list.bounds.height
        }
        #expect(!view.views(NSTextField.self).contains { $0.stringValue.contains(fixture.root.path) })
        view.window.appearance = NSAppearance(named: .darkAqua)
        try await captureSkills("skills-details-dark", host: view.host)
        model.search = "keyboard"
        try view.click(CGPoint(x: view.host.bounds.maxX - 52, y: 16))
        try await view.wait(for: "imported skill") { model.catalog?.skills.count == 10 }
        #expect(model.search.isEmpty && model.catalog?.warnings.count == 1)
        #expect(try String(contentsOf: fixture.file, encoding: .utf8) == "Existing skill")

        let compact = HostedView(SkillsSettings(workspace: workspace).buttonStyle(AstraButtonStyle()).astraPanel(),
                                 width: 535, height: 340)
        defer { compact.close() }
        try await compact.wait(for: "compact catalog") {
            compact.views(NSScrollView.self).contains { $0.bounds.height > 120 }
        }
        try await captureSkills("skills-compact", host: compact.host)
        let smallList = try #require(compact.views(NSScrollView.self).max(by: { $0.bounds.height < $1.bounds.height }))
        #expect(smallList.bounds.height > 120)
        #expect(smallList.bounds.width <= 535)
    }
}
