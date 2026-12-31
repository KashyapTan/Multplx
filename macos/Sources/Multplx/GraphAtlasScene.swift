import Foundation
import simd

/// Project fixed 3D points, trace branches and place readable labels in screen coordinates.
/// The same placements serve pointer hit tests and the Metal batch.
final class GraphAtlasScene {
    typealias Pair = SIMD2<Float>
    typealias V = SIMD3<Float>
    typealias Vec4 = SIMD4<Float>
    typealias Q = simd_quatf
    struct Sprite {
        let rect: Vec4
        let params: Vec4
        let data: Vec4
    }
    struct Rect {
        let p: Pair, h: Pair
        func intersects(_ other: Rect, _ padding: Float = 0) -> Bool {
            let v = abs(p - other.p) - h - other.h
            return v.max() < padding
        }
    }
    struct Point {
        var xy: Pair, r: Float, factor: Float, depth: Float
        var bounds: Rect { Rect(p: xy, h: Pair(repeating: r)) }
    }

    let leaders: Set<Int>
    let tree: GraphOrbitLayout
    var items = [Sprite]()
    var points: [Point]
    var hits = [(Int, Rect)]()
    var labelSide = [Int: Int]()
    var wires = [Pair]()
    var screen = Pair.zero
    var labelBoxes = [Rect]()
    var activePath = Set<Int>()
    var labelIDs = Set<Int>()
    var drawnLabels = 0
    init(_ tree: GraphOrbitLayout) {
        self.tree = tree
        self.leaders = Set(tree.parents.filter { $0 >= 0 })
        points = Array(repeating: Point(xy: .zero, r: 0, factor: 0, depth: 0), count: tree.positions.count)
        items.reserveCapacity(12000)
    }
    func hit(_ p: Pair) -> Int {
        var distance = Float.infinity
        var best = -1
        for i in points.indices {
            let d = length(points[i].xy - p)
            if d < max(11, points[i].r + 3) && d < distance {
                distance = d
                best = i
            }
        }
        if best >= 0 { return best }
        for (i, box) in hits where abs(p - box.p).x < box.h.x && abs(p - box.p).y < box.h.y { return i }
        return -1
    }
    func draw(_ p: Pair, _ h: Pair, _ kind: Float, _ value: Float, _ alpha: Float, _ r: Float = 0, _ data: Vec4 = .zero)
    {
        if p.x + h.x < 0 || p.x - h.x > screen.x || p.y + h.y < 0 || p.y - h.y > screen.y { return }
        items.append(Sprite(rect: Vec4(p.x, p.y, h.x, h.y), params: Vec4(kind, value, alpha, r), data: data))
    }
    func circle(_ p: Pair, _ radius: Float, _ value: Float, _ alpha: Float, _ width: Float = 0) {
        draw(p, Pair(repeating: radius + 1), 1, value, alpha, radius, Vec4(width, 0, 0, 0))
    }
    func stroke(_ a: Pair, _ b: Pair, _ width: Float, _ ink: Float, _ intensity: Float) {
        let delta = b - a
        let size = length(delta)
        if size < 0.05 { return }
        let axis = delta / size
        let h = Pair(size * 0.5 + 0.3, width + 0.8)
        let p = (a + b) * 0.5
        items.append(
            Sprite(
                rect: Vec4(p.x, p.y, h.x, h.y), params: Vec4(2, ink, intensity, width), data: Vec4(axis.x, axis.y, 0, 0)
            ))
    }
    func field(_ p: Pair, _ radius: Float, _ value: Float, _ alpha: Float) {
        draw(p, Pair(repeating: radius), 3, value, alpha)
    }
    func art(_ id: Int, _ p: Pair, _ wh: Pair, _ origin: Pair, _ s: Float, _ alpha: Float, _ invert: Bool = false) {
        draw(p, wh * s / 2, 4, invert ? 0 : 1, alpha, Float(id), Vec4(origin.x, origin.y, wh.x, wh.y))
    }
    func project(_ camera: GraphUniforms, _ cards: [GraphCardContent], _ widths: [Float]) {
        screen = Pair(camera.frame.x, camera.frame.y)
        let mid = screen / 2 + Pair(camera.frame.z, -camera.frame.w)
        let lens = camera.view.x
        let scale = camera.view.y
        let rot = Q(vector: camera.orientation)
        // Pointer feedback never changes the selected path, node radius or
        // hit geometry. Fade the hovered glyph and its label in the batch.
        let hover = Int(camera.options.x)
        let focus = Int(camera.options.y)
        let hoverAlpha = Float(AstraControlAppearance.hoverOpacity(
            enabled: true, hovered: true, increasedContrast: camera.view.w != 0))
        let dense = tree.ids.indices.count > 7
        let cue = cards.firstIndex(where: { $0.question }) ?? cards.firstIndex(where: { $0.attention }) ?? -1
        let target = focus >= 0 ? focus : cue
        var path = Set<Int>()
        var parent = target
        while parent >= 0 {
            path.insert(parent)
            parent = tree.parents[parent]
        }
        activePath = path
        items.removeAll(keepingCapacity: true)
        hits.removeAll(keepingCapacity: true)
        wires.removeAll(keepingCapacity: true)
        func flat(_ p: V) -> Pair {
            let d = rot.act(p)
            return mid + Pair(d.x, -d.y) * scale / (1 - d.z / lens)
        }
        let emphasis = min(1.22, max(0.39, pow(scale, 0.64)))
        for i in tree.ids.indices {
            let p = tree.positions[i]
            let z = rot.act(p).z
            let factor = min(1.4, max(0.64, 1 / (1 - z / lens)))
            let prominent = i == 0 || i == target || i == cue
            let radius: Float = i == 0 ? 34 : i == target ? 26 : leaders.contains(i) ? 24 : 21
            let r = radius * max(prominent ? 0.69 : 0.3, emphasis * factor)
            points[i] = Point(xy: flat(p), r: r, factor: factor, depth: z)
        }
        // Two sparse, differently oriented sets of reference circles behind the graph.
        let extent = tree.radius
        for band in 0..<3 {
            let radius = extent * [Float(0.78), 1.08, 1.15][band]
            let start = Float(band) * 1.67
            let tilt =
                Q(angle: band == 0 ? 0.29 : -0.25, axis: V(0, 0, 1))
                * Q(angle: band == 0 ? 1.12 : -0.87, axis: V(1, 0, 0)) * Q(angle: 0.32, axis: V(0, 1, 0))
            var prev = Pair.zero
            for j in 0...192 {
                let angle = Float(j) * Float.pi / 96 + start
                let a = tilt.act(V(radius * cos(angle), radius * sin(angle), 0))
                let next = flat(a)
                if j > 0 {
                    let intensity: Float = band == 2 ? 0.048 : 0.075
                    if band != 2 || j % 2 == 0 { stroke(prev, next, 0.54, 0.89, intensity) }
                    if j % 16 == 0 { circle(next, 1.25, 0.82, 0.28) }
                }
                prev = next
            }
        }
        let ids = tree.ids.indices.sorted { points[$0].depth < points[$1].depth }
        for i in ids where tree.parents[i] >= 0 {
            let index = tree.parents[i]
            let a = tree.positions[index]
            let b = tree.positions[i]
            let diff = b - a
            let bend = V(diff.y, -diff.x, 0)
            let sign: Float = diff.x >= 0 ? 1 : -1
            let strength: Float = dense ? 0.065 : 0.11
            let direction = sign * bend * strength + V(0, 0, length(diff) * 0.13)
            let bright = path.contains(i)
            let count = dense ? 18 : 50
            var previous = flat(a)
            var last = previous
            for j in 1...count {
                let t = Float(j) / Float(count)
                let curve = sin(t * Float.pi)
                let q = a + t * diff + direction * curve
                let p = flat(q)
                let aa: Float = bright ? 0.95 : focus >= 0 ? 0.23 : dense ? 0.35 : 0.54
                let width: Float = bright ? 1.18 : dense ? 0.76 : 0.90
                if bright { stroke(previous, p, width + 4, 0.93, 0.045) }
                stroke(previous, p, width, 0.96, aa)
                if !dense || bright {
                    let separation = sign * curve * 0.027
                    let next = flat(q + bend * separation)
                    stroke(last, next, 0.7, 0.96, aa * 0.32)
                    last = next
                    if j == count * 3 / 5 {
                        field(p, 13, 1, bright ? 0.35 : 0.09)
                        circle(p, bright ? 2.45 : 1.6, 0.98, aa + 0.08)
                    }
                }
                if j % 3 == 0 { wires.append(p) }
                previous = p
            }
        }
        let firstNode = items.count
        let priority = tree.ids.indices.sorted { i, j in
            func rank(_ n: Int) -> Float {
                let value: Float =
                    n == focus ? 10 : n == cue ? 9 : n == 0 ? 8 : path.contains(n) ? 7 : leaders.contains(n) ? 5 : 0
                return value + points[n].depth / (4 * extent)
            }
            return rank(i) > rank(j)
        }
        for i in priority.reversed() {
            let point = points[i]
            let p = point.xy
            let r = point.r
            let root = i == 0
            let hot = i == focus || (focus < 0 && i == cue)
            let fixed = root || hot
            let attenuate = focus >= 0 && !path.contains(i) && i != cue
            let fade: Float = attenuate ? 0.5 : 1
            let weight = fade * min(1, point.factor) * (hover == i ? hoverAlpha : 1)
            let bright = fixed || path.contains(i)
            field(p, r * (root ? 4.8 : 3.6), 0.91, weight * (root ? 0.18 : bright ? 0.12 : 0.065))
            if root || hot {
                circle(p, r * 1.48, 0.91, 0.16, 0.65)
                circle(p, r * 1.25, 0.92, 0.37, 0.75)
                for k in 0..<(root ? 36 : 12) {
                    let a = Float(k) * Float.pi / (root ? 18 : 6)
                    let ray = Pair(cos(a), sin(a))
                    let d = r * 1.48
                    if k % (root ? 9 : 3) == 0 {
                        circle(p + ray * d, 1.7, 0.94, 0.92)
                    } else if root {
                        stroke(p + ray * (d - 1.5), p + ray * (d + 1.5), 0.7, 0.95, 0.36)
                    }
                }
            }
            if r < 11 && !bright && !leaders.contains(i) {
                circle(p, 5.6, 0.125, 1)
                circle(p, 5.6, 0.96, weight * 0.60, 0.92)
                circle(p, 2.4, 0.91, weight)
            } else {
                if !fixed && r > 17 { circle(p, r + 4, 0.94, weight * 0.18, 0.8) }
                circle(p, r, root ? 0.94 : hot ? 0.88 : 0.14, 1)
                circle(p, r, 0.95, weight * (bright ? 0.9 : 0.66), 0.86)
                let s = r * (root ? 1.62 : 1.17) / 60
                art(i, p, Pair(60, 60), Pair(180, 0), s, weight, fixed)
            }
        }
        var occupied = [Rect]()
        var masks = [Sprite]()
        for i in priority {
            let pt = points[i]
            let h = max(7, pt.r)
            hits.append((i, Rect(p: pt.xy, h: Pair(repeating: h + 4))))
        }
        let protected = hits.map { $0.1 }
        drawnLabels = 0
        labelIDs.removeAll()
        for i in priority {
            let point = points[i]
            if point.xy.x < 0 || point.xy.x > screen.x || point.xy.y < 0 || point.xy.y > screen.y { continue }
            let special = i == 0 || i == focus || i == hover || i == cue || cards[i].question
            let full = special || !dense || scale > 0.65
            if !full && !leaders.contains(i) && !path.contains(i) && scale < 0.39 { continue }
            let width: Float = full ? widths[i] : min(176, max(52, widths[i]))
            let size: Float = special ? 1 : full ? min(1.05, max(0.9, point.factor)) : 0.79
            let height: Float = full ? 74 : 26
            let half = Pair(width, height) * size / 2
            let r = point.r * (i == 0 || i == target ? 1.48 : 1.12) + 12
            let choices = [
                Pair(r + half.x, 0), Pair(-r - half.x, 0), Pair(0, r + half.y), Pair(0, -r - half.y),
                Pair(r + half.x, -half.y), Pair(-r - half.x, -half.y), Pair(r + half.x, half.y),
                Pair(-r - half.x, half.y),
            ]
            let preferred = point.xy.x < screen.x * 0.35 || point.xy.x > screen.x - 178 ? 1 : 0
            var best = Float.infinity
            var side = -1
            var box = Rect(p: point.xy, h: half)
            for j in choices.indices {
                let rect = Rect(p: point.xy + choices[j], h: half)
                let minC = rect.p - half
                let maxC = rect.p + half
                if minC.x < 15 || maxC.x > screen.x - 15 || minC.y < 12 || maxC.y > screen.y - 10 { continue }
                if maxC.y > screen.y - 70 && (minC.x < 275 || maxC.x > screen.x - 326) { continue }
                if occupied.contains(where: { rect.intersects($0, 9) }) { continue }
                if protected.contains(where: { rect.intersects($0, 3) }) { continue }
                var score: Float = j == preferred ? 0 : j < 2 ? 2 : j < 4 ? 3 : 5
                if j == labelSide[i] { score -= 3.5 }
                if i == 0 && j == preferred { score -= 2 }
                if !dense || special {
                    for p in wires where (abs(rect.p - p) - half).max() < 3 { score += 1.5 }
                }
                if score < best {
                    best = score
                    side = j
                    box = rect
                }
            }
            if side < 0 && special {
                for ring in 1...7 {
                    for k in 0..<24 {
                        let a = Float(k) * Float.pi / 12
                        let offset = Pair(cos(a), sin(a)) * (r + Float(ring) * 35)
                        let rect = Rect(p: point.xy + offset, h: half)
                        let minC = rect.p - half
                        let maxC = rect.p + half
                        if minC.x < 10 || minC.y < 10 || maxC.x > screen.x - 10 || maxC.y > screen.y - 65 { continue }
                        if occupied.contains(where: { rect.intersects($0, 8) })
                            || protected.contains(where: { rect.intersects($0, 1) })
                        {
                            continue
                        }
                        box = rect
                        side = 8
                        let ray = normalize(offset)
                        let gap = (half / abs(ray)).min() + 8
                        stroke(point.xy + ray * r, box.p - ray * gap, 0.75, 1, 0.55)
                        break
                    }
                    if side >= 0 { break }
                }
            }
            guard side >= 0 else { continue }
            labelSide[i] = side
            occupied.append(box)
            drawnLabels += 1
            labelIDs.insert(i)
            hits.append((i, box))
            let alpha: Float = focus >= 0 && !path.contains(i) && i != cue ? 0.53 : 1
            let tl = box.p - half
            let body = Pair(180, full ? 76 : 26)
            let blur: Float = 19
            masks.append(Sprite(
                rect: Vec4(box.p.x, box.p.y, half.x + blur, half.y + blur),
                params: Vec4(5, 0, 1, blur), data: .zero))
            art(i, tl + body * size / 2, body, .zero, size, hover == i ? alpha * hoverAlpha : alpha)
        }
        // Fade only links, leaving adjacent node glyphs and labels intact.
        items.insert(contentsOf: masks, at: firstNode)
        labelBoxes = occupied
    }
}
