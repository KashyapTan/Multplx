import Network
import SwiftUI
import Testing
import WebKit
@testable import Multplx
@testable import PersonalShell

/// Only the test starts listeners. Bind exclusively to disposable loopback ports.
@MainActor
private final class BrowserFixture {
    let listener: NWListener
    var requests = [String]()
    var blockedOrigin = ""
    private var ready = false

    init(ipv6: Bool = false) throws {
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host: ipv6 ? "::1" : "127.0.0.1", port: .any)
        listener = try NWListener(using: options)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state { MainActor.assumeIsolated { self?.ready = true } }
        }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
                MainActor.assumeIsolated {
                    guard let self, let data, let path = String(decoding: data, as: UTF8.self)
                        .split(separator: " ").dropFirst().first else { connection.cancel(); return }
                    self.requests.append(String(path))
                    let response = self.response(String(path))
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
        }
        listener.start(queue: .main)
    }

    func origin(_ host: String = "127.0.0.1") async throws -> String {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(15))
        }
        let port = try #require(listener.port)
        return "http://\(host):\(port)"
    }

    func response(_ path: String) -> String {
        let headers: String
        let content: String
        switch path {
        case "/one":
            headers = "200 OK\r\nSet-Cookie: fixture=one; Path=/"
            content = "<title>First</title><a href='/two'>Next</a>"
        case "/attacks":
            headers = "200 OK"
            let socket = blockedOrigin.replacingOccurrences(of: "http", with: "ws")
            content = """
            <img src="\(blockedOrigin)/image">
            <script>
              window.open('/popup', '_blank');
              fetch('\(blockedOrigin)/fetch', {mode:'no-cors'}).catch(() => {});
              new WebSocket('\(socket)/bad');
              new WebSocket('ws://' + location.host + '/live');
              document.title = window.webkit?.messageHandlers ? 'Unexpected bridge' : 'Isolated';
            </script>
            """
        case "/redirect":
            headers = "302 Found\r\nLocation: \(blockedOrigin)/redirected"
            content = ""
        case "/download":
            headers = "200 OK\r\nContent-Disposition: attachment; filename=test.html"
            content = "<title>Unexpected download</title>"
        case "/auth":
            headers = "401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"Fixture\""
            content = ""
        default:
            headers = "200 OK"
            content = "<title>Second</title>"
        }
        return "HTTP/1.1 \(headers)\r\nContent-Type: text/html\r\nContent-Length: \(content.utf8.count)\r\nConnection: close\r\n\r\n\(content)"
    }
}

@MainActor
@Suite(.serialized)
struct CompanionBrowserTests {
    @Test func companionBrowserAdmitsOnlyExplicitSites() throws {
        for input in ["file:///tmp/a", "mx-artifact://preview/a", "multplx://stop", "javascript:alert(1)",
                      "data:text/html,hello", "http://example.com", "https://a:b@example.com",
                      "https://example.com@localhost:3000", "https://%31%32%37.0.0.1:90/",
                      "https://127.1", "https://0x7f000001", "https://[::ffff:127.0.0.1]:81",
                      "http://localhost", "https://localhost", "http://localhost:0", "http://localhost:65536",
                      "http://localhost:8080.evil.test", "http://localhost:8080\\@example.com", "localhost:3000"] {
            #expect(CompanionBrowserAddress(input) == nil, "Rejected \(input)")
        }
        let https = try #require(CompanionBrowserAddress("https://EXAMPLE.com:443/report?q=1#anchor"))
        #expect(https.origin == "https://example.com")
        #expect(https.permits(URL(string: "https://example.com/path")))
        for url in ["http://example.com", "https://example.com.evil.test/", "https://other.test",
                    "https://example.com:8443", "https://localhost:8443/", "http://127.0.0.1:3000/"] {
            #expect(!https.permits(URL(string: url)))
        }
        let preview = try #require(CompanionBrowserAddress("http://[::1]:8123"))
        #expect(preview.isLocal)
        #expect(preview.permits(URL(string: "http://[::1]:8123/path")))
        #expect(!preview.permits(URL(string: "http://[::1]:8124/path")))
    }

