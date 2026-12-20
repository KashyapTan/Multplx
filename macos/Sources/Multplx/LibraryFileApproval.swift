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
            Text(verbatim: path).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if item.envFileExternal != false {
                Button(approved ? "Revoke file access" : "Choose file to allow access…") {
                    if approved { _ = model.approveFile(for: item, path: nil) }
                    else { choose() }
                }.disabled(panel != nil)
                    .accessibilityIdentifier("library-file-picker-" + item.name)
                    .help("Select the exact file shown above for \(item.name)")
                if mismatch { Text("Choose the file at the displayed path or correct the server settings and rescan.") }
            } else {
                Toggle("Allow \(item.name) to use this file", isOn: Binding(
                    get: { approved },
                    set: { _ = model.approveFile(for: item, path: $0 ? path : nil) }
                )).toggleStyle(.checkbox).fixedSize(horizontal: false, vertical: true)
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
        picker.message = "Select \(path) to share its variables with \(item.name)."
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
