import SwiftUI

/// Inspection never changes the clipboard. Keep the exact source separate from the row label.
struct WorkspacePathButton: View {
    let path: String
    var actionLabel = "Copy path"
    var pasteboard: NSPasteboard = .general
    var showsReviewButton = false

    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false
    @State private var reviewing = false
    @State private var feedback: Feedback?

    private struct Feedback: Equatable {
        let id = UUID()
        let success: Bool
    }

    private var label: String {
        if let feedback { return feedback.success ? "Path copied" : "Couldn’t copy path" }
        return actionLabel.contains("/") ? "Copy path" : actionLabel
    }

    private var icon: String {
        guard let feedback else { return "copy" }
        return feedback.success ? "check" : "circle-alert"
    }

    var body: some View {
        HStack(spacing: 0) {
            AstraIconButton(label, icon: icon, size: 14, help: help(hovered: hovered), action: copy)
                .foregroundStyle(feedback == nil ? AstraStyle.muted : AstraStyle.text)
                .accessibilityIdentifier("copy-path")
                .accessibilityHint("Press Down Arrow to inspect the path")
                .accessibilityAction(named: "Show path") { reviewing = true }
                .onHover { hovered = $0 }
                .onKeyPress(.downArrow, phases: .down) { press in
                    guard enabled, !path.isEmpty,
                          press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty
                    else { return .ignored }
                    reviewing = true
                    return .handled
                }
                .contextMenu { Button("Show path") { reviewing = true } }
            if showsReviewButton {
                AstraIconButton("Show path", icon: "eye", size: 14, selected: reviewing) { reviewing = true }
                    .foregroundStyle(reviewing ? AstraStyle.text : AstraStyle.muted)
                    .accessibilityIdentifier("show-path")
            }
        }
        .fixedSize()
        .background(showsReviewButton ? AstraStyle.hover : .clear, in: RoundedRectangle(cornerRadius: 10))
        .disabled(path.isEmpty)
        .background {
            if reviewing {
                AstraInfoDismissal { reviewing = false }.allowsHitTesting(false)
            }
        }
        .popover(isPresented: $reviewing) {
            details.onExitCommand { reviewing = false }
        }
        .onChange(of: Data(path.utf8)) { _, _ in
            feedback = nil
            reviewing = false
        }
        .task(id: feedback) {
            guard feedback != nil else { return }
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            feedback = nil
        }
    }

    func help(hovered: Bool) -> String {
        hovered && !path.isEmpty && feedback == nil ? label + "\n" + path : label
    }

    var details: some View {
        AstraInfoButton("Full path") {
            Text(verbatim: path)
                .font(.system(.callout, design: .monospaced))
                .accessibilityIdentifier("path-details")
        }.information
    }

    private func copy() {
        guard enabled, !path.isEmpty else { return }
        pasteboard.clearContents()
        feedback = Feedback(success: pasteboard.setString(path, forType: .string))
    }
}
