import SwiftUI

/// Display names and release versions never participate in board identity.
enum WidgetBoardID: Hashable, Codable {
    case native(WidgetKind)
    case custom(String)

    var rawValue: String {
        switch self {
        case .native(let kind): kind.rawValue
        case .custom(let id): "extension." + id
        }
    }
}

/// The host owns activation, visibility and permissions. Persist only geometry,
/// folding and manual placement priority beside the original native records.
struct WidgetExtensionLayout: Codable, Equatable {
    struct Position: Codable, Equatable {
        var placement: TaskTilePlacement
        var collapsed = false
    }

    private(set) var positions: [String: Position] = [:]
    private(set) var priority: [WidgetBoardID] = []

    mutating func prioritize(_ id: WidgetBoardID) {
        priority.removeAll { $0 == id }
        priority.insert(id, at: 0)
    }

    mutating func save(_ item: WidgetBoardEntry, priority: Bool) {
        guard case let .custom(id) = item.id else { return }
        positions[id] = Position(placement: item.placement, collapsed: item.collapsed)
        if priority { prioritize(item.id) }
    }

    mutating func remove(_ id: String) {
        positions[id] = nil
        priority.removeAll { $0 == .custom(id) }
        if positions.isEmpty { priority.removeAll() }
    }
}

struct WidgetBoardEntry: WidgetPlannable {
    let id: WidgetBoardID
    let registration: WidgetExtensionItem?
    let initial: TaskTilePlacement
    var placement: TaskTilePlacement
    var collapsed: Bool
    var hidden = false
    var visible: Bool { !hidden }
    var needsWebFrame: Bool { registration != nil && !collapsed }
    var native: WidgetKind? {
        if case let .native(kind) = id { return kind }
        return nil
    }

    var title: String { native?.title ?? registration?.name ?? id.rawValue }
    var briefTitle: String { native?.briefTitle ?? title }
    var detail: String { native?.detail ?? "Custom widget · " + (registration?.id ?? id.rawValue) }
    var rawValue: String { id.rawValue }

    @MainActor @ViewBuilder var icon: some View {
        if let native { native.icon } else { AstraIcon("layout-grid", size: 16) }
    }

    init(_ item: WidgetItem) {
        id = .native(item.id)
        registration = nil
        initial = item.id.initial
        placement = item.placement
        collapsed = item.collapsed
        hidden = !item.visible
    }

    init(_ item: WidgetExtensionItem, position: WidgetExtensionLayout.Position?, right: Bool) {
        id = .custom(item.id)
        registration = item
        initial = TaskTilePlacement(right: right, width: 312, height: 244)
        placement = position?.placement ?? initial
        collapsed = position?.collapsed ?? false
        hidden = !item.mounted(on: "widget")
    }

    func placementName(expanded: Bool) -> String? {
        guard let registration, visible, expanded || !collapsed else { return nil }
        return expanded && registration.mounted(on: "expanded") ? "expanded" : "widget"
    }
}

extension WidgetLayout {
    func board(_ registrations: [WidgetExtensionItem]) -> [WidgetBoardEntry] {
        var result = visible.map(WidgetBoardEntry.init)
        for (index, item) in registrations.enumerated() where item.mounted(on: "widget") {
            result.append(WidgetBoardEntry(item, position: custom.positions[item.id], right: index.isMultiple(of: 2)))
        }
        guard !custom.priority.isEmpty else { return result }
        let ranks = Dictionary(custom.priority.enumerated().map { ($0.element, $0.offset) },
                               uniquingKeysWith: min)
        return result.sorted { ranks[$0.id, default: .max] < ranks[$1.id, default: .max] }
    }

    mutating func update(_ item: WidgetBoardEntry, priority: Bool) {
        switch item.id {
        case .native(let kind):
            self[kind].hidden = item.hidden
            self[kind].collapsed = item.collapsed
            if priority { place(kind, at: item.placement) }
            else { self[kind].placement = item.placement }
        case .custom:
            custom.save(item, priority: priority)
        }
    }
}

extension WidgetExtensionItem {
    func onBoard(_ shown: Bool) -> WidgetExtensionAction {
        var next = placements.filter { $0 != "widget" }
        if shown { next.append("widget") }
        return .place(next)
    }
}

/// Resolve anchors inside the board, after paging and local gesture previews.
/// Keep the moving frame above the other slots, including their web content.
enum WidgetBoardAnchor {
    case content(WidgetBoardID, String, Anchor<CGRect>)
    case preview(WidgetBoardID, Anchor<CGRect>)
}

struct WidgetBoardAnchors: PreferenceKey {
    static var defaultValue: [WidgetBoardAnchor] { [] }

    static func reduce(value: inout [WidgetBoardAnchor], nextValue: () -> [WidgetBoardAnchor]) {
        value.append(contentsOf: nextValue())
    }

    static func resolve(_ anchors: [WidgetBoardAnchor], size: CGSize,
                        frame: (Anchor<CGRect>) -> CGRect) -> [WidgetExtensionSlot] {
        var preview: (WidgetBoardID, CGRect)?
        for case let .preview(id, bounds) in anchors { preview = (id, frame(bounds)) }
        return anchors.compactMap { anchor in
            guard case let .content(.custom(id), placement, bounds) = anchor else { return nil }
            return slot(id: id, placement: placement, frame: frame(bounds), size: size, preview: preview)
        }
    }

    static func slot(id: String, placement: String, frame: CGRect, size: CGSize,
                     preview: (WidgetBoardID, CGRect)?) -> WidgetExtensionSlot? {
        let rect = frame.intersection(CGRect(origin: .zero, size: size))
        guard !rect.isEmpty else { return nil }
        if let (moving, region) = preview, moving != .custom(id), rect.intersects(region) { return nil }
        return WidgetExtensionSlot(id: id, frame: rect, placement: placement)
    }
}
