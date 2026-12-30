import AppKit
import Observation

/// Retained by the application delegate. Closing the main window must not
/// remove protection from a mounted widget or an in-flight private request.
@MainActor
final class WidgetSecretLifecycle: NSObject {
    private let vault: WidgetSecretVault
    private var scope: WidgetSecretScope?
    private(set) var pending: Task<Void, Never>?

    init(vault: WidgetSecretVault, center: NotificationCenter) {
        self.vault = vault
        super.init()
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                      NSWorkspace.sessionDidResignActiveNotification] {
            center.addObserver(self, selector: #selector(lock(_:)), name: event, object: nil)
        }
    }

    func bind(_ host: NativeHostStore) {
        host.addObserver { [weak self, weak host] _ in
            self?.observe(host?.widgetSecretScope)
        }
        watchConnection(host)
    }

    private func watchConnection(_ host: NativeHostStore) {
        // The host may disconnect without publishing another snapshot.
        // Cursor lag alone does not invalidate a live identity.
        let previouslyLive = host.hasLiveSnapshot
        let live = withObservationTracking {
            host.hasLiveSnapshot
        } onChange: { [weak self, weak host] in
            Task { @MainActor in
                guard let self, let host else { return }
                // Observation runs before the write. A later publication
                // can restore liveness before this main-actor turn.
                if previouslyLive { self.observe(nil) }
                self.watchConnection(host)
            }
        }
        observe(live ? host.widgetSecretScope : nil)
    }

    func observe(_ current: WidgetSecretScope?) {
        guard scope != current else { return }
        scope = current
        // Preserve transitions through nil even when a host quickly reconnects.
        pending = Task { [pending, vault] in
            await pending?.value
            await vault.reconcile(current)
        }
    }

    @objc private func lock(_ notification: Notification) {
        // Invalidate native approval and dismiss secure editors synchronously.
        // Waking a display never reestablishes authority or opens a prompt.
        NotificationCenter.default.post(name: .widgetSecretSessionDidLock, object: vault)
        pending = Task { [pending, vault] in
            await pending?.value
            await vault.lock()
        }
    }
}
