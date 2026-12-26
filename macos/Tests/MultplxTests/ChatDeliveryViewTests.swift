import SwiftUI
import Testing
@testable import Multplx

@Suite(.serialized) @MainActor
struct ChatDeliveryViewTests {
    @Test func promptIdentityAndScrollFollowNewSubmissionsOnly() {
        let drafts = ChatDrafts()
        let owner = ObjectIdentifier(drafts)
        let before = ChatSubmissionAnchor(owner: owner, id: nil)
        let first = ChatSubmissionAnchor(owner: owner, id: "a")
        let next = ChatSubmissionAnchor(owner: owner, id: "b")
        let pending = ChatMessage(id: "a", role: .user, text: "Again", localDelivery: .pending)
        let accepted = ChatMessage(id: "a", role: .user, text: "Again", status: "starting")
        let second = ChatMessage(id: "b", role: .user, text: "Again", localDelivery: .sending)
        #expect(first.destination(after: before, in: [pending]) == "a")
        #expect(first.destination(after: first, in: [accepted]) == nil)
        #expect(next.destination(after: first, in: [accepted, second]) == "b")
        #expect(next.destination(after: first, in: [accepted]) == nil)
        #expect(next.destination(after: first, in: [ChatMessage(id: "b", role: .assistant, text: "Again")]) == nil)
        let other = ChatDrafts()
        let switched = ChatSubmissionAnchor(owner: ObjectIdentifier(other), id: "b")
        #expect(switched.destination(after: first, in: [second]) == nil)
        #expect(ChatMessageGroup.rows([pending, second]).map(\.id) == ChatMessageGroup.rows([accepted, second]).map(\.id))
        #expect(accepted.deliveryLabel == nil)
        #expect(!accepted.showsProgress)
        #expect(ChatMessage(id: "a", role: .user, text: "Again", status: "sent").deliveryLabel == nil)
    }

