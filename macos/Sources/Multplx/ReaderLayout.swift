import SwiftUI

/// Capture the workspace outside its zoom transform. Readers opened from a
/// second sheet use the same content area, without shrinking a second time.
struct ReaderLayout: Sendable, Equatable {
    let size: CGSize
    let scale: CGFloat

    init(viewport: CGSize, scale: CGFloat) {
        size = CGSize(width: floor(viewport.width * 0.86), height: floor(viewport.height * 0.88))
        // Reserve room for the fixed controls on short displays.
        self.scale = min(scale, max(0.8, min(size.width / 620, size.height / 420)))
    }
}

private enum ReaderLayoutKey: EnvironmentKey {
    static let defaultValue: ReaderLayout? = nil
}

extension EnvironmentValues {
    var readerLayout: ReaderLayout? {
        get { self[ReaderLayoutKey.self] }
        set { self[ReaderLayoutKey.self] = newValue }
    }
}

private struct ReaderViewport: ViewModifier {
    let scale: CGFloat
    @State private var size: CGSize?

    func body(content: Content) -> some View {
        content
            .environment(\.readerLayout, size.map { ReaderLayout(viewport: $0, scale: scale) })
            .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport in
                if viewport.width > 0 && viewport.height > 0 { size = viewport }
            }
    }
}

private struct ReaderFrame: ViewModifier {
    @Environment(\.readerLayout) private var layout

    func body(content: Content) -> some View {
        content
            .workspaceScale(layout?.scale ?? 1)
            .frame(width: layout?.size.width, height: layout?.size.height)
    }
}

extension View {
    func readerViewport(scale: CGFloat) -> some View { modifier(ReaderViewport(scale: scale)) }
    func readerFrame() -> some View { modifier(ReaderFrame()) }
}
