import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@Test @MainActor func astraControlsHaveDistinctTintableVectors() throws {
    let names = ["agent", "credentials", "details", "duplicate", "export", "eye", "eye-off",
                 "import", "info", "inspect", "keyboard", "library", "open-external", "refresh",
                 "rename", "reset", "retry", "reveal", "server", "skill", "stop", "trash"]
    for size in [12, 16, 20] {
        var artwork = Set<Data>()
        for name in names {
            let source = try #require(AstraResources.image("Icons/\(name).svg"))
            let template = try #require(AstraResources.icon(name, size: CGFloat(size)))
            #expect(template.isTemplate)
            #expect(template.size == NSSize(width: size, height: size))
            #expect(source.size == NSSize(width: 96, height: 96))
            #expect(!source.isTemplate)

            let renderer = ImageRenderer(content: AstraIcon(name, size: CGFloat(size)).foregroundStyle(.white))
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            #expect(image.width == size * 2 && image.height == size * 2)
            let pixels = NSBitmapImageRep(cgImage: image)
            let data = try #require(pixels.tiffRepresentation)
            #expect(artwork.insert(data).inserted, "Duplicate artwork for \(name)")
            let visible = (0..<image.height).contains { y in
                (0..<image.width).contains { x in
                    guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.genericGray) else { return false }
                    return color.alphaComponent > 0.5 && color.whiteComponent > 0.9
                }
            }
            #expect(visible, "No visible white template pixels for \(name) at \(size) pt")
        }
    }
    #expect(AstraResources.icon("absent-artwork") == nil)
}

@Test @MainActor func astraDisclosureExposesNamedActionsOnlyWhenOpen() async throws {
    var presses = 0
    let view = HostedView(
        VStack {
            AstraDisclosure("Project details", toggleIdentifier: "project-details") {
                AstraIconButton("Refresh project", icon: "refresh") { presses += 1 }
                    .accessibilityIdentifier("detail-refresh")
            }
            AstraInfoButton("About projects", detail: "Stored on this Mac")
        }.environment(\.accessibilityEnabled, true), width: 300, height: 200)
    defer { view.close() }
    func button(_ title: String) -> HostedWidgetElement? {
        view.widgetElements().first { $0.role == .button && $0.label == title }
    }
    try await view.wait(for: "collapsed disclosure") { button("Project details")?.value == "Collapsed" }
    #expect(button("Project details")?.id == "project-details")
    #expect(button("Refresh project") == nil)
    #expect(button("About projects")?.isEnabled == true)
    #expect(!view.widgetElements().contains { $0.value == "Stored on this Mac" })
    try await view.pressWidget("Project details")
    try await view.wait(for: "expanded details") {
        button("Project details")?.value == "Expanded" && button("Refresh project") != nil
    }
    #expect(button("Project details")?.id == "project-details")
    let refresh = try #require(button("Refresh project"))
    #expect(refresh.help == "Refresh project")
    #expect(refresh.id == "detail-refresh")
    try refresh.press()
    try await view.wait(for: "project action") { presses == 1 }
    try await view.pressWidget("Project details")
    try await view.wait(for: "hidden details") {
        button("Project details")?.value == "Collapsed" && button("Refresh project") == nil
    }
    #expect(presses == 1)
}

@Test @MainActor func astraInformationFitsShortGuidanceAndScrollsLongNotices() async throws {
    // Inspect the actual popover content without opening a panel on the desktop.
    let short = AstraInfoButton("About projects", detail: "Stored on this Mac").information
    let long = AstraInfoButton("About projects") {
        Text(verbatim: String(repeating: "A discovery notice. ", count: 150))
    }.information
    let compact = HostedView(short.environment(\.accessibilityEnabled, true), width: 312, height: 90)
    defer { compact.close() }
    try await compact.wait(for: "guidance") {
        compact.widgetElements().contains { $0.value == "Stored on this Mac" || $0.label == "Stored on this Mac" }
    }
    #expect(compact.host.fittingSize.height < 120)
    #expect(compact.views(NSScrollView.self).isEmpty)
    let notice = HostedView(long, width: 312, height: 380)
    defer { notice.close() }
    try await notice.wait(for: "scrollable notice") { !notice.views(NSScrollView.self).isEmpty }
    #expect(notice.host.fittingSize.height < 400)
}

@MainActor private final class HelpKeyWindow: NSWindow {
    // Keep unhandled test keys out of ordinary AppKit responder processing.
    override func sendEvent(_ event: NSEvent) {
        if event.type != .keyDown { super.sendEvent(event) }
    }
}

@Test @MainActor func helpConsumesOnlyPlainEscapeInThePresentingWindow() throws {
    _ = NSApplication.shared
    let rect = NSRect(x: 0, y: 0, width: 100, height: 100)
    let owner = HelpKeyWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    let other = HelpKeyWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
    var dismissed = 0
    owner.contentView = NSHostingView(rootView: AstraModalAnchor(.popover) { dismissed += 1 })
    owner.contentView?.layoutSubtreeIfNeeded()
    func escape(in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        try #require(event.window === window)
        NSApplication.shared.sendEvent(event)
    }
    try escape(in: other)
    try escape(in: owner, modifiers: .shift)
    #expect(dismissed == 0)
    try escape(in: owner)
    #expect(dismissed == 1)
    owner.contentView = nil
    try escape(in: owner)
    #expect(dismissed == 1)
}

@MainActor private final class PopupFocusTarget: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@Test @MainActor func statusPopupPointerOpenPreservesKeyboardAccessibilityAndTextFocus() throws {
    _ = NSApplication.shared
    let panel = StatusPopupWindow()
    defer { panel.close() }
    let target = PopupFocusTarget()
    panel.contentView = target
    try #require(panel.makeFirstResponder(target))
    for event in [NSEvent.EventType.keyDown, .keyUp, nil] {
        panel.resolveInitialFocus(event, assistiveNavigation: false)
        #expect(panel.firstResponder === target)
    }
    panel.resolveInitialFocus(.leftMouseUp, assistiveNavigation: true)
    #expect(panel.firstResponder === target)
    panel.resolveInitialFocus(.leftMouseUp, assistiveNavigation: false)
    #expect(panel.firstResponder === panel)
    #expect(panel.canBecomeKey && !panel.isVisible)
    try #require(panel.makeFirstResponder(target))
    #expect(panel.firstResponder === target)

    let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 40))
    target.addSubview(text)
    try #require(panel.makeFirstResponder(text))
    panel.resolveInitialFocus(.leftMouseDown, assistiveNavigation: false)
    #expect(panel.firstResponder === text)
}

@Test @MainActor func pointerPresentationResetsOnceAndDoesNotInterceptLaterFocus() async throws {
    _ = NSApplication.shared
    let panel = StatusPopupWindow()
    defer { panel.close() }
    let target = PopupFocusTarget()
    panel.contentView = target
    try #require(panel.makeFirstResponder(target))
    let anchor = AstraPresentationFocus.Anchor()
    anchor.activation = .leftMouseUp
    target.addSubview(anchor)
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
    if !NSWorkspace.shared.isVoiceOverEnabled && !NSWorkspace.shared.isSwitchControlEnabled
        && NSApp.currentEvent?.type != .keyDown {
        #expect(panel.firstResponder === panel)
    }
    try #require(panel.makeFirstResponder(target))
    target.layoutSubtreeIfNeeded()
    #expect(panel.firstResponder === target)
}
