import Testing
import WebKit
@testable import Multplx

struct WidgetFramePolicyTests {
    @Test func documentsRequireExactPendingGetNavigationAndResponse() throws {
        let shell = try #require(WidgetFrameDocument())
        let child = try #require(WidgetFrameDocument(html: "<p>Private</p>", sdk: "init()", challenge: UUID()))
        let otherShell = try #require(WidgetFrameDocument())
        let otherChild = try #require(WidgetFrameDocument(html: "", sdk: "", challenge: UUID()))
        #expect(shell.url.host == "shell")
        #expect(child.url.host == "frame")
        #expect(shell.url != otherShell.url)
        #expect(child.url != otherChild.url)
        for document in [shell, child] {
            #expect(document.url.scheme == "mx-widget")
            #expect(UUID(uuidString: document.url.lastPathComponent) != nil)
            #expect(document.headers["Cache-Control"] == "no-store")
        }
        #expect(!String(decoding: shell.bytes, as: UTF8.self).contains("Private"))
        #expect(shell.headers["Content-Security-Policy"]?.contains("script-src 'none'") == true)
        let csp = try #require(child.headers["Content-Security-Policy"])
        for directive in ["sandbox allow-scripts", "default-src 'none'", "connect-src 'none'",
                          "frame-src 'none'", "worker-src 'none'", "form-action 'none'", "base-uri 'none'"] {
            #expect(csp.contains(directive))
        }
        #expect(!csp.contains("allow-same-origin"))
        #expect(!csp.contains("unsafe-eval"))

        var loads = WidgetFrameLoads()
        loads.insert(shell)
        loads.insert(child)
        func allow(_ request: URLRequest, main: Bool?) -> Bool {
            loads.allow(request, main: main, sourceIsMain: true, loadingShell: main == true ? shell.url : nil)
        }
        #expect(allow(URLRequest(url: otherShell.url), main: true) == false)
        #expect(allow(URLRequest(url: otherChild.url), main: false) == false)
        for value in ["file:///not-available", "https://invalid.example/", "javascript:void(0)",
                      "data:text/html,hi", "about:blank", child.url.absoluteString + "?extra"] {
            let url = try #require(URL(string: value))
            #expect(allow(URLRequest(url: url), main: false) == false)
        }
        var request = URLRequest(url: child.url)
        request.httpMethod = "POST"
        #expect(allow(request, main: false) == false)
        request.httpMethod = "GET"
        #expect(allow(request, main: nil) == false)
        #expect(allow(request, main: true) == false)
        #expect(loads.consume(request) == nil)
        #expect(allow(request, main: false) == true)
        #expect(allow(request, main: false) == false)
        #expect(loads.allowResponse(child.url, main: false) == false)
        #expect(loads.consume(request)?.bytes == child.bytes)
        #expect(loads.consume(request) == nil)
        #expect(loads.allowResponse(child.url, main: true) == false)
        #expect(loads.allowResponse(child.url, main: false) == true)
        #expect(loads.allowResponse(child.url, main: false) == false)
        #expect(allow(request, main: false) == false)
        #expect(allow(URLRequest(url: shell.url), main: true) == true)
        loads.remove(shell.url)
        #expect(loads.consume(URLRequest(url: shell.url)) == nil)
    }

    @Test(arguments: [false, true])
    func onlyNativeShellStartupAcceptsAnImplicitSource(sourceIsMain: Bool) throws {
        let shell = try #require(WidgetFrameDocument())
        let unrelated = try #require(WidgetFrameDocument())
        let child = try #require(WidgetFrameDocument(html: "", sdk: "", challenge: UUID()))
        var loads = WidgetFrameLoads()
        for document in [shell, unrelated, child] { loads.insert(document) }
        let start = URLRequest(url: shell.url)
        let frame = URLRequest(url: child.url)
        func startup(_ request: URLRequest, main: Bool?) -> Bool {
            loads.allow(request, main: main, sourceIsMain: sourceIsMain, loadingShell: shell.url)
        }
        var post = start
        post.httpMethod = "POST"
        #expect(!startup(post, main: true))
        #expect(!startup(start, main: nil))
        #expect(!startup(start, main: false))
        #expect(!startup(URLRequest(url: unrelated.url), main: true))
        #expect(!startup(frame, main: false))
        #expect(!startup(frame, main: true))
        #expect(loads.consume(start) == nil)
        #expect(startup(start, main: true))
        #expect(!startup(start, main: true))
        #expect(loads.consume(start)?.bytes == shell.bytes)
        #expect(loads.allowResponse(shell.url, main: true) == true)
        #expect(!startup(start, main: true))
        #expect(loads.allow(URLRequest(url: unrelated.url), main: true, sourceIsMain: sourceIsMain, loadingShell: nil) == false)
        #expect(loads.allow(frame, main: false, sourceIsMain: false, loadingShell: nil) == false)
        #expect(loads.consume(frame) == nil)
        #expect(loads.allow(frame, main: false, sourceIsMain: true, loadingShell: nil) == true)
        #expect(loads.consume(frame)?.bytes == child.bytes)
        #expect(loads.allowResponse(child.url, main: false) == true)
    }

