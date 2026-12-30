import SwiftUI

protocol WidgetPlannable: Identifiable {
    var placement: TaskTilePlacement { get }
    var collapsed: Bool { get }
    var visible: Bool { get }
    var needsWebFrame: Bool { get }
}

extension WidgetItem: WidgetPlannable {
    var needsWebFrame: Bool { false }
}

typealias WidgetBoardPlan = BoardPlan<WidgetItem>
typealias MixedWidgetPlan = BoardPlan<WidgetBoardEntry>

/// Preferred positions never change just because another widget is visible or
/// the window got smaller. Resolve each side independently of the other.
struct BoardPlan<Item: WidgetPlannable> {
    struct Slot: Identifiable {
        let item: Item
        var placement: TaskTilePlacement
        var id: Item.ID { item.id }

        // Layout can temporarily shrink or shift a card. Only persist axes
        // that actually changed after snapping and clamping the resize.
        func preferredResize(to edited: TaskTilePlacement, in area: TaskTileArea)
            -> (placement: TaskTilePlacement, priority: Bool)? {
            let horizontal = edited.width != placement.width
            let vertical = !item.collapsed && edited.height != placement.height
            guard horizontal || vertical else { return nil }
            var result = item.placement
            if horizontal {
                result.width = edited.width
                result.inset = edited.inset
            }
            if vertical {
                result.height = edited.height
                result.bottom = edited.bottom
            }
            // A neighbor may have displaced this card from its own fitted
            // position. Promoting it would swap slots on the untouched axis.
            let fitted = area.fitted(item.placement, collapsed: item.collapsed)
            let keepOrder = (!horizontal && placement.inset != fitted.inset) ||
                (!vertical && (placement.bottom != fitted.bottom || placement.height != fitted.height))
            return (result, !keepOrder)
        }
    }

    let slots: [Slot]
    let pageCount: Int
    let page: Int
    let area: TaskTileArea

    static func enlargement(in size: CGSize) -> TaskTilePlacement {
        let inset = max(12, size.width * 0.04)
        let bottom = max(12, size.height * 0.04)
        return TaskTilePlacement(inset: inset, bottom: bottom,
                                 width: max(96, size.width - 2 * inset), height: max(72, size.height - 2 * bottom))
    }

    func including(_ expanded: Item.ID?, items: [Item]) -> [Slot] {
        guard let expanded, !slots.contains(where: { $0.id == expanded }),
              let item = items.first(where: { $0.id == expanded && $0.visible }) else { return slots }
        return slots + [Slot(item: item, placement: area.fitted(item.placement))]
    }

    private static func capacity(in area: TaskTileArea) -> Int {
        max(1, Int((area.size.height - 16) / 80))
    }

    static func requiresPaging(items: [Item], area: TaskTileArea) -> Bool {
        let capacity = capacity(in: area)
        var left = 0, right = 0, web = 0
        for item in items where item.visible {
            if item.placement.right { right += 1 } else { left += 1 }
            if item.needsWebFrame { web += 1 }
            if max(left, right) > capacity || web > WidgetExtensionSurface.maximumFrames { return true }
        }
        return false
    }

    /// Reserve a fair share on each side and lend unused frames to the other.
    /// Only live web content uses this budget. Keep native and folded cards in
    /// the available space, even when earlier web cards spill to the next page.
    private static func pages(_ lane: [Item], capacity: Int, webLimit: Int) -> [[Item]] {
        if capacity <= webLimit {
            return stride(from: 0, to: lane.count, by: capacity).map {
                Array(lane.dropFirst($0).prefix(capacity))
            }
        }
        var remaining = lane
        var pages: [[Item]] = []
        while !remaining.isEmpty {
            var page: [Item] = []
            var overflow: [Item] = []
            var web = 0
            for item in remaining {
                if page.count == capacity || (item.needsWebFrame && web == webLimit) {
                    overflow.append(item)
                } else {
                    page.append(item)
                    if item.needsWebFrame { web += 1 }
                }
            }
            pages.append(page)
            remaining = overflow
        }
        return pages
    }

