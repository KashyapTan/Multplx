import AppKit
import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized) struct ChatPreviewTests {
    @Test(arguments: [false, true])
    func transcriptFitsWideAndNarrowReaders(narrow: Bool) async throws {
        try await PromptTrackingLoop().run { try await checkTranscript(narrow: narrow) }
    }

    private func checkTranscript(narrow: Bool) async throws {
        let dark = narrow
        let width: CGFloat = narrow ? 470 : 1_240
        let height: CGFloat = narrow ? 1_005 : 830
        let first = "Which part of the import takes the most time? Please look at the trace from the last run.\n\nSeparate the cost of reading the files from building the index."
        let answer = """
        **Building the index takes 42 of the 51 seconds.** Most of that time goes into reopening the same folder for each note. Reading the files takes six seconds, and the final checks account for the remaining three.

        I’d keep the folder open for the whole batch. That leaves the file format alone and gives us one change we can measure.

        ```swift
        let result = try await importer.index(notes, in: workspace)
        ```
        """
        let followUp = "Can you compare the new index with the original and check that each note still opens at the right heading?"
        let reply = "All 840 notes opened at the same heading. The second run took **16 seconds**, with the same files and an empty cache."
        let mainTarget = ChatFixture.agent(state: "idle", turn: nil).target
        var main = NativeAgent(target: mainTarget, name: "Orchestrator", role: "orchestrator", provider: "codex", state: "idle")
        main.messages = [
            .init(id: "question", role: "user", text: first, status: "completed", timestampMs: 1_797_278_460_000),
            .init(id: "result", role: "assistant", text: answer, status: "completed",
                  timestampMs: 1_797_278_535_000, actualModel: "gpt-5.4"),
            .init(id: "check", role: "user", text: followUp, status: "completed", timestampMs: 1_797_278_619_000),
            .init(id: "comparison", role: "assistant", text: reply, status: "completed",
                  timestampMs: 1_797_278_685_000, actualModel: "gpt-5.4")
        ]
        let workers = ["Import benchmark", "Link verification"].map { name in
            NativeAgent(target: ChatFixture.agent(name).target, name: name, role: "researcher", provider: "codex", state: "completed")
        }
        let projection = ChatFixture.projection([main] + workers)
        let (controller, peer) = try await ChatFixture.open(projection)
        let snapshot = try PortfolioSnapshot(native: projection, home: FileManager.default.temporaryDirectory)
        let root = ChatView(controller: controller, snapshot: snapshot,
                            sidebarVisible: .constant(!narrow), project: .constant(nil),
                            showAgents: { _ in }, refresh: {},
                            extendsTitlebar: false, isSelected: true, hasDraft: .constant(false),
                            selection: .constant(ChatSelection()))
            .environment(\.colorScheme, dark ? .dark : .light)
        let view = HostedView(root, width: width, height: height)
        defer { view.close() }
        view.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        try await view.wait(for: "composer") { view.views(NSTextView.self).contains(where: { $0.isEditable }) }
        let name = narrow ? "narrow-dark" : "wide-light"
        try await capture(view, file: name + "-collapsed.png")
        #expect(abs(view.host.frame.width - width) < 2)
        if ProcessInfo.processInfo.environment["MX_CHAT_PREVIEW_DIR"] != nil {
            let areas = view.views(ChatMessageHitArea.Area.self).filter { $0.action != nil }
            let prompt = try #require(areas.min {
                $0.convert($0.bounds, to: view.host).minY < $1.convert($1.bounds, to: view.host).minY
            })
            let firstPrompt = prompt.convert(prompt.bounds, to: view.host)
            let promptID = try #require(prompt.messageID)
            try view.click(CGPoint(x: firstPrompt.maxX + 17, y: firstPrompt.minY + 13))
            try await view.wait(for: "expanded first prompt") {
                // Expansion can replace the compact text's NSView.
                view.views(ChatMessageHitArea.Area.self).contains {
                    $0.messageID == promptID && $0.bounds.height > firstPrompt.height + 10
                }
            }
            let current = view.views(ChatMessageHitArea.Area.self).filter { $0.action != nil }
            let answer = try #require(current.map { $0.convert($0.bounds, to: view.host) }.max { $0.maxY < $1.maxY })
            try view.clickMessage(CGPoint(x: answer.minX + 12, y: answer.minY + 8))
            try await view.wait(for: "answer metadata") {
                view.views(ChatMessageHitArea.Area.self).contains { $0.action == nil }
            }
            try await capture(view, file: name + "-expanded.png")
        }
        #expect(await peer.writes.isEmpty)
    }

    private func capture<Content: View>(_ view: HostedView<Content>, file: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["MX_CHAT_PREVIEW_DIR"], !path.isEmpty else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await Task.sleep(for: .milliseconds(100))
        view.host.layoutSubtreeIfNeeded()
        let bounds = view.host.bounds
        let bitmap = try #require(view.host.bitmapImageRepForCachingDisplay(in: bounds))
        view.host.cacheDisplay(in: bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appending(path: file))
    }
}