    @Test func escapedEnvelopeAndLogicalContentHaveSeparateBudgets() throws {
        let limit = 128 * 1024
        let id = UUID().uuidString
        let padding = limit - #"{"method":"storage.write","args":{"value":""}}"#.utf8.count
        func message(_ size: Int) throws -> String {
            let args = #"{"value":"\#(String(repeating: "x", count: size))"}"#
            let body: [String: Any] = [
                "handle": id, "type": "request", "request": ["method": "storage.write", "args_json": args]
            ]
            return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        }
        let maximum = try message(padding)
        #expect(WidgetFrameMessage(maximum) != nil)
        #expect(try WidgetFrameMessage(message(padding + 1)) == nil)
        let padded = maximum + String(repeating: " ", count: 257 * 1024 - maximum.utf8.count)
        #expect(WidgetFrameMessage(padded) != nil)
        #expect(WidgetFrameMessage(padded + " ") == nil)
        let result = Data(("\"" + String(repeating: "x", count: limit - 2) + "\"").utf8)
        let reply = try #require(WidgetFrameMessage.reply(result))
        #expect(reply.utf8.count > limit)
        #expect(reply.utf8.count <= 257 * 1024)
        #expect(WidgetFrameMessage.reply(result + Data(" ".utf8)) == nil)
        #expect(WidgetFrameMessage.reply(Data([0xff])) == nil)
    }

    @Test func onlyReadyCanReportBoundedSourceNames() throws {
        func decode(_ names: Any, type: String = "ready") throws -> WidgetFrameMessage? {
            let frame = ["handle": UUID().uuidString, "type": type, "earlyReads": names] as [String: Any]
            return WidgetFrameMessage(String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self))
        }
        let names = ["public.air", "workspace.summary"]
        #expect(try decode(names)?.earlyReads == names)
        for kind in ["error", "heartbeat", "request"] {
            #expect(try decode(names, type: kind) == nil)
        }
        for bad in [[], ["public.air", "public.air"], ["private.a\n"], ["public.user/value"],
                    (0...8).map { "public.v\($0)" }] {
            #expect(try decode(bad) == nil)
        }
        #expect(try decode(["name": "public.air"]) == nil)
    }

    @Test func shellEnvelopeHasNoAuthorityFields() throws {
        let id = UUID().uuidString
        let body = #"{"handle":"\#(id)","type":"request","request":{"method":"storage.read","args_json":"{}"}}"#
        let data = try #require(WidgetFrameMessage(body)?.request)
        #expect(try JSONDecoder().decode([String: String].self, from: data) ==
                ["method": "storage.read", "args_json": "{}"])
        for bad in [body.replacingOccurrences(of: id, with: "unknown"),
                    body.replacingOccurrences(of: "request", with: "ready"),
                    body.replacingOccurrences(of: #""method""#, with: #""token":"bad","method""#),
                    body.replacingOccurrences(of: #""type""#, with: #""id":"bad","type""#),
                    body.replacingOccurrences(of: "{}", with: String(repeating: "x", count: 128 * 1024))] {
            #expect(WidgetFrameMessage(bad) == nil)
        }
    }
}

