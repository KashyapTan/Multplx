import SwiftUI

/// Preferred positions never change just because another widget is visible or
/// the window got smaller. Resolve each side independently of the other.
struct WidgetBoardPlan {
    struct Slot: Identifiable {
        let item: WidgetItem
        var placement: TaskTilePlacement
        var id: WidgetKind { item.id }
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

    func including(_ expanded: WidgetKind?, items: [WidgetItem]) -> [Slot] {
        guard let expanded, !slots.contains(where: { $0.id == expanded }),
              let item = items.first(where: { $0.id == expanded && $0.visible }) else { return slots }
        return slots + [Slot(item: item, placement: area.fitted(item.placement))]
    }

    static func requiresPaging(items: [WidgetItem], area: TaskTileArea) -> Bool {
        let capacity = max(1, Int((area.size.height - 16) / 80))
        return [false, true].contains { right in
            items.filter { $0.visible && $0.placement.right == right }.count > capacity
        }
    }

    init(area: TaskTileArea, items: [WidgetItem], page requested: Int) {
        self.area = area
        let lanes = [false, true].map { right in items.filter { $0.visible && $0.placement.right == right } }
        let room = area.size.height - 24
        let capacity = max(1, Int((room + 8) / 80))
        let pages = lanes.map { ($0.count + capacity - 1) / capacity }
        let count = max(1, pages.max() ?? 1)
        let current = min(count - 1, max(0, requested))
        pageCount = count
        page = current
        slots = lanes.flatMap { lane -> [Slot] in
            let start = (current * capacity < lane.count ? current : 0) * capacity
            let group = lane.dropFirst(start).prefix(capacity)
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
        var heights: [WidgetKind: CGFloat] = [:]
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
