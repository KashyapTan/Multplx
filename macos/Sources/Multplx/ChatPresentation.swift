import AppKit
import SwiftUI

enum ChatReadingWidth: String, CaseIterable, Identifiable {
    case fitWindow, comfortable, compact

    var id: Self { self }
    var title: String {
        switch self {
        case .fitWindow: "Fit Window"
        case .comfortable: "Comfortable"
        case .compact: "Compact"
        }
    }

    var maximum: CGFloat {
        switch self {
        case .fitWindow: .infinity
        case .comfortable: 780
        case .compact: 600
        }
    }
}

enum ChatLayout {
    static let sidebarWidth: CGFloat = 217
    static let columnInset: CGFloat = 24
    static let defaultTextSize = 16
    static let textSizes = 12...24
    static let sidebarRuleOpacity = 0.12
}

struct WorkspaceTitlebar: NSViewRepresentable {
    let showsSidebar: Bool
    let onExtensionChange: (Bool) -> Void

    func makeNSView(context: Context) -> WindowAttachment { WindowAttachment() }

    func updateNSView(_ view: WindowAttachment, context: Context) {
        view.onExtensionChange = onExtensionChange
        view.showsSidebar = showsSidebar
    }

    static func dismantleNSView(_ view: WindowAttachment, coordinator: ()) {
        view.detach()
    }

    final class WindowAttachment: NSView {
        var showsSidebar = false { didSet { updateWindow() } }
        var onExtensionChange: ((Bool) -> Void)?
        private weak var observedWindow: NSWindow?
        private weak var configuredWindow: NSWindow?
        private var originalTitleVisibility: NSWindow.TitleVisibility = .visible
        private var transitioningFullScreen = false
        private var allowsSidebarExtension = true
        private var wasTransparent = false
        private var hadFullSizeContent = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if observedWindow !== window {
                stopObserving()
                if let window { observe(window) }
            }
            updateWindow()
        }

        func detach() {
            stopObserving()
            onExtensionChange = nil
        }

        private func observe(_ window: NSWindow) {
            observedWindow = window
            originalTitleVisibility = window.titleVisibility
            let center = NotificationCenter.default
            for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
                center.addObserver(self, selector: #selector(willChangeFullScreen(_:)), name: name, object: window)
            }
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                center.addObserver(self, selector: #selector(didChangeFullScreen(_:)), name: name, object: window)
            }
        }

        private func stopObserving() {
            NotificationCenter.default.removeObserver(self)
            observedWindow?.titleVisibility = originalTitleVisibility
            observedWindow = nil
            transitioningFullScreen = false
            restoreWindow()
        }

        @objc private func willChangeFullScreen(_ notification: Notification) {
            transitioningFullScreen = true
            updateWindow()
        }

        @objc private func didChangeFullScreen(_ notification: Notification) {
            transitioningFullScreen = false
            updateWindow()
        }

        private func updateWindow() {
            // The workspace toolbar supplies the visible mark. Keep NSWindow.title for system UI.
            if let window = observedWindow, window.titleVisibility != .hidden {
                window.titleVisibility = .hidden
            }
            // AppKit moves the toolbar to a separate window while revealing the full-screen menu bar.
            // Keep Chat's material below that native chrome throughout both transitions.
            let allowsExtension = !transitioningFullScreen && window?.styleMask.contains(.fullScreen) != true
            if allowsSidebarExtension != allowsExtension {
                allowsSidebarExtension = allowsExtension
                Task { @MainActor [weak self] in
                    guard let self, self.allowsSidebarExtension == allowsExtension else { return }
                    self.onExtensionChange?(allowsExtension)
                }
            }
            guard showsSidebar, allowsExtension, let window else {
                restoreWindow()
                return
            }
            if configuredWindow == nil {
                configuredWindow = window
                wasTransparent = window.titlebarAppearsTransparent
                hadFullSizeContent = window.styleMask.contains(.fullSizeContentView)
            }
            if !window.styleMask.contains(.fullSizeContentView) { window.styleMask.insert(.fullSizeContentView) }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
        }

