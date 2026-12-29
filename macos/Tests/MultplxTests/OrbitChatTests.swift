import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@Suite @MainActor struct OrbitChatTests {
    @Test func homeResumeUnpausesOnlyTheReviewedEmptyStopAndLeavesTheDraftAlone() async throws {
        var stopped = ChatFixture.agent(state: "interrupted", turn: nil)
        stopped.paused = true
        stopped.canResumeChat = true
        stopped.hasPendingEffects = false
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([stopped]))
        let draft = chat.drafts.drafts(for: stopped.target).draft
        draft.text = "Keep this draft"
        let intent = try #require(chat.homeResume(for: stopped))
        #expect(!chat.canSend(stopped))
        let idle = ChatFixture.agent(state: "idle", turn: nil)
        await peer.afterWrite(ChatFixture.projection([idle], cursor: 3))
        try await chat.resumeFromHome(intent)
        #expect(chat.canSend(idle))
        #expect(draft.text == "Keep this draft")
        await #expect(throws: NativeHostError.self) { try await chat.resumeFromHome(intent) }
        let writes = await peer.writes
        #expect(writes.map(\.op) == ["resume_chat"])
        #expect(writes.first?.target == stopped.target)
        #expect(writes.first?.text == nil && writes.first?.attachments == nil)
    }

    @Test func homeResumeKeepsLegacyPausesUnsettledWorkAndLocalFailuresOnReview() async throws {
        var stopped = ChatFixture.agent(state: "interrupted", turn: nil)
        stopped.paused = true
        stopped.hasPendingEffects = false
        let (legacy, _) = try await ChatFixture.open(ChatFixture.projection([stopped]))
        #expect(legacy.homeResume(for: stopped) == nil)
        stopped.canResumeChat = true
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([stopped]))
        let intent = try #require(chat.homeResume(for: stopped))
        let drafts = chat.drafts.drafts(for: stopped.target)
        drafts.draft.deliveryID = "unconfirmed"
        #expect(chat.homeResume(for: stopped) == nil)
        await #expect(throws: NativeHostError.self) { try await chat.resumeFromHome(intent) }
        #expect(await peer.writes.isEmpty)
        var pending = stopped
        pending.hasPendingEffects = true
        var queued = stopped
        queued.queue = [NativeQueueItem(id: "late", text: "Retained", held: true)]
        for changed in [pending, queued] {
            let (updated, transport) = try await ChatFixture.open(ChatFixture.projection([changed]))
            #expect(updated.homeResume(for: changed) == nil)
            await #expect(throws: NativeHostError.self) { try await updated.resume(changed.target, reviewed: intent) }
            #expect(await transport.writes.isEmpty)
        }
    }

    @Test func failedWorkerPreservesDraftAndHomeReviewOnlyExpandsTheSavedQueue() async throws {
        var main = ChatFixture.agent(state: "failed", turn: nil)
        main.paused = true
        main.queue = [NativeQueueItem(id: "retained", text: "Original request", held: false)]
        let worker = ChatFixture.agent("worker", state: "failed", turn: nil)
        let (chat, peer) = try await ChatFixture.open(ChatFixture.projection([main, worker]))
        #expect(main.homeReviewLabel == "Failed · Queue paused · 1 message saved · Review queue")
        #expect(!chat.canSend(main) && !chat.canSend(worker))
        #expect(worker.isFailedWorker && !chat.showsComposer(for: worker))
        let drafts = chat.drafts.drafts(for: worker.target)
        drafts.draft.text = "Worker draft"
        #expect(chat.showsComposer(for: worker) && !chat.canSend(worker))
        let home = chat.drafts.drafts(for: main.target)
        var changed = main
        changed.queue = []
        chat.prepareQueueReview(changed)
        #expect(!home.expanded)
        chat.prepareQueueReview(main)
        #expect(home.expanded && home.draft.text.isEmpty)
        #expect(drafts.draft.text == "Worker draft" && !drafts.expanded)
        #expect(chat.main?.queue == main.queue)
        #expect(await peer.writes.isEmpty)
    }

    @Test(arguments: [ColorScheme.light, .dark], [1, 2])
    func homeRepliesKeepContrastWithAutomaticAndCustomizedColors(scheme: ColorScheme, scale: Int) throws {
        let message = ChatMessage(id: "reply", role: .assistant, text: "The new payment form is ready for review.")
        for (text, background) in [(-1, -1), (0xFFFFFF, 0x123456), (0x222222, 0xFFF2D9), (0, 0)] {
            let palette = ChatPalette(text: text, background: background, scheme: scheme)
            let row = ChatMessageView(group: ChatMessageGroup(first: message), assistant: "Reviewer",
                                      openConversation: {}, homeStrip: true) { EmptyView() }
                .environment(\.chatPalette, palette.customized ? palette : nil)
                .environment(\.colorScheme, scheme)
                .environment(\.displayScale, CGFloat(scale))
                .frame(width: 380, height: 20)
            let view = HostedView(row, width: 380, height: 20)
            defer { view.close() }
            view.window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            view.host.layoutSubtreeIfNeeded()
            // AppKit's default cache uses the current display profile, but
            // colorAt can return its samples tagged Generic RGB. Draw into
            // sRGB and read the original bytes to match the stored palette.
            let buffer = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 380 * scale, pixelsHigh: 20 * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let bitmap = try #require(buffer.retagging(with: .sRGB))
            bitmap.size = view.host.bounds.size
            view.host.cacheDisplay(in: view.host.bounds, to: bitmap)
            func pixel(_ x: Int, _ y: Int) -> ChatRGB? {
                var rgba = [Int](repeating: 0, count: 4)
                bitmap.getPixel(&rgba, atX: x, y: y)
                guard rgba[3] == 255 else { return nil }
                return ChatRGB((rgba[0] << 16) | (rgba[1] << 8) | rgba[2])
            }
            let surface = try #require(pixel(360 * scale, 10 * scale))
            if palette.customized {
                #expect(surface == palette.background)
            } else {
                #expect(surface != palette.background)
            }
            #expect(surface.contrast(with: palette.text) >= 4.5)
            let readable = (10 * scale..<220 * scale).filter { x in
                (2 * scale..<18 * scale).contains { y in
                    (pixel(x, y)?.contrast(with: surface) ?? 0) >= 4.5
                }
            }
            #expect(readable.count > 10 * scale)
        }
    }

    @Test func homeTranscriptLeavesRoomForInputAndRemainsAccessibleDuringOverflow() {
        #expect(OrbitHomeChat.transcriptHeight(175, inputHeight: 62, maximumHeight: nil) == 175)
        #expect(OrbitHomeChat.transcriptHeight(25, inputHeight: 62, maximumHeight: 175) == 25)
        #expect(OrbitHomeChat.transcriptHeight(175, inputHeight: 62, maximumHeight: 175) == 105)
        #expect(OrbitHomeChat.transcriptHeight(175, inputHeight: 142, maximumHeight: 175) == 25)
        #expect(OrbitHomeChat.transcriptHeight(175, inputHeight: 142, maximumHeight: 144) == 22)
        #expect(OrbitHomeChat.transcriptHeight(175, inputHeight: 62, maximumHeight: 300) == 175)
    }

    @Test func homeFitsTheComposerAndReferenceAtFractionalZoom() {
        // A single recent pair and the empty composer occupy 149.5 backing
        // pixels on a 1x screen at 130%. The scroll document needs 150.
        for scale: CGFloat in [1.3, 2.6] {
            let margin = WorkspaceDockLayout.preferredGutter
            let plainInset = OrbitHomeChat.bottomInset(margin, transcript: 45, inputHeight: 62,
                                                       maximumHeight: 137, displayScale: scale)
            let plain = OrbitHomeChat.viewportHeight(115, transcript: 45, inputHeight: 62,
                                                     maximumHeight: 137 - plainInset, displayScale: scale)
            #expect(plain * scale == ceil(115 * scale))
            let inset = OrbitHomeChat.bottomInset(margin, transcript: 45, inputHeight: 97,
                                                  maximumHeight: 137, displayScale: scale)
            let recent = OrbitHomeChat.transcriptHeight(45, inputHeight: 97, maximumHeight: 137 - inset)
            let dock = OrbitHomeChat.viewportHeight(115, transcript: recent, inputHeight: 97,
                                                    maximumHeight: 137 - inset, displayScale: scale)
            #expect(inset > 0 && inset < plainInset && plainInset <= margin)
            #expect(recent >= 22 && recent < 23)
            #expect(recent + 8 + 97 <= dock && dock + inset <= 137)
        }
    }

    @Test func homeFitsTheCurrentRowsWhenTheMeasuredDockPredatesAChatReply() {
        let input: CGFloat = 62
        let previous: CGFloat = 115
        for limit: CGFloat in [144, 157, 288] {
            let transcript = OrbitHomeChat.transcriptHeight(120, inputHeight: input, maximumHeight: limit)
            let height = OrbitHomeChat.viewportHeight(previous, transcript: transcript, inputHeight: input,
                                                     maximumHeight: limit)
            #expect(height == min(limit, 120 + 8 + input))
        }
        // Keep the short form, extra notices and real overflow independent.
        #expect(OrbitHomeChat.viewportHeight(115, transcript: 45, inputHeight: input, maximumHeight: 144) == 115)
        #expect(OrbitHomeChat.viewportHeight(155, transcript: 45, inputHeight: input, maximumHeight: 260) == 155)
        #expect(OrbitHomeChat.viewportHeight(115, transcript: 44, inputHeight: 150, maximumHeight: 144) == 144)
    }

    @Test func boundedDockKeepsTheSameEditorForGrowingAndShrinkingDrafts() async throws {
        var main = ChatFixture.agent(state: "idle", turn: nil)
        main.messages = (1...4).map {
            NativeMessage(id: "line-\($0)", role: $0.isMultiple(of: 2) ? "assistant" : "user",
                          text: "Message \($0)", status: "completed")
        }
        let projection = ChatFixture.projection([main])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let peer = ChatPeer(projection)
        let host = NativeHostStore(home: directory.appending(path: "home"), transport: peer)
        let workspace = Workspace(demo: true, host: host)
        workspace.chat.bind(host: host)
        await host.refresh()
        let snapshot = try PortfolioSnapshot(native: projection, home: host.home)
        let draft = workspace.chat.drafts.drafts(for: main.target).draft
        // A native scroll area can flatten its SwiftUI accessibility group.
        // Measure the mounted dock itself, including its overflow viewport.
        final class Measurement { var height: CGFloat = 0 }
        let dockSize = Measurement()
        let dock = OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: .constant(false),
                                 maximumHeight: 150)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { dockSize.height = $0 }
            .environment(workspace).environment(host).environment(\.accessibilityEnabled, true)
        let view = HostedView(dock, width: 450, height: 300)
        defer { view.close() }
        func editor() -> NSTextView? { view.views(NSTextView.self).first { $0.isEditable } }
        try await view.wait(for: "mounted home draft") { editor() != nil }
        let field = try #require(editor())
        for text in [String(repeating: "Long draft line.\n", count: 12), "Keep this draft"] {
            draft.text = text
            try await view.wait(for: "draft in the bounded editor") {
                let height = field.enclosingScrollView?.frame.height ?? 0
                return editor() === field && field.string == text && (text.contains("\n") ? height > 100 : height < 40)
            }
            #expect(dockSize.height > 0 && dockSize.height <= 150)
            #expect(view.views(ChatMessageHitArea.Area.self).count == 4)
        }
        #expect(await peer.writes.isEmpty)
    }

    @Test func homeComposerStaysCenteredAndClearOfTheOverflowTrack() async throws {
        let main = ChatFixture.agent(state: "idle", turn: nil)
        let projection = ChatFixture.projection([main])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = NativeHostStore(home: directory.appending(path: "home"), transport: ChatPeer(projection))
        let workspace = Workspace(demo: true, host: host)
        workspace.chat.bind(host: host)
        await host.refresh()
        let snapshot = try PortfolioSnapshot(native: projection, home: host.home)
        let draft = workspace.chat.drafts.drafts(for: main.target).draft
        // Mount with a tall draft so the scroller gets installed after
        // SwiftUI has already laid out an overflowing document.
        let multiline = String(repeating: "Long draft line.\n", count: 12)
        draft.text = multiline
        func dock(height: CGFloat) -> some View {
            OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: .constant(false),
                          maximumHeight: height)
                .environment(workspace).environment(host).environment(\.accessibilityEnabled, true)
        }
        let wide: CGFloat = 540
        let view = HostedView(dock(height: 150), width: wide, height: 300)
        defer { view.close() }
        let editor = try #require(view.views(NSTextView.self).first { $0.isEditable })
        let scroll = try #require(editor.enclosingScrollView?.enclosingScrollView)
        for (width, text) in [(wide, multiline), (wide, "Next"), (396, multiline), (wide, multiline)] {
            view.window.setContentSize(CGSize(width: width, height: 300))
            draft.text = text
            try await view.wait(for: "Home overflow at \(width) with \(text.count) characters") {
                view.host.layoutSubtreeIfNeeded()
                guard let bar = scroll.verticalScroller as? AstraScroller else { return false }
                return editor.string == text && bar.isHidden == (text != multiline)
            }
            let clip = scroll.contentView.convert(scroll.contentView.bounds, to: view.host)
            let elements = view.widgetElements()
            func frame(_ id: String) throws -> CGRect {
                let screen = try #require(elements.first { $0.id == id }?.frame)
                return view.host.convert(view.window.convertFromScreen(screen), from: nil)
            }
            let composer = try frame("chat-composer-container")
            let add = try frame("chat-composer-attach")
            let send = try frame("chat-composer-send")
            #expect(composer.minX >= clip.minX && composer.maxX <= clip.maxX)
            #expect(abs(composer.midX - view.host.bounds.midX) < 1)
            if width == wide { #expect(abs(composer.width - ComposerMetrics.homeWidth) < 1) }
            #expect(clip.contains(send))
            let leading = add.minX - composer.minX
            let trailing = composer.maxX - send.maxX
            #expect(trailing > 0 && abs(leading - trailing) < 1)
        }
        // A smaller viewport must follow the footer when a tall draft was
        // already at the end. Keep the same native editor and its scroll view.
        view.host.rootView = dock(height: 125)
        try await view.wait(for: "footer after shrinking the overflowing dock") {
            view.host.layoutSubtreeIfNeeded()
            guard let document = scroll.documentView else { return false }
            let bounds = scroll.contentView.bounds
            return bounds.height <= 125 && abs(bounds.maxY - document.frame.maxY) < 1
        }
        #expect(editor.window === view.window && editor.string == multiline)
        #expect(editor.enclosingScrollView?.enclosingScrollView === scroll)
    }

    @Test func homeRetainsTheLastFourMessagesInDeliveryOrder() {
        let text = "  Please review\nKeep it small.\n"
        let rows = [
            ChatMessage(id: "a", role: .assistant, text: "Ready"),
            ChatMessage(id: "b", role: .user, text: text),
            ChatMessage(id: "c", role: .assistant, text: "Reading", timestamp: .distantFuture),
            ChatMessage(id: "d", role: .assistant, text: ""),
            ChatMessage(id: "e", role: .recovery, text: "Check delivery"),
            ChatMessage(id: "f", role: .assistant, text: "Reviewed", timestamp: .distantPast),
            ChatMessage(id: "g", role: .user, text: text, status: "sending")
        ]
        let recent = ChatTranscript.recent(rows)
        #expect(recent.map(\.id) == ["b", "c", "f", "g"])
        #expect(recent.first?.promptPreview == "Please review…")
        #expect(recent.last?.text == text)
        #expect(ChatTranscript.recent([]).isEmpty)
    }

    @Test func floatingDetailsStayAlignedToTheirMessageAndOutOfTheComposer() {
        let bounds = CGRect(x: 5, y: 4, width: 350, height: 280)
        let size = CGSize(width: 200, height: 40)
        let upper = CGRect(x: 230, y: 1, width: 105, height: 22)
        let lower = CGRect(x: 12, y: 218, width: 320, height: 22)
        #expect(ChatTrayLayout(row: upper, compact: false, trailing: true).origin(in: bounds, size: size)
                == CGPoint(x: 140, y: 33))
        #expect(ChatTrayLayout(row: lower, compact: false, trailing: false).origin(in: bounds, size: size)
                == CGPoint(x: 17, y: 176))
        #expect(ChatTrayLayout(row: lower, compact: true, trailing: true).origin(in: bounds, size: size)
                == CGPoint(x: 137, y: -42))
    }

    @Test func finalReplyUsesEmptySpaceBelowTheTranscriptWhenItsTrayFits() {
        let reply = CGRect(x: 24, y: 184, width: 330, height: 40)
        let tray = CGSize(width: 240, height: 38)
        let layout = ChatTrayLayout(row: reply, compact: false, trailing: false, transcriptEnd: reply.maxY)
        let roomy = CGRect(x: 0, y: 0, width: 400, height: 320)
        let tight = CGRect(x: 0, y: 0, width: 400, height: 242)
        #expect(layout.origin(in: roomy, size: tray).y == reply.maxY + 6)
        #expect(layout.origin(in: tight, size: tray).y + tray.height == reply.minY - 6)
    }

    @Test func homeMountsOnlyRecentMainMessagesAndKeepsTheHeldEditInFullChat() async throws {
        var main = ChatFixture.agent()
        let held = NativeQueueItem(id: "held", text: "Editing pending input", held: true)
        main.queue = [held]
        main.messages = (1...6).map {
            NativeMessage(id: "message-\($0)", role: $0.isMultiple(of: 2) ? "assistant" : "user",
                          text: "Message \($0)", status: "completed")
        }
        main.messages.append(.init(id: "long", role: "user",
                                   text: String(repeating: "Compare the two options.\n", count: 14),
                                   status: "completed"))
        let worker = ChatFixture.agent("reviewer")
        let projection = ChatFixture.projection([main, worker])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let peer = ChatPeer(projection)
        let host = NativeHostStore(home: directory.appending(path: "home"), transport: peer)
        let workspace = Workspace(demo: true, host: host)
        workspace.chat.bind(host: host)
        await host.refresh()
        let snapshot = try PortfolioSnapshot(native: projection, home: host.home)
        let drafts = workspace.chat.drafts.drafts(for: main.target)
        drafts.draft.text = "Ordinary input"
        drafts.beginEditing(held)
        let reviewer = workspace.chat.drafts.drafts(for: worker.target)
        reviewer.draft.text = "Review input"

        let home = HostedView(OrbitHomeChat(workspace: workspace, snapshot: snapshot, hasDraft: .constant(false))
            .environment(workspace).environment(host), width: 430, height: 400)
        defer { home.close() }
        try await home.wait(for: "home transcript") { home.views(ChatMessageHitArea.Area.self).count == 4 }
        try await home.wait(for: "home draft") {
            home.views(NSTextView.self).contains { $0.isEditable && $0.string == "Ordinary input" }
        }
        func lastFrame() throws -> CGRect {
            try #require(home.views(ChatMessageHitArea.Area.self).map {
                $0.convert($0.bounds, to: home.host)
            }.max { $0.maxY < $1.maxY })
        }
        let collapsed = try lastFrame()
        try home.click(CGPoint(x: collapsed.maxX + 15, y: collapsed.minY + 11))
        try await home.wait(for: "long home prompt expanded") {
            home.views(ChatMessageHitArea.Area.self).contains { $0.bounds.height > 70 }
        }
        let expanded = try lastFrame()
        try home.click(CGPoint(x: expanded.maxX + 15, y: expanded.minY + 11))
        try await home.wait(for: "long home prompt collapsed") {
            home.views(ChatMessageHitArea.Area.self).allSatisfy { $0.bounds.height < 30 }
        }
        for (agent, expected) in [(main, held.text), (worker, "Review input")] {
            let full = HostedView(NativeChatConversation(controller: workspace.chat, agent: agent, writable: true),
                                  width: 500, height: 670)
            defer { full.close() }
            try await full.wait(for: "scoped draft") {
                full.views(NSTextView.self).contains { $0.isEditable && $0.string == expected }
            }
        }
        #expect(drafts.draft.text == "Ordinary input")
        #expect(drafts.current.text == held.text)
        #expect(reviewer.current.text == "Review input")
        #expect(await peer.writes.isEmpty)
    }
}
