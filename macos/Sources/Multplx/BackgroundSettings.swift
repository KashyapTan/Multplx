import AppKit
import HostBridge
import ServiceManagement
import SwiftUI

struct BackgroundSettings: View {
    let host: NativeHostStore
    @State private var changing = false
    @State private var message: String?
    @State private var permission: BackgroundStatus?

    var body: some View {
        let status = permission ?? host.background.status
        VStack(alignment: .leading, spacing: 8) {
            Text("Keep active work running after Quit").font(.headline)
            Text("When enabled, the background service can continue work after you quit and becomes available again at login. It won’t open the app.")
                .font(.callout).foregroundStyle(.secondary)
            Text(status.message)
            if status.allowsConnection {
                Label(host.isReady && host.snapshot?.service == "background"
                      ? "Background host connected" : "Background connection unverified",
                      systemImage: host.isReady && host.snapshot?.service == "background"
                      ? "checkmark.circle" : "exclamationmark.circle")
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            ViewThatFits {
                HStack { controls(status) }
                VStack(alignment: .leading) { controls(status) }
            }
            .disabled(changing || host.draining)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permission = host.background.status
            message = nil
        }
    }

    @ViewBuilder private func controls(_ status: BackgroundStatus) -> some View {
        if status.canEnable { Button("Enable Background Work") { change(true) } }
        if status.requiresApproval {
            Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
        }
        if status.canDisable { Button("Run While App Is Open") { change(false) } }
        if !host.isReady {
            Button("Retry Connection") { change(nil) }
        }
        if changing { ProgressView().controlSize(.small) }
    }

    private func change(_ enable: Bool?) {
        guard !changing else { return }
        changing = true
        message = nil
        Task {
            do {
                if let enable { try await host.switchBackground(enable) }
                else {
                    await host.refresh()
                    message = host.problem?.message
                }
            } catch { message = error.localizedDescription }
            permission = host.background.status
            changing = false
        }
    }
}
