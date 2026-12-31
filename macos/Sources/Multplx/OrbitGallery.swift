import SwiftUI

/// Each step switches to a new projection of the original mesh.
struct OrbitPose {
    private(set) var index: Int
    private(set) var angle = 0
    var showsGrid: Bool
    private var dragStart: Int?

    init(index: Int, showsGrid: Bool = false) {
        self.index = OrbitCatalog.names.indices.contains(index) ? index : 0
        self.showsGrid = showsGrid
    }

    mutating func show(_ index: Int) {
        let count = OrbitCatalog.names.count
        self.index = (index % count + count) % count
        angle = 0
        showsGrid = false
        dragStart = nil
    }

    mutating func turn(to step: Int) {
        let range = OrbitCatalog.views(for: index)
        angle = min(range.upperBound, max(range.lowerBound, step))
    }

    mutating func drag(_ distance: CGFloat) {
        if dragStart == nil { dragStart = angle }
        turn(to: (dragStart ?? 0) + Int((distance / 17).rounded()))
    }

    mutating func endDrag() { dragStart = nil }
}

struct OrbitGallery: View {
    let model: GraphModel?
    private let width: CGFloat
    @State private var pose: OrbitPose
    @FocusState private var focused: Bool

    init(index: Int, model: GraphModel? = nil, showsGrid: Bool = false, availableWidth: CGFloat = 362) {
        self.model = model
        width = min(362, max(270, availableWidth))
        _pose = State(initialValue: OrbitPose(index: index, showsGrid: showsGrid))
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(pose.showsGrid ? "Space gallery" : OrbitCatalog.name(index: pose.index))
                    .font(.astra(.headline)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if !pose.showsGrid {
                    Text("\(pose.index + 1) of \(OrbitCatalog.names.count)")
                        .font(.astra(.caption)).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                }
            }
            if pose.showsGrid {
                grid
            } else {
                turntable
                controls
            }
        }
        .padding(16)
        .font(.astra(.body))
        .frame(width: width, height: 382)
        .background(Color(white: 0.064), in: RoundedRectangle(cornerRadius: 14))
        .environment(\.colorScheme, .dark)
    }

    private var grid: some View {
        AstraScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 5)]) {
                ForEach(OrbitCatalog.names.indices, id: \.self) { index in
                    Button {
                        pose.show(index)
                    } label: {
                        OrbitAvatar(index: index, size: 44)
                            .contentShape(Rectangle())
                    }
                    .astraButtonStyle(.plain)
                    .accessibilityLabel(OrbitCatalog.name(index: index))
                    .help(OrbitCatalog.name(index: index))
                }
            }
        }
    }

    private var turntable: some View {
        VStack(spacing: 6) {
            if pose.index == 0 {
                if let image = OrbitCatalog.horizonLarge {
                    Image(nsImage: image).renderingMode(.original).resizable().interpolation(.high)
                        .scaledToFit().frame(maxWidth: 330, maxHeight: 220)
                        .rotationEffect(.radians(-0.235))
                        .accessibilityHidden(true)
                } else {
                    OrbitAvatar(index: 0, size: 218)
                }
            } else {
                rotationControls
            }
            let users = model?.nodes.filter { model?.orbitIndices[$0.id] == pose.index }.map(\.title).joined(separator: ", ") ?? ""
            Text(users).font(.astra(.caption)).lineLimit(1).help(users)
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private var rotationControls: some View {
        ZStack { OrbitAvatar(index: pose.index, size: 188, angle: pose.angle) }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { pose.drag($0.translation.width) }
                .onEnded { _ in pose.endDrag() })
            .astraKeyboardFocus()
            .focusable().astraKeyboardFocus()
            .focused($focused)
            .onAppear { focused = true }
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home]) { press in
                let step = press.key == .rightArrow || press.key == .upArrow ? 1 : -1
                pose.turn(to: press.key == .home ? 0 : pose.angle + step)
                return .handled
            }
            .accessibilityElement(children: .ignore)
            .help("Drag or use arrow keys to turn. Home faces front.")
            .accessibilityHint("Use arrow keys to turn. Home faces front.")
            .accessibilityLabel("Rotate \(OrbitCatalog.name(index: pose.index))")
            .accessibilityValue("\(pose.angle * 12) degrees")
            .accessibilityAdjustableAction { direction in
                pose.turn(to: pose.angle + (direction == .increment ? 1 : -1))
            }

        HStack(spacing: 16) {
            AstraIconButton("Turn left", icon: "chevron-left") { pose.turn(to: pose.angle - 1) }
                .disabled(pose.angle == OrbitCatalog.angles.lowerBound)
            Button("Front") { pose.turn(to: 0) }.buttonStyle(AstraButtonStyle())
            AstraIconButton("Turn right", icon: "chevron-right") { pose.turn(to: pose.angle + 1) }
                .disabled(pose.angle == OrbitCatalog.angles.upperBound)
        }
    }

    private var controls: some View {
        HStack {
            AstraIconButton("Gallery", icon: "layout-grid") { pose.showsGrid = true }
            Spacer()
            Button("Previous") { pose.show(pose.index - 1) }
            Button("Next") { pose.show(pose.index + 1) }
        }
        .buttonStyle(AstraButtonStyle())
    }
}
