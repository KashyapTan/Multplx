import Foundation
import WebKit

/// A visit is bound to the origin selected in native chrome. Never infer a server
/// from a file, a bare port, a provider callback or a link in another document.
struct CompanionBrowserAddress: Equatable {
    let url: URL
    let origin: String
    let isLocal: Bool

    init?(_ input: String) {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.contains("\\"), !address.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = URL(string: address, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.user == nil, url.password == nil, let host = url.host?.lowercased(),
              let authority = address.split(separator: "/", omittingEmptySubsequences: false).dropFirst(2).first?
                .prefix(while: { $0 != "?" && $0 != "#" }) else { return nil }
        let local = ["localhost", "127.0.0.1", "::1"].contains(host)
        let port = url.port.map { ":\($0)" } ?? ""
        let name = host == "::1" ? "[::1]" : host
        guard authority.lowercased() == name + port, (1...65535).contains(url.port ?? 443) else { return nil }
        if local {
            guard url.port != nil else { return nil }
        } else {
            // Reject numeric aliases of loopback, single-label names, escaped hosts
            // and ambiguous URL spellings that WebKit might canonicalize differently.
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            guard scheme == "https", labels.count > 1, let last = labels.last, last.first?.isLetter == true,
                  !host.hasSuffix(".localhost"), !host.hasSuffix(".local"),
                  labels.allSatisfy({ label in
                      (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                          && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  }) else { return nil }
        }
        let standard = url.port == (scheme == "https" ? 443 : 80)
        self.origin = "\(scheme)://\(name)\(standard ? "" : port)"
        self.url = url
        self.isLocal = local
    }

    func permits(_ destination: URL?) -> Bool {
        guard let destination else { return false }
        if let address = Self(destination.absoluteString) { return address.origin == origin }
        // WebKit drops an explicitly selected standard port when following links.
        guard isLocal, var parts = URLComponents(url: destination, resolvingAgainstBaseURL: false),
              parts.port == nil else { return false }
        parts.port = parts.scheme == "https" ? 443 : 80
        return parts.string.flatMap(Self.init)?.origin == origin
    }

    // Navigation delegates don't see image loads, fetches, or live reload sockets.
    // Block first, then except only this origin (including the terminating slash).
    var rules: String {
        let escaped = origin.replacingOccurrences(of: ".", with: "\\.")
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        let socket = escaped.replacingOccurrences(of: "http", with: "ws", options: .anchored)
        let filters = [".*", "^" + escaped + "/", "^" + socket + "/"]
        let rules = filters.enumerated().map { index, pattern in
            ["trigger": ["url-filter": pattern], "action": ["type": index == 0 ? "block" : "ignore-previous-rules"]]
        }
        guard let data = try? JSONEncoder().encode(rules) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class BrowserWebView: WKWebView {
    // Keep link dispatch in the explicit navigation controls.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
}

@MainActor @Observable
final class CompanionBrowserPage: NSObject, WKNavigationDelegate, WKUIDelegate, Identifiable {
    let id = UUID()
    var input = ""
    private(set) var selected: CompanionBrowserAddress?
    private(set) var view: WKWebView?
    private(set) var loading = false
    private(set) var error: String?
    private(set) var back = false
    private(set) var forward = false
    private var preparation: Task<Void, Never>?
    private var navigation: WKNavigation?

    var externalURL: URL? {
        guard let url = view?.url, selected?.permits(url) == true else { return nil }
        return url
    }

    var shareableURL: URL? {
        guard !loading, error == nil, let url = externalURL,
              url.absoluteString == input, CompanionBrowserLink.canShare(url) else { return nil }
        return url
    }

    func visit() {
        guard let address = CompanionBrowserAddress(input) else {
            error = "Enter an HTTPS address or a loopback address with a port."
            return
        }
        stop()
        error = nil
        if let view, selected?.origin == address.origin {
            navigation = view.load(URLRequest(url: address.url))
            return
        }
        discard()
        input = address.url.absoluteString
        selected = address
        loading = true
        preparation = Task { [weak self] in
            let identifier = UUID().uuidString
            do {
                guard let store = WKContentRuleListStore.default(),
                      let rules = try await store.compileContentRuleList(forIdentifier: identifier,
                                                                         encodedContentRuleList: address.rules)
                else { throw URLError(.cannotLoadFromNetwork) }
                if !Task.isCancelled { self?.load(address, rules: rules) }
                try? await store.removeContentRuleList(forIdentifier: identifier)
            } catch {
                if !Task.isCancelled {
                    self?.loading = false
                    self?.error = "Browser isolation failed. Try opening the page again."
                }
            }
        }
    }

    private func load(_ address: CompanionBrowserAddress, rules: WKContentRuleList) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(rules)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        let browser = BrowserWebView(frame: .zero, configuration: configuration)
        browser.setAccessibilityIdentifier("companion.browser.web")
        browser.allowsLinkPreview = false
        browser.navigationDelegate = self
        browser.uiDelegate = self
        view = browser
        navigation = browser.load(URLRequest(url: address.url))
    }

    func stop() {
        preparation?.cancel()
        preparation = nil
        navigation = nil
        view?.stopLoading()
        loading = false
    }

    func discard() {
        stop()
        view?.navigationDelegate = nil
        view?.uiDelegate = nil
        if let store = view?.configuration.websiteDataStore {
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        }
        view = nil
        input = ""
        error = nil
        selected = nil
        back = false
        forward = false
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard webView === view, action.targetFrame?.isMainFrame == true,
              !action.shouldPerformDownload, selected?.permits(action.request.url) == true else {
            if webView === view, action.targetFrame?.isMainFrame != false {
                error = "Blocked a window, download or change of site. Enter a new address to change sites."
            }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let http = response.response as? HTTPURLResponse
        if webView === view, http?.statusCode == 401 || http?.statusCode == 407 {
            error = "Sign-in required. Use your default browser."
            return .cancel
        }
        let disposition = http?.value(forHTTPHeaderField: "Content-Disposition")
        guard webView === view, selected?.permits(response.response.url) == true,
              response.isForMainFrame, response.canShowMIMEType,
              disposition?.localizedCaseInsensitiveContains("attachment") != true else {
            if webView === view { error = "Blocked a download or change of site." }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            return (.performDefaultHandling, nil)
        }
        if webView === view { error = "Sign-in required. Use your default browser." }
        return (.cancelAuthenticationChallenge, nil)
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? { nil }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === view else { return }
        self.navigation = navigation
        loading = true
        error = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === view, self.navigation === navigation else { return }
        loading = false
        back = webView.canGoBack
        forward = webView.canGoForward
        if let url = externalURL { input = url.absoluteString }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError failure: Error) {
        guard webView === view, self.navigation === navigation else { return }
        loading = false
        if error == nil { error = "Page unavailable. Check the address or server, then try again." }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError failure: Error) {
        self.webView(webView, didFail: navigation, withError: failure)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === view else { return }
        loading = false
        error = "Page stopped. Reload to try again."
    }
}
