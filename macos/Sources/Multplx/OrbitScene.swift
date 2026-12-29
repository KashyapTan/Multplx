import CoreGraphics
import simd

/// Logical positions are in an inclined 3D reference plane. Screen coordinates use
/// a flipped AppKit view, including for picking, anchored zoom and annotations.
struct OrbitCamera {
    typealias Point = SIMD2<Double>
    typealias Vector = SIMD3<Double>
    var pan = Point.zero
    var zoom = 1.0
    var yaw = 0.0, pitch = 0.0, roll = 0.0

    var orientation: simd_quatd {
        simd_quatd(angle: roll - 0.18, axis: Vector(0, 0, 1))
            * simd_quatd(angle: 0.594 - pitch, axis: Vector(1, 0, 0))
            * simd_quatd(angle: yaw, axis: Vector(0, 0, 1))
    }

    var angle: Int { Int((3 * sin(yaw)).rounded()) }

    mutating func magnify(_ factor: Double, around offset: Point = .zero) {
        guard factor.isFinite, factor > 0 else { return }
        let next = max(0.5, min(4, zoom * factor))
        pan = offset + (pan - offset) * (next / zoom)
        zoom = next
    }

    mutating func turn(_ delta: Point) {
        yaw += delta.x * 0.006
        pitch += delta.y * 0.005
    }
}

struct OrbitScene {
    typealias Point = OrbitCamera.Point
    typealias Vector = OrbitCamera.Vector

    struct Body {
        let id: String
        let parent: Int?
        let depth: Int
        let distance, phase, radius: Double

        var speed: Double {
            guard depth > 0 else { return 0 }
            // Match the first three levels, then approach a slow ceiling.
            let extra = Double(max(0, depth - 3))
            return 0.014 + 0.009 * (min(2, Double(depth - 1)) + 3 * extra / (extra + 3))
        }

        func offset(at time: Double) -> Vector {
            let a = phase + time * speed
            return Vector(cos(a), sin(a), 0) * distance
        }
    }

    struct Projection {
        let center: Point
        let z, radius: Double

        var badge: Point { center + Point(1.06, -0.9) * radius }
        var badgeDiameter: Double { min(12, max(7, radius * 1.3)) }
    }

    let bodies: [Body]
    let indices: [String: Int]
    let children: [[Int]]
    private let wide: Bool

