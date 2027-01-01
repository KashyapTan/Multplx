import SwiftUI
import WebKit

/// A native session is the only source of identity and authority. The handle
/// seen by the shell lives for a single mount, separately from the host token.
@MainActor protocol WidgetRenderingSession: AnyObject {
    var title: String { get }
    var placement: String { get }
    var html: String { get }
    var preview: Bool { get }
    var current: Bool { get }
    func observeStorage(_ changed: (@MainActor (UInt64) -> Void)?)
    func request(_ encoded: Data) async throws -> Data
    func ready(earlyReads: [String]) async throws
    func failed()
    func disposed()
}

extension WidgetExtensionSession: WidgetRenderingSession {}

struct WidgetExtensionMount {
    let frame: CGRect
    let session: any WidgetRenderingSession

    var validFrame: Bool {
        !frame.isEmpty && !frame.isInfinite && frame.minX.isFinite && frame.minY.isFinite &&
            frame.maxX.isFinite && frame.maxY.isFinite
    }
}

@MainActor struct WidgetExtensionSurface: NSViewRepresentable {
    nonisolated static let maximumFrames = 32
    let mounts: [WidgetExtensionMount]

    func makeCoordinator() -> WidgetRenderer { WidgetRenderer() }

    func makeNSView(context: Context) -> WidgetViewport { WidgetViewport() }

    func updateNSView(_ view: WidgetViewport, context: Context) {
        context.coordinator.update(view, mounts: mounts, dark: context.environment.colorScheme == .dark)
    }

    static func dismantleNSView(_ view: WidgetViewport, coordinator: WidgetRenderer) {
        coordinator.stop()
    }

    /// Detached, short-lived renderer. The trusted SDK reports first render,
    /// then a later heartbeat. A load event, timeout or crash cannot activate.
    static func validate(_ session: any WidgetRenderingSession) async throws {
        guard session.preview else { throw WidgetRenderer.Failure() }
        let renderer = WidgetRenderer()
        let view = WidgetViewport(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        defer {
            renderer.stop()
            withExtendedLifetime(view) {}
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                renderer.preview = continuation
                renderer.update(view, mounts: [.init(frame: view.bounds, session: session)],
                                dark: view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
            }
            try Task.checkCancellation()
        } onCancel: {
            Task { @MainActor in renderer.stop() }
        }
    }
}

/// Keep native chrome, resize handles and other tiles outside the exact
/// displayed rectangles. A transparent page alone still captures clicks.
final class WidgetViewport: NSView {
    override var isFlipped: Bool { true }
    private(set) var regions: [CGRect] = []