    init(area: TaskTileArea, items: [Item], page requested: Int) {
        self.area = area
        let capacity = Self.capacity(in: area)
        let left = items.filter { $0.visible && !$0.placement.right }
        let right = items.filter { $0.visible && $0.placement.right }
        let limit = WidgetExtensionSurface.maximumFrames
        let leftShare = min(limit / 2, capacity, left.filter(\.needsWebFrame).count)
        let rightShare = min(limit - limit / 2, capacity, right.filter(\.needsWebFrame).count)
        let lanes = [
            Self.pages(left, capacity: capacity, webLimit: limit - rightShare),
            Self.pages(right, capacity: capacity, webLimit: limit - leftShare)
        ]
        let count = max(1, lanes[0].count, lanes[1].count)
        let current = min(count - 1, max(0, requested))
        pageCount = count
        page = current
        slots = lanes.flatMap { lane -> [Slot] in
            guard !lane.isEmpty else { return [] }
            let group = lane[current < lane.count ? current : 0]
            let proposed = group.map { item in
                Slot(item: item, placement: area.fitted(item.placement, collapsed: item.collapsed))
            }
            return Self.closest(proposed, in: area) ?? Self.stack(proposed, in: area)
        }
    }

    /// Try the preferred location first, then the closest free edge on the
    /// same side. The first slot (last manually placed) remains anchored.
    private static func closest(_ proposed: [Slot], in area: TaskTileArea) -> [Slot]? {
        var result: [Slot] = []
        for slot in proposed {
            let origin = slot.placement
            let others = result.map(\.placement)
            let x: [CGFloat] = [origin.inset, 12] + others.flatMap { [$0.inset + $0.width + 8, $0.inset - origin.width - 8] }
            let y: [CGFloat] = [origin.bottom, 12] + others.flatMap { [$0.bottom + $0.height + 8, $0.bottom - origin.height - 8] }
            var best: TaskTilePlacement?
            var distance = CGFloat.infinity
            for inset in x where inset >= 12 && inset + origin.width <= area.width + 12 {
                for bottom in y where bottom >= 12 && bottom + origin.height <= area.size.height - 12 {
                    let d = abs(inset - origin.inset) + abs(bottom - origin.bottom)
                    guard d < distance else { continue }
                    var value = origin
                    value.inset = inset
                    value.bottom = bottom
                    guard others.allSatisfy({ other in
                        other.inset + other.width + 8 <= inset || other.inset >= inset + value.width + 8
                            || other.bottom + other.height + 8 <= bottom || other.bottom >= bottom + value.height + 8
                    }) else { continue }
                    best = value
                    distance = d
                }
            }
            guard let best else { return nil }
            result.append(Slot(item: slot.item, placement: best))
        }
        return result
    }

    /// When full-size frames cannot coexist, keep their relative vertical
    /// order and share the remaining height. No card covers another one.
    private static func stack(_ slots: [Slot], in area: TaskTileArea) -> [Slot] {
        let ordered = slots.sorted { $0.placement.bottom < $1.placement.bottom }
        let room = area.size.height - 24 - 8 * CGFloat(ordered.count - 1)
        let folded = ordered.filter { $0.item.collapsed }.count
        var flexible = CGFloat(ordered.count - folded)
        var budget = room - 36 * CGFloat(folded)
        var heights: [Item.ID: CGFloat] = [:]
        for slot in ordered.sorted(by: { $0.placement.height < $1.placement.height }) where !slot.item.collapsed {
            let h = min(slot.placement.height, floor(budget / flexible / 4) * 4)
            heights[slot.id] = h
            flexible -= 1
            budget -= h
        }
        var bottom: CGFloat = 12
        let occupied = heights.values.reduce(0, +) + 36 * CGFloat(folded)
        var slack = max(0, room - occupied)
        return ordered.map { slot in
            var result = slot
            let extra = min(slack, max(0, slot.placement.bottom - bottom))
            result.placement.bottom = bottom + extra
            result.placement.height = heights[slot.id] ?? 36
            bottom = result.placement.bottom + result.placement.height + 8
            slack -= extra
            return result
        }
    }
}