@Suite(.serialized) @MainActor
struct WidgetExtensionSurfaceTests {
    @MainActor private final class Session: WidgetRenderingSession {
        var title = "Sample"
        let placement = "widget"
        var preview = false
        var current = true
        var storageObserver: (@MainActor (UInt64) -> Void)?
        var html = "<main>Sample</main>"
        var calls = [Data]()
        var events = [String]()
        var hold = false
        var cancelled = false
        var acknowledge: (() async throws -> Void)?
        var perform: ((Data) async throws -> Void)?
        var result = Data(#"{"revision":0,"value":42}"#.utf8)

        func observeStorage(_ changed: (@MainActor (UInt64) -> Void)?) {
            #expect(!preview)
            storageObserver = changed
        }

        func ready(earlyReads: [String]) async throws {
            try await acknowledge?()
            events.append("ready")
        }
        func failed() { events.append("failed") }
        func disposed() { events.append("disposed") }

        func request(_ encoded: Data) async throws -> Data {
            calls.append(encoded)
            try await perform?(encoded)
            if hold {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { cancelled = Task.isCancelled; throw error }
            }
            return result
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    @Test func previewRequiresWorkingSDKAndResponsiveFrame() async throws {
        let session = Session()
        session.preview = true
        session.html = """
        <main><output></output></main>
        <script>
        multplx.initialize(async context => {
            if (!context.preview || context.surface !== "widget") throw Error();
            if (window.webkit?.messageHandlers?.multplx || window.RTCPeerConnection || navigator.geolocation)
                throw Error();
            try { await fetch("data:text/plain,blocked"); throw Error("fetch succeeded") }
            catch (e) { if (!(e instanceof TypeError)) throw e }
            try { parent.document.title = "untrusted"; throw Error() }
            catch (e) { if (!(e instanceof DOMException)) throw e }
            try { await multplx.storage.write(0, 1); throw Error("write succeeded") }
            catch (e) { if (e.message === "write succeeded") throw e }
            const read = await multplx.storage.read();
            if (read.value !== 42) throw Error();
            document.querySelector("output").value = "Ready";
        });
        </script>
        """
        try await WidgetExtensionSurface.validate(session)
        #expect(session.events == ["ready", "disposed"])
        try #require(session.calls.count == 1)
        #expect(try JSONDecoder().decode([String: String].self, from: session.calls[0]) ==
                ["method": "storage.read", "args_json": "{}"])
    }

    @Test func onlyDocumentsRequestingMontserratReceiveTheOfflineFace() async throws {
        for requested in [false, true] {
            let session = Session()
            session.preview = true
            let css = requested ? "<style>body{font:500 16px montserrat,monospace}</style>" : ""
            session.html = """
            \(css)<body>Multplx
            <script>
            multplx.initialize(async () => {
                await document.fonts.ready;
                const list = [...document.fonts];
                if (list.length !== \(requested ? 1 : 0)) throw Error();
                if (!list.length) return;
                if (list[0].status !== "loaded") throw Error();
                const ctx = document.createElement("canvas").getContext("2d");
                ctx.font = "500 64px " + list[0].family + ", monospace";
                const width = ctx.measureText("Multplx widget Wi1 267").width;
                ctx.font = "500 64px monospace";
                if (Math.abs(width - ctx.measureText("Multplx widget Wi1 267").width) < 1) throw Error();
            });
            </script>
            """
            try await WidgetExtensionSurface.validate(session)
            #expect(session.events == ["ready", "disposed"])
        }
    }

    @Test func previewStartupFailuresAndCancellationNeverActivate() async throws {
        for script in ["throw Error()", "multplx.initialize(async () => { throw Error() })",
                       "multplx.on('ready', () => setTimeout(() => { throw Error() }, 10))"] {
            let session = Session()
            session.preview = true
            session.html = "<script>\(script)</script>"
            await #expect(throws: WidgetRenderer.Failure.self) {
                try await WidgetExtensionSurface.validate(session)
            }
            #expect(session.events.suffix(2) == ["failed", "disposed"])
        }
        let blocked = Session()
        blocked.preview = true
        blocked.hold = true
        blocked.html = "<script>multplx.initialize(() => multplx.storage.read())</script>"
        let validation = Task { try await WidgetExtensionSurface.validate(blocked) }
        try await wait { blocked.calls.count == 1 }
        validation.cancel()
        await #expect(throws: (any Error).self) { try await validation.value }
        try await wait { blocked.cancelled }
        #expect(blocked.events == ["disposed"])
    }

