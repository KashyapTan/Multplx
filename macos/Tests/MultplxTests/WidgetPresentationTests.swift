import Foundation
import Testing
import UserNotifications
@testable import Multplx

@MainActor
struct WidgetPresentationTests {
    private func item(_ id: String = "clock", enabled: Bool = true, version: UInt64 = 2,
                      surfaces: [String] = ["widget", "sidebar", "chat", "composer", "inspector", "workspace", "window"],
                      placements: [String] = ["widget", "sidebar"]) -> WidgetExtensionItem {
        let manifest = WidgetExtensionManifest(id: id, name: "Clock", sdkVersion: 1, surfaces: surfaces, permissions: [])
        return WidgetExtensionItem(id: id, revision: 4, generation: 2, enabled: enabled,
                                   state: enabled ? "active" : "disabled",
                                   active: WidgetExtensionRelease(version: version, manifest: manifest),
                                   candidate: nil, previous: nil, error: nil, grants: [], placements: placements)
    }

    @Test func placementsPreserveBoardAndOnlyToggleTheirOwnSlot() {
        let original = item()
        #expect(WidgetPlacement.sidebar.change(to: original) == ["widget"])
        #expect(WidgetPlacement.chat.change(to: original) == ["widget", "sidebar", "chat"])
        #expect(WidgetPlacement.composer.change(to: original) == ["widget", "sidebar", "composer"])
        #expect(WidgetPlacement.workspace.change(to: original) == ["widget", "sidebar", "workspace"])
        #expect(WidgetPlacement.inspector.change(to: item(placements: ["inspector"])) == nil)
        #expect(WidgetPlacement.chat.change(to: item(surfaces: ["widget"])) == nil)
        #expect(WidgetPlacement.window.change(to: original) == nil)
        #expect(WidgetPlacement.sidebar.change(to: item(enabled: false)) == nil)
        #expect(WidgetPlacement.allCases.filter(\.opensImmediately) == [.inspector, .workspace, .window])
    }

    @Test func restoredWindowRequiresSameHomeSessionAndLiveEnabledRegistration() throws {
        let route = WidgetDestination(home: "a", session: "s1", id: "clock", placement: .window)
        let encoded = try JSONEncoder().encode(route)
        let restored = try JSONDecoder().decode(WidgetDestination.self, from: encoded)
        #expect(restored == route)
        #expect(restored.matches(home: "a", session: "s1"))
        #expect(!restored.matches(home: "b", session: "s1"))
        #expect(!restored.matches(home: "a", session: "s2"))
        #expect(!restored.matches(home: "a", session: nil))
        #expect(restored.resolve(in: [item("another")]) == nil)
        #expect(restored.resolve(in: [item(enabled: false)]) == nil)
        #expect(restored.resolve(in: [item(surfaces: ["widget"])]) == nil)
        #expect(restored.resolve(in: [item()])?.version == 2)
        let panel = WidgetDestination(home: "a", session: "s1", id: "clock", placement: .chat)
        #expect(panel.resolve(in: [item()]) == nil)
        #expect(panel.resolve(in: [item(placements: ["chat"])])?.id == "clock")
    }

    @Test func firstOpenWaitsForTheConfirmedCatalog() async {
        for placement in [WidgetPlacement.inspector, .workspace] {
            let presentation = WidgetPresentation()
            let route = WidgetDestination(home: "a", session: "s1", id: "clock", placement: placement)
            var catalog = item()
            var reads = 0
            await presentation.select(route, item: catalog, perform: { placements in
                #expect(placements == ["widget", "sidebar", placement.rawValue])
                return await withCheckedContinuation { receipt in
                    Task { @MainActor in
                        #expect(presentation.overlay == nil)
                        #expect(reads == 0)
                        catalog = item(placements: placements)
                        receipt.resume(returning: true)
                    }
                }
            }, current: {
                reads += 1
                return catalog
            }, openWindow: { _ in Issue.record("Unexpected window") })
            #expect(reads == 1)
            #expect(presentation.overlay == route)
        }
    }

