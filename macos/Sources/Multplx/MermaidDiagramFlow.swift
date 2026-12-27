import Foundation

extension MermaidDiagram {
    struct Flowchart {
        enum Shape { case box, rounded, stadium, decision, circle, database, subroutine, hexagon }
        struct Node {
            let name: String
            let label: Label
            let shape: Shape

            var size: (width: Int, height: Int) {
                let w = label.width, h = label.height
                switch shape {
                case .decision: return (max(94, w * 2 + 32), h * 2 + 38)
                case .circle:
                    let diameter = Int(ceil(hypot(Double(w), Double(h)))) + 24
                    return (diameter, diameter)
                case .database: return (max(88, w + 38), h + 42)
                case .subroutine, .hexagon, .stadium: return (max(86, w + 54), h + 24)
                case .box, .rounded: return (max(80, w + 36), h + 24)
                }
            }

            func svg(_ drawing: Drawing, x: Int, y: Int) -> String {
                let (width, height) = size
                let l = x - width / 2, r = l + width, t = y - height / 2, b = t + height
                let body: String
                switch shape {
                case .decision:
                    body = drawing.path("M\(x) \(t)L\(r) \(y)L\(x) \(b)L\(l) \(y)Z",
                                        color: drawing.accent, fill: drawing.tint)
                case .hexagon:
                    body = drawing.path("M\(l) \(y)L\(l+14) \(t)H\(r-14)L\(r) \(y)L\(r-14) \(b)H\(l+14)Z",
                                        color: drawing.border, fill: drawing.card)
                case .database:
                    let arc = "a\(width/2) 8 0 0 1 \(width) 0"
                    body = drawing.path("M\(l) \(t+8)\(arc)V\(b-8)a\(width/2) 8 0 0 1 -\(width) 0Z",
                                        color: drawing.border, fill: drawing.card)
                        + drawing.path("M\(l) \(t+8)a\(width/2) 8 0 0 0 \(width) 0", color: drawing.border)
                case .subroutine:
                    body = drawing.box(x: l, y: t, width: width, height: height, radius: 3)
                        + drawing.path("M\(l+9) \(t)V\(b)M\(r-9) \(t)V\(b)", color: drawing.border)
                case .box, .rounded, .circle, .stadium:
                    let radius = shape == .box ? 4 : shape == .rounded ? 12 : height / 2
                    body = drawing.box(x: l, y: t, width: width, height: height, radius: radius)
                }
                return body + drawing.text(label, x: x, y: y + (shape == .database ? 5 : 0))
            }
        }

        struct Link {
            let from, to: Int
            let label: Label?
            let dashed, thick, startArrow, endArrow: Bool
        }

        let horizontal, reversed: Bool
        var nodes: [Node] = []
        var links: [Link] = []

        init(_ header: String, _ lines: ArraySlice<String>) throws {
            let words = header.split(whereSeparator: \.isWhitespace)
            guard words.count == 2, ["flowchart", "graph"].contains(words[0]),
                  ["TD", "TB", "BT", "LR", "RL"].contains(words[1]) else { throw Failure.unsupported }
            horizontal = words[1] == "LR" || words[1] == "RL"
            reversed = words[1] == "BT" || words[1] == "RL"
            for line in lines {
                var cursor = Cursor(line)
                var sources = try group(&cursor)
                while !cursor.rest.isEmpty {
                    let (arrow, label) = try connector(&cursor)
                    let targets = try group(&cursor)
                    guard links.count + sources.count * targets.count <= 100 else { throw Failure.unsupported }
                    for from in sources {
                        for to in targets {
                            links.append(Link(from: from, to: to, label: label,
                                              dashed: arrow.contains("."), thick: arrow.contains("="),
                                              startArrow: arrow.hasPrefix("<"), endArrow: arrow.hasSuffix(">")))
                        }
                    }
                    sources = targets
                }
            }
        }

        private mutating func group(_ cursor: inout Cursor) throws -> [Int] {
            var indices: [Int] = []
            repeat {
                let name = try cursor.identifier()
                guard !["subgraph", "class", "classDef", "click", "linkStyle", "style", "direction"].contains(name)
                else { throw Failure.unsupported }
                let existing = nodes.firstIndex { $0.name == name }
                let index = existing ?? nodes.count
                guard index < 80, !indices.contains(index) else { throw Failure.unsupported }
                indices.append(index)
                let shapes: [(String, String, Shape)] = [
                    ("([", "])", .stadium), ("((", "))", .circle), ("[(", ")]", .database),
                    ("[[", "]]", .subroutine), ("{{", "}}", .hexagon),
                    ("[", "]", .box), ("(", ")", .rounded), ("{", "}", .decision)
                ]
                if let (open, close, shape) = shapes.first(where: { cursor.rest.hasPrefix($0.0) }) {
                    _ = cursor.take(open)
                    let value: String
                    if cursor.take("\"") {
                        value = try cursor.through("\"")
                        guard cursor.take(close), !value.hasPrefix("\u{60}") else { throw Failure.unsupported }
                    } else {
                        value = try cursor.through(close)
                        guard !value.contains(where: { "[]{}\"".contains($0) }),
                              !value.hasPrefix("/"), !value.hasPrefix("\\"),
                              !(shape == .circle && value.hasPrefix("(")) else { throw Failure.unsupported }
                    }
                    let label = try Label(value, limit: shape == .decision ? 126 : 170)
                    let node = Node(name: name, label: label, shape: shape)
                    if existing != nil { nodes[index] = node } else { nodes.append(node) }
                } else if existing == nil {
                    nodes.append(Node(name: name, label: try Label(name), shape: .box))
                }
                cursor.space()
            } while cursor.take("&")
            return indices
        }

