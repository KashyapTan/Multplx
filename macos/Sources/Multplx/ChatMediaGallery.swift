import SwiftUI

/// Only the host can attach an image to a public message. Neither a path
/// in the reply nor an attachment handle is a source for a thumbnail.
struct ChatMediaGallery: View {
    let items: [ChatImageItem]
    let style: ChatMediaStyle
    @Environment(NativeHostStore.self) private var host: NativeHostStore?
    @Environment(FilePreviewNavigation.self) private var previews: FilePreviewNavigation?
    @Environment(\.activeChatMessage) private var active

    var body: some View {
        ChatMediaStrip(items: items, style: style, available: host?.hasLiveSnapshot == true,
                       thumbnail: { item in try? await host?.chatImageThumbnail(item) }) { id in
            active.wrappedValue = nil
            previews?.present { close in
                MediaViewer(items: items, selectedID: id, close: close)
            }
        }
    }
}

enum ChatMediaStyle {
    case answer, compact, tool

    var identifier: String { self == .tool ? "chat-tool-image" : "chat-image" }
    var spacing: CGFloat { self == .compact ? 5 : 9 }
    var controlGap: CGFloat { self == .compact ? 0 : 4 }
    var singleWidth: CGFloat {
        switch self {
        case .answer: 480
        case .compact: 124
        case .tool: 232
        }
    }
}

/// The same measurement reserves space before thumbnails load and determines
/// how many images can share the row. Avoid a second layout pass in the
/// vertical transcript, particularly when Home measures its recent messages.
struct ChatMediaLayout: Layout {
    let style: ChatMediaStyle
    let count: Int

    struct Track {
        let visible: Int
        let width, height: CGFloat
    }

    func track(in width: CGFloat) -> Track {
        let gap = style.spacing
        let ideal = style == .answer ? 392 : style.singleWidth
        let visible = max(1, Int(min(CGFloat(count), (width + gap) / (ideal + gap))))
        let share = max(0, (width + gap) / CGFloat(visible) - gap)
        let tile: CGFloat
        if visible == count {
            tile = min(share, ideal * 1.08)
        } else if visible > 1 {
            tile = share
        } else {
            // Leave part of a neighbor in view as a horizontal scroll cue.
            tile = max(share * 0.56, min(ideal, share * 0.7))
        }
        return Track(visible: visible, width: tile, height: min(ideal * 1.08, tile) / 1.75)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? style.singleWidth
        let track = track(in: width)
        let controls = track.visible < count ? 25 + style.controlGap : 0
        return CGSize(width: width, height: track.height + controls)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

/// The scroll position follows a stable image ID. Keep chat's vertical
/// reader independent of the horizontal scroll view.
struct ChatMediaStrip: View {
    let items: [ChatImageItem]
    let style: ChatMediaStyle
    let available: Bool
    let thumbnail: @MainActor (ChatImageItem) async -> CGImage?
    let open: @MainActor (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatPalette) private var palette
    @State private var position: String?
    @FocusState private var focused: Bool
    @State private var keyboardDestination: String?

    var body: some View {
        Group {
            if items.count > 1 {
                let layout = ChatMediaLayout(style: style, count: items.count)
                layout {
                    GeometryReader { viewport in
                        gallery(layout, width: viewport.size.width)
                    }
                }
            } else if let first = items.first {
                Color.clear.aspectRatio(1.75, contentMode: .fit)
                    .overlay { tile(first, at: 0, visible: 1) }
                    .frame(maxWidth: style.singleWidth)
            }
        }
        .foregroundStyle(style == .compact ? Color.primary : palette?.text.color ?? Color.primary)
        .preference(key: ChatRowInteraction.self, value: focused)
    }

    @ViewBuilder private func gallery(_ layout: ChatMediaLayout, width: CGFloat) -> some View {
        let track = layout.track(in: width)
        let tiles = ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
            tile(item, at: index, visible: track.visible)
                .frame(width: track.width, height: track.height)
        }
        if track.visible == items.count {
            keyboard(visible: track.visible) {
                HStack(spacing: style.spacing) { tiles }
            }
        } else {
            VStack(spacing: style.controlGap) {
                keyboard(visible: track.visible) {
                    ScrollViewReader { reader in
                        let anchor: UnitPoint = track.visible == 1 ? .center : .leading
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: style.spacing) { tiles }
                                .scrollTargetLayout()
                        }
                        .frame(height: track.height)
                        .scrollTargetBehavior(.viewAligned)
                        .scrollPosition(id: $position, anchor: anchor)
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                        // Resizing can reset the clip offset but leave the ID unchanged.
                        // Wait for the new scroll targets and respect any newer selection.
                        .task(id: width) {
                            guard let target = position else { return }
                            await Task.yield()
                            guard !Task.isCancelled, position == target else { return }
                            reader.scrollTo(target, anchor: anchor)
                        }
                    }
                }
                controls(visible: track.visible)
            }
        }
    }

    private func first(visible: Int) -> Int {
        min(items.firstIndex { $0.id == position } ?? 0, items.count - visible)
    }

    private func controls(visible: Int) -> some View {
        let index = first(visible: visible)
        let range = visible == 1 ? "\(index + 1)" : "\(index + 1)–\(index + visible)"
        return HStack(spacing: 6) {
            AstraIconButton("Previous image", icon: "chevron-left", size: 13) { move(to: index - 1) }
                .disabled(index == 0)
                .accessibilityIdentifier(style.identifier + "-previous")
            Text(verbatim: "\(range) / \(items.count)")
                .font(.astra(size: 12, weight: .medium)).monospacedDigit()
                .lineLimit(1).fixedSize()
                .accessibilityIdentifier(style.identifier + "-position")
            AstraIconButton("Next image", icon: "chevron-right", size: 13) { move(to: index + 1) }
                .disabled(index + visible == items.count)
                .accessibilityIdentifier(style.identifier + "-next")
        }
    }

    private func move(to index: Int, animated: Bool = true) {
        guard items.indices.contains(index) else { return }
        withAnimation(reduceMotion || !animated ? nil : .easeInOut(duration: 0.2)) {
            position = items[index].id
        }
    }

    private func selected(visible: Int) -> Int {
        let start = first(visible: visible)
        guard let keyboardDestination,
              let index = items.firstIndex(where: { $0.id == keyboardDestination }),
              (start..<(start + visible)).contains(index) else { return start }
        return index
    }

    // The viewport owns keyboard focus. Individual lazy cells may not exist
    // when Home or End moves directly to a distant image.
    private func keyboard<Content: View>(visible: Int, @ViewBuilder content: () -> Content) -> some View {
        content()
            .focusable(available)
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end, .space, .return]) { press in
                guard available,
                      press.modifiers.intersection([.command, .control, .shift, .option]).isEmpty else { return .ignored }
                let index = selected(visible: visible)
                let next: Int
                switch press.key {
                case .leftArrow: next = index - 1
                case .rightArrow: next = index + 1
                case .home: next = 0
                case .end: next = items.count - 1
                case .space, .return:
                    if press.phase == .down { open(items[index].id) }
                    return .handled
                default: return .ignored
                }
                guard items.indices.contains(next) else { return .handled }
                let start = first(visible: visible)
                if next < start { move(to: next, animated: false) }
                if next >= start + visible { move(to: next - visible + 1, animated: false) }
                keyboardDestination = items[next].id
                return .handled
            }
    }

    private func tile(_ item: ChatImageItem, at index: Int, visible: Int) -> some View {
        ChatMediaTile(item: item, index: index, count: items.count, style: style,
                      available: available, thumbnail: thumbnail, open: open)
            .overlay {
                if focused && index == selected(visible: visible) {
                    RoundedRectangle(cornerRadius: style == .compact ? 6 : 10)
                        .strokeBorder(Color.accentColor, lineWidth: 3).allowsHitTesting(false)
                }
            }
    }
}

