import AppKit
import SwiftUI

/// Neutral colors from the approved native palette, resolved by AppKit at draw time.
enum AstraStyle {
    private static func neutral(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let channel = CGFloat(isDark ? dark : light) / 255
            return NSColor(srgbRed: channel, green: channel, blue: channel, alpha: 1)
        })
    }

    static let base = neutral(255, 23)
    static let rail = neutral(245, 29)
    static let card = neutral(250, 33)
    static let text = neutral(24, 242)
    static let muted = neutral(104, 170)
    static let line = Color.primary.opacity(0.12)
    static let hover = Color.primary.opacity(0.065)
    static let selection = Color.primary.opacity(0.095)
}

@MainActor
enum AstraResources {
    private static let cache = NSCache<NSString, NSImage>()

    static func image(_ path: String) -> NSImage? {
        if let cached = cache.object(forKey: path as NSString) { return cached }
        guard let url = resourceURL(path), let image = NSImage(contentsOf: url) else { return nil }
        cache.setObject(image, forKey: path as NSString)
        return image
    }

    private static func resourceURL(_ path: String) -> URL? {
        let resource = "NativeKit/" + path
        if let url = Bundle.main.url(forResource: resource, withExtension: nil) { return url }
        // Distribution builds copy NativeKit directly and omit SwiftPM's module bundle.
        guard Bundle.main.bundleURL.pathExtension != "app" else { return nil }
        return Bundle.module.url(forResource: resource, withExtension: nil)
    }

    /// AppKit uses an image's intrinsic point size. Size a separate template so
    /// SwiftUI and the graph can keep sharing the unmodified vector source.
    static func icon(_ name: String, size: CGFloat = 16) -> NSImage? {
        let key = "Template/\(name)@\(size)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let template = image("Icons/\(name).svg")?.copy() as? NSImage else { return nil }
        template.size = NSSize(width: size, height: size)
        template.isTemplate = true
        cache.setObject(template, forKey: key)
        return template
    }
}

struct AstraIcon: View {
    let name: String
    let size: CGFloat

    init(_ name: String, size: CGFloat = 16) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Group {
            if let image = AstraResources.image("Icons/\(name).svg") {
                Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
            } else {
                Image(systemName: "questionmark.circle").resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct AstraAvatar: View {
    let role: String
    let id: String
    var size: CGFloat = 26

    var body: some View {
        Group {
            if let image = AstraResources.image("Agents/\(asset).svg") {
                Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
            } else {
                Image(systemName: "person.crop.circle").resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    var asset: String {
        if id == GraphModel.rootID { return "orchestrator" }
        let coordinator = role.lowercased().contains("coordinator")
        // FNV-1a keeps the same avatar across launches and graph reordering.
        let hash = id.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        // Mix the upper half before mapping to a small pool. Sibling keys often share long prefixes.
        let index = Int((hash ^ (hash >> 32)) % (coordinator ? 16 : 48)) + 1
        return (coordinator ? "coordinator-" : "worker-") + String(format: "%02d", index)
    }
}

struct AstraButtonStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let opacity = AstraControlAppearance.opacity(enabled: enabled)
        return configuration.label
            .font(.astra(size: 13, weight: .medium))
            .foregroundStyle(primary ? AstraStyle.base : AstraStyle.text)
            .padding(.horizontal, 13)
            .frame(minHeight: 32)
            // Press feedback belongs to the surface. Keep the label at full contrast.
            .background {
                RoundedRectangle(cornerRadius: 9)
                    .fill(primary ? AstraStyle.text : AstraStyle.hover)
                    .overlay {
                        RoundedRectangle(cornerRadius: 9)
                            .fill((primary ? AstraStyle.base : AstraStyle.text)
                                .opacity(enabled && configuration.isPressed ? 0.12 : 0))
                    }
            }
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(AstraStyle.line).allowsHitTesting(false))
            .opacity(opacity)
            .astraControlHover(inverted: primary)
            .astraRenderTrace(primary ? .primary : .secondary, opacity: opacity)
            .transaction { $0.animation = nil }
            .contentShape(Rectangle())
    }
}