        private func connector(_ cursor: inout Cursor) throws -> (String, Label?) {
            let arrows = ["<-.->", "<-->", "<==>", "-.->", "-->", "==>", "---", "-.-", "==="]
            let arrow: String
            let text: String
            if let token = arrows.first(where: { cursor.rest.hasPrefix($0) }) {
                arrow = token
                _ = cursor.take(token)
                // A---oB and A---xB use distinct edge markers. Treating their
                // prefixes as ordinary links would introduce a different node.
                if !token.hasSuffix(">"), cursor.rest.first == "o" || cursor.rest.first == "x" {
                    throw Failure.unsupported
                }
                cursor.space()
                guard cursor.take("|") else { return (arrow, nil) }
                text = try cursor.through("|")
            } else {
                if cursor.take("--") { arrow = "-->" }
                else if cursor.take("-.") { arrow = "-.->" }
                else if cursor.take("==") { arrow = "==>" }
                else { throw Failure.unsupported }
                guard cursor.rest.first != "o", cursor.rest.first != "x" else { throw Failure.unsupported }
                text = try cursor.through(arrow == "-.->" ? ".->" : arrow)
                guard !["--", "==", "-.", ".-"].contains(where: { text.contains($0) }) else {
                    throw Failure.unsupported
                }
            }
            var value = text.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
            guard !value.contains("|"), !value.contains("\""), !value.hasPrefix("\u{60}") else {
                throw Failure.unsupported
            }
            return (arrow, try Label(value, limit: 132, size: 13))
        }

        /// Finishing order gives a stable acyclic backbone. Edges that lead
        /// back up the stack (including self loops) keep their real direction
        /// and route outside the layers instead of crossing intervening nodes.
        private func ranks() -> [Int] {
            var visited = Set<Int>(), order: [Int] = []
            func visit(_ i: Int) {
                guard visited.insert(i).inserted else { return }
                for link in links where link.from == i { visit(link.to) }
                order.append(i)
            }
            for i in nodes.indices { visit(i) }
            var rank = [Int](repeating: 0, count: nodes.count)
            visited.removeAll()
            for i in order.reversed() {
                visited.insert(i)
                for link in links where link.from == i && !visited.contains(link.to) {
                    rank[link.to] = max(rank[link.to], rank[i] + 1)
                }
            }
            return rank
        }

        /// Each intermediate layer gets a waypoint for a long edge, including
        /// space for its label. The same geometry works in all four directions.
        private struct Spot {
            let breadth, length: Int
            var before: [Int] = []
            var after: [Int] = []
            var cross = 0, depth = 0, entry = 0, exit = 0
        }

        private func spot(width: Int, height: Int) -> Spot {
            horizontal ? Spot(breadth: height, length: width) : Spot(breadth: width, length: height)
        }