    func clip(to frames: [CGRect]) {
        regions = frames
        wantsLayer = true
        let path = CGMutablePath()
        path.addRects(frames)
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = path
        layer?.mask = mask
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard regions.contains(where: { $0.contains(local) }) else { return nil }
        return super.hitTest(point)
    }
}

private final class WidgetBrowser: WKWebView {
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { false }
}

@MainActor final class WidgetRenderer: NSObject, WKNavigationDelegate, WKUIDelegate,
                                      WKURLSchemeHandler, WKScriptMessageHandlerWithReply {
    struct Failure: Error {}

    private static let handler = "multplx"
    private let world = WKContentWorld.world(name: "Multplx.Widgets")
    private weak var viewport: WidgetViewport?
    private weak var browser: WidgetBrowser?
    private var shell: URL?
    private var navigation: WKNavigation?
    private var loaded = false
    private var loads = WidgetFrameLoads()
    private var slots: [String: Slot] = [:]
    private var dark = false
    private var rendering = false
    private var dirty = false
    private var displayed: [String: CGRect] = [:]
    private var startup: Task<Void, Never>?
    fileprivate var preview: CheckedContinuation<Void, Error>?

    private let initializationTimeout: Duration

    init(initializationTimeout: Duration = .seconds(10)) {
        self.initializationTimeout = initializationTimeout
    }

    @MainActor private final class Slot {
        let session: any WidgetRenderingSession
        let handle = UUID().uuidString
        let challenge = UUID()
        let url: URL
        var frame: CGRect
        var ready = false
        var storageRevision: UInt64 = 0
        var notifyingStorage = false
        var receipt: Task<Void, Never>?
        var timeout: Task<Void, Never>?
        struct Pending {
            let task: Task<Void, Never>
            let reply: @MainActor (Any?, String?) -> Void
            var saving = false
        }
        var requests: [UUID: Pending] = [:]
        var bucket = ContinuousClock.now
        var calls = 0

        init?(_ mount: WidgetExtensionMount, sdk: String, loads: inout WidgetFrameLoads) {
            session = mount.session
            frame = mount.frame
            guard let document = WidgetFrameDocument(html: mount.session.html, sdk: sdk, challenge: challenge)
            else { return nil }
            url = document.url
            loads.insert(document)
        }

        func descriptor(dark: Bool) -> [String: Any] {
            [
                "handle": handle, "challenge": challenge.uuidString, "url": url.absoluteString,
                "title": session.title, "x": frame.minX, "y": frame.minY,
                "width": frame.width, "height": frame.height,
                "context": ["preview": session.preview, "theme": dark ? "dark" : "light",
                            "surface": session.placement] as [String: Any]
            ]
        }

        func admit() -> Bool {
            let now = ContinuousClock.now
            if now - bucket >= .seconds(1) { calls = 0; bucket = now }
            guard requests.count < 8, calls < 24 else { return false }
            calls += 1
            return true
        }

        func dispose(failed: Bool) {
            if !session.preview { session.observeStorage(nil) }
            timeout?.cancel()
            receipt?.cancel()
            receipt = nil
            // Detach every reply immediately. The session owns the drain and
            // authorization checks for saves already submitted to it.
            let pending = requests.values
            requests.removeAll()
            for request in pending {
                if failed || !request.saving { request.task.cancel() }
                request.reply(nil, "Inactive widget")
            }
            if failed { session.failed() }
            session.disposed()
        }
    }

    private static let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module

    private static func script(_ name: String) -> String? {
        guard let url = bundle.url(forResource: name, withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8), !source.isEmpty else { return nil }
        return source
    }

    private static let sdk = script("WidgetSDK")
    // Native process fonts do not propagate to opaque child documents.
    // Load only when the document requests Montserrat. Decode the pinned
    // subset in that frame, with no font URL or change to its CSP.
    private static let sdkWithMontserrat: String? = {
        guard let sdk, let url = bundle.url(forResource: "Montserrat-Latin", withExtension: "woff2",
                                            subdirectory: "Fonts"),
              let data = try? Data(contentsOf: url), data.count <= 60 * 1024,
              data.starts(with: "wOF2".utf8) else { return sdk }
        return """
        (() => {
            try {
                const raw = '\(data.base64EncodedString())';
                const bytes = Uint8Array.fromBase64 ? Uint8Array.fromBase64(raw)
                    : Uint8Array.from(atob(raw), ch => ch.charCodeAt(0));
                const face = new FontFace('Montserrat', bytes.buffer, {weight:'100 900', display:'swap'});
                document.fonts.add(face);
                face.loaded.catch(() => document.fonts.delete(face));
            } catch { /* Keep the document's fallback fonts. */ }
        })();
        \(sdk)
        """
    }()

    private static let shellScript = script("WidgetShell")
    private static let rules = Task { @MainActor in
        try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "Multplx.WidgetIsolation.v1", encodedContentRuleList: WidgetFrameDocument.rules
        )
    }

