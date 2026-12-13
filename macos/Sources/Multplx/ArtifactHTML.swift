import SwiftUI
import WebKit

/// Render only the UTF-8 content already obtained from the artifact catalog.
/// The empty sandbox disables forms, popups, downloads and scripts. Its opaque
/// origin has no base on disk, and inherits the enclosing page's resource policy.
struct ArtifactHTML: NSViewRepresentable {
    let source: String
    let onFailure: () -> Void

    static func document(_ source: String) -> String {
        let escaped = source.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
        return """
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; \
        style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <style>html, body, iframe { width: 100%; height: 100%; margin: 0; border: 0; display: block }</style>
        <iframe title="Static HTML preview" sandbox srcdoc="\(escaped)"></iframe>
        """
    }

    func makeCoordinator() -> Coordinator { Coordinator(onFailure: onFailure) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = Preview(frame: .zero, configuration: configuration)
        view.allowsLinkPreview = false
        view.navigationDelegate = context.coordinator
        view.loadHTMLString(Self.document(source), baseURL: nil)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    private final class Preview: WKWebView {
        // Link menus can dispatch outside WebKit's navigation delegate.
        override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let onFailure: () -> Void

        init(onFailure: @escaping () -> Void) { self.onFailure = onFailure }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .other, !action.shouldPerformDownload,
                  let frame = action.targetFrame,
                  action.request.url?.absoluteString == (frame.isMainFrame ? "about:blank" : "about:srcdoc")
            else { return .cancel }
            return .allow
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { onFailure() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) { onFailure() }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onFailure() }
    }
}
