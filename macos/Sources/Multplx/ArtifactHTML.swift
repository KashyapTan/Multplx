import SwiftUI
import WebKit

/// Render only the UTF-8 content provided by the offline viewer.
/// An ephemeral in-memory origin serves exactly one document. Its response
/// applies the sandbox before any embedded resources can be requested.
struct ArtifactHTML: View {
    let source: String
    var ask: ((String) -> Void)? = nil
    struct Fit: Equatable {
        let width, cap: CGFloat

        func zoom(for size: CGSize) -> CGFloat {
            // Prefer modest scaling over unreadably shrinking long reports.
            max(0.8, min(1, width / max(1, size.width), cap / max(1, size.height)))
        }
    }
    var fit: Fit?
    var onHeight: ((CGFloat) -> Void)?
    var onPaint: ((NSImage?) -> Void)? = nil
    let onFailure: () -> Void

    @State private var linkNotice: UUID?

    var body: some View {
        Surface(page: self, onBlockedLink: { linkNotice = UUID() })
            .overlay(alignment: .bottom) {
                if let linkNotice {
                    let message = "Links are disabled in this preview."
                    Text(message)
                        .font(.astra(size: 13, weight: .medium))
                        .foregroundStyle(AstraStyle.base)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(AstraStyle.text, in: RoundedRectangle(cornerRadius: 8))
                        .padding(8)
                        .accessibilityIdentifier("preview-disabled-link")
                        .allowsHitTesting(false)
                        .task(id: linkNotice) {
                            AccessibilityNotification.Announcement(message).post()
                            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
                            if self.linkNotice == linkNotice { self.linkNotice = nil }
                        }
                }
            }
            .accessibilityElement(children: .contain)
            .onChange(of: source) { linkNotice = nil }
    }

    private struct Surface: NSViewRepresentable {
        let page: ArtifactHTML
        let onBlockedLink: () -> Void
        private static let scheme = "mx-artifact"

        func makeCoordinator() -> Coordinator { Coordinator(onFailure: page.onFailure) }

        func makeNSView(context: Context) -> WKWebView {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            configuration.setURLSchemeHandler(context.coordinator, forURLScheme: Self.scheme)
            let view = Preview(frame: .zero, configuration: configuration)
            view.underPageBackgroundColor = .clear
            view.allowsLinkPreview = false
            view.navigationDelegate = context.coordinator
            view.uiDelegate = context.coordinator
            return view
        }

        func updateNSView(_ view: WKWebView, context: Context) {
            let coordinator = context.coordinator
            coordinator.onFailure = page.onFailure
            coordinator.onBlockedLink = onBlockedLink
            (view as? Preview)?.ask = page.ask
            coordinator.onHeight = page.onHeight
            coordinator.onPaint = page.onPaint
            let resized = page.fit != coordinator.fit
            coordinator.fit = page.fit
            guard page.source != coordinator.source else {
                if resized && !view.isLoading { coordinator.measure(view) }
                return
            }
            coordinator.source = page.source
            guard let url = URL(string: "\(Self.scheme)://preview/\(UUID().uuidString)") else { return }
            coordinator.address = url
            coordinator.navigation = view.load(URLRequest(url: url))
        }

