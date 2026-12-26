import AppKit
import CryptoKit
import ImageIO
import SwiftUI

/// Presentation only. Agent identity, permissions and routing always use the original node.
enum OrbitDeck {
    private static func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    /// Keep the order in which agents joined, even when the host reorders a snapshot.
    /// Remember only workspace-scoped digests, never conversation names, IDs or paths.
    static func assign(_ ids: [String], home: String, defaults: UserDefaults? = nil) -> [String: Int] {
        let key = "orbit.deck.v1." + digest(home)
        var members = [String: String]()
        let incoming = ids.compactMap { id -> String? in
            guard id != GraphModel.rootID else { return nil }
            let fingerprint = digest(key + id)
            return members.updateValue(id, forKey: fingerprint) == nil ? fingerprint : nil
        }
        let previous = defaults?.stringArray(forKey: key) ?? []
        var seen = Set<String>()
        var order = previous.prefix(incoming.count).map { member in
            members[member] != nil && seen.insert(member).inserted ? member : ""
        }
        // Fill gaps before appending, leaving surviving positions undisturbed.
        let remaining = incoming.filter { !seen.contains($0) }
        let capacity = OrbitCatalog.names.count - 1
        var additions = stride(from: 0, to: remaining.count, by: capacity).flatMap { offset in
            remaining[offset..<min(offset + capacity, remaining.count)].sorted()
        }.makeIterator()
        for slot in order.indices where order[slot].isEmpty {
            order[slot] = additions.next() ?? ""
        }
        order.append(contentsOf: additions)
        if order != previous { defaults?.set(order, forKey: key) }

        var result = [GraphModel.rootID: 0]
        var random = SHA256.hash(data: Data(key.utf8)).prefix(8).reduce(UInt64.zero) { ($0 << 8) | UInt64($1) }
        var deck = [Int]()
        var last = 0
        for fingerprint in order {
            if deck.isEmpty {
                deck = Array(1..<OrbitCatalog.names.count)
                for i in (1..<deck.count).reversed() {
                    // A fixed generator makes this shuffle stable across app launches.
                    random = 6_364_136_223_846_793_005 &* random &+ 1_442_695_040_888_963_407
                    deck.swapAt(i, Int((random >> 32) % UInt64(i + 1)))
                }
                if deck.last == last { deck.reverse() }
            }
            guard let id = members[fingerprint], let index = deck.popLast() else { continue }
            result[id] = index
            last = index
        }
        return result
    }
}

enum OrbitCatalog {
    static let names = [
        "Black hole", "Pulsar", "Supernova", "Binary stars", "Solar flare",
        "Spiral galaxy", "Quasar", "Pole star", "Star cluster", "Magnetar",
        "Butterfly nebula", "Solar corona", "Einstein cross", "Saturn", "Impact crater",
        "Asteroid", "Long-period comet", "Gas giant", "Crescent moon", "Meteor shower",
        "Lunar peaks", "Ice geysers", "Solar eclipse", "Asteroid belt", "Double asteroid",
        "Heavy lifter", "Space shuttle", "Lunar module", "Orbital capsule", "Delta spaceplane",
        "Launch tower", "Orbital tug", "Descent parachute", "Rocket engine", "Orbital station",
        "Gravity wheel", "Lunar gateway", "Rotating habitat", "Docking port", "Solar sail",
        "Ion thruster", "Deep space probe", "Weather satellite", "Communications satellite", "CubeSat",
        "Space telescope", "Segmented mirror", "Radio observatory", "Spherical satellite", "Orbital radar",
        "Lunar orbiter", "Twin solar wings", "Signal relay", "Lunar rover", "Mars helicopter",
        "Planetary lander", "Lunar outpost", "Observatory dome", "Astronaut", "Space helmet",
        "Moon boot print", "Lunar flag", "Sample collector", "Crater rover", "Antenna array",
    ]
    static let angles = -3...3

    // The central horizon is a single illustration. Only the 64 orbiting models rotate.
    static func views(for index: Int) -> ClosedRange<Int> {
        index == 0 ? 0...0 : angles
    }

    static func name(index: Int) -> String {
        names.indices.contains(index) ? names[index] : "Agent"
    }

    // Each binary property list is indexed by model, then by angle from −36° to +36°.
    // Miniatures load independently so opening the graph never loads the full gallery.
    private static let miniatures = load("Miniatures")
    private static let turntable = load("Turntable")

