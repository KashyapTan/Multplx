import Foundation

extension MermaidDiagram {
    struct SequenceChart {
        private struct Participant {
            let id: String
            let label: Label
            let actor: Bool
        }

        private enum Event {
            case message(Int, Int, String, Label, Int)
            case note(Int, Int, Label, Int)
            case activation(Int, Bool)
            case heading(Label, divider: Bool)
            case end
        }

        private var participants: [Participant] = []
        private var events: [Event] = []

        init(_ lines: ArraySlice<String>) throws {
            var blocks: [String] = []
            var numbered = false, messages = 0
            for line in lines {
                let word = String(line.prefix { !$0.isWhitespace })
                var cursor = Cursor(line)
                switch word {
                case "autonumber":
                    guard word == line, !numbered, events.isEmpty else { throw Failure.unsupported }
                    numbered = true
                case "participant", "actor":
                    _ = cursor.take(word)
                    let name = try cursor.identifier()
                    guard !participants.contains(where: { $0.id == name }) else { throw Failure.unsupported }
                    cursor.space()
                    var alias = name
                    if !cursor.rest.isEmpty {
                        guard cursor.take("as ") else { throw Failure.unsupported }
                        alias = String(cursor.rest)
                    }
                    _ = try participant(name, alias: alias, actor: word == "actor")
                case "activate", "deactivate":
                    _ = cursor.take(word)
                    let index = try participant(cursor.identifier())
                    guard cursor.rest.isEmpty else { throw Failure.unsupported }
                    events.append(.activation(index, word == "activate"))
                case "Note", "note":
                    _ = cursor.take(word)
                    cursor.space()
                    let side: Int
                    if cursor.take("over ") { side = 0 }
                    else if cursor.take("left of ") { side = -1 }
                    else if cursor.take("right of ") { side = 1 }
                    else { throw Failure.unsupported }
                    let first = try participant(cursor.identifier())
                    cursor.space()
                    let last = try side == 0 && cursor.take(",") ? participant(cursor.identifier()) : first
                    cursor.space()
                    guard cursor.take(":") else { throw Failure.unsupported }
                    events.append(.note(first, last, try Label(String(cursor.rest), size: 13), side))
                case "alt", "opt", "loop", "par", "break", "else", "and":
                    let divider = word == "else" || word == "and"
                    if divider {
                        guard blocks.last == (word == "else" ? "alt" : "par") else { throw Failure.unsupported }
                    } else {
                        guard blocks.count < 4 else { throw Failure.unsupported }
                        blocks.append(word)
                    }
                    events.append(.heading(try Label(line, limit: 240, size: 13), divider: divider))
                case "end":
                    guard word == line, blocks.popLast() != nil else { throw Failure.unsupported }
                    events.append(.end)
                default:
                    let from = try participant(cursor.identifier())
                    cursor.space()
                    let arrows = ["<<-->>", "<<->>", "-->>", "->>", "-->", "->", "--)", "-)"]
                    guard let arrow = arrows.first(where: { cursor.rest.hasPrefix($0) }) else { throw Failure.unsupported }
                    _ = cursor.take(arrow)
                    let activation = cursor.take("+") ? 1 : cursor.take("-") ? -1 : 0
                    let to = try participant(cursor.identifier())
                    cursor.space()
                    guard cursor.take(":"), messages < 80 else { throw Failure.unsupported }
                    messages += 1
                    cursor.space()
                    guard !cursor.rest.isEmpty else { throw Failure.unsupported }
                    let prefix = numbered ? "\(messages). " : ""
                    let label = try Label(prefix + String(cursor.rest), limit: 208, size: 13)
                    events.append(.message(from, to, arrow, label, activation))
                }
            }
            guard blocks.isEmpty, !participants.isEmpty else { throw Failure.unsupported }
        }

        private mutating func participant(_ id: String, alias: String? = nil, actor: Bool = false) throws -> Int {
            if let index = participants.firstIndex(where: { $0.id == id }) { return index }
            guard participants.count < 10 else { throw Failure.unsupported }
            participants.append(Participant(id: id, label: try Label(alias ?? id, limit: 140), actor: actor))
            return participants.count - 1
        }

        /// Compute participant spacing from both labels and individual message
        /// spans. A long return across three lifelines needn't widen every gap.
        private func columns() -> ([Int], Int) {
            var left = participants.map { max(46, $0.label.width / 2 + 20) }
            var right = left
            var spans = [[(Int, Int)]](repeating: [], count: participants.count)
            var minimum = 0
            for event in events {
                switch event {
                case let .message(a, b, _, label, _):
                    if a == b { right[a] = max(right[a], label.width + 30) }
                    else { spans[max(a,b)].append((min(a,b), label.width + 42)) }
                case let .note(a, b, label, side):
                    if a != b { spans[max(a,b)].append((min(a,b), label.width + 16)) }
                    else {
                        let reserve = side == 0 ? label.width / 2 + 14 : label.width + 40
                        if side <= 0 { left[a] = max(left[a], reserve) }
                        if side >= 0 { right[a] = max(right[a], reserve) }
                    }
                case let .heading(label, _): minimum = max(minimum, label.width + 112)
                default: break
                }
            }
            var x: [Int] = [], extent = 0
            for i in participants.indices {
                var center = extent + left[i] + 26
                for (from, distance) in spans[i] { center = max(center, x[from] + distance) }
                x.append(center)
                extent = center + right[i]
            }
            extent += 26
            let width = max(extent, minimum)
            return (x.map { $0 + (width - extent) / 2 }, width)
        }

