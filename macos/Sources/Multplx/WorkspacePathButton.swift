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
    @State private var presentedPath: String?

    private struct Feedback: Equatable {
        let id = UUID()
        let success: Bool
    }

    private var copyLabel: String {
        actionLabel.contains("/") ? "Copy path" : actionLabel
    }

    private var inspectionLabel: String {
        guard copyLabel.hasPrefix("Copy ") else { return "Show path" }
        return "Show " + copyLabel.dropFirst("Copy ".count)
    }

    private var label: String {
        if let feedback { return feedback.success ? "Path copied" : "Couldn’t copy path" }
        return copyLabel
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
                .accessibilityAction(named: Text(verbatim: inspectionLabel)) { reviewing = true }
                .accessibilityValue(Text(verbatim: showsReviewButton || !reviewing ? "" : visiblePath(presentedPath)))
                .onHover { if hovered != $0 { hovered = $0 } }
                .onKeyPress(.downArrow, phases: .down) { press in
                    guard enabled, !path.isEmpty,
                          press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty
                    else { return .ignored }
                    reviewing = true
                    return .handled
                }
                .contextMenu { Button("Show path") { reviewing = true } }
            if showsReviewButton {
                inspectionButton(presented: reviewing ? presentedPath : nil)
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
            inspectionDetails($presentedPath).onExitCommand { reviewing = false }
        }
        .onChange(of: Data(path.utf8)) { _, _ in
            feedback = nil
            reviewing = false
            presentedPath = nil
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

    // AppKit can omit the entire popover from a sheet’s accessibility tree.
    // Mirror only the rendered value and never carry it into a recycled row.
    private func visiblePath(_ presented: String?) -> String {
        guard let presented, presented.utf8.elementsEqual(path.utf8) else { return "" }
        return presented
    }

    func inspectionButton(presented: String?) -> some View {
        let value = visiblePath(presented)
        return AstraIconButton(inspectionLabel, icon: "eye", size: 14, selected: !value.isEmpty) { reviewing = true }
            .foregroundStyle(value.isEmpty ? AstraStyle.muted : AstraStyle.text)
            .accessibilityIdentifier("show-path")
            .accessibilityValue(Text(verbatim: value))
    }

    func inspectionDetails(_ presented: Binding<String?>) -> some View {
        details
            .onAppear { presented.wrappedValue = path }
            .onDisappear { presented.wrappedValue = nil }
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
