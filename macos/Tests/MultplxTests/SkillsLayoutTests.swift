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
    private func captureLayout(_ view: NSView, name: String) async throws {
        guard let folder = ProcessInfo.processInfo.environment["MX_SETTINGS_LAYOUT_SCREENSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(120))
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    @Test func extensionSettingsLayout() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for width in [360, 640, 1020] {
            let peer = ExtensionSettingsPeer([.catalog(try LayoutSample.skills()),
                .catalog(#"{"instructions":"Review changes since the last release.\n\n- Check the build number.\n- Summarize changes in plain language.","max_instruction_bytes":65120}"#),
                .catalog(try LayoutSample.mcp())])
            let host = await peer.connect()
            let skills = SkillsSettingsModel()
            let servers = MCPSettingsModel()
            let font = Font.system(size: width == 360 ? 19 : 14)
            let view = HostedView(SkillsSettingsPane(host: host, model: skills, pasteboard: board)
                .buttonStyle(AstraButtonStyle()).padding(12).font(font).astraPanel(),
                width: CGFloat(width), height: 590)
            defer { view.close() }
            view.window.appearance = NSAppearance(named: width == 640 ? .darkAqua : .aqua)
            try await view.wait(for: "skill catalog") { skills.visible.count == 7 }
            try await captureLayout(view.host, name: "skills-\(width)")
            let list = try #require(view.views(NSScrollView.self).first)
            let rect = list.convert(list.bounds, to: view.host)
            try view.click(CGPoint(x: rect.minX + 48, y: rect.minY + 24))
            try await captureLayout(view.host, name: "skills-details-\(width)")

            // Click the actual disclosure controls at each size, including
            // the compact layout. No events are posted to the desktop.
            try await Task.sleep(for: .milliseconds(80))
            try view.click(CGPoint(x: rect.minX + 198, y: rect.minY + 60))
            try await view.wait(for: "skill editor") {
                skills.review?.action == .edit && view.views(NSTextView.self).contains { $0.string == skills.draft }
            }
            skills.draft += "\n- Check the release notes."
            try await captureLayout(view.host, name: "skills-edit-\(width)")
            try view.click(CGPoint(x: 42, y: view.host.bounds.maxY - 28))
            try await view.wait(for: "cancelled draft") { skills.review == nil && skills.draft.isEmpty }
            try await Task.sleep(for: .milliseconds(80))
            try view.click(CGPoint(x: rect.minX + 48, y: rect.minY + 24))
            try await Task.sleep(for: .milliseconds(80))
            try view.click(CGPoint(x: rect.minX + 276, y: rect.minY + 60))
            try await view.wait(for: "removal confirmation") { skills.review?.action == .remove }
            try await captureLayout(view.host, name: "skills-remove-\(width)")
            skills.cancel()
            #expect(await peer.kinds == ["skills", "review_skill"])

            let mcp = HostedView(MCPSettingsPane(model: servers, host: host)
                .buttonStyle(AstraButtonStyle()).padding(12).font(font).astraPanel(),
                width: CGFloat(width), height: 590)
            defer { mcp.close() }
            mcp.window.appearance = NSAppearance(named: width == 640 ? .aqua : .darkAqua)
            try await mcp.wait(for: "server catalog") { servers.inventory?.servers.count == 5 }
            try await captureLayout(mcp.host, name: "servers-\(width)")
            servers.expanded = 0
            try await captureLayout(mcp.host, name: "servers-details-\(width)")
        }
    }
}

extension ExtensionSettingsTests {
    @Test func compactHeadersAndUnboundedDetails() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let catalog = try JSONDecoder().decode(SkillCatalog.self, from: Data(LayoutSample.skills().utf8))
        let inventory = try JSONDecoder().decode(MCPInventory.self, from: Data(LayoutSample.mcp().utf8))
        for width in [320, 600, 1000] {
            func measure(_ content: some View) -> CGSize {
                NSHostingView(rootView: content.font(.system(size: 19)).frame(width: CGFloat(width))).fittingSize
            }
            for row in catalog.skills {
                let skill = SkillSettingsRow(skill: row, checkout: nil, pasteboard: board, busy: false,
                                             useInChat: {}, setEnabled: { _ in })
                let size = measure(skill)
                #expect(skill.rowLabel.contains(row.name))
                #expect(row.description.isEmpty || !skill.rowLabel.contains(row.description))
                #expect(skill.rowLabel.contains("Requires an explicit request.") == (row.explicitOnly == true))
                #expect(skill.rowLabel.contains("Unavailable.") == !row.available)
                #expect(size.height <= 48)
                #expect(size.width == CGFloat(width))
                let expanded = SkillSettingsRow(skill: row, checkout: nil, pasteboard: board, busy: false,
                                                useInChat: {}, setEnabled: { _ in }, expanded: true)
                #expect(measure(expanded).height > size.height)
            }
            for row in inventory.rows {
                let card = MCPServerCard(row: row, expanded: false, busy: false, toggle: {}, changeCodex: { _ in }, remove: { _ in })
                #expect(measure(card).height <= 48)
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
    let changed: (Bool) -> Void

    var body: some View {
        ExtensionDisclosure(name: "audit-release", status: nil, attention: false, expanded: expanded) {
            expanded.toggle()
            changed(expanded)
        }.focused($focused).onAppear { focused = true }
    }
}

extension ExtensionSettingsTests {
    @Test func disclosureKeyboardNavigation() async throws {
        _ = NSApplication.shared
        var transitions = [Bool]()
        let window = DisclosureTestWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        let host = NSHostingView(rootView: KeyboardDisclosure { transitions.append($0) })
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