    /// GraphLayout already resolves history, collapse and reachability. Only a
    /// matching recorded parent grants an edge. Orphans can still be inspected.
    init(layout: GraphLayout, branches: [GraphLayout.Branch], scope: String? = nil) {
        let declared = Dictionary(branches.map { ($0.id, $0.parentID) }, uniquingKeysWith: { first, _ in first })
        let root = scope.flatMap { layout[$0]?.id } ?? layout.placements.first?.id
        var indices: [String: Int] = [:], children: [[Int]] = []
        var parents: [Int?] = [], ids: [String] = []
        for entry in layout.placements {
            let parent = entry.parentID.flatMap { declared[entry.id] == $0 ? indices[$0] : nil }
            if root != layout.placements.first?.id && parent == nil && entry.id != root { continue }
            if let parent { children[parent].append(ids.count) }
            indices[entry.id] = ids.count
            ids.append(entry.id)
            parents.append(parent)
            children.append([])
        }

        // Spread many direct reports over additional distances without inventing
        // intermediate agents. A deep hierarchy uses the true parent at every step.
        let count = ids.count - 1
        let dimensions: (Double, Double, Double, Double, Double, Double)
        switch count {
        case ...12: dimensions = (142, 67, 31, 15.4, 11.6, 8.8)
        case ...20: dimensions = (147, 59, 28, 13, 10, 8)
        case ...30: dimensions = (172, 55, 26, 11, 8.5, 7)
        case ...50: dimensions = (172, 46, 21, 10, 7.55, 6)
        default: dimensions = (172, 43, 20, 8.6, 6.3, 5.1)
        }
        let (outer, secondary, inner, large, medium, small) = dimensions
        var bodies: [Body] = [], slots = [Int](repeating: 0, count: ids.count)
        var descendants = [Int](repeating: 0, count: ids.count)
        for i in ids.indices.reversed() {
            if let parent = parents[i] { descendants[parent] += descendants[i] + 1 }
        }
        let heads = ids.indices.dropFirst().filter { (parents[$0] ?? 0) == 0 }
        // Independent workers share the outer ring with direct reports.
        // Reserve room for their own children without drawing a parent edge.
        let nested = heads.contains { !children[$0].isEmpty }
        let wide = count > 20 && nested && heads.count >= 7
        self.wide = wide
        // A mix of individual reports and short branches can still fit
        // one compact ring. Reserve the sweep of each subtree rather
        // than shortening its orbit until it crosses its own parent.
        // 1.6 radii covers the 1.26-radius artwork at the default tilt.
        let mixed = nested && heads.contains { children[$0].isEmpty }
        let compact = mixed ? Self.compactOrbits(radius: outer, limit: outer + secondary, reach: heads.map { i in
            if children[i].isEmpty { return 1.6 * large }
            let extra = descendants[i] - children[i].count
            let sweep = max(secondary, 13 * sqrt(Double(descendants[i])))
            return sweep + (extra == 0 ? 1.6 * medium : Double(extra) * inner + 1.6 * small)
        }) : nil
        // Beyond a full ring, sharing the flat layout crowded a moving
        // branch into its neighbors. Allow up to one extra seat on each
        // side without letting a deep subtree monopolize an entire band.
        var orbits = compact ?? []
        if wide && orbits.isEmpty {
            let weights = heads.map { heads.count > 36 ? 1 + min(2, descendants[$0]) : 1 }
            orbits = Self.branchOrbits(weights: weights, count: count)
        }
        for index in ids.indices {
            let id = ids[index]
            guard index != 0 else {
                bodies.append(Body(id: id, parent: nil, depth: 0, distance: 0, phase: 0, radius: 21.5))
                continue
            }
            let anchor = parents[index] ?? 0
            let depth = bodies[anchor].depth + 1
            let siblings = anchor == 0 ? heads.count : children[anchor].count
            let slot = slots[anchor]
            slots[anchor] += 1
            let first = depth == 1
            var radius = first ? large : depth == 2 ? medium : small
            let distance, angle: Double
            if first && !orbits.isEmpty {
                (distance, angle) = orbits[slot]
            } else if first {
                let capacity = siblings <= 16 && nested ? 9 : 36
                let band = slot / capacity
                let size = min(capacity, siblings - band * capacity)
                let step = capacity == 9 ? 0.56 : 0.19
                distance = outer * max(0.34, 1 - step * Double(band))
                angle = Double.pi + 0.23 + Double(band) * 0.31 + Double(slot % capacity) * 2 * Double.pi / Double(size)
                if band > 0 { radius *= capacity == 9 ? 0.90 : 0.82 }
            } else if siblings > (depth == 2 ? 14 : 8) {
                // Six places on the innermost ring, twelve on the next and
                // so on. Keep a large fan-out around its own parent.
                let band = Int((sqrt(1 + Double(slot) * 4 / 3) + 1) / 2)
                let start = 3 * band * (band - 1)
                let size = min(band * 6, siblings - start)
                distance = Double(band) * radius * 3.1
                angle = Double(anchor) * 2.371 + Double(band) * 0.31 + Double(slot - start) * 2 * Double.pi / Double(size)
            } else {
                let inCenter = depth == 2 && bodies[anchor].distance < outer * 0.6
                let spacing = outer * Double.pi / Double(max(1, heads.count)) * 0.9
                let childRadius = inCenter ? min(secondary, 32) : min(secondary, spacing)
                let base = depth == 2 ? (orbits.isEmpty ? childRadius : secondary) : depth == 3 ? inner : 17
                let spread = siblings > 1 ? 13 * sqrt(Double(descendants[anchor])) : 0
                distance = max(base, spread, 1.3 * (radius + bodies[anchor].radius))
                // Align siblings across nearby branches so corresponding
                // offsets sweep together. Start single grandchildren at
                // right angles to pairs, retaining the faster inner orbit.
                let phase: Double
                if wide && depth == 2 {
                    phase = 2.371
                } else if wide && depth == 3 {
                    phase = siblings == 1 ? 0 : .pi / 2
                } else if depth >= 3 && siblings == 1 {
                    // Gradually unwind extended single-child chains.
                    phase = bodies[anchor].phase + 1.75 / sqrt(Double(depth - 2))
                } else {
                    phase = Double(anchor) * 2.371
                }
                angle = phase + Double(slot) * 2 * Double.pi / Double(siblings)
            }
            bodies.append(Body(id: id, parent: parents[index], depth: depth, distance: distance,
                               phase: angle, radius: radius))
        }
        self.bodies = bodies
        self.indices = indices
        self.children = children
    }

