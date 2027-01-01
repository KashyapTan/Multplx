import AppKit
import SwiftUI

/// A prompt gives up some leading space, keeping the trailing edge aligned
/// with the answer and composer. A narrow agent sheet needs most of its width.
struct ChatPromptLayout: Layout {
    static func inset(width: CGFloat) -> CGFloat {
        min(100, max(0, width - 220) * 0.18)
    }

    /// Measure the bubble first. Progress can use spare leading space,
    /// including the inset, but cannot shrink or reposition the prompt.
    private func measurements(width: CGFloat, subviews: Subviews) -> (bubble: CGSize, below: CGFloat) {
        let proposal = ProposedViewSize(width: width - Self.inset(width: width), height: nil)
        let bubble = subviews[0].sizeThatFits(proposal)
        guard subviews.count > 1 else { return (bubble, 0) }
        let progress = subviews[1].sizeThatFits(.unspecified)
        // Use the same fit threshold for every phase, including Check delivery.
        let fits = bubble.width + 8 + max(90, progress.width) <= width
        return (bubble, fits ? 0 : progress.height + 2)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? child.sizeThatFits(.unspecified).width
        let size = measurements(width: width, subviews: subviews)
        return CGSize(width: width, height: size.bubble.height + size.below)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let width = bounds.width - Self.inset(width: bounds.width)
        child.place(at: CGPoint(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing,
                    proposal: .init(width: width, height: nil))
        guard subviews.count > 1 else { return }
        let size = measurements(width: bounds.width, subviews: subviews)
        if size.below > 0 {
            subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.maxY),
                              anchor: .bottomTrailing, proposal: .unspecified)
        } else {
            subviews[1].place(at: CGPoint(x: bounds.maxX - size.bubble.width - 8,
                                          y: bounds.minY + size.bubble.height / 2),
                              anchor: .trailing, proposal: .unspecified)
        }
    }
}

extension ChatMessage {
    var promptContents: ComposerSecretReference.Contents {
        role == .user ? ComposerSecretReference.contents(text) : .init(prompt: text, references: [])
    }

    var disclosureLabel: String { text.isEmpty ? promptPreview : promptContents.label }

    /// This label is never used for copying, replaying or editing.
    var promptPreview: String {
        let trimmed = promptContents.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if !images.isEmpty { return images.count == 1 ? "1 image" : "\(images.count) images" }
            if attachments.isEmpty { return hasUnrestorableInput ? "Attachment unavailable" : "Empty message" }
            return attachments.count == 1 ? "1 attachment" : "\(attachments.count) attachments"
        }
        guard let newline = trimmed.firstIndex(where: \.isNewline) else { return trimmed }
        return String(trimmed[..<newline]) + "…"
    }

    var answerPreview: AttributedString {
        if allowsVisualizations,
           let label = ChatVisualization.label(for: text.drop(while: \.isWhitespace).prefix { !$0.isNewline }) {
            return AttributedString(label)
        }
        let preview = promptPreview
        guard let block = ChatMarkdownBlock.parse(preview).first, !block.text.characters.isEmpty else {
            return AttributedString(preview)
        }
        return block.text
    }

    /// Keep a short label for context, but spend the rest of the Home line on the answer.
    var homeAnswerPreview: AttributedString {
        let source = text.drop(while: \.isWhitespace)
        guard let newline = source.firstIndex(where: \.isNewline) else { return answerPreview }
        if allowsVisualizations, let label = ChatVisualization.label(for: source[..<newline]) {
            return AttributedString(label)
        }
        let body = source[newline...].drop(while: \.isWhitespace)
        guard !body.isEmpty,
              let heading = ChatMarkdownBlock.parse(String(source[..<newline])).first,
              !heading.text.characters.isEmpty else { return answerPreview }
        guard heading.isShortHeading else { return heading.text + AttributedString("…") }

        let line = body.prefix { !$0.isNewline }
        let answer: AttributedString
        if allowsVisualizations, let label = ChatVisualization.label(for: line) {
            answer = AttributedString(label)
        } else {
            guard let first = ChatMarkdownBlock.parse(String(line)).first, !first.text.characters.isEmpty else {
                return answerPreview
            }
            answer = first.text
        }
        var result = heading.text
        result += AttributedString(heading.text.characters.last == ":" ? " " : " · ")
        result += answer
        if body[line.endIndex...].contains(where: { !$0.isWhitespace }) { result += AttributedString("…") }
        return result
    }

    var needsAttention: Bool { deliveryLabel != nil }

    var deliveryLabel: String? {
        switch localDelivery {
        // Keep the user prompt visually stable throughout ordinary submission.
        // Queue membership is available on demand in the details tray.
        case .pending, .sending, .queued, .accepted: nil
        case .checking: "Checking…"
        case .uncertain: "Delivery unconfirmed"
        case .failed: "Failed"
        case nil:
            switch status {
            case "uncertain": "Delivery unconfirmed"
            case "failed", "interrupted", "held": status?.capitalized
            default: steerStatus?.label
            }
        }
    }

    private var steerStatus: SteerStatus? {
        role == .user ? status.flatMap(SteerStatus.init(rawValue:)) : nil
    }

    var needsRecovery: Bool {
        localDelivery == .failed || localDelivery == .uncertain
    }

    var showsProgress: Bool {
        // Only an explicit Check delivery action shows its progress.
        localDelivery == .checking
    }

    var inQueue: Bool {
        role == .user && (localDelivery == .queued || status == "queued")
    }
}

