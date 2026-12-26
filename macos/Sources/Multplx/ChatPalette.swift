import SwiftUI

/// Opaque 24-bit sRGB, so the preview, transcript and preference export
/// agree even when a wide-gamut color is selected in the system panel.
struct ChatRGB: Equatable, Sendable {
    let value: Int
    init(_ value: Int) { self.value = value }

    init?(_ color: Color) {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func byte(_ component: CGFloat) -> Int { Int((min(1, max(0, component)) * 255).rounded()) }
        value = byte(rgb.redComponent) << 16 | byte(rgb.greenComponent) << 8 | byte(rgb.blueComponent)
    }

    var hex: String { String(format: "#%06X", value) }
    private func channel(_ shift: Int) -> Double { Double(value >> shift & 255) / 255 }
    var color: Color { Color(.sRGB, red: channel(16), green: channel(8), blue: channel(0)) }

    // WCAG relative luminance in linear sRGB.
    fileprivate var luminance: Double {
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(channel(16)) + 0.7152 * linear(channel(8)) + 0.0722 * linear(channel(0))
    }

    func contrast(with other: Self) -> Double {
        let a = luminance, b = other.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    func tint(_ other: Self, fraction: Double) -> Self {
        func component(_ shift: Int) -> Int {
            Int(((channel(shift) * (1 - fraction) + other.channel(shift) * fraction) * 255).rounded())
        }
        return Self(component(16) << 16 | component(8) << 8 | component(0))
    }
}

struct ChatPalette: Equatable, Sendable {
    static let automatic = -1
    let requestedText, background, text, bubble: ChatRGB
    let customized: Bool
    let surfaceScheme: ColorScheme
    var adjusted: Bool { text != requestedText }

    init(text textValue: Int, background backgroundValue: Int, scheme: ColorScheme) {
        let valid = 0...0xFFFFFF
        let hasText = valid.contains(textValue), hasBackground = valid.contains(backgroundValue)
        customized = hasText || hasBackground
        // Match AstraStyle's resolved neutral text and canvas.
        let requested = ChatRGB(hasText ? textValue : scheme == .dark ? 0xF2F2F2 : 0x181818)
        let surface = ChatRGB(hasBackground ? backgroundValue : scheme == .dark ? 0x171717 : 0xFFFFFF)
        requestedText = requested
        background = surface
        let black = ChatRGB(0), white = ChatRGB(0xFFFFFF)
        let fallback = surface.contrast(with: black) > surface.contrast(with: white) ? black : white
        surfaceScheme = fallback == white ? .dark : .light
        let ink = requested.contrast(with: surface) >= 4.5 ? requested : fallback
        text = ink
        // If tinting the prompt toward its text compromises contrast, deepen
        // the surface instead. Both sides of a conversation remain legible.
        let tinted = surface.tint(ink, fraction: 0.07)
        let deepened = surface.tint(ink.luminance > surface.luminance ? black : white, fraction: 0.1)
        bubble = ink.contrast(with: tinted) >= 4.5 ? tinted : deepened
    }
}

private enum ChatPaletteKey: EnvironmentKey {
    static let defaultValue: ChatPalette? = nil
}

extension EnvironmentValues {
    var chatPalette: ChatPalette? {
        get { self[ChatPaletteKey.self] }
        set { self[ChatPaletteKey.self] = newValue }
    }
}

private struct ChatAppearance: ViewModifier {
    let compact: Bool
    @Environment(\.colorScheme) private var scheme
    @AppStorage(MacPreference.chatTextRGB.rawValue) private var text = ChatPalette.automatic
    @AppStorage(MacPreference.chatBackgroundRGB.rawValue) private var background = ChatPalette.automatic

    func body(content: Content) -> some View {
        let palette = ChatPalette(text: text, background: background, scheme: scheme)
        content
            .environment(\.chatPalette, palette.customized ? palette : nil)
            .environment(\.colorScheme, palette.customized && !compact ? palette.surfaceScheme : scheme)
            .background(palette.customized && !compact ? palette.background.color : Color.clear)
    }
}

extension View {
    func chatAppearance(compact: Bool = false) -> some View {
        modifier(ChatAppearance(compact: compact))
    }
}
