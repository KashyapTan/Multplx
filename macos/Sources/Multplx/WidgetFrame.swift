import SwiftUI

/// Padding responds separately on each axis. Making a card taller must never
/// shrink its usable height or suddenly remove columns from its content.
struct WidgetFrameMetrics {
    let horizontal: CGFloat
    let vertical: CGFloat
    let available: CGSize
    static let grip: CGFloat = 22
    static let control: CGFloat = 22

    static func background(expanded: Bool, reduceTransparency: Bool, contrast: ColorSchemeContrast)
        -> (fill: Color, material: Material?) {
        if reduceTransparency || contrast == .increased { return (AstraStyle.base, nil) }
        // Only an enlarged widget overlaps other widgets and the composer.
        // Diffuse their text behind the same tint without dimming the content.
        return (AstraStyle.base.opacity(0.25), expanded ? .regular : nil)
    }

    static func border(resizing: Bool, contrast: ColorSchemeContrast) -> Color {
        AstraStyle.text.opacity(resizing ? 0.85 : contrast == .increased ? 0.5 : 0.08)
    }

    init(_ size: TaskTilePlacement, collapsed: Bool, warning: Bool = false) {
        horizontal = collapsed ? 6 : min(12, 7 + max(0, size.width - 96) / 16)
        vertical = collapsed ? 6 : min(12, 7 + max(0, size.height - 72) / 12)
        let reserve = collapsed ? Self.grip + Self.control + 2 + (warning ? 24 : 0) : 0
        available = CGSize(width: size.width - 2 * horizontal - reserve,
                           height: collapsed ? 24 : size.height - 2 * vertical - 28)
    }
}

struct WidgetManipulation: Equatable {
    let id: WidgetBoardID
    let resizing: Bool
}

/// One shared native frame for built-ins and extensions. Preview movement locally, writing
/// preferences only at the end of the gesture, never on every mouse event.
struct WidgetFrame<Content: View>: View {
    let slot: MixedWidgetPlan.Slot
    let area: TaskTileArea
    let workspace: Workspace
    let update: (WidgetBoardEntry, Bool) -> Void
    @Binding var manipulation: WidgetManipulation?
    var expanded = false
    var toggleExpansion: (() -> Void)?
    @ViewBuilder let content: (CGSize) -> Content
    @ScaledMetric(relativeTo: .body) private var textScale: CGFloat = 1
    @State private var count: WidgetCount?
    @State private var preview: TaskTilePlacement?
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    private var kind: WidgetBoardEntry { slot.item }
    private var resizeActive: Bool { manipulation?.id == slot.id && manipulation?.resizing == true && preview != nil }
    private var scope: TaskTileHandle.Scope {
        .init(size: area.size, placement: slot.placement, enabled: enabled && !expanded)
    }
    private var collapsed: Bool { !expanded && slot.item.collapsed }
    private var size: TaskTilePlacement {
        expanded ? MixedWidgetPlan.enlargement(in: area.size) : preview ?? slot.placement
    }
    private var narrow: Bool { size.width < 150 || size.height < 96 }
    private var warning: Bool { kind.native == .stayAwake && workspace.widgets.awake.cleanupUnconfirmed }
    private var metrics: WidgetFrameMetrics { WidgetFrameMetrics(size, collapsed: collapsed, warning: warning) }

    var body: some View {
        let rect = area.frame(size)
        let available = metrics.available
        let shape = RoundedRectangle(cornerRadius: narrow ? 12 : 17, style: .continuous)
        let panel = WidgetFrameMetrics.background(expanded: expanded, reduceTransparency: opaque, contrast: contrast)
        let webBody = kind.registration != nil && !collapsed
        let card = ZStack(alignment: .topLeading) {
            accessible(header, when: webBody)
            content(available)
                .scrollContentBackground(.hidden)
                .onPreferenceChange(WidgetCountPreference.self) { count = $0 }
                .lineLimit(collapsed ? 1 : nil)
                .minimumScaleFactor(collapsed ? 0.8 : 1)
                .frame(width: available.width, height: available.height, alignment: collapsed ? .leading : .topLeading)
                .clipped()
                .contentShape(Rectangle())
                .offset(x: collapsed ? WidgetFrameMetrics.grip : 0, y: collapsed ? 0 : 28)
        }
        .padding(.horizontal, metrics.horizontal)
        .padding(.vertical, metrics.vertical)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .font(.astra(size: min(16, max(11, size.width / 16)) * textScale))
        .astraButtonStyle(.plain)
        .foregroundStyle(AstraStyle.text, contrast == .increased ? AstraStyle.text : AstraStyle.muted)
        .background(panel.fill, in: shape)
        .background {
            if let material = panel.material { shape.fill(material) }
        }
        .overlay(shape.strokeBorder(WidgetFrameMetrics.border(resizing: resizeActive, contrast: contrast)))
        .overlay(alignment: .top) {
            if resizeActive { WidgetSizeLabel(placement: size) }
        }
        .onChange(of: scope) { clearPreview() }
        .onDisappear { clearPreview() }
        .contextMenu { actions }
        .overlay { resizeHandles }

        accessible(card, when: !webBody)
            .transformAnchorPreference(key: WidgetBoardAnchors.self, value: .bounds) { anchors, bounds in
                // Preserve the content anchor published inside the native frame.
                if preview != nil { anchors.append(.preview(slot.id, bounds)) }
            }
            .position(x: rect.midX, y: rect.midY)
            .zIndex(expanded ? 3 : preview == nil ? 0 : 1)
    }

