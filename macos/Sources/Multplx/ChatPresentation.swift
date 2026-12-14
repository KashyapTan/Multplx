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
        case .comfortable: 760
        case .compact: 600
        }
    }
}

enum ChatLayout {
    static let sidebarWidth: CGFloat = 247
    static let columnInset: CGFloat = 24
    static let defaultTextSize = 16
    static let textSizes = 12...24
}

struct WorkspaceTitlebar: NSViewRepresentable {
    let scale: CGFloat
    let zoomIn: () -> Void
    let onAvailableContent: (CGSize) -> Void
    let onExtensionChange: (Bool) -> Void

    func makeNSView(context: Context) -> WindowAttachment { WindowAttachment() }

    func updateNSView(_ view: WindowAttachment, context: Context) {
        view.onExtensionChange = onExtensionChange
        view.zoomIn = zoomIn
        view.onAvailableContent = onAvailableContent
        view.scale = scale
        view.updateWindow()
    }

    static func dismantleNSView(_ view: WindowAttachment, coordinator: ()) {
        view.detach()
    }

    final class WindowAttachment: NSView {
        var onExtensionChange: ((Bool) -> Void)?
        var zoomIn: (() -> Void)?
        var scale: CGFloat = 1 {
            didSet { if scale != oldValue { scheduleFit() } }
        }
        var onAvailableContent: ((CGSize) -> Void)?
        private var fitScheduled = false
        private var eventMonitor: Any?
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
                if let window {
                    observe(window)
                    scheduleFit()
                }
            }
            updateWindow()
        }

        func detach() {
            stopObserving()
            onExtensionChange = nil
            zoomIn = nil
            onAvailableContent = nil
        }

        private func observe(_ window: NSWindow) {
            observedWindow = window
            originalTitleVisibility = window.titleVisibility
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
                guard let self, let window = self.observedWindow, event.window === window,
                      window.attachedSheet == nil else { return event }
                // Command-plus has a native menu equivalent. Support the unshifted key too.
                if event.type == .keyDown {
                    guard event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
                          event.charactersIgnoringModifiers == "=" else { return event }
                    self.zoomIn?()
                    return nil
                }
                guard event.clickCount == 2, !self.transitioningFullScreen,
                      Self.shouldZoom(window, at: event.locationInWindow,
                                      preference: UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick"))
                else { return event }
                window.performZoom(nil)
                return nil
            }
            let center = NotificationCenter.default
            for name in [NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
                center.addObserver(self, selector: #selector(scheduleFit(_:)), name: name, object: window)
            }
            for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
                center.addObserver(self, selector: #selector(willChangeFullScreen(_:)), name: name, object: window)
            }
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                center.addObserver(self, selector: #selector(didChangeFullScreen(_:)), name: name, object: window)
            }
        }

        // AppKit grows the minimum frame from the top left as zoom increases.
        // Keep both the trailing controls and composer reachable on small displays.
        @objc private func scheduleFit(_ notification: Notification? = nil) {
            guard !fitScheduled, let window = observedWindow, !window.inLiveResize else { return }
            fitScheduled = true
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self else { return }
                defer { self.fitScheduled = false }
                guard let window, self.observedWindow === window, !window.inLiveResize,
                      !self.transitioningFullScreen, !window.styleMask.contains(.fullScreen),
                      let area = window.screen?.visibleFrame else { return }
                let chrome = max(0, window.frame.height - window.contentLayoutRect.height)
                self.onAvailableContent?(CGSize(width: area.width, height: max(0, area.height - chrome)))
                let frame = Self.fittedFrame(window.frame, in: area)
                if frame != window.frame { window.setFrame(frame, display: true) }
            }
        }

        static func fittedFrame(_ frame: CGRect, in area: CGRect) -> CGRect {
            let width = min(frame.width, area.width)
            let height = min(frame.height, area.height)
            return CGRect(x: min(max(frame.minX, area.minX), area.maxX - width),
                          y: min(max(frame.minY, area.minY), area.maxY - height),
                          width: width, height: height)
        }

        // Unified title bars can treat a double-click on flexible space as another drag.
        // Leave other system preferences (Fill, Minimize, None) and all controls to AppKit.
        static func shouldZoom(_ window: NSWindow, at point: NSPoint, preference: String?) -> Bool {
            guard preference == nil || preference == "Maximize",
                  window.styleMask.contains(.resizable), !window.styleMask.contains(.fullScreen),
                  point.y >= window.contentLayoutRect.maxY else { return false }
            let controls: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            let buttons = controls.compactMap { window.standardWindowButton($0) }
            let items = window.toolbar?.items.compactMap(\.view) ?? []
            return !(buttons + items).contains { view in
                view.convert(view.bounds, to: nil).insetBy(dx: -3, dy: -3).contains(point)
            }
        }

        private func stopObserving() {
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
                self.eventMonitor = nil
            }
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
            scheduleFit()
        }

        fileprivate func updateWindow() {
            // Keep the visible title bar clear while retaining NSWindow.title for system UI.
            if let window = observedWindow, window.titleVisibility != .hidden {
                window.titleVisibility = .hidden
            }
            // AppKit moves the toolbar to a separate window while revealing the full-screen menu bar.
            // Keep the workspace below that native chrome throughout both transitions.
            let allowsExtension = !transitioningFullScreen && window?.styleMask.contains(.fullScreen) != true
            if allowsSidebarExtension != allowsExtension {
                allowsSidebarExtension = allowsExtension
                Task { @MainActor [weak self] in
                    guard let self, self.allowsSidebarExtension == allowsExtension else { return }
                    self.onExtensionChange?(allowsExtension)
                }
            }
            // Keep one title bar across tabs, including Agents and collapsed sidebars.
            guard allowsExtension, let window else {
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
    static let defaultValue = ChatReadingWidth.comfortable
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
    init<Selection: Sendable>(presenting selection: Binding<Selection?>) {
        self.init(get: { selection.wrappedValue != nil }, set: { presented in
            if !presented { selection.wrappedValue = nil }
        })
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

/// A recent row with local interaction state keeps its SwiftUI identity as new
/// turns arrive. A separate lazy run follows each such row, so other messages
/// still leave the measured tail even when a disclosure stays open.
struct ChatRowInteraction: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let next = nextValue()
        value = value || next
    }
}

struct ChatRowSections {
    struct Section: Identifiable {
        let group: ChatMessageGroup
        let history: ArraySlice<ChatMessageGroup>
        var id: String { group.id }
    }

    let history: ArraySlice<ChatMessageGroup>
    let recent: [Section]

    init(groups: [ChatMessageGroup], retained: Set<String>) {
        let cutoff = max(0, groups.count - 6)
        let indices = groups.indices.filter { $0 >= cutoff || retained.contains(groups[$0].id) }
        history = groups[..<(indices.first ?? groups.count)]
        recent = zip(indices, indices.dropFirst() + [groups.count]).map { index, end in
            Section(group: groups[index], history: groups[(index + 1)..<end])
        }
    }
}

struct ChatMessageRows<Actions: View>: View {
    let messages: [ChatMessage]
    var assistant: String = "Multplx"
    var lazyHistorySpacing: CGFloat?
    @State private var retained = Set<String>()
    @ViewBuilder var actions: (ChatMessage) -> Actions

    var body: some View {
        let groups = ChatMessageGroup.rows(messages)
        if let lazyHistorySpacing {
            let sections = ChatRowSections(groups: groups, retained: retained)
            history(sections.history, spacing: lazyHistorySpacing)
            ForEach(sections.recent) { section in
                VStack(alignment: .leading, spacing: lazyHistorySpacing) {
                    row(section.group)
                    history(section.history, spacing: lazyHistorySpacing)
                }
                .onPreferenceChange(ChatRowInteraction.self) { interacting in
                    if interacting { retained.insert(section.id) }
                    else { retained.remove(section.id) }
                }
            }
        } else {
            ForEach(groups, content: row)
        }
    }

    @ViewBuilder
    private func history(_ groups: ArraySlice<ChatMessageGroup>, spacing: CGFloat) -> some View {
        if !groups.isEmpty {
            LazyVStack(alignment: .leading, spacing: spacing) {
                ForEach(groups, content: row)
            }
        }
    }

    @ViewBuilder private func row(_ group: ChatMessageGroup) -> some View {
        if group.first.role == .recovery {
            VStack(alignment: .leading, spacing: 6) {
                AstraLabel(group.first.status == "held" ? "Previous input held" : "Previous action unverified",
                           icon: "circle-alert").foregroundStyle(.orange)
                Text(verbatim: group.first.text).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading).astraCard()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-unverified-action")
        } else {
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
            VStack(alignment: .leading, spacing: 14) {
                if isUser {
                    if !message.text.isEmpty {
                        Text(verbatim: message.text)
                            .font(.system(size: textSize))
                            .foregroundStyle(.primary)
                            .lineSpacing(textSize * 0.32)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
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
            }
            .padding(.horizontal, isUser ? 20 : 0)
            .padding(.vertical, isUser ? 16 : 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isUser {
                    RoundedRectangle(cornerRadius: 15).fill(AstraStyle.hover)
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
            if let status = message.status {
                Text(verbatim: status.capitalized)
                    .font(.system(size: 12)).accessibilityIdentifier("chat-message-status")
            }
            if isUser {
                timestamp
                actions()
                copyButton
            } else {
                copyButton
                timestamp
                if let model = message.model {
                    Text(verbatim: model).lineLimit(1).font(.system(size: 12))
                        .accessibilityIdentifier("chat-message-attribution")
                }
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .padding(.horizontal, isUser ? 5 : 0)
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
                AstraIcon(copied ? "check" : "copy", size: 14)
                    .frame(width: 22, height: 24)
                    .contentShape(Rectangle())
            }
            .help(copied ? "Message copied" : "Copy message")
            .accessibilityLabel(copied ? "Message copied" : "Copy message")
            .accessibilityIdentifier("chat-message-copy")
        }
    }
}
