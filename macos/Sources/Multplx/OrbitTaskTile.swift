import SwiftUI

enum TaskTileCorner: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    var left: Bool { self == .topLeft || self == .bottomLeft }
    var top: Bool { self == .topLeft || self == .topRight }

    @MainActor var cursor: NSCursor {
        if #available(macOS 15, *) {
            let position: NSCursor.FrameResizePosition = switch self {
            case .topLeft: .topLeft
            case .topRight: .topRight
            case .bottomLeft: .bottomLeft
            case .bottomRight: .bottomRight
            }
            return .frameResize(position: position, directions: .all)
        }
        return .crosshair
    }
}

/// Persist offsets from the bottom and outer edges, so resizing a window
/// keeps the task tile beside the composer. No task data goes into defaults.
struct TaskTilePlacement: Codable, Equatable {
    var right = false
    var inset: CGFloat = 32
    var bottom: CGFloat = 24
    var width: CGFloat = 216
    var height: CGFloat = 168

    static func restore(_ data: Data) -> Self {
        (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    var description: String {
        "\(right ? "Right" : "Left"), \(Int(width)) by \(Int(height)) points"
    }

    var visibleRows: Int { max(0, Int((height - 48) / 26)) }
}

struct TaskTileArea {
    let size: CGSize
    let width: CGFloat

    init?(_ size: CGSize) {
        // Reserve the entire center column, even while a draft is expanding.
        width = min(480, (size.width - 440) / 2 - 12)
        guard width >= 96, size.height >= 96 else { return nil }
        self.size = size
    }

    func fitted(_ value: TaskTilePlacement) -> TaskTilePlacement {
        let w = min(width, max(96, value.width))
        let h = min(size.height - 24, max(72, value.height))
        return TaskTilePlacement(right: value.right, inset: min(width + 12 - w, max(12, value.inset)),
                                 bottom: min(size.height - 12 - h, max(12, value.bottom)), width: w, height: h)
    }

    func frame(_ value: TaskTilePlacement) -> CGRect {
        let x = value.right ? size.width - value.inset - value.width : value.inset
        return CGRect(x: x, y: size.height - value.bottom - value.height, width: value.width, height: value.height)
    }

    func edit(_ original: TaskTilePlacement, by delta: CGSize, corner: TaskTileCorner?) -> TaskTilePlacement {
        let start = frame(original)
        let dx = (delta.width / 4).rounded() * 4
        let dy = (delta.height / 4).rounded() * 4
        guard let corner else {
            let right = start.midX + dx > size.width / 2
            let inset = right ? size.width - start.maxX - dx : start.minX + dx
            return fitted(TaskTilePlacement(right: right, inset: inset, bottom: original.bottom - dy,
                                            width: start.width, height: start.height))
        }

        // Clamp the selected corner only. The opposite edge never drifts.
        let outside = corner.left != original.right
        let wLimit = outside ? original.width + original.inset - 12 : width + 12 - original.inset
        let hLimit = corner.top ? size.height - 12 - original.bottom : original.height + original.bottom - 12
        let w = min(wLimit, max(96, original.width + (corner.left ? -dx : dx)))
        let h = min(hLimit, max(72, original.height + (corner.top ? -dy : dy)))
        return TaskTilePlacement(right: original.right, inset: original.inset + (outside ? original.width - w : 0),
                                 bottom: original.bottom + (corner.top ? 0 : original.height - h), width: w, height: h)
    }
}

struct OrbitTaskTile: View {
    let workspace: Workspace
    let snapshot: PortfolioSnapshot
    @AppStorage private var stored: Data
    @State private var preview: TaskTilePlacement?
    @Environment(\.accessibilityReduceTransparency) private var opaque

    init(workspace: Workspace, snapshot: PortfolioSnapshot) {
        self.workspace = workspace
        self.snapshot = snapshot
        let id = workspace.host.snapshot?.homeID ?? "preview"
        _stored = AppStorage(wrappedValue: Data(), "orbit.tasks.layout." + id)
    }

    var body: some View {
        GeometryReader { proxy in
            if let area = TaskTileArea(proxy.size) {
                let base = area.fitted(.restore(stored))
                let layout = area.fitted(preview ?? base)
                let frame = area.frame(layout)
                tile(layout, base: base, area: area)
                    .position(x: frame.midX, y: frame.midY)
            }
        }
        .onDisappear { preview = nil }
    }

    private func tile(_ layout: TaskTilePlacement, base: TaskTilePlacement, area: TaskTileArea) -> some View {
        let stale = !workspace.store.hasLiveProjection || snapshot.freshness.partial
        let rows = snapshot.active + snapshot.tasks.filter(\.isHistory)
        let compact = layout.width < 144 || layout.height < 96
        let font = max(11, min(17, layout.width / 16, layout.height / 12))
        let border = RoundedRectangle(cornerRadius: compact ? 12 : 17, style: .continuous)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                HStack(spacing: 7) {
                    if !compact {
                        Image(systemName: "checklist")
                            .frame(width: 21, height: 21)
                            .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }
                    Text("Tasks").fontWeight(.semibold)
                    Spacer(minLength: 0)
                }
                .frame(height: 24)
                .contentShape(Rectangle())
                .overlay { handle(base, area, corner: nil) }
                .focusable()
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
                    let x = key.key == .leftArrow ? -1 : key.key == .rightArrow ? 1 : 0
                    let y = key.key == .upArrow ? -1 : key.key == .downArrow ? 1 : 0
                    let resize = key.modifiers.contains(.shift)
                    let corner: TaskTileCorner? = resize ? (base.right ? .topLeft : .topRight) : nil
                    let delta = CGSize(width: (resize && base.right ? -x : x) * 4, height: (resize ? -y : y) * 4)
                    save(area.edit(base, by: delta, corner: corner))
                    return .handled
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Move Tasks")
                .accessibilityValue(layout.description)
                .accessibilityHint("Arrow keys move. Shift and arrows resize.")
                .help("Drag to move, or drag any corner to resize. Use arrows to move or Shift and arrows to resize.")
                Button(action: workspace.showTasks) {
                    Image(systemName: "arrow.up.right").frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .accessibilityLabel("Open all tasks")
                .help("Open all tasks")
            }
            let count = layout.visibleRows - (stale ? 1 : 0)
            if count <= 0 || rows.isEmpty {
                Button(action: workspace.showTasks) {
                    Text(stale ? "Last known" : rows.isEmpty ? "No tasks" : "\(rows.count) tasks")
                        .foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
            } else {
                if stale { Text("Last known").font(.caption).foregroundStyle(.secondary) }
                ForEach(rows.prefix(count)) { task in
                    Button {
                        guard workspace.store.snapshot?.tasks.contains(where: { $0.key == task.key }) == true else { return }
                        workspace.showTask(task.key)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: task.decisions.contains(where: \.isOpen) ? "questionmark.circle" :
                                    task.state == "completed" ? "checkmark.circle" : "circle")
                            Text(verbatim: task.title).lineLimit(1)
                            Spacer(minLength: 0)
                            if layout.width >= 230 {
                                Text(verbatim: task.statusLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .frame(maxHeight: 34)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("\(task.title), \(task.project.name), \(task.statusLabel)")
                    .help("\(task.title) · \(task.project.name) · \(task.statusLabel)")
                }
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: font))
        .padding(compact ? 7 : 12)
        .frame(width: layout.width, height: layout.height, alignment: .topLeading)
        .background(Color(white: 0.09).opacity(opaque ? 1 : 0.65), in: border)
        .overlay(border.strokeBorder(.white.opacity(0.1)))
        .contextMenu {
            Button("Open all tasks", action: workspace.showTasks)
            Button(base.right ? "Move to left" : "Move to right") {
                var moved = base
                moved.right.toggle()
                save(moved)
            }
            Button("Reset position and size") { stored = Data() }
        }
        .overlay {
            ForEach(TaskTileCorner.allCases, id: \.self) { corner in
                handle(base, area, corner: corner)
                    .frame(width: 14, height: 14)
                    .position(x: corner.left ? 7 : layout.width - 7, y: corner.top ? 7 : layout.height - 7)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("orbit.tasks")
    }

    private func handle(_ base: TaskTilePlacement, _ area: TaskTileArea, corner: TaskTileCorner?) -> some View {
        TaskTileHandle(cursor: corner?.cursor ?? .openHand) { delta, ended in
            let next = area.edit(base, by: delta, corner: corner)
            preview = ended ? nil : next
            if ended && next != base { save(next) }
        }
        .accessibilityHidden(true)
    }

    private func save(_ value: TaskTilePlacement) {
        if let data = try? JSONEncoder().encode(value) { stored = data }
    }
}

/// A native cursor rect exists only over the title or one invisible corner.
/// Convert both points into the same local coordinate space on every event
/// so movement of the tile and workspace zoom never distort the drag.
private struct TaskTileHandle: NSViewRepresentable {
    let cursor: NSCursor
    let change: (CGSize, Bool) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }

    func updateNSView(_ view: Surface, context: Context) {
        view.cursor = cursor
        view.change = change
    }

    final class Surface: NSView {
        var cursor = NSCursor.openHand
        var change: ((CGSize, Bool) -> Void)?
        private var start: CGPoint?
        override var isFlipped: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: cursor) }
        override func mouseDown(with event: NSEvent) { start = event.locationInWindow }
        override func mouseDragged(with event: NSEvent) { update(event, ended: false) }
        override func mouseUp(with event: NSEvent) { update(event, ended: true) }
        override func cancelOperation(_ sender: Any?) {
            start = nil
            change?(.zero, true)
        }

        private func update(_ event: NSEvent, ended: Bool) {
            guard let start else { return }
            let a = convert(start, from: nil)
            let b = convert(event.locationInWindow, from: nil)
            if ended { self.start = nil }
            change?(CGSize(width: b.x - a.x, height: b.y - a.y), ended)
        }
    }
}
