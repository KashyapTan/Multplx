import HostBridge
import SwiftUI

struct ProviderLaunchChange: Identifiable, Sendable {
    enum Kind: Sendable { case folder(URL?), proxy(reset: Bool) }
    let kind: Kind
    let id = UUID()
    var reviewedProxy: (String, String) = ("", "")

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
    struct Preferences {
        var inherited: (String) -> (profile: Bool, proxy: Bool, bypass: Bool) = {
            (NativeEnvironment.profileInherited(for: $0), NativeEnvironment.proxyInherited, NativeEnvironment.bypassInherited)
        }
        var read: (String) -> (profile: URL?, endpoint: String, bypass: String) = {
            (NativeEnvironment.profile(for: $0), NativeEnvironment.proxy, NativeEnvironment.bypass)
        }
        var saveProfile: (URL?, String) throws -> Void = NativeEnvironment.setProfile
        var saveProxy: (String, String) throws -> Void = NativeEnvironment.setProxy
    }

    let provider: ChatHarness
    var preferences = Preferences()
    @State private var profile: URL?
    @State private var endpoint = ""
    @State private var bypass = ""
    private static let proxySaved = Notification.Name("Multplx.SharedProxySaved")
    @State private var savedProxy = (endpoint: "", bypass: "")
    @State private var proxyChanged = false
    @State private var pending: ProviderLaunchChange?
    @State private var message: String?

    var body: some View {
        AstraDisclosure("Advanced launch settings") {
            let inherited = preferences.inherited(provider.rawValue)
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
                    .disabled(inherited.profile)
                    if let profile {
                        WorkspacePathButton(path: profile.path, actionLabel: "Copy saved profile folder path")
                        Button("Reset folder") { pending = ProviderLaunchChange(kind: .folder(nil)) }
                    }
                }
                if inherited.profile {
                    Text("The launch environment specifies this profile.").foregroundStyle(AstraStyle.muted)
                }
                Divider()
                Text("Shared proxy").fontWeight(.medium)
                if inherited.proxy {
                    Text("The launch environment specifies a proxy.").foregroundStyle(AstraStyle.muted)
                } else {
                    Text("Use http or https with a host and port. Omit credentials and paths.")
                        .foregroundStyle(AstraStyle.muted)
                    TextField("Proxy", text: input($endpoint), prompt: Text("https://host:port"))
                        .astraCompactField()
                        .accessibilityLabel("Shared proxy endpoint")
                    if inherited.bypass {
                        Text("The launch environment specifies the bypass list.").foregroundStyle(AstraStyle.muted)
                    } else {
                        TextField("Bypass", text: input($bypass), prompt: Text("Comma-separated hosts, domains or IP addresses"))
                            .astraCompactField()
                            .accessibilityLabel("Proxy bypass list")
                    }
                }
                if proxyChanged {
                    Text("The shared proxy changed in another panel. Review your edits before replacing it.")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Load saved proxy") { synchronize(reload: true) }
                }
                HStack {
                    if !inherited.proxy {
                        Button("Save proxy") {
                            pending = ProviderLaunchChange(kind: .proxy(reset: false), reviewedProxy: savedProxy)
                        }
                        .disabled(endpoint.isEmpty)
                    }
                    if savedProxy != ("", "") {
                        Button("Reset proxy") {
                            pending = ProviderLaunchChange(kind: .proxy(reset: true), reviewedProxy: savedProxy)
                        }
                    }
                }
                if let message { Text(verbatim: message).fixedSize(horizontal: false, vertical: true) }
            }
            .font(.astra(.callout))
            .onAppear { synchronize() }
            .onReceive(NotificationCenter.default.publisher(for: Self.proxySaved)) { _ in synchronize() }
            .astraAlert(item: $pending) { change in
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

    // A shared proxy can change while a different provider's editor is open.
    // Refresh untouched fields, but keep drafts until explicitly reloaded.
    private func synchronize(reload: Bool = false) {
        let saved = preferences.read(provider.rawValue)
        profile = saved.profile
        let latest = (saved.endpoint, saved.bypass)
        guard reload || latest != savedProxy else { return }
        let edited = (endpoint, bypass) != savedProxy
        savedProxy = latest
        proxyChanged = edited && !reload
        if !proxyChanged {
            endpoint = saved.endpoint
            bypass = saved.bypass
            message = nil
        }
    }

    private func apply(_ change: ProviderLaunchChange) {
        if case .proxy = change.kind {
            synchronize()
            guard change.reviewedProxy == savedProxy else {
                message = "The shared proxy changed during review. Check the settings and review again."
                return
            }
        }
        do {
            try change.apply(provider: provider, endpoint: endpoint, bypass: bypass,
                             saveProfile: preferences.saveProfile, saveProxy: preferences.saveProxy)
            switch change.kind {
            case .folder: profile = preferences.read(provider.rawValue).profile
            case .proxy:
                synchronize(reload: true)
                NotificationCenter.default.post(name: Self.proxySaved, object: nil)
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
