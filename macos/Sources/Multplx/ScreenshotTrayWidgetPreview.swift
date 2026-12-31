import SwiftUI

extension TrayEntry {
    var label: String {
        let title = kind == .text ? "Text" : "Image"
        return "\(title) from \(date.formatted(date: .abbreviated, time: .standard))"
    }
}

@MainActor
struct CopyTrayTile: View {
    let tray: CopyTray
    let item: TrayEntry
    let height: CGFloat

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button { tray.show(item) } label: {
                CopyTrayMedia(store: tray.store, item: item, preview: false)
                    .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
                    .background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Preview saved \(item.kind.rawValue)")
            .accessibilityValue(item.label)
            .help("Preview this \(item.kind.rawValue)")
            CopyTrayButton(tray: tray, item: item).padding(min(4, max(0, (height - 26) / 2)))
        }
        .astraButtonStyle(.plain)
    }
}

@MainActor
private struct CopyTrayButton: View {
    let tray: CopyTray
    let item: TrayEntry

    var body: some View {
        let copied = tray.copied == item.id
        Button {
            tray.copy(item)
        } label: {
            WidgetSymbol(copied ? .save : .copy, label: copied ? "Copied" : "Copy full \(item.kind.rawValue)")
                .frame(width: 26, height: 26)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .disabled(!tray.canCopy)
        .accessibilityLabel("Copy full \(item.kind.rawValue) to the clipboard")
        .accessibilityValue(copied ? "Copied \(item.label)" : item.label)
        .help(copied ? "Copied to the clipboard" : "Copy full \(item.kind.rawValue) to the clipboard")
    }
}

@MainActor
struct CopyTrayPreview: View {
    let tray: CopyTray
    let item: TrayEntry
    @State private var confirming = false

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(item.label).font(.astra(.headline))
                Spacer()
                CopyTrayButton(tray: tray, item: item).astraButtonStyle(.plain)
                Button(role: .destructive) { confirming = true } label: {
                    WidgetSymbol(.remove, label: "Remove from Copy Tray")
                        .frame(width: 26, height: 26).contentShape(Rectangle())
                }
                    .astraButtonStyle(.plain).disabled(tray.working)
                    .help("Remove this \(item.kind.rawValue) from Copy Tray")
                    .accessibilityLabel("Remove from Copy Tray")
                    .accessibilityValue(item.label)
                    .astraConfirmationDialog("Remove this item from Copy Tray?", isPresented: $confirming,
                                        titleVisibility: .visible) {
                        Button("Remove", role: .destructive) { tray.confirmRemoval(item) }
                        Button("Cancel", role: .cancel) {}
                    }
                AstraIconButton("Close Copy Tray preview", icon: "x") { tray.preview = nil }
                    .keyboardShortcut(.cancelAction)
            }
            CopyTrayMedia(store: tray.store, item: item, preview: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .astraButtonStyle(.bordered)
        .font(.astra(.body))
        .padding(16)
        .frame(minWidth: 480, idealWidth: 760, minHeight: 300, idealHeight: 540)
        .copyTrayProblem(tray, inPreview: true)
        .astraModalClose { tray.preview = nil }
    }
}

private struct CopyTrayMedia: View {
    let store: CopyTrayStore
    let item: TrayEntry
    let preview: Bool
    @State private var content: TrayDisplay?
    @State private var failed = false
    @State private var zoomed = false

    var body: some View {
        Group {
            switch content {
            case .image(let picture):
                if preview {
                    VStack(alignment: .trailing, spacing: 8) {
                        GeometryReader { proxy in
                            AstraScrollView([.horizontal, .vertical]) {
                                Image(picture, scale: 1, label: Text(item.label)).resizable().scaledToFit()
                                    .frame(width: proxy.size.width * (zoomed ? 2 : 1),
                                           height: proxy.size.height * (zoomed ? 2 : 1))
                            }
                        }
                        Button(zoomed ? "Fit" : "Zoom in") { zoomed.toggle() }
                            .help(zoomed ? "Fit the image to the preview" : "Zoom in on the image")
                            .accessibilityLabel(zoomed ? "Fit image to preview" : "Zoom in on image")
                    }
                } else {
                    Image(decorative: picture, scale: 1).resizable().scaledToFit()
                }
            case .text(let text):
                if preview {
                    AstraScrollView {
                        Text(verbatim: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                } else {
                    Text(verbatim: text).font(.astra(.callout)).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.leading, 8).padding(.vertical, 7).padding(.trailing, 33)
                }
            case nil:
                if failed {
                    AstraLabel("Unavailable", icon: "triangle-alert").font(.astra(.caption))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .task(id: item) {
            do {
                let loaded = try await store.display(item, preview: preview)
                if !Task.isCancelled { content = loaded }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onDisappear { content = nil }
    }
}

extension View {
    @MainActor func copyTrayProblem(_ tray: CopyTray, inPreview: Bool) -> some View {
        alert("Copy Tray", isPresented: Binding(
            get: { tray.problem != nil && (tray.preview != nil) == inPreview },
            set: { if !$0 { tray.problem = nil } }
        )) { Button("OK") {} } message: { Text(tray.problem ?? "") }
    }
}
