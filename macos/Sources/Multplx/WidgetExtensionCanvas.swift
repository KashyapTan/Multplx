import SwiftUI

struct WidgetExtensionSlot: Equatable {
    let id: String
    let frame: CGRect
    let placement: String

    /// Keep the native control outside the renderer's hit region. For a
    /// short card, take space from the trailing edge to retain its height.
    var recoveryFrames: (control: CGRect, content: CGRect) {
        let below = frame.height >= 72 || frame.width < frame.height
        let room = below ? frame.height : frame.width
        let split = frame.divided(atDistance: min(24, room / 2), from: below ? .maxYEdge : .maxXEdge)
        return (split.slice, split.remainder)
    }
}

/// Membership depends on visibility and active code. Resizing, zooming, a
/// pending candidate or a change of key window only updates the frame.
@MainActor struct WidgetExtensionCanvas: View {
    let registry: WidgetExtensionRegistry
    let slots: [WidgetExtensionSlot]
    @State private var visible = false
    @State private var canvasID = UUID()
    @State private var pool = WidgetExtensionPool()

    var body: some View {
        GeometryReader { geometry in
            let viewport = CGRect(origin: .zero, size: geometry.size)
            let active = visible && registry.available ? slots.filter {
                !$0.frame.isEmpty && viewport.intersects($0.frame)
            } : []
            let plan = WidgetExtensionPool.Plan(active, in: registry)
            let mounts = pool.mounts(for: active, plan: plan)
            ZStack {
                if !mounts.isEmpty { WidgetExtensionSurface(mounts: mounts) }
                ForEach(active, id: \.id) { slot in
                    if let session = pool.session(for: slot, plan: plan), let notice = session.storage.notice {
                        let control = slot.recoveryFrames.control
                        WidgetReloadButton(notice: notice, session: session) {
                            pool.reload(session, in: registry)
                        }
                        .id(ObjectIdentifier(session))
                        .frame(width: control.width, height: control.height, alignment: .trailing)
                        .clipped()
                        .position(x: control.midX, y: control.midY)
                    }
                }
                ForEach(active.filter { pool.failed.contains($0.id) }, id: \.id) { slot in
                    Button("Retry widget") { pool.retry(slot.id, in: registry) }
                        .frame(width: slot.frame.width, height: slot.frame.height)
                        .clipped()
                        .position(x: slot.frame.midX, y: slot.frame.midY)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .onChange(of: plan, initial: true) { pool.update(plan, in: registry) }
        }
        .background {
            WidgetExtensionVisibility {
                visible = $0
                registry.canvas(canvasID, visible: $0)
            }
            .allowsHitTesting(false).accessibilityHidden(true)
        }
        .onDisappear {
            pool.stop()
            registry.canvas(canvasID, visible: false)
        }
    }
}

private struct WidgetReloadButton: View {
    let notice: WidgetExtensionStorage.Notice
    let session: WidgetExtensionSession
    let reload: () -> Void
    @State private var confirming = false

    var body: some View {
        Button { confirming = true } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    AstraIcon("refresh", size: 12)
                    Text(notice.rawValue).font(.astra(.caption, weight: .medium))
                }.fixedSize()
                AstraIcon("refresh", size: 12)
            }
            .padding(.horizontal, 6).frame(height: 22)
            .background(.regularMaterial, in: Capsule())
            .contentShape(Rectangle())
        }
        .astraButtonStyle(.plain)
        .disabled(session.storage.saves > 0)
        .accessibilityLabel(notice.rawValue + ". Reload saved copy")
        .accessibilityIdentifier("widget-reload-" + session.placement + "-" + session.item.id)
        .help(notice.rawValue + ". Reload the saved copy of this widget.")
        .alert("Reload saved copy?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Discard and Reload", role: .destructive, action: reload)
        } message: {
            Text("Unsaved edits in this view will be discarded.")
        }
    }
}

@MainActor @Observable final class WidgetExtensionPool {
    struct Slot: Equatable {
        let id, placement: String
        let generation: UInt64
    }

    struct Plan: Equatable {
        let binding: WidgetExtensionScope?
        let retry: UUID
        let slots: [Slot]
        @MainActor init(_ slots: [WidgetExtensionSlot], in registry: WidgetExtensionRegistry) {
            binding = registry.binding
            retry = registry.retry
            self.slots = slots.compactMap { slot in
                guard let item = registry.items.first(where: { $0.id == slot.id }),
                      item.mounted(on: slot.placement) else { return nil }
                return Slot(id: item.id, placement: slot.placement, generation: item.generation)
            }
        }
    }