private extension ChatMarkdownBlock {
    var isShortHeading: Bool {
        guard text.characters.count <= 32 else { return false }
        if case .heading = kind { return true }
        return text.characters.last == ":" || text.runs.allSatisfy {
            $0[AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self]?.contains(.stronglyEmphasized) == true
        }
    }
}

struct ChatMessageView<Actions: View>: View {
    let group: ChatMessageGroup
    let assistant: String
    var pasteboard: NSPasteboard = .general
    var openConversation: (() -> Void)?
    var homeStrip = false
    @ViewBuilder var actions: () -> Actions

    @Environment(\.colorScheme) private var scheme
    @Environment(\.chatTextSize) private var textSize
    @Environment(\.askInSideChat) private var ask
    @Environment(\.chatPalette) private var palette
    @Environment(\.activeChatMessage) private var active
    @Environment(\.openURL) private var openURL
    @Environment(\.isEnabled) private var enabled
    @State private var expanded = false
    @State private var lastLink: Date?

    private var message: ChatMessage { group.first }
    private var isUser: Bool { message.role == .user }
    private var compact: Bool { openConversation != nil }
    private var details: Bool { active.wrappedValue == message.id }
    private var size: CGFloat { compact ? max(12, textSize - 4) : textSize }

    // SwiftUI merges a single child into its accessibility container.
    // Labeling that container with the speaker erases the reply button's
    // own label, making consecutive replies indistinguishable in VoiceOver.
    private var standaloneReply: Bool {
        !isUser && (compact || (group.activity == nil && message.attachments.isEmpty && !message.needsAttention))
    }

