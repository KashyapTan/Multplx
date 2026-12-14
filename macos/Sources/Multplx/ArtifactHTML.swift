import SwiftUI
import WebKit

/// Render only the UTF-8 content already obtained from the artifact catalog.
/// An ephemeral in-memory origin serves exactly one document. Its response
/// applies the sandbox before any embedded resources can be requested.
struct ArtifactHTML: NSViewRepresentable {
    let source: String
    let onFailure: () -> Void

    private static let scheme = "mx-artifact"

    func makeCoordinator() -> Coordinator { Coordinator(onFailure: onFailure) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(context.coordinator, forURLScheme: Self.scheme)
        let view = Preview(frame: .zero, configuration: configuration)
        view.allowsLinkPreview = false
        view.navigationDelegate = context.coordinator
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onFailure = onFailure
        guard source != coordinator.source else { return }
        coordinator.source = source
        guard let url = URL(string: "\(Self.scheme)://preview/\(UUID().uuidString)") else { return }
        coordinator.address = url
        coordinator.navigation = view.load(URLRequest(url: url))
    }

    private final class Preview: WKWebView {
        // Link menus can dispatch outside WebKit's navigation delegate.
        override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        var address: URL?
        var onFailure: () -> Void
        var source: String?
        var navigation: WKNavigation?

        init(onFailure: @escaping () -> Void) { self.onFailure = onFailure }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let address, action.navigationType == .other, !action.shouldPerformDownload,
                  action.targetFrame?.isMainFrame == true, action.request.url == address
            else { return .cancel }
            return .allow
        }

        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            guard let source, let address, urlSchemeTask.request.url == address,
                  let response = HTTPURLResponse(url: address, statusCode: 200, httpVersion: nil, headerFields: [
                      "Content-Type": "text/html; charset=utf-8",
                      "Content-Security-Policy": "sandbox; default-src 'none'; style-src 'unsafe-inline'; "
                          + "img-src data:; base-uri 'none'; form-action 'none'",
                      "X-DNS-Prefetch-Control": "off",
                      "Cache-Control": "no-store"
                  ]) else {
                urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
                return
            }
            self.address = nil
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(Data(source.utf8))
            urlSchemeTask.didFinish()
        }

        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if navigation === self.navigation { onFailure() }
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            if navigation === self.navigation { onFailure() }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onFailure() }
    }
}