    static func resource(_ name: String, extension ext: String) -> URL? {
        let path = "NativeKit/Cosmos/" + name
        if let url = Bundle.main.url(forResource: path, withExtension: ext) { return url }
        // A packaged app copies NativeKit directly and has no SwiftPM module bundle.
        guard Bundle.main.bundleURL.pathExtension != "app" else { return nil }
        return Bundle.module.url(forResource: path, withExtension: ext)
    }

    /// Both palettes start from a render of the same time-zero particles.
    /// Keep the initial graph available before Metal loads and without a GPU.
    @MainActor static func restingTurn(dark: Bool) -> OrbitTurn.Frame? {
        guard let image = OrbitAccretion.restingFrame(dark: dark) else { return nil }
        let pose = OrbitTurn().pose(radius: 20, scale: 2, dark: dark)
        return OrbitTurn.Frame(pose: pose, image: image)
    }

    // The Nebula sprite is 8r × 4r. Static storage keeps the set of decoded
    // sources bounded and gives the renderer a stable identity for each one.
    @MainActor static let horizon = loadHorizon("Horizon", width: 1200)
    @MainActor static let horizonLarge = loadHorizon("HorizonLarge", width: 2400)
    @MainActor private static let horizon156 = loadHorizon("Horizon156", width: 156)
    @MainActor private static let horizon312 = loadHorizon("Horizon312", width: 312)
    @MainActor private static let horizon624 = loadHorizon("Horizon624", width: 624)
    @MainActor private static let horizonMedium = loadHorizon("HorizonMedium", width: 1280)

    /// Preserve heavier strokes at small point sizes on every display.
    /// Choose the nearest prefiltered source by physical pixel footprint.
    @MainActor
    static func horizonImage(radius: CGFloat, pixelScale: CGFloat) -> NSImage? {
        let physicalRadius = radius * pixelScale
        guard radius > 0, pixelScale > 0, physicalRadius.isFinite else { return nil }
        if radius <= 30 {
            if physicalRadius <= 20, let horizon156 { return horizon156 }
            if physicalRadius <= 40, let horizon312 { return horizon312 }
            if physicalRadius <= 80, let horizon624 { return horizon624 }
            return horizon ?? horizonMedium ?? horizonLarge
        }
        // The 1280px detail spans the full 4× zoom gesture at Retina scale.
        if physicalRadius <= 160, let horizonMedium { return horizonMedium }
        return horizonLarge ?? horizonMedium ?? horizon
    }

    @MainActor
    private static func loadHorizon(_ name: String, width: Int) -> NSImage? {
        guard let url = resource(name, extension: "png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              cg.width == width, cg.height * 2 == width else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private static func load(_ name: String) -> [[Data]] {
        guard let url = resource(name, extension: "plist"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let rows = try? PropertyListDecoder().decode([[Data]].self, from: data),
              rows.count == names.count,
              rows.indices.allSatisfy({ rows[$0].count == views(for: $0).count }) else { return [] }
        return rows
    }

    @MainActor private static let cache: NSCache<NSNumber, NSImage> = {
        let cache = NSCache<NSNumber, NSImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    @MainActor
    static func image(index: Int, angle: Int = 0, large: Bool = false) -> NSImage? {
        guard names.indices.contains(index), angles.contains(angle) else { return nil }
        let slot = index == 0 ? 0 : angle - angles.lowerBound
        let key = NSNumber(value: (index + (large ? names.count : 0)) * angles.count + slot)
        if let cached = cache.object(forKey: key) { return cached }
        let rows = large ? turntable : miniatures
        guard rows.indices.contains(index),
              let source = CGImageSourceCreateWithData(rows[index][slot] as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(image, forKey: key, cost: cg.bytesPerRow * cg.height)
        return image
    }
}

struct OrbitAvatar: View {
    let index: Int
    let size: CGFloat
    var angle = 0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if index == 0, let turn = OrbitCatalog.restingTurn(dark: scheme == .dark) {
                // The same particle field as Home, without a separate clock.
                Image(decorative: turn.image, scale: 1).resizable().interpolation(.high).scaledToFit()
            } else if let image = OrbitCatalog.image(index: index, angle: angle, large: size > 48) {
                let art = Image(nsImage: image).renderingMode(.original).resizable().interpolation(.high)
                if scheme == .light { art.colorInvert() } else { art }
            } else {
                Image(systemName: "sparkles").resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