    @Test func localStateTakesPriorityOverHostHintsAndKeepsUnrecoverableAttachmentsVisible() {
        let labels: [ChatDeliveryState: String?] = [
            .pending: nil, .sending: nil, .queued: nil, .accepted: nil,
            .failed: "Failed", .uncertain: "Delivery unconfirmed", .checking: "Checking…"
        ]
        for (state, expected) in labels {
            let message = ChatMessage(id: "item", role: .user, text: "", hasUnrestorableInput: true,
                                      status: "sent", localDelivery: state)
            #expect(message.deliveryLabel == expected)
            #expect(message.inQueue == (state == .queued))
            #expect(message.promptPreview == "Attachment unavailable")
            #expect(message.needsRecovery == (state == .failed || state == .uncertain))
            #expect(ChatTranscript.recent([message]) == [message])
            #expect(ChatReplay.unavailableReason(for: message) != nil)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func progressLeavesTheTextAndDisclosureFixed(compact: Bool, long: Bool) async throws {
        let agent = ChatFixture.agent(state: "idle", turn: nil)
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent]))
        let text = long ? String(repeating: "Review the latest changes. ", count: 12) : "Review changes"
        let sent = ChatMessage(id: "stable", role: .user, text: text, status: "sent")
        var rendered: ChatMessage?
        func row(_ message: ChatMessage) -> some View {
            ChatMessageView(group: ChatMessageGroup(first: message), assistant: agent.name,
                            openConversation: compact ? {} : nil, homeStrip: compact) {
                ConversationMessageActions(controller: chat, agent: agent, message: message)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.accessibilityEnabled, true)
            .onChange(of: message, initial: true) { _, value in rendered = value }
        }

        let view = HostedView(row(sent), width: compact ? 302 : 720, height: 180)
        defer { view.close() }
        func frame(_ id: String) throws -> CGRect {
            let screen = try #require(view.widgetElements().first { $0.id == id }?.frame)
            return view.host.convert(view.window.convertFromScreen(screen), from: nil)
        }
        try await view.wait(for: "settled prompt") { rendered == sent }
        let area = try #require(view.views(ChatMessageHitArea.Area.self).first)
        let original = area.convert(area.bounds, to: view.host)
        let disclosure = try frame("chat-message-expand")
        let phases: [ChatDeliveryState] = [.pending, .sending, .queued, .checking, .accepted]
        var sequence = phases.map { ChatMessage(id: sent.id, role: .user, text: text, localDelivery: $0) }
        for status in ["starting", "sending", "queued", "steer_pending", "steer_submitted", "steer_accepted"] {
            sequence.append(ChatMessage(id: sent.id, role: .user, text: text, status: status))
        }
        sequence.append(sent)
        for message in sequence {
            view.host.rootView = row(message)
            try await view.wait(for: "delivery state") { rendered == message }
            let button = try frame("chat-message-expand")
            #expect(view.views(ChatMessageHitArea.Area.self).first === area)
            #expect(area.convert(area.bounds, to: view.host) == original)
            #expect(button == disclosure)
            #expect(message.showsProgress == (message.localDelivery == .checking))
            if message.localDelivery == .checking {
                let label = try frame("chat-message-status")
                #expect(view.host.bounds.contains(label))
                #expect(!label.intersects(original))
                #expect(!label.intersects(disclosure))
            } else {
                #expect(!view.widgetElements().contains { $0.id == "chat-message-status" || $0.id == "chat-delivery-check" })
            }
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: [false, true])
    func promptSurvivesAcknowledgementsAndOnlyOffersSafeRecovery(compact: Bool) async throws {
        let agent = ChatFixture.agent(state: "idle", turn: nil)
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([agent]))
        let drafts = chat.drafts.drafts(for: agent.target)
        let item = ChatDelivery(id: "attempt", text: "Review this\nSecond line", attachments: [], timestamp: .now)
        try drafts.stage(item, from: nil, replacing: nil)
        let view = HostedView(DeliveryRow(chat: chat, agent: agent, compact: compact)
            .environment(\.accessibilityEnabled, true), width: compact ? 325 : 540, height: 250)
        defer { view.close() }
        func button(_ id: String) -> HostedWidgetElement? {
            view.widgetElements().first { $0.id == id && $0.role == .button }
        }
        try await view.wait(for: "prompt") { button("chat-message-expand") != nil }
        let area = try #require(view.views(ChatMessageHitArea.Area.self).first)
        try #require(button("chat-message-expand")).press()
        try await view.wait(for: "expanded prompt") { button("chat-message-expand")?.label == "Collapse prompt" }
        #expect(view.views(ChatMessageHitArea.Area.self).first === area, "Prompt expansion replaced its hit target")
        #expect(button("chat-delivery-retry") == nil)
        for stage: ChatDeliveryState in [.queued, .accepted, .uncertain] {
            let current = try #require(drafts.deliveries.first?.state)
            try #require(drafts.transition(item.id, from: [current], to: stage))
            if stage == .accepted || stage == .queued {
                try await view.wait(for: "acknowledgement hidden") { button("chat-delivery-check") == nil }
                area.action?()
                try await view.wait(for: "delivery check in message details") { button("chat-delivery-check") != nil }
                #expect(view.widgetElements().contains { $0.id == "chat-message-queued" } == (stage == .queued))
                let check = try #require(button("chat-delivery-check"))
                #expect(check.isEnabled)
                let checkFrame = try #require(check.frame)
                let disclosureFrame = try #require(button("chat-message-expand")?.frame)
                #expect(!checkFrame.intersects(disclosureFrame))
                area.action?()
                try await view.wait(for: "closed details") { button("chat-delivery-check") == nil }
            } else {
                try await view.wait(for: "delivery check") { button("chat-delivery-check") != nil }
            }
            #expect(view.views(ChatMessageHitArea.Area.self).first === area, "Changed target for \(stage)")
            #expect(button("chat-delivery-retry") == nil)
            #expect(button("chat-delivery-remove") == nil)
            #expect(button("chat-delivery-edit") == nil)
        }
        try #require(drafts.transition(item.id, from: [.uncertain], to: .checking))
        try await view.wait(for: "checking") { button("chat-delivery-check") == nil }
        try #require(drafts.transition(item.id, from: [.checking], to: .failed, detail: "Try again."))
        try await view.wait(for: "inline recovery") { button("chat-delivery-edit") != nil }
        #expect(button("chat-delivery-check") == nil)
        #expect(button("chat-delivery-retry")?.isEnabled == true)
        #expect(button("chat-delivery-remove")?.isEnabled == true)
        #expect(button("chat-message-expand")?.label == "Collapse prompt")
        #expect(view.views(ChatMessageHitArea.Area.self).first === area)
        try #require(button("chat-delivery-edit")).press()
        try await view.wait(for: "restored draft") { drafts.draft.text == item.text }
        #expect(drafts.deliveries.isEmpty)

        let missing = ChatDelivery(id: "missing", text: "", attachments: [], timestamp: .now,
                                   state: .failed, missingAttachment: true)
        try drafts.stage(missing, from: nil, replacing: nil)
        try await view.wait(for: "missing attachment") {
            button("chat-delivery-retry")?.isEnabled == false && button("chat-delivery-edit")?.isEnabled == true
        }
        try #require(button("chat-delivery-remove")).press()
        try await view.wait(for: "removed failure") { drafts.deliveries.isEmpty }
        #expect(drafts.draft.text == item.text)
        #expect(await peer.writes.isEmpty)
    }
}

private struct DeliveryRow: View {
    let chat: ChatController
    let agent: NativeAgent
    let compact: Bool

    var body: some View {
        let drafts = chat.drafts.drafts(for: agent.target)
        ForEach(drafts.deliveries) { item in
            let message = item.row(in: agent)
            ChatMessageView(group: ChatMessageGroup(first: message), assistant: agent.name,
                            openConversation: compact ? {} : nil, homeStrip: compact) {
                ConversationMessageActions(controller: chat, agent: agent, message: message)
            }
        }
        .chatMessageSurface(compact: compact)
    }
}