    var body: some View {
        let row = VStack(alignment: .leading, spacing: compact ? 0 : 5) {
            if isUser {
                ChatPromptLayout {
                    prompt
                    if message.showsProgress {
                        HStack(spacing: 4) {
                            if message.localDelivery != nil { actions().frame(height: compact ? 22 : 26) }
                            status
                        }
                    }
                }
            } else {
                answer
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        return Group {
            if standaloneReply {
                row
            } else {
                row
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(isUser ? "You" : assistant)
                    .accessibilityIdentifier(isUser ? "chat-message-user" : "chat-message-assistant")
            }
        }
        .background { Color.clear.preference(key: ChatRowInteraction.self, value: expanded || details) }
        .onDisappear { if details { active.wrappedValue = nil } }
    }

    private var prompt: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 8) {
            HStack(alignment: .top, spacing: 4) {
                messageText {
                    // Keep the native click target and keyboard focus on a
                    // single container as the preview switches to full text.
                    VStack(alignment: .leading, spacing: 0) {
                        if expanded {
                            expandedPrompt
                        } else {
                            Text(verbatim: message.promptPreview)
                                .font(.astra(size: size))
                                .lineLimit(1).truncationMode(.tail)
                                .frame(minHeight: compact ? 22 : 26, alignment: .leading)
                        }
                    }
                }
                if !expanded && !message.attachments.isEmpty && !message.text.isEmpty {
                    AstraIcon("paperclip", size: 13).foregroundStyle(palette?.text.color ?? AstraStyle.muted).padding(.top, 5)
                }
                Button { expanded.toggle() } label: {
                    AstraIcon(expanded ? "chevron-up" : "chevron-down", size: compact ? 12 : 14)
                        .foregroundStyle(palette?.text.color ?? AstraStyle.muted)
                        .frame(width: compact ? 22 : 26, height: compact ? 22 : 26)
                        .contentShape(Rectangle())
                }
                .astraButtonStyle(.plain)
                .accessibilityIdentifier("chat-message-expand")
                .accessibilityLabel(expanded ? "Collapse prompt" : "Expand prompt")
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .help(expanded ? "Collapse prompt" : "Show full prompt")
            }
            let secrets = message.promptContents.references
            if !message.chatReferences.isEmpty || (expanded && (!message.attachments.isEmpty || !secrets.isEmpty)) {
                AttachmentRow(attachments: expanded ? message.attachments : [], chats: message.chatReferences,
                              secrets: expanded ? secrets : [],
                              sentRow: message.sentFileTarget.map { ($0, message.id) })
            }
            if message.needsRecovery {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { status; actions() }
                    VStack(alignment: .leading, spacing: 4) { status; actions() }
                }
                .font(.astra(.callout))
                if let detail = message.deliveryDetail {
                    Text(verbatim: detail)
                        .font(.astra(.caption)).foregroundStyle(palette?.text.color ?? Color.secondary)
                        .lineLimit(expanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chat-delivery-detail")
                }
            } else if !message.showsProgress && message.needsAttention {
                status
            }
        }
        .padding(.leading, compact ? 10 : 13).padding(.trailing, compact ? ChatLayout.compactPromptInset : 6)
        .padding(.vertical, compact ? 0 : 7)
        .background(palette?.bubble.color ?? AstraStyle.hover, in: RoundedRectangle(cornerRadius: compact ? 11 : 15))
    }

