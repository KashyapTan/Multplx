import SwiftUI
import Testing
@testable import Multplx

private enum LayoutSample {
    static let description = """
        # Release checklist
        Compare the current branch with the previous build. Review each change, summarize new features and flag anything requiring migration.

        - Check screenshots and accessibility labels.
        - Verify the sign-in and sign-out paths.
        - Summarize changes in **plain language**.
        """ + "\n" + String(repeating: "release-candidate-", count: 24) + "\nEnd of checklist."

    static func skills() throws -> String {
        func skill(_ name: String, _ description: String, source: String = "builtin", reason: String = "",
                   explicit: Bool = false, available: Bool = true) -> [String: Any] {
            ["id": name, "name": name, "description": description, "path": "", "aliases": [],
             "source": source, "enabled": available, "available": available, "reason": reason,
             "explicitOnly": explicit, "providers": ["codex", "claude", "cursor"], "nativeProviders": ["codex"]]
        }
        var audit = skill("audit-release", description, source: "custom", explicit: true)
        let digest = String(repeating: "a", count: 64)
        audit["revision"] = digest
        audit["invocation"] = "skill_\(digest)_\(digest)_audit-release"
        let rows = [
            audit,
            skill("catchup", ""),
            skill("design-review", "Check new views against accessibility guidelines."),
            skill("draft-notes", description, source: "project", reason: "This skill is unreadable. Check the file and refresh.", available: false),
            skill("project-management", "Organize registered projects and checkout locations."),
            skill("task-delivery", "Check submitted evidence."),
            skill("workflow-" + String(repeating: "preview", count: 8), description, explicit: true)
        ]
        return try json(["skills": rows, "warnings": [], "notice": "Changes apply to new sessions."])
    }

    static func mcp() throws -> String {
        func server(_ name: String, status: String = "configured", tools: [String] = []) -> [String: Any] {
            ["name": name, "transport": "http", "managed": true, "source": "Multplx", "revision": "r1",
             "tools": tools, "codexEnabled": status != "disabled", "harnesses": [["harness": "codex", "status": status,
                "detail": status == "connected" ? "Connected in the active Codex session." : "Check the server settings."]]]
        }
        return try json(["servers": [
            server("team-docs", status: "connected", tools: ["read", "search", "list_pages"] + (1...30).map { "get_document_revision_\($0)" }),
            server("design-review", status: "conflict"),
            server("issue-tracker", status: "auth_required"),
            server("support-calendar", status: "disabled"),
            server("archives-" + String(repeating: "quarter", count: 7))
        ], "warnings": []])
    }

    private static func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }
}