        private func restoreWindow() {
            guard let configuredWindow else { return }
            self.configuredWindow = nil
            configuredWindow.titlebarAppearsTransparent = wasTransparent
            if !hadFullSizeContent { configuredWindow.styleMask.remove(.fullSizeContentView) }
        }
    }
}

private enum ChatReadingWidthKey: EnvironmentKey {
    static let defaultValue = ChatReadingWidth.fitWindow
}

private enum ChatTextSizeKey: EnvironmentKey {
    static let defaultValue = CGFloat(ChatLayout.defaultTextSize)
}

extension EnvironmentValues {
    var chatReadingWidth: ChatReadingWidth {
        get { self[ChatReadingWidthKey.self] }
        set { self[ChatReadingWidthKey.self] = newValue }
    }

    var chatTextSize: CGFloat {
        get { self[ChatTextSizeKey.self] }
        set { self[ChatTextSizeKey.self] = newValue }
    }
}

extension View {
    func chatConversationColumn(inset: CGFloat = ChatLayout.columnInset) -> some View {
        modifier(ChatConversationColumn(inset: inset))
    }
}

private struct ChatConversationColumn: ViewModifier {
    @Environment(\.chatReadingWidth) private var readingWidth
    let inset: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: readingWidth.maximum)
            .padding(.horizontal, inset)
            .frame(maxWidth: .infinity)
    }
}

extension Binding where Value == Bool {
    init<Selection>(presenting selection: Binding<Selection?>) {
        self.init(get: { selection.wrappedValue != nil }, set: { presented in
            if !presented { selection.wrappedValue = nil }
        })
    }
}

struct ChatAppearanceSettings: View {
    @AppStorage("chatReadingWidth") private var width = ChatReadingWidth.fitWindow
    @AppStorage("chatTextSize") private var textSize = ChatLayout.defaultTextSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Chat appearance").font(.headline)
            HStack {
                Text("Conversation width")
                Spacer(minLength: 12)
                Picker("Conversation width", selection: $width) {
                    ForEach(ChatReadingWidth.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("chat-reading-width")
            }
            HStack {
                Text("Text size")
                Spacer(minLength: 12)
                Button { textSize -= 1 } label: {
                    Image(systemName: "minus").frame(width: 16, height: 16)
                }
                    .help("Decrease chat text size")
                    .accessibilityLabel("Decrease chat text size")
                    .disabled(textSize <= ChatLayout.textSizes.lowerBound)
                Button("\(textSize) pt") { textSize = ChatLayout.defaultTextSize }
                    .monospacedDigit()
                    .frame(minWidth: 44)
                    .help("Reset chat text size")
                    .accessibilityLabel("Reset chat text size")
                    .accessibilityValue("\(textSize) points")
                    .accessibilityIdentifier("chat-font-size")
                Button { textSize += 1 } label: {
                    Image(systemName: "plus").frame(width: 16, height: 16)
                }
                    .help("Increase chat text size")
                    .accessibilityLabel("Increase chat text size")
                    .disabled(textSize >= ChatLayout.textSizes.upperBound)
            }
            .buttonStyle(.bordered)
        }
    }
}

/// Keep source messages intact for replay and pagination. Consecutive legacy
/// fragments have no turn ID, so share their footer without hiding any text.
struct ChatMessageGroup: Identifiable {
    let first: ChatMessage
    var continuations: [ChatMessage] = []
    var activity: ChatTurnActivity?

    var id: String { activity.map { "activity:" + $0.id } ?? first.id }
    var timestamp: Date? { continuations.last?.timestamp ?? first.timestamp }
    var copyText: String { ([first] + continuations).map(\.text).joined(separator: "\n\n") }
    var hasAnswer: Bool { !first.text.isEmpty || !continuations.isEmpty }

