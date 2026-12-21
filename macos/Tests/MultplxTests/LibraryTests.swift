import SwiftUI
import Testing
@testable import Multplx

private func libraryRow(_ name: String, source: String = "codex", kind: String = "skill",
                        imported: Bool = false, enabled: Bool = false, changed: Bool = false,
                        disabled: Bool = false, blocked: String? = nil, serviceAuth: String? = nil,
                        incompatible: [String: String] = [:], environment: [String] = []) -> [String: Any] {
    var row: [String: Any] = [
        "id": source + name, "revision": "revision-" + name, "name": name, "source": source,
        "kind": kind, "summary": "Synthetic", "detail": "Local fixture", "warnings": [],
        "conflicts": name == "same" ? ["codexsame", "sharedsame"] : [],
        "incompatible": incompatible, "disabled": disabled, "manual": false, "environment": environment,
        "imported": imported, "changed": changed, "providers": imported ? ["codex"] : [],
        "roles": imported ? ["reviewer"] : [], "enabled": enabled && !changed, "saved_enabled": enabled
    ]
    row["blocked"] = blocked
    row["service_auth"] = serviceAuth
    return row
}

private func libraryScan(_ rows: [[String: Any]]) throws -> ExtensionSettingsPeer.Response {
    let data = try JSONSerialization.data(withJSONObject: ["items": rows, "warnings": []])
    return .catalog(String(decoding: data, as: UTF8.self))
}

extension ExtensionSettingsTests {
    @Test func libraryDiagnosticPreservesExactPathsWithPunctuation() {
        let path = "/Volumes/Dr. Smith/skills/report (2)  "
        for prefix in ["Cannot read ", "Broken link at ", "Cannot resolve ", "Expected a regular file at ",
                       "Local command · ", "Remote URL · ", "MCP server · "] {
            #expect(ToolNotice(message: prefix + path).location?.path == path)
        }
        #expect(ToolNotice(message: "Check /tmp/file. Please rescan.").location == nil)
        #expect(ToolNotice(message: "Local command · Managed").location == nil)
    }

    @Test func librarySupportingFilesPreserveLiteralExecutableSuffixesAndSpaces() throws {
        var row = libraryRow("folder")
        row["skill_executable_indices"] = [1, 2]
        let data = try JSONSerialization.data(withJSONObject: row)
        let indices = try JSONDecoder().decode(Multplx.LibraryItem.self, from: data).skillExecutableIndices
        let reported = "scripts/read (executable)"
        let plain = ToolFileEntry(reported, index: 0, executableIndices: indices)
        let script = ToolFileEntry(reported, index: 1, executableIndices: indices)
        #expect(!plain.executable && !plain.ambiguous && plain.path == reported)
        #expect(script.executable && script.path == "scripts/read")
        let path = "scripts/  read (SQL) (executable)  "
        let padded = ToolFileEntry(path + " (executable)", index: 2, executableIndices: indices)
        #expect(padded.path == path)
        let legacy = ToolFileEntry(reported, index: 0, executableIndices: nil)
        #expect(legacy.ambiguous && legacy.path == reported && !legacy.executable)
    }

    @Test func libraryCommandDetailSeparatesArgumentsAndCopyTargets() throws {
        let executable = "/private/tmp/Local Tools [Dev]/commands/archive"
        let launch = try #require(ToolCommand(detail: executable + #" ["--data=/tmp/Quarter 1/output","--offline"]"#))
        #expect(launch.executable == executable)
        #expect(launch.arguments == ["--data=/tmp/Quarter 1/output", "--offline"])
        #expect(ToolArgument(launch.arguments[0]) == .path(option: "--data", value: "/tmp/Quarter 1/output"))
        #expect(ToolArgument(launch.arguments[1]) == .literal("--offline"))
        #expect(ToolArgument("/tmp/value", previous: "--password") == .hidden)
        #expect(ToolArgument("--token=/tmp/private") == .hidden)
        #expect(ToolArgument("https://user:password@fixture.invalid/path") == .hidden)
        #expect(ToolArgument("/tmp/script --key=hidden") == .hidden)
        #expect(ToolArgument("--data=/tmp/report?token=hidden") == .hidden)
        #expect(ToolArgument("/tmp/config=x") == .path(option: "", value: "/tmp/config=x"))
        #expect(ToolArgument("/tmp/Project - Blue/data") == .path(option: "", value: "/tmp/Project - Blue/data"))
        #expect(ToolArgument("/tmp/check --quiet") == .literal("/tmp/check --quiet"))
        #expect(ToolArgument("--config=./folder/a=b") == .path(option: "--config", value: "./folder/a=b"))
        for literal in ["@scope/pkg@1", "owner/repo", "https://fixture.invalid/path", "run /tmp/f",
                        "alpha:beta/sub", "=./foo", "two words"] {
            #expect(ToolArgument(literal) == .literal(literal))
        }
        #expect(ToolCommand(detail: "/bin/program --unsafe []") == nil)
        #expect(ToolCommand(detail: "/bin/program --token=hidden []") == nil)
        #expect(ToolCommand(detail: "/bin/program && echo []") == nil)
        let unusual = "/Volumes/R&D/Tools/archive"
        #expect(ToolCommand(detail: unusual + " []")?.executable == unusual)
        #expect(ToolArgument(unusual) == .literal(unusual))
        #expect(ToolCommand(detail: executable + " []")?.arguments.isEmpty == true)
        #expect(ToolCommand(detail: executable + " [invalid]") == nil)
    }

