import AppKit
import SwiftUI

/// Product identities are separate from runnable harnesses. A library source
/// or a browser account never makes a new harness eligible for selection.
enum ProviderProduct: CaseIterable {
    case codex, chatGPT, claudeCode, cursor, grokBuild

    init(_ provider: ChatHarness) {
        switch provider {
        case .codex: self = .codex
        case .claude: self = .claudeCode
        case .cursor: self = .cursor
        }
    }

    /// Only use exact provider IDs supplied by the host, never a model name.
    init?(source: String) {
        if source == "grok" { self = .grokBuild }
        else if let provider = ChatHarness(rawValue: source) { self.init(provider) }
        else { return nil }
    }

    private var openAI: Bool { self == .codex || self == .chatGPT }

    func asset(_ scheme: ColorScheme) -> String {
        let variant = scheme == .dark ? "dark" : "light"
        switch self {
        case .codex, .chatGPT: return "Providers/openai-\(variant).svg"
        case .claudeCode: return "Providers/claude-code.svg"
        case .cursor, .grokBuild: return "Providers/cursor-\(variant).svg"
        }
    }

    @MainActor private static let cache = NSCache<NSString, NSImage>()

    /// Keep the full SVG representation, intrinsic proportions and original
    /// colors. Native menu items use the image's point size, ignoring View.frame.
    @MainActor func image(_ scheme: ColorScheme, size: CGFloat) -> NSImage? {
        let path = asset(scheme)
        let key = "\(path)@\(size)" as NSString
        if let cached = Self.cache.object(forKey: key) { return cached }
        guard let copy = AstraResources.image(path)?.copy() as? NSImage,
              copy.size.width > 0, copy.size.height > 0 else { return nil }
        let scale = size / max(copy.size.width, copy.size.height)
        copy.size = NSSize(width: copy.size.width * scale, height: copy.size.height * scale)
        copy.isTemplate = false
        Self.cache.setObject(copy, forKey: key)
        return copy
    }

    // OpenAI supplies a square of clear space twice the width of the ink.
    // Keep the full canvas in the surrounding row padding, without cropping.
    @MainActor func rowImage(_ scheme: ColorScheme, size: CGFloat) -> NSImage? {
        image(scheme, size: openAI ? size * 2 : size)
    }

    @MainActor func menuImage(_ scheme: ColorScheme) -> NSImage? {
        // A single canvas size keeps menu titles aligned. Draw the source
        // vector at the menu's actual backing scale, centered in that slot.
        let key = "Menu/" + asset(scheme)
        if let cached = Self.cache.object(forKey: key as NSString) { return cached }
        guard let source = image(scheme, size: openAI ? 22 : 14) else { return nil }
        let canvas = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { rect in
            let size = source.size
            let origin = NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
            source.draw(in: NSRect(origin: origin, size: size))
            return true
        }
        canvas.isTemplate = false
        Self.cache.setObject(canvas, forKey: key as NSString)
        return canvas
    }
}

/// Decorative beside an explicit provider label or within a named control.
struct ProviderMark: View {
    let product: ProviderProduct
    let size: CGFloat
    let inverted: Bool
    @Environment(\.colorScheme) private var scheme

    init(product: ProviderProduct, size: CGFloat = 16, inverted: Bool = false) {
        self.product = product
        self.size = size
        self.inverted = inverted
    }

    init(provider: ChatHarness, size: CGFloat = 16) {
        self.init(product: ProviderProduct(provider), size: size)
    }

    var body: some View {
        let appearance = inverted ? (scheme == .dark ? ColorScheme.light : .dark) : scheme
        if let image = product.rowImage(appearance, size: size) {
            Image(nsImage: image).renderingMode(.original)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Color.clear.frame(width: size, height: size).accessibilityHidden(true)
        }
    }
}

/// Keep title and icon separate so AppKit can extract both for native menus.
struct ProviderMenuLabel: View {
    let title: String
    let product: ProviderProduct?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let image = product?.menuImage(scheme) {
            Label {
                Text(verbatim: title)
            } icon: {
                Image(nsImage: image).renderingMode(.original)
            }
        } else {
            Text(verbatim: title)
        }
    }
}