    // A tangent to each subtree's bounding circle gives its half-angle.
    // Keep existing equal spacing when it already accommodates every branch.
    private static func compactOrbits(radius: Double, limit: Double, reach: [Double]) -> [(Double, Double)]? {
        guard let longest = reach.max(), longest < radius,
              longest > radius * sin(Double.pi / Double(reach.count)) else { return nil }
        let half = reach.map { asin($0 / radius) }
        let total = half.reduce(0, +)
        let distance = radius * max(1, total / Double.pi)
        guard distance <= limit else { return nil }
        var offset = -half[0]
        return half.map { angle in
            defer { offset += 2 * angle }
            return (distance, Double.pi + 0.23 + (offset + angle) * Double.pi / total)
        }
    }

    // Leave room for each moving subtree. Adjacent bands are an entire
    // branch apart, with more seats on longer circumferences.
    private static func branchOrbits(weights: [Int], count: Int) -> [(Double, Double)] {
        let three = weights.count > 17
        let total = weights.reduce(0, +)
        let inside = three ? total / 2 : (weights.count > 10 ? total / 3 : 0)
        let core = three ? inside / 3 : 0
        let outer = count <= 50 ? 202.0 : 233.0
        var result: [(Double, Double)] = []
        var used = 0
        for (limit, radius) in [(core, 101.0), (inside, three ? 181.0 : 108.0), (total, three ? 261.0 : outer)] {
            // Keep a multi-seat branch together at a band boundary.
            let start = result.count
            var end = start, seats = 0
            while end < weights.count && used < limit {
                seats += weights[end]
                used += weights[end]
                end += 1
            }
            var offset = 0.0
            for weight in weights[start..<end] {
                let position = offset + Double(weight - 1) * 0.5
                result.append((radius, Double.pi + 0.23 + position * 2 * Double.pi / Double(seats)))
                offset += Double(weight)
            }
        }
        return result
    }

    func path(to index: Int) -> Set<Int> {
        var path = Set<Int>(), cursor: Int? = index
        while let i = cursor {
            path.insert(i)
            cursor = bodies[i].parent
        }
        return path
    }

    func project(at time: Double, camera: OrbitCamera, size: CGSize) -> [Projection] {
        let half = Point(size.width, size.height) * 0.5
        let orientation = camera.orientation
        var points: [Vector] = []
        points.reserveCapacity(bodies.count)
        var extent = 255.0
        for body in bodies {
            let origin = body.parent.map { points[$0] } ?? .zero
            let position = origin + orientation.act(body.offset(at: time))
            extent = max(extent, length(position) + body.radius * 1.3)
            points.append(position)
        }
        var available = half.min() - 16
        if wide {
            // Project the circular orbital plane onto each screen axis.
            // The default tilt leaves more vertical room than a face-on view.
            let normal = orientation.act(Vector(0, 0, 1))
            let width = (half.x - 16) / sqrt(max(0.01, 1 - normal.x * normal.x))
            let height = (half.y - 16) / sqrt(max(0.01, 1 - normal.y * normal.y))
            available = min(width, height)
        }
        let scale = max(0.01, min(0.91, available / (extent * 1.06))) * camera.zoom
        let center = half + camera.pan
        let lens = 10.6 * extent
        return points.enumerated().map { i, p in
            let factor = scale / (1 - p.z / lens)
            let radius = max(3.5, bodies[i].radius * factor)
            return Projection(center: center + Point(p.x, p.y) * factor, z: p.z, radius: radius)
        }
    }

    /// Centers beat neighboring padded hit regions. Ties match the frontmost sprite.
    static func hit(_ point: Point, in projections: [Projection], badges: Set<Int> = []) -> Int? {
        var best: Int?, distance = Double.infinity
        for (i, p) in projections.enumerated() {
            var d = length(point - p.center)
            if badges.contains(i), length(point - p.badge) <= p.badgeDiameter / 2 {
                d = min(d, length(point - p.badge))
            }
            if d < max(10, p.radius * 1.18) && (d < distance || (d == distance && p.z > projections[best ?? i].z)) {
                distance = d
                best = i
            }
        }
        return best
    }
}

struct OrbitClock {
    private(set) var time = 0.0
    private var previous: Double?

    mutating func pause() { previous = nil }

    mutating func tick(_ timestamp: Double) {
        time += min(0.1, max(0, timestamp - (previous ?? timestamp)))
        previous = timestamp
    }
}
