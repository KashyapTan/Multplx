import simd

struct GraphOrbitLayout {
    let parents: [Int]
    let positions: [SIMD3<Float>]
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
        // Share the first tier's available space without creating an edge
        // or using a negative parent index in the packing algorithm.
        let (packed, pitch) = GraphPacking.place(parents.map { max(0, $0) })
        var points = packed
        if parents.count > 8 {
            // Leave room for the root title above the first dense tier.
            points[0].y += min(265, Float(parents.count) * 2)
            for i in points.indices.dropFirst() {
                let n = Float(i)
                points[i] += SIMD3(20 * sin(n * 2.31), 10 * cos(n * 1.57), 12 * sin(n * 0.93))
            }
        }
        self.initialPitch = pitch
        let center = (points.reduce(points[0], simd_min) + points.reduce(points[0], simd_max)) / 2
        self.positions = points.map { $0 - center }
        self.radius = positions.reduce(Float.zero) { max($0, length($1)) } + 140
    }
}

/// Level order is a stable parent-before-child array. The sky is measured in world points.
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
        // Spread smaller forks in an arc. Wider subtrees take the outside
        // slots. A single child leans away from the center of the fork.
        if parent.count <= 8 && kids.allSatisfy({ $0.count <= 3 }) {
            let top = kids[0].sorted { (kids[$0].count, $0) < (kids[$1].count, $1) }
            func placeBranch(_ p: Int) {
                let children = p == 0 ? top : kids[p]
                for (index, i) in children.enumerated() {
                    let slot = Float(index) - Float(children.count - 1) * 0.5
                    let outer = abs(slot)
                    if p == 0 {
                        pos[i] = V(slot * 350 - 30 * outer, -216 + 72 * outer, 108 - 199 * outer + 90 * slot)
                    } else {
                        let side: Float = pos[p].x > 0 ? 1 : -1
                        let x = children.count == 1 ? side * 158 : slot * 244 + side * 56
                        pos[i] = pos[p] + V(x, -223 + slot * 85, -x * 0.65 - (children.count == 1 ? 180 : 0))
                    }
                    placeBranch(i)
                }
            }
            placeBranch(0)
            return (pos, 0)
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