        func svg(_ drawing: Drawing) throws -> String {
            let (x, width) = columns()
            let header = participants.map { $0.label.height + ($0.actor ? 44 : 24) }.max() ?? 0
            let top = header + 26
            var y = top + 12
            var base = "", lifelines = "", bars = "", body = ""
            var active = [[Int]](repeating: [], count: participants.count)
            var frames: [Int] = []
            func activation(_ i: Int, _ start: Bool, at position: Int) throws {
                if start {
                    guard active[i].count < 3 else { throw Failure.unsupported }
                    active[i].append(position)
                } else {
                    guard let previous = active[i].popLast(), previous < position else { throw Failure.unsupported }
                    bars += drawing.box(x: x[i] - 5 + 4 * active[i].count, y: previous, width: 10,
                                        height: position - previous, radius: 2, fill: drawing.tint, stroke: drawing.accent)
                }
            }
            for event in events {
                switch event {
                case let .message(a, b, arrow, label, change):
                    let loop = a == b
                    let sign = x[b] < x[a] ? -1 : 1
                    let cx = loop ? x[a] + label.width / 2 + 18 : (x[a] + x[b]) / 2
                    body += drawing.box(x: cx - label.width/2 - 4, y: y + 5, width: label.width + 8,
                                        height: label.height + 2, radius: 2, fill: drawing.paper, stroke: "none")
                    body += drawing.text(label, x: cx, y: y + 6 + label.height/2)
                    y += label.height + 14
                    let first = x[a] + (active[a].isEmpty ? 0 : sign * 5)
                    let last = x[b] - ((active[b].isEmpty && change != 1) ? 0 : (loop ? -1 : sign) * 5)
                    var path = "M\(first) \(y)"
                    if loop { path += "h34v20"; y += 20 }
                    body += drawing.path(path + "H\(last)", dashed: arrow.contains("--"))
                    if arrow.hasSuffix(">>") || arrow.hasSuffix(")") {
                        body += drawing.arrow(x: last, y: y, dx: loop ? -1 : sign, dy: 0, open: arrow.hasSuffix(")"))
                    }
                    if arrow.hasPrefix("<<") {
                        body += drawing.arrow(x: first, y: y - (loop ? 20 : 0), dx: -sign, dy: 0)
                    }
                    if change != 0 { try activation(change == 1 ? b : a, change == 1, at: y) }
                    y += 16
                case let .activation(index, start):
                    try activation(index, start, at: y)
                case let .note(a, b, label, side):
                    let center = (x[a] + x[b]) / 2 + side * (label.width / 2 + 27)
                    let w = max(label.width + 24, abs(x[a] - x[b]) + 24)
                    body += drawing.box(x: center - w/2, y: y + 4, width: w, height: label.height + 16,
                                        radius: 6, fill: drawing.tint, stroke: drawing.accent)
                    body += drawing.text(label, x: center, y: y + 12 + label.height/2)
                    y += label.height + 28
                case let .heading(label, divider):
                    if !divider { frames.append(y) }
                    let inset = frames.count * 8 + 4
                    if divider {
                        body += drawing.path("M\(inset) \(y)H\(width - inset)", color: drawing.border, dashed: true)
                    }
                    body += drawing.box(x: inset + 2, y: y + 2, width: label.width + 24,
                                        height: label.height + 12, radius: 4, fill: drawing.tint, stroke: "none")
                    body += drawing.text(label, x: inset + 14 + label.width/2,
                                         y: y + 8 + label.height/2, color: drawing.accent)
                    y += label.height + 20
                case .end:
                    let inset = frames.count * 8 + 4
                    guard let start = frames.popLast() else { throw Failure.unsupported }
                    base += drawing.box(x: inset, y: start, width: width - inset * 2, height: y - start,
                                        radius: 6, fill: "none")
                    y += 12
                }
            }
            guard active.allSatisfy(\.isEmpty) else { throw Failure.unsupported }
            let bottom = y + 10
            for (i, p) in participants.enumerated() {
                let w = max(82, p.label.width + 32)
                lifelines += drawing.path("M\(x[i]) \(top)V\(bottom)", color: drawing.border, dashed: true)
                if p.actor {
                    let cx = x[i], cy = top - p.label.height - 31
                    base += drawing.path("M\(cx-6) \(cy)a6 6 0 1 0 12 0a6 6 0 1 0 -12 0M\(cx) \(cy+6)v11m-10 -6h20m-18 14l8 -8l8 8",
                                         color: drawing.ink)
                    base += drawing.text(p.label, x: x[i], y: top - p.label.height/2)
                } else {
                    base += drawing.box(x: x[i] - w/2, y: top - p.label.height - 24, width: w, height: p.label.height + 24)
                    base += drawing.text(p.label, x: x[i], y: top - p.label.height/2 - 12)
                }
                base += drawing.path("M\(x[i]-7) \(bottom)h14", color: drawing.border)
            }
            return try drawing.document("Sequence diagram", width: width, height: bottom + 26,
                                        body: base + lifelines + bars + body)
        }
    }
}
