import SwiftUI

@MainActor
struct ScreenshotTrayWidget: View {
    let context: WidgetContext

    var body: some View {
        let host = context.workspace.host
        if let identity = host.snapshot?.homeID, !identity.isEmpty {
            let store = CopyTrayStore(home: host.home, homeID: identity)
            CopyTrayPanel(context: context, tray: CopyTray(store: store, writes: context.workspace.copyTrayWrites))
                .id(store.directory)
        } else {
            Text("Waiting for workspace").foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

struct CopyTrayLayout {
    let strip: Bool
    let columns: Int
    let tileHeight: CGFloat
    let showsScale: Bool

    init(size: CGSize, expanded: Bool, scale: CGFloat) {
        strip = size.height < 95
        showsScale = expanded && !strip && size.width >= 300
        // Two evenly sized previews fit the standard 192-point content area.
        let minimum = showsScale ? scale : (size.width < 280 ? 92 : 136)
        columns = max(1, Int((size.width + 8) / (minimum + 8)))
        let width = (size.width + 8) / CGFloat(columns) - 8
        tileHeight = strip ? max(38, size.height - 4) : min(max(80, width * 0.72), size.height - 32)
    }
}

@MainActor
private struct CopyTrayPanel: View {
    let context: WidgetContext
    @State var tray: CopyTray
    @Environment(\.isEnabled) private var enabled
    @State private var scale: CGFloat = 176
    @State private var focus = CopyTrayPasteTarget()

    private var layout: CopyTrayLayout {
        CopyTrayLayout(size: context.size, expanded: context.expanded, scale: scale)
    }

    var body: some View {
        Group {
            if context.collapsed {
                Text(tray.problem == nil ? "\(tray.items.count) saved" : "Unavailable").lineLimit(1)
            } else {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { focus.focus() })
                    .overlay {
                        // A keyboard focus ring must not intercept accessibility
                        // hits on the preview controls underneath.
                        CopyTrayFocusRing(target: focus, onPaste: paste)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .task(id: context.expanded) {
                        if context.expanded {
                            await Task.yield()
                            if !Task.isCancelled { focus.focus() }
                        }
                    }
                    .sheet(item: $tray.preview) { item in
                        CopyTrayPreview(tray: tray, item: item)
                    }
                    .copyTrayProblem(tray, inPreview: false)
                    .task(id: tray.copied) {
                        guard tray.copied != nil else { return }
                        try? await Task.sleep(for: .seconds(2))
                        if !Task.isCancelled { tray.copied = nil }
                    }
            }
        }
        .widgetCount(tray.active && tray.problem == nil ? tray.items.count : 0, label: "Saved items")
        .task(id: context.collapsed || !enabled) { await tray.mount(collapsed: context.collapsed || !enabled) }
        .onChange(of: context.collapsed || !enabled) { _, hidden in
            if hidden { tray.deactivate() }
        }
        .onDisappear { tray.deactivate() }
    }

    @ViewBuilder private var content: some View {
        if layout.strip {
            HStack(spacing: 6) {
                pasteButton(showTitle: false)
                if tray.items.isEmpty {
                    Text("Paste text or images").foregroundStyle(.secondary).lineLimit(2)
                } else {
                    CopyTrayStrip(tray: tray, height: context.size.height, tileWidth: max(78, layout.tileHeight * 1.45))
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    pasteButton(showTitle: context.size.width >= 112)
                    if tray.working { ProgressView().controlSize(.small) }
                    Spacer(minLength: 0)
                    if layout.showsScale {
                        CopyTraySizeSlider(scale: $scale).frame(maxWidth: 135).astraControlHover()
                    }
                }
                if tray.items.isEmpty {
                    ViewThatFits(in: .vertical) {
                        Text("Text and images stay on this Mac until removed.")
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Stored on this Mac")
                    }
                    .font(.astra(.callout)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    AstraScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 1), spacing: 8),
                                                 count: layout.columns), spacing: 8) {
                            ForEach(tray.items) { tile($0) }
                        }
                    }
                }
            }
        }
    }

    private func paste() {
        tray.paste()
    }

    private func pasteButton(showTitle: Bool) -> some View {
        Button(action: paste) {
            HStack(spacing: 5) {
                WidgetSymbol(.paste, label: "Paste text or image")
                if showTitle { Text("Paste").lineLimit(1) }
            }
            .padding(.horizontal, 6).frame(minHeight: 26)
            .background(AstraStyle.hover, in: RoundedRectangle(cornerRadius: 6))
        }
        .disabled(!tray.active)
        .accessibilityLabel("Paste text or image into Copy Tray")
        .help("Paste text or image (⌘V when the tray is focused)")
    }

    private func tile(_ item: TrayEntry) -> some View {
        CopyTrayTile(tray: tray, item: item, height: layout.tileHeight)
    }
}

struct CopyTrayStrip: View {
    let tray: CopyTray
    let height: CGFloat
    let tileWidth: CGFloat

    var body: some View {
        // Below this height an indicator would clip the Copy button.
        if height < 52 {
            ScrollView(.horizontal, showsIndicators: false) { tiles }
        } else {
            AstraScrollView(.horizontal) { tiles }
        }
    }

    private var tiles: some View {
        LazyHStack(spacing: 6) {
            ForEach(tray.items) { item in
                // Measure inside the clip view, after AppKit has tiled the bar.
                GeometryReader { viewport in
                    CopyTrayTile(tray: tray, item: item, height: viewport.size.height)
                }
                .frame(width: tileWidth)
            }
        }
    }
}

/// Keep the discrete resize control addressable in the same place AppKit
/// exposes its slider role, including on systems that use a separate cell.
private struct CopyTraySizeSlider: NSViewRepresentable {
    @Binding var scale: CGFloat

    func makeNSView(context: Context) -> NSSlider {
        // Match the 27 reachable stops in the stepped SwiftUI control.
        let slider = NSSlider(value: scale, minValue: 96, maxValue: 304,
                              target: context.coordinator, action: #selector(Coordinator.resize(_:)))
        slider.numberOfTickMarks = 27
        slider.focusRingType = .none
        slider.allowsTickMarkValuesOnly = true
        slider.toolTip = "Resize all previews"
        slider.setAccessibilityIdentifier("copy-tray-tile-size")
        slider.setAccessibilityLabel("Tile size")
        slider.cell?.setAccessibilityIdentifier("copy-tray-tile-size")
        slider.cell?.setAccessibilityLabel("Tile size")
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.scale = $scale
        if slider.isEnabled != context.environment.isEnabled { slider.isEnabled = context.environment.isEnabled }
        if slider.doubleValue != scale { slider.doubleValue = scale }
    }

    func makeCoordinator() -> Coordinator { Coordinator(scale: $scale) }

    @MainActor final class Coordinator: NSObject {
        var scale: Binding<CGFloat>
        init(scale: Binding<CGFloat>) { self.scale = scale }

        @objc func resize(_ slider: NSSlider) {
            scale.wrappedValue = slider.doubleValue
        }
    }
}
