import SwiftUI
import Testing
@testable import Multplx

/// Local accessibility hit tests also reach SwiftUI's lazy rows and a sheet
/// that the synthetic host presents as a separate NSWindow.
@MainActor func skillTestButton(_ id: String, in root: NSView) -> AnyObject? {
    guard let window = root.window else { return nil }
    root.layoutSubtreeIfNeeded()
    let bounds = root.bounds
    for y in stride(from: bounds.minY + 10, to: bounds.maxY, by: 20) {
        for x in stride(from: bounds.minX + 10, to: bounds.maxX, by: 20) {
            let point = root.convert(CGPoint(x: x, y: y), to: nil)
            let item = root.accessibilityHitTest(window.convertPoint(toScreen: point)) as AnyObject
            if item.accessibilityRole?() == .button && item.accessibilityIdentifier?() == id { return item }
        }
    }
    return nil
}

extension ExtensionSettingsTests {
    @Test func skillViewerRequestsOnlyOpaqueIDsAndPreservesLiteralContent() async throws {
        let reply = ##"{"document":"# Heading\n\n[file](file:///tmp/not-a-link)","references":[{"path":"references/data.txt","text":"  one\n\ttwo"}],"limited":false}"##
        let peer = ExtensionSettingsPeer([.catalog(reply)])
        let host = await peer.connect()
        let target = try #require(ExtensionSettings.current(host))
        let action = ExtensionSettings.Preview(skillID: "opaque-id", revision: "version", library: true, projectID: "scope")
        let value = try await ExtensionSettings.viewSkill(action, host: host, target: target)
        let body = try extensionAction(await peer.calls[0])
        #expect(body["skill_id"] as? String == "opaque-id" && body["project_id"] as? String == "scope")
        #expect(body["path"] == nil && body["kind"] as? String == "view_skill")
        #expect(value.references.first?.text == "  one\n\ttwo")
        let rendered = SkillSourceText.formatted(value.document)
        #expect(rendered.runs.allSatisfy { $0.link == nil })
        #expect(String(rendered.characters) == value.document)
        for path in ["/absolute", "../escape", "references/../file", ".env", "a//b"] {
            let unsafe = reply.replacingOccurrences(of: "references/data.txt", with: path)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(SkillPreview.self, from: Data(unsafe.utf8)) }
        }
    }
}

extension ExtensionSettingsTests {
    @Test func skillsRefreshPreservesPageAndFiltersAndRejectsForeignMainAttachment() async throws {
        let digest = String(repeating: "a", count: 64)
        let rows: [[String: Any]] = (0..<1260).map { number in
            let name = "check-\(number)"
            return ["id": name, "name": name, "source": "library", "path": "", "aliases": [],
                    "description": "Inspect", "enabled": true, "available": true, "reason": "",
                    "nativeProviders": [], "providers": ["codex"], "conversation_id": "session-other",
                    "invocation": "skill_\(digest)_\(digest)_\(name)"]
        }
        func list(_ rows: [[String: Any]]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: ["skills": rows, "notice": "", "warnings": []])
            return String(decoding: data, as: UTF8.self)
        }
        let peer = ExtensionSettingsPeer([.catalog(try list(rows)), .catalog(try list(Array(rows.dropLast()))),
                                          .catalog(try list(Array(rows.prefix(8))))])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        model.source = "Library"
        model.filter = .enabled
        model.search = "InsPeCt"
        model.move(1)
        let before = model.pageRows.map(\.id)
        #expect(before.count == 11 && before.first == "check-11")
        await model.refresh(host: host)
        #expect(model.page == 1 && model.pageRows.map(\.id) == before)
        #expect(model.source == "Library" && model.filter == .enabled && model.search == "InsPeCt")
        let foreign = try #require(model.pageRows.first)
        var attached = false
        model.use(foreign, host: host, expected: model.target) { _, _, _ in attached = true }
        #expect(!attached && model.error != nil)
        await model.refresh(host: host)
        #expect(model.page == 0 && model.pageRows.count == 8)
        #expect(await peer.kinds == ["skills", "skills", "skills"])
    }
}
