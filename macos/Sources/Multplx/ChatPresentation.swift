import AppKit
import SwiftUI

enum ChatReadingWidth: String, CaseIterable, Identifiable {
    case fitWindow, comfortable, compact

    var id: Self { self }
    var title: String {
        switch self {
        case .fitWindow: "Wide"
        case .comfortable: "Comfortable"
        case .compact: "Compact"
        }
    }

    var maximum: CGFloat {
        switch self {
        case .fitWindow: 880
        case .comfortable: 740
        case .compact: 600
        }
    }
}

enum ChatLayout {
    static let sidebarWidth: CGFloat = 247
    static let columnInset: CGFloat = 24
    static let compactPromptInset: CGFloat = 4
    static let compactGutter = AstraScrollGutter.padded(trailing: compactPromptInset)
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
        private var lastAvailableContent: CGSize?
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
                let size = CGSize(width: area.width, height: max(0, area.height - chrome))
                if self.lastAvailableContent != size, let publish = self.onAvailableContent {
                    self.lastAvailableContent = size
                    publish(size)
                }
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
            lastAvailableContent = nil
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
    func chatConversationColumn(inset: CGFloat = ChatLayout.columnInset, gutter: AstraScrollGutter = .automatic) -> some View {
        modifier(ChatConversationColumn(inset: inset, gutter: gutter))
    }
}

private struct ChatConversationColumn: ViewModifier {
    @Environment(\.chatReadingWidth) private var readingWidth
    let inset: CGFloat
    let gutter: AstraScrollGutter

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: readingWidth.maximum)
            .padding(gutter.insets(inset))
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

/// Keep every source message independent, even within a single turn. Link
/// the progress row to its answer without altering the answer's text.
struct ChatMessageGroup: Identifiable {
    let first: ChatMessage
    var activity: ChatTurnActivity? { first.activity }
    var id: String { activity.map { "activity:" + $0.id } ?? first.id }
    var timestamp: Date? { first.timestamp }
    var copyText: String { first.text }
    var hasAnswer: Bool { !first.text.isEmpty }

    static func rows(_ messages: [ChatMessage]) -> [Self] {
        messages.map(Self.init(first:))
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

    init(groups: [ChatMessageGroup], retained: Set<String>, restoredMessage: String? = nil) {
        // Keep the one explicit resume target addressable even outside the
        // measured tail. No history scan on ordinary transcript updates.
        let tail = groups.indices.suffix(6)
        var indices = [Int]()
        if !retained.isEmpty || restoredMessage != nil {
            indices = groups.indices.dropLast(tail.count).filter {
                retained.contains(groups[$0].id) || groups[$0].first.id == restoredMessage
            }
        }
        indices.append(contentsOf: tail)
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
    var resumeViewport: CGFloat?
    var restoredMessage: String?
    var pasteboard: NSPasteboard = .general
    var addToChat: ((ChatMessage) -> Void)?
    @State private var retained = Set<String>()
    @ViewBuilder var actions: (ChatMessage) -> Actions

    var body: some View {
        let groups = ChatMessageGroup.rows(messages)
        if let lazyHistorySpacing {
            let sections = ChatRowSections(groups: groups, retained: retained, restoredMessage: restoredMessage)
            history(sections.history, spacing: lazyHistorySpacing)
            ForEach(sections.recent) { section in
                VStack(alignment: .leading, spacing: lazyHistorySpacing) {
                    row(section.group).id(ChatReaderTarget.message(section.id))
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

    private func row(_ group: ChatMessageGroup) -> some View {
        content(group).resumePosition(group.first.id, viewport: resumeViewport)
    }

    @ViewBuilder private func content(_ group: ChatMessageGroup) -> some View {
        let handoff = group.first.role == .handoff
        let imageFailure = group.first.role == .imageFailure
        if case .peer(let peer) = group.first.role {
            PeerMessageRow(peer: peer, text: group.first.text, timestamp: group.first.timestamp)
        } else if handoff || imageFailure || (group.first.role == .recovery && group.first.status == "interrupted") {
            let warning = !handoff || group.first.status == "failed"
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                AstraIcon(warning ? "circle-alert" : "handoff", size: 14)
                    .foregroundStyle(warning ? Color.orange : AstraStyle.muted).accessibilityHidden(true)
                Text(verbatim: group.first.text).font(.astra(.callout)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(imageFailure ? "chat-image-failure" :
                (handoff ? "chat-handoff-notice" : "chat-command-denied"))
        } else if group.first.role == .recovery {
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
            ChatMessageView(group: group, assistant: assistant, pasteboard: pasteboard) {
                actions(group.first)
            }
            if let addToChat, group.first.role == .assistant, group.hasAnswer {
                Button { addToChat(group.first) } label: {
                    // Keep the icon and title at their natural width through fractional workspace zoom.
                    AstraLabel("Add to chat", icon: "plus")
                        .font(.astra(.caption)).lineLimit(1).minimumScaleFactor(0.95).fixedSize()
                        .padding(.horizontal, 6).frame(minHeight: 24)
                        .contentShape(Rectangle()).astraSelection(false)
                }
                .astraButtonStyle(.plain)
                .help("Quote this reply in the original chat’s draft")
                .accessibilityIdentifier("side-chat-add")
            }
        }
    }
}

extension ChatMessageRows where Actions == EmptyView {
    init(messages: [ChatMessage], assistant: String = "Multplx") {
        self.init(messages: messages, assistant: assistant) { _ in EmptyView() }
    }
}
