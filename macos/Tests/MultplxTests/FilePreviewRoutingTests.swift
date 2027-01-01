import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@MainActor @Suite(.serialized)
struct FilePreviewRoutingTests {
    @Test func linkedNamesKeepLocalDestinationsAndExactMessageSource() throws {
        let cases = [
            ("[Plan](/tmp/My%20Plan.md)", "Plan · My Plan.md", "/tmp/My%20Plan.md"),
            ("[Plan](</tmp/My Plan.md>)", "Plan · My Plan.md", "/tmp/My%20Plan.md"),
            ("[Plan](/tmp/My Plan.md)", "Plan · My Plan.md", "/tmp/My%20Plan.md"),
            (#"[Plan](/tmp/My\ Plan.md)"#, "Plan · My Plan.md", "/tmp/My%20Plan.md"),
            ("[Plan](reports/My Plan.md)", "Plan · My Plan.md", "reports/My%20Plan.md"),
            ("[A/B](./details.md#cost)", "A/B · details.md", "./details.md#cost"),
            ("[Code](notes.swift:42:3)", "Code · notes.swift:42", "notes.swift:42:3"),
            ("![Chart](/tmp/plot.png)", "Chart · plot.png", "/tmp/plot.png"),
            ("<file:///tmp/a%20b.md>", "a b.md", "file:///tmp/a%20b.md"),
            ("file:///tmp/chart.html", "chart.html", "file:///tmp/chart.html"),
            ("`/tmp/Café Day.md`", "Café Day.md", "/tmp/Caf%C3%A9%20Day.md"),
            ("`src/test.swift:5`", "test.swift:5", "src/test.swift:5"),
            ("`/Users/example/Library/Application Support/Workspace/scratch/abc/report.html`", "report.html",
             "/Users/example/Library/Application%20Support/Workspace/scratch/abc/report.html"),
            ("[Plan](https://example.invalid/file.md)", "Plan", "https://example.invalid/file.md"),
            ("[https://example.org](/tmp/Payroll.txt)", "Payroll.txt", "/tmp/Payroll.txt"),
            ("[/tmp/Plan.md](/tmp/Payroll.txt)", "Payroll.txt", "/tmp/Payroll.txt"),
            ("[Plan.md](/tmp/Payroll%232.txt)", "Payroll#2.txt", "/tmp/Payroll%232.txt"),
            ("[Totals](/tmp/Budget (final).md)", "Totals · Budget (final).md", "/tmp/Budget%20(final).md"),
            ("[Notes](./notes%2520archive.md)", "Notes · notes%20archive.md", "./notes%2520archive.md")
        ]
        for (source, title, target) in cases {
            let message = ChatMessage(id: "reply", role: .assistant, text: source)
            for label in [message.homeAnswerPreview, message.answerPreview] {
                let displayed = label.chatInlineText
                #expect(String(displayed.characters) == title)
                #expect(displayed.runs.compactMap { $0.link?.absoluteString } == [target])
            }
            #expect(ChatMessageGroup(first: message).copyText == source)
        }
        #expect(MarkdownHeading("How it works!") == MarkdownHeading("how-it-works"))
    }

    @Test func nativeWebLinksAndPlainCommandsStayDistinctFromLocalFiles() throws {
        let source = "See /tmp/out.md, `git checkout index.md`, `/tmp/main.swift:4` and [repo](https://example.invalid/src/main.swift)."
        let block = try #require(ChatMarkdownBlock.parse(source).first)
        let visible = block.text.chatInlineText
        #expect(String(visible.characters) == "See out.md, git checkout index.md, main.swift:4 and repo.")
        let urls = visible.runs.compactMap(\.link)
        #expect(urls.map(\.absoluteString) == ["/tmp/out.md", "/tmp/main.swift:4", "https://example.invalid/src/main.swift"])
        #expect(urls.map(ChatFileLinks.isWeb) == [false, false, true])
        let unsupported = try #require(URL(string: "javascript:alert(1)"))
        #expect(!ChatFileLinks.isWeb(unsupported))
        let cells = ChatMarkdownBlock.parse("Left | Right\n---|---\n[Plan](./plan.md) | 2").first?.rows
        #expect(cells?.last?.first?.chatInlineText.runs.first?.link?.absoluteString == "./plan.md")
    }

    @Test func receiptFieldsStayVerbatimAndInlineCommandsDoNotBecomeFileButtons() throws {
        let source = "Checks: passed\nScope: [Plan](docs/plan.md)\nUnfinished: /tmp/notes.txt\n- **literal**\n"
        let display = ChatFileLinks.display(AttributedString(source))
        #expect(String(display.characters) == "Checks: passed\nScope: plan.md\nUnfinished: notes.txt\n- **literal**\n")
        #expect(display.runs.compactMap { $0.link?.absoluteString } == ["docs/plan.md", "/tmp/notes.txt"])
        let commands = ["1.2.3", "./bin/mx run /tmp/report.md", "git checkout index.md", "/bin/sh script.sh",
                        "workspace.summary", "data.active", "user.profile.name", "widget.initialize"]
        for text in commands {
            let code = try #require(ChatMarkdownBlock.parse("\u{60}\(text)\u{60}").first?.text.chatInlineText)
            #expect(String(code.characters) == text)
            #expect(code.runs.allSatisfy { $0.link == nil })
        }
        for path in ["Package.swift", "field.counts.json", "plan.md", "report.PDF", "src/domain.rs",
                     "docs/data.active", "manual.customtype:23", "manual.customtype#start"] {
            let code = try #require(ChatMarkdownBlock.parse("\u{60}\(path)\u{60}").first?.text.chatInlineText)
            #expect(code.runs.contains { $0.link != nil }, "Missing inline file link for \(path)")
        }
        #expect(ChatFileLinks.actions(in: "[Source](workspace.summary)").count == 1)
    }

    @Test func receiptLinksDoNotAdoptAnotherAssignmentsWorkingDirectory() throws {
        let current = try #require(AgentFixture.portfolio().artifacts.first)
        let previous = try #require(AgentFixture.portfolio().artifacts.last)
        let previews = FilePreviewNavigation()
        previews.open(href: "notes.md", from: FilePreviewRequest(artifact: current))
        #expect(previews.current?.relativeLink?.agent == current.nativeTarget)
        previews.open(href: "notes.md", from: FilePreviewRequest(artifact: previous))
        #expect(previews.current?.relativeLink == nil)
        #expect(previews.current?.request.needsBaseDirectory == true)
    }

    @Test func navigationReturnsToTheOriginalSheetAndRejectsStaleCompletions() async throws {
        let previews = FilePreviewNavigation()
        var selection = true
        let sheet = previews.suspending(Binding(get: { selection }, set: { selection = $0 }))
        #expect(sheet.wrappedValue)
        previews.open(href: "one.md", agent: AgentFixture.target("leaf"))
        let first = try #require(previews.current)
        #expect(!sheet.wrappedValue)
        sheet.wrappedValue = false
        #expect(selection)
        previews.open(href: "diagram.html", from: FilePreviewRequest(target: "/tmp/artifacts/report.md"))
        await previews.resolve(first, host: nil)
        #expect(previews.current?.request.path == "/tmp/artifacts/diagram.html")
        #expect(previews.canGoBack)
        previews.back()
        #expect(previews.current?.id == first.id)
        previews.close()
        await previews.resolve(first, host: nil)
        #expect(!previews.isPresented)
        #expect(sheet.wrappedValue)
        sheet.wrappedValue = false
        #expect(!selection)
    }

    @Test func savedImageArtifactsReopenInTheGalleryWithoutAFilePath() throws {
        let image = ChatImageFixture.image(try ChatImageFixture.raster(), saved: true)
        var agent = ChatImageFixture.agent(image, name: "worker")
        agent.savedImages = [image]
        let artifact = try #require(agent.savedImageArtifacts.first)
        #expect(artifact.copyPath == nil)
        let previews = FilePreviewNavigation()
        previews.open(FilePreviewRequest(artifact: artifact))
        #expect(previews.expanded != nil && previews.current == nil)
        previews.close()
        #expect(!previews.isPresented)
    }

    @Test func expandedMediaCannotDismissAnotherPreview() throws {
        let previews = FilePreviewNavigation()
        var dismiss: (() -> Void)?
        func gallery(_ close: @escaping () -> Void) -> Text {
            dismiss = close
            return Text("Gallery")
        }
        previews.present(gallery)
        #expect(previews.isPresented && previews.current == nil)
        previews.open(href: "/tmp/unrelated.md")
        #expect(previews.current == nil)
        let close = try #require(dismiss)
        close()
        #expect(!previews.isPresented)
        previews.open(href: "/tmp/new.md")
        close()
        #expect(previews.current?.request.path == "/tmp/new.md")
    }

    @Test func taskArtifactOpensOverTheGraphAndReturnsToTheMountedAgent() async throws {
        let domain = "FilePreviewRoutingTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let workspace = Workspace(demo: true, welcomeDefaults: defaults)
        let snapshot = try #require(workspace.store.snapshot)
        let route = "/artifact/data/checkout/brief.md"
        let node = try #require(GraphModel(snapshot).nodes.first { node in
            node.task?.artifacts.contains(where: { $0.route == route }) == true
        })
        workspace.showAgent(node)
        let selection = try #require(workspace.sheet?.agent)
        selection.workspaceTab = .task
        let view = HostedView(WorkspaceView(workspace: workspace, registerWindow: { _ in }, restoreStatusItem: { "" })
            .defaultAppStorage(defaults).environment(\.accessibilityEnabled, true), width: 1120, height: 780)
        defer { view.close() }
        func brief() -> HostedWidgetElement? {
            view.widgetElements(scanVisibleContent: true).first { $0.role == .button && $0.help == "Accepted brief" }
        }
        try await view.wait(for: "agent task file") { brief()?.isEnabled == true }
        try #require(brief()).press()
        try await view.wait(for: "catalog document") { view.displayedText("Checkout task") != nil }
        #expect(workspace.filePreviews.current?.request.artifact == snapshot.artifacts.first { $0.route == route })
        #expect(view.window.attachedSheet == nil)
        #expect(!view.widgetElements().contains { $0.label == "Close conversation" && $0.isEnabled })
        try await view.pressWidget("Close preview")
        try await view.wait(for: "agent task file restored") { brief()?.isEnabled == true }
        #expect(workspace.sheet?.agent === selection)
        #expect(selection.workspaceTab == .task)
    }

    @Test func draftDocumentsOpenWithoutRemovingTheAttachment() async throws {
        let file = ChatAttachment(id: UUID(), name: "Project notes.txt",
                                  url: URL(fileURLWithPath: "/tmp/Project notes.txt"),
                                  isImage: false, byteCount: 4)
        var removed: ChatAttachment?
        let previews = FilePreviewNavigation()
        let view = HostedView(AttachmentRow(attachments: [file]) { removed = $0 }
            .environment(previews)
            .environment(\.accessibilityEnabled, true), width: 420, height: 100)
        defer { view.close() }
        try await view.pressWidget("Preview Project notes.txt")
        #expect(previews.current?.request.attachment == file)
        #expect(removed == nil)
        previews.close()
        try await view.pressWidget("Remove Project notes.txt")
        #expect(removed == file)
        #expect(!previews.isPresented)
    }

    @Test func sameWindowPreviewRestoresMessageActionsAfterDismissal() async throws {
        try await PromptTrackingLoop().run {
            for compact in [true, false] { try await self.clickReply(compact: compact) }
        }
    }

    private func clickReply(compact: Bool) async throws {
        let reply = ChatMessage(id: "preview", role: .assistant, text: "[Checkout task](/artifact/data/checkout/brief.md)")
        let previews = FilePreviewNavigation()
        let draft = PortfolioStore(preview: true)
        let open: (() -> Void)? = compact ? { Issue.record("A file click opened a conversation") } : nil
        let view = HostedView(ChatMessageView(group: ChatMessageGroup(first: reply), assistant: "Helper",
                                              openConversation: open, homeStrip: compact) { EmptyView() }
            .chatMessageSurface(compact: compact)
            .filePreviewLinks(for: AgentFixture.target("main"))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .filePreviewLayer(previews, store: draft, host: nil, scale: 1)
            .environment(\.accessibilityEnabled, true), width: 920, height: 620)
        defer { view.close() }
        try await view.wait(for: "file link") { !view.views(ChatMessageHitArea.Area.self).isEmpty }
        let row = try #require(view.views(ChatMessageHitArea.Area.self).first)
        let frame = row.convert(row.bounds, to: view.host)
        try view.clickMessage(CGPoint(x: frame.minX + 24, y: frame.midY))
        try await view.wait(for: "linked file") {
            previews.isPresented && view.displayedText("Checkout task") != nil
        }
        let viewer = try #require(view.widgetElements().first { $0.id == "file-preview" }?.frame)
        #expect(abs(viewer.width - view.host.bounds.width) < 2)
        #expect(abs(viewer.height - view.host.bounds.height) < 2)
        #expect(view.window.attachedSheet == nil)
        #expect(view.views(ChatMessageHitArea.Area.self).first { $0.action == nil } == nil)
        if compact {
            try await view.pressWidget("Close preview")
        } else {
            let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            #expect(AstraModalMonitor.route(escape))
        }
        try await view.wait(for: "return to the same reply") {
            !previews.isPresented && row.window === view.window && row.available
        }
        try view.clickMessage(CGPoint(x: frame.minX + 24, y: frame.midY))
        try await view.wait(for: "immediate second click") { previews.isPresented }
        previews.close()
    }
}
