import ScrollChrome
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

    @Test func libraryFilterListFitsBelowTheToolbarAtShortHeights() {
        // The short Library pane has 534 pt below its page heading and a
        // 36 pt search row. Include the native panel chrome in the budget.
        for available: CGFloat in [534 - 36, 428 - 36, 342 - 48] {
            let list = ToolFilterSizing.listHeight(spaceBelow: available)
            #expect(list >= 112)
            #expect(list + ToolFilterSizing.header + 40 <= available)
        }
        #expect(ToolFilterSizing.listHeight(spaceBelow: 900) == 472)
        #expect(ToolFilterSizing.listHeight(spaceBelow: nil) == 472)
    }

    @Test func librarySearchStaysInPlaceWhenARefreshFailsAndRecovers() async throws {
        let scan = try libraryScan([libraryRow("draft-notes")])
        let peer = ExtensionSettingsPeer([scan, .rejected, scan])
        let host = await peer.connect()
        let domain = "LibraryRefreshSearch." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: host.home)
        }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = LibraryModel()
        model.query = "notes"
        let view = HostedView(LibrarySettings(workspace: workspace, model: model)
            .environment(\.accessibilityEnabled, true).buttonStyle(AstraButtonStyle())
            .padding(16).astraPanel().defaultAppStorage(defaults), width: 840, height: 640)
        defer { view.close() }
        func field() -> NSTextField? { view.views(NSTextField.self).first(where: \.isEditable) }
        try await view.wait(for: "loaded search") { model.current(host) && field()?.stringValue == "notes" }
        let search = try #require(field())
        try #require(view.window.makeFirstResponder(search))
        let editor = try #require(search.currentEditor() as? NSTextView)
        let range = NSRange(location: 3, length: 0)
        // Focus installs the field editor before SwiftUI necessarily commits
        // its font metrics. Measure the finished native layout before scanning.
        try await view.wait(for: "focused search field layout") {
            view.host.layoutSubtreeIfNeeded()
            return search.font?.familyName == "Montserrat" &&
                search.bounds.height == search.fittingSize.height && editor.font == search.font
        }
        editor.setSelectedRange(range)
        let initial = search.convert(search.bounds, to: view.host)
        func checkEditor() {
            #expect(field() === search && view.window.firstResponder === editor)
            #expect(search.convert(search.bounds, to: view.host) == initial)
            #expect(editor.string == "notes" && editor.selectedRange() == range)
        }

        await model.scan(host: host)
        try await view.wait(for: "actionable refresh failure") {
            model.error != nil && view.widgetElements().contains {
                $0.id == "library-retry" && $0.isEnabled && $0.label == "Retry"
            }
        }
        checkEditor()
        await model.scan(host: host)
        try await view.wait(for: "recovered search and no manual refresh") {
            model.current(host) && model.error == nil &&
                !view.widgetElements().contains { ["library-scan", "library-retry"].contains($0.id) }
        }
        checkEditor()
        editor.insertText("ic", replacementRange: editor.selectedRange())
        try await view.wait(for: "typing at the original caret") { model.query == "notices" }
        #expect(await peer.kinds == ["library_scan", "library_scan", "library_scan"])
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
            .padding(16).font(.astra(size: 14)).astraPanel().defaultAppStorage(defaults),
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
        // Search is editable immediately, including during the first scan.
        try await view.wait(for: "complete search and initial catalog") {
            model.query == "project-api" && model.current(host) && !model.searching
        }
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
                .padding(16).font(.astra(size: 14)).astraPanel().tint(.primary).defaultAppStorage(defaults),
                width: CGFloat(width), height: 680)
            defer { view.close() }
            view.window.appearance = NSAppearance(named: .darkAqua)
            try await view.wait(for: "new local server") { model.visible.count == 1 }
            model.customize(.init(destinations: ["codex", "cursor"], recipients: Set(LibraryAudience.roles.dropLast())))
            let candidate = try #require(model.visible.first)
            model.beginReview(of: candidate)
            #expect(model.canApply && model.startup.isEmpty)
            try await captureSheetLayout(view.host, name: "library-command-review-\(width)")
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
        #expect(!model.reviewing && model.selected.keys.sorted() == [item.id])
        #expect(model.approvals.isEmpty && model.startup.isEmpty)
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
        let dismissed = await model.remove(host: host)
        #expect(dismissed == copy.id)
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
        #expect(model.issue != nil && model.reviewing && !model.canApply)
        #expect(Set(model.conflicts.keys) == ["codexsame", "sharedsame"])
        await model.apply(host: host)
        #expect(await peer.kinds == ["library_scan"])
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

    @Test func libraryKeepsIntentAndReviewsOnlyUnchangedSelectionsOnRescan() async throws {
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
        #expect(model.selected.count == 2 && model.approvals.isEmpty && model.reviewing)
        #expect(model.review.count == 1 && model.held["codexskill"] != nil)
        #expect(model.review.first?.choice.providers == ["cursor"])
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
            #expect(model.catalog != nil && model.target == nil && !model.reviewing)
            #expect(model.held.count == 1 && !model.canApply)
            #expect(model.review.isEmpty && model.approvals.isEmpty)
        }
        await model.scan(host: host)
        #expect(model.error?.contains("fixture-secret") == false)
        #expect(model.catalog?.items.count == 2 && model.target == nil)
        #expect(model.held.count == 1 && !model.canApply)
        #expect(await peer.kinds == ["library_scan", "library_apply", "library_scan", "library_apply", "library_scan"])
    }
}

