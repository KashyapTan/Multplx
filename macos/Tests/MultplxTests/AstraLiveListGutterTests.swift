import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

@MainActor
struct AstraLiveListGutterTests {
    @MainActor private final class Items: ObservableObject {
        @Published var count = 2
        @Published var anchor: Int?
        var inspected = [Int]()
    }

    private struct Results: View {
        @ObservedObject var items: Items

        var body: some View {
            AstraScrollView(gutter: .reserved) {
                LazyVStack(spacing: 0) {
                    ForEach(0..<items.count, id: \.self) { index in
                        HStack {
                            Text("Item \(index)").lineLimit(1)
                            Spacer(minLength: 4)
                            Button("Inspect") { items.inspected.append(index) }
                                .buttonStyle(AstraButtonStyle())
                                .accessibilityIdentifier("inspect-\(index)")
                        }
                        .frame(height: 40)
                    }
                }
                .scrollTargetLayout()
                .padding(.trailing, 4)
            }
            .scrollPosition(id: $items.anchor)
        }
    }

    @Test(arguments: [CGFloat(230), 680])
    func liveResultsKeepTheirTrailingActionsOutsideTheScrollTrack(width: CGFloat) async throws {
        let items = Items()
        let view = HostedView(Results(items: items).environment(\.accessibilityEnabled, true),
                              width: width, height: 160)
        defer { view.close() }
        let scroll = try #require(view.views(NSScrollView.self).first)
        func firstButton() -> CGRect? {
            guard let frame = view.widgetElements().first(where: { $0.id == "inspect-0" && $0.isEnabled })?.frame
            else { return nil }
            return view.host.convert(view.window.convertFromScreen(frame), from: nil)
        }
        var initial: CGRect?
        for (step, count) in [2, 60, 1].enumerated() {
            items.count = count
            try await view.wait(for: "live item count \(count)") {
                view.host.layoutSubtreeIfNeeded()
                guard let bar = scroll.verticalScroller as? AstraScroller else { return false }
                return bar.isHidden == (count < 4) && firstButton() != nil
            }
            let button = try #require(firstButton())
            if let initial {
                #expect(abs(button.minX - initial.minX) < 1)
                #expect(abs(button.maxX - initial.maxX) < 1)
            } else {
                initial = button
            }
            let clip = scroll.contentView.convert(scroll.contentView.bounds, to: view.host)
            #expect(clip.contains(button))
            try view.click(CGPoint(x: button.midX, y: button.midY))
            try await view.wait(for: "action at a fixed location") { items.inspected.count == step + 1 }
            #expect(items.inspected.allSatisfy { $0 == 0 })
        }
    }

    @Test func deepLinkSurvivesGrowthAndNarrowResize() async throws {
        let items = Items()
        items.count = 60
        let view = HostedView(Results(items: items).environment(\.accessibilityEnabled, true),
                              width: 680, height: 160)
        defer { view.close() }
        let scroll = try #require(view.views(NSScrollView.self).first)
        try await view.wait(for: "initial live results") {
            view.host.layoutSubtreeIfNeeded()
            return scroll.verticalScroller is AstraScroller && scroll.contentView.bounds.minY == 0
        }
        let target = 36
        func visibleTarget() -> CGRect? {
            guard scroll.contentView.bounds.minY > 0,
                  let control = view.widgetElements().first(where: { $0.id == "inspect-\(target)" && $0.isEnabled }),
                  let frame = control.frame else { return nil }
            let button = view.host.convert(view.window.convertFromScreen(frame), from: nil)
            let clip = scroll.contentView.convert(scroll.contentView.bounds, to: view.host)
            return !button.isEmpty && clip.contains(button) ? button : nil
        }
        items.anchor = target
        try await view.wait(for: "nonzero scroll target") { visibleTarget() != nil }
        let position = try #require(items.anchor)
        try #require(position > 0)
        let initial = try #require(visibleTarget())
        let priorHeight = try #require(scroll.documentView).frame.height
        items.count = 80
        try await view.wait(for: "more live results while scrolled") {
            view.host.layoutSubtreeIfNeeded()
            return (scroll.documentView?.frame.height ?? 0) > priorHeight && visibleTarget() != nil
        }
        let updated = try #require(visibleTarget())
        #expect(abs(updated.minX - initial.minX) < 1)
        #expect(abs(updated.minY - initial.minY) < 1)
        #expect(items.anchor == position)

        view.window.setContentSize(CGSize(width: 230, height: 160))
        try await view.wait(for: "narrow viewport at the same item") {
            view.host.layoutSubtreeIfNeeded()
            return scroll.bounds.width <= 230 && visibleTarget() != nil
        }
        let narrow = try #require(visibleTarget())
        #expect(items.anchor == position)
        #expect(abs(narrow.minY - initial.minY) < 1)
        #expect(view.views(NSScrollView.self).first === scroll)
        try view.click(CGPoint(x: narrow.midX, y: narrow.midY))
        try await view.wait(for: "target action after refresh and resize") { items.inspected == [target] }
    }
}