    // An early clean exit in a GUI test can truncate the entire SwiftPM report.
    // Keep WebKit in a fresh process per case. Require normal exit and a receipt
    // emitted only after all checks and deferred window/listener cleanup return.
    private enum Exercise: String, Codable { case mounted, previews, policy, userLinks }

    private static func checkInChild(_ exercise: Exercise) async throws {
        let result = try await #require(processExitsWith: .success, observing: [\.standardOutputContent]) { [exercise = exercise as Exercise] in
            switch exercise {
            case .mounted: try await CompanionBrowserTests.exerciseMountedBrowser()
            case .previews: try await CompanionBrowserTests.exerciseIsolatedPreviews()
            case .policy: try await CompanionBrowserTests.exerciseRequestPolicy()
            case .userLinks: try await CompanionBrowserTests.exerciseUserLinks()
            }
            print("Completed browser checks: \(exercise.rawValue)")
        }
        let receipt = "Completed browser checks: \(exercise.rawValue)"
        let completed = String(decoding: result.standardOutputContent, as: UTF8.self)
            .split(separator: "\n").contains(Substring(receipt))
        #expect(completed, "Browser test exited before finishing its checks and teardown")
    }

    @Test func companionBrowserRequiresExplicitNavigationAndReleasesHiddenContent() async throws {
        try await Self.checkInChild(.mounted)
    }

    private static func exerciseMountedBrowser() async throws {
        let server = try BrowserFixture()
        defer { server.listener.cancel() }
        let address = try await server.origin() + "/one"
        let tabs = CompanionBrowserTabs()
        defer { tabs.clear() }
        let page = tabs.current
        let host = HostedView(CompanionBrowserView(tabs: tabs).disabled(false), width: 400, height: 400)
        defer { host.close() }
        try await host.wait(for: "address field") { host.views(NSTextField.self).contains(where: \.isEditable) }
        let field = try #require(host.views(NSTextField.self).first { $0.isEditable })
        host.window.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(address, replacementRange: NSRange(location: 0, length: 0))
        try await host.wait(for: "address binding") { page.input == address }
        try #require(page.selected == nil && page.view == nil && !page.loading)
        try #require(server.requests.isEmpty)

        // SwiftUI submission, cold WebKit setup and title delivery are separate
        // events. Require each to make progress and surface a failed visit early.
        func waitForVisit(_ phase: String, until ready: () -> Bool) async throws {
            try await host.wait(for: phase) { page.error != nil || ready() }
            try #require(page.error == nil, "Browser failed during \(phase)")
        }
        editor.insertNewline(nil)
        try await waitForVisit("address submission") { page.selected?.url.absoluteString == address }
        try await waitForVisit("WebKit mount") { !host.views(WKWebView.self).isEmpty }
        let web = try #require(host.views(WKWebView.self).first)
        try #require(web === page.view)
        try await waitForVisit("loopback request") { server.requests.contains("/one") }
        try await waitForVisit("navigation and visible page title") {
            !page.loading && host.views(WKWebView.self).first === web && web.title == "First"
        }
        host.window.makeFirstResponder(web)
        host.host.rootView = CompanionBrowserView().disabled(true)
        try await host.wait(for: "hidden page") { host.views(WKWebView.self).isEmpty }
        try #require(host.window.firstResponder !== web)
        host.host.rootView = CompanionBrowserView().disabled(false)
        try await host.wait(for: "same page") { host.views(WKWebView.self).first === web }
        try #require(server.requests.filter { $0 == "/one" }.count == 1)
    }

    @Test func companionBrowserRendersPreviewsAndIsolatesTabs() async throws {
        try await Self.checkInChild(.previews)
    }

    private static func exerciseIsolatedPreviews() async throws {
        let host = HostedView(CompanionBrowserView(), width: 340, height: 310)
        defer { host.close() }
        try #require(host.views(WKWebView.self).isEmpty)
        let server = try BrowserFixture()
        let ipv6 = try BrowserFixture(ipv6: true)
        defer { server.listener.cancel(); ipv6.listener.cancel() }
        let origin = try await server.origin()
        let page = CompanionBrowserPage()
        let other = CompanionBrowserPage()
        defer { page.discard(); other.discard() }
        page.input = origin + "/one"
        page.visit()
        other.input = origin + "/two"
        other.visit()
        // WKWebView can publish its title after the navigation delegate has
        // received didFinish. Observe both signals on each independent tab.
        try await host.wait(for: "both preview titles") {
            !page.loading && !other.loading && page.view?.title == "First" && other.view?.title == "Second"
        }
        try #require(page.error == nil)
        try #require(other.error == nil)
        let view = try #require(page.view)
        let store = view.configuration.websiteDataStore
        let second = try #require(other.view)
        try #require(!store.isPersistent)
        try #require(store !== second.configuration.websiteDataStore)
        try #require(view.title == "First")
        try #require(second.title == "Second")
        try #require(await store.httpCookieStore.allCookies().map(\.name) == ["fixture"])
        try #require(await second.configuration.websiteDataStore.httpCookieStore.allCookies().isEmpty)
        page.input = origin + "/two"
        page.visit()
        try await host.wait(for: "history") { page.back && view.title == "Second" }
        view.goBack()
        try await host.wait(for: "back") { page.forward && view.title == "First" }
        view.goForward()
        try await host.wait(for: "forward") { !page.forward && view.title == "Second" }
        page.discard()
        try #require(page.view == nil)
        try #require(page.input.isEmpty)
        try #require(view.navigationDelegate == nil)
        for address in [try await server.origin("localhost"), try await ipv6.origin("[::1]")] {
            page.input = address + "/two"
            page.visit()
            try await host.wait(for: address) { !page.loading && page.view?.title == "Second" }
            try #require(page.error == nil)
            try #require(page.view?.title == "Second")
        }
        try #require(await store.httpCookieStore.allCookies().isEmpty)
        try #require(other.view === second)
    }

    @Test func companionBrowserBlocksCrossOriginRequestsAndRecovers() async throws {
        try await Self.checkInChild(.policy)
    }

    private static func exerciseRequestPolicy() async throws {
        let host = HostedView(CompanionBrowserView())
        defer { host.close() }
        let server = try BrowserFixture()
        let blocked = try BrowserFixture()
        defer { server.listener.cancel(); blocked.listener.cancel() }
        let origin = try await server.origin()
        server.blockedOrigin = try await blocked.origin()
        let page = CompanionBrowserPage()
        defer { page.discard() }
        page.input = origin + "/attacks"
        page.visit()
        try await host.wait(for: "same-origin reload handshake and page title") {
            server.requests.contains("/live") && !page.loading && page.view?.title == "Isolated"
        }
        try #require(page.view?.title == "Isolated")
        try #require(!server.requests.contains("/popup"))
        for path in ["/redirect", "/download", "/auth"] {
            page.input = origin + path
            page.visit()
            // The listener records the request before sending its response.
            // A reused web view can still be idle until its delegate runs.
            try await host.wait(for: "warning and settled navigation for \(path)") {
                server.requests.contains(path) && page.error != nil && !page.loading
            }
            try #require(page.error != nil, "Missing warning for \(path)")
        }
        page.input = origin + "/two"
        page.visit()
        try await host.wait(for: "recovered page") { page.view?.title == "Second" && !page.loading }
        try #require(page.error == nil)
        try #require(blocked.requests.isEmpty)
        page.input = server.blockedOrigin + "/cancelled"
        page.visit()
        page.stop()
        try #require(!page.loading)
        try #require(page.view == nil)
    }
}

