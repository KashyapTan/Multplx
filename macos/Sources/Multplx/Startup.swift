import AppKit

extension Workspace {
    func reconcile() async {
        guard !demo, !opening else { return }
        opening = true
        defer { opening = false }
        // This handshake never sends a provider prompt or requests OS login.
        let upgrade: HomebrewUpdateHandoff?
        do {
            upgrade = try await HomebrewUpdateHandoff.startup.take()
        } catch {
            // Only a pristine successor may quit to free the parent's Reopen
            // action. Keep any local edits and the PID barrier across Retry.
            if !Task.isCancelled, host.snapshot == nil, !host.isReady,
               sheet == nil, !widgets.quitting, !widgets.awake.needsCleanup,
               NSApp.windows.allSatisfy({ $0.makeFirstResponder(nil) }),
               !copyTrayWrites.busy, !chat.hasChatWrites, chat.drafts.canCloseForUpdate(),
               providerConnections.updates.working == nil, widgetNotes.finishSaving() {
                NSApp.terminate(nil)
            }
            navigationProblem = "The previous Multplx app is still open. Close it before reconnecting."
            return
        }
        if upgrade != nil { navigationProblem = nil }
        host.startSupervision()
        await host.refresh()
        if let upgrade {
            do { try await upgrade.confirm(host) }
            catch {
                MacAppUpdateLaunch.reviewAfterLaunch = true
                sheet = .setup
            }
        }
        if host.snapshot != nil { home = host.home }
    }
}
