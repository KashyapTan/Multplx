import simd

struct GraphVertex {
    var point: SIMD3<Float>
    var normal: SIMD3<Float>
    var uv: SIMD2<Float>
    var idx: Float
    var kind: Float
}
struct GraphMesh {
    typealias Vertex = GraphVertex
    typealias V = SIMD3<Float>
    typealias Pair = SIMD2<Float>
    var vertices = [Vertex]()
    mutating func quad(_ a: Vertex, _ b: Vertex, _ c: Vertex, _ d: Vertex) {
        vertices.append(contentsOf: [a, b, c, a, c, d])
    }
    mutating func pipe(_ a: V, _ b: V, _ radius: Float, _ idx: Int, _ kind: Float = 1) {
        let dir = normalize(b - a)
        let tangent = normalize(cross(dir, abs(dir.x) > 0.94 ? V(0, 0, 1) : V(1, 0, 0)))
        let binormal = cross(dir, tangent)
        func end(_ v: V, _ k: Int) -> Vertex {
            let t = Float(k) * Float.pi / 6
            let n = tangent * cos(t) + binormal * sin(t)
            return Vertex(point: v + radius * n, normal: n, uv: .zero, idx: Float(idx), kind: kind)
        }
        for i in 0..<12 {
            quad(end(a, i), end(a, i + 1), end(b, i + 1), end(b, i))
        }
    }
    mutating func card(_ center: V, _ idx: Int) {
        let halfWidth: Float = idx == 0 ? 121 : 111
        let halfHeight: Float = 52
        let depth: Float = idx == 0 ? 22 : 17
        let r: Float = 13
        // Two legible faces. The outer wall and sloping rims are stationary world geometry.
        func vertex(_ p: V, _ n: V, _ kind: Float, _ mirror: Float = 1) -> Vertex {
            let uv = Pair(121 + mirror * p.x, 52 - p.y) / Pair(242, 104)
            return Vertex(point: center + p, normal: n, uv: uv, idx: Float(idx), kind: kind)
        }
        var loop: [(V, V)] = []
        for corner in 0..<4 {
            let offset = V(
                (corner == 0 || corner == 3) ? halfWidth - r : r - halfWidth,
                corner < 2 ? halfHeight - r : r - halfHeight, 0)
            for seg in 0...5 {
                let t = (Float(corner) + Float(seg) / 5) * Float.pi / 2
                let n = V(cos(t), sin(t), 0)
                loop.append((offset + n * r, n))
            }
        }
        for i in loop.indices {
            let (p, np) = loop[i]
            let (s, ns) = loop[(i + 1) % loop.count]
            let z = V(0, 0, depth - 2)
            quad(vertex(p + z, np, 2), vertex(s + z, ns, 2), vertex(s - z, ns, 2), vertex(p - z, np, 2))
            for sign: Float in [-1, 1] {
                let n = V(0, 0, sign)
                let a = p - 1.5 * np + n * depth
                let b = s - 1.5 * ns + n * depth
                let na = normalize(np + n)
                let nb = normalize(ns + n)
                quad(vertex(a, na, 3), vertex(b, nb, 3), vertex(s + z * sign, nb, 3), vertex(p + z * sign, na, 3))
                vertices.append(contentsOf: [
                    vertex(n * depth, n, 0, sign), vertex(a, n, 0, sign), vertex(b, n, 0, sign),
                ])
            }
        }
    }
    init(_ tree: GraphOrbitLayout) {
        vertices.reserveCapacity(tree.positions.indices.count * 800)
        for i in tree.positions.indices {
            let center = tree.positions[i]
            let parent = tree.parents[i]
            card(center, i)
            if parent >= 0 {
                let a = tree.positions[parent] - V(0, 52, 0)
                let b = center + V(0, 52, 0)
                pipe(a, b, 2.2, i)
                pipe(a, a - V(0, 6, 0), 6, i, 3)
                pipe(b, b + V(0, 6, 0), 6, i, 3)
            }
        }
    }
}