    private(set) var failed: Set<String> = []
    private var sessions: [String: WidgetExtensionSession] = [:]
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var plan: Plan?

    func session(for slot: WidgetExtensionSlot, plan: Plan) -> WidgetExtensionSession? {
        guard let session = sessions[slot.id], session.placement == slot.placement,
              session.current, plan.binding == session.binding else { return nil }
        return session
    }

    func mounts(for slots: [WidgetExtensionSlot], plan: Plan) -> [WidgetExtensionMount] {
        slots.compactMap { slot in
            guard let session = session(for: slot, plan: plan) else { return nil }
            let frame = session.storage.notice == nil ? slot.frame : slot.recoveryFrames.content
            return WidgetExtensionMount(frame: frame, session: session)
        }
    }

    func reload(_ session: WidgetExtensionSession, in registry: WidgetExtensionRegistry) {
        guard sessions[session.item.id] === session, session.current, registry.binding == session.binding,
              session.storage.notice != nil, session.storage.saves == 0 else { return }
        retry(session.item.id, in: registry)
    }

    func update(_ next: Plan, in registry: WidgetExtensionRegistry) {
        if plan?.binding != next.binding { stop() }
        if next.retry != plan?.retry { failed.removeAll() }
        for old in plan?.slots ?? [] where !next.slots.contains(old) { remove(old.id) }
        plan = next
        for slot in next.slots where sessions[slot.id]?.current != true && tasks[slot.id] == nil &&
            !failed.contains(slot.id) {
            start(slot, in: registry)
        }
    }

    func retry(_ id: String, in registry: WidgetExtensionRegistry) {
        guard let slot = plan?.slots.first(where: { $0.id == id }) else { return }
        remove(id)
        start(slot, in: registry)
    }

    private func start(_ slot: Slot, in registry: WidgetExtensionRegistry) {
        let id = slot.id
        tasks[id] = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { tasks[id] = nil } }
            guard let item = registry.items.first(where: { $0.id == id && $0.generation == slot.generation })
            else { return }
            do {
                let session = try await registry.mount(item, on: slot.placement)
                guard !Task.isCancelled, session.current else { session.disposed(); return }
                session.onFailure = { [weak self, weak session] in
                    Task { @MainActor in
                        guard let self, let session, self.sessions[id] === session else { return }
                        self.sessions[id] = nil
                        self.failed.insert(id)
                    }
                }
                sessions[id] = session
            } catch {
                if !Task.isCancelled { failed.insert(id) }
            }
        }
    }

    private func remove(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        sessions.removeValue(forKey: id)?.disposed()
        failed.remove(id)
    }

    func stop() {
        for slot in plan?.slots ?? [] { remove(slot.id) }
        plan = nil
    }
}

/// Window occlusion is independent of keyboard focus. An ordered-out or
/// minimized window must stop subscriptions even if its SwiftUI tree lives on.
struct WidgetExtensionVisibility: NSViewRepresentable {
    let changed: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.changed = changed
        return probe
    }

    func updateNSView(_ probe: Probe, context: Context) { probe.changed = changed }

    static func dismantleNSView(_ probe: Probe, coordinator: ()) { probe.stop() }

    final class Probe: NSView {
        var changed: (@MainActor (Bool) -> Void)?
        private var last = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                             NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
                    center.addObserver(self, selector: #selector(observed), name: name, object: window)
                }
            }
            publish()
        }

        override func viewDidHide() { super.viewDidHide(); publish() }
        override func viewDidUnhide() { super.viewDidUnhide(); publish() }

        @objc private func observed(_ notification: Notification) {
            if notification.name == NSWindow.willCloseNotification { deliver(false) }
            else { publish() }
        }

        private func publish() {
            deliver(window.map {
                $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) && !isHiddenOrHasHiddenAncestor
            } ?? false)
        }

        private func deliver(_ visible: Bool) {
            guard last != visible, let changed else { return }
            last = visible
            Task { @MainActor in changed(visible) }
        }

        func stop() {
            NotificationCenter.default.removeObserver(self)
            deliver(false)
            changed = nil
        }
    }
}
