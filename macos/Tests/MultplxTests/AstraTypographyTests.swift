import AppKit
import CoreText
import SwiftUI
import Testing
@testable import Multplx

@MainActor
struct AstraTypographyTests {
    @Test func bundledFacesMatchAtFractionalSizes() throws {
        try #require(AstraTypography.register())
        let faces: [(Font.Weight, NSFont.Weight, String)] = [
            (.ultraLight, .ultraLight, "Thin"), (.thin, .thin, "ExtraLight"),
            (.light, .light, "Light"), (.regular, .regular, "Regular"),
            (.medium, .medium, "Medium"), (.semibold, .semibold, "SemiBold"),
            (.bold, .bold, "Bold"), (.heavy, .heavy, "ExtraBold"), (.black, .black, "Black")
        ]
        for (swift, native, face) in faces {
            let name = "Montserrat-" + face
            let font = NSFont.astra(ofSize: 8.25, weight: native)
            #expect(font.fontName == name)
            #expect(font.pointSize == 8.25)
            #expect(Font.astra(size: 8.25, weight: swift) == Font.custom(name, size: 8.25, relativeTo: .body))
            let italicName = "Montserrat-" + (face == "Regular" ? "" : face) + "Italic"
            let italic = try #require(NSFont(name: italicName, size: 13))
            #expect(italic.fontName == italicName)
            #expect(italic.fontDescriptor.symbolicTraits.contains(.italic))
        }
        #expect(Font.astra(.headline) == Font.custom("Montserrat-SemiBold", size: 13, relativeTo: .headline))
        #expect(Font.astra(.caption) == Font.custom("Montserrat-Regular", size: 10, relativeTo: .caption))
    }

    @Test func nativeTextCascadesAndSupportsTabularDigits() throws {
        let base = NSFont.astra(ofSize: 13)
        for sample in ["a", "Ю", "ế", "你", "😊", "ض"] {
            let run = CTFontCreateForString(base, sample as CFString, CFRange(location: 0, length: sample.utf16.count))
            let family = CTFontCopyFamilyName(run) as String
            #expect(!family.isEmpty && !family.contains("LastResort"))
            if ["a", "Ю", "ế"].contains(sample) { #expect(family == "Montserrat") }
        }
        let descriptor = CTFontDescriptorCreateCopyWithFeature(CTFontCopyFontDescriptor(base),
                                                               kNumberSpacingType as CFNumber,
                                                               kMonospacedNumbersSelector as CFNumber)
        let tabular = CTFontCreateWithFontDescriptor(descriptor, 13, nil)
        let widths = (0...9).map { digit in
            let string = NSAttributedString(string: String(digit), attributes: [.font: tabular])
            return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(string), nil, nil, nil)
        }
        let first = try #require(widths.first)
        #expect(first > 0)
        #expect(widths.allSatisfy { abs($0 - first) < 0.001 })
    }

    @Test func nativeTypographyKeepsMenuCommandsAndAlertShortcuts() throws {
        _ = NSApplication.shared
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "Settings", action: nil, keyEquivalent: ",")
        menu.applyAstraTypography()
        #expect(menu.font.familyName == "Montserrat")
        #expect(item.title == "Settings" && item.keyEquivalent == ",")

        let alert = NSAlert()
        alert.messageText = "Keep working?"
        alert.informativeText = "Return to the workspace."
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.applyAstraTypography()
        alert.applyAstraTypography()
        #expect(cancel.focusRingType == .none)
        let overlays = cancel.subviews.compactMap { $0 as? AstraAlertFeedback }
        let overlay = try #require(overlays.first)
        #expect(overlays.count == 1 && overlay.hitTest(.zero) == nil)
        func pointer(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.enterExitEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: alert.window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        }
        overlay.mouseEntered(with: try pointer(.mouseEntered))
        #expect(cancel.alphaValue < 1 && cancel.alphaValue > 0.8)
        overlay.mouseExited(with: try pointer(.mouseExited))
        #expect(cancel.alphaValue == 1)
        cancel.isEnabled = false
        overlay.mouseEntered(with: try pointer(.mouseEntered))
        #expect(cancel.alphaValue == 1)
        #expect(cancel.font?.familyName == "Montserrat")
        #expect(cancel.keyEquivalent == "\u{1b}")
        #expect(alert.messageText == "Keep working?")
    }
}
