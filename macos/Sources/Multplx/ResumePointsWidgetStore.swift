import CryptoKit
import SwiftUI

// This is a local reading position. The opaque key follows an assignment
// through owner restarts and turns, never through an account or brief change.
struct ResumePoint: Codable, Equatable, Identifiable {
    let id: String
    let tab: String
    let message: String?
    let date: Date

    static func key(_ agent: NativeAgent, in state: NativeHostSnapshot) -> String {
        key(fields(agent, in: state))
    }

    fileprivate static func fields(_ agent: NativeAgent, in state: NativeHostSnapshot) -> [String?] {
        let target = agent.target
        let account = state.providers.first { $0.id == agent.provider }
        return [state.homeID, target.homeID, target.conversationID, target.taskID,
                target.attemptID, String(target.generation), String(target.revision),
                agent.projectID, agent.provider, account?.account, account?.authSource]
    }

    fileprivate static func key(_ fields: [String?]) -> String {
        var bytes = Data()
        for field in fields {
            guard let field else {
                bytes.append(contentsOf: "-1:".utf8)
                continue
            }
            bytes.append(contentsOf: "\(field.utf8.count):".utf8)
            bytes.append(contentsOf: field.utf8)
        }
        let digits = Array("0123456789abcdef".utf8)
        var hex = [UInt8]()
        hex.reserveCapacity(64)
        for byte in SHA256.hash(data: bytes) {
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 15)])
        }
        return String(decoding: hex, as: UTF8.self)
    }

    func resolve(in state: NativeHostSnapshot, agent: NativeAgent) -> AgentWorkspaceTab? {
        guard agent.target.ownerID == state.ownerID,
              state.agents.contains(agent),
              id == Self.key(agent, in: state) else { return nil }
        return recordedTab(in: agent)
    }

    // Display legacy positions with the same destination that opens on click.
    var destinationTab: AgentWorkspaceTab? {
        switch tab {
        case "Transcript", "Details", "Browser": .transcript
        case "Activity", "Results": .timeline
        default: AgentWorkspaceTab(rawValue: tab)
        }
    }

    // A displayed pair already has an exact binding from points(in:defaults:).
    // Only the action needs to resolve that binding again against live data.
    func recordedTab(in agent: NativeAgent) -> AgentWorkspaceTab? {
        if let message {
            // A grouped activity has a stable transcript ID of its own.
            // Pending sends never enter this recorded projection.
            guard agent.messages.filter({ $0.id == message }).count <= 1,
                  ChatTranscript.rows(for: agent).filter({ $0.id == message }).count == 1 else { return nil }
        }
        return destinationTab
    }
}

@MainActor @Observable final class ResumePointsStore {
    private var revision = 0
    private struct Entry {
        let fields: [String?]
        let key: String
        var point: ResumePoint?
    }

    // Cache only the current roster's position metadata, including misses.
    // Always return the fresh agent and recheck its message at navigation.
    @ObservationIgnored private var source: UserDefaults?
    @ObservationIgnored private var cache = [String: Entry]()

    func clearCache() {
        source = nil
        cache.removeAll()
    }

    func points(in state: NativeHostSnapshot, defaults: UserDefaults) -> [(NativeAgent, ResumePoint)] {
        _ = revision
        if source !== defaults {
            source = defaults
            cache.removeAll()
        }
        var positions = [(NativeAgent, ResumePoint)]()
        for agent in state.agents {
            let fields = ResumePoint.fields(agent, in: state)
            if let entry = cache[agent.id], entry.fields == fields {
                if let point = entry.point { positions.append((agent, point)) }
                continue
            }
            let key = ResumePoint.key(fields)
            let point = defaults.data(forKey: "widgets.resume." + key)
                .flatMap { try? JSONDecoder().decode(ResumePoint.self, from: $0) }
                .flatMap { $0.id == key ? $0 : nil }
            cache[agent.id] = Entry(fields: fields, key: key, point: point)
            if let point { positions.append((agent, point)) }
        }
        if cache.count > state.agents.count {
            let current = Set(state.agents.map(\.id))
            cache = cache.filter { current.contains($0.key) }
        }
        return positions.sorted { $0.1.date > $1.1.date }
    }

    func record(_ point: ResumePoint, defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(point) else { return }
        defaults.set(data, forKey: "widgets.resume." + point.id)
        if source === defaults, let chat = cache.first(where: { $0.value.key == point.id })?.key {
            cache[chat]?.point = point
        }
        revision &+= 1
    }
}

