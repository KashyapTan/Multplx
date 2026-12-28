import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct ChatAnswerSelectionTests {
    private let reply = ChatMessage(id: "reply", role: .assistant,
        text: "Before. **Café 🎨** reads [Plan](/tmp/Private/Plan.md). After.")

    @Test func onlyExplicitlyEnabledFullAssistantTextOffersSideQuestions() async throws {
        let user = ChatMessage(id: "prompt", role: .user, text: "My question")
        let view = HostedView(VStack {
            ChatMessageRows(messages: [reply])
            ChatMessageView(group: ChatMessageGroup(first: reply), assistant: "Worker",
                            openConversation: {}, homeStrip: true) { EmptyView() }
                .environment(\.askInSideChat, { _ in Issue.record("Home cannot ask") })
            ChatMessageRows(messages: [user])
                .environment(\.askInSideChat, { _ in Issue.record("Prompts cannot ask") })
        }, width: 620, height: 320)
        defer { view.close() }
        try await view.wait(for: "all messages") { view.views(ChatMessageHitArea.Area.self).count == 3 }
        #expect(view.views(ChatSelectableText.TextView.self).isEmpty)
    }

    @Test(arguments: [true, false])
    func actionUsesExactlyTheSelectedVisibleSentenceAndKeepsItsSource(pointer: Bool) async throws {
        try await PromptTrackingLoop().run { try await askAboutSentence(pointer: pointer) }
    }

    private func askAboutSentence(pointer: Bool) async throws {
        var quotes = [String]()
        let content = ChatMessageRows(messages: [reply])
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .chatMessageSurface()
            .environment(\.askInSideChat, { quotes.append($0) })
            .environment(\.accessibilityEnabled, true)
        let view = HostedView(content, width: 620, height: 200)
        defer { view.close() }
        view.window.simulatesKeyWindow = true
        try await view.wait(for: "native answer") { !view.views(ChatSelectableText.TextView.self).isEmpty }
        let text = try #require(view.views(ChatSelectableText.TextView.self).first)
        let sentence = "Café 🎨 reads Plan.md."
        let original = "Before. \(sentence) After."
        #expect(!text.isEditable && text.isSelectable)
        #expect(text.string == original)
        #expect(text.textStorage?.attribute(.link, at: (original as NSString).range(of: "Plan.md").location,
                                            effectiveRange: nil) == nil)
        #expect(!view.widgetElements().contains { ($0.label + $0.value + $0.help).contains("Private") })
        try #require(view.window.makeFirstResponder(text))
        func ask() -> HostedWidgetElement? { view.widgetElements().first { $0.id == "chat-selection-ask" } }
        #expect(ask() == nil)
        text.setSelectedRange((original as NSString).range(of: sentence))
        try await view.wait(for: "selection action") { ask() != nil }
        #expect(quotes.isEmpty)
        let button = try #require(ask())
        #expect(button.label == "Ask in Side Chat" && button.isEnabled)
        if pointer {
            let frame = try #require(button.frame)
            let rect = view.host.convert(view.window.convertFromScreen(frame), from: nil)
            try view.clickMessage(CGPoint(x: rect.midX, y: rect.midY))
        } else {
            try button.press()
        }
        try await view.wait(for: "quoted sentence") { quotes == [sentence] }
        #expect(text.string == original)
        #expect(ChatMessageGroup(first: reply).copyText == reply.text)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        try await view.wait(for: "cleared selection") { ask() == nil }
    }

    @Test func clickingTheNativeLinkStillUsesThePreviewRoute() async throws {
        try await PromptTrackingLoop().run {
            let navigation = FilePreviewNavigation()
            let message = ChatMessage(id: "file", role: .assistant, text: "[Plan](/tmp/Private/Plan.md)")
            let view = HostedView(ChatMessageRows(messages: [message])
                .filePreviewLinks(for: AgentFixture.target("leaf"))
                .chatMessageSurface()
                .environment(navigation)
                .environment(\.askInSideChat, { _ in Issue.record("A link click must not ask") }))
            defer { view.close() }
            view.window.simulatesKeyWindow = true
            try await view.wait(for: "selectable link") { !view.views(ChatSelectableText.TextView.self).isEmpty }
            let text = try #require(view.views(ChatSelectableText.TextView.self).first)
            let frame = text.convert(text.bounds, to: view.host)
            try view.clickMessage(CGPoint(x: frame.minX + 8, y: frame.midY))
            try await view.wait(for: "normal file action") { navigation.current?.request.path == "/tmp/Private/Plan.md" }
            #expect(!view.views(ChatMessageHitArea.Area.self).contains { $0.action == nil })
        }
    }

    @Test func expiredOrEmptySelectionDoesNotQuoteAnotherPassage() async throws {
        let view = HostedView(ChatMessageRows(messages: [reply]).chatMessageSurface()
            .environment(\.askInSideChat, { _ in Issue.record("Must not ask automatically") }))
        defer { view.close() }
        try await view.wait(for: "selectable text") { !view.views(ChatSelectableText.TextView.self).isEmpty }
        let text = try #require(view.views(ChatSelectableText.TextView.self).first)
        try #require(view.window.makeFirstResponder(text))
        text.setSelectedRange(NSRange(location: 7, length: 1))
        #expect(AnswerSelection(in: text) == nil)
        text.setSelectedRange(NSRange(location: 0, length: 6))
        let old = try #require(AnswerSelection(in: text))
        text.setSelectedRange(NSRange(location: 8, length: 4))
        old.ask { _ in Issue.record("Stale selection") }
        try #require(view.window.makeFirstResponder(nil))
        #expect(AnswerSelection(in: text) == nil)
    }

    @Test func buttonFitsNearTheTopAndRightWithoutFollowingAnOffscreenSelection() {
        let viewport = CGSize(width: 180, height: 90)
        let line = CGRect(x: 176, y: 1, width: 4, height: 18)
        #expect(AnswerSelectionAnchor.position(for: line, in: viewport) == CGPoint(x: 165, y: 38))
        #expect(AnswerSelectionAnchor.position(for: line.offsetBy(dx: -176, dy: 50), in: viewport)
            == CGPoint(x: 15, y: 32))
        #expect(AnswerSelectionAnchor.position(for: line.offsetBy(dx: 0, dy: 95), in: viewport) == nil)
    }
}