    func update(_ view: WidgetViewport, mounts: [WidgetExtensionMount], dark: Bool) {
        guard !mounts.isEmpty else { stop(); return }
        viewport = view
        dirty = dirty || self.dark != dark
        self.dark = dark
        for (handle, slot) in slots where !mounts.contains(where: { $0.session === slot.session }) {
            remove(handle, failed: false)
        }
        for mount in mounts {
            if let existing = slots.values.first(where: { $0.session === mount.session }) {
                guard mount.validFrame else { remove(existing.handle, failed: true); continue }
                if existing.frame != mount.frame { existing.frame = mount.frame; dirty = true }
                continue
            }
            let html = mount.session.html
            guard slots.count < WidgetExtensionSurface.maximumFrames, mount.validFrame, html.utf8.count <= 192 * 1024,
                  mount.session.preview == (preview != nil),
                  let sdk = html.range(of: "Montserrat", options: .caseInsensitive) == nil
                      ? Self.sdk : Self.sdkWithMontserrat,
                  let slot = Slot(mount, sdk: sdk, loads: &loads) else {
                mount.session.failed()
                mount.session.disposed()
                continue
            }
            slots[slot.handle] = slot
            if !slot.session.preview {
                slot.session.observeStorage { [weak self, weak slot] revision in
                    guard let self, let slot, slots[slot.handle] === slot, slot.session.current,
                          revision > slot.storageRevision, revision <= 9_007_199_254_740_991 else { return }
                    slot.storageRevision = revision
                    notifyStorage(slot)
                }
            }
            arm(slot, after: initializationTimeout)
            dirty = true
        }
        guard !slots.isEmpty else { stop(); return }
        if browser == nil, startup == nil {
            startup = Task { [weak self] in
                let list = try? await Self.rules.value
                guard !Task.isCancelled, let self else { return }
                guard let list, let script = Self.shellScript else { stop(failed: true); return }
                start(list: list, script: script)
            }
        }
        render()
    }

