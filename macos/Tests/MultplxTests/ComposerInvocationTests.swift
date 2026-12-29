import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct ComposerInvocationTests {
    private let digest = String(repeating: "a", count: 64)
    private var reference: String { "skill_\(digest)_\(digest)_use-db" }

    private func token(_ text: String) -> ComposerToken? {
        ComposerToken(text, selection: NSRange(location: text.utf16.count, length: 0))
    }

    private func row(name: String = "use-db", kind: String = "skill", native: String? = nil,
                     assigned: String? = nil, enabled: Bool = true, provider: String = "codex") -> [String: Any] {
        var row: [String: Any] = [
            "name": name, "kind": kind, "source": provider, "id": native == nil ? digest : "native-" + name,
            "summary": "Query analytics", "revision": digest, "detail": "", "conflicts": [], "warnings": [],
            "incompatible": [:], "manual": false, "disabled": false, "environment": [],
            "imported": true, "enabled": enabled, "saved_enabled": enabled, "changed": false,
            "providers": [provider], "roles": ["orchestrator", "researcher", "worker"]
        ]
        if let native {
            row["native"] = ["invocation": native, "provider": provider, "restricted": false,
                             "selectable": true, "accessible": true, "partial": false, "excludable": false]
        }
        row["conversation_id"] = assigned
        return row
    }

    private func catalog(_ rows: [[String: Any]]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["items": rows, "warnings": []]), as: UTF8.self)
    }

    @Test func suggestionsRespectWordBoundariesAndTheActualCaret() throws {
        for marker in ["/", "@", "$"] {
            #expect(token("😀\n" + marker + "use-db")?.query == "use-db")
        }
        for text in ["someone@example.test", "https://example.test", "/tmp/data", "path/to", "cost$42", "plain "] {
            #expect(token(text) == nil)
        }
        let draft = MessageDraft()
        draft.text = "😀 @db now"
        let value = try #require(ComposerToken(draft.text, selection: NSRange(location: 6, length: 0)))
        try ComposerInvocation.attach(reference).apply(to: draft, replacing: value)
        #expect(draft.attachments.map(\.reference) == [reference])
        #expect(draft.text == "😀  now")
        #expect(ComposerToken("check", selection: NSRange(location: 5, length: 1)) == nil)
    }

    @Test func selectionKeepsTheDraftAndDoesNotBypassExistingLocks() throws {
        let draft = MessageDraft()
        draft.text = "/use"
        let value = try #require(token(draft.text))
        let action = ComposerInvocation.attach(reference)
        draft.deliveryID = "pending"
        #expect(throws: ChatFailure.self) { try action.apply(to: draft, replacing: value) }
        draft.deliveryID = nil
        draft.text = "/other"
        #expect(throws: NativeHostError.self) { try action.apply(to: draft, replacing: value) }
        #expect(draft.attachments.isEmpty && draft.text == "/other")
        draft.text = "Review this"
        try action.apply(to: draft)
        try action.apply(to: draft)
        #expect(draft.attachments.count == 1)
        #expect(throws: ChatFailure.self) { try ComposerInvocation.attach(reference + "-2").apply(to: draft) }
        #expect(draft.text == "Review this")
    }

    @Test func nativeSyntaxUsesTheRightProviderAndNeverExpandsArguments() throws {
        for (provider, syntax) in [("codex", "$use-db"), ("claude", "/use-db"), ("cursor", "/use-db")] {
            let json = try catalog([row(native: syntax, assigned: "child", provider: provider)])
            let items = try JSONDecoder().decode(LibraryCatalog.self, from: Data(json.utf8)).items
            #expect(ComposerChoice.choices(items, legacy: [], for: ChatFixture.agent()).isEmpty)
            let agent = ChatFixture.agent("child", provider: provider)
            let choice = try #require(ComposerChoice.choices(items, legacy: [], for: agent).first)
            #expect(choice.enabled)
            let draft = MessageDraft()
            draft.text = "Review @db"
            try choice.invocation?.apply(to: draft, replacing: token(draft.text))
            #expect(draft.text.hasPrefix(syntax + " Review"))
            #expect(draft.attachments.isEmpty && choice.selected(in: draft))
            let wrong = ChatFixture.agent("child", provider: "other")
            #expect(ComposerChoice.choices(items, legacy: [], for: wrong).first?.enabled == false)
        }
        let json = try catalog([row(native: "/unsafe do something"), row(name: "off", native: "$off", enabled: false)])
        let items = try JSONDecoder().decode(LibraryCatalog.self, from: Data(json.utf8)).items
        #expect(ComposerChoice.choices(items, legacy: [], for: ChatFixture.agent()).allSatisfy { !$0.enabled })
    }

    @Test func scopeOverridesAndUnverifiedNativeCommandsRemainDistinct() throws {
        var inherited = row(name: "shared", native: "$shared")
        inherited["imported"] = false
        var excluded = row(name: "plugin", kind: "plugin", native: "@plugin", enabled: false)
        excluded["imported"] = false
        excluded["native"] = ["provider": "codex", "restricted": false, "excludable": true,
                              "selectable": false, "accessible": true, "partial": false]
        let duplicate = row(name: "name", native: "$ambiguous")
        let namesake = row(name: "other", native: "$ambiguous")
        let data = try catalog([inherited, excluded, duplicate, namesake])
        let rows = try JSONDecoder().decode(LibraryCatalog.self, from: Data(data.utf8)).items
        let options = ComposerChoice.choices(rows, legacy: [], for: ChatFixture.agent())
        #expect(options.filter(\.enabled).map(\.name) == ["shared"])
        #expect(options.last?.reason?.contains("Duplicate") == true)
        #expect(ComposerChoice.ambiguousCommands(rows, for: ChatFixture.agent()) == ["$ambiguous"])

        var command = row(name: "quick", kind: "command", native: "/quick", provider: "cursor")
        command["native"] = ["provider": "cursor", "restricted": false, "installed": true, "selectable": false,
                             "partial": true, "invocation": "/quick"]
        let commands = try catalog([command])
        let cursor = try JSONDecoder().decode(LibraryCatalog.self, from: Data(commands.utf8)).items
        let entry = try #require(ComposerChoice.choices(cursor, legacy: [], for: ChatFixture.agent(provider: "cursor")).first)
        #expect(entry.enabled && entry.source.contains("Unverified") && entry.invocation == .request("/quick"))
    }

    @Test func inheritedExclusionsDoNotHideProviderDefaultsFromSiblings() throws {
        var scoped = row(name: "plugin", kind: "plugin", native: "@plugin", assigned: "child", enabled: false)
        scoped["roles"] = ["researcher"]
        scoped["native"] = ["provider": "codex", "restricted": false, "excludable": true,
                            "selectable": false, "accessible": true, "partial": false,
                            "exclusions": [["roles": ["researcher"], "conversation_id": "child"]]]
        var tool = row(name: "lookup", kind: "tool", native: "@lookup", enabled: false)
        tool["roles"] = []
        tool["imported"] = false
        tool["native"] = ["provider": "codex", "restricted": false, "excludable": false,
                          "selectable": false, "accessible": true, "partial": false,
                          "exclusions": [["roles": [], "except_roles": ["researcher"], "except_conversation_id": "sibling"]]]
        let json = try catalog([scoped, tool])
        let rows = try JSONDecoder().decode(LibraryCatalog.self, from: Data(json.utf8)).items
        let denied = ChatFixture.agent("child")
        let allowed = ChatFixture.agent("sibling")
        let third = ChatFixture.agent("third")
        #expect(ComposerChoice.choices(rows, legacy: [], for: denied).map(\.enabled) == [false, false])
        #expect(ComposerChoice.choices(rows, legacy: [], for: allowed).map(\.enabled) == [true, true])
        #expect(ComposerChoice.choices(rows, legacy: [], for: third).map(\.enabled) == [true, false])
        let otherRole = NativeAgent(target: allowed.target, name: "Other", role: "reviewer", provider: "codex", state: "idle")
        #expect(!rows[1].canUse(in: otherRole))
    }

    @Test func claudeCanKeepFilesAndRestoreTheExactOriginalCommand() throws {
        let draft = MessageDraft()
        let original = "/use-db  show stats\n  preserve indentation"
        let files = [ChatAttachment(reference: "att_one")]
        draft.attachments = files
        draft.text = original
        #expect(throws: ChatFailure.self) { try ComposerInvocation.request("/other").apply(to: draft) }
        #expect(draft.text == original && draft.attachments == files)
        ComposerInvocation.toggleClaudeRequest(draft)
        #expect(!draft.text.hasPrefix("/") && draft.text.hasSuffix(original))
        #expect(draft.attachments == files && draft.deliveryID == nil)
        draft.sending = true
        ComposerInvocation.toggleClaudeRequest(draft)
        #expect(!draft.text.hasPrefix("/"))
        draft.sending = false
        ComposerInvocation.toggleClaudeRequest(draft)
        #expect(draft.text == original && draft.attachments == files)
        try ComposerInvocation.request("Use “Search”.").apply(to: draft)
        #expect(draft.text.hasPrefix(original) && draft.text.hasSuffix("Use “Search”."))
    }

    @Test func catalogSearchRecencyKeyboardAndDirectChatAreRecipientScoped() async throws {
        let peer = ExtensionSettingsPeer([
            .catalog(try catalog([row(), row(name: "native", native: "$native"),
                                  row(name: "private", native: "$private", assigned: "main"),
                                  row(name: "find", kind: "tool", native: "@find")])),
            .catalog(#"{"skills":[],"warnings":[],"notice":""}"#)
        ])
        let host = await peer.connect()
        var agent = try #require(host.snapshot?.agents.first { $0.id == "child" })
        agent.messages = [.init(id: "saved", role: "user", text: "Check", status: "sent", attachments: [reference])]
        let tools = ComposerTools()
        tools.update(token("@use"))
        tools.show()
        #expect(tools.query == "use" && tools.replacement == token("@use") && tools.token == nil)
        tools.query = ""
        await tools.load(host: host, agent: agent)
        #expect(await peer.kinds == ["library_list", "skills"])
        #expect(tools.warning == nil && tools.target == agent.target)
        #expect(tools.recent == [digest])
        #expect(tools.results.map(\.name) == ["use-db", "find", "native"])
        tools.tab = .tools
        #expect(tools.results.map(\.name) == ["find"])
        tools.tab = .skills
        tools.query = "analytics"
        #expect(tools.results.count == 2)
        tools.presented = false
        tools.update(token("/"))
        var chosen: ComposerChoice?
        #expect(tools.handle(#selector(NSResponder.moveDown(_:))) { chosen = $0 })
        #expect(tools.handle(#selector(NSResponder.insertNewline(_:))) { chosen = $0 })
        #expect(chosen?.name == "find")
        #expect(tools.handle(#selector(NSResponder.cancelOperation(_:))) { chosen = $0 })
        #expect(!tools.open)
    }

    @Test func composerButtonsAndInlineKeyboardSelectionKeepDiscoveryExplicit() async throws {
        let peer = ExtensionSettingsPeer([
            .catalog(try catalog([row(native: "$use-db")])),
            .catalog(#"{"skills":[],"warnings":[],"notice":""}"#)
        ], discoveryAccount: "fixture")
        let host = await peer.connect()
        defer { try? FileManager.default.removeItem(at: host.home) }
        let agent = try #require(host.snapshot?.main)
        let draft = MessageDraft()
        for compact in [false, true] {
            let view = HostedView(MessageComposer(placeholder: "Message", editorID: "chat-composer",
                                                  retainedDraft: draft, recipient: agent, compact: compact) { _, _ in
                Issue.record("Completing a suggestion sent a message")
            }.environment(host).environment(\.accessibilityEnabled, true), width: 396, height: 230)
            defer { view.close() }
            try await view.wait(for: "separate attachment and skills controls") {
                let buttons = view.widgetElements().filter { $0.role == .button && $0.isEnabled }
                return buttons.contains { $0.id == "chat-composer-attach" && $0.label == "Attach files" }
                    && buttons.contains { $0.id == "chat-composer-tools" && $0.label == "Skills and tools" }
            }
            #expect(await peer.kinds.isEmpty)
            if !compact { continue }
            let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
            field.insertText("/use", replacementRange: NSRange(location: 0, length: 0))
            try await view.wait(for: "inline skill") {
                view.widgetElements().contains { $0.id == "composer-tool-use-db" && $0.isEnabled }
            }
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await view.wait(for: "completed command in draft") { field.string == "$use-db " }
            #expect(draft.text == "$use-db " && !draft.sending)
            #expect(await peer.kinds == ["library_list", "skills"])
        }
    }

    @Test(arguments: [true, false])
    func scopedSkillAttachmentAndRemovalPreserveThePrompt(compact: Bool) async throws {
        let peer = ExtensionSettingsPeer([
            .catalog(try catalog([row(), row(name: "use-private", native: "$private", assigned: "child")])),
            .catalog(#"{"skills":[],"warnings":[],"notice":""}"#)
        ])
        let host = await peer.connect()
        defer { try? FileManager.default.removeItem(at: host.home) }
        let agent = try #require(host.snapshot?.main)
        let draft = MessageDraft()
        draft.text = "Keep "
        let composer = MessageComposer(placeholder: "Message", editorID: "chat-composer",
                                       retainedDraft: draft, recipient: agent, compact: compact) { _, _ in
            Issue.record("Selecting a skill submitted the prompt")
        }
        let view = HostedView(composer.environment(host).environment(\.accessibilityEnabled, true),
                              width: 396, height: 300)
        defer { view.close() }
        let field = try #require(view.views(NSTextView.self).first { $0.isEditable })
        #expect(await peer.kinds.isEmpty)
        field.insertText("/use", replacementRange: NSRange(location: 5, length: 0))
        try await view.wait(for: "available skill") {
            view.widgetElements().contains { $0.id == "composer-tool-use-db" && $0.isEnabled }
        }
        #expect(!view.widgetElements().contains { $0.id == "composer-tool-use-private" })
        field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await view.wait(for: "attached skill") {
            view.widgetElements().contains { $0.id == "chat-skill-remove" && $0.isEnabled }
        }
        #expect(draft.text == "Keep " && draft.attachments.map(\.reference) == [reference])
        try await view.clickButton("Remove skill use-db")
        try await view.wait(for: "removed skill") { draft.attachments.isEmpty }
        #expect(draft.text == "Keep " && !draft.sending)
        #expect(await peer.kinds == ["library_list", "skills"])
    }

    @Test func explicitPickerDiscoversNativeSkillsButTypingAloneDoesNotLaunchTheProvider() async throws {
        let empty = ExtensionSettingsPeer.Response.catalog(try catalog([]))
        let skills = ExtensionSettingsPeer.Response.catalog(#"{"skills":[],"warnings":[],"notice":""}"#)
        let data: [String: Any] = ["items": [row(native: "$use-db")], "warnings": [],
                                   "native_observed_at": ["codex": 111]]
        let populated = ExtensionSettingsPeer.Response.catalog(
            String(decoding: try JSONSerialization.data(withJSONObject: data), as: UTF8.self))
        let peer = ExtensionSettingsPeer([empty, skills, empty, skills, .saved, populated], discoveryAccount: "fixture")
        let host = await peer.connect()
        let agent = try #require(host.snapshot?.main)
        let tools = ComposerTools()
        tools.update(token("/use"))
        await tools.load(host: host, agent: agent)
        #expect(tools.needsDiscovery && tools.results.isEmpty)
        #expect(await peer.kinds == ["library_list", "skills"])
        tools.show()
        await tools.load(host: host, agent: agent)
        #expect(await peer.kinds == ["library_list", "skills", "library_list", "skills", "discovery", "library_list"])
        #expect(tools.results.map(\.name) == ["use-db"])
        #expect(tools.results.first?.enabled == true && tools.replacement == token("/use"))
    }

    @Test func largeCatalogFiltersOffersAndPagesSearchWithoutLosingCommandAmbiguity() async throws {
        func listing(_ name: String, installed: Bool) -> [String: Any] {
            var result = row(name: name, kind: installed ? "tool" : "app", native: "@unused", enabled: false)
            result["imported"] = false
            result["roles"] = []
            result["native"] = ["provider": "codex", "installed": installed, "accessible": true,
                                "restricted": false, "partial": false, "selectable": false]
            return result
        }
        var replies = [ExtensionSettingsPeer.Response]()
        for page in 0..<10 {
            var rows = (page * 370 ..< min(3698, (page + 1) * 370)).map { listing("offer-\($0)", installed: false) }
            if page == 0 { rows.append(row(name: "left", native: "$duplicate")) }
            if page == 9 {
                rows += (0..<70).map { listing("search-\($0)", installed: true) }
                rows.append(row(name: "right", native: "$duplicate"))
                var remote = listing("remote", installed: false)
                remote["native"] = ["provider": "codex", "installed": false, "authenticated": true,
                                    "enabled": true, "accessible": true, "requires_installation": false,
                                    "restricted": false, "partial": false, "selectable": false]
                rows.append(remote)
                rows.append(row(name: "zzz", native: "$zzz"))
                rows.append(row(name: "assigned", native: "$assigned"))
            }
            var data: [String: Any] = ["items": rows, "warnings": [], "native_observed_at": ["codex": 1]]
            if page < 9 { data["native_cursor"] = "fixture-\(page)" }
            replies.append(.catalog(String(decoding: try JSONSerialization.data(withJSONObject: data), as: UTF8.self)))
        }
        replies.append(.catalog(#"{"skills":[],"warnings":[],"notice":""}"#))
        let peer = ExtensionSettingsPeer(replies)
        let host = await peer.connect()
        let agent = try #require(host.snapshot?.main)
        let draft = MessageDraft()
        draft.text = "$zzz inspect records"
        let tools = ComposerTools()
        tools.show()
        await tools.load(host: host, agent: agent, draft: draft)
        #expect(tools.count == 75)
        #expect(tools.results.count == ComposerTools.pageSize)
        #expect(tools.results.prefix(2).map(\.name) == ["zzz", "assigned"])
        tools.page(1)
        #expect(tools.offset == ComposerTools.pageSize)
        tools.advance(-1)
        #expect(tools.offset == 0 && tools.highlight == ComposerTools.pageSize - 1)
        tools.advance(1)
        #expect(tools.offset == ComposerTools.pageSize && tools.highlight == 0)
        tools.query = "search-69"
        #expect(tools.offset == 0 && tools.results.map(\.name) == ["search-69"])
        tools.query = "right"
        #expect(tools.results.first?.reason?.contains("Duplicate") == true)
        tools.query = "offer"
        #expect(tools.results.isEmpty)
        tools.query = "remote"
        #expect(tools.results.first?.enabled == true)
        tools.query = ""
        tools.tab = .tools
        #expect(tools.count == 71 && tools.results.allSatisfy(\.enabled))
        #expect(await peer.kinds.count == 11)
    }

    @Test func activityShowsOnlyScopedObservedOutcomes() throws {
        var agent = ChatFixture.agent("child")
        agent.messages = [
            .init(id: "old:tool:1", role: "system", text: "Skill invocation", status: "sent"),
            .init(id: "selected", role: "user", text: "Check", status: "sent", attachments: [reference]),
            .init(id: "exec:tool:raw", role: "system", text: "PRIVATE invocation", status: "failed"),
            .init(id: "exec:tool:skill-read:bad", role: "system", text: "Automatic skill read · /PRIVATE", status: "failed")
        ]
        #expect(ComposerToolHistory.active(agent) == nil)
        agent.messages.append(.init(id: "exec:tool:skill-read:1", role: "system",
                                    text: "Automatic skill read · use-db", status: "completed"))
        #expect(ComposerToolHistory.active(agent) == "Automatic skill read · use-db")
        let history = ComposerToolHistory.entries(agent)
        #expect(history.count == 5)
        #expect(history.first?.title.contains("Automatic skill read · use-db") == true)
        #expect(history[1].status == .failed)
        #expect(history[3].title.contains("Selected · use-db"))
        #expect(history.allSatisfy { !$0.title.contains("PRIVATE") && $0.output?.contains("PRIVATE") != true })
    }
}

extension ComposerInvocationTests {
    @Test func toolBrowserPagesSkillsAndReturnsOnlyTheChosenCommand() async throws {
        var rows = (0..<ComposerTools.pageSize).map { row(name: "report-\($0)", native: "$report-\($0)") }
        rows.append(row(name: "report-weekly", native: "$report-weekly"))
        rows.append(row(name: "lookup", kind: "tool", native: "@lookup"))
        let peer = ExtensionSettingsPeer([
            .catalog(try catalog(rows)), .catalog(#"{"skills":[],"warnings":[],"notice":""}"#)
        ])
        let host = await peer.connect()
        defer { try? FileManager.default.removeItem(at: host.home) }
        let agent = try #require(host.snapshot?.main)
        let draft = MessageDraft()
        draft.text = "Review trends"
        let tools = ComposerTools()
        tools.show()
        await tools.load(host: host, agent: agent, draft: draft)

        // Mount the real browser in a hidden window instead of displaying a
        // separate popover outside the test host.
        var choices = [ComposerChoice]()
        let view = HostedView(ComposerToolBrowser(tools: tools, agent: agent, draft: draft) { choices.append($0) }
            .environment(\.accessibilityEnabled, true), width: 404, height: 434)
        defer { view.close() }
        func pageShows(_ range: String) -> Bool {
            view.widgetElements().contains { $0.id == "composer-tool-pages" && $0.value == range }
        }
        let size = ComposerTools.pageSize
        let first = "1–\(size) of \(size + 1)"
        let last = "\(size + 1)–\(size + 1) of \(size + 1)"
        func choice(_ name: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == "composer-tool-" + name && $0.role == .button && $0.isEnabled }
        }
        // These three states have different commands at index zero.
        try await view.clickButton("Tools")
        try await view.wait(for: "one tool") { tools.count == 1 && choice("lookup") != nil }
        try await view.clickButton("Skills")
        try await view.wait(for: "first page of skills") { pageShows(first) && choice("report-0") != nil }
        try await view.pressWidget("Next")
        try await view.wait(for: "last page") { pageShows(last) && choice("report-weekly") != nil }
        #expect(tools.results.map(\.name) == ["report-weekly"])
        #expect(choices.isEmpty && draft.text == "Review trends")
        var keyboard = [ComposerChoice]()
        tools.accept { keyboard.append($0) }
        #expect(keyboard.map(\.invocation) == [.request("$report-weekly")])

        let frame = try #require(choice("report-weekly")?.frame)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let hit = view.host.accessibilityHitTest(center) as AnyObject
        #expect(hit.accessibilityIdentifier?() == "composer-tool-report-weekly")
        let point = view.host.convert(view.window.convertPoint(fromScreen: center), from: nil)
        let scroll = try #require(view.views(NSScrollView.self).first)
        try #require(!frame.isEmpty && scroll.convert(scroll.visibleRect, to: view.host).contains(point))
        try view.click(point)
        try await view.wait(for: "single selection") { choices.count == 1 }
        let selected = try #require(choices.first)
        #expect(selected.skill && selected.name == "report-weekly")
        #expect(choices == keyboard)
        let action = try #require(selected.invocation)
        try action.apply(to: draft, replacing: tools.replacement)
        #expect(draft.text == "$report-weekly Review trends")
        #expect(!draft.sending && draft.deliveryID == nil)
        #expect(await peer.kinds == ["library_list", "skills"])
    }

    @Test func historyPreservesWorkerSearchAndDraftWhileShowingCurrentActivity() async throws {
        var agent = ChatFixture.agent("child")
        agent.messages = [
            .init(id: "selected", role: "user", text: "Check", status: "sent", attachments: [reference]),
            .init(id: "exec:tool:skill-read:1", role: "system", text: "Automatic skill read · lint", status: "completed")
        ]
        let draft = MessageDraft()
        draft.text = "Review @lint"
        draft.attachments = [ChatAttachment(reference: reference)]
        let tools = ComposerTools()
        tools.update(token(draft.text))
        tools.show()
        let view = HostedView(ComposerToolBrowser(tools: tools, agent: agent, draft: draft) { _ in
            Issue.record("Reviewing history selected a tool")
        }.environment(\.accessibilityEnabled, true), width: 404, height: 434)
        defer { view.close() }
        func visible(_ phrase: String) -> Bool {
            view.widgetElements().contains { $0.label.contains(phrase) || $0.value.contains(phrase) }
        }
        try await view.wait(for: "worker and provider guidance") {
            visible("For " + agent.name) && visible("Use $name")
        }
        try await view.clickButton("History")
        try await view.wait(for: "skill history and current turn") {
            visible("Activity in this chat") && visible("This turn · Automatic skill read · lint")
                && visible("Selecting or mentioning a tool doesn’t confirm a run.")
        }
        let refresh = try #require(view.widgetElements().first { $0.label == "Refresh skills and tools" })
        #expect(!refresh.isEnabled)
        try await view.clickButton("All")
        try await view.wait(for: "retained search") { tools.tab == .all && tools.query == "lint" }
        try await view.clickButton("Close skills and tools")
        try await view.wait(for: "dismissed picker") { !tools.presented }
        #expect(draft.text == "Review @lint" && !draft.busy)
        #expect(draft.attachments.map(\.reference) == [reference])
    }
}
