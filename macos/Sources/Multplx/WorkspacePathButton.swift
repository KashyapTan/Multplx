import SwiftUI

/// Keep long folder names out of workspace layouts and copy their original spelling.
struct WorkspacePathButton: View {
    let path: String
    var actionLabel = "Copy path"
    var pasteboard: NSPasteboard = .general
    @State private var copied: UUID?

    private var label: String { copied == nil ? actionLabel : "Path copied" }

    var body: some View {
        Button {
            pasteboard.clearContents()
            copied = pasteboard.setString(path, forType: .string) ? UUID() : nil
        } label: {
            AstraIcon(copied == nil ? "copy" : "check", size: 14)
                .foregroundStyle(copied == nil ? AstraStyle.muted : AstraStyle.text)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("copy-path")
        .disabled(path.isEmpty)
        .onChange(of: path) { _, _ in copied = nil }
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            copied = nil
        }
    }
}
