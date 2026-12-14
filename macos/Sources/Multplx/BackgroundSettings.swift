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
        let connected = status.allowsConnection && host.isReady && host.snapshot?.service == "background"
        VStack(alignment: .leading, spacing: 0) {
            AstraSettingRow(title: "Keep active work running after Quit",
                            detail: explanation(status, connected: connected)) {
                ViewThatFits {
                    HStack { controls(status) }
                    VStack(alignment: .leading) { controls(status) }
                }
                .disabled(changing || host.draining)
            }
            if let message {
                Text(verbatim: message).textSelection(.enabled).foregroundStyle(.secondary).padding(.bottom, 12)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permission = host.background.status
            message = nil
        }
    }

    private func explanation(_ status: BackgroundStatus, connected: Bool) -> String {
        if connected { return "On · Multplx also runs in the background at login." }
        if status.allowsConnection { return "Background work is allowed, but the connection is unverified." }
        if status.canEnable { return "Off · Enabling this also allows background work at login." }
        return status.message
    }

    @ViewBuilder private func controls(_ status: BackgroundStatus) -> some View {
        if status.canEnable { Button("Enable") { change(true) } }
        if status.requiresApproval {
            Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
        }
        if status.canDisable { Button("Turn off") { change(false) } }
        if !host.isReady && status.allowsConnection {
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
