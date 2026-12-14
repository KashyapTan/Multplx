import Foundation

enum ProviderStatus: Equatable {
    case checking, missing, installed, signedOut, connecting, connected, unavailable, unknown
}

/// Derive account status exclusively from the current host. A successful
/// request receipt alone says nothing about the provider's identity.
struct ProviderAccount: Equatable, Sendable {
    let status: ProviderStatus
    var models: [String] = []
    var detail: String?
    var version: String?
    var account: String?

    init(_ info: NativeProviderInfo?) {
        guard let info else {
            status = .unknown
            return
        }
        version = info.version
        detail = info.reason
        switch info.state {
        case "missing": status = .missing
        case "installed": status = .installed
        case "signed_out": status = .signedOut
        case "connecting": status = .connecting
        case "connected":
            var seen = Set<String>()
            let ids = info.models.filter { Self.validModel($0) && seen.insert($0).inserted }
            guard let binding = info.account, !binding.isEmpty, info.version?.isEmpty == false,
                  !ids.isEmpty else {
                status = .unknown
                detail = "Check the account, installed version and available models again."
                return
            }
            account = binding
            models = ids
            status = .connected
        case "unavailable": status = .unavailable
        default: status = .unknown
        }
    }

    static func validModel(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 160 && !id.hasPrefix("-") && id.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "-._:/+".contains($0))
        }
    }

    static func authorizationURL(_ raw: String, provider: ChatHarness) -> URL? {
        guard provider == .codex, raw.utf8.count <= 8192,
              let url = URL(string: raw), url.scheme == "https", url.host == "auth.openai.com",
              url.port == nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
}