extension ExtensionSettingsTests {
    @Test func libraryReviewMenusPreserveDistinctToolAccessUntilReset() async throws {
        struct Review: View {
            let settings: LibrarySettings
            var body: some View { settings.review }
        }
        let peer = ExtensionSettingsPeer([try libraryScan([libraryRow("first"), libraryRow("second")])])
        let host = await peer.connect()
        let domain = "LibraryReview." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: host.home)
        }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectCompatible()
        let first = try #require(model.visible.first { $0.name == "first" })
        let second = try #require(model.visible.first { $0.name == "second" })
        model.customize(.init(destinations: ["codex"], recipients: ["reviewer"]), item: first)
        model.customize(.init(destinations: ["claude"], recipients: ["researcher"]), item: second)
        model.beginReview()
        let view = HostedView(Review(settings: LibrarySettings(workspace: workspace, model: model))
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults).astraPanel(), width: 460, height: 620)
        defer { view.close() }
        func summary(_ id: String) -> String? { view.widgetElements().first { $0.id == id }?.value }
        let destinations = "library-destinations", roles = "library-roles"
        try await view.wait(for: "mixed tool choices") { summary(destinations) == "Mixed" && summary(roles) == "Mixed" }
        try await view.selectAstraMenu(destinations, option: "Claude Code")
        #expect(model.selected[first.id]?.destinations == ["codex", "claude"])
        #expect(model.selected[second.id]?.destinations == ["claude"])
        #expect(model.selected[first.id]?.recipients == ["reviewer"])
        #expect(model.selected[second.id]?.recipients == ["researcher"])
        try await view.selectAstraMenu(destinations, option: "All compatible")
        try await view.wait(for: "restored providers") { summary(destinations) == "All compatible" && summary(roles) == "Mixed" }
        try await view.selectAstraMenu(roles, option: "All roles")
        try await view.wait(for: "restored roles") { summary(roles) == "All roles" }
        try await view.selectAstraMenu(roles, option: "Reviewer")
        #expect(model.selected.count == 2)
        for audience in model.selected.values {
            #expect(audience.destinations == Set(LibraryAudience.providers))
            #expect(audience.recipients == Set(LibraryAudience.roles).subtracting(["reviewer"]))
        }
        try await view.selectAstraMenu(destinations, option: "Claude Code")
        try await view.wait(for: "six reviewed roles including individual threads") {
            view.widgetElements().contains { $0.label == "Codex, Cursor Agent · 6 roles" }
        }
        let shared = try #require(model.commonAccess)
        #expect(LibraryAudience.names(shared.roles) ==
                "Main chat, Coordinator, Sub-orchestrator, Researcher, Implementer, Individual threads")
        #expect(await peer.kinds == ["library_scan"])
    }

    @Test func libraryReenablingOldAllRolesKeepsTheOriginalRecipients() async throws {
        let legacy = ["orchestrator", "coordinator", "sub-orchestrator", "researcher", "implementer", "reviewer"]
        var server = libraryRow("archive", source: "cursor", kind: "mcp", imported: true)
        server["roles"] = legacy
        server["providers"] = ["codex", "cursor"]
        let peer = ExtensionSettingsPeer([try libraryScan([server])])
        let host = await peer.connect()
        defer { try? FileManager.default.removeItem(at: host.home) }
        let model = LibraryModel()
        await model.scan(host: host)
        model.beginReview(of: try #require(model.visible.first))
        let choice = try #require(model.review.first?.choice)
        #expect(choice.enabled && choice.roles == legacy)
        #expect(choice.accessSummary == "Codex, Cursor Agent · 6 roles")
        #expect(LibraryAudience.names(choice.roles) ==
                "Main chat, Coordinator, Sub-orchestrator, Researcher, Implementer, Reviewer")
        #expect(await peer.kinds == ["library_scan"])
    }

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
        let ids = ["library-destinations-" + item.name, "library-roles-" + item.name]
        func visibleControls() -> [HostedWidgetElement] {
            view.widgetElements().filter { ids.contains($0.id) }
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
        try await view.wait(for: "individual access controls") { visibleControls().map(\.label).sorted() == menus }
        let controls = visibleControls()
        #expect(controls.count == menus.count)
        #expect(view.views(NSPopUpButton.self).isEmpty)
        let bounds = view.window.convertToScreen(view.host.convert(view.host.bounds, to: nil))
        for control in controls {
            #expect(control.role == .button && control.isEnabled)
            let frame = try #require(control.frame)
            #expect(!frame.isEmpty && bounds.contains(frame))
            let center = CGPoint(x: frame.midX, y: frame.midY)
            let hit = view.host.accessibilityHitTest(center) as AnyObject
            #expect(hit.accessibilityRole?() == .button)
            #expect(hit.isAccessibilityEnabled?() == true)
            #expect(hit.accessibilityIdentifier?() == control.id)
            #expect(hit.accessibilityLabel?() == control.label)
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
                .padding(16).font(.astra(size: 14)).astraPanel().tint(.primary).defaultAppStorage(defaults),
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
            try await captureSheetLayout(view.host, name: "review-\(width)")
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
                              authenticated: Bool = true, selectable: Bool = false) -> [String: Any] {
    var row = libraryRow(name, kind: kind, imported: saved, enabled: saved)
    row["native"] = ["provider": "codex", "authenticated": authenticated, "enabled": true,
                     "accessible": true, "installed": true, "selectable": selectable, "restricted": false,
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
        #expect(await model.remove(host: host) == nil)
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
        #expect(await model.remove(host: host) == nil)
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
    @Test func libraryPageLabelUsesSingularOnlyForOneTotalResult() {
        #expect(LibraryResults().pageLabel(0) == "0 results")
        #expect(LibraryResults(rows: [0]).pageLabel(0) == "1 result")
        #expect(LibraryResults(rows: [0, 1]).pageLabel(0) == "1–2 of 2 results")
        let paged = LibraryResults(rows: Array(0...LibraryResults.pageSize))
        #expect(paged.pageLabel(0) == "1–60 of 61 results")
        #expect(paged.pageLabel(1) == "61–61 of 61 results")
    }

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
            let rows = (0..<230).map { nativeLibraryRow("service-\(page)-\($0)", selectable: true) }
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
        #expect(model.selected.count == 3 && model.held.count == 2)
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

extension ExtensionSettingsTests {
    @Test func libraryLargeReviewSurvivesUnavailableSourceAndReconnection() async throws {
        var rows = (0..<90).map { libraryRow("entry-\($0)") }
        rows[3]["kind"] = "mcp"
        rows[3]["source_values"] = true
        let original = try libraryScan(rows)
        rows[3]["revision"] = "changed"
        rows.remove(at: 12)
        let updated = try libraryScan(rows)
        let peer = ExtensionSettingsPeer([original, updated, .saved, updated])
        let host = await peer.connect()
        let model = host.toolDiscovery.library
        await model.scan(host: host, project: "fixture")
        model.source = "codex"
        model.query = "entry-"
        model.filters.provider = "codex"
        model.selectAll()
        model.customize(.init(destinations: ["codex"], recipients: ["reviewer"]))
        model.movePage(1)
        let anchor = try #require(model.pageItems.last)
        model.anchor = anchor.id
        model.toggleDetails(anchor)
        model.accessExpanded.insert(anchor.id)
        model.beginReview()
        model.reviewAnchor = anchor.id
        model.approvals.insert("codexentry-3")
        #expect(model.canApply)
        await peer.advance(readOnly: true)
        await host.refresh()
        await model.scan(host: host, project: model.projectID)
        #expect(model.catalog?.items.count == 90 && model.selected.count == 90)
        #expect(model.reviewing && !model.canApply && model.approvals.isEmpty)
        model.customize(.init(destinations: ["cursor"], recipients: ["implementer"]), item: anchor)
        await model.apply(host: host)
        #expect(await peer.kinds == ["library_scan"])
        await peer.advance()
        await host.refresh()
        await model.scan(host: host, project: model.projectID)
        #expect(model.selected.count == 90 && model.reviewing && model.review.count == 88)
        #expect(model.review.last?.choice.providers == ["cursor"])
        #expect(model.review.last?.choice.roles == ["implementer"])
        #expect(model.held["codexentry-3"]?.reason.contains("configuration") == true)
        #expect(model.held["codexentry-12"]?.reason.contains("inventory") == true)
        #expect(model.projectID == "fixture" && model.query == "entry-" && model.source == "codex")
        #expect(model.filters.provider == "codex" && model.page == 1 && model.anchor == anchor.id)
        #expect(model.expanded.contains(anchor.id) && model.accessExpanded.contains(anchor.id))
        #expect(model.reviewAnchor == anchor.id && model.canApply)
        await model.apply(host: host)
        let calls = await peer.calls
        let choices = try #require(try extensionAction(calls[2])["choices"] as? [[String: Any]])
        let sent = Set(choices.compactMap { $0["id"] as? String })
        #expect(sent.count == 88 && !sent.contains("codexentry-3") && !sent.contains("codexentry-12"))
        #expect(model.selected.count == 2 && model.held.count == 2)
        model.includeForReview("codexentry-3")
        model.beginReview()
        #expect(model.review.count == 1 && !model.canApply && model.pendingApproval?.id == "codexentry-3")
        #expect(model.review.first?.choice.revision == "changed" && model.review.first?.choice.roles == ["reviewer"])
    }

    @Test func libraryDiscoveryPublishesHealthyResultsWithoutClosingReview() async throws {
        let began = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let local = libraryRow("local-tool")
        let available = nativeLibraryRow("remote")
        let peer = ExtensionSettingsPeer([
            try libraryScan([local]), .heldDiscovery(began.continuation, resume.stream),
            .catalog(#"{"native_discovery":{"codex":"slow"},"native_revision":"partial"}"#),
            try libraryScan([available]), try libraryScan([available])
        ], discoveryAccount: "fixture")
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let discovery = Task { await model.discover(host: host, force: true) }
        for await _ in began.stream { break }
        defer { resume.continuation.finish() }
        model.selectAll()
        model.beginReview()
        #expect(model.canApply && model.refreshing && model.review.count == 1)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.visible.count < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.visible.map(\.name) == ["local-tool", "remote"])
        #expect(model.statuses["codex"] == "slow" && model.refreshing)
        #expect(model.canApply && model.review.count == 1)
        resume.continuation.finish()
        await discovery.value
        #expect(!model.refreshing && model.canApply)
        #expect(await peer.kinds == ["library_scan", "discovery", "native_progress", "library_list", "library_list"])
    }

    @Test func libraryAgentAccessAndImportLimitsRemainIndependent() async throws {
        var file = libraryRow("linked", kind: "mcp", blocked: "Provider restrictions")
        file["plugin"] = "Example plugin"
        file["id"] = "file"
        file["native_hint"] = "codexlinked"
        var native = nativeLibraryRow("linked", kind: "mcp")
        native["origin"] = "organization"
        native["effective"] = ["available": ["main"], "restricted": ["child"]]
        var preview = nativeLibraryRow("unverified", kind: "mcp")
        var fields = try #require(preview["native"] as? [String: Any])
        fields["preview"] = true
        preview["native"] = fields
        let peer = ExtensionSettingsPeer([try libraryScan([file, native, preview])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let local = try #require(model.item(id: "file"))
        let remote = try #require(model.nativeMatch(for: local))
        let root = try #require(host.snapshot?.main)
        let child = try #require(host.snapshot?.agents.first { $0.id == "child" })
        #expect(local.status == "Provider plugin" && local.compatible.isEmpty && !local.canUse(in: root))
        #expect(remote.status == "Available natively" && remote.management.contains("organization"))
        #expect(remote.canUse(in: root) && !remote.canUse(in: child))
        #expect(remote.accessStatus(for: child) == "restricted")
        let provisional = try #require(model.item(id: "codexunverified"))
        #expect(provisional.status == "Discovering…" && provisional.compatible.isEmpty && !provisional.canUse(in: root))
        model.selectAll()
        #expect(model.review.map(\.item.id) == [remote.id])
    }

    @Test func libraryStaleInventoryNeverSendsCachedConsent() async throws {
        var file = libraryRow("server", kind: "mcp", environment: ["VARIABLE"])
        let original = try libraryScan([file])
        file["environment"] = ["NEW_VARIABLE"]
        let peer = ExtensionSettingsPeer([original, try libraryScan([file])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectAll()
        model.beginReview()
        model.approvals.insert("codexserver")
        #expect(model.canApply && model.current(host))
        await peer.inventoryChanged(application: 2)
        await host.refresh()
        #expect(!model.current(host))
        await model.apply(host: host)
        await model.scan(host: host)
        #expect(model.held["codexserver"] != nil && model.approvals.isEmpty && !model.canApply)
        model.includeForReview("codexserver")
        #expect(model.pendingApproval?.environment == ["NEW_VARIABLE"])
        #expect(await peer.kinds == ["library_scan", "library_scan"])
    }
}

extension ExtensionSettingsTests {
    @Test func libraryAuthoritativeListReplacesSavedRowsAndClearsStaleWarnings() async throws {
        let a = libraryRow("removed", imported: true, enabled: true)
        var b = libraryRow("edited", imported: true, enabled: true)
        let candidate = libraryRow("independent")
        let body: [String: Any] = [
            "items": [a, b, candidate], "warnings": ["Check local file", "Unavailable provider"], "file_warning_count": 1,
            "native_discovery": ["codex": "partial"], "native_full_catalog": ["codex": true],
            "native_catalog_observed_at": ["codex": 42]
        ]
        let first = ExtensionSettingsPeer.Response.catalog(
            String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self))
        b["revision"] = "edited"
        let c = libraryRow("added", imported: true, enabled: true)
        let peer = ExtensionSettingsPeer([first, try libraryScan([b, c])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        #expect(model.catalog?.directoryStatus(provider: "codex").hasPrefix("Partial") == true)
        model.selectAll()
        model.beginReview()
        await peer.inventoryChanged(native: 3)
        await host.refresh()
        #expect(!model.current(host))
        await model.refreshNative(host: host)
        #expect(model.current(host))
        #expect(model.visible.map(\.name) == ["edited", "added", "independent"])
        #expect(model.catalog?.warnings == ["Check local file"])
        #expect(Set(model.held.keys) == Set(["codexedited", "codexremoved"]))
        #expect(model.review.map(\.item.id) == ["codexindependent"])
        #expect(await peer.kinds == ["library_scan", "library_list"])
    }

    @Test func libraryProjectDraftRestoresIntentButNeverConsent() async throws {
        var rows = (0..<35).map { libraryRow("saved-\($0)") }
        rows[0]["source_values"] = true
        rows[0]["kind"] = "mcp"
        let scan = try libraryScan(rows)
        let peer = ExtensionSettingsPeer([scan, scan, scan, scan])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.query = "saved-"
        model.source = "codex"
        model.filters.provider = "claude"
        model.selectCompatible()
        model.customize(.init(destinations: ["claude"], recipients: ["reviewer"]))
        let first = try #require(model.visible.first)
        model.toggleDetails(first)
        model.anchor = first.id
        model.beginReview()
        model.approvals.insert(first.id)
        #expect(model.canApply)
        await model.scan(host: host, project: "fixture")
        #expect(model.selected.isEmpty && model.query.isEmpty && model.approvals.isEmpty)
        model.query = "saved-34"
        model.selectCompatible()
        await model.scan(host: host)
        #expect(model.selected.count == 35 && model.reviewing && model.held.isEmpty)
        #expect(model.query == "saved-" && model.source == "codex" && model.filters.provider == "claude")
        #expect(model.commonAccess?.providers == ["claude"] && model.commonAccess?.roles == ["reviewer"])
        #expect(model.expanded.contains(first.id) && model.anchor == first.id)
        #expect(!model.canApply && model.approvals.isEmpty && model.pendingApproval?.id == first.id)
        await model.scan(host: host, project: "fixture")
        #expect(model.query == "saved-34" && model.selected.count == 1 && !model.reviewing)
        #expect(model.review.first?.item.name == "saved-34")
    }

    @Test func libraryStaleScanRetriesAndReconcilesWorkerOnlyChanges() async throws {
        let began = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        var row = nativeLibraryRow()
        row["effective"] = ["available": ["main"]]
        let initial = try libraryScan([row])
        row["effective"] = ["available": ["main", "child"]]
        let peer = ExtensionSettingsPeer([initial, .heldStale(began.continuation, resume.stream),
                                          initial, try libraryScan([row])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectAll()
        model.beginReview()
        let scan = Task { await model.scan(host: host) }
        for await _ in began.stream { break }
        await peer.inventoryChanged(native: 1)
        await host.refresh()
        await model.refreshNative(host: host)
        #expect(model.reviewing && model.scanning && !model.canApply)
        resume.continuation.finish()
        await scan.value
        #expect(model.current(host) && model.canApply && model.error == nil)
        let version = LibraryVersion(host)
        await peer.changeRole("reviewer")
        await host.refresh()
        #expect(LibraryVersion(host) != version && !model.current(host))
        await model.refreshNative(host: host)
        #expect(model.current(host) && model.canApply)
        #expect(model.review.first?.item.effective?["available"] == ["main", "child"])
        #expect(await peer.kinds == ["library_scan", "library_scan", "library_scan", "library_list"])
    }

    @Test func libraryColdRestartRestoresOnlyIdenticalVerifiedNativeRows() async throws {
        var rows = (0..<32).map { nativeLibraryRow("native-\($0)") }
        let initial = try libraryScan(rows)
        rows[0]["revision"] = "changed"
        let peer = ExtensionSettingsPeer([initial, try libraryScan([]), try libraryScan(rows)], discoveryAccount: "fixture")
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectAll()
        model.beginReview()
        await peer.advance()
        await host.refresh()
        await model.scan(host: host)
        #expect(model.held.count == 32 && model.review.isEmpty && model.reviewing && !model.canApply)
        await model.refreshNative(host: host)
        #expect(model.review.count == 31 && model.selected.count == 32 && model.canApply)
        #expect(model.held.count == 1 && model.held["codexnative-0"]?.reason.contains("configuration") == true)
    }

    @Test(arguments: [false, true])
    func librarySavedOnlyRulesWaitForVerifiedBulkReview(accountless: Bool) async throws {
        var rows = (0..<36).map { nativeLibraryRow("rule-\($0)", saved: true) }
        let original = try libraryScan(rows)
        let pending = try libraryScan(rows.map { row in
            var rule = row
            rule["saved_only"] = true
            rule["enabled"] = false
            rule["blocked"] = "Refresh provider access."
            rule["native"] = ["provider": "codex", "selectable": false, "restricted": false, "partial": true] as [String: Any]
            return rule
        })
        rows[0]["revision"] = "new"
        rows[1]["project_id"] = "another"
        rows[2]["blocked"] = "Access revoked"
        rows[3]["roles"] = ["implementer"]
        let peer = ExtensionSettingsPeer([original, pending, pending, pending, try libraryScan(rows), pending, original],
                                         discoveryAccount: "original")
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectAll()
        model.customize(.init(destinations: ["codex"], recipients: ["researcher"]))
        model.beginReview()
        try #require(model.review.count == rows.count && model.canApply)
        await peer.advance()
        if accountless { await peer.switchAccount(nil) }
        await host.refresh()
        await model.scan(host: host)
        #expect(model.reviewing && !model.canApply && model.held.count == rows.count)
        if accountless {
            await peer.switchAccount("original")
            await host.refresh()
        }
        await model.scan(host: host)
        await model.refreshNative(host: host)
        #expect(model.review.isEmpty && !model.canApply && model.held.count == rows.count)
        #expect(model.held.values.allSatisfy { $0.interrupted && $0.original.active })
        await model.apply(host: host)
        await model.refreshNative(host: host)
        #expect(model.selected.count == rows.count && model.review.count == 32 && model.canApply)
        #expect(model.commonAccess?.roles == ["researcher"])
        #expect(Set(model.held.keys) == Set((0..<4).map { "codexrule-\($0)" }))
        #expect(model.held.values.allSatisfy { !$0.interrupted })
        await model.refreshNative(host: host)
        #expect(model.review.isEmpty && !model.canApply)
        await peer.switchAccount("replacement")
        await host.refresh()
        await model.scan(host: host)
        #expect(model.selected.isEmpty && model.held.isEmpty && !model.reviewing && !model.canApply)
        #expect(await peer.kinds == ["library_scan", "library_scan", "library_scan", "library_list",
                                     "library_list", "library_list", "library_scan"])
    }

    @Test func libraryLiveObservationDoesNotGrantOrRevokeAssignment() throws {
        let agent = ChatFixture.agent(provider: "claude")
        func tool(_ status: String, live: Bool, kind: String = "tool") throws -> Multplx.LibraryItem {
            var row = nativeLibraryRow("directory", kind: kind)
            row["source"] = "claude"
            row["native"] = ["provider": "claude", "installed": true, "enabled": true, "authenticated": true,
                             "accessible": true, "selectable": true, "restricted": false, "partial": false] as [String: Any]
            row["effective"] = [status: [agent.id]]
            row["live_chats"] = live ? [agent.id] : []
            return try JSONDecoder().decode(Multplx.LibraryItem.self, from: JSONSerialization.data(withJSONObject: row))
        }
        for live in [false, true] {
            let child = try tool("assigned", live: live)
            #expect(child.liveChats?.contains(agent.id) == live)
            #expect(child.canUse(in: agent) && child.status == "Assigned through provider")
            #expect(ComposerChoice.choices([child], legacy: [], for: agent).first?.enabled == true)
            let parent = try tool("limited", live: live, kind: "mcp")
            #expect(!parent.canUse(in: agent) && parent.status == "Selected tools only")
            for reason in ["needs_assignment", "restricted", "unknown", "ambiguous"] {
                let blocked = try tool(reason, live: live)
                #expect(!blocked.canUse(in: agent))
                #expect(ComposerChoice.choices([blocked], legacy: [], for: agent).first?.enabled == false)
            }
        }
    }
}

extension ExtensionSettingsTests {
    @Test func librarySameNameNeverSharesAuthorityOrResolvesAnAmbiguousProvider() async throws {
        let first = nativeLibraryRow("lookup", kind: "mcp")
        var second = first
        second["id"] = "another-server"
        var candidate = libraryRow("lookup", kind: "mcp", blocked: "Only in original plugin")
        candidate["plugin"] = "Local"
        candidate["id"] = "file"
        candidate["native_hint"] = "codexlookup"
        let peer = ExtensionSettingsPeer([try libraryScan([candidate, first, second])])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        let file = try #require(model.item(id: "file"))
        #expect(model.nativeMatch(for: file) == nil)
        let agent = try #require(host.snapshot?.main)
        let choices = ComposerChoice.choices(model.visible, legacy: [], for: agent)
        #expect(choices.count == 2 && choices.allSatisfy { !$0.enabled })
        model.selectAll()
        #expect(Set(model.selected.keys) == Set(["codexlookup", "another-server"]))
    }

    @Test func libraryIdleCheckUsesProgressTokenAndOnlyReadsChangedEvidence() async throws {
        let initial = ExtensionSettingsPeer.Response.catalog(#"{"items":[],"warnings":[],"native_revision":"v1"}"#)
        let same = ExtensionSettingsPeer.Response.catalog(#"{"native_discovery":{},"native_revision":"v1"}"#)
        let changed = ExtensionSettingsPeer.Response.catalog(#"{"native_discovery":{},"native_revision":"v2"}"#)
        let fresh = ExtensionSettingsPeer.Response.catalog(#"{"items":[],"warnings":[],"native_revision":"v2"}"#)
        let peer = ExtensionSettingsPeer([initial, same, changed, fresh])
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        await model.checkForChanges(host: host)
        #expect(await peer.kinds == ["library_scan", "native_progress"])
        await model.checkForChanges(host: host)
        #expect(model.catalog?.nativeRevision == "v2")
        #expect(await peer.kinds == ["library_scan", "native_progress", "native_progress", "library_list"])
    }
}

extension ExtensionSettingsTests {
    @Test(arguments: ["original", "replacement"])
    func libraryReverificationRetainsTheOriginalBindingAcrossAccountlessScans(returning: String) async throws {
        var rows = (0..<32).map { nativeLibraryRow("saved-\($0)") }
        let original = try libraryScan(rows)
        rows[0]["revision"] = "changed"
        let peer = ExtensionSettingsPeer([original, try libraryScan([]), original, try libraryScan(rows)],
                                         discoveryAccount: "original")
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectAll()
        model.customize(.init(destinations: ["codex"], recipients: ["reviewer"]))
        model.beginReview()
        #expect(model.canApply)
        await peer.switchAccount(nil)
        await host.refresh()
        #expect(host.snapshot?.providers.first?.state == "connecting")
        #expect(host.snapshot?.providers.first?.account == nil)
        await model.scan(host: host)
        #expect(model.current(host) && model.reviewing && model.held.count == rows.count)
        #expect(model.review.isEmpty && !model.canApply)
        // Even a cached copy with the same ID must wait for account verification.
        await model.scan(host: host)
        model.includeForReview("codexsaved-1")
        #expect(model.current(host) && model.held.count == rows.count && !model.canApply)
        await model.apply(host: host)
        await peer.switchAccount(returning)
        await host.refresh()
        await model.scan(host: host)
        if returning == "original" {
            #expect(model.selected.count == rows.count && model.review.count == rows.count - 1)
            #expect(model.reviewing && model.canApply && model.held.count == 1)
            #expect(model.commonAccess?.roles == ["reviewer"])
            #expect(model.held["codexsaved-0"]?.reason.contains("configuration") == true)
        } else {
            #expect(model.selected.isEmpty && model.held.isEmpty && !model.reviewing)
            #expect(model.review.isEmpty && !model.canApply)
        }
        #expect(await peer.kinds == Array(repeating: "library_scan", count: 4))
    }

    @Test func libraryReverificationDoesNotRestoreCredentialApproval() async throws {
        let service = libraryRow("service", kind: "mcp", environment: ["INPUT"])
        let scan = try libraryScan([service])
        let peer = ExtensionSettingsPeer([scan, scan, scan], discoveryAccount: "original")
        let host = await peer.connect()
        let model = LibraryModel()
        await model.scan(host: host)
        model.selectAll()
        model.beginReview()
        model.approvals.insert("codexservice")
        #expect(model.canApply)
        await peer.switchAccount(nil)
        await host.refresh()
        await model.scan(host: host)
        #expect(model.held.count == 1 && model.approvals.isEmpty && !model.canApply)
        await peer.switchAccount("original")
        await host.refresh()
        await model.scan(host: host)
        #expect(model.review.count == 1 && model.held.isEmpty && model.approvals.isEmpty)
        #expect(!model.canApply && model.pendingApproval?.id == "codexservice")
    }
}

@MainActor private extension HostedView {
    // The row is now one accessible inspection button, with the live status
    // in its value. The separate checkbox is the only selection target.
    func showsLibraryStatus(_ status: String, for name: String, in elements: [HostedWidgetElement]) -> Bool {
        elements.contains { $0.id == "library-details-" + name && $0.role == .button && $0.value == status }
    }
}

extension ExtensionSettingsTests {
    @Test func libraryMountedRowsFollowAssignmentsAcrossSections() async throws {
        // Saving and removing assignments leave source IDs and revisions intact.
        let names = ["build-notes", "project-check"]
        let local = try libraryScan([libraryRow("archive", kind: "mcp")] + names.map { libraryRow($0) })
        let managed = try libraryScan(names.map { libraryRow($0, imported: true, enabled: true) })
        let provider = try libraryScan([nativeLibraryRow("extra", kind: "skill")])
        let peer = ExtensionSettingsPeer([local, provider, .saved, managed, .saved, .saved, local])
        let host = await peer.connect()
        let domain = "LibraryAssignments." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: host.home)
        }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = LibraryModel()
        let view = HostedView(LibrarySettings(workspace: workspace, model: model)
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults).astraPanel(),
            width: 820, height: 760)
        defer { view.close() }

        func shows(_ status: String, add: Bool) -> Bool {
            let elements = view.widgetElements()
            return names.allSatisfy { name in
                view.showsLibraryStatus(status, for: name, in: elements)
                    && elements.contains { $0.id == "library-select-" + name } == add
                    && elements.contains { $0.id == "library-available-" + name } != add
                    && !elements.contains { $0.id == "library-add-" + name }
            }
        }
        try await view.wait(for: "initial catalog") { model.current(host) }
        view.window.setContentSize(CGSize(width: 340, height: 760))
        func menu(_ count: String) -> HostedWidgetElement? {
            view.widgetElements().first {
                $0.id == "library-filters" && $0.role == .button && $0.label == "Filters" && $0.value == count
            }
        }
        try await view.wait(for: "compact filter menu") { menu("None") != nil && view.host.bounds.width == 340 }
        let field = view.views(NSTextField.self).first(where: \.isEditable)
        let search = try #require(field)
        let initial = search.convert(search.bounds, to: view.host)
        model.filters.origin = .files
        try await view.wait(for: "local files filter") { menu("1 active") != nil }
        #expect(model.pageItems.count == 3)
        model.filters.type = "Skill"
        await model.refreshNative(host: host)
        try await view.wait(for: "combined filters after a provider refresh") {
            menu("2 active") != nil
        }
        model.filters.compatibility = .compatible
        let longTitle = "3 active"
        try await view.wait(for: "full accessible count in compact filter button") { menu(longTitle) != nil }
        #expect(search.convert(search.bounds, to: view.host) == initial)
        let frame = try #require(menu(longTitle)?.frame)
        #expect(view.window.convertToScreen(view.host.convert(view.host.bounds, to: nil)).contains(frame))
        model.filters.compatibility = nil
        view.window.setContentSize(CGSize(width: 820, height: 760))
        #expect(model.pageItems.map(\.name) == names)
        try await view.wait(for: "available local tools") { shows("Available", add: true) }
        model.selectPage()
        model.beginReview()
        let settings = LibrarySettings(workspace: workspace, model: model)
        let review = HostedView(settings.review.environment(\.accessibilityEnabled, true).astraPanel(), width: 580, height: 610)
        defer { review.close() }
        try await review.pressWidget("Apply")
        try await view.wait(for: "enabled tools without stale Add actions") { shows("Enabled", add: false) }
        model.selectPage()
        #expect(model.selected.isEmpty)
        model.filters.activation = .assigned
        model.selectPage()
        #expect(model.selected.count == 2)
        model.removingSelection = true
        let removal = HostedView(settings.removal(model.removals).environment(\.accessibilityEnabled, true).astraPanel(),
                                 width: 580, height: 500)
        defer { removal.close() }
        try await removal.pressWidget("Remove")
        try await view.wait(for: "removal complete") { model.removals.isEmpty && !model.busy }
        model.filters.activation = nil
        try await view.wait(for: "available sources after removal") { shows("Available", add: true) }
        #expect(await peer.kinds == ["library_scan", "library_list", "library_apply", "library_scan",
                                     "library_remove", "library_remove", "library_scan"])
    }

    @Test func libraryMountedRowReflectsProviderRefreshWithoutLeavingBrowse() async throws {
        let sibling = nativeLibraryRow("draft-tool")
        let peer = ExtensionSettingsPeer([
            try libraryScan([nativeLibraryRow("lookup", authenticated: false), sibling]),
            try libraryScan([nativeLibraryRow("lookup"), sibling])
        ])
        let host = await peer.connect()
        let domain = "LibraryRefresh." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: host.home)
        }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = LibraryModel()
        let view = HostedView(LibrarySettings(workspace: workspace, model: model)
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults).astraPanel(),
            width: 820, height: 760)
        defer { view.close() }

        func shows(_ status: String, retry: Bool) -> Bool {
            let elements = view.widgetElements()
            return view.showsLibraryStatus(status, for: "lookup", in: elements)
                && elements.contains { $0.id == "library-select-lookup" && !$0.isEnabled } == retry
                && elements.contains { $0.id == "library-available-lookup" } != retry
        }
        try await view.wait(for: "authorization required") { shows("Needs sign-in", retry: true) }
        model.selectCompatible()
        let draft = model.selected
        try #require(draft.count == 1 && draft["codexdraft-tool"] != nil)
        await model.refreshNative(host: host)
        try await view.wait(for: "authorized tool without retry") { shows("Available natively", retry: false) }
        #expect(model.selected == draft && model.held.isEmpty)
        #expect(await peer.kinds == ["library_scan", "library_list"])
    }
}

extension ExtensionSettingsTests {
    @Test func librarySlowProviderKeepsPageOrderAndSelectionAcrossThousandsOfRows() async throws {
        // Simulate a full catalog followed by a reversed refresh, during
        // which a second provider drops out temporarily and then returns.
        let count = 2_100
        var previous = (0..<count).map { nativeLibraryRow("entry-\($0)", selectable: true) }
        var delayed = nativeLibraryRow("entry-delayed", selectable: true)
        delayed["id"] = "delayed"
        delayed["source"] = "claude"
        var native = try #require(delayed["native"] as? [String: Any])
        native["provider"] = "claude"
        delayed["native"] = native
        let refreshed = [nativeLibraryRow("entry-new", selectable: true)] + previous.reversed()
        previous.insert(delayed, at: 733)

        func pages(_ items: [[String: Any]], state: String) throws -> [ExtensionSettingsPeer.Response] {
            try stride(from: 0, to: items.count, by: 175).map { start in
                var frame: [String: Any] = [
                    "items": Array(items.dropFirst(start).prefix(175)), "warnings": [],
                    "native_discovery": ["claude": state, "codex": "available"]
                ]
                if start + 175 < items.count { frame["native_cursor"] = "cursor-\(start + 175)" }
                let data = try JSONSerialization.data(withJSONObject: frame)
                #expect(data.count < NativeFrame.byteLimit)
                return .catalog(String(decoding: data, as: UTF8.self))
            }
        }

        let peer = ExtensionSettingsPeer(try pages(previous, state: "connected") +
            pages(refreshed, state: "slow") + pages(refreshed + [delayed], state: "connected"))
        let host = await peer.connect()
        defer { try? FileManager.default.removeItem(at: host.home) }
        let model = host.toolDiscovery.library
        model.query = "entry-"
        model.filters = LibraryFilters(type: "App", origin: .native)
        await model.scan(host: host)
        model.movePage(12)
        let page = model.pageItems.map(\.id)
        try #require(page.contains("delayed"))
        model.anchor = "delayed"
        model.selectPage()
        model.beginReview()
        let selection = model.selected
        #expect(selection.count == LibraryResults.pageSize)
        #expect(Set(selection.keys) == Set(page))
        #expect(model.canApply)

        await model.refreshNative(host: host)
        #expect(model.catalog?.cachedIDs == ["delayed"])
        #expect(model.page == 12 && model.anchor == "delayed" && model.pageItems.map(\.id) == page)
        #expect(model.query == "entry-" && model.filters == LibraryFilters(type: "App", origin: .native))
        #expect(model.selected == selection && model.reviewing && model.canApply)
        #expect(model.review.count == page.count - 1 && !model.canReviewHeld("delayed"))
        #expect(model.review.map(\.item.id) == page.filter { $0 != "delayed" })
        #expect(model.matches.rows.count == count + 2 && model.index.positions.count == count + 2)
        #expect(model.matches.rows.last.flatMap { model.catalog?.items[$0].name } == "entry-new")

        await model.refreshNative(host: host)
        #expect(model.catalog?.cachedIDs.isEmpty == true && model.held.isEmpty)
        #expect(model.selected == selection && model.review.map(\.item.id) == page && model.canApply)
        #expect(model.pageItems.map(\.id) == page && model.anchor == "delayed" && model.page == 12)
        model.back()
        model.selectPage(false)
        #expect(model.selected.isEmpty)
        #expect(await peer.kinds.filter { $0 == "library_list" }.count == 2)
    }

    @Test func libraryAppliesOneSkillAndServerOnceAndNotifiesManagement() async throws {
        let initial = try libraryScan([libraryRow("notes"), libraryRow("files", kind: "mcp")])
        let saved = try libraryScan([libraryRow("files", kind: "mcp", imported: true, enabled: true),
                                     libraryRow("notes", imported: true, enabled: true)])
        let peer = ExtensionSettingsPeer([initial, .saved, saved])
        let host = await peer.connect()
        defer { try? FileManager.default.removeItem(at: host.home) }
        let model = host.toolDiscovery.library
        await model.scan(host: host)
        model.selectPage()
        model.beginReview()
        model.back()
        #expect(model.selected.count == 2 && host.toolDiscovery.changes == 0)
        model.beginReview()
        let first = Task { await model.apply(host: host) }
        await model.apply(host: host)
        await first.value
        #expect(host.toolDiscovery.changes == 1 && model.selected.isEmpty)
        #expect(model.pageItems.map(\.name) == ["notes", "files"])
        #expect(model.pageItems.allSatisfy { model.showsCheckmark($0) })
        model.selectPage()
        #expect(model.selected.isEmpty)
        #expect(await peer.kinds == ["library_scan", "library_apply", "library_scan"])
        let calls = await peer.calls
        let choices = try #require(try extensionAction(calls[1])["choices"] as? [[String: Any]])
        #expect(choices.compactMap { $0["id"] as? String } == ["codexnotes", "codexfiles"])
    }
}

extension ExtensionSettingsTests {
    @Test func libraryCredentialCloseReadsEditsImmediatelyAndWaitsForBusyWork() {
        let protection = LibraryDraftProtection()
        #expect(protection.requestClose())
        protection.enteringSecrets = true
        #expect(!protection.requestClose())
        #expect(protection.confirmDiscard && protection.unsaved)
        protection.confirmDiscard = false
        protection.savingSecrets = true
        #expect(!protection.requestClose())
        #expect(!protection.confirmDiscard && protection.enteringSecrets)
        protection.savingSecrets = false
        protection.enteringSecrets = false
        protection.hasClientID = true
        #expect(!protection.requestClose())
        #expect(protection.confirmDiscard && protection.hasClientID)
        protection.confirmDiscard = false
        protection.authenticating = true
        #expect(!protection.requestClose())
        #expect(!protection.confirmDiscard)
        protection.authenticating = false
        protection.hasClientID = false
        #expect(protection.requestClose())
    }

    @Test func libraryBackdropCancelsOnlyCredentialConfirmationAndPreservesDraft() async throws {
        try await checkCredentialDraft(compact: false)
    }

    @Test func libraryCompactWrappedServerRevealsCredentialsAndPreservesDraft() async throws {
        try await checkCredentialDraft(compact: true)
    }

    private func checkCredentialDraft(compact: Bool) async throws {
        var server = libraryRow("draft", kind: "mcp", imported: true, enabled: true,
                                environment: ["MULTPLX_TEST_ONLY_DRAFT"])
        server["authentication"] = "Enter a value."
        if compact {
            server["local_stdio"] = true
            server["summary"] = "Local command"
            server["detail"] = #"/fixture/commands/inventory-wrapper ["--offline"]"#
            server["source_path"] = "/fixture/config.toml"
            server["warnings"] = [
                "Only the current server definition is used. Extra metadata stays in the source profile.",
                "Working directory — /fixture/commands",
                "Share MULTPLX_TEST_ONLY_DRAFT with this server.",
                "Share the source value for MODE with this server.",
                "Trust the launcher and its dependencies. It can run other programs and fetch packages when started."
            ]
        }
        let peer = ExtensionSettingsPeer([try libraryScan([server])])
        let host = await peer.connect()
        let domain = "LibraryCredentials." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: host.home)
        }
        let workspace = Workspace(demo: false, host: host, welcomeDefaults: defaults)
        let model = host.toolDiscovery.library
        // The Settings title and spacing take 64 pt above the compact 534 pt inspection sheet.
        let view = HostedView(LibrarySettings(workspace: workspace)
            .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults).astraPanel(),
            width: compact ? 860 : 1080, height: compact ? 598 : 760)
        defer { view.close() }
        view.window.setFrameOrigin(NSPoint(x: -12_000, y: -12_000))
        try await view.wait(for: "credential fixture") { model.current(host) }
        model.revealID = "codexdraft"
        try await view.wait(for: "server details") {
            guard let sheet = view.window.attachedSheet, sheet.isVisible, let content = sheet.contentView else { return false }
            content.layoutSubtreeIfNeeded()
            return sheet.sheetParent === view.window && !content.bounds.isEmpty
        }
        let sheet = try #require(view.window.attachedSheet)
        sheet.ignoresMouseEvents = true
        sheet.alphaValue = 0
        let content = try #require(sheet.contentView)
        func button(_ id: String) -> AnyObject? { skillTestButton(id, in: content) }
        func descendant<T: NSView>(_ type: T.Type, in parent: NSView) -> T? {
            if let match = parent as? T { return match }
            for child in parent.subviews {
                if let match = descendant(type, in: child) { return match }
            }
            return nil
        }
        if compact {
            // Scroll only to the original Enter credentials action, before expanding the form.
            try await view.wait(for: "wrapped command overflows the inspection pane") {
                guard let scroll = descendant(NSScrollView.self, in: content), let document = scroll.documentView
                else { return false }
                let height = scroll.contentView.bounds.height
                return height > 0 && document.bounds.height > height
            }
            let scroll = try #require(descendant(NSScrollView.self, in: content))
            let document = try #require(scroll.documentView)
            let clip = scroll.contentView
            clip.scroll(to: CGPoint(x: 0, y: document.bounds.maxY - clip.bounds.height))
            scroll.reflectScrolledClipView(clip)
        }
        try await view.wait(for: "credential entry") { button("library-credentials-draft") != nil }
        try #require(button("library-credentials-draft")?.accessibilityPerformPress?() == true)
        try await view.wait(for: "draft field") { descendant(NSSecureTextField.self, in: content) != nil }
        let field = try #require(descendant(NSSecureTextField.self, in: content))
        let viewport = try #require(field.enclosingScrollView?.contentView)
        try await view.wait(for: "credential prompt revealed without another scroll") {
            guard let cancel = button("library-credential-cancel-draft")?.accessibilityFrame?() else { return false }
            let cancelFrame = viewport.convert(sheet.convertFromScreen(cancel), from: nil)
            let frame = field.convert(field.bounds, to: viewport)
            return !frame.isEmpty && viewport.bounds.contains(frame) &&
                !cancelFrame.isEmpty && viewport.bounds.contains(cancelFrame)
        }
        try #require(button("library-session-draft")?.isAccessibilityEnabled?() == false)
        field.stringValue = "synthetic-only"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await view.wait(for: "unsent draft") { button("library-session-draft")?.isAccessibilityEnabled?() == true }
        try await view.wait(for: "sheet protects the draft") {
            (button("library-close")?.accessibilityValue?() as Any?) as? String == "Unsaved credentials"
        }
        // Measure the exposed strip beside the actual sheet, well away from
        // the title bar. Never synthesize a click inside either modal.
        content.layoutSubtreeIfNeeded()
        let parent = view.window.convertToScreen(view.host.convert(view.host.bounds, to: nil))
        let point = CGPoint(x: (parent.minX + sheet.frame.minX) / 2, y: parent.midY)
        try #require(parent.contains(point) && !sheet.frame.contains(point))
        // The invisible inactive host does not own focus. Send both native
        // events to the actual modal monitor and require it to consume each.
        // AstraModalTests also exercises application-level monitor dispatch.
        func clickBackdrop() throws {
            let location = view.window.convertPoint(fromScreen: point)
            try #require(view.host.bounds.contains(view.host.convert(location, from: nil)))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
                try #require(event.window === view.window)
                try #require(AstraModalMonitor.route(event))
            }
        }
        try clickBackdrop()
        // Keep editing and Discard have cancel and destructive roles. AppKit
        // need not assign a default button to this kind of confirmation.
        try await view.wait(for: "discard confirmation") { sheet.attachedSheet?.contentView != nil }
        let confirmation = try #require(sheet.attachedSheet)
        confirmation.ignoresMouseEvents = true
        confirmation.alphaValue = 0
        try #require(view.window.attachedSheet === sheet && !confirmation.frame.contains(point))
        try clickBackdrop()
        try await view.wait(for: "only confirmation dismissed") { sheet.attachedSheet == nil }
        #expect(view.window.attachedSheet === sheet)
        #expect(descendant(NSSecureTextField.self, in: content)?.stringValue == "synthetic-only")
        #expect(button("library-session-draft")?.isAccessibilityEnabled?() == true)
        #expect(model.selected.isEmpty && !model.busy)
        #expect(await peer.kinds == ["library_scan"])
    }
}

extension ExtensionSettingsTests {
    @Test func libraryDuplicateNamesExposeStableDistinctPrivateSourceIdentities() async throws {
        var local = libraryRow("report")
        local["id"] = "/private/synthetic-source/one"
        var other = local
        other["id"] = "/private/synthetic-source/two"
        let otherProvider = libraryRow("report", source: "cursor")
        let native = nativeLibraryRow("report", kind: "skill")
        let unique = libraryRow("summary")
        let rows = [local, other, otherProvider, native, unique]
        let peer = ExtensionSettingsPeer([try libraryScan(rows), try libraryScan(Array(rows.reversed()))])
        let host = await peer.connect()
        defer { try? FileManager.default.removeItem(at: host.home) }
        let model = host.toolDiscovery.library
        await model.scan(host: host)
        func controls() -> [String: LibraryIndex.ControlIdentity] {
            Dictionary(uniqueKeysWithValues: model.visible.map {
                ($0.id, model.index.controlIdentity($0, projectID: model.projectID))
            })
        }
        let original = controls()
        #expect(Set(original.values.map(\.suffix)).count == rows.count)
        #expect(Set(original.values.map(\.label)).count == rows.count)
        #expect(original["codexsummary"]?.suffix == "summary")
        #expect(original["cursorreport"]?.label.contains("Cursor Agent") == true)
        #expect(original["codexreport"]?.label.contains("Native") == true)
        #expect(original.values.allSatisfy { !$0.suffix.contains("private") && !$0.label.contains("synthetic-source") })
        await model.scan(host: host)
        #expect(controls() == original)
        model.source = "cursor"
        #expect(controls()["cursorreport"] == original["cursorreport"])
        #expect(await peer.kinds == ["library_scan", "library_scan"])
    }
}