extension CompanionBrowserTests {
    @Test func userLinksPreserveDraftAndRetainOnlyUntilTabClose() async throws {
        try await Self.checkInChild(.userLinks)
    }

    private static func exerciseUserLinks() async throws {
        let server = try BrowserFixture()
        defer { server.listener.cancel() }
        let origin = try await server.origin()
        let tools = CompanionToolsState()
        let tabs = tools.browser
        defer { tabs.clear() }
        let draft = tabs.current
        draft.input = "https://example.test/unsent"
        let invalid = try #require(URL(string: "multplx://stop"))
        #expect(!CompanionBrowserLink.allows(invalid))
        #expect(!tabs.open(invalid))
        #expect(server.requests.isEmpty)
        #expect(tabs.current === draft)
        let url = try #require(URL(string: origin + "/one"))
        #expect(CompanionBrowserLink.allows(url))
        try #require(tabs.open(url))
        tools.open(.browser)
        let host = HostedView(CompanionBrowserView(tabs: tabs), width: 840, height: 550)
        defer { host.close() }
        let page = tabs.current
        #expect(page !== draft)
        try await host.wait(for: "explicitly requested page") { page.shareableURL == url }
        let original = try #require(page.view)
        #expect(page.shareableURL == url)
        tools.visible = false
        tools.open(.github)
        tools.open(.browser)
        #expect(tabs.current === page)
        #expect(page.view === original)
        #expect(server.requests.filter { $0 == "/one" }.count == 1)
        page.input = origin + "/two"
        #expect(page.shareableURL == nil)
        #expect(server.requests.filter { $0 == "/two" }.isEmpty)
        tabs.select(0)
        #expect(tabs.current.input == "https://example.test/unsent")
        tabs.select(20)
        #expect(tabs.current === draft)
        tabs.close(page)
        tabs.close(page)
        #expect(page.view == nil)
        #expect(original.navigationDelegate == nil)
        #expect(tabs.current === draft)
        tabs.add()
        tabs.close(draft)
        #expect(tabs.index == 0)
        tabs.close(tabs.current)
        #expect(tabs.pages.count == 1)
        #expect(tabs.current.input.isEmpty)
        #expect(tools.shells.sessions.isEmpty)
    }

