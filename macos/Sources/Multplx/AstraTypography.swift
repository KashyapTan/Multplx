import AppKit
import CoreText
import SwiftUI

/// The variable fonts default to Thin. Resolve each intended weight by its
/// PostScript name instead of relying on family-level matching.
enum AstraTypography {
    private static func resource(_ name: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts") {
            return url
        }
        // Distribution builds copy Fonts directly and omit SwiftPM's module bundle.
        guard Bundle.main.bundleURL.pathExtension != "app" else { return nil }
        return Bundle.module.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts")
    }

    private static let registered: Bool = {
        guard let upright = resource("Montserrat[wght]"),
              let italic = resource("Montserrat-Italic[wght]") else { return false }
        for url in [upright, italic] {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        // Registration can also report an already registered face. Test the
        // lookup itself before handing any custom font names to SwiftUI.
        return NSFont(name: "Montserrat-Regular", size: 13) != nil &&
            NSFont(name: "Montserrat-Italic", size: 13) != nil
    }()

    @discardableResult
    static func register() -> Bool { registered }

    private static let faces: [(Font.Weight, NSFont.Weight, String)] = [
        (.ultraLight, .ultraLight, "Montserrat-Thin"),
        (.thin, .thin, "Montserrat-ExtraLight"),
        (.light, .light, "Montserrat-Light"),
        (.regular, .regular, "Montserrat-Regular"),
        (.medium, .medium, "Montserrat-Medium"),
        (.semibold, .semibold, "Montserrat-SemiBold"),
        (.bold, .bold, "Montserrat-Bold"),
        (.heavy, .heavy, "Montserrat-ExtraBold"),
        (.black, .black, "Montserrat-Black")
    ]

    static func face(_ weight: Font.Weight) -> String {
        faces.first { $0.0 == weight }?.2 ?? "Montserrat-Regular"
    }

    static func nativeFace(_ weight: NSFont.Weight) -> String {
        if weight == .regular { return "Montserrat-Regular" }
        return faces.min { abs($0.1.rawValue - weight.rawValue) < abs($1.1.rawValue - weight.rawValue) }?.2
            ?? "Montserrat-Regular"
    }

    // macOS reference sizes. SwiftUI applies the user's scale once, relative
    // to the requested text style, rather than scaling a preferred size twice.
    static func size(for style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .headline, .body: 13
        case .callout: 12
        case .subheadline: 11
        case .footnote, .caption, .caption2: 10
        @unknown default: 13
        }
    }
}

extension Font {
    static func astra(size: CGFloat, weight: Weight = .regular) -> Font {
        guard AstraTypography.register() else { return .system(size: size, weight: weight) }
        return .custom(AstraTypography.face(weight), size: size, relativeTo: .body)
    }

    static func astra(_ style: TextStyle, weight: Weight? = nil) -> Font {
        let resolved = weight ?? (style == .headline ? .semibold : .regular)
        guard AstraTypography.register() else { return .system(style, weight: resolved) }
        return .custom(AstraTypography.face(resolved), size: AstraTypography.size(for: style), relativeTo: style)
    }
}

extension NSFont {
    static func astra(ofSize size: CGFloat, weight: Weight = .regular) -> NSFont {
        if AstraTypography.register(), let font = NSFont(name: AstraTypography.nativeFace(weight), size: size) {
            return font
        }
        return .systemFont(ofSize: size, weight: weight)
    }
}
