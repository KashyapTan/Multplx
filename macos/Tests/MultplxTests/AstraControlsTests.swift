import SwiftUI
import Testing
@testable import Multplx

@Test @MainActor func astraControlsHaveDistinctTintableVectors() throws {
    let names = ["agent", "browser", "collapse", "credentials", "details", "disconnect", "duplicate",
                 "export", "eye", "eye-off", "filter", "import", "info", "inspect", "keyboard", "library",
                 "lock", "more", "open-external", "pin", "refresh", "rename", "reset", "retry", "reveal",
                 "server", "session", "skill", "sort", "stop", "trash", "unpin"]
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
            AstraDisclosure("Project details") {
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
    #expect(button("Refresh project") == nil)
    #expect(button("About projects")?.isEnabled == true)
    #expect(!view.widgetElements().contains { $0.value == "Stored on this Mac" })
    try await view.pressWidget("Project details")
    try await view.wait(for: "expanded details") {
        button("Project details")?.value == "Expanded" && button("Refresh project") != nil
    }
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