    @Test func multipleWidgetsUseOneRendererAndIndependentOpaqueFrames() async throws {
        let viewport = WidgetViewport(frame: .init(x: 0, y: 0, width: 600, height: 300))
        let renderer = WidgetRenderer()
        defer { renderer.stop() }
        let first = Session()
        first.title = "First"
        first.html = """
        <button onclick="void multplx.storage.read()">Read</button>
        <script>
        multplx.initialize(() => {
            document.querySelector("button").click();
            for (let i = 0; i < parent.length; i++) {
                if (parent.frames[i] === window) continue;
                try { parent.frames[i].document.title = "untrusted"; throw Error() }
                catch (e) { if (!(e instanceof DOMException)) throw e }
            }
        });
        </script>
        """
        let second = Session()
        second.title = "Second"
        second.html = "<script>multplx.initialize(() => multplx.storage.read())</script>"
        let a = WidgetExtensionMount(frame: .init(x: 10, y: 15, width: 140, height: 80), session: first)
        let b = WidgetExtensionMount(frame: .init(x: 260, y: 15, width: 140, height: 80), session: second)
        renderer.update(viewport, mounts: [a, b], dark: false)
        try await wait { first.events == ["ready"] && second.events == ["ready"] && first.calls.count == 1 }
        #expect(second.calls.count == 1)
        try #require(viewport.subviews.count == 1)
        let web = try #require(viewport.subviews.first as? WKWebView)
        #expect(web.window == nil)
        #expect(!web.configuration.websiteDataStore.isPersistent)
        #expect(!web.allowsLinkPreview)
        let titles = try await web.evaluateJavaScript(
            "[...document.querySelectorAll('iframe')].map(f => f.title).join(',')"
        )
        #expect(titles as? String == "First,Second")
        let gap = viewport.convert(NSPoint(x: 200, y: 50), to: nil)
        let inside = viewport.convert(NSPoint(x: 300, y: 50), to: nil)
        #expect(viewport.hitTest(gap) == nil)
        #expect(viewport.hitTest(inside) != nil)

        renderer.update(viewport, mounts: [b], dark: true)
        #expect(first.events == ["ready", "disposed"])
        #expect(viewport.regions == [b.frame])
        #expect(viewport.subviews.first === web)
        let resized = WidgetExtensionMount(frame: b.frame.insetBy(dx: -10, dy: -5), session: second)
        renderer.update(viewport, mounts: [resized], dark: true)
        try await wait { viewport.regions == [resized.frame] }
        #expect(second.calls.count == 1)
        #expect(second.events == ["ready"])
        renderer.webViewWebContentProcessDidTerminate(web)
        #expect(second.events == ["ready", "failed", "disposed"])
        #expect(viewport.subviews.isEmpty)
        #expect(viewport.regions.isEmpty)

        let replacement = Session()
        renderer.update(viewport, mounts: [.init(frame: b.frame, session: replacement)], dark: false)
        try await wait { replacement.events == ["ready"] }
        #expect(viewport.subviews.first !== web)
        renderer.update(viewport, mounts: [], dark: false)
        #expect(replacement.events == ["ready", "disposed"])
        #expect(viewport.subviews.isEmpty)
    }

    @Test func storageEventsFollowTheCurrentReadyMountAndCoalesce() async throws {
        let viewport = WidgetViewport(frame: .init(x: 0, y: 0, width: 600, height: 300))
        let renderer = WidgetRenderer()
        defer { renderer.stop() }
        let session = Session()
        let sibling = Session()
        session.html = """
        <script>
        let ready = false;
        const revisions = [7, 10, 11];
        multplx.on("ready", () => { ready = true });
        multplx.storage.onChange((...args) => {
            if (!ready || args.length !== 1) throw Error();
            // The whole burst can coalesce if the first delivery is still in flight.
            if (args[0] === 8 && revisions[0] === 10) return;
            if (args[0] !== revisions.shift()) throw Error();
            void multplx.storage.read();
        });
        </script>
        """
        sibling.html = session.html
        let first = WidgetExtensionMount(frame: .init(x: 0, y: 0, width: 250, height: 180), session: session)
        let second = WidgetExtensionMount(frame: .init(x: 300, y: 0, width: 250, height: 180), session: sibling)
        renderer.update(viewport, mounts: [first, second], dark: false)
        let changed = try #require(session.storageObserver)
        for revision: UInt64 in [0, 4, 7, 6, .max] { changed(revision) }
        try await wait { session.calls.count == 1 && sibling.events == ["ready"] }
        for revision: UInt64 in [7, 8, 9, 10] { changed(revision) }
        try await wait { session.calls.count == 2 }
        session.current = false
        changed(12)
        session.current = true
        changed(11)
        try await wait { session.calls.count == 3 }
        #expect(session.events == ["ready"])
        #expect(sibling.calls.isEmpty)

        renderer.update(viewport, mounts: [second], dark: false)
        #expect(session.storageObserver == nil)
        changed(13)
        sibling.storageObserver?(7)
        try await wait { sibling.calls.count == 1 }
        #expect(session.events == ["ready", "disposed"])
        #expect(sibling.events == ["ready"])
        renderer.stop()
        #expect(sibling.storageObserver == nil)
    }