private struct ChatMediaTile: View {
    let item: ChatImageItem
    let index, count: Int
    let style: ChatMediaStyle
    let available: Bool
    let thumbnail: @MainActor (ChatImageItem) async -> CGImage?
    let open: @MainActor (String) -> Void
    @State private var result: Result?
    @State private var hovered = false

    private struct Request: Equatable {
        let item: ChatImageItem
        let available: Bool
    }

    private struct Result {
        let request: Request
        let image: CGImage?
    }

    private var label: String {
        let format = item.image.mime.dropFirst("image/".count).uppercased()
        let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: item.image.size), countStyle: .file)
        return "Open image \(index + 1) of \(count) · \(format) · \(size)"
    }

    var body: some View {
        let request = Request(item: item, available: available)
        let current = result?.request == request ? result : nil
        let state = !available ? "Offline" : current == nil ? "Loading" :
            current?.image == nil ? "Preview unavailable" : "Loaded"
        let shape = RoundedRectangle(cornerRadius: style == .compact ? 6 : 10)
        Button { open(item.id) } label: {
            ZStack {
                shape.fill(.primary.opacity(0.045))
                if let image = current?.image {
                    Image(decorative: image, scale: 1)
                        .resizable().interpolation(.high).scaledToFit()
                } else if !available || current != nil {
                    VStack(spacing: 5) {
                        AstraIcon("image", size: 18)
                        Text(verbatim: state).font(.astra(size: 12)).lineLimit(1)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(.primary.opacity(hovered ? 0.35 : 0.12)))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .focusable(available && count == 1)
        .onKeyPress(keys: [.space, .return], phases: .down) { press in
            guard available, press.modifiers.isEmpty else { return .ignored }
            open(item.id)
            return .handled
        }
        .onHover { hovered = $0 }
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityValue(Text(verbatim: state))
        .accessibilityIdentifier("\(style.identifier)-\(index + 1)")
        .help(Text(verbatim: available ? label : "Reconnect to view this image"))
        .task(id: request) {
            result = nil
            guard request.available else { return }
            let image = await thumbnail(request.item)
            guard !Task.isCancelled else { return }
            result = Result(request: request, image: image)
        }
        .onDisappear { result = nil }
    }
}
