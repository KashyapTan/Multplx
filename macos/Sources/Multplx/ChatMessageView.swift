import AppKit
import SwiftUI

/// A prompt gives up some leading space, keeping the trailing edge aligned
/// with the answer and composer. A narrow agent sheet needs most of its width.
struct ChatPromptLayout: Layout {
    static func inset(width: CGFloat) -> CGFloat {
        min(100, max(0, width - 220) * 0.18)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? child.sizeThatFits(.unspecified).width
        let size = child.sizeThatFits(.init(width: width - Self.inset(width: width), height: nil))
        return CGSize(width: width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let inset = Self.inset(width: bounds.width)
        subviews.first?.place(at: CGPoint(x: bounds.minX + inset, y: bounds.minY), anchor: .topLeading,
                              proposal: .init(width: bounds.width - inset, height: nil))
    }
}

extension ChatMessage {
    /// This label is never used for copying, replaying or editing.
    var promptPreview: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return attachments.count == 1 ? "1 attachment" : "\(attachments.count) attachments"
        }
        guard let newline = trimmed.firstIndex(where: \.isNewline) else { return trimmed }
        return String(trimmed[..<newline]) + "…"
    }

    var needsAttention: Bool {
        ["sending", "uncertain", "failed", "interrupted", "held", "queued"].contains(status ?? "")
    }
}

struct ChatMessageView<Actions: View>: View {
    let group: ChatMessageGroup
    let assistant: String
    var pasteboard: NSPasteboard = .general
    @ViewBuilder var actions: () -> Actions

    @Environment(\.chatTextSize) private var textSize
    @State private var expanded = false
    @State private var details = false
    @State private var copied = false

    private var message: ChatMessage { group.first }
    private var isUser: Bool { message.role == .user }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if isUser {
                ChatPromptLayout {
                    VStack(alignment: .leading, spacing: 6) {
                        prompt
                        if details { tray.padding(.horizontal, 5) }
                    }
                }
            } else {
                answer
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isUser ? "You" : assistant)
        .accessibilityIdentifier(isUser ? "chat-message-user" : "chat-message-assistant")
        // Compose with the preferences from a work disclosure or replay editor.
        .background { Color.clear.preference(key: ChatRowInteraction.self, value: expanded || details) }
        .task(id: copied) {
            guard copied else { return }
            do {
                try await Task.sleep(for: .seconds(1.5))
                copied = false
            } catch {}
        }
    }

    private var prompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 4) {
                if expanded && !message.text.isEmpty {
                    Text(verbatim: message.text)
                        .font(.system(size: textSize))
                        .lineSpacing(textSize * 0.32)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                        .accessibilityIdentifier("chat-message-full")
                }
                Button { expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        if !expanded {
                            Text(verbatim: message.promptPreview)
                                .font(.system(size: textSize))
                                .lineLimit(1).truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if !message.attachments.isEmpty && !message.text.isEmpty {
                                AstraIcon("paperclip", size: 14).foregroundStyle(AstraStyle.muted)
                            }
                        }
                        AstraIcon(expanded ? "chevron-up" : "chevron-down", size: 15)
                            .foregroundStyle(AstraStyle.muted).frame(width: 28, height: 28)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat-message-expand")
                .accessibilityLabel(expanded ? "Collapse prompt" : "Expand prompt, \(message.promptPreview)")
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .help(expanded ? "Collapse prompt" : "Show full prompt")
                detailsButton
            }
            if expanded && !message.attachments.isEmpty { AttachmentRow(attachments: message.attachments) }
            if message.needsAttention { status }
        }
        .padding(.leading, 16).padding(.trailing, 9).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 15))
    }

    @ViewBuilder private var answer: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let activity = group.activity { ChatWorkView(turn: activity).id(activity.id) }
            if group.hasAnswer { ChatMarkdown(source: message.text, size: textSize).equatable() }
            if !message.attachments.isEmpty { AttachmentRow(attachments: message.attachments) }
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        if group.hasAnswer || !message.attachments.isEmpty {
            HStack(spacing: 8) {
                detailsButton
                if message.needsAttention { status }
                if details { tray }
            }
        }
    }

    private var detailsButton: some View {
        Button { details.toggle() } label: {
            AstraIcon(details ? "x" : "more-horizontal", size: details ? 14 : 18)
                .foregroundStyle(AstraStyle.muted)
                .frame(width: 28, height: 28)
                .background(details ? AstraStyle.hover : .clear, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(details ? "Hide message details" : "Show details and actions")
        .accessibilityLabel(details ? "Hide message details" : "Show message details and actions")
        .accessibilityValue(details ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("chat-message-details")
    }

    private var tray: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                metadata
                controls
            }
            VStack(alignment: .leading, spacing: 5) {
                metadata
                controls
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(AstraStyle.muted)
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-message-tray")
    }

    private var metadata: some View {
        HStack(spacing: 8) {
            if !message.needsAttention { status }
            if let date = group.timestamp {
                Text(date.formatted(date: .abbreviated, time: .shortened))
                    .monospacedDigit()
                    .help(date.formatted(date: .complete, time: .standard))
                    .accessibilityIdentifier("chat-message-timestamp")
            } else {
                Text("Time unavailable").accessibilityIdentifier("chat-message-timestamp")
            }
            if let model = message.model {
                Text(verbatim: isUser ? "Turn model · \(model)" : model)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("chat-message-attribution")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var status: some View {
        if let status = message.status, !status.isEmpty {
            Text(verbatim: status.capitalized)
                .font(.system(size: 12))
                .foregroundStyle(message.needsAttention ? Color.orange : AstraStyle.muted)
                .accessibilityIdentifier("chat-message-status")
        }
    }

    private var controls: some View {
        HStack(spacing: 3) {
            if group.hasAnswer {
                Button {
                    copied = group.copy(to: pasteboard)
                } label: {
                    AstraIcon(copied ? "check" : "copy", size: 14)
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .help(copied ? "Message copied" : "Copy full message")
                .accessibilityLabel(copied ? "Message copied" : "Copy full message")
                .accessibilityIdentifier("chat-message-copy")
            }
            if isUser { actions() }
        }
        .buttonStyle(.borderless)
    }
}

extension ChatMessageGroup {
    @MainActor func copy(to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(copyText, forType: .string)
    }
}
