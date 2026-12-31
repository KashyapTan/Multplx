import SwiftUI

/// External bindings require the user to choose the exact reviewed file.
/// Only a path goes to the host. Never preview the file's contents here.
struct LibraryFileApproval: View {
    let item: LibraryItem
    let path: String
    let model: LibraryModel
    @State private var panel: NSOpenPanel?
    @State private var mismatch = false
    private var approved: Bool { model.fileApprovals.contains(item.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Each launch shares every variable in this file with \(item.name). Review again if the file changes.")
            HStack(spacing: 6) {
                Text("Environment file")
                WorkspacePathButton(path: path, actionLabel: "Copy environment file path", showsReviewButton: true)
            }
            if item.envFileExternal != false {
                Button(approved ? "Revoke file access" : "Choose file to allow access…") {
                    if approved { _ = model.approveFile(for: item, path: nil) }
                    else { choose() }
                }.disabled(panel != nil)
                    .accessibilityIdentifier("library-file-picker-" + item.name)
                    .help("Inspect the path and select that exact file for \(item.name)")
                if mismatch { Text("Inspect the path and choose that file, or correct the server settings and rescan.") }
            } else {
                Toggle("Allow \(item.name) to use this file", isOn: Binding(
                    get: { approved },
                    set: { _ = model.approveFile(for: item, path: $0 ? path : nil) }
                )).toggleStyle(.checkbox).astraControlHover().fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("library-file-" + item.name)
            }
        }
        .onDisappear {
            let previous = panel
            panel = nil
            previous?.cancel(nil)
        }
    }

    private func choose() {
        guard panel == nil else { return }
        let picker = NSOpenPanel()
        picker.title = "Allow environment file access"
        picker.prompt = "Allow"
        picker.message = "Select the reviewed file to share its variables with \(item.name)."
        picker.showsHiddenFiles = true
        picker.canCreateDirectories = false
        picker.resolvesAliases = false
        panel = picker
        picker.begin { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, let url = picker.url else { return }
            mismatch = !model.approveFile(for: item, path: url.path)
        }
    }
}