    // Prioritize native controls over the graph. Live HTML belongs to
    // the shared browser, so only its card header joins this group.
    @ViewBuilder private func accessible<V: View>(_ view: V, when enabled: Bool) -> some View {
        if enabled {
            view.accessibilityElement(children: .contain)
                .accessibilityIdentifier("orbit." + kind.rawValue)
                .accessibilitySortPriority(1)
        } else {
            view
        }
    }

    @ViewBuilder private var resizeHandles: some View {
        if !expanded {
            ForEach(TaskTileCorner.allCases, id: \.self) { corner in
                handle(corner)
                    .frame(width: 14, height: 14)
                    .help("Drag to resize " + kind.title)
                    .position(x: corner.left ? 7 : size.width - 7, y: corner.top ? 7 : size.height - 7)
            }
        }
    }

    private var title: some View {
        HStack(spacing: size.width < 140 ? 3 : 5) {
            if collapsed || !narrow || kind.native != .tasks {
                kind.icon
                    .frame(width: 20, height: 20)
                    .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
            }
            if !collapsed {
                ViewThatFits(in: .horizontal) {
                    if let count {
                        HStack(spacing: 5) {
                            Text(kind.title).fontWeight(.semibold)
                            WidgetCountBadge(value: count)
                        }.lineLimit(1).fixedSize()
                    }
                    Text(kind.title).fontWeight(.semibold).lineLimit(1).fixedSize()
                    Text(kind.briefTitle).font(.astra(.caption, weight: .medium)).lineLimit(1).fixedSize()
                    if kind.registration != nil {
                        Text(verbatim: kind.title).font(.astra(.caption, weight: .medium)).lineLimit(1)
                    } else {
                        Color.clear.frame(width: 1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var gripDescription: String {
        guard let count else { return size.description }
        return count.description + ", " + size.description
    }

    private var gripHelp: String {
        var lines = [kind.title, kind.detail]
        if let count { lines.append(count.description) }
        if !expanded { lines.append("Drag to move or drag a corner to resize.") }
        return lines.joined(separator: "\n")
    }

    private var grip: some View {
        title
            .frame(maxWidth: collapsed ? WidgetFrameMetrics.grip : .infinity, minHeight: 24, maxHeight: 24)
            .contentShape(Rectangle())
            .overlay { if !expanded { handle(nil) } }
            .astraKeyboardFocus()
            .focusable(!expanded).astraKeyboardFocus()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .return]) { key in
                guard !expanded else { return .ignored }
                keyboard(key)
                return .handled
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(expanded ? kind.title : "Move " + kind.title)
            .accessibilityValue(gripDescription)
            .accessibilityHint("Arrows move. Shift and arrows resize. Option and left or right changes sides.")
            .accessibilityAction(named: "Switch sides", switchSides)
            .accessibilityAction(named: "Increase width") { resizeBy(width: 4) }
            .accessibilityAction(named: "Decrease width") { resizeBy(width: -4) }
            .accessibilityAction(named: "Increase height") { resizeBy(height: 4) }
            .accessibilityAction(named: "Decrease height") { resizeBy(height: -4) }
            .accessibilityAction(named: "Reset position and size") { if !expanded { commit(kind.initial) } }
            .help(gripHelp)
    }

    private var header: some View {
        HStack(spacing: 2) {
            grip
            if collapsed { Spacer(minLength: 0) }
            if !collapsed && kind.native == .tasks && size.width >= 130 {
                Button(action: workspace.showTasks) {
                    AstraIcon("arrow-up-right", size: 14)
                        .frame(width: WidgetFrameMetrics.control, height: 24).contentShape(Rectangle())
                }
                .accessibilityLabel("Open all tasks").help("Open all tasks")
            }
            if !collapsed, size.width >= 176, let item = kind.registration {
                WidgetPlacementMenu(item: item, workspace: workspace)
            }
            if let toggleExpansion, !collapsed, !warning || size.width >= 124 {
                Button(action: toggleExpansion) {
                    AstraIcon(expanded ? "x" : "maximize", size: 14)
                        .frame(width: WidgetFrameMetrics.control, height: 24).contentShape(Rectangle())
                }
                .keyboardShortcut(expanded ? .cancelAction : nil)
                .accessibilityIdentifier("widget-enlarge-" + kind.rawValue)
                .accessibilityLabel((expanded ? "Close enlarged " : "Enlarge ") + kind.title)
                .help((expanded ? "Close enlarged " : "Enlarge ") + kind.title)
            }
            if warning { StayAwakeBadge(session: workspace.widgets.awake) }
            if !expanded {
                Button(action: fold) {
                    AstraIcon(collapsed ? "chevron-down" : "chevron-up", size: 14)
                        .frame(width: WidgetFrameMetrics.control, height: 24).contentShape(Rectangle())
                }
                .accessibilityLabel((collapsed ? "Expand " : "Collapse ") + kind.title)
                .help((collapsed ? "Expand " : "Collapse ") + kind.title)
            }
        }
        .frame(width: size.width - 2 * metrics.horizontal, height: 24)
    }

    @ViewBuilder private var actions: some View {
        if kind.native == .tasks { Button("Open all tasks", action: workspace.showTasks) }
        if let toggleExpansion {
            Button(expanded ? "Restore size" : "Enlarge", action: toggleExpansion)
        }
        if !expanded { arrangement }
    }

    @ViewBuilder private var arrangement: some View {
        Button(collapsed ? "Expand" : "Collapse", action: fold)
        Button(size.right ? "Move to left" : "Move to right", action: switchSides)
        Button("Reset position and size") { commit(kind.initial) }
        Divider()
        Button("Hide " + kind.title) {
            var item = slot.item
            item.hidden = true
            update(item, false)
        }
    }

    private func resizeBy(width: CGFloat = 0, height: CGFloat = 0) {
        guard !expanded, !collapsed || height == 0 else { return }
        let delta = CGSize(width: size.right ? -width : width, height: -height)
        commit(edit(delta, size.right ? .topLeft : .topRight), resizing: true)
    }

    private func keyboard(_ key: KeyPress) {
        if key.key == .return { fold(); return }
        let dx: CGFloat = key.key == .leftArrow ? -4 : key.key == .rightArrow ? 4 : 0
        let dy: CGFloat = key.key == .upArrow ? -4 : key.key == .downArrow ? 4 : 0
        if key.modifiers.contains(.option), dx != 0 {
            if size.right != (dx > 0) { switchSides() }
            return
        }
        let resize = key.modifiers.contains(.shift)
        let corner: TaskTileCorner? = resize ? (size.right ? .topLeft : .topRight) : nil
        let delta = CGSize(width: resize && size.right ? -dx : dx, height: resize ? -dy : dy)
        commit(edit(delta, corner), resizing: resize)
    }

    private func edit(_ delta: CGSize, _ corner: TaskTileCorner?) -> TaskTilePlacement {
        area.edit(slot.placement, by: delta, corner: corner, collapsed: collapsed)
    }

    private func handle(_ corner: TaskTileCorner?) -> some View {
        TaskTileHandle(cursor: corner?.cursor ?? .openHand, scope: scope) { change in
            switch change {
            case .preview(let delta):
                preview = edit(delta, corner)
                let gesture = WidgetManipulation(id: slot.id, resizing: corner != nil)
                if manipulation != gesture { manipulation = gesture }
            case .commit(let delta):
                let next = edit(delta, corner)
                clearPreview()
                if next != slot.placement { commit(next, resizing: corner != nil) }
            case .cancel:
                clearPreview()
            }
        }.accessibilityHidden(true)
    }

    private func clearPreview() {
        preview = nil
        if manipulation?.id == slot.id { manipulation = nil }
    }

    private func fold() {
        var item = slot.item
        item.collapsed.toggle()
        update(item, false)
    }

    private func switchSides() {
        guard !expanded else { return }
        var moved = slot.item.placement
        moved.right.toggle()
        commit(moved)
    }

    private func commit(_ value: TaskTilePlacement, resizing: Bool? = nil) {
        var item = slot.item
        if resizing == true {
            guard let resize = slot.preferredResize(to: value, in: area) else { return }
            item.placement = resize.placement
            update(item, resize.priority)
            return
        }
        item.placement = value
        if resizing == false {
            item.placement.width = slot.item.placement.width
            item.placement.height = slot.item.placement.height
        }
        update(item, true)
    }
}
