import HostBridge
import SwiftUI

struct ProviderLaunchChange: Identifiable, Sendable {
    enum Kind: Sendable { case folder(URL?), proxy(reset: Bool) }
    let kind: Kind
    let id = UUID()

    // Block pasted credentials and query strings before review. HostBridge
    // separately validates the complete endpoint and bypass list on save.
    static func acceptsInput(_ text: String) -> Bool {
        text.utf8.count <= 4096 && !text.contains { "@?#%".contains($0) || $0.isNewline }
    }

    var title: String {
        switch kind {
        case .folder(let url): return url == nil ? "Reset profile folder?" : "Use this profile folder?"
        case .proxy(let reset): return reset ? "Reset the shared proxy?" : "Use this shared proxy?"
        }
    }

    func explanation(provider: ChatHarness) -> String {
        switch kind {
        case .folder:
            return "This changes where \(provider.displayName) looks for its CLI configuration after restart. Verify the original account and organization before continuing saved work."
        case .proxy:
            return "This affects network requests for all providers after restart. Only use a proxy you trust."
        }
    }

    func apply(provider: ChatHarness, endpoint: String, bypass: String,
               saveProfile: (URL?, String) throws -> Void,
               saveProxy: (String, String) throws -> Void) throws {
        switch kind {
        case .folder(let url): try saveProfile(url, provider.rawValue)
        case .proxy(let reset): try saveProxy(reset ? "" : endpoint, reset ? "" : bypass)
        }
    }
}

struct DiagnosticLaunchSettings: View {
    let provider: ChatHarness
    @State private var profile: URL?
    @State private var endpoint = ""
    @State private var bypass = ""
    @State private var storedProxy = false
    @State private var pending: ProviderLaunchChange?
    @State private var message: String?

    var body: some View {
        AstraDisclosure("Advanced launch settings") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Use these settings when Finder can’t see your shell configuration. Existing launch variables take priority.")
                    .foregroundStyle(AstraStyle.muted)
                Text(provider.displayName + " CLI profile").fontWeight(.medium)
                HStack {
                    Button("Choose profile folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.showsHiddenFiles = true
                        panel.allowsMultipleSelection = false
                        panel.prompt = "Review folder"
                        if panel.runModal() == .OK, let url = panel.url {
                            pending = ProviderLaunchChange(kind: .folder(url))
                        }
                    }
                    .disabled(NativeEnvironment.profileInherited(for: provider.rawValue))
                    if let profile {
                        WorkspacePathButton(path: profile.path, actionLabel: "Copy saved profile folder path")
                        Button("Reset folder") { pending = ProviderLaunchChange(kind: .folder(nil)) }
                    }
                }
                if NativeEnvironment.profileInherited(for: provider.rawValue) {
                    Text("The launch environment specifies this profile.").foregroundStyle(AstraStyle.muted)
                }
                Divider()
                Text("Shared proxy").fontWeight(.medium)
                if NativeEnvironment.proxyInherited {
                    Text("The launch environment specifies a proxy.").foregroundStyle(AstraStyle.muted)
                } else {
                    Text("Use http or https with a host and port. Omit credentials and paths.")
                        .foregroundStyle(AstraStyle.muted)
                    TextField("Proxy", text: input($endpoint), prompt: Text("https://host:port"))
                        .accessibilityLabel("Shared proxy endpoint")
                    if NativeEnvironment.bypassInherited {
                        Text("The launch environment specifies the bypass list.").foregroundStyle(AstraStyle.muted)
                    } else {
                        TextField("Bypass", text: input($bypass), prompt: Text("Comma-separated hosts, domains or IP addresses"))
                            .accessibilityLabel("Proxy bypass list")
                    }
                }
                HStack {
                    if !NativeEnvironment.proxyInherited {
                        Button("Save proxy") { pending = ProviderLaunchChange(kind: .proxy(reset: false)) }
                            .disabled(endpoint.isEmpty)
                    }
                    if storedProxy {
                        Button("Reset proxy") { pending = ProviderLaunchChange(kind: .proxy(reset: true)) }
                    }
                }
                if let message { Text(verbatim: message).fixedSize(horizontal: false, vertical: true) }
            }
            .onAppear { reload() }
            .alert(item: $pending) { change in
                Alert(title: Text(change.title), message: Text(change.explanation(provider: provider)),
                      primaryButton: .default(Text("Apply after restart")) { apply(change) },
                      secondaryButton: .cancel())
            }
        }
        .accessibilityIdentifier("diagnostics-launch-" + provider.rawValue)
    }

    private func input(_ field: Binding<String>) -> Binding<String> {
        Binding(get: { field.wrappedValue }, set: { value in
            if !ProviderLaunchChange.acceptsInput(value) {
                message = "Check the length and omit credentials and query strings."
                field.wrappedValue = ""
            } else {
                message = nil
                field.wrappedValue = value
            }
        })
    }

    private func reload() {
        profile = NativeEnvironment.profile(for: provider.rawValue)
        endpoint = NativeEnvironment.proxy
        bypass = NativeEnvironment.bypass
        storedProxy = !endpoint.isEmpty || !bypass.isEmpty
    }

    private func apply(_ change: ProviderLaunchChange) {
        do {
            try change.apply(provider: provider, endpoint: endpoint, bypass: bypass,
                             saveProfile: { try NativeEnvironment.setProfile($0, for: $1) },
                             saveProxy: { try NativeEnvironment.setProxy($0, bypass: $1) })
            switch change.kind {
            case .folder: profile = NativeEnvironment.profile(for: provider.rawValue)
            case .proxy: reload()
            }
            message = "Restart Multplx and its background service, then verify the account."
        } catch {
            switch change.kind {
            case .folder: message = "Choose a folder you own. Avoid symbolic links and folders that other users can modify."
            case .proxy:
                endpoint = ""
                bypass = ""
                message = "Check the proxy address and bypass list. Credentials, paths and queries aren’t supported."
            }
        }
    }
}