// Retain the last observed row across tab switches without writing to disk
// on each scroll. Only the selected agent workspace installs these hooks.
@MainActor final class ResumePointsVisit {
    enum Source { case widget, result }
    let source: Source
    let id: String
    var message: String?
    private(set) var restoredMessage: String?
    private(set) var destination: String?

    init(id: String, message: String? = nil, source: Source = .widget) {
        self.source = source
        self.id = id
        self.message = message
        restoredMessage = message
        destination = message
    }

    func prepareReturn() {
        restoredMessage = message
        destination = message
    }

    func scrollID(for rows: [ChatMessage]) -> String? {
        guard let destination, let row = rows.first(where: { $0.id == destination }) else { return nil }
        self.destination = nil
        return ChatMessageGroup(first: row).id
    }
}

struct ResumeVisibleMessage: PreferenceKey {
    static let defaultValue: String? = nil
    static func reduce(value: inout String?, nextValue: () -> String?) {
        let next = nextValue()
        if value == nil { value = next }
    }
}

extension View {
    @ViewBuilder func resumePosition(_ message: String, viewport: CGFloat?) -> some View {
        if let viewport {
            background {
                GeometryReader { geometry in
                    let frame = geometry.frame(in: .scrollView)
                    let visible = frame.maxY > 0 && frame.minY < viewport
                    Color.clear.preference(key: ResumeVisibleMessage.self, value: visible ? message : nil)
                }
            }
        } else { self }
    }
}

/// Track whether the reader was at the end before the transcript or viewport
/// changed. Scrolling away from it pauses following until the reader returns
/// or deliberately submits another message.
struct ChatReaderLayout: Equatable {
    let document: CGFloat
    let viewport: CGSize
    let atEnd: Bool
    var endOrigin: CGFloat { max(0, document - viewport.height) }

    // SwiftUI measures fractional lines. AppKit aligns the clip to the
    // display. Use the same end threshold before and after native resizing.
    static func reaches(_ end: CGFloat, from position: CGFloat) -> Bool {
        end - position < 1
    }
}

private extension ChatReaderLayout {
    init?(_ geometry: GeometryProxy) {
        guard let bounds = geometry.bounds(of: .scrollView), bounds.height > 0 else { return nil }
        document = geometry.size.height
        viewport = bounds.size
        atEnd = Self.reaches(document, from: bounds.maxY)
    }
}

enum ChatReaderTarget: Hashable {
    case document
    case message(String)
}

private struct ChatReaderEnd: NSViewRepresentable {
    let position: ChatReaderPosition

    func makeNSView(context: Context) -> NSView {
        let end = NSView()
        end.setAccessibilityElement(false)
        return end
    }

    func updateNSView(_ end: NSView, context: Context) {
        position.end = end
    }
}

@MainActor final class ChatReaderPosition: NSObject {
    /// A width change can make the old offset exceed the new document.
    /// Follow the paragraph crossing the top edge (or its message for
    /// non-text rows), preserving progress inside a wrapped paragraph.
    @MainActor private struct Passage {
        weak var row: NSView?
        let fraction, gap, original: CGFloat

        init(_ scroll: NSScrollView) {
            let clip = scroll.contentView
            let top = clip.bounds.minY
            var best: NSView?
            var frame = CGRect.zero
            func visit(_ view: NSView) {
                guard !view.isHidden, !(view is NSScrollView) else { return }
                if view is ChatSelectableText.TextView || view is ChatMessageHitArea.Area {
                    let bounds = view.convert(view.bounds, to: clip)
                    // The first visible lower edge picks a paragraph over
                    // its enclosing message, including between paragraphs.
                    if bounds.intersects(clip.bounds), bounds.height > 0,
                       best == nil || bounds.maxY < frame.maxY {
                        best = view
                        frame = bounds
                    }
                }
                for child in view.subviews { visit(child) }
            }
            if top > 0, let document = scroll.documentView { visit(document) }
            row = best
            fraction = best == nil ? 0 : max(0, top - frame.minY) / frame.height
            original = top
            gap = min(0, top - frame.minY)
        }

        func matches(_ scroll: NSScrollView) -> Bool {
            guard let row, row.enclosingScrollView === scroll, let document = scroll.documentView else { return false }
            // A temporarily shorter document can clamp a passage near its
            // end. Retain that passage until the reader moves away.
            let clip = scroll.contentView.bounds
            let expected = max(0, min(origin(in: scroll), document.frame.maxY - clip.height))
            return abs(expected - clip.minY) < 1
        }

