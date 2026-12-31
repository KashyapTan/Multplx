import ScrollChrome
import SwiftUI
import Testing
@testable import Multplx

extension HostedView {
    /// Press a real trigger in this fixture, then inspect only its own
    /// popover. Never allow a same-named button in the parent to satisfy it.
    func selectAstraMenu(_ identifier: String, option: String) async throws {
        func trigger() -> HostedWidgetElement? {
            widgetElements().first { $0.id == identifier && $0.role == .button && $0.isEnabled }
        }
        try await wait(for: "menu trigger " + identifier) { trigger() != nil }
        try #require(trigger()).press()
        try await wait(for: "enabled menu row " + option) { menuRow(option) != nil }
        let button = try #require(menuRow(option))
        try #require(button.accessibilityPerformPress?() == true)
        try await wait(for: "menu dismissal") { AstraModalMonitor.activePopover(in: window) == nil }
    }

    private func menuRow(_ title: String) -> AnyObject? {
        guard let popup = AstraModalMonitor.activePopover(in: window), let root = popup.contentView else { return nil }
        popup.alphaValue = 0
        popup.ignoresMouseEvents = true
        root.layoutSubtreeIfNeeded()
        var seen: Set<ObjectIdentifier> = []
        func find(_ nodes: [Any]) -> AnyObject? {
            for case let node as AnyObject in nodes where seen.insert(ObjectIdentifier(node)).inserted {
                if node.accessibilityRole?() == .button, node.accessibilityLabel?() == title,
                   node.isAccessibilityEnabled?() == true { return node }
                if let hit = find(node.accessibilityChildren?() ?? []) { return hit }
            }
            return nil
        }
        return find(root.accessibilityChildrenInNavigationOrder() ?? []) ?? find([root])
    }
}

@Suite(.serialized) @MainActor
struct AstraMenuTests {
    private func key(_ code: UInt16, in window: NSWindow, text: String = "",
                     modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                     timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: text,
                                     charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    @Test func navigationNeverCommitsOnFocusOrCancel() throws {
        var calls = 0
        let items: [AstraMenuItem] = [.header("Filter"), .init("All") { calls += 1 },
                                      .separator, .init("Locked", enabled: false) { calls += 1 },
                                      .init("Questions", selected: true) { calls += 1 },
                                      .init("Updates") { calls += 1 }]
        let host = HostedView(Color.clear)
        defer { host.close() }
        var navigation = AstraMenuNavigation(items, keyboard: false)
        #expect(navigation.index == 4)
        #expect(navigation.keyboardHighlight == nil)
        func press(_ code: UInt16, _ text: String = "") throws -> AstraMenuNavigation.Result {
            navigation.handle(try key(code, in: host.window, text: text), items: items)
        }
        #expect(try press(126) == .handled)
        #expect(navigation.index == 1)
        #expect(navigation.keyboardHighlight == 1)
        #expect(try press(126) == .handled)
        #expect(navigation.index == 5)
        #expect(try press(125) == .handled)
        #expect(navigation.index == 1)
        #expect(try press(12, "q") == .handled)
        #expect(navigation.index == 4)
        #expect(try press(53) == .dismiss)
        #expect(try press(36) == .choose(4))
        navigation.hovered = 5
        #expect(navigation.highlight == 5)
        #expect(navigation.keyboardHighlight == nil)
        #expect(try press(36) == .choose(5))
        #expect(navigation.keyboardHighlight == 5)
        navigation.hovered = 1
        navigation.hovered = nil
        #expect(navigation.keyboardHighlight == nil)
        #expect(try press(12, "q") == .handled)
        #expect(navigation.keyboardHighlight == 4)
        #expect(calls == 0)
    }

    @Test func placementPrefersTheAvailableSideOfTheDisplay() {
        let visible = CGRect(x: -800, y: 40, width: 800, height: 560)
        let high = AstraMenuPlacement(anchor: CGRect(x: -300, y: 540, width: 124, height: 32), visible: visible)
        let low = AstraMenuPlacement(anchor: CGRect(x: -300, y: 48, width: 124, height: 32), visible: visible)
        let middle = AstraMenuPlacement(anchor: CGRect(x: -300, y: 300, width: 124, height: 32), visible: visible)
        #expect(high.edge == .top && low.edge == .bottom)
        #expect(middle.height <= 268 && middle.height > 140)
    }

    @Test func wrapsSmallMenusAndBoundsLargeLists() {
        let placement = AstraMenuPlacement()
        let long = AstraMenuItem("Lead · " + String(repeating: "example-team-", count: 6)) {}
        let content = AstraMenuDimensions([.header("Review your draft before sending."), long], placement: placement)
        #expect(!content.scroll)
        #expect(content.width <= placement.width)
        let many = AstraMenuDimensions(Array(repeating: long, count: 12), placement: placement)
        #expect(many.scroll)
        #expect(many.width <= placement.width)
    }

    @Test func keyboardDoesNotClickThroughOrChangeTheFilterOnCancel() async throws {
        var commits = [InboxCategory]()
        var coveredClicks = 0
        let selection = Binding<InboxCategory>(get: { commits.last ?? .all }, set: { commits.append($0) })
        let control = AstraPicker("Inbox category", selection: selection,
                                  options: InboxCategory.allCases.map { AstraChoice($0, $0.title) })
            .accessibilityIdentifier("category")
        let view = HostedView(Color.gray.contentShape(Rectangle()).onTapGesture { coveredClicks += 1 }
            .overlay { control }.environment(\.accessibilityEnabled, true), width: 400, height: 300)
        defer { view.close() }
        func open() async throws {
            try await view.wait(for: "Inbox category") {
                view.widgetElements().contains { $0.id == "category" && $0.isEnabled }
            }
            let trigger = try #require(view.widgetElements().first { $0.id == "category" })
            #expect(trigger.label == "Inbox category" && trigger.value == "All events")
            try trigger.press()
            try await view.wait(for: "custom category panel") {
                guard let popup = AstraModalMonitor.activePopover(in: view.window) else { return false }
                popup.alphaValue = 0
                popup.ignoresMouseEvents = true
                return true
            }
        }
        func dismissed() async throws {
            try await view.wait(for: "closed category panel") { !AstraModalMonitor.hasPopover(in: view.window) }
        }
        try await open()
        #expect(AstraModalMonitor.route(try key(125, in: view.window)))
        #expect(AstraModalMonitor.route(try key(53, in: view.window)))
        try await dismissed()
        #expect(commits.isEmpty)
        try await open()
        try view.clickMessage(CGPoint(x: 10, y: 20))
        try await dismissed()
        #expect(coveredClicks == 0 && commits.isEmpty)
        try await open()
        #expect(AstraModalMonitor.route(try key(125, in: view.window)))
        #expect(AstraModalMonitor.route(try key(36, in: view.window)))
        try await dismissed()
        #expect(commits == [.question])
    }
}
