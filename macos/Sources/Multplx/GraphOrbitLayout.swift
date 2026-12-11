import simd

struct GraphOrbitLayout {
    let parents: [Int]
    let positions: [SIMD3<Float>]
    let families: [Int]
    let radius: Float
    let ids: [String]
    let initialPitch: Float

    init(_ layout: GraphLayout) {
        let ids = layout.placements.map(\.id)
        self.ids = ids
        let indices = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        // Use GraphLayout's repaired and filtered tree, including recovered orphans.
        let parents = layout.placements.map { $0.parentID.flatMap { indices[$0] } ?? -1 }
        self.parents = parents
        var families = [Int](repeating: 0, count: parents.count)
        for i in parents.indices.dropFirst() {
            families[i] = parents[i] == 0 ? i : families[parents[i]]
        }
        self.families = families
        let (points, pitch) = GraphPacking.place(parents)
        self.initialPitch = pitch
        let center = (points.reduce(points[0], simd_min) + points.reduce(points[0], simd_max)) / 2
        self.positions = points.map { $0 - center }
        self.radius = positions.map { length($0) }.max()! + 140
    }

    static func halfSize(_ index: Int) -> SIMD3<Float> {
        index == 0 ? .init(121, 52, 22) : .init(111, 52, 17)
    }
}

/// Level order is a stable parent-before-child array. Geometry lives in card points.
/// Each next level occupies an XZ plane below its parent plane. A projected
/// clearance constraint leaves a free sight line to cards on earlier planes.
private enum GraphPacking {
    typealias V = SIMD3<Float>
    static let dx: Float = 323, dy: Float = 205, dz: Float = 148
    static let slope: Float = 0.255
    static let angle = atan2(dy, dz) - slope
    private struct Site {
        let col: Int, row: Int, pos: V, weight: Float
    }
    static func place(_ parent: [Int]) -> ([V], Float) {
        var pos = [V](repeating: .zero, count: parent.count)
        var kids = [[Int]](repeating: [], count: parent.count)
        for i in parent.indices.dropFirst() { kids[parent[i]].append(i) }
        // Small teams can spread horizontally without hiding an entire tier
        // under the root. Recess the middle sibling to show the depth cue.
        if parent.count <= 8 && kids.allSatisfy({ $0.count <= 3 }) {
            var nextLeaf: Float = 0
            for i in parent.indices.reversed() {
                if let first = kids[i].first, let last = kids[i].last {
                    pos[i].x = (pos[first].x + pos[last].x) / 2
                } else {
                    pos[i].x = nextLeaf
                    nextLeaf -= dx
                }
            }
            for i in parent.indices.dropFirst() {
                let p = parent[i]
                pos[i].y = pos[p].y - dy
                let recessed = kids[p].count == 3 && kids[p][1] == i
                pos[i].z = pos[p].z + (recessed ? -84 : kids[p].count > 1 ? 60 : 25)
            }
            return (pos, -0.24)
        }
        var level = kids[0]
        var depth = 1
        var occupied = Set<SIMD2<Int>>([.zero])
        while !level.isEmpty {
            if level.count == 1, let id = level.first {
                let point = pos[parent[id]]
                let col = Int((point.x / dx).rounded())
                var row = max(1, depth + Int((point.z / dz).rounded()))
                while occupied.contains(SIMD2(col, row)) { row += 1 }
                occupied.insert(SIMD2(col, row))
                pos[id] = V(point.x, -Float(depth) * dy, Float(row - depth) * dz)
                level = kids[id]
                depth += 1
                continue
            }
            // A short depth buffer protects each projected row, including the root.
            let n = level.count
            let width = max(1, Int(ceil(sqrt(Double(occupied.count + n) * 0.89))))
            let rows = max(3, 2 * width + 3)
            var sites = [Site]()
            let step = Float(depth)
            for col in -width...width {
                for row in max(1, depth - rows)...(depth + rows) {
                    if occupied.contains(SIMD2(col, row)) { continue }
                    let x = Float(col) * dx
                    let z = Float(row - depth) * dz
                    let p = V(x, -step * dy, z)
                    let score = x * x * 0.62 + z * z
                    sites.append(Site(col: col, row: row, pos: p, weight: score))
                }
            }
            sites.sort { ($0.weight, $0.row, $0.col) < ($1.weight, $1.row, $1.col) }
            let first = depth == 1
            let candidateCount = min(sites.count, first ? n : n + max(6, n / 4))
            let choices = sites.prefix(candidateCount)
            let order: [Int]
            if first {
                order = Array(0..<n)
            } else if n > 192 {
                // Avoid cubic assignment work for exceptionally broad levels.
                // Match in spatial order so nearby parents keep adjacent branches.
                let siblings = level.indices.sorted {
                    let p = pos[parent[level[$0]]]
                    let q = pos[parent[level[$1]]]
                    return (p.x, p.z, $0) < (q.x, q.z, $1)
                }
                let slots = sites.prefix(n).indices.sorted {
                    (sites[$0].col, sites[$0].row) < (sites[$1].col, sites[$1].row)
                }
                var result = [Int](repeating: 0, count: n)
                for (child, slot) in zip(siblings, slots) { result[child] = slot }
                order = result
            } else {
                let costs: [[Float]] = level.map { i in
                    let p = pos[parent[i]]
                    return choices.map { s in
                        let d = s.pos - p
                        return length_squared(d) + 0.14 * s.weight
                    }
                }
                order = assign(costs)
            }
            for (i, id) in level.enumerated() {
                let slot = sites[order[i]]
                pos[id] = slot.pos
                occupied.insert(SIMD2(slot.col, slot.row))
            }
            level = level.flatMap { kids[$0] }
            depth += 1
        }
        // Slant the support planes to open a view onto the faces. Very broad,
        // shallow fans need a flatter support plane to protect port clearance.
        if kids.contains(where: { $0.count > 40 }) { return (pos, atan2(dy, dz)) }
        let c = cos(slope)
        let s = sin(slope)
        return (pos.map { V($0.x, c * $0.y - s * $0.z, s * $0.y + c * $0.z) }, angle)
    }
    // Shortest augmenting paths for rectangular minimum-cost assignment.
    // Squared-distance matching discourages crossing diagonals in each slab.
    private static func assign(_ costs: [[Float]]) -> [Int] {
        let n = costs.count
        let m = costs[0].count
        var u = [Float](repeating: 0, count: n + 1)
        var v = [Float](repeating: 0, count: m + 1)
        var owner = [Int](repeating: 0, count: m + 1)
        var previous = owner
        for i in 1...n {
            owner[0] = i
            var col = 0
            var minCost = [Float](repeating: .infinity, count: m + 1)
            var visited = [Bool](repeating: false, count: m + 1)
            repeat {
                visited[col] = true
                let row = owner[col]
                var delta = Float.infinity
                var best = 0
                for j in 1...m where !visited[j] {
                    let c = costs[row - 1][j - 1] - u[row] - v[j]
                    if c < minCost[j] {
                        minCost[j] = c
                        previous[j] = col
                    }
                    if minCost[j] < delta {
                        delta = minCost[j]
                        best = j
                    }
                }
                for j in 0...m {
                    if visited[j] {
                        u[owner[j]] += delta
                        v[j] -= delta
                    } else {
                        minCost[j] -= delta
                    }
                }
                col = best
            } while owner[col] != 0
            repeat {
                owner[col] = owner[previous[col]]
                col = previous[col]
            } while col != 0
        }
        var answer = [Int](repeating: 0, count: n)
        for j in 1...m where owner[j] != 0 { answer[owner[j] - 1] = j - 1 }
        return answer
    }
}