        func origin(in scroll: NSScrollView) -> CGFloat {
            guard let row, row.enclosingScrollView === scroll else { return original }
            let frame = row.convert(row.bounds, to: scroll.contentView)
            return frame.minY + frame.height * fraction + gap
        }
    }

    @MainActor private final class Resize {
        var minimumOrigin: CGFloat
        let horizontal: Bool
        let passage: Passage?
        init(from origin: CGFloat, horizontal: Bool, passage: Passage?) {
            minimumOrigin = origin
            self.horizontal = horizontal
            self.passage = passage
        }
    }

    weak var end: NSView? {
        didSet {
            guard end !== oldValue else { return }
            NotificationCenter.default.removeObserver(self, name: NSScrollView.didEndLiveScrollNotification, object: nil)
            if end != nil {
                NotificationCenter.default.addObserver(self, selector: #selector(rememberPassage(_:)),
                    name: NSScrollView.didEndLiveScrollNotification, object: nil)
            }
        }
    }

    @objc private func rememberPassage(_ notification: Notification) {
        guard let scroll = notification.object as? NSScrollView, scroll === end?.enclosingScrollView,
              !following else { return }
        passage = Passage(scroll)
    }

    private var resizing: Resize?
    private var passage: Passage?
    var following = true {
        didSet {
            // Moving away from a clamped end invalidates its old passage
            // even if following was already paused. Returning is deliberate.
            passage = nil
            if !following { cancelResize() }
        }
    }
    private var previous: ChatReaderLayout?

    func shouldFollow(_ layout: ChatReaderLayout) -> Bool {
        defer { previous = layout }
        guard let previous else { return false }
        let horizontal = previous.viewport.width != layout.viewport.width
        // A late web measurement above the visible paragraph changes the
        // document without resizing the viewport. Avoid traversing rows on scroll.
        if !following, resizing == nil, previous.viewport == layout.viewport,
           previous.document != layout.document, let end, let scroll = end.enclosingScrollView,
           let passage, passage.row?.enclosingScrollView === scroll,
           abs(scroll.contentView.bounds.minY - passage.original) < 1, !passage.matches(scroll) {
            settleResize(end, from: previous.endOrigin, horizontal: false, preserve: true)
        }
        if (following || horizontal), resizing == nil, previous.viewport != layout.viewport, let end {
            settleResize(end, from: previous.endOrigin, horizontal: horizontal)
        }
        if let resizing {
            if resizing.passage != nil { return false }
            // A larger viewport can clamp the origin upward before a reply grows.
            resizing.minimumOrigin = min(resizing.minimumOrigin, layout.endOrigin)
            // Reflow can also shorten the native document before AppKit
            // adopts SwiftUI's smaller viewport. Track that actual scroll
            // limit so a clamped origin is not mistaken for reading history.
            if let scroll = end?.enclosingScrollView, let document = scroll.documentView {
                let nativeEnd = max(0, document.frame.maxY - scroll.contentView.bounds.height)
                resizing.minimumOrigin = min(resizing.minimumOrigin, nativeEnd)
            }
        }
        if layout.atEnd {
            if let passage, let scroll = end?.enclosingScrollView, passage.matches(scroll) { return false }
            following = true
            return false
        }
        // During a resize AppKit can update the origin separately from the
        // viewport. A partial move toward the new end is not a history scroll.
        guard resizing == nil else { return false }
        if previous.document == layout.document && previous.viewport == layout.viewport {
            following = false
        }
        return following
    }

    func cancelResize() {
        guard resizing != nil else { return }
        resizing = nil
        NotificationCenter.default.removeObserver(self, name: NSScrollView.didLiveScrollNotification, object: nil)
    }

    @objc private func readerScrolled(_ notification: Notification) {
        guard let scroll = notification.object as? NSScrollView, let document = scroll.documentView else { return }
        cancelResize()
        following = ChatReaderLayout.reaches(document.frame.maxY, from: scroll.contentView.bounds.maxY)
    }

