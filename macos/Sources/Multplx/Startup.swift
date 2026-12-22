import Foundation

extension Workspace {
    func reconcile() async {
        guard !demo, !opening else { return }
        opening = true
        defer { opening = false }
        // This handshake never sends a provider prompt or requests OS login.
        host.startSupervision()
        await host.refresh()
        if host.snapshot != nil { home = host.home }
    }
}