    @Test func failedStaleAndSupersededPlacementReceiptsCannotPresent() async {
        let presentation = WidgetPresentation()
        let route = WidgetDestination(home: "a", session: "s1", id: "clock", placement: .workspace)
        let placed = item(placements: ["workspace"])
        var opens = 0
        await presentation.select(route, item: item(), perform: { _ in false }, current: {
            Issue.record("Read after failed receipt")
            return placed
        }, openWindow: { _ in opens += 1 })
        #expect(presentation.overlay == nil)
        let stale: [WidgetExtensionItem?] = [
            nil, item(), item("another", placements: ["workspace"]), item(version: 3, placements: ["workspace"]),
            item(enabled: false, placements: ["workspace"])
        ]
        for current in stale {
            await presentation.select(route, item: item(), perform: { _ in true },
                                      current: { current }, openWindow: { _ in opens += 1 })
            #expect(presentation.overlay == nil)
        }
        await presentation.select(route, item: item(), perform: { _ in
            presentation.dismiss()
            return true
        }, current: { placed }, openWindow: { _ in opens += 1 })
        #expect(presentation.overlay == nil)
        #expect(opens == 0)
        let window = WidgetDestination(home: "a", session: "s1", id: "clock", placement: .window)
        await presentation.select(route, item: item(), perform: { _ in
            await presentation.select(window, item: placed, perform: { _ in false },
                                      current: { placed }, openWindow: { _ in opens += 1 })
            return true
        }, current: { placed }, openWindow: { _ in opens += 1 })
        #expect(opens == 1)
        #expect(presentation.overlay == nil)
    }

    @Test func togglingAPlacementDoesNotLaunchItsPanel() async {
        let presentation = WidgetPresentation()
        for placement in [WidgetPlacement.sidebar, .chat, .composer] {
            let route = WidgetDestination(home: "a", session: "s1", id: "clock", placement: placement)
            var changed = false
            await presentation.select(route, item: item(), perform: { _ in
                changed = true
                return true
            }, current: {
                Issue.record("Toggle tried to open a panel")
                return nil
            }, openWindow: { _ in Issue.record("Unexpected window") })
            #expect(changed)
            #expect(presentation.overlay == nil)
        }
    }

    @Test func restoringOrReconnectingWindowWaitsWithoutExposingOldItems() {
        let route = WidgetDestination(home: "a", session: "s1", id: "clock", placement: .window)
        func state(_ loaded: Bool, _ items: [WidgetExtensionItem], session: String = "s1") -> WidgetWindowState {
            WidgetWindowState(destination: route, catalogLoaded: loaded, home: "a", session: session, items: items)
        }
        #expect(state(false, []) == .waiting)
        #expect(state(false, [item()]) == .waiting)
        #expect(state(false, [item()], session: "s2") == .waiting)
        #expect(state(true, [item()]) == .visible(item()))
        #expect(state(true, []) == .close)
        #expect(state(true, [item(enabled: false)]) == .close)
        #expect(state(true, [item()], session: "s2") == .close)
        #expect(WidgetWindowState(destination: nil, catalogLoaded: false, home: nil, session: nil, items: []) == .close)
    }

    @Test func onlyVisiblePlacedSlotsReceiveFiniteLogicalBounds() throws {
        let size = CGSize(width: 251.5, height: 123.25)
        let slot = try #require(WidgetSingleCanvas.slot(for: item(), on: .sidebar, size: size, visible: true))
        #expect(slot.id == "clock")
        #expect(slot.placement == "sidebar")
        #expect(slot.frame == CGRect(origin: .zero, size: size))
        #expect(WidgetSingleCanvas.slot(for: item(), on: .sidebar, size: size, visible: false) == nil)
        #expect(WidgetSingleCanvas.slot(for: item(), on: .chat, size: size, visible: true) == nil)
        for bad in [CGFloat.zero, -1, .nan, .infinity] {
            let invalid = CGSize(width: bad, height: size.height)
            #expect(WidgetSingleCanvas.slot(for: item(), on: .sidebar, size: invalid, visible: true) == nil)
        }
    }

