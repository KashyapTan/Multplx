import AppKit

/// The native viewer can stay attached in the background. Defer new
/// operations until the app is active and visible. A previously captured
/// authorization never resumes after an interruption.
@MainActor final class SecretUsePresence: NSObject {
    struct Lease {
        fileprivate let source: SecretUsePresence
        fileprivate let activation: UUID
        @MainActor var current: Bool { source.activation == activation && source.eligible }
    }

    private let active: @MainActor () -> Bool
    private var activation = UUID()
    private var suspended = false
    private weak var workspace: Workspace?

    init(active: @escaping @MainActor () -> Bool = {
        NSApp?.isActive == true && NSApp?.isHidden == false && NSApp?.keyWindow?.isVisible == true
    }) {
        self.active = active
        super.init()
    }

    func bind(_ workspace: Workspace) {
        self.workspace = workspace
        suspended = true
        let center = NotificationCenter.default
        for event in [NSApplication.willResignActiveNotification, NSApplication.didHideNotification,
                      NSApplication.willTerminateNotification, .widgetSecretSessionDidLock] {
            center.addObserver(self, selector: #selector(interrupted(_:)), name: event, object: nil)
        }
        for event in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            center.addObserver(self, selector: #selector(activated(_:)), name: event, object: nil)
        }
    }

    @objc func interrupted(_ note: Notification) {
        activation = UUID()
        suspended = true
        workspace?.inbox.secrets.interrupted()
        if note.name == .widgetSecretSessionDidLock {
            workspace?.inbox.secrets.invalidateReviews()
        }
    }

    @objc func activated(_ note: Notification) {
        guard active() else { return }
        suspended = false

    }

    /// A visible Inbox click is fresh intent, even after display sleep when
    /// there may be no new key-window notification.
    func resumeFromClick() -> Bool {
        guard active() else { return false }
        suspended = false
        return true
    }

    private var eligible: Bool { !suspended && active() }
    var lease: Lease? { eligible ? Lease(source: self, activation: activation) : nil }
}
