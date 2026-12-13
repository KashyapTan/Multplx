import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized)
struct SessionControlInteractions {
    private func fixtureModel(_ name: String, efforts: [String] = ["medium", "high"]) throws -> CodexSlashModel {
        let values: ChatObject = [
            "model": name, "description": "Fixture model", "defaultReasoningEffort": "high",
            "supportedReasoningEfforts": efforts.map { ["reasoningEffort": $0, "description": "Fixture effort"] }
        ]
        return try #require(CodexSlashModel(values))
    }

    @Test @MainActor func sessionPickersRouteOptionsWithoutReplacingTheComposerDraft() async throws {
        let models = try [fixtureModel("model-0"), fixtureModel("model-1", efforts: ["high"])]
        var commands: [String] = []
        var updates: [String] = []
        let slash = ComposerSlashContext(provider: .codex, supportsPermissions: true) { invocation in
            commands.append(invocation.name)
            if invocation.name == "permissions" {
                let choices = [NativeSettingOption(id: "current", title: "Read only", isSelected: true),
                               NativeSettingOption(id: "workspace", title: "Workspace", confirmation: "Confirm permission change?")]
                return .setting(NativeSettingRequest(title: "Permissions", sections: [.init(id: "access", options: choices)]) {
                    updates.append($0)
                })
            }
            return .model(CodexModelRequest(models: models, currentModel: "model-0", currentEffort: "medium",
                                             effortOnly: invocation.name == "effort") { model, effort in
                updates.append(model.id + "/" + (effort ?? "none"))
                if updates.count == 1 { throw WorkspaceFailure("Provider unavailable") }
            })
        }
        let composer = VStack {
            Spacer()
            MessageComposer(placeholder: "Message", editorID: "fixture-editor", slash: slash,
                            layout: .primary(ChatSessionTelemetry(model: "model-0", effort: "medium"))) { _, _ in
                Issue.record("A setting command sent a message")
            }
        }
        .padding(16)
        .modifier(ChatSessionPickerHost(active: true))
        let view = HostedView(composer, width: 590, height: 480)
        defer { view.close() }
        func editors() -> [NSTextView] { view.views(NSTextView.self) }
        try await view.wait(for: "draft field") { !editors().isEmpty }
        let editor = try #require(editors().first)
        let draft = "Keep this draft"
        editor.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
        func menu() -> CGRect? {
            guard let scroll = view.views(NSScrollView.self).first(where: { $0 !== editor.enclosingScrollView }) else {
                return nil
            }
            return scroll.convert(scroll.bounds, to: view.host)
        }
        func open(_ setting: String, at x: CGFloat) async throws {
            let area = editor.convert(editor.bounds, to: view.host)
            try view.click(CGPoint(x: x, y: area.maxY + 30))
            try await view.wait(for: setting + " options") {
                guard let frame = menu() else { return false }
                return commands.last == setting && !editor.isEditable && frame.height > 60 && frame.height < 120
            }
            #expect(try #require(menu()).maxY < area.minY)
        }
        func choose(_ fraction: CGFloat) throws {
            let frame = try #require(menu())
            try view.click(CGPoint(x: frame.midX, y: frame.minY + frame.height * fraction))
        }
        func expectDraft() async throws {
            try await view.wait(for: "editable draft") { menu() == nil && editor.isEditable }
            #expect(editor.string == draft)
        }

        // Each fixture picker has two rows. Aim at their centers in the measured
        // scroll view, which shifts up when an error or confirmation appears.
        let area = editor.convert(editor.bounds, to: view.host)
        try await open("model", at: area.midX)
        let original = try #require(menu())
        try choose(0.75)
        try await view.wait(for: "model provider error") { (menu()?.minY ?? .infinity) < original.minY }
        #expect(!editor.isEditable)
        #expect(editor.string == draft)
        #expect(updates == ["model-1/high"])
        try choose(0.75)
        try await expectDraft()
        #expect(updates == ["model-1/high", "model-1/high"])

        try await open("effort", at: area.maxX - 175)
        try choose(0.25)
        try await expectDraft()
        #expect(updates.count == 2)
        try await open("effort", at: area.maxX - 175)
        try choose(0.75)
        try await expectDraft()
        #expect(updates.last == "model-0/high")

        try await open("permissions", at: area.maxX - 105)
        let access = try #require(menu())
        try choose(0.75)
        try await view.wait(for: "permissions confirmation") { (menu()?.minY ?? .infinity) < access.minY }
        #expect(updates.count == 3)
        let confirmation = try #require(menu())
        try view.click(CGPoint(x: confirmation.maxX - 75, y: confirmation.maxY + 65))
        try await expectDraft()
        #expect(updates == ["model-1/high", "model-1/high", "model-0/high", "workspace"])
        #expect(commands == ["model", "effort", "effort", "permissions"])
    }

