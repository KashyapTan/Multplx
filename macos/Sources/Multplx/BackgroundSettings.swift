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
        let connected = status.allowsConnection && host.hasLiveSnapshot && host.snapshot?.service == "background"
        VStack(alignment: .leading, spacing: 0) {
            AstraSettingRow(title: "Keep active work running after Quit",
                            detail: explanation(status, connected: connected), icon: "power") {
                ViewThatFits {
                    HStack { controls(status) }
                    VStack(alignment: .leading) { controls(status) }
                }
                .disabled(changing || host.draining)
            }
            HostDiagnosticsButton(host: host)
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
        if connected { return "On · Multplx starts in the background at login." }
        if status.allowsConnection { return "Background work allowed · Connection unverified" }
        if status.canEnable { return "Off · Enabling also allows background work at login." }
        return status.message
    }

    @ViewBuilder private func controls(_ status: BackgroundStatus) -> some View {
        if status.canEnable { Button("Enable") { change(.enable) } }
        if status.canRetryRegistration { Button("Retry Registration") { change(.retryRegistration) } }
        if status.requiresApproval {
            Button { SMAppService.openSystemSettingsLoginItems() } label: {
                AstraLabel("Open Login Items", icon: "open-external")
            }
        }
        if status.canDisable { Button("Turn off") { change(.disable) } }
        if !host.hasLiveSnapshot && status.allowsConnection {
            Button("Retry Connection") { change(.reconnect) }
        }
        if changing { ProgressView().controlSize(.small) }
    }

    private enum Action { case enable, disable, retryRegistration, reconnect }

    private func change(_ action: Action) {
        guard !changing, !host.draining else { return }
        changing = true
        message = nil
        Task {
            do {
                switch action {
                case .enable, .disable:
                    try await host.switchBackground(action == .enable)
                case .retryRegistration, .reconnect:
                    if action == .retryRegistration {
                        guard !host.isReady else { throw NativeHostError.stale }
                        try await host.background.retryRegistration()
                    }
                    await host.refresh()
                    message = host.problem?.message
                }
            } catch { message = error.localizedDescription }
            permission = host.background.status
            changing = false
        }
    }
}
