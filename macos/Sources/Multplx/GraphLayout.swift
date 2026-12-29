import CoreGraphics

struct GraphLayout: Equatable {
    struct Branch: Equatable {
        let id: String
        let parentID: String?
        var isHistorical: Bool
        var usesHostParent = false
    }

    struct Placement: Equatable, Identifiable {
        let id: String
        let parentID: String?
        let frame: CGRect
        let visibleChildren: Int
        let hiddenHistory: Int
        let collapsedDescendants: Int
    }

    static let cardSize = CGSize(width: 222, height: 104)
    private static let columnSpacing: CGFloat = cardSize.width + 56
    private static let rowSpacing: CGFloat = cardSize.height + 86

    let placements: [Placement]
    let bounds: CGRect
    private let positions: [String: Int]

    subscript(id: String) -> Placement? {
        positions[id].map { placements[$0] }
    }

    static func setCollapsed(_ collapsed: Bool, branch id: String, in branches: inout Set<String>) -> Bool {
        if collapsed { return branches.insert(id).inserted }
        return branches.remove(id) != nil
    }

    init(
        rootID: String,
        branches: [Branch],
        showHistory: Bool = false,
        revealedHistory: Set<String> = [],
        collapsed: Set<String> = []
    ) {
        var records: [String: Branch] = [:]
        for branch in branches where records[branch.id] == nil {
            records[branch.id] = branch
        }

        var roots = [rootID]
        var children: [String: [String]] = [:]
        var assigned: Set<String> = []
        for branch in branches where branch.id != rootID && assigned.insert(branch.id).inserted {
            // A host branch is independent if its parent is absent or hidden.
            // Keep its subtree outside the orchestrator's collapse and history.
            let declared = branch.parentID.flatMap { records[$0] }?.id
            if branch.usesHostParent && declared == nil && branch.parentID != rootID {
                roots.append(branch.id)
                continue
            }
            children[declared ?? rootID, default: []].append(branch.id)
        }

        // A disconnected or circular branch remains reachable with a single edge back to the root.
        var order: [String] = []
        var parents: [String: String] = [:]
        var connected: Set<String> = []
        var stack = Array(roots.reversed())
        func visitPending() {
            while let id = stack.popLast() {
                guard connected.insert(id).inserted else { continue }
                order.append(id)
                for child in children[id, default: []].reversed() where !connected.contains(child) {
                    parents[child] = id
                    stack.append(child)
                }
            }
        }
        visitPending()
        for branch in branches where !connected.contains(branch.id) {
            parents[branch.id] = rootID
            stack.append(branch.id)
            visitPending()
        }

        var connectedChildren: [String: [String]] = [:]
        for id in order {
            if let parent = parents[id] {
                connectedChildren[parent, default: []].append(id)
            }
        }

        var liveSubtree: Set<String> = []
        var subtreeSize: [String: Int] = [:]
        for id in order.reversed() {
            let children = connectedChildren[id, default: []]
            subtreeSize[id] = 1 + children.reduce(0) { $0 + subtreeSize[$1, default: 0] }
            if records[id]?.isHistorical != true || children.contains(where: liveSubtree.contains) {
                liveSubtree.insert(id)
            }
        }

        var visibleOrder: [String] = []
        var visibleChildren: [String: [String]] = [:]
        var hiddenHistory: [String: Int] = [:]
        var depths: [String: Int] = [:]
        var visibleStack: [(id: String, depth: Int, includeHistory: Bool)] = []
        for id in roots.reversed() {
            guard id == rootID || showHistory || liveSubtree.contains(id) || revealedHistory.contains(id) else { continue }
            visibleStack.append((id, 0, showHistory))
        }
        while let entry = visibleStack.popLast() {
            visibleOrder.append(entry.id)
            depths[entry.id] = entry.depth
            guard !collapsed.contains(entry.id) else { continue }
            let includeHistory = entry.includeHistory || revealedHistory.contains(entry.id)
            for child in connectedChildren[entry.id, default: []].reversed() {
                if includeHistory || liveSubtree.contains(child) {
                    visibleChildren[entry.id, default: []].append(child)
                    visibleStack.append((child, entry.depth + 1, includeHistory))
                } else {
                    hiddenHistory[entry.id, default: 0] += subtreeSize[child, default: 0]
                }
            }
        }

        var columns: [String: CGFloat] = [:]
        var nextColumn: CGFloat = 0
        for id in visibleOrder.reversed() {
            let children = visibleChildren[id, default: []]
            if let first = children.first, let last = children.last {
                columns[id] = (columns[first, default: 0] + columns[last, default: 0]) / 2
            } else {
                columns[id] = nextColumn
                nextColumn += 1
            }
        }

        // The reverse traversal assigns leaf columns right to left, keeping projected sibling order.
        let placements = visibleOrder.map { id in
            let x = (nextColumn - 1 - columns[id, default: 0]) * Self.columnSpacing
            let y = CGFloat(depths[id, default: 0]) * Self.rowSpacing
            return Placement(
                id: id,
                parentID: parents[id],
                frame: CGRect(origin: CGPoint(x: x, y: y), size: Self.cardSize).insetBy(dx: id == rootID ? -10 : 0, dy: 0),
                visibleChildren: visibleChildren[id, default: []].count,
                hiddenHistory: hiddenHistory[id, default: 0],
                collapsedDescendants: collapsed.contains(id) ? subtreeSize[id, default: 1] - 1 : 0
            )
        }
        self.placements = placements
        self.positions = Dictionary(uniqueKeysWithValues: placements.enumerated().map { ($0.element.id, $0.offset) })
        self.bounds = placements.reduce(CGRect.null) { $0.union($1.frame) }
    }
}