        static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
            (view as? Preview)?.ask = nil
            coordinator.onBlockedLink = nil
            coordinator.onHeight = nil
            coordinator.onPaint = nil
            coordinator.navigation = nil
            coordinator.address = nil
            coordinator.source = nil
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
        }
    }

    private final class Preview: WKWebView {
        var ask: ((String) -> Void)?

        // Some WebKit releases advertise only AppKit's original public
        // NSStringPboardType. Never accept a different responder's selection.
        private var selectionType: NSPasteboard.PasteboardType? {
            guard ask != nil, window?.firstResponder === self, !isLoading, !isHiddenOrHasHiddenAncestor,
                  responds(to: #selector(NSServicesMenuRequestor.writeSelection(to:types:))) else { return nil }
            return [NSPasteboard.PasteboardType.string, .init("NSStringPboardType")].first {
                validRequestor(forSendType: $0, returnType: nil) as AnyObject? === self
            }
        }

        // Link menus can dispatch outside WebKit's navigation delegate.
        override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
            menu.removeAllItems()
            guard selectionType != nil else { return }
            let item = NSMenuItem(title: "Ask in Side Chat", action: #selector(askAboutSelection), keyEquivalent: "s")
            item.keyEquivalentModifierMask = [.command, .shift]
            item.target = self
            item.image = AstraResources.icon("side-chat")
            menu.addItem(item)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.type == .keyDown, event.charactersIgnoringModifiers?.lowercased() == "s",
               event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift],
               selectionType != nil {
                askAboutSelection()
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        @objc private func askAboutSelection() {
            guard let type = selectionType, let ask else { return }
            let board = NSPasteboard.withUniqueName()
            defer { board.clearContents(); board.releaseGlobally() }
            // WKWebView can implement this optional public Services method
            // without declaring formal NSServicesMenuRequestor conformance.
            guard (self as AnyObject).writeSelection?(to: board, types: [type]) == true,
                  let text = board.string(forType: type), text.contains(where: { !$0.isWhitespace }),
                  selectionType == type else { return }
            ask(text)
        }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKURLSchemeHandler, WKUIDelegate {
        var address: URL?
        var onFailure: () -> Void
        var onBlockedLink: (() -> Void)?
        var source: String?
        var navigation: WKNavigation?
        var fit: Fit?
        var onHeight: ((CGFloat) -> Void)?
        var onPaint: ((NSImage?) -> Void)?

        // Only the native client reads dimensions, in an isolated world.
        // Page scripts stay disabled. Do not interpolate any document text.
        func measure(_ view: WKWebView) {
            guard let fit, fit.width > 0, let navigation else { return }
            view.pageZoom = 1
            let script = """
            (() => {
                const body = document.body;
                const root = document.documentElement;
                // WebKit may still report the old viewport during a resize.
                // Only shrink horizontally for real overflow. Never scale a
                // responsive page against the previous viewport width.
                const width = root.scrollWidth > root.clientWidth ? root.scrollWidth : 1;
                const extent = Math.max(root.scrollHeight, body.scrollHeight);
                const content = body.getBoundingClientRect().height;
                return [width, Math.max(content, extent > window.innerHeight ? extent : 0)];
            })()
            """
            view.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self, weak view] result in
                guard let self, let view, self.navigation === navigation, self.fit == fit,
                      case .success(let value) = result, let numbers = value as? [Double], numbers.count == 2,
                      numbers.allSatisfy({ $0.isFinite && $0 > 0 }) else { return }
                let natural = CGSize(width: numbers[0], height: numbers[1])
                let zoom = fit.zoom(for: natural)
                view.pageZoom = zoom
                self.onHeight?(min(fit.cap, ceil(natural.height * zoom)))
            }
        }

        init(onFailure: @escaping () -> Void) { self.onFailure = onFailure }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.navigationType == .linkActivated {
                onBlockedLink?()
                return .cancel
            }
            guard let address, action.navigationType == .other, !action.shouldPerformDownload,
                  action.targetFrame?.isMainFrame == true, action.request.url == address
            else { return .cancel }
            return .allow
        }

        // A local document must never present a file picker, even when a
        // form in the page is clicked. The scheme exposes no filesystem URL.
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo) async -> [URL]? { nil }

        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            guard let source, let address, urlSchemeTask.request.url == address,
                  let response = HTTPURLResponse(url: address, statusCode: 200, httpVersion: nil, headerFields: [
                      "Content-Type": "text/html; charset=utf-8",
                      "Content-Security-Policy": "sandbox; default-src 'none'; style-src 'unsafe-inline'; "
                          + "img-src data:; base-uri 'none'; form-action 'none'",
                      "X-DNS-Prefetch-Control": "off",
                      "Referrer-Policy": "no-referrer",
                      "X-Content-Type-Options": "nosniff",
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

        // A script-only app can finish loading successfully with nothing to
        // display. Check the rendered pixels without injecting any script or
        // inspecting the DOM. Never discard a newer document's preview.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation else { return }
            measure(webView)
            let checkBlank = source?.localizedCaseInsensitiveContains("<script") == true
            guard checkBlank || onPaint != nil else { return }
            let configuration = WKSnapshotConfiguration()
            configuration.snapshotWidth = onPaint == nil ? 160 : NSNumber(value: max(1, min(800, webView.bounds.width)))
            webView.takeSnapshot(with: configuration) { [weak self] image, _ in
                guard let self, navigation === self.navigation else { return }
                self.onPaint?(image)
                guard checkBlank, let image,
                      let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      Self.isBlank(bitmap) else { return }
                self.onFailure()
            }
        }

        private static func isBlank(_ image: CGImage) -> Bool {
            guard let context = CGContext(data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 640,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = context.data else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 160, height: 100))
            let pixels = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt32.self), count: 160 * 100)
            return pixels.allSatisfy { $0 == pixels[0] }
        }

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