    @Test func onlyAConfirmedCurrentSaveConflictPreservesTheEditor() async throws {
        let viewport = WidgetViewport(frame: .init(x: 0, y: 0, width: 320, height: 180))
        let renderer = WidgetRenderer()
        defer { renderer.stop() }
        for mode in ["conflict", "revoked", "read", "unconfirmed"] {
            let session = Session()
            session.perform = { [weak session] data in
                let rpc = try JSONDecoder().decode([String: String].self, from: data)
                if mode == "unconfirmed" { throw WidgetRenderer.Failure() }
                if mode == "revoked" { session?.current = false }
                if mode == "read" || rpc["method"] == "storage.write" { throw WidgetStorageConflict() }
            }
            session.html = """
            <script>
            window.addEventListener("unhandledrejection", event => {
                if (event.reason.code === "storage_conflict") void multplx.storage.read();
            });
            multplx.on("ready", () => { void multplx.storage.\(mode == "read" ? "read()" : "write(2, 42)") });
            </script>
            """
            renderer.update(viewport, mounts: [.init(frame: viewport.bounds, session: session)], dark: false)
            if mode == "conflict" {
                try await wait { session.calls.count == 2 }
                #expect(session.events == ["ready"])
                let rpc = try JSONDecoder().decode([String: String].self, from: session.calls[1])
                #expect(rpc["method"] == "storage.read")
            } else {
                try await wait { session.events == ["ready", "failed", "disposed"] }
                #expect(session.calls.count == 1)
                #expect(session.storageObserver == nil)
            }
            renderer.stop()
        }
    }

    @Test func hostReceiptPrecedesEscapedWriteAndRoundTrip() async throws {
        let viewport = WidgetViewport(frame: .init(x: 0, y: 0, width: 320, height: 180))
        let renderer = WidgetRenderer()
        defer { renderer.stop() }
        let session = Session()
        let value = String(repeating: "\"", count: 44 * 1024)
        session.result = try JSONSerialization.data(withJSONObject: ["revision": 1, "value": value])
        var pending = false
        var granted = false
        session.acknowledge = {
            pending = true
            while !granted { try await Task.sleep(for: .milliseconds(10)) }
        }
        session.html = """
        <script>
        multplx.initialize(async () => {
            let refused = false;
            try { await multplx.storage.write(0, "too early") } catch { refused = true }
            if (!refused) throw Error();
        });
        multplx.on("ready", async () => {
            const text = '"'.repeat(44 * 1024);
            const result = await multplx.storage.write(0, text);
            if (result.value !== text || result.revision !== 1) throw Error();
            await multplx.storage.read();
        });
        </script>
        """
        renderer.update(viewport, mounts: [.init(frame: viewport.bounds, session: session)], dark: false)
        try await wait { pending }
        #expect(session.calls.isEmpty)
        #expect(session.events.isEmpty)
        granted = true
        try await wait { session.calls.count == 2 }
        #expect(session.events == ["ready"])
        let outer = session.calls[0]
        #expect(outer.count > 128 * 1024)
        #expect(outer.count <= 257 * 1024)
        let rpc = try JSONDecoder().decode([String: String].self, from: outer)
        #expect(rpc["method"] == "storage.write")
        let args = try #require(rpc["args_json"])
        #expect(args.utf8.count <= 96 * 1024)
        let decoded = try #require(JSONSerialization.jsonObject(with: Data(args.utf8)) as? [String: Any])
        #expect(decoded["value"] as? String == value)
    }

