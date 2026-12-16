import Foundation
import Testing
@testable import Multplx

private let current = String(repeating: "a", count: 64)
private let changed = String(repeating: "b", count: 64)
private let body = #"{"instructions":"First draft.","max_instruction_bytes":21}"#
private func imported(_ revision: String, source: String = "custom", enabled: Bool = true) -> String {
    """
    {"skills":[{"name":"writer","id":"copy","description":"Write drafts","source":"\(source)",
    "available":true,"enabled":\(enabled),"reason":"","path":"","aliases":[],"nativeProviders":[],
    "providers":["codex"],"revision":"\(revision)"}],"warnings":[],"notice":""}
    """
}

extension ExtensionSettingsTests {
    @Test func skillManagementRequiresVerifiedImports() throws {
        func copy(_ json: String) throws -> ManagedSkill? {
            let catalog = try JSONDecoder().decode(SkillCatalog.self, from: Data(json.utf8))
            return catalog.skills.first.flatMap(ManagedSkill.init)
        }
        for source in ["builtin", "home", "global", "project", "codex", "claude", "unknown"] {
            #expect(try copy(imported(current, source: source)) == nil)
        }
        #expect(try copy(imported("")) == nil)
        #expect(try copy(imported(current.uppercased())) == nil)
        #expect(try copy(imported(current, enabled: false))?.revision == current)
    }

    @Test func skillEditAndRemovalUseReviewedCopyAndRefreshAfterSave() async throws {
        let peer = ExtensionSettingsPeer([.catalog(imported(current)), .catalog(body), .saved,
                                          .catalog(imported(changed)), .saved,
                                          .catalog(#"{"skills":[],"warnings":[],"notice":""}"#)])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        let initial = try #require(model.visible.first.flatMap(ManagedSkill.init))
        await model.begin(.edit, skill: initial, host: host, expected: model.target)
        let review = try #require(model.review)
        #expect(model.draft == "First draft.")
        for invalid in ["First draft.", " \n\t", "ab\u{0}cd", String(repeating: "é", count: 11)] {
            model.draft = invalid
            await model.confirm(review, host: host)
        }
        #expect(await peer.kinds == ["skills", "review_skill"])
        model.draft = "  Second draft.\n"
        await model.confirm(review, host: host)
        #expect(model.review == nil && model.result != nil && model.draft.isEmpty)
        let saved = try #require(model.visible.first.flatMap(ManagedSkill.init))
        #expect(saved.revision == changed)
        await model.begin(.remove, skill: saved, host: host, expected: model.target)
        let cancelled = try #require(model.review)
        model.cancel()
        await model.begin(.remove, skill: saved, host: host, expected: model.target)
        await model.confirm(cancelled, host: host)
        #expect(await peer.kinds == ["skills", "review_skill", "edit_skill", "skills"])
        let remove = try #require(model.review)
        await model.confirm(remove, host: host)
        #expect(model.review == nil && model.error == nil && model.catalog?.skills.isEmpty == true)
        #expect(await peer.kinds == ["skills", "review_skill", "edit_skill", "skills", "remove_skill", "skills"])
        let calls = await peer.calls
        for index in [1, 2, 4] {
            let action = try extensionAction(calls[index])
            #expect(action["skill_id"] as? String == "copy")
            #expect(action["revision"] as? String == (index == 4 ? changed : current))
            #expect(action["instructions"] as? String == (index == 2 ? "  Second draft.\n" : nil))
            #expect(action["path"] == nil && action["name"] == nil)
        }
    }

    @Test func skillReviewNeverRetargetsOrRetries() async throws {
        let peer = ExtensionSettingsPeer([.catalog(imported(current)), .catalog(body), .catalog(imported(changed))])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        let initial = try #require(model.visible.first.flatMap(ManagedSkill.init))
        await model.begin(.edit, skill: initial, host: host, expected: model.target)
        let review = try #require(model.review)
        model.draft = "Keep this text."
        await peer.advance()
        await host.refresh()
        await model.refresh(host: host)
        await model.confirm(review, host: host)
        #expect(model.error?.contains("Refresh") == true && model.draft == "Keep this text.")
        model.cancel()
        await model.refresh(host: host)
        await model.begin(.remove, skill: initial, host: host, expected: model.target)
        #expect(model.target == nil && model.review == nil)
        #expect(await peer.kinds == ["skills", "review_skill", "skills"])
    }

    @Test func skillUncertainRemovalDisarmsAndRejectedReviewCannotEdit() async throws {
        let peer = ExtensionSettingsPeer([.catalog(imported(current)), .uncertain, .catalog(imported(current)), .rejected])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        let copy = try #require(model.visible.first.flatMap(ManagedSkill.init))
        await model.begin(.remove, skill: copy, host: host, expected: model.target)
        let review = try #require(model.review)
        await model.confirm(review, host: host)
        await model.confirm(review, host: host)
        #expect(model.error?.contains("unconfirmed") == true && model.target == nil)
        model.cancel()
        await model.refresh(host: host)
        await model.begin(.edit, skill: copy, host: host, expected: model.target)
        #expect(model.review == nil && model.error != nil)
        #expect(await peer.kinds == ["skills", "remove_skill", "skills", "review_skill"])
    }
}