        func svg(_ drawing: Drawing) throws -> String {
            let rank = ranks()
            var layers = [[Int]](repeating: [], count: (rank.max() ?? 0) * 2 + 1)
            var spots = nodes.map { spot(width: $0.size.width, height: $0.size.height) }
            for i in nodes.indices { layers[rank[i] * 2].append(i) }
            var paths: [[Int]] = []
            for link in links {
                let start = 2 * rank[link.from], end = 2 * rank[link.to]
                guard start < end else { paths.append([]); continue }
                var chain = [link.from]
                for index in (start + 1)..<end {
                    guard spots.count < 640 else { throw Failure.unsupported }
                    let label = index == (start + end) / 2 ? link.label : nil
                    layers[index].append(spots.count)
                    chain.append(spots.count)
                    spots.append(spot(width: (label?.width ?? 0) + 12, height: (label?.height ?? 0) + 6))
                }
                chain.append(link.to)
                for (from, to) in zip(chain, chain.dropFirst()) {
                    spots[from].after.append(to)
                    spots[to].before.append(from)
                }
                paths.append(chain)
            }
            let (breadth, length) = position(layers, &spots)
            func point(_ cross: Int, _ depth: Int) -> (Int, Int) {
                let along = reversed ? length - depth : depth
                return horizontal ? (along, cross) : (cross, along)
            }
            func xy(_ cross: Int, _ depth: Int) -> String {
                let (x, y) = point(cross, depth)
                return "\(x) \(y)"
            }
            func arrow(_ cross: Int, _ depth: Int, _ direction: Int) -> String {
                let (x, y) = point(cross, depth)
                let sign = reversed ? -direction : direction
                return drawing.arrow(x: x, y: y, dx: horizontal ? sign : 0, dy: horizontal ? 0 : sign)
            }
            var body = "", captions = "", total = breadth
            for (link, chain) in zip(links, paths) {
                let a = spots[link.from], b = spots[link.to]
                let start = a.depth + (a.length + 1) / 2, end = b.depth - b.length / 2
                var path = "M" + xy(a.cross, start)
                let center: (Int, Int)
                if chain.isEmpty {
                    let reserve = horizontal ? link.label?.height : link.label?.width
                    let lane = total + (reserve ?? 0) / 2 + 4
                    total = lane + (reserve ?? 0) / 2 + 28
                    center = point(lane, (start + end) / 2)
                    for (c, d) in [(a.cross, a.exit+12), (lane, a.exit+12),
                                   (lane, b.entry-12), (b.cross, b.entry-12), (b.cross, end)] {
                        path += "L" + xy(c, d)
                    }
                } else {
                    let middle = spots[chain[chain.count / 2]]
                    center = point(middle.cross, middle.depth)
                    // Keep all bends in the gaps. Curving through the center
                    // of a layer can clip the corners of taller neighbors.
                    path += "L" + xy(a.cross, a.exit)
                    var previous = a
                    for index in chain.dropFirst() {
                        let next = spots[index], half = (previous.exit + next.entry) / 2
                        path += "C\(xy(previous.cross, half)) \(xy(next.cross, half)) \(xy(next.cross, next.entry))"
                        path += "L" + xy(next.cross, index == link.to ? end : next.exit)
                        previous = next
                    }
                }
                body += drawing.path(path, dashed: link.dashed, thick: link.thick)
                if link.startArrow { body += arrow(a.cross, start, -1) }
                if link.endArrow { body += arrow(b.cross, end, 1) }
                if let label = link.label {
                    let (x, y) = center
                    captions += drawing.box(x: x - label.width/2 - 5, y: y - label.height/2 - 2,
                                            width: label.width + 10, height: label.height + 4,
                                            radius: 3, fill: drawing.paper, stroke: "none")
                    captions += drawing.text(label, x: x, y: y, color: drawing.accent)
                }
            }
            body += captions
            for (node, spot) in zip(nodes, spots) {
                let (x, y) = point(spot.cross, spot.depth)
                body += node.svg(drawing, x: x, y: y)
            }
            return try drawing.document("Flowchart", width: horizontal ? length : total,
                                        height: horizontal ? total : length, body: body)
        }

        /// Use the barycenter of connected neighbors to reduce crossings.
        /// In each pass clamp the desired center to the room left in its row.
        private func position(_ layers: [[Int]], _ spots: inout [Spot]) -> (Int, Int) {
            let gap = 22, margin = 28
            let widths = layers.map { layer in
                layer.reduce(-gap) { $0 + gap + spots[$1].breadth }
            }
            let width = widths.max() ?? 0
            var depth = margin
            for (row, layer) in layers.enumerated() {
                let height = layer.map { spots[$0].length }.max() ?? 0
                var left = (width - widths[row]) / 2 + margin
                for i in layer {
                    spots[i].cross = left + spots[i].breadth / 2
                    spots[i].depth = depth + height / 2
                    spots[i].entry = depth
                    spots[i].exit = depth + height
                    left += spots[i].breadth + gap
                }
                depth += height + gap
            }
            for pass in 0..<4 {
                let forward = pass.isMultiple(of: 2)
                for row in forward ? Array(layers.indices) : layers.indices.reversed() {
                    var positions: [(Int, Int)] = []
                    for i in layers[row] {
                        let neighbors = forward ? spots[i].before : spots[i].after
                        let sum = neighbors.reduce(0) { $0 + spots[$1].cross }
                        positions.append((i, neighbors.isEmpty ? spots[i].cross : sum / neighbors.count))
                    }
                    var left = margin, remaining = widths[row]
                    for (i, target) in positions.sorted(by: { $0.1 < $1.1 }) {
                        let half = spots[i].breadth / 2
                        let x = min(max(left, target - half), margin + width - remaining)
                        spots[i].cross = x + half
                        left = x + spots[i].breadth + gap
                        remaining -= spots[i].breadth + gap
                    }
                }
            }
            return (width + margin * 2, depth - gap + margin)
        }
    }
}