    @Test func reportsLiveBootFailureSeparatelyFromPostStartErrors() async throws {
        let viewport = WidgetViewport(frame: .init(x: 0, y: 0, width: 320, height: 180))
        let renderer = WidgetRenderer()
        defer { renderer.stop() }
        let mount = { (session: Session) in
            renderer.update(viewport, mounts: [.init(frame: viewport.bounds, session: session)], dark: false)
        }
        let preview = Session()
        preview.preview = true
        preview.html = "<script>multplx.initialize(ctx => { if (!ctx.preview) throw Error() })</script>"
        try await WidgetExtensionSurface.validate(preview)
        #expect(preview.events == ["ready", "disposed"])
        let broken = Session()
        broken.html = preview.html
        mount(broken)
        try await wait { broken.events == ["failed", "disposed"] }
        let rejected = Session()
        rejected.html = "<script>multplx.on('ready', () => multplx.storage.write(0, 42))</script>"
        rejected.acknowledge = { throw WidgetRenderer.Failure() }
        mount(rejected)
        try await wait { rejected.events == ["failed", "disposed"] }
        #expect(rejected.calls.isEmpty)
        let started = Session()
        started.html = "<script>multplx.on('ready', () => setTimeout(() => { throw Error() }, 10))</script>"
        mount(started)
        try await wait { started.events == ["ready", "failed", "disposed"] }
    }

    @Test func removalCancelsPendingHostReceipt() async throws {
        let viewport = WidgetViewport(frame: .init(x: 0, y: 0, width: 320, height: 180))
        let renderer = WidgetRenderer()
        defer { renderer.stop() }
        let session = Session()
        var pending = false
        var cancelled = false
        session.acknowledge = {
            pending = true
            do { try await Task.sleep(for: .seconds(30)) }
            catch { cancelled = Task.isCancelled; throw error }
        }
        session.html = "<script>multplx.on('ready', () => multplx.storage.write(0, 42))</script>"
        renderer.update(viewport, mounts: [.init(frame: viewport.bounds, session: session)], dark: false)
        try await wait { pending }
        renderer.update(viewport, mounts: [], dark: false)
        try await wait { cancelled }
        #expect(session.calls.isEmpty)
        #expect(session.events == ["disposed"])
    }

    @Test func ordinaryRemovalDrainsAcceptedWriteAndCancelsReads() async throws {
        let viewport = WidgetViewport(frame: .init(x: 0, y: 0, width: 320, height: 180))
        let renderer = WidgetRenderer()
        let session = Session()
        var release = false
        var completed = [String]()
        var cancelled = [String]()
        defer { release = true; renderer.stop() }
        session.perform = { data in
            let rpc = try JSONDecoder().decode([String: String].self, from: data)
            let method = try #require(rpc["method"])
            do {
                while !release { try await Task.sleep(for: .milliseconds(10)) }
                try Task.checkCancellation()
                completed.append(method)
            } catch {
                cancelled.append(method)
                throw error
            }
        }
        session.html = """
        <script>
        multplx.on("ready", () => {
            for (let i = 0; i < 6; ++i) void multplx.storage.read().catch(() => {});
            void multplx.storage.write(0, 42).catch(() => {});
        });
        </script>
        """
        renderer.update(viewport, mounts: [.init(frame: viewport.bounds, session: session)], dark: false)
        try await wait { session.calls.count == 7 }
        renderer.update(viewport, mounts: [], dark: false)
        #expect(viewport.subviews.isEmpty)
        #expect(session.events == ["ready", "disposed"])
        try await wait { cancelled.count >= 6 }
        #expect(completed.isEmpty)
        release = true
        try await wait { completed.count + cancelled.count == 7 }
        #expect(cancelled == Array(repeating: "storage.read", count: 6))
        #expect(completed == ["storage.write"])
        #expect(session.calls.count == 7)
    }

    @Test func nativeDeadlineDisposesUnresponsiveInitializer() async throws {
        let viewport = WidgetViewport(frame: .init(x: 0, y: 0, width: 320, height: 180))
        let renderer = WidgetRenderer(initializationTimeout: .milliseconds(250))
        defer { renderer.stop() }
        let session = Session()
        session.html = "<script>multplx.initialize(() => new Promise(() => {}))</script>"
        renderer.update(viewport, mounts: [.init(frame: viewport.bounds, session: session)], dark: false)
        try await wait { session.events == ["failed", "disposed"] }
        #expect(viewport.subviews.isEmpty)
    }
}
