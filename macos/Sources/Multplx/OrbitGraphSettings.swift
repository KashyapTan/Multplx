import SwiftUI

struct OrbitGraphSettings: View {
    let workspace: Workspace
    @AppStorage("orbitReduceMotion") private var pause = false
    @Environment(\.accessibilityReduceMotion) private var systemPause
    @State private var gallery = false

    var body: some View {
        AstraSettingRow(title: "Pause orbits", detail: systemPause ? "Reduce Motion is on in macOS." : nil) {
            Toggle("Pause orbits", isOn: Binding(get: { systemPause || pause }, set: { pause = $0 }))
                .toggleStyle(.switch).labelsHidden().disabled(systemPause)
                .accessibilityIdentifier("settings-graph-pause")
        }
        AstraSettingRow(title: "Camera", detail: "Center the graph and restore the original view.") {
            Button("Reset camera") { workspace.recenter() }
                .accessibilityIdentifier("settings-graph-reset")
        }
        DisclosureGroup("Camera controls") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Drag to rotate and tilt. Shift-drag to pan. Scroll or pinch to zoom.")
                Text("Use the arrow keys to select agents and Return to open one. Hold Option while using the arrows to rotate and tilt.")
                Text("Press + or − to zoom. Press R or double-click empty space to reset.")
            }.padding(.top, 12).frame(maxWidth: .infinity, alignment: .leading)
        }
        Divider()
        DisclosureGroup("Space gallery", isExpanded: $gallery) {
            if gallery {
                OrbitGallery(index: 0, model: workspace.store.snapshot.map { GraphModel($0) }, showsGrid: true)
                    .frame(minHeight: 382).padding(.top, 12)
            }
        }.accessibilityIdentifier("settings-graph-gallery")
    }
}
