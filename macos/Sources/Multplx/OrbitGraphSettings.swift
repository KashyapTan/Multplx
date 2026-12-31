import SwiftUI

struct OrbitGraphSettings: View {
    let workspace: Workspace
    @AppStorage(MacPreference.orbitReduceMotion.rawValue) private var pause = false
    @Environment(\.accessibilityReduceMotion) private var systemPause
    @State private var gallery = false

    var body: some View {
        AstraSettingRow(title: "Pause orbits", detail: systemPause ? "Reduce Motion is on in macOS." : nil, icon: "pause") {
            Toggle("Pause orbits", isOn: Binding(get: { systemPause || pause }, set: { pause = $0 }))
                .toggleStyle(.switch).astraControlHover().labelsHidden().disabled(systemPause)
                .accessibilityIdentifier("settings-graph-pause")
        }.settingsTarget("tools.pause")
        AstraSettingRow(title: "Camera", icon: "rotate-3d") {
            AstraIconButton("Reset camera", icon: "reset") { workspace.recenter() }
                .accessibilityIdentifier("settings-graph-reset")
        }.settingsTarget("tools.reset")
        AstraDisclosure("Camera controls") {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                shortcut("Rotate and tilt", "Drag or press Option + arrow keys")
                shortcut("Pan", "Shift-drag")
                shortcut("Zoom", "Scroll, pinch or press + or −")
                shortcut("Select agent", "Arrow keys")
                shortcut("Open agent", "Return")
                shortcut("Reset", "R or double-click empty space")
            }
            .font(.astra(.callout))
            .frame(maxWidth: .infinity, alignment: .leading)
        }.settingsTarget("tools.camera")
        Divider()
        AstraDisclosure("Space gallery", isExpanded: $gallery) {
            let model = workspace.store.snapshot.map { GraphModel($0) }
            GeometryReader { bounds in
                OrbitGallery(index: 0, model: model, showsGrid: true, availableWidth: bounds.size.width)
                    .frame(maxWidth: .infinity)
            }
            .frame(height: 382).padding(.top, 12)
        }.accessibilityIdentifier("settings-graph-gallery").settingsTarget("tools.gallery")
    }

    private func shortcut(_ action: String, _ input: String) -> some View {
        GridRow {
            Text(action).fontWeight(.medium)
            Text(input).foregroundStyle(AstraStyle.muted).fixedSize(horizontal: false, vertical: true)
        }
    }
}