    private func start(list: WKContentRuleList, script: String) {
        guard let viewport else { stop(); return }
        guard let document = WidgetFrameDocument() else { stop(failed: true); return }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = false
        if preview != nil { configuration.preferences.inactiveSchedulingPolicy = .none }
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.setURLSchemeHandler(self, forURLScheme: WidgetFrameDocument.scheme)
        let controller = configuration.userContentController
        controller.add(list)
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: world))
        controller.addScriptMessageHandler(self, contentWorld: world, name: Self.handler)
        // CSP connect-src does not cover peer connections. Lock those and
        // permission-prompt APIs before any authored code, including in frames.
        let restrictions = """
        for (const key of ['RTCPeerConnection','webkitRTCPeerConnection','WebTransport',
                           'Notification','PaymentRequest','ApplePaySession','open','print',
                           'SpeechRecognition','webkitSpeechRecognition','speechSynthesis']) {
            Object.defineProperty(globalThis, key, {value: undefined, configurable: false, writable: false});
        }
        for (const key of ['geolocation','mediaDevices','clipboard','credentials','share']) {
            Object.defineProperty(Navigator.prototype, key, {value: undefined, configurable: false, writable: false});
        }
        """
        controller.addUserScript(WKUserScript(source: restrictions, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: .page))
        let view = WidgetBrowser(frame: viewport.bounds, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.underPageBackgroundColor = .clear
        view.allowsLinkPreview = false
        view.allowsMagnification = false
        view.allowsBackForwardNavigationGestures = false
        view.autoresizingMask = [.width, .height]
        view.unregisterDraggedTypes()
        view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        viewport.clip(to: [])
        viewport.addSubview(view)
        browser = view
        shell = document.url
        loads.insert(document)
        navigation = view.load(URLRequest(url: document.url))
        if navigation == nil { stop(failed: true) }
    }

    /// Keep one transaction in flight. Rapid resizing coalesces to the newest
    /// bounds and can never replay an old mount's document or bridge handle.
    private func render() {
        guard dirty, loaded, let browser else { return }
        clip()
        guard !rendering else { return }
        let frames = slots.mapValues(\.frame)
        // Establish a predictable initial keyboard and accessibility order.
        let descriptors = slots.values.sorted {
            ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX)
        }.map { $0.descriptor(dark: dark) }
        rendering = true
        dirty = false
        browser.callAsyncJavaScript("return globalThis.multplx.render(mounts)",
                                    arguments: ["mounts": descriptors], in: nil, in: world) {
            [weak self, weak browser] result in
            guard let self, let browser, browser === self.browser else { return }
            rendering = false
            guard case .success(let value) = result, value as? Bool == true else { stop(failed: true); return }
            displayed = frames
            if dirty { render() } else { clip() }
        }
    }

    /// Keep just the newest revision during startup or an in-flight delivery.
    /// The native reload action remains available even if the event is lost.
    private func notifyStorage(_ slot: Slot) {
        let revision = slot.storageRevision
        guard revision > 0, !slot.notifyingStorage, slot.ready, slots[slot.handle] === slot,
              !slot.session.preview, slot.session.current,
              loaded, let browser, let shell, browser.url == shell else { return }
        slot.notifyingStorage = true
        browser.callAsyncJavaScript("return globalThis.multplx.storageChanged(handle, revision)",
                                    arguments: ["handle": slot.handle, "revision": NSNumber(value: revision)],
                                    in: nil, in: world) { [weak self, weak browser, weak slot] _ in
            guard let self, let browser, browser === self.browser,
                  let slot, slots[slot.handle] === slot else { return }
            slot.notifyingStorage = false
            if slot.storageRevision > revision { notifyStorage(slot) }
        }
    }

    /// While resizing, show only the overlap between acknowledged and current
    /// bounds for each handle. Retired frames immediately lose their regions.
    private func clip() {
        let visible = displayed.compactMap { handle, frame -> CGRect? in
            guard let current = slots[handle] else { return nil }
            let region = current.frame.intersection(frame)
            return region.isEmpty ? nil : region
        }
        if viewport?.regions != visible { viewport?.clip(to: visible) }
    }

    private func remove(_ handle: String, failed: Bool) {
        guard let slot = slots.removeValue(forKey: handle) else { return }
        loads.remove(slot.url)
        slot.dispose(failed: failed)
        dirty = true
    }

    private func fail(_ handle: String) {
        remove(handle, failed: true)
        if slots.isEmpty { stop() }
        else { render() }
    }

    private func arm(_ slot: Slot, after duration: Duration) {
        slot.timeout?.cancel()
        slot.timeout = Task { [weak self, handle = slot.handle] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.fail(handle)
        }
    }

    func stop(failed: Bool = false) {
        startup?.cancel()
        startup = nil
        loaded = false
        dirty = false
        rendering = false
        displayed = [:]
        navigation = nil
        shell = nil
        loads = WidgetFrameLoads()
        let old = slots
        slots.removeAll()
        for slot in old.values { slot.dispose(failed: failed) }
        preview?.resume(throwing: Failure())
        preview = nil
        if let view = browser {
            browser = nil
            view.configuration.userContentController.removeAllScriptMessageHandlers()
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.stopLoading()
            view.callAsyncJavaScript("globalThis.multplx?.dispose()", arguments: [:], in: nil,
                                     in: world, completionHandler: nil)
            view.removeFromSuperview()
        }
        viewport?.clip(to: [])
        viewport = nil
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler reply: @escaping @MainActor (Any?, String?) -> Void) {
        let info = message.frameInfo
        guard let browser, loaded, let shell, message.webView === browser,
              controller === browser.configuration.userContentController, message.name == Self.handler,
              message.world === world, info.isMainFrame, info.request.url == shell, browser.url == shell,
              info.securityOrigin.protocol == WidgetFrameDocument.scheme, info.securityOrigin.host == "shell",
              let event = WidgetFrameMessage(message.body), let slot = slots[event.handle] else {
            reply(nil, "Inactive widget")
            return
        }
        switch event.kind {
        case .error:
            reply(WidgetFrameMessage.ok, nil)
            fail(event.handle)
        case .ready:
            guard !slot.ready, slot.receipt == nil else { reply(nil, "Duplicate ready"); return }
            // A live boot is provisional until the host records it. Keep the
            // startup deadline and deny effects while that receipt is pending.
            slot.receipt = Task { [weak self, weak slot] in
                guard let slot, !Task.isCancelled else { reply(nil, "Inactive widget"); return }
                do { try await slot.session.ready(earlyReads: event.earlyReads) }
                catch {
                    reply(nil, "Widget startup failed")
                    if !Task.isCancelled { self?.fail(event.handle) }
                    return
                }
                guard let self, !Task.isCancelled, slots[event.handle] === slot else {
                    reply(nil, "Inactive widget")
                    return
                }
                slot.receipt = nil
                slot.ready = true
                if !slot.session.preview { arm(slot, after: .seconds(18)) }
                reply(WidgetFrameMessage.ok, nil)
                notifyStorage(slot)
            }
        case .heartbeat:
            guard slot.ready else { reply(nil, "Not ready"); return }
            reply(WidgetFrameMessage.ok, nil)
            if let continuation = preview {
                preview = nil
                continuation.resume()
            } else { arm(slot, after: .seconds(18)) }
        case .request:
            guard let request = event.request,
                  event.method == "storage.read" || (slot.ready && !slot.session.preview),
                  slot.admit() else { reply(WidgetFrameMessage.denied, nil); return }
            let id = UUID()
            let task = Task { [weak self, weak slot] in
                guard let slot, !Task.isCancelled, slot.requests[id] != nil else { return }
                slot.requests[id]?.saving = event.method == "storage.write"
                let response: String?
                do {
                    response = WidgetFrameMessage.reply(try await slot.session.request(request))
                } catch is WidgetStorageConflict where event.method == "storage.write" && !slot.session.preview {
                    response = WidgetFrameMessage.storageConflict
                } catch let delay as WidgetReviewDelay where !slot.session.preview {
                    response = WidgetFrameMessage.reviewDelayed(delay)
                } catch let missing as WidgetMissingPermission where event.method == "data.read" && !slot.session.preview {
                    response = WidgetFrameMessage.missingPermission(missing)
                } catch {
                    response = nil
                }
                guard let pending = slot.requests.removeValue(forKey: id) else { return }
                guard let response, !Task.isCancelled, self?.slots[event.handle] === slot, slot.session.current else {
                    pending.reply(WidgetFrameMessage.denied, nil)
                    return
                }
                pending.reply(response, nil)
            }
            slot.requests[id] = .init(task: task, reply: reply)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard webView === browser, let shell, action.navigationType == .other, !action.shouldPerformDownload,
              loads.allow(action.request, main: action.targetFrame?.isMainFrame,
                          sourceIsMain: action.sourceFrame.isMainFrame, loadingShell: loaded ? nil : shell)
        else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard webView === browser, response.canShowMIMEType, response.response.mimeType == "text/html",
              loads.allowResponse(response.response.url, main: response.isForMainFrame) else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard webView === browser, let doc = loads.consume(task.request),
              let response = HTTPURLResponse(url: doc.url, statusCode: 200, httpVersion: nil,
                                             headerFields: doc.headers) else {
            task.didFailWithError(URLError(.unsupportedURL))
            return
        }
        // No async work or callbacks outlive this synchronous scheme task.
        task.didReceive(response)
        task.didReceive(doc.bytes)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? { nil }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === browser, navigation === self.navigation, webView.url == shell else { return }
        loaded = true
        render()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === browser, navigation === self.navigation { stop(failed: true) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        if webView === browser, navigation === self.navigation { stop(failed: true) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === browser { stop(failed: true) }
    }
}