    @Test func libraryCommandDetailsAreOptInAndCopyExactPaths() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let command = "/private/tmp/Local Tools/archive"
        let argument = "/private/tmp/Local Tools/data.json"
        let view = HostedView(ToolCommandSummary(command: command, arguments: ["--data=" + argument, "--offline"],
                                                 pasteboard: board)
            .environment(\.accessibilityEnabled, true).padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).astraPanel(),
            width: 340, height: 244)
        view.window.appearance = NSAppearance(named: .darkAqua)
        defer { view.close() }
        func visible(_ text: String) -> Bool {
            view.widgetElements().contains { $0.label.contains(text) || $0.value.contains(text) }
        }
        try await view.wait(for: "executable button") { visible("Copy executable path") }
        #expect(!visible("/private/tmp") && !visible("--offline") && !visible("[]"))
        try await view.pressWidget("Copy executable path")
        try await view.wait(for: "exact command path") { board.string(forType: .string) == command }
        try await view.pressWidget("2 arguments")
        try await view.wait(for: "argument copy button") { visible("Copy argument 1 path") }
        #expect(!visible("/private/tmp"))
        try await captureLayout(view.host, name: "library-command-arguments-340")
        try await view.pressWidget("Copy argument 1 path")
        try await view.wait(for: "argument path without flag") { board.string(forType: .string) == argument }
    }

    @Test func librarySearchKeepsItsEditorWhileTypingAndNarrowingTheWindow() async throws {
        let peer = ExtensionSettingsPeer([try libraryScan([libraryRow("project-api")])])
        let host = await peer.connect()
        let domain = "LibrarySearch." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: host.home)
        }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = LibraryModel()
        let view = HostedView(LibrarySettings(workspace: workspace, model: model)
            .padding(16).font(.system(size: 14)).astraPanel().defaultAppStorage(defaults),
            width: 720, height: 640)
        defer { view.close() }
        func field() -> NSTextField? { view.views(NSTextField.self).first(where: \.isEditable) }
        try await view.wait(for: "Library search") { field() != nil }
        let search = try #require(field())
        try #require(view.window.makeFirstResponder(search))
        let editor = try #require(search.currentEditor() as? NSTextView)
        editor.insertText("project-ap", replacementRange: editor.selectedRange())
        try await view.wait(for: "search prefix") { model.query == "project-ap" }
        view.window.setContentSize(CGSize(width: 340, height: 640))
        try await view.wait(for: "narrow search bar") { (field()?.bounds.width ?? 720) < 340 }
        try #require(field() === search && view.window.firstResponder === editor)
        editor.insertText("i", replacementRange: editor.selectedRange())
        try await view.wait(for: "complete search") { model.query == "project-api" }
        #expect(model.visible.map(\.name) == ["project-api"])
        let suffix = String(repeating: "-additional", count: 10)
        editor.insertText(suffix, replacementRange: editor.selectedRange())
        try await view.wait(for: "long search") { model.query == "project-api" + suffix }
        #expect(model.visible.isEmpty)
        #expect(field() === search && view.window.firstResponder === editor)
        #expect(await peer.kinds == ["library_scan"])
    }

    @Test func libraryCommandReviewLayout() async throws {
        let path = "/private/var/folders/demo/T/multplx-ui.sample/Local Tools/commands/inert-server"
        var server = libraryRow("archive", source: "cursor", kind: "mcp")
        server["local_stdio"] = true
        server["summary"] = "Local command"
        server["detail"] = path + " []"
        let scan = try libraryScan([server])
        for width in [340, 720] {
            let peer = ExtensionSettingsPeer([scan])
            let host = await peer.connect()
            let domain = "LibraryCommand." + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: domain))
            defer {
                defaults.removePersistentDomain(forName: domain)
                try? FileManager.default.removeItem(at: host.home)
            }
            let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
            let model = LibraryModel()
            let view = HostedView(LibrarySettings(workspace: workspace, model: model)
                .environment(\.accessibilityEnabled, true).buttonStyle(AstraButtonStyle())
                .padding(16).font(.system(size: 14)).astraPanel().tint(.primary).defaultAppStorage(defaults),
                width: CGFloat(width), height: 680)
            defer { view.close() }
            view.window.appearance = NSAppearance(named: .darkAqua)
            try await view.wait(for: "new local server") { model.visible.count == 1 }
            model.customize(.init(destinations: ["codex", "cursor"], recipients: Set(LibraryAudience.roles.dropLast())))
            let candidate = try #require(model.visible.first)
            model.beginReview(of: candidate)
            #expect(model.canApply && model.startup.isEmpty)
            try await captureLayout(view.host, name: "library-command-review-\(width)")
            #expect(!view.widgetElements().contains { $0.label.contains("/private/") || $0.value.contains("/private/") })
            let details = HostedView(WorkspacePathButton(path: path).details.astraPanel(),
                                     width: CGFloat(width), height: 180)
            defer { details.close() }
            details.window.appearance = NSAppearance(named: .darkAqua)
            try await captureLayout(details.host, name: "library-command-path-\(width)")
            #expect(await peer.kinds == ["library_scan"])
        }
    }

    @Test func librarySelectsVisibleCompatibleItemsAndRequiresExplicitServiceConsent() async throws {
        let scan = try libraryScan([
            libraryRow("query", kind: "mcp", incompatible: ["cursor": "Unavailable"], environment: ["QUERY_KEY"]),
            libraryRow("disabled", disabled: true),
            libraryRow("unsafe", blocked: "Fix the directory and rescan."),
            libraryRow("other", source: "claude"),
            libraryRow("saved", imported: true)
        ])
        let peer = ExtensionSettingsPeer([scan, .saved, scan])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host, project: "fixture")
        #expect(model.visible.count == 5 && model.selected.isEmpty)
        #expect(model.visible.map(\.status) == ["Available", "Disabled at source", "Needs changes", "Available", "Off"])
        model.source = "codex"
        model.query = "QUERY"
        #expect(model.visible.map(\.name) == ["query"])
        model.query = ""
        model.selectCompatible()
        #expect(model.selected.count == 2 && model.review.first?.choice.providers == ["codex", "claude"])
        #expect(model.review.last?.choice.enabled == false)
        let server = try #require(model.visible.first)
        #expect(server.approvalLabel.contains("QUERY_KEY from the app environment"))
        model.customize(LibraryAudience(destinations: ["claude"], recipients: ["reviewer"]), item: server)
        model.beginReview()
        #expect(model.reviewing && !model.canApply)
        await model.apply(host: host)
        #expect(await peer.kinds == ["library_scan"])
        model.approvals.insert(server.id)
        #expect(model.canApply)
        model.back()
        model.beginReview()
        #expect(!model.canApply)
        model.approvals.insert(server.id)
        await model.apply(host: host)
        #expect(await peer.kinds == ["library_scan", "library_apply", "library_scan"])
        #expect(model.result == "Saved 2 items.")
        let calls = await peer.calls
        for call in calls { #expect(try extensionAction(call)["project_id"] as? String == "fixture") }
        let action = try extensionAction(calls[1])
        let choices = try #require(action["choices"] as? [[String: Any]])
        #expect(choices[0]["providers"] as? [String] == ["claude"])
        #expect(choices[0]["roles"] as? [String] == ["reviewer"])
        #expect(choices[0]["approve_environment"] as? Bool == true)
        #expect(choices[1]["enabled"] as? Bool == false)
        #expect(choices[1]["approve_environment"] as? Bool == false)
        #expect(!String(decoding: calls[1], as: UTF8.self).contains("QUERY_KEY"))
    }

    @Test func libraryDirectReviewScopesSourceConsentAndStartupToThisApproval() async throws {
        var command = libraryRow("compile", source: "cursor", kind: "mcp", incompatible: ["codex": "Already configured."])
        command["source_values"] = true
        command["local_stdio"] = true
        var saved = command
        saved["imported"] = true
        saved["enabled"] = true
        saved["saved_enabled"] = true
        saved["autostart"] = true
        saved["startup_status"] = "Running"
        saved["providers"] = ["claude"]
        saved["roles"] = ["researcher"]
        let peer = ExtensionSettingsPeer([try libraryScan([command]), .saved, try libraryScan([saved])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let item = try #require(model.visible.first)
        #expect(item.allowsAutostart && item.requiresApproval && item.environment.isEmpty)
        #expect(item.approvalLabel.contains("Cursor Agent"))
        model.beginReview(of: item)
        #expect(model.review.first?.choice.providers == ["claude", "cursor"])
        #expect(model.pendingApproval?.id == item.id && !model.canApply)
        #expect(model.startup.isEmpty)
        model.startup.insert(item.id)
        model.approvals.insert(item.id)
        #expect(model.canApply)
        model.back()
        #expect(!model.reviewing && model.selected.isEmpty && model.approvals.isEmpty && model.startup.isEmpty)
        #expect(await peer.kinds == ["library_scan"])

        model.beginReview(of: item)
        model.approvals.insert(item.id)
        model.customize(.init(destinations: ["claude"], recipients: ["researcher"]), item: item)
        #expect(!model.canApply && model.approvals.isEmpty)
        model.approvals.insert(item.id)
        model.startup.insert(item.id)
        await model.apply(host: host)
        let calls = await peer.calls
        let choices = try #require(try extensionAction(calls[1])["choices"] as? [[String: Any]])
        #expect(choices.first?["autostart"] as? Bool == true)
        #expect(choices.first?["approve_environment"] as? Bool == true)
        #expect(choices.first?["providers"] as? [String] == ["claude"])
        #expect(choices.first?["roles"] as? [String] == ["researcher"])
        let current = try #require(model.visible.first)
        #expect(current.active && current.startupStatus == "Running")
        model.beginReview(of: current)
        #expect(model.review.first?.choice.autostart == true && !model.canApply)
        model.startup.remove(current.id)
        model.approvals.insert(current.id)
        #expect(model.review.first?.choice.autostart == false && model.canApply)
    }

    @Test func libraryStartupIsUnavailableOutsideEligibleLocalServersAndResetsOnChanges() async throws {
        var project = libraryRow("private", kind: "mcp")
        project["project_id"] = "project"
        project["local_stdio"] = true
        var remote = libraryRow("docs", kind: "mcp", environment: ["API_KEY"])
        remote["source_values"] = true
        remote["local_stdio"] = false
        var changed = libraryRow("old", kind: "mcp", imported: true, enabled: true, changed: true)
        changed["autostart"] = true
        changed["local_stdio"] = true
        let peer = ExtensionSettingsPeer([try libraryScan([
            project, remote, libraryRow("runbook"), changed, libraryRow("broken", blocked: "Fix a broken link.")
        ])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host, project: "project")
        #expect(model.visible.map(\.allowsAutostart) == [false, false, false, true, false])
        let blocked = try #require(model.visible.last)
        model.beginReview(of: blocked)
        #expect(!model.reviewing)
        model.visible.forEach { model.select($0, true) }
        model.beginReview()
        #expect(model.review.count == 4 && model.startup.isEmpty)
        let service = try #require(model.pendingApproval)
        #expect(service.approvalLabel.contains("API_KEY") && service.approvalLabel.contains("Codex"))
        model.approvals.insert(service.id)
        model.startup = Set(model.visible.prefix(3).map(\.id))
        #expect(model.review.allSatisfy { !$0.choice.autostart })
        #expect(model.canApply)
        #expect(await peer.kinds == ["library_scan"])
    }

    @Test func libraryEnvironmentFileRequiresSeparateExactReviewEvenWithOtherConsent() async throws {
        let path = "/private/var/fixture/secret-inputs.env"
        var command = libraryRow("run", kind: "mcp", environment: ["OTHER_NAME"])
        command["env_file"] = path
        command["env_file_external"] = true
        command["local_stdio"] = true
        let scan = try libraryScan([command])
        let peer = ExtensionSettingsPeer([scan, .saved, scan])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let item = try #require(model.visible.first)
        #expect(item.envFileExternal == true && item.envFile == path)
        model.beginReview(of: item)
        model.approvals.insert(item.id)
        #expect(model.approveFile(for: item, path: "/var/fixture/secret-inputs.env"))
        #expect(!model.approveFile(for: item, path: "/tmp/fixture/secret-inputs.env"))
        #expect(!model.approveFile(for: item, path: "/var/fixture/other.env"))
        #expect(!model.approveFile(for: item, path: "/fixture/other.env"))
        #expect(!model.canApply && model.pendingApproval?.id == item.id)
        #expect(model.approveFile(for: item, path: path))
        #expect(model.canApply)
        #expect(model.approveFile(for: item, path: nil))
        #expect(!model.canApply)
        #expect(model.approveFile(for: item, path: path))
        model.back()
        #expect(model.fileApprovals.isEmpty && !model.approveFile(for: item, path: path))
        model.beginReview(of: item)
        #expect(model.approveFile(for: item, path: path) && !model.canApply)
        model.approvals.insert(item.id)
        await model.apply(host: host)
        let calls = await peer.calls
        let action = try extensionAction(calls[1])
        let choices = try #require(action["choices"] as? [[String: Any]])
        #expect(choices.first?["approve_env_file"] as? String == path)
        #expect(choices.first?["approve_environment"] as? Bool == true)
        #expect(!String(decoding: calls[1], as: UTF8.self).contains("OTHER_NAME"))
    }

    @Test func libraryChatChoicesRespectRoleProjectAndSessionAccess() async throws {
        func item(_ kind: String, local: Bool) throws -> Multplx.LibraryItem {
            var row = libraryRow("run", kind: kind, imported: true, enabled: true)
            row["roles"] = ["researcher"]
            row["project_id"] = "fixture"
            row["local_stdio"] = local
            return try JSONDecoder().decode(Multplx.LibraryItem.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let skill = try item("skill", local: false)
        let local = try item("mcp", local: true)
        let service = try item("mcp", local: false)
        var agent = ChatFixture.agent()
        #expect(!skill.canUse(in: agent))
        #expect(skill.chatGuidance([agent]).contains("this project"))
        agent.projectID = "fixture"
        #expect(skill.canUse(in: agent) && !local.canUse(in: agent) && !service.canUse(in: agent))
        #expect(local.chatGuidance([agent]).contains("Full access"))
        #expect(service.chatGuidance([agent]).contains("Workspace edit"))
        for level in AgentPermission.allCases {
            agent.preferences = NativePreferences(permission: level.rawValue, permissions: [], editable: true, revision: 1)
            #expect(local.canUse(in: agent) == (level == .fullAccess))
            #expect(service.canUse(in: agent) == (level != .readOnly))
        }
        var other = ChatFixture.agent(provider: "cursor")
        other.projectID = agent.projectID
        #expect(!skill.canUse(in: other))
        #expect(skill.chatGuidance([other]).contains("providers"))
        let reviewer = NativeAgent(target: agent.target, name: "Review", role: "reviewer",
                                   provider: "codex", state: "busy", projectID: "fixture")
        #expect(!skill.canUse(in: reviewer))
        #expect(skill.chatGuidance([reviewer]).contains("roles"))
    }

    @Test func libraryConflictingSavedDestinationCanBeRepairedWithoutExpandingAccess() async throws {
        let row = libraryRow("server", kind: "mcp", imported: true, enabled: true,
                             incompatible: ["codex": "Review the private Codex server first."])
        let peer = ExtensionSettingsPeer([try libraryScan([row])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let item = try #require(model.visible.first)
        #expect(!item.active && item.status == "Needs changes")
        model.beginReview(of: item)
        #expect(model.reviewing && !model.canApply && model.issue != nil)
        #expect(model.review.first?.choice.providers.isEmpty == true)
        model.customize(.init(destinations: ["cursor"], recipients: ["reviewer"]), item: item)
        #expect(model.review.first?.choice.providers == ["cursor"] && model.canApply)
        model.back()
        #expect(await peer.kinds == ["library_scan"])
    }

    @Test func libraryReviewsAndRemovesChangedItemsWithoutReenabling() async throws {
        let changed = try libraryScan([libraryRow("old", imported: true, enabled: true, changed: true)])
        let disabled = try libraryScan([libraryRow("old", imported: true)])
        let peer = ExtensionSettingsPeer([changed, .saved, disabled, .saved, try libraryScan([])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let original = try #require(model.visible.first)
        #expect(original.status == "Review changes" && !original.active)
        await model.disable(original, host: host)
        let copy = try #require(model.visible.first)
        #expect(!copy.active)
        model.select(copy, true)
        model.beginReview()
        #expect(model.review.first?.choice.roles == ["reviewer"])
        #expect(model.review.first?.choice.providers == ["codex"])
        #expect(model.review.first?.choice.enabled == true)
        model.back(clear: true)
        model.removing = copy
        await model.remove(host: host)
        #expect(model.visible.isEmpty)
        #expect(await peer.kinds == ["library_scan", "library_apply", "library_scan", "library_remove", "library_scan"])
        let calls = await peer.calls
        let disable = try extensionAction(calls[1])
        let choices = try #require(disable["choices"] as? [[String: Any]])
        #expect(choices.first?["enabled"] as? Bool == false)
        #expect(try extensionAction(calls[3])["revision"] as? String == copy.revision)
    }

    @Test func libraryRequiresValidDestinationsAndFreshWorkspace() async throws {
        let scan = try libraryScan([libraryRow("same"), libraryRow("same", source: "shared")])
        let peer = ExtensionSettingsPeer([scan])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectCompatible()
        model.beginReview()
        #expect(model.issue != nil && !model.reviewing)
        let first = try #require(model.visible.first)
        model.customize(LibraryAudience(destinations: [], recipients: ["reviewer"]), item: first)
        #expect(model.issue != nil)
        model.customize(LibraryAudience(destinations: ["codex"], recipients: ["reviewer"]))
        model.customize(LibraryAudience(destinations: ["cursor"], recipients: ["researcher"]), item: first)
        model.beginReview()
        #expect(model.canApply)
        await peer.advance()
        await host.refresh()
        await model.apply(host: host)
        #expect(await peer.kinds == ["library_scan"])
    }

    @Test func libraryKeepsOnlySameScopeUnchangedSelectionsOnRescan() async throws {
        let service = libraryRow("service", kind: "mcp", environment: ["KEY"])
        var skill = libraryRow("skill")
        let scan = try libraryScan([service, skill])
        skill["revision"] = "new"
        let changed = try libraryScan([service, skill])
        let peer = ExtensionSettingsPeer([scan, changed, changed])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectCompatible()
        model.customize(LibraryAudience(destinations: ["cursor"], recipients: ["reviewer"]))
        model.beginReview()
        model.approvals.insert("codexservice")
        #expect(model.canApply)
        await peer.advance()
        await host.refresh()
        await model.scan(host: host)
        #expect(model.selected.count == 1 && model.approvals.isEmpty && !model.reviewing)
        #expect(model.review.first?.choice.providers == ["cursor"])
        model.beginReview()
        #expect(!model.canApply)
        await model.scan(host: host, project: "other")
        #expect(model.selected.isEmpty)
        #expect(await peer.kinds == ["library_scan", "library_scan", "library_scan"])
    }

    @Test func libraryRequiresRescanAfterUnconfirmedChangesAndHidesTransportDetails() async throws {
        let scan = try libraryScan([libraryRow("one"), libraryRow("auth", kind: "mcp", imported: true,
                                                                 enabled: true, serviceAuth: "required")])
        let peer = ExtensionSettingsPeer([scan, .uncertain, scan, .rejected, .lost])
        let host = await peer.connect()
        let model = LibraryModel()
        for _ in 0..<2 {
            await model.scan(host: host)
            #expect(model.visible.last?.status == "Needs sign-in")
            model.selectCompatible()
            model.beginReview()
            await model.apply(host: host)
            #expect(model.error?.contains("Rescan") == true)
            #expect(model.catalog == nil && model.target == nil && !model.reviewing)
        }
        await model.scan(host: host)
        #expect(model.error?.contains("fixture-secret") == false)
        #expect(model.catalog == nil)
    }
}

extension ExtensionSettingsTests {
    @Test func librarySelectionDisclosesIndividualAccessWithoutChangingIt() async throws {
        let peer = ExtensionSettingsPeer([try libraryScan([libraryRow("team-docs", kind: "mcp")])])
        let host = await peer.connect()
        let domain = "LibraryAccess." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: host.home)
        }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = LibraryModel()
        await model.scan(host: host)
        let item = try #require(model.visible.first)
        model.select(item, true)
        let view = HostedView(LibraryRow(workspace: workspace, model: model, item: item, scope: "Workspace", rescan: {})
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults).astraPanel(), width: 320, height: 300)
        defer { view.close() }
        // AppKit exposes the popup cells as named AXMenuButtons without the
        // SwiftUI identifier. Exercise the same enabled targets VoiceOver sees.
        func visibleControls() -> [String] {
            view.widgetElements().filter { $0.role == .menuButton && $0.isEnabled }.map(\.label).sorted()
        }
        let menus = ["Destinations", "Roles"]
        let summary = "All 3 providers · All roles"
        try await view.wait(for: "access summary") { view.widgetElements().contains { $0.label == summary } }
        #expect(visibleControls().isEmpty)
        try await view.pressWidget(summary)
        try await view.wait(for: "expanded access summary") {
            view.widgetElements().contains { $0.label == summary && $0.value == "Expanded" }
        }
        try await captureLayout(view.host, name: "library-access-320")
        try await view.wait(for: "individual access controls") { visibleControls() == menus }
        let popups = view.views(NSPopUpButton.self)
        #expect(popups.count == menus.count)
        for popup in popups {
            let frame = popup.convert(popup.bounds, to: view.host)
            #expect(!frame.isEmpty && view.host.bounds.contains(frame))
            let point = view.host.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
            let hit = view.host.accessibilityHitTest(view.window.convertPoint(toScreen: point)) as AnyObject
            #expect(hit.accessibilityRole?() == .menuButton)
            #expect(hit.isAccessibilityEnabled?() == true)
            #expect(hit.accessibilityLabel?() == popup.accessibilityLabel())
        }
        let access = LibraryAudience(destinations: ["codex"], recipients: ["reviewer"])
        model.customize(access, item: item)
        try await view.pressWidget("Codex · Reviewer")
        try await view.wait(for: "collapsed access controls") {
            view.widgetElements().contains { $0.label == "Codex · Reviewer" && $0.value == "Collapsed" }
                && visibleControls().isEmpty
        }
        #expect(model.selected[item.id] == access)
        #expect(await peer.kinds == ["library_scan"])
    }

    @Test func libraryLayout() async throws {
        var service = libraryRow("team-docs", source: "claude", kind: "mcp")
        service["summary"] = "HTTPS server"
        service["detail"] = "docs.example.org"
        var skill = libraryRow("release-notes", source: "cursor")
        skill["summary"] = "Draft release notes from a change list."
        skill["detail"] = "Includes 2 supporting files."
        let scan = try libraryScan([
            libraryRow("design-review", imported: true, enabled: true),
            service, skill,
            libraryRow("project-audit", source: "shared", disabled: true, blocked: "Enable this skill at the source and rescan."),
            libraryRow("calendar", kind: "mcp", blocked: "Remove inline credentials and use an environment variable.")
        ])
        for width in [340, 720] {
            let peer = ExtensionSettingsPeer([scan])
            let host = await peer.connect()
            let domain = "LibraryLayout." + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: domain))
            defer {
                defaults.removePersistentDomain(forName: domain)
                try? FileManager.default.removeItem(at: host.home)
            }
            let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
            await host.refresh()
            let model = LibraryModel()
            let view = HostedView(LibrarySettings(workspace: workspace, model: model)
                .environment(\.accessibilityEnabled, true).buttonStyle(AstraButtonStyle())
                .padding(16).font(.system(size: 14)).astraPanel().tint(.primary).defaultAppStorage(defaults),
                width: CGFloat(width), height: 680)
            defer { view.close() }
            view.window.appearance = NSAppearance(named: .darkAqua)
            try await view.wait(for: "local tools") { model.visible.count == 5 }
            try await captureLayout(view.host, name: "library-\(width)")
            model.selectCompatible()
            #expect(model.selected.count == 2)
            try await captureLayout(view.host, name: "selection-\(width)")
            model.beginReview()
            #expect(model.canApply)
            #expect(model.commonAccess?.accessSummary == "All 3 providers · All roles")
            #expect(model.serverPermissions?.contains("Local commands") == false)
            try await captureLayout(view.host, name: "review-\(width)")
            #expect(await peer.kinds == ["library_scan"])
            let invitation = HostedView(LibraryInvitation(workspace: workspace).padding().astraPanel(),
                                        width: CGFloat(width), height: 112)
            defer { invitation.close() }
            invitation.window.appearance = NSAppearance(named: .darkAqua)
            try await captureLayout(invitation.host, name: "invite-\(width)")
        }
    }
}

private func nativeLibraryRow(_ name: String = "workspace-search", kind: String = "app", saved: Bool = false,
                              authenticated: Bool = true) -> [String: Any] {
    var row = libraryRow(name, kind: kind, imported: saved, enabled: saved)
    row["native"] = ["provider": "codex", "authenticated": authenticated, "enabled": true,
                     "accessible": true, "installed": true, "selectable": false, "restricted": false,
                     "partial": false] as [String: Any]
    return row
}

extension ExtensionSettingsTests {
    @Test func librarySeparatesProviderAvailabilityFromAssignmentAndSearchesPluginSources() async throws {
        var plugin = libraryRow("plugin-task", source: "cursor")
        plugin["plugin"] = "Team workflow"
        plugin["source_path"] = "/tmp/Shared Tools/SKILL.md"
        let peer = ExtensionSettingsPeer([try libraryScan([
            nativeLibraryRow(), nativeLibraryRow("access", kind: "connector", authenticated: false),
            nativeLibraryRow("workspace-search-action", kind: "skill", saved: true), plugin
        ])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let initial = model.visible
        #expect(initial.map(\.status) == ["Available natively", "Needs sign-in", "Available natively", "Available"])
        #expect(initial.map(\.active) == [false, false, true, false])
        #expect(initial[0].compatible == ["codex"])
        #expect(initial[1].native?.recovery?.contains("Authorize") == true)
        model.filters.provider = "claude"
        #expect(model.visible.map(\.name) == ["plugin-task"])
        model.filters = LibraryFilters(origin: .plugin)
        model.query = "team workflow"
        #expect(model.visible.first?.sourcePath == "/tmp/Shared Tools/SKILL.md")
        model.query = ""
        model.filters = LibraryFilters(type: "Skill", origin: .native, activation: .assigned, authentication: .verified)
        #expect(model.visible.map(\.name) == ["workspace-search-action"])
        model.filters = LibraryFilters(authentication: .required, compatibility: .blocked)
        #expect(model.visible.map(\.name) == ["access"])
        model.filters = LibraryFilters()
        model.selectAll()
        #expect(model.selected.count == 3)
        model.back(clear: true)
        model.selectCompatible()
        #expect(model.selected.count == 2)
        #expect(await peer.kinds == ["library_scan"])
    }

    @Test func libraryMixedReviewBindsOneChatAndKeepsNativeAssignmentsFreeOfLocalConsent() async throws {
        let scan = try libraryScan([nativeLibraryRow(), libraryRow("local")])
        let peer = ExtensionSettingsPeer([scan, scan, .saved, .saved, scan])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectAll()
        model.customize(.init(destinations: ["codex"], recipients: ["orchestrator"], conversationID: "main"))
        await model.scan(host: host)
        model.beginReview()
        #expect(model.canApply && model.commonAccess?.conversationID == "main")
        await model.apply(host: host)
        #expect(await peer.kinds == ["library_scan", "library_scan", "native_apply", "library_apply", "library_scan"])
        let calls = await peer.calls
        for index in [2, 3] {
            let action = try extensionAction(calls[index])
            let choices = try #require(action["choices"] as? [[String: Any]])
            #expect(choices.count == 1)
            let choice = try #require(choices.first)
            #expect(choice["conversation_id"] as? String == "main")
            #expect(choice["roles"] as? [String] == ["orchestrator"])
            #expect(choice["providers"] as? [String] == ["codex"])
            if index == 2 {
                #expect(choice["approve_environment"] == nil && choice["autostart"] == nil)
                #expect(choice["remove"] as? Bool == false)
            }
        }
    }

    @Test func libraryBulkRemovalStopsOnUnconfirmedWriteAndRetainsSource() async throws {
        let scan = try libraryScan([nativeLibraryRow(saved: true), libraryRow("first", imported: true),
                                    libraryRow("second", imported: true), libraryRow("unused")])
        let peer = ExtensionSettingsPeer([scan, .saved, .lost])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host, project: "fixture")
        model.selectAll()
        model.removingSelection = true
        #expect(model.removals.count == 3)
        await model.remove(host: host)
        #expect(model.error?.hasPrefix("1 of 3") == true)
        #expect(model.error?.contains("fixture-secret") == false)
        #expect(await peer.kinds == ["library_scan", "native_apply", "library_remove"])
        let calls = await peer.calls
        let native = try extensionAction(calls[1])
        #expect(native["project_id"] as? String == "fixture")
        let choices = try #require(native["choices"] as? [[String: Any]])
        #expect(choices.first?["remove"] as? Bool == true)
        #expect(choices.first?["enabled"] as? Bool == false)
    }

    @Test func libraryFollowsNativePagesWithinScopeAndRejectsRepeatedItems() async throws {
        let first = ExtensionSettingsPeer.Response.catalog(
            #"{"items":[],"warnings":["Partial"],"native_cursor":"next","native_observed_at":{"codex":123}}"#)
        let next = try libraryScan([nativeLibraryRow()])
        let peer = ExtensionSettingsPeer([first, next])
        let host = await peer.connect()
        let target = try #require(ExtensionSettings.current(host))
        let catalog = try await LibraryCatalog.read(host: host, target: target, projectID: "project")
        #expect(catalog.items.count == 1 && catalog.nativeObservedAt?["codex"] == 123)
        #expect(catalog.warnings == ["Partial"])
        #expect(await peer.kinds == ["library_list", "native_page"])
        let calls = await peer.calls
        let continuation = try extensionAction(calls[1])
        #expect(continuation["project_id"] as? String == "project")
        #expect(continuation["cursor"] as? String == "next")

        let duplicate = ExtensionSettingsPeer([try libraryScan([nativeLibraryRow(), nativeLibraryRow()])])
        let duplicateHost = await duplicate.connect()
        let model = LibraryModel()
        await model.scan(host: duplicateHost)
        #expect(model.catalog == nil && model.error != nil)
    }
}

extension ExtensionSettingsTests {
    @Test func libraryDiscoversConnectedInventoryWithoutGrantingAccessAndRespectsFreshness() async throws {
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let fresh = ExtensionSettingsPeer.Response.catalog(
            #"{"items":[],"warnings":[],"native_observed_at":{"codex":\#(now)}}"#)
        let populated = try libraryScan([nativeLibraryRow()])
        let peer = ExtensionSettingsPeer([fresh, .saved, populated], discoveryAccount: "fixture")
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        await model.discover(host: host, force: false)
        #expect(await peer.kinds == ["library_scan"])
        await model.discover(host: host, force: true)
        #expect(model.visible.count == 1 && model.selected.isEmpty)
        #expect(model.discoveryNotice == nil && !model.refreshing)
        #expect(await peer.kinds == ["library_scan", "discovery", "library_list"])
        let calls = await peer.calls
        let quick = try #require(JSONSerialization.jsonObject(with: calls[1]) as? [String: Any])
        #expect(quick["installed_only"] as? Bool == true)
    }

    @Test func libraryExplicitProviderExclusionIsScopedAndReversible() async throws {
        var plugin = nativeLibraryRow("calendar", kind: "plugin")
        var native = try #require(plugin["native"] as? [String: Any])
        native["excludable"] = true
        plugin["native"] = native
        var saved = plugin
        saved["imported"] = true
        saved["providers"] = ["codex"]
        saved["roles"] = ["orchestrator"]
        saved["conversation_id"] = "main"
        let initial = try libraryScan([plugin])
        let peer = ExtensionSettingsPeer([initial, .saved, try libraryScan([saved]), .saved, initial])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let entry = try #require(model.visible.first)
        model.beginReview(of: entry)
        model.customize(.init(destinations: ["codex"], recipients: ["orchestrator"], conversationID: "main"),
                        item: entry)
        model.exclusions.insert(entry.id)
        #expect(model.review.first?.choice.enabled == false)
        await model.apply(host: host)
        let excluded = try #require(model.visible.first)
        #expect(excluded.exclusionRequested && excluded.native?.available == true && !excluded.active)
        model.removing = excluded
        await model.remove(host: host)
        #expect(model.visible.first?.status == "Available natively")
        let calls = await peer.calls
        for index in [1, 3] {
            let action = try extensionAction(calls[index])
            let choices = try #require(action["choices"] as? [[String: Any]])
            #expect(choices.first?["conversation_id"] as? String == "main")
            #expect(choices.first?["enabled"] as? Bool == false)
            #expect(choices.first?["remove"] as? Bool == (index == 3))
        }
    }
}

extension ExtensionSettingsTests {
    @Test func libraryRejectsPriorAccountSelectionsEvenWhenTargetAndToolRevisionStayTheSame() async throws {
        let scan = try libraryScan([nativeLibraryRow()])
        let peer = ExtensionSettingsPeer([scan, scan], discoveryAccount: "first")
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectAll()
        model.beginReview()
        #expect(model.canApply)
        await peer.switchAccount("second")
        await host.refresh()
        #expect(model.target == ExtensionSettings.current(host))
        #expect(model.context != LibraryContext(host))
        await model.apply(host: host)
        await model.scan(host: host)
        #expect(model.selected.isEmpty && model.context == LibraryContext(host))
        #expect(await peer.kinds == ["library_scan", "library_scan"])
    }
}

extension ExtensionSettingsTests {
    @Test func libraryInheritedExclusionsKeepSiblingsRestrictedAndCoverChildTools() async throws {
        var tool = nativeLibraryRow("search-index", kind: "tool")
        var native = try #require(tool["native"] as? [String: Any])
        native["exclusions"] = [
            ["roles": ["researcher"], "except_roles": ["researcher"], "except_conversation_id": "allowed"],
            ["roles": ["reviewer"], "conversation_id": "review"]
        ] as [[String: Any]]
        tool["native"] = native
        let peer = ExtensionSettingsPeer([try libraryScan([tool])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host, project: "fixture")
        let child = try #require(model.visible.first)
        let item = try #require(child.native)
        #expect(child.status == "Check exclusions")
        #expect(item.available && !child.exclusionRequested)
        #expect(!item.excluded(for: ChatFixture.agent("allowed")))
        #expect(item.excluded(for: ChatFixture.agent("sibling")))
        #expect(item.exclusions?.first?.summary.contains("except") == true)
        let reviewer = NativeAgent(target: ChatFixture.agent("review").target, name: "Review",
                                   role: "reviewer", provider: "codex", state: "busy")
        #expect(item.excluded(for: reviewer))
        model.filters = LibraryFilters(activation: .excluded)
        #expect(model.visible.count == 1)
        model.filters = LibraryFilters(activation: .available)
        #expect(model.visible.isEmpty)
        model.filters = LibraryFilters()
        model.beginReview(of: child)
        #expect(model.exclusions.isEmpty)
        #expect(model.review.first?.choice.enabled == true)
        #expect(await peer.kinds == ["library_scan"])
    }

    @Test func libraryExclusionExceptionsRequireBothRoleAndConversation() throws {
        func rule(_ json: String) throws -> NativeExclusion {
            try JSONDecoder().decode(NativeExclusion.self, from: Data(json.utf8))
        }
        let intended = ChatFixture.agent("intended")
        let sibling = ChatFixture.agent("sibling")
        #expect(try rule("{}").matches(intended))
        #expect(try rule(#"{"roles":[],"except_roles":[]}"#).matches(sibling) == false)
        #expect(try rule(#"{"except_conversation_id":"intended"}"#).matches(intended))
        #expect(try rule(#"{"except_roles":["reviewer"],"except_conversation_id":"intended"}"#).matches(intended))
        let scoped = try rule(#"{"roles":[],"except_roles":[],"except_conversation_id":"intended"}"#)
        #expect(!scoped.matches(intended) && scoped.matches(sibling))
        #expect(try rule(#"{"conversation_id":"intended"}"#).matches(sibling) == false)
    }

    @Test func libraryReplacementIsExplicitAndOtherSelectionsKeepTheirRecipients() async throws {
        var previous = nativeLibraryRow("assigned", saved: true)
        previous["conversation_id"] = "prior"
        previous["project_id"] = "fixture"
        var other = nativeLibraryRow("sibling", saved: true)
        other["conversation_id"] = "sibling"
        let peer = ExtensionSettingsPeer([try libraryScan([previous, other])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host, project: "fixture")
        model.selectAll()
        model.beginReview()
        let before = try #require(model.review.first)
        let otherBefore = try #require(model.review.last)
        model.customize(.init(destinations: ["codex"], recipients: ["reviewer"], conversationID: "next"),
                        item: before.item)
        let after = try #require(model.review.first)
        #expect(after.item.replacementNotice(after.choice, project: model.projectID)?.contains("replaces") == true)
        #expect(after.item.replacementNotice(after.choice, project: model.projectID)?.contains("prior") == true)
        #expect(model.review.last?.choice == otherBefore.choice)
        #expect(after.choice.conversationID == "next")
    }

    @Test func libraryComposerDiscoversOnlyTheRequestedConnectedProviderOncePerInventory() async throws {
        let empty = try libraryScan([])
        let populated = ExtensionSettingsPeer.Response.catalog(
            #"{"items":[],"warnings":[],"native_observed_at":{"codex":123}}"#)
        let peer = ExtensionSettingsPeer([empty, .saved, populated, .saved, populated], discoveryAccount: "fixture")
        let host = await peer.connect()
        let target = try #require(ExtensionSettings.current(host))
        let cached = try await LibraryCatalog.read(host: host, target: target, projectID: "project")
        _ = try await cached.discoverIfMissing(host: host, target: target, projectID: "project", provider: "claude")
        #expect(await peer.kinds == ["library_list"])
        let refreshed = try await cached.discoverIfMissing(host: host, target: target, projectID: "project", provider: "codex")
        #expect(refreshed.nativeObservedAt?["codex"] == 123)
        _ = try await refreshed.discoverIfMissing(host: host, target: target, projectID: "project", provider: "codex")
        #expect(await peer.kinds == ["library_list", "discovery", "library_list"])
        _ = try await refreshed.discoverIfMissing(host: host, target: target, projectID: "project",
                                                   provider: "codex", force: true)
        #expect(await peer.kinds == ["library_list", "discovery", "library_list", "discovery", "library_list"])
        let calls = await peer.calls
        for index in [1, 3] {
            let action = try #require(JSONSerialization.jsonObject(with: calls[index]) as? [String: Any])
            #expect(action["installed_only"] as? Bool == true)
        }
    }
}

extension ExtensionSettingsTests {
    @Test func libraryProviderFilterRetainsBlockedFilesAndSeparatesConfigurationFromSignIn() async throws {
        var invalid = libraryRow("broken", kind: "mcp", imported: true, enabled: true)
        invalid["authentication"] = "Check the server restrictions."
        invalid["alternate_sources"] = ["claude"]
        invalid["alternate_plugins"] = ["calendar"]
        let peer = ExtensionSettingsPeer([try libraryScan([
            invalid, libraryRow("needs-fix", blocked: "Fix the link."), libraryRow("other", source: "cursor")
        ])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let server = try #require(model.visible.first)
        #expect(server.status == "Needs changes")
        #expect(server.authenticationState == .unknown)
        model.source = "claude"
        model.filters = LibraryFilters(origin: .plugin)
        model.query = "calendar"
        #expect(model.visible.map(\.name) == ["broken"])
        model.query = ""
        model.source = ""
        model.filters = LibraryFilters(provider: "codex", compatibility: .blocked)
        #expect(model.visible.map(\.name) == ["needs-fix"])
    }
}

extension ExtensionSettingsTests {
    @Test func libraryLargeMarketplaceIsSearchableAcrossPagesAndDoesNotHideAssignedTools() async throws {
        var replies: [ExtensionSettingsPeer.Response] = []
        for page in 0..<74 {
            var rows: [[String: Any]] = []
            for offset in 0..<50 {
                var row = nativeLibraryRow("market-\(page * 50 + offset)")
                var native = try #require(row["native"] as? [String: Any])
                native["installed"] = false
                row["native"] = native
                rows.append(row)
            }
            var payload: [String: Any] = ["warnings": []]
            if page == 73 {
                rows.append(nativeLibraryRow("personal-search"))
                rows.append(nativeLibraryRow("pinned-tool", saved: true))
                rows.append(libraryRow("local-notes"))
            } else {
                payload["native_cursor"] = "offset-\(page + 1)"
            }
            payload["items"] = rows
            let data = try JSONSerialization.data(withJSONObject: payload)
            #expect(data.count < NativeFrame.byteLimit)
            replies.append(.catalog(String(decoding: data, as: UTF8.self)))
        }
        let peer = ExtensionSettingsPeer(replies)
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        await model.waitForResults()
        try #require(model.matches.rows.count == 3703)
        #expect(model.pageItems.count == LibraryResults.pageSize)
        #expect(model.pageItems.prefix(3).map(\.name) == ["pinned-tool", "personal-search", "local-notes"])
        #expect(model.matches.pages == 62)
        model.selectAll()
        #expect(model.selected.count == 3)
        #expect(model.review.allSatisfy { !$0.item.isMarketplace })
        model.page = model.matches.pages - 1
        #expect(model.pageItems.last?.name == "market-3699")
        model.query = "market-3"
        model.query = "market-3699"
        await model.waitForResults()
        #expect(model.page == 0 && model.pageItems.map(\.name) == ["market-3699"])
        #expect(model.matches.selectable.isEmpty && model.selected.count == 3)
        model.back(clear: true)
        model.query = ""
        model.filters = LibraryFilters(origin: .marketplace)
        await model.waitForResults()
        #expect(model.matches.rows.count == 3700)
        model.selectCompatible()
        #expect(model.selected.isEmpty)
        #expect(await peer.kinds.count == 74)
    }

    @Test func libraryAllowsOnlyVerifiedRemoteAccessWhenAnInstallationIsAbsent() async throws {
        var rows: [[String: Any]] = []
        for index in 0..<3 {
            var row = nativeLibraryRow("remote-\(index)", kind: "connector")
            var native = try #require(row["native"] as? [String: Any])
            native["installed"] = false
            if index > 0 { native["requires_installation"] = false }
            if index == 2 { native.removeValue(forKey: "authenticated") }
            row["native"] = native
            rows.append(row)
        }
        let peer = ExtensionSettingsPeer([try libraryScan(rows)])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        #expect(model.visible.map(\.isMarketplace) == [true, false, true])
        #expect(model.visible.map(\.status) == ["Not installed", "Available natively", "Not installed"])
        model.selectCompatible()
        #expect(model.review.map(\.item.name) == ["remote-1"])
    }

    @Test func libraryRejectsARepeatedPageCursorWithoutExposingPartialResults() async throws {
        let page = ExtensionSettingsPeer.Response.catalog(#"{"items":[],"warnings":[],"native_cursor":"cycle"}"#)
        let peer = ExtensionSettingsPeer([page, page])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        #expect(model.error != nil && model.catalog == nil)
        #expect(await peer.kinds == ["library_scan", "native_page"])
    }
}

extension ExtensionSettingsTests {
    @Test func libraryLargeSelectionWarnsWithoutPartialSelectionAndAllowsIndividualPages() async throws {
        var replies: [ExtensionSettingsPeer.Response] = []
        for page in 0..<9 {
            let rows = (0..<230).map { nativeLibraryRow("service-\(page)-\($0)") }
            var payload: [String: Any] = ["warnings": [], "items": rows]
            if page < 8 { payload["native_cursor"] = "page-\(page + 1)" }
            let data = try JSONSerialization.data(withJSONObject: payload)
            replies.append(.catalog(String(decoding: data, as: UTF8.self)))
        }
        let peer = ExtensionSettingsPeer(replies)
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        await model.waitForResults()
        model.selectCompatible()
        #expect(model.selected.isEmpty)
        #expect(model.error?.contains("2,048") == true)
        model.selectPage()
        #expect(model.selected.count == LibraryResults.pageSize && model.error == nil)
        model.page += 1
        model.selectPage()
        #expect(model.selected.count == LibraryResults.pageSize * 2)
        model.beginReview()
        #expect(model.canApply)
    }
}

extension ExtensionSettingsTests {
    @Test func libraryExplicitDirectoryUsesFullProbeOnceAndRechecksChangesWithoutScanningFilesAgain() async throws {
        func response(_ rows: [[String: Any]], full: Bool, directoryAt: Int?) throws -> ExtensionSettingsPeer.Response {
            var body: [String: Any] = [
                "items": rows, "warnings": [], "native_full_catalog": ["codex": full],
                "native_observed_at": ["codex": 2000]
            ]
            if let directoryAt { body["native_catalog_observed_at"] = ["codex": directoryAt] }
            return .catalog(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self))
        }

        let initial = try response([libraryRow("local-file"), nativeLibraryRow("existing")],
                                   full: false, directoryAt: nil)
        let complete = try response([nativeLibraryRow("existing"), nativeLibraryRow("authorized")],
                                    full: true, directoryAt: 1000)
        var cached = nativeLibraryRow("authorized")
        cached["revision"] = "revoked"
        cached["blocked"] = "Refresh the full directory to verify this integration."
        let partial = try response([cached], full: false, directoryAt: 1000)
        let peer = ExtensionSettingsPeer([initial, .saved, complete, .saved, partial], discoveryAccount: "fixture")
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host, project: "fixture")
        #expect(model.catalog?.directoryStatus(provider: "codex") == "Installed and authorized tools")
        model.selectAll()
        await model.discover(host: host, force: true, provider: "codex", full: true)
        #expect(model.visible.map(\.name) == ["local-file", "existing", "authorized"])
        #expect(model.catalog?.directoryStatus(provider: "codex").hasPrefix("Full directory") == true)
        #expect(model.selected.count == 2)
        model.selectAll()
        await model.discover(host: host, force: true)
        #expect(model.catalog?.directoryStatus(provider: "codex").hasPrefix("Cached directory") == true)
        #expect(model.visible.map(\.name) == ["local-file", "authorized"])
        #expect(model.visible.last?.compatible.isEmpty == true)
        #expect(model.visible.last?.status == "Needs verification")
        #expect(model.review.map(\.item.name) == ["local-file"])
        #expect(model.discoveryNotice?.contains("access changed") == true)
        #expect(await peer.kinds == ["library_scan", "discovery", "library_list", "discovery", "library_list"])
        let calls = await peer.calls
        let full = try #require(JSONSerialization.jsonObject(with: calls[1]) as? [String: Any])
        let quick = try #require(JSONSerialization.jsonObject(with: calls[3]) as? [String: Any])
        #expect(full["installed_only"] == nil)
        #expect(quick["installed_only"] as? Bool == true)
        #expect(try extensionAction(calls[2])["project_id"] as? String == "fixture")
    }

    @Test func libraryAndComposerShareOneInFlightInstalledDiscovery() async throws {
        let began = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let peer = ExtensionSettingsPeer([.heldDiscovery(began.continuation, resume.stream)], discoveryAccount: "fixture")
        let host = await peer.connect()
        let target = try #require(ExtensionSettings.current(host))
        let library = Task {
            try await host.toolDiscovery.refresh(host: host, target: target, provider: "codex", account: "fixture")
        }
        for await _ in began.stream { break }
        Task { @MainActor in resume.continuation.finish() }
        let composer = try await host.toolDiscovery.refresh(host: host, target: target, provider: "codex", account: "fixture")
        let receipt = try await library.value
        #expect(receipt.id == composer.id)
        #expect(await peer.kinds == ["discovery"])
    }
}