    private func settleResize(_ end: NSView, from origin: CGFloat, horizontal: Bool, preserve: Bool = false) {
        guard let scroll = end.enclosingScrollView else { return }
        // Reuse the same row across divider drag updates unless the reader
        // scrolled to a different position. Never retain the row itself.
        if !preserve, !following, passage?.matches(scroll) != true { passage = Passage(scroll) }
        let request = Resize(from: origin, horizontal: horizontal, passage: passage)
        resizing = request
        // An intentional small scroll can land between the old and new ends.
        NotificationCenter.default.addObserver(self, selector: #selector(readerScrolled(_:)),
            name: NSScrollView.didLiveScrollNotification, object: scroll)
        // On macOS 26 the proxy can still address the previous layout here.
        // Read the native document and clip together after the resize commits.
        DispatchQueue.main.async { [weak self, weak end] in
            guard let self, self.resizing === request else { return }
            cancelResize()
            guard let end, self.end === end, end.window != nil,
                  let scroll = end.enclosingScrollView, let document = scroll.documentView else { return }
            let clip = scroll.contentView
            let limit = max(0, document.frame.maxY - clip.bounds.height)
            let target: CGFloat
            if let passage = request.passage {
                guard !following else { return }
                target = min(limit, max(0, passage.origin(in: scroll)))
            } else {
                guard following, !ChatReaderLayout.reaches(limit, from: clip.bounds.minY) else { return }
                // Width changes reflow every line and may move the clip either
                // way. Live scrolling cancels this request independently.
                guard request.horizontal || ChatReaderLayout.reaches(request.minimumOrigin, from: clip.bounds.minY) else {
                    following = false
                    return
                }
                target = limit
            }
            guard clip.bounds.minY != target else { return }
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: target))
            scroll.reflectScrolledClipView(clip)
            if preserve { self.passage = Passage(scroll) }
        }
    }
}

struct ChatTranscriptReader<Document: View>: View {
    let visit: ResumePointsVisit?
    let messages: [ChatMessage]
    let submissions: ChatDrafts
    var gutter: AstraScrollGutter = .reserved
    @ViewBuilder var content: () -> Document
    @State private var position = ChatReaderPosition()

    var body: some View {
        let latest = ChatSubmissionAnchor(owner: ObjectIdentifier(submissions), id: submissions.latestSubmissionID)
        ScrollViewReader { proxy in
            AstraScrollView(gutter: gutter) {
                content()
                    .overlay(alignment: .bottom) {
                        ChatReaderEnd(position: position)
                            .frame(width: 1, height: 1).allowsHitTesting(false).accessibilityHidden(true)
                            .id(ChatReaderTarget.document)
                    }
                    .onGeometryChange(for: ChatReaderLayout?.self, of: { ChatReaderLayout($0) }) { layout in
                        if let layout, position.shouldFollow(layout) {
                            proxy.scrollTo(ChatReaderTarget.document, anchor: .bottom)
                        }
                    }
            }
            .defaultScrollAnchor(visit?.restoredMessage == nil ? .bottom : .top)
            .onDisappear {
                position.cancelResize()
                visit?.prepareReturn()
            }
            .onChange(of: latest) { previous, next in
                if next.destination(after: previous, in: messages) != nil {
                    position.following = true
                    proxy.scrollTo(ChatReaderTarget.document, anchor: .bottom)
                }
            }
            .onPreferenceChange(ResumeVisibleMessage.self) { id in
                guard let visit, let id, messages.contains(where: { $0.id == id }) else { return }
                // Wait for the first visible row so the lazy history has a valid
                // scroll target and the initial anchor has been applied.
                if let target = visit.scrollID(for: messages) {
                    position.following = false
                    proxy.scrollTo(ChatReaderTarget.message(target), anchor: .top)
                } else {
                    visit.message = id
                }
            }
        }
    }
}

struct ChatSubmissionAnchor: Equatable {
    let owner: ObjectIdentifier
    let id: String?

    func destination(after previous: Self, in messages: [ChatMessage]) -> String? {
        guard owner == previous.owner, let id, id != previous.id,
              messages.contains(where: { $0.role == .user && $0.id == id }) else { return nil }
        return id
    }
}

extension GraphAgentSelection {
    @MainActor func visit(in workspace: Workspace, agent: NativeAgent) -> ResumePointsVisit? {
        // A direct result link is a one-time reading destination even if
        // the user hasn't opted into saving positions via Resume Points.
        guard workspace.resumePointsEnabled || resumeVisit?.source == .result,
              let state = workspace.host.snapshot, state.agents.contains(agent) else { return nil }
        let key = ResumePoint.key(agent, in: state)
        // A selected tab can outlive a change of default project or account.
        // Never apply its pending transcript jump to the new binding.
        if let resumeVisit { return resumeVisit.id == key ? resumeVisit : nil }
        let visit = ResumePointsVisit(id: key)
        resumeVisit = visit
        return visit
    }
}
