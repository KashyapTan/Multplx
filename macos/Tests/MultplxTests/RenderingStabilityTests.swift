import AppKit
import Observation
import Testing
import os
@testable import Multplx

private actor RenderingPeer: NativeHostTransport {
    var next = AgentFixture.snapshot()

    func replace(_ snapshot: NativeHostSnapshot) { next = snapshot }

    func exchange(_ data: Data, id: String,
                  observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Frame: Encodable {
            let v = 1
            let type = "snapshot"
            let id: String
            let snapshot: NativeHostSnapshot
        }
        return try JSONEncoder().encode(Frame(id: id, snapshot: next))
    }
}

private final class RenderingFocusTarget: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@Suite(.serialized) @MainActor
struct RenderingStabilityTests {
    @Test func providerAndInboxUpdatesKeepPortfolioAndStreamUpdatesKeepHeader() async throws {
        let peer = RenderingPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let store = PortfolioStore(host: host)
        var updates = 0
        store.onSnapshot = { _ in updates += 1 }
        await store.refresh()
        let initial = try #require(store.snapshot)
        let headerChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.counts
        } onChange: {
            headerChanged.withLock { $0 = true }
        }

        let first = AgentFixture.snapshot()
        var next = NativeHostSnapshot(ownerID: first.ownerID, homeID: first.homeID, cursor: first.cursor + 1,
                                      service: first.service, readOnly: false, observedAtMs: 456_000)
        next.agents = first.agents
        next.questions = first.questions
        next.evidence = first.evidence
        next.projects = first.projects
        next.providers = [NativeProviderInfo(id: "codex", state: "connected", models: ["sample"])]
        next.inboxCounts = NativeEventCounts(approvals: 3)
        await peer.replace(next)
        await store.refresh()
        #expect(host.snapshot?.cursor == 2)
        #expect(host.snapshot?.inboxCounts?.approvals == 3)
        #expect(store.snapshot?.revision == initial.revision)
        #expect(store.lastObservation == Date(timeIntervalSince1970: 456))
        #expect(updates == 1)

        next.agents[0].messages = [NativeMessage(id: "m", role: "assistant", text: "Working", status: "streaming")]
        await peer.replace(next)
        await store.refresh()
        #expect(updates == 2)
        #expect(store.snapshot?.primary?.nativeAgent?.messages.last?.text == "Working")
        #expect(store.snapshot?.orbitIndices == initial.orbitIndices)
        #expect(!headerChanged.withLock { $0 })
        next.agents.removeLast()
        await peer.replace(next)
        await store.refresh()
        #expect(headerChanged.withLock { $0 })
        #expect(store.counts?.total == 2)
        #expect(store.snapshot?.orbitIndices?.count == 3)
    }

    @Test func projectionTracksAuthorityAndRecoversAfterInvalidInput() async throws {
        let peer = RenderingPeer()
        let host = NativeHostStore(home: AgentFixture.home, transport: peer)
        let store = PortfolioStore(host: host)
        await store.refresh()
        var current = AgentFixture.snapshot()
        current.groups = [NativeProjectGroup(id: "group", name: "New group", projectIDs: ["shop"])]
        await peer.replace(current)
        await store.refresh()
        #expect(store.snapshot?.projects.first?.groupNames == ["New group"])
        current.questions = []
        current.evidence = []
        await peer.replace(current)
        await store.refresh()
        let valid = try #require(store.snapshot)
        #expect(valid.attention.isEmpty && valid.artifacts.isEmpty)
        var invalid = current
        invalid.projects.append(current.projects[0])
        await peer.replace(invalid)
        await store.refresh()
        #expect(store.error != nil)
        #expect(!store.hasLiveProjection)
        #expect(store.snapshot?.revision == valid.revision)
        await peer.replace(current)
        await store.refresh()
        #expect(store.error == nil)
        #expect(store.hasLiveProjection)
        await peer.replace(AgentFixture.snapshot(generation: 3, readOnly: true))
        await store.refresh()
        #expect(store.snapshot?.freshness.partial == true)
        #expect(store.snapshot?.tasks.first { $0.title == "Details" }?.nativeTarget?.generation == 3)
        #expect(store.snapshot?.attention.isEmpty == true)
    }

    @Test func pointerFocusCleanupCannotUndoNewFocusOrRepeatOnReattachment() async throws {
        _ = NSApplication.shared
        let panel = StatusPopupWindow()
        defer { panel.close() }
        let root = RenderingFocusTarget()
        let control = RenderingFocusTarget()
        panel.contentView = root
        root.addSubview(control)
        try #require(panel.makeFirstResponder(root))
        let anchor = AstraPresentationFocus.Anchor()
        anchor.activation = .leftMouseUp
        root.addSubview(anchor)
        try #require(panel.makeFirstResponder(control))
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(panel.firstResponder === control)
        anchor.removeFromSuperview()
        root.addSubview(anchor)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(panel.firstResponder === control)
    }

    @Test func duplicateStringRowsKeepTheirIdentityAcrossInsertions() {
        let original = AstraStringItem.rows(["Recurring", "Other", "Recurring"])
        let next = AstraStringItem.rows(["Other", "Recurring", "New", "Recurring"])
        #expect(Set(next).count == 4)
        #expect(original[0].id == next[1].id)
        #expect(original[1].id == next[0].id)
        #expect(original[2].id == next[3].id)
    }

    @Test func failedSkillsRefreshKeepsSearchAndRowsWithoutWriteAuthority() async throws {
        let catalog = """
        {"skills":[{"id":"a","name":"Sample","source":"global","description":"Check","enabled":true,
        "available":true,"reason":"","path":"sample","aliases":[],"providers":[],"nativeProviders":[]}],
        "warnings":[],"notice":""}
        """
        let peer = ExtensionSettingsPeer([.catalog(catalog), .rejected, .catalog(catalog)])
        let host = await peer.connect()
        let model = SkillsSettingsModel()
        await model.refresh(host: host)
        let expected = try #require(model.target)
        model.search = "sample"
        await model.refresh(host: host)
        #expect(model.target == nil)
        #expect(model.error?.contains("last skills list") == true)
        #expect(model.visible.map(\.id) == ["a"])
        await model.refresh(host: host)
        #expect(model.target == expected)
        #expect(model.error == nil)
        #expect(model.search == "sample")
        #expect(await peer.kinds == ["skills", "skills", "skills"])
    }
}