    @Test func labelsAndProposalRoutingDisambiguateWindowsAndPopovers() {
        let clock = item()
        #expect(WidgetConversationPicker.titles([clock])["clock"] == "Clock")
        #expect(WidgetConversationPicker.titles([clock, item("backup")])["clock"] == "Clock · clock")
        let destinations: [WidgetReviewOrigin] = [.main, .window("clock"), .composer("clock"), .window("backup")]
        for placement in ["widget", "expanded"] + WidgetPlacement.allCases.map(\.rawValue) {
            let owners = destinations.filter { $0.owns(placement: placement, id: "clock") }
            #expect(owners.count == 1)
        }
        #expect(!WidgetReviewOrigin.main.owns(placement: "unknown", id: "clock"))
        #expect(!WidgetReviewOrigin.composer("clock").owns(placement: "composer", id: "backup"))
    }

    @Test func onlyDeclaredMethodsAndBoundedArgumentsReachReview() {
        #expect(WidgetReviewAction(method: "agent.send", text: "hello") == nil)
        #expect(WidgetReviewAction(method: "window.open", text: "file:///tmp/test") == nil)
        #expect(WidgetReviewAction(method: "window.open", text: nil) == .window)
        #expect(WidgetReviewAction(method: "notifications.propose", text: "") == nil)
        #expect(WidgetReviewAction(method: "notifications.propose", text: "Ready") == .notification("Ready"))
        #expect(WidgetReviewAction(method: "notifications.propose", text: String(repeating: "é", count: 513)) == nil)
        #expect(WidgetReviewAction(method: "agent.draft", text: String(repeating: "é", count: 2049)) == nil)
        #expect(WidgetReviewAction(method: "agent.draft", text: nil) == nil)
    }

    @Test func reviewedDraftCannotOverwriteEditsOrTriggerDelivery() throws {
        let drafts = ChatDrafts()
        let action = try #require(WidgetReviewAction(method: "agent.draft", text: "Review this chart"))
        drafts.draft.text = "Keep this"
        #expect(!action.insert(into: drafts))
        #expect(drafts.draft.text == "Keep this")
        drafts.draft.text = ""
        drafts.draft.deliveryID = "checking"
        #expect(!action.insert(into: drafts))
        drafts.draft.deliveryID = nil
        drafts.draft.importing = true
        #expect(!action.insert(into: drafts))
        drafts.draft.importing = false
        drafts.beginEditing(NativeQueueItem(id: "held", text: "Unsent", held: true))
        #expect(!action.insert(into: drafts))
        #expect(drafts.current.text == "Unsent")
        drafts.finishEditing("held")
        #expect(!WidgetReviewAction.window.insert(into: drafts))
        #expect(action.insert(into: drafts))
        #expect(drafts.draft.text == "Review this chart")
        #expect(drafts.deliveries.isEmpty)
        #expect(drafts.draft.deliveryID == nil)
        #expect(!action.insert(into: drafts))
    }

    @Test func notificationRequiresExistingOptInAndHasNoWidgetControlledRoute() async throws {
        let suite = "Multplx.WidgetNotificationTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var sent: [UNNotificationRequest] = []
        let delivery = Notices.Delivery(available: true, authorize: { true }, add: { sent.append($0) }, remove: { _ in })
        let notices = Notices(defaults: defaults, delivery: delivery)
        let id = UUID()
        #expect(!notices.postWidgetRequest(id: id, text: "Ready"))
        await notices.setEnabled(true)
        notices.setSoundsEnabled(false)
        #expect(!notices.postWidgetRequest(id: id, text: String(repeating: "x", count: 1025)))
        #expect(notices.postWidgetRequest(id: UUID(), text: "Expired", current: { false }))
        #expect(notices.postWidgetRequest(id: id, text: "Ready"))
        let deadline = ContinuousClock.now + .seconds(2)
        while sent.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let request = try #require(sent.first)
        #expect(sent.count == 1)
        #expect(request.identifier == "widget-" + id.uuidString)
        #expect(request.content.title == "Widget notification")
        #expect(request.content.body == "Ready")
        #expect(request.content.sound == nil)
        #expect(request.content.userInfo.isEmpty)
        await notices.setEnabled(false)
        #expect(!notices.postWidgetRequest(id: UUID(), text: "Ready"))
    }
}
