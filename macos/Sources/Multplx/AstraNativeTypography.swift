import AppKit
import ScrollChrome

extension AstraTypography {
    @MainActor
    static func install() {
        register()
        AstraChromeTypography.prepareAlert = { $0.applyAstraTypography() }
    }
}

extension NSAlert {
    /// Keep AppKit's buttons, accessibility roles, focus and action routing.
    /// Style only this alert's labels and buttons, leaving its accessory view alone.
    @MainActor
    func applyAstraTypography() {
        layout()
        func styleLabels(in view: NSView) {
            guard view !== accessoryView else { return }
            if let label = view as? NSTextField, !label.isEditable, !label.stringValue.isEmpty {
                let isTitle = label.stringValue == messageText
                if isTitle || label.stringValue == informativeText {
                    label.font = .astra(ofSize: label.font?.pointSize ?? NSFont.systemFontSize,
                                        weight: isTitle ? .semibold : .regular)
                }
            }
            for child in view.subviews { styleLabels(in: child) }
        }
        if let content = window.contentView { styleLabels(in: content) }
        for button in buttons {
            button.font = .astra(ofSize: button.font?.pointSize ?? NSFont.systemFontSize)
            AstraAlertFeedback.install(on: button)
        }
    }
}

extension NSMenu {
    /// Use the native menu font property so attributed items, symbols and
    /// keyboard equivalents keep their own rendering and behavior.
    @MainActor
    func applyAstraTypography() {
        if font.familyName != "Montserrat" {
            font = .astra(ofSize: font.pointSize)
        }
    }
}
