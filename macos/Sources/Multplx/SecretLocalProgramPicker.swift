import SwiftUI

/// A native file choice only prepares the review. It never starts a program.
@MainActor
struct SecretLocalProgramPicker: View {
    let anchor: NSView
    let onChoose: @MainActor () -> Void
    let onSelect: @MainActor (SecretLocalProgram) -> Void
    @State private var panel: NSOpenPanel?
    @State private var checking: Task<Void, Never>?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Choose trusted program…", action: choose)
                .accessibilityIdentifier("secret-local-program-picker")
                .disabled(panel != nil || checking != nil)
            if checking != nil {
                Text("Checking program…")
            } else if failed {
                Text("Choose a native executable you own, with its original signed name and a simple ASCII path. Avoid links and shared writable folders.")
            } else {
                Text("Choose a standalone program that reads standard input as data. Never choose a shell, interpreter or launcher.")
            }
        }
        .onDisappear {
            let previous = panel
            panel = nil
            previous?.cancel(nil)
            checking?.cancel()
            checking = nil
        }
    }

    private func choose() {
        guard panel == nil, checking == nil, let window = anchor.window,
              window.isVisible, window.attachedSheet == nil else { return }
        onChoose()
        failed = false
        let picker = NSOpenPanel()
        picker.title = "Choose a trusted program"
        picker.prompt = "Review"
        picker.message = "The program can read, keep or forward this secret. Review its exact location and build before allowing access."
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.canCreateDirectories = false
        picker.resolvesAliases = false
        panel = picker
        picker.beginSheetModal(for: window) { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, let url = picker.url else { return }
            checking = Task {
                let program = await Self.inspect(url)
                guard !Task.isCancelled else { return }
                checking = nil
                guard let program else { failed = true; return }
                onSelect(program)
            }
        }
    }

    nonisolated private static func inspect(_ url: URL) async -> SecretLocalProgram? {
        SecretLocalProgram(selected: url)
    }
}
