import SwiftUI
import Testing
@testable import Multplx

private let emptyArchive = #"{"rows":[],"folders":{"cursor":".cursor/projects"}}"#
private let sampleTranscript = """
{"provider":"cursor","project":"/tmp/Example","messages":[{"user":true,"text":"Private request"},{"user":false,"text":"Answer"}]}
"""
private let samplePreview = """
{"digest":"first","chat":\(sampleTranscript)}
"""

extension ExtensionSettingsTests {
    @Test func historyReviewCopiesOnlyTheRequestedLocationWithoutImporting() async throws {
        let peer = ExtensionSettingsPeer([.catalog(emptyArchive), .catalog(samplePreview)])
        let host = await peer.connect()
        let model = HistoryImportModel(host: host, target: try #require(ExtensionSettings.current(host)))
        model.provider = .cursor
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let home = URL(fileURLWithPath: "/fixture/Profile #1", isDirectory: true)
        let view = HostedView(HistorySheet(model: model, historyHome: home, pasteboard: board)
                                .environment(\.accessibilityEnabled, true),
                              width: 750, height: 525)
        defer { view.close() }
        try await view.wait(for: "empty archive") { !model.busy && model.folderHint != nil }
        try await view.pressWidget("Copy transcript folder path")
        try await view.wait(for: "folder path copied") { board.string(forType: .string) == "/fixture/Profile #1/.cursor/projects" }
        let source = URL(fileURLWithPath: "/fixture/Chats Café #2/Review.jsonl")
        await model.review([source])
        try await view.wait(for: "source location") {
            view.widgetElements().contains { $0.label == "Copy source file path" }
        }
        #expect(view.displayedText { $0.contains("/fixture/") || $0.contains("/tmp/Example") } == nil)
        #expect(model.transcript?.projectLabel == "Example")
        try await view.pressWidget("Copy source file path")
        try await view.wait(for: "source path copied") { board.string(forType: .string) == source.path }
        try await view.pressWidget("Copy chat project path")
        try await view.wait(for: "project path copied") { board.string(forType: .string) == "/tmp/Example" }
        #expect(model.choices.first?.selected == false)
        #expect(await peer.kinds == ["history_list", "history_review"])
    }

    @Test func historyOnlySavesReviewedSelectionsAndRemovesTheDisplayedCopy() async throws {
        let other = samplePreview.replacingOccurrences(of: "first", with: "second")
        let list = #"{"folders":{},"rows":[{"digest":"second","provider":"cursor","project":"/tmp/Example","title":"Private request"}]}"#
        let peer = ExtensionSettingsPeer([
            .catalog(emptyArchive), .catalog(samplePreview), .catalog(other), .catalog(other),
            .saved, .catalog(list), .catalog(sampleTranscript),
            .catalog(list), .catalog(sampleTranscript), .saved, .catalog(emptyArchive)
        ])
        let host = await peer.connect()
        let target = try #require(ExtensionSettings.current(host))
        let model = HistoryImportModel(host: host, target: target)
        let files = ["a", "b", "duplicate"].map { URL(fileURLWithPath: "/tmp/\($0).jsonl") }
        #expect(await peer.kinds.isEmpty)
        await model.refresh()
        #expect(await peer.kinds == ["history_list"])
        model.provider = .cursor
        #expect(model.folderHint == ".cursor/projects")
        await model.review(files)
        try #require(model.choices.count == 2)
        #expect(!model.choices[0].selected && !model.choices[1].selected)
        #expect(model.source == files[0])
        await model.save()
        #expect(await peer.kinds.count == 4)
        await model.open("second")
        #expect(model.source == files[1])
        model.choices[1].selected = true
        await model.save()
        #expect(!model.reviewing)
        #expect(model.active == "second")
        #expect(model.transcript?.messages.last?.text == "Answer")
        let saved = try extensionAction(await peer.calls[4])
        #expect(saved["provider"] as? String == "cursor")
        #expect(saved["digest"] as? String == "second")
        #expect(saved["path"] as? String == files[1].path)
        #expect(saved.count == 4)
        model.search = "Answer"
        await model.refresh()
        let search = try extensionAction(await peer.calls[7])
        #expect(search["query"] as? String == "Answer")
        await model.remove("first")
        await model.remove("second")
        #expect(model.rows.isEmpty && model.transcript == nil)
        #expect(await peer.kinds == [
            "history_list", "history_review", "history_review", "history_review",
            "history_import", "history_list", "history_read", "history_list",
            "history_read", "history_remove", "history_list"
        ])
    }

    @Test func historyRejectsUnconfirmedAndStaleEdits() async throws {
        let files = [URL(fileURLWithPath: "/tmp/a.jsonl")]
        let peer = ExtensionSettingsPeer([.catalog(samplePreview), .uncertain, .catalog(emptyArchive), .catalog(samplePreview)])
        let host = await peer.connect()
        let model = HistoryImportModel(host: host, target: try #require(ExtensionSettings.current(host)))
        model.provider = .cursor
        await model.review(Array(repeating: files[0], count: 17))
        #expect(await peer.kinds.isEmpty)
        await model.review(files)
        try #require(model.choices.count == 1)
        model.choices[0].selected = true
        await model.save()
        #expect(model.status?.contains("unconfirmed") == true)
        #expect(!model.reviewing)
        await model.review(files)
        try #require(model.choices.count == 1)
        model.choices[0].selected = true
        await peer.advance()
        await host.refresh()
        await model.save()
        #expect(!model.current)
        #expect(await peer.kinds == ["history_review", "history_import", "history_list", "history_review"])
    }
}