    @Test func browserDraftHandoffExcludesCredentialsAndPrivateParameters() throws {
        for raw in ["https://user:secret@example.test/path", "https://example.test/?token=x",
                    "https://example.test/#fragment", "file:///private/path", "http://example.test/"] {
            let url = try #require(URL(string: raw))
            #expect(!CompanionBrowserLink.canShare(url))
        }
        let safe = try #require(URL(string: "https://example.test/path"))
        #expect(CompanionBrowserLink.canShare(safe))
    }
}

extension CompanionBrowserTests {
    @Test func modalSwitchingKeepsTheWorkspaceInert() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = Workspace(demo: true, host: NativeHostStore(home: home))
        let tools = workspace.companionTools
        let sheet = HostedView(CompanionToolSheet(workspace: workspace), width: 900, height: 630)
        defer { sheet.close() }
        try await sheet.wait(for: "browser without initial navigation") {
            sheet.views(NSTextField.self).contains(where: \.isEditable)
        }
        let original = tools.browser.current
        original.input = "https://example.test/unsubmitted"
        workspace.openBrowserLink(try #require(URL(string: "https://example.test/")))
        #expect(original.selected == nil)
        #expect(tools.browser.pages.count == 1)
        #expect(sheet.views(WKWebView.self).isEmpty)

        // Restoring a presentation cannot authorize launching a new shell.
        tools.selection = .terminal
        try await sheet.wait(for: "address field detached") {
            !sheet.views(NSTextField.self).contains(where: \.isEditable)
        }
        #expect(tools.shells.current == nil)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { tools.shells.shutdown(); try? FileManager.default.removeItem(at: directory) }
        try tools.shells.open(ShellLaunch(directory: directory, home: directory))
        let session = try #require(tools.shells.current)
        try await sheet.wait(for: "terminal view") {
            sheet.views(ShellTerminal.self).first === session.terminal
        }
        workspace.showGitHubPanel()
        try await sheet.wait(for: "terminal view detached") { sheet.views(ShellTerminal.self).isEmpty }
        #expect(tools.visible)
        #expect(tools.selection == .github)
        #expect(tools.shells.current === session)
        #expect(!session.process.closed)
        #expect(tools.browser.current === original)
        #expect(original.input == "https://example.test/unsubmitted")
    }
}