    @ViewBuilder private var expandedPrompt: some View {
        let contents = message.promptContents
        let text = Text(verbatim: contents.prompt.isEmpty ? (contents.references.isEmpty ? message.promptPreview : "Secret reference") : contents.prompt)
            .font(.astra(size: size)).lineSpacing(size * 0.28)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: compact ? 22 : 26, alignment: .leading)
            .accessibilityIdentifier("chat-message-full")
        if compact {
            ViewThatFits(in: .vertical) {
                text
                AstraScrollView { text }.scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxHeight: 96)
        } else {
            text
        }
    }

    private func compactAnswer(_ label: AttributedString) -> some View {
        ChatLinkText(label)
            .font(.astra(size: size)).lineLimit(1).truncationMode(.tail)
            .frame(minHeight: 20, alignment: .leading)
    }

    @ViewBuilder private var answer: some View {
        if !compact, let activity = group.activity { ChatWorkView(turn: activity).id(activity.id) }
        if group.hasAnswer || !message.attachments.isEmpty || !message.images.isEmpty {
            let preview = compact ? (homeStrip ? message.homeAnswerPreview : message.answerPreview).chatInlineText : nil
            if let preview, homeStrip {
                // Home shares the prompt's trailing inset with the initial
                // native track. Keep it outside the reply's hit area without
                // moving the text or changing the streaming background.
                let inset = ChatLayout.compactPromptInset
                // Pair the automatic surface with the same appearance as
                // Color.primary. A custom palette already validates both.
                let surface = palette?.background.color ?? Color(white: scheme == .dark ? 0.06 : 0.94)
                messageText(reading: ChatFileLinks.Reading(displayed: preview)) {
                    compactAnswer(preview)
                        .padding(.leading, 10).padding(.trailing, 10 - inset)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.trailing, inset)
                .background(surface, in: RoundedRectangle(cornerRadius: 10))
            } else {
                let visuals = compact ? nil : message.visualizationBlocks
                let blocks = visuals ?? preparedLinkBlocks
                let reading = preview.map(ChatFileLinks.Reading.init(displayed:))
                    ?? blocks.map(ChatFileLinks.Reading.init(blocks:))
                messageText(visuals: visuals != nil, reading: reading) {
                    if let preview {
                        compactAnswer(preview)
                    } else if group.hasAnswer {
                        ChatMarkdown(source: message.text, size: size, palette: palette,
                                     preparedBlocks: blocks, pasteboardName: visuals == nil ? nil : pasteboard.name,
                                     allowsSideSelection: message.role == .assistant && !compact && ask != nil)
                            .equatable()
                    } else {
                        Text(verbatim: message.promptPreview).font(.astra(size: size))
                    }
                }
            }
            if !message.images.isEmpty {
                ChatMediaGallery(items: message.images, style: compact ? .compact : .answer)
                    .padding(.top, compact ? 2 : 4)
            }
            if !compact && !message.attachments.isEmpty { AttachmentRow(attachments: message.attachments) }
            if message.needsAttention && !compact { status }
        }
    }

    // Only link candidates need the parsed runs outside ChatMarkdown.
    // Share its input so keyboard actions follow the visible destination.
    private var preparedLinkBlocks: [ChatMarkdownBlock]? {
        let source = message.text
        guard !compact, group.hasAnswer, mayContainLinks else { return nil }
        return ChatMarkdownBlock.parse(source)
    }

    private var mayContainLinks: Bool {
        message.text.contains("/") || message.text.contains("]") || message.text.contains("`")
    }

    private func toggle() {
        #if MULTPLX_UI_TESTS
        ChatClickDiagnostics.record(details ? .closed : .committed)
        #endif
        active.wrappedValue = details ? nil : message.id
    }

    /// Keep the click target on the message, separate from prompt expansion.
    @ViewBuilder private func messageText<Content: View>(visuals: Bool = false,
                                                        reading: ChatFileLinks.Reading? = nil,
                                                        @ViewBuilder content: () -> Content) -> some View {
        let panel = ChatMessageDetails(group: group, assistant: assistant, pasteboard: pasteboard,
                                       openConversation: openConversation, close: { active.wrappedValue = nil },
                                       actions: actions)
        let destination = OpenURLAction { url in
            guard enabled else { return .discarded }
            lastLink = .now
            active.wrappedValue = nil
            openURL(url)
            return .handled
        }
        let target = content()
            .foregroundStyle(palette?.text.color ?? Color.primary)
            .tint(palette?.text.color ?? Color.accentColor)
            .textSelection(.enabled)
            .environment(\.openURL, destination)
            .background(ChatMessageHitArea(messageID: message.id) {
                if let lastLink, Date.now.timeIntervalSince(lastLink) < NSEvent.doubleClickInterval { return }
                toggle()
            })
            .anchorPreference(key: ChatTrayAnchor.self, value: .bounds) { bounds in
                details ? .init(id: message.id, bounds: bounds, trailing: isUser, body: AnyView(panel)) : nil
            }
        let label = reading.flatMap { reading in
            let local = reading.actions.contains { !ChatFileLinks.isWeb($0.url) }
            // A folded answer can hide a destination on a later line.
            let foldedLink = compact && mayContainLinks && message.text.contains(where: \.isNewline)
            return local || foldedLink ? reading.label : nil
        } ?? message.disclosureLabel
        Group {
            if visuals {
                // Let VoiceOver enter the card controls instead of announcing
                // the whole source as one button. A standalone card shields
                // pointer clicks, so retain a separate way to open the tray.
                let title = details ? "Hide message details" : "Show message details"
                target
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Reply from \(assistant)")
                    .accessibilityAction(named: Text(title)) { toggle() }
                    .contextMenu { Button(title) { toggle() } }
            } else {
                target
                    .astraControlHover()
                    .focusable(enabled).astraKeyboardFocus()
                    .onKeyPress(keys: [.return, .space]) { _ in toggle(); return .handled }
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { toggle() }
                    .accessibilityLabel(Text(verbatim: label))
                    .accessibilityValue(details ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("chat-message-details")
                    .help(details ? "Hide message details" : "Show message details and actions")
                    .accessibilityHint(isUser ? "Show or hide message details and actions"
                        : "Reply from \(assistant). Show or hide message details and actions")
            }
        }
        .overlay(alignment: .bottomLeading) {
            if let reading, !reading.actions.isEmpty {
                FilePreviewLinkActions(actions: reading.actions, identifier: "chat-file-link")
                    .environment(\.openURL, destination)
            }
        }
    }

    @ViewBuilder private var status: some View {
        if let label = message.deliveryLabel {
            Text(verbatim: label)
                .font(.astra(size: 12, weight: .medium))
                .foregroundStyle(palette?.text.color ?? (message.showsProgress ? AstraStyle.muted : Color.orange))
                .fixedSize()
                .frame(minHeight: compact ? 22 : 26)
                .accessibilityIdentifier("chat-message-status")
        }
    }
}