    @Test(arguments: [true, false]) @MainActor
    func slashModelSheetKeepsTheCurrentEffortOrSelectsAValidDefault(effortOnly: Bool) async throws {
        let models = try [fixtureModel("model-0"), fixtureModel("model-1", efforts: ["high"])]
        var calls: [String] = []
        var applied = 0
        let request = CodexModelRequest(models: models, currentModel: "model-0",
                                        currentEffort: effortOnly ? "medium" : "unsupported",
                                        effortOnly: effortOnly) { model, effort in
            calls.append(model.id + "/" + (effort ?? ""))
            if calls.count == 1 { throw WorkspaceFailure("Fixture rejected this model") }
        }
        let sheet = CodexSlashModelView(request: request, onApplied: { applied += 1 })
            .fixedSize().frame(width: 460, height: 400, alignment: .bottom)
        let view = HostedView(sheet, width: 460, height: 400)
        defer { view.close() }
        try await Task.sleep(for: .milliseconds(60))
        let apply = CGPoint(x: view.host.bounds.maxX - 56, y: view.host.bounds.maxY - 37)
        try view.click(apply)
        try await view.wait(for: "initial rejection") { calls.count == 1 }
        #expect(applied == 0)
        try view.click(apply)
        try await view.wait(for: "successful model retry") { applied == 1 }
        let expected = effortOnly ? "model-0/medium" : "model-0/high"
        #expect(calls == [expected, expected])
    }

    @Test @MainActor func nativeTextRequestRetainsTheTitleAfterARejectedRename() async throws {
        var saved: [String] = []
        var applied = 0
        let request = NativeTextRequest(title: "Rename conversation", placeholder: "Name", initialValue: "Payment plan") {
            saved.append($0)
            if saved.count == 1 { throw WorkspaceFailure("Fixture rejected rename") }
        }
        let sheet = NativeTextRequestView(request: request, onApplied: { applied += 1 })
            .fixedSize().frame(width: 460, height: 280, alignment: .bottom)
        let view = HostedView(sheet, width: 460, height: 280)
        defer { view.close() }
        try await Task.sleep(for: .milliseconds(60))
        let save = CGPoint(x: view.host.bounds.maxX - 50, y: view.host.bounds.maxY - 36)
        try view.click(save)
        try await view.wait(for: "rejected rename") { saved.count == 1 }
        #expect(applied == 0)
        try view.click(save)
        try await view.wait(for: "completed rename") { applied == 1 }
        #expect(saved == ["Payment plan", "Payment plan"])
    }

    @Test @MainActor func nativeStatusReadoutKeepsLongProviderReportsScrollable() async throws {
        let fields = (1...30).map { NativeCommandReadout.Field(label: "Agent " + String($0), value: "Connected") }
        let status = NativeCommandReadout(title: "Session status", detail: "Fixture provider", fields: fields)
        let view = HostedView(NativeCommandReadoutView(readout: status), width: 460, height: 480)
        defer { view.close() }
        try await view.wait(for: "status report") { !view.views(NSScrollView.self).isEmpty }
        let scroll = try #require(view.views(NSScrollView.self).first)
        let document = try #require(scroll.documentView)
        #expect(scroll.frame.height > 0 && scroll.frame.height <= 280)
        #expect(document.frame.height > scroll.frame.height)
        _ = document.scrollToVisible(CGRect(x: 0, y: document.bounds.maxY - 8, width: 8, height: 8))
        #expect(scroll.documentVisibleRect.minY > 0)
    }
}