extension ExtensionSettingsTests {
    func captureLayout(_ view: NSView, name: String) async throws {
        guard let folder = ProcessInfo.processInfo.environment["MX_SETTINGS_LAYOUT_SCREENSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(120))
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    // Sheet content lives in a separate native window. Wait for that window
    // before recording the review, otherwise the thumbnail shows its launcher.
    func captureSheetLayout(_ parent: NSView, name: String) async throws {
        guard ProcessInfo.processInfo.environment["MX_SETTINGS_LAYOUT_SCREENSHOTS"] != nil else { return }
        for _ in 0..<40 {
            if let sheet = parent.window?.attachedSheet?.contentView {
                try await captureLayout(sheet, name: name)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Missing native sheet for \(name)")
    }

    @Test func extensionSettingsLayout() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for width in [340, 360, 640, 1020] {
            // The narrow case wraps the action buttons and exercises a save.
            // Keep the existing cancellation checks at the other sizes.
            let save = width == 340
            let catalog = try LayoutSample.skills()
            let preview = ExtensionSettingsPeer.Response.catalog(##"{"document":"# Read this skill","references":[],"limited":false}"##)
            var replies: [ExtensionSettingsPeer.Response] = [.catalog(catalog), preview,
                .catalog(#"{"instructions":"Review changes since the last release.\n\n- Check the build number.\n- Summarize changes in plain language.","max_instruction_bytes":65120}"#)]
            if save { replies += [.saved, .catalog(catalog)] }
            let peer = ExtensionSettingsPeer(replies + [preview, .catalog(try LayoutSample.mcp())])
            let host = await peer.connect()
            let skills = SkillsSettingsModel()
            let servers = MCPSettingsModel()
            let font = Font.astra(size: width <= 360 ? 19 : 14)
            let view = HostedView(SkillsSettingsPane(host: host, model: skills, pasteboard: board)
                .environment(\.accessibilityEnabled, true)
                .buttonStyle(AstraButtonStyle()).padding(12).font(font).astraPanel(),
                width: CGFloat(width), height: 590)
            defer { view.close() }
            view.window.appearance = NSAppearance(named: width == 640 ? .darkAqua : .aqua)
            try await view.wait(for: "skill catalog") { skills.visible.count == 7 }
            try await captureLayout(view.host, name: "skills-\(width)")
            // SwiftUI's scroll view may not enumerate its lazy children. Hit
            // test within this host only, at intervals smaller than a button.
            var content: NSView { view.window.attachedSheet?.contentView ?? view.host }
            func editors(_ root: NSView) -> [NSTextView] {
                if let editor = root as? NSTextView { return [editor] }
                return root.subviews.flatMap(editors)
            }
            func button(_ id: String) -> AnyObject? {
                skillTestButton(id, in: content)
            }
            func press(_ id: String, accessible: Bool = false) async throws {
                try await view.wait(for: "\(width) pt · \(id) · review \(String(describing: skills.review?.action))") {
                    button(id)?.isAccessibilityEnabled?() == true
                }
                let control = try #require(button(id))
                let frame = try #require(control.accessibilityFrame?())
                let rect = content.convert((content.window ?? view.window).convertFromScreen(frame), from: nil)
                let center = CGPoint(x: rect.midX, y: rect.midY)
                try #require(!rect.isEmpty && content.bounds.contains(center), "\(width) pt · \(id) · \(rect)")
                if accessible || view.window.attachedSheet != nil {
                    try #require(control.accessibilityPerformPress?() == true)
                } else {
                    try view.click(center)
                }
            }

            let skill = try #require(skills.visible.first { $0.name == "audit-release" })
            let row = "skills-row-" + skill.controlID
            let edit = "skills-edit-" + skill.controlID
            let remove = "skills-remove-" + skill.controlID
            try await press(row)
            try await view.wait(for: "\(width) pt · \(edit)") { button(edit) != nil }
            try await captureLayout(content, name: "skills-details-\(width)")
            try await press(edit)
            try await view.wait(for: "\(width) pt · \(edit) · edit review") { skills.review?.action == .edit }
            try await view.wait(for: "\(width) pt · \(edit) · editor text") {
                editors(content).contains { $0.string == skills.draft }
            }
            let original = skills.draft
            skills.draft = ""
            try await view.wait(for: "\(width) pt · skills-save · blank instructions") {
                editors(content).contains { !$0.isFieldEditor && $0.string.isEmpty }
                    && button("skills-save")?.isAccessibilityEnabled?() == false
            }
            let corrected = original + "\n- Check the release notes."
            skills.draft = corrected
            try await view.wait(for: "\(width) pt · skills-save · corrected instructions") {
                editors(content).contains { $0.string == corrected }
                    && button("skills-save")?.isAccessibilityEnabled?() == true
            }
            try await captureLayout(content, name: "skills-edit-\(width)")
            if !save { skills.draft = original }
            try await press(save ? "skills-save" : "skills-cancel")
            try await view.wait(for: "\(width) pt · closed editor") {
                !skills.busy && skills.review == nil && skills.draft.isEmpty && view.window.attachedSheet == nil
            }
            if save {
                let requests = await peer.calls
                let change = try extensionAction(try #require(requests.dropFirst(3).first))
                #expect(change["instructions"] as? String == corrected)
            }
            try await press(row)
            try await press(remove)
            try await view.wait(for: "\(width) pt · \(remove) · removal confirmation") { skills.review?.action == .remove }
            try await captureLayout(content, name: "skills-remove-\(width)")
            try await press("skills-cancel", accessible: true)
            try await view.wait(for: "\(width) pt · cancelled removal") { skills.review == nil }
            let expected = ["skills", "view_skill", "review_skill"] + (save ? ["edit_skill", "skills"] : []) + ["view_skill"]
            #expect(await peer.kinds == expected)

            let mcp = HostedView(MCPSettingsPane(model: servers, host: host)
                .buttonStyle(AstraButtonStyle()).padding(12).font(font).astraPanel(),
                width: CGFloat(width), height: 590)
            defer { mcp.close() }
            mcp.window.appearance = NSAppearance(named: width == 640 ? .aqua : .darkAqua)
            try await mcp.wait(for: "server catalog") { servers.inventory?.servers.count == 5 }
            try await captureLayout(mcp.host, name: "servers-\(width)")
            servers.expanded = 0
            try await captureSheetLayout(mcp.host, name: "servers-details-\(width)")
        }
    }
}

extension ExtensionSettingsTests {
    @Test func serverToolDisclosureKeepsManagementAvailable() async throws {
        let inventory = try JSONDecoder().decode(MCPInventory.self, from: Data(LayoutSample.mcp().utf8))
        let row = try #require(inventory.rows.first)
        var removal: MCPInventory.Server?
        let card = MCPServerCard(row: row, expanded: true, busy: false, toggle: {}, changeCodex: { _ in },
                                 remove: { removal = $0 })
        let view = HostedView(card.environment(\.accessibilityEnabled, true).astraPanel(), width: 360, height: 820)
        defer { view.close() }
        let label = "Tools · \(row.tools.count)"
        func showsTools() -> Bool {
            view.widgetElements().contains { ($0.value + $0.label).contains("get_document_revision_30") }
        }
        try await view.wait(for: "tool count") { view.widgetElements().contains { $0.label == label } }
        #expect(!showsTools())
        try await view.pressWidget(label)
        try await view.wait(for: "full tool list") { showsTools() }
        #expect(removal == nil)
        try await view.pressWidget(label)
        try await view.wait(for: "collapsed tool list") { !showsTools() }
        try await view.pressWidget("Remove team-docs")
        try await view.wait(for: "server removal requested") { removal == row.server }
    }

    @Test func toolFilterLabelsWrapWithoutClipping() {
        func size(_ title: String) -> CGSize {
            let group = ToolFilterGroup("Provider") {
                ToolFilterChip(title, selected: true) {}
            }
            return NSHostingView(rootView: group.frame(width: 240)).fittingSize
        }
        let short = size("Local")
        let long = size(String(repeating: "enterprise-provider-name-", count: 8))
        #expect(short.width == 240 && long.width == short.width)
        #expect(long.height > short.height + 30)
    }

    @Test func skillSourceUsesSettingsTypeAndPreservesLiteralCode() throws {
        let raw = "## Heading\nProse\n~~~swift\nlet text = \"保持\"\n~~~\n    indented\n# Next"
        let rendered = SkillSourceText.formatted(raw)
        func font(_ fragment: String) throws -> Font? {
            let range = try #require(rendered.range(of: fragment))
            return rendered[range][AttributeScopes.SwiftUIAttributes.FontAttribute.self]
        }
        #expect(String(rendered.characters).utf8.elementsEqual(raw.utf8))
        #expect(try font("## Heading") == SettingsLayout.sectionFont)
        #expect(try font("Prose") == nil) // Inherits the reader’s Montserrat row font.
        let code = Font.system(.body, design: .monospaced)
        #expect(try font("~~~swift") == code)
        #expect(try font("let text") == code)
        #expect(try font("    indented") == code)
        #expect(try font("# Next") == SettingsLayout.sectionFont)
    }

    @Test func compactHeadersAndUnboundedDetails() throws {
        let catalog = try JSONDecoder().decode(SkillCatalog.self, from: Data(LayoutSample.skills().utf8))
        let inventory = try JSONDecoder().decode(MCPInventory.self, from: Data(LayoutSample.mcp().utf8))
        for width in [320, 600, 1000] {
            func measure(_ content: some View) -> CGSize {
                NSHostingView(rootView: content.font(.astra(size: 19)).frame(width: CGFloat(width))).fittingSize
            }
            for row in catalog.skills {
                let skill = SkillSettingsRow(skill: row, checkout: nil, busy: false,
                                             inspect: {}, setEnabled: { _ in })
                let size = measure(skill)
                #expect(skill.rowLabel.contains(row.name))
                #expect(row.description.isEmpty || !skill.rowLabel.contains(row.description))
                #expect(skill.rowLabel.contains("Requires an explicit request.") == (row.explicitOnly == true))
                #expect(skill.rowLabel.contains("Unavailable.") == !row.available)
                #expect(size.height == SettingsLayout.rowHeight)
                #expect(size.width == CGFloat(width))
                let source = SkillSourceText.formatted(row.description)
                #expect(String(source.characters) == row.description)
                #expect(source.runs.allSatisfy { $0.link == nil })
            }
            for row in inventory.rows {
                let card = MCPServerCard(row: row, expanded: false, busy: false, toggle: {}, changeCodex: { _ in }, remove: { _ in })
                #expect(measure(card).height == SettingsLayout.rowHeight)
            }
        }
    }
}

extension ExtensionSettingsTests {
    @Test func useSkillRequiresAnEligibleCurrentCatalogAndExplicitChoice() async throws {
        let digest = String(repeating: "a", count: 64)
        let token = "skill_\(digest)_\(digest)_audit-release"
        var fixture = try #require(JSONSerialization.jsonObject(with: Data(LayoutSample.skills().utf8)) as? [String: Any])
        var rows = try #require(fixture["skills"] as? [[String: Any]])
        rows[0]["invocation"] = token
        rows[1]["invocation"] = token
        fixture["skills"] = rows
        let data = try JSONSerialization.data(withJSONObject: fixture)
        let peer = ExtensionSettingsPeer([.catalog(String(decoding: data, as: UTF8.self))])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        #expect(model.visible.compactMap(\.usableInvocation) == [token])
        let original = try #require(model.target)
        let selected = try #require(model.visible.first)
        var count = 0
        model.use(selected, host: host, expected: original) { name, invocation, target in
            count += 1
            #expect(name == "audit-release" && invocation == token && target == original)
        }
        #expect(count == 1 && model.error == nil)
        model.use(selected, host: host, expected: original) { _, _, _ in
            throw WorkspaceFailure("A different skill is already in this draft.")
        }
        #expect(model.error == "A different skill is already in this draft.")
        await peer.advance()
        await host.refresh()
        model.use(selected, host: host, expected: original) { _, _, _ in count += 1 }
        #expect(count == 1 && model.error != nil)
        #expect(await peer.kinds == ["skills"])
    }
}

// Route synthetic key events only to the hosted view. Do not activate the app
// or change which window on the desktop actually has keyboard focus.
private final class DisclosureTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

private struct KeyboardDisclosure: View {
    @FocusState private var focused: Bool
    @State private var expanded = false
    let sharedControl: Bool
    let changed: (Bool) -> Void

    var body: some View {
        Group {
            if sharedControl {
                AstraDisclosure("Details", isExpanded: $expanded) { Text("Source") }
                    .onChange(of: expanded) { _, value in changed(value) }
            } else {
                ExtensionDisclosure(name: "audit-release", status: nil, attention: false, expanded: expanded) {
                    expanded.toggle()
                    changed(expanded)
                }
            }
        }.focused($focused).onAppear { focused = true }
    }
}

extension ExtensionSettingsTests {
    @Test(arguments: [false, true]) func disclosureKeyboardNavigation(sharedControl: Bool) async throws {
        _ = NSApplication.shared
        var transitions = [Bool]()
        let window = DisclosureTestWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        let host = NSHostingView(rootView: KeyboardDisclosure(sharedControl: sharedControl) { transitions.append($0) })
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        try await Task.sleep(for: .milliseconds(80))
        try #require(window.makeFirstResponder(host))
        window.selectNextKeyView(nil)
        let right = String(try #require(UnicodeScalar(NSRightArrowFunctionKey)))
        let left = String(try #require(UnicodeScalar(NSLeftArrowFunctionKey)))
        let strokes: [(String, UInt16)] = [(right, 124), (right, 124), (left, 123), (" ", 49), ("\r", 36)]
        for (key, code) in strokes {
            try await Task.sleep(for: .milliseconds(80))
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: code > 100 ? .function : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                keyCode: code))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(transitions == [true, false, true, false])
    }
}