struct ChatMessageDetails<Actions: View>: View {
    let group: ChatMessageGroup
    let assistant: String
    let pasteboard: NSPasteboard
    let openConversation: (() -> Void)?
    let close: () -> Void
    @ViewBuilder let actions: () -> Actions
    @State private var copied = false
    @State private var copyFailed = false
    private var isUser: Bool { group.first.role == .user }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { metadata; controls }
                VStack(alignment: .leading, spacing: 4) { metadata; controls }
            }
            if copyFailed {
                Text("Copy failed. Select the original text below.").foregroundStyle(.orange)
                AstraScrollView { Text(verbatim: group.copyText).textSelection(.enabled) }.frame(height: 72)
            }
        }
        .font(.astra(size: 12))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(AstraStyle.card, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(AstraStyle.line))
        .shadow(color: .black.opacity(0.25), radius: 10, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-message-tray")
        .background(ChatMessageHitArea(action: nil))
        .onExitCommand(perform: close)
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.5)); copied = false } catch {}
        }
    }

    private var metadata: some View {
        HStack(spacing: 6) {
            Text(verbatim: isUser ? "You" : assistant).lineLimit(2)
            if group.first.inQueue {
                Text("Queued").accessibilityIdentifier("chat-message-queued")
            }
            if let date = group.timestamp {
                Text(date.formatted(date: .omitted, time: .shortened))
                    .monospacedDigit()
                    .help(date.formatted(date: .complete, time: .standard))
                    .accessibilityLabel(date.formatted(date: .complete, time: .standard))
                    .accessibilityIdentifier("chat-message-timestamp")
            }
            if let model = group.first.model {
                Text(verbatim: isUser ? "Turn model · \(model)" : model)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("chat-message-attribution")
            }
        }
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var controls: some View {
        HStack(spacing: 3) {
            if group.hasAnswer {
                Button {
                    copied = group.copy(to: pasteboard)
                    copyFailed = !copied
                } label: {
                    AstraIcon(copied ? "check" : "copy", size: 14)
                        .frame(width: 40, height: 26).contentShape(Rectangle())
                }
                .astraSelection(false)
                .help("Copy full message")
                .accessibilityLabel(copied ? "Message copied" : "Copy full message")
                .accessibilityIdentifier("chat-message-copy")
            }
            if let openConversation {
                AstraIconButton("Open conversation", icon: "history", size: 14) {
                    close()
                    openConversation()
                }
                .accessibilityIdentifier("chat-message-open")
            }
            // Keep a manual check available for acknowledged submissions
            // without showing delivery bookkeeping beside the prompt.
            if isUser, group.first.localDelivery == .accepted || group.first.localDelivery == .queued ||
                (group.first.localDelivery == nil && group.first.status != "starting" && !group.first.showsProgress) {
                actions()
            }
        }
        .astraButtonStyle(.plain)
    }
}

extension ChatMessageGroup {
    @MainActor func copy(to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(copyText, forType: .string)
    }
}