    static func rows(_ messages: [ChatMessage]) -> [Self] {
        var rows = [Self]()
        for message in messages {
            if message.role == .assistant, let previous = rows.last?.first, previous.role == .assistant,
               previous.turnID == message.turnID, previous.model == message.model,
               previous.attachments.isEmpty, message.attachments.isEmpty,
               message.turnID != nil || (previous.activity == nil && message.activity == nil) {
                let index = rows.count - 1
                rows[index].continuations.append(message)
                if let activity = message.activity { rows[index].activity = activity }
            } else {
                rows.append(Self(first: message, activity: message.activity))
            }
        }
        return rows
    }
}

struct ChatMessageRows<Actions: View>: View {
    let messages: [ChatMessage]
    var assistant: String = "Multplx"
    @ViewBuilder var actions: (ChatMessage) -> Actions

    var body: some View {
        ForEach(ChatMessageGroup.rows(messages)) { group in
            ChatMessageView(group: group, assistant: assistant) {
                actions(group.first)
            }
        }
    }
}

extension ChatMessageRows where Actions == EmptyView {
    init(messages: [ChatMessage], assistant: String = "Multplx") {
        self.init(messages: messages, assistant: assistant) { _ in EmptyView() }
    }
}

struct ChatImageCount: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Label(count == 1 ? "Image" : "\(count) images", systemImage: "photo")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.primary.opacity(0.06), in: Capsule())
        }
    }
}

private struct ChatMessageView<Actions: View>: View {
    let group: ChatMessageGroup
    let assistant: String
    private var message: ChatMessage { group.first }
    @ViewBuilder var actions: () -> Actions

    @Environment(\.chatTextSize) private var textSize
    @State private var copied = false

    private var isUser: Bool { message.role == .user }
    private var attribution: String {
        message.model.map { "\(assistant) — \($0)" } ?? assistant
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 9) {
                if isUser {
                    if !message.text.isEmpty {
                        Text(verbatim: message.text)
                            .font(.system(size: textSize))
                            .foregroundStyle(.primary)
                            .lineSpacing(textSize * 0.24)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: assistant)
                            .font(.system(size: max(13, textSize - 1), weight: .semibold))
                        if let model = message.model {
                            Text(verbatim: model)
                                .font(.system(size: max(12, textSize - 3)))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("chat-message-attribution")
                    if let activity = group.activity {
                        ChatWorkView(turn: activity).id(activity.id)
                    }
                    ForEach([message] + group.continuations) { fragment in
                        if !fragment.text.isEmpty {
                            ChatMarkdown(source: fragment.text, size: textSize).equatable()
                        }
                    }
                }
                if !message.attachments.isEmpty {
                    AttachmentRow(attachments: message.attachments)
                }
                ChatImageCount(count: message.historicalImages.count)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, isUser ? 13 : 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isUser {
                    RoundedRectangle(cornerRadius: 10).fill(.primary.opacity(0.065))
                }
            }
            if isUser || group.hasAnswer { footer }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isUser ? "You" : attribution)
        .accessibilityIdentifier(isUser ? "chat-message-user" : "chat-message-assistant")
        .task(id: copied) {
            guard copied else { return }
            do {
                try await Task.sleep(for: .seconds(1.5))
                copied = false
            } catch { }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if isUser {
                timestamp
                actions()
                copyButton
            } else {
                copyButton
                timestamp
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }

    @ViewBuilder private var timestamp: some View {
        if let date = group.timestamp {
            let today = Calendar.current.isDateInToday(date)
            Text(date.formatted(date: today ? .omitted : .abbreviated, time: .shortened))
                .font(.system(size: 12).monospacedDigit())
                .help(date.formatted(date: .complete, time: .shortened))
                .accessibilityLabel(date.formatted(date: .complete, time: .shortened))
                .accessibilityIdentifier("chat-message-timestamp")
        }
    }

    @ViewBuilder private var copyButton: some View {
        if group.hasAnswer {
            Button {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(group.copyText, forType: .string)
            } label: {
                Image(systemName: copied ? "checkmark" : "document.on.document")
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .help(copied ? "Message copied" : "Copy message")
            .accessibilityLabel(copied ? "Message copied" : "Copy message")
            .accessibilityIdentifier("chat-message-copy")
        }
    }
}
