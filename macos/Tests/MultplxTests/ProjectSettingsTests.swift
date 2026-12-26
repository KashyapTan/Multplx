import SwiftUI
import Testing
@testable import Multplx

@MainActor
@Suite(.serialized) struct ProjectSettingsTests {
    private func captureProjectView(_ name: String, host: NSView) async throws {
        guard let path = ProcessInfo.processInfo.environment["MX_PROJECT_SCREENSHOTS"] else { return }
        try await Task.sleep(for: .milliseconds(220))
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    @Test func projectSettingsFitDisplayAndZoom() async {
        for display in [CGSize(width: 800, height: 600), CGSize(width: 1440, height: 860), CGSize(width: 1920, height: 1080)] {
            for scale: CGFloat in [0.8, 1, 1.3] {
                let size = RuntimeSetup.size(on: display, scale: scale)
                #expect(size.width == display.width / scale)
                #expect(size.height == display.height / scale)
                #expect(size.width >= min(1280, floor(display.width * 0.8 / scale)))
                #expect(size.height >= min(900, floor(display.height * 0.8 / scale)))
                if display.width >= 1440 { #expect(size.width > 764 && size.height > 542) }
            }
        }
        let model = ProjectSettingsModel()
        let longPath = "/test/big/" + String(repeating: "repository/", count: 25)
        #expect(WorkspaceLocation.label(longPath) == "repository")
        #expect(WorkspaceLocation.label("/") == "Workspace")
        #expect(WorkspaceLocation.aliases(["api", "/private/project", "~/test", "file:///test", "projects/private"]) == "api")
        let first = PortfolioProject(id: "/test/a/app", name: "app", path: "/test/a/app", aliases: [], checkouts: [], registered: true)
        let second = PortfolioProject(id: "/test/b/app", name: "app", path: "/test/b/app", aliases: [], checkouts: [], registered: true)
        #expect(first.label(in: [first]) == "app")
        #expect(first.label(in: [first, second]) != second.label(in: [first, second]))
        #expect(!first.label(in: [second, first]).contains("/"))
        #expect(model.connectionIssue?.contains("Connect") == true)
        #expect(model.target == nil)
    }

    @Test func taskCheckoutNamesDistinguishDuplicateFoldersWithoutShowingPaths() throws {
        let one = NativeProject(id: "/workspace/a/app", name: "/workspace/a/app", path: "/workspace/a/app")
        let two = NativeProject(id: "/workspace/b/app", name: "app", path: "/workspace/b/app")
        let projects = [one, two]
        #expect(one.label(in: [one]) == "app")
        #expect(one.label(in: projects) != two.label(in: projects))
        #expect(!one.label(in: projects).contains("/"))
        #expect(!one.decisionLabel(ambiguous: true).contains("/"))
        var native = AgentFixture.snapshot()
        native.projects = projects
        let portfolio = try PortfolioSnapshot(native: native, home: AgentFixture.home)
        let registered = portfolio.projects.filter(\.registered)
        #expect(registered.map { $0.label(in: registered) } == projects.map { $0.label(in: projects) })
        #expect(ProjectsWidgetRow.rows(portfolio).contains { $0.project == one })
    }

    @Test func projectSettingsPickerCopiesWithoutSelectingOrShowingFolders() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let path = "/private/dev/Console Café #1/日本語/other test/"
        let project = PortfolioProject(id: "first", name: "Console", path: path,
                                       aliases: ["front-end", "/private/dev/one"], checkouts: [path], registered: true)
        var selection: String?
        let duplicate = PortfolioProject(id: "second", name: "Console", path: "/other/folder", aliases: ["legacy"], checkouts: [], registered: true)
        let workspace = Workspace(demo: true)
        let view = HostedView(ProjectChooser(projects: [project, duplicate],
            selection: Binding(get: { selection }, set: { selection = $0 }), readOnly: true,
            pasteboard: board, refresh: {}).environment(workspace.host), width: 345, height: 360)
        defer { view.close() }
        try await view.wait(for: "project list") {
            !view.views(NSScrollView.self).isEmpty
        }
        try await captureProjectView("chooser", host: view.host)
        let fields = view.views(NSTextField.self)
        #expect(!fields.contains { $0.stringValue.contains("/private") })
        let list = try #require(view.views(NSScrollView.self).first)
        let frame = list.convert(list.bounds, to: view.host)
        try view.click(CGPoint(x: frame.maxX - 12, y: frame.minY + 64))
        try await view.wait(for: "picker clipboard") { board.string(forType: .string) == path }
        #expect(selection == nil)
        try view.click(CGPoint(x: frame.midX, y: frame.minY + 64))
        try await view.wait(for: "separate selection") { selection == project.id }

        let snapshot = try #require(workspace.store.snapshot)
        let task = try #require(snapshot.tasks.first { $0.taskID == "checkout" })
        let detail = HostedView(TaskBoardCard(task: task, selected: true, toggle: {}, chat: {})
            .environment(\.accessibilityEnabled, true).astraPanel(), width: 300, height: 150)
        defer { detail.close() }
        try await detail.wait(for: "task card") {
            detail.inboxButton("task-row-" + task.key)?.accessibilityLabel?() == task.title
        }
        #expect(!detail.widgetElements().contains { $0.label.contains("/private") })
        #expect(detail.displayedText { $0 == task.project.path } == nil)
        try await captureProjectView("task", host: detail.host)
    }

    /// Git is used exclusively to construct synthetic, remote-free fixture sources.
    private func fixtureCheckout(_ root: URL, name: String) throws -> URL {
        let folder = root.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let executable = try #require(["/Library/Developer/CommandLineTools/usr/bin/git",
                                       "/Applications/Xcode.app/Contents/Developer/usr/bin/git"]
            .first { FileManager.default.isExecutableFile(atPath: $0) })
        for args in [["init", "--quiet"], ["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                                           "commit", "-q", "--allow-empty", "-m", "Base"]] {
            let git = Process()
            git.executableURL = URL(filePath: executable)
            git.arguments = args
            git.currentDirectoryURL = folder
            git.environment = ["HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1", "PATH": ""]
            try git.run()
            git.waitUntilExit()
            try #require(git.terminationStatus == 0)
        }
        return folder
    }

    @Test func projectSettingsEditLiveRegistryInDisposableHome() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        let home = root.appending(path: "Workspace")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["MX_TEST_PRIVATE_HOST"]
            ?? environment["MX_MAC_TEST_BUNDLE"].map { $0 + "/Contents/MacOS/multplx-host" })
        let transport = NativeHostPipe(home: home, executable: URL(filePath: path).resolvingSymlinksInPath())
        let host = NativeHostStore(home: home, transport: transport)
        await host.refresh()
        let target = try #require(host.snapshot?.main?.target)
        let model = ProjectSettingsModel()
        let page = ProjectSettings(model: model, home: home).environment(host).buttonStyle(AstraButtonStyle())
            .padding(12).astraPanel()
        let view = HostedView(page.environment(\.accessibilityEnabled, true), width: 880, height: 640)
        defer { view.close() }
        try await view.wait(for: "project list") { model.catalog != nil && !model.busy }
        #expect(model.connectionIssue == nil)
        #expect(model.directory.projects.isEmpty)
        try await captureProjectView("empty", host: view.host)
        try await view.clickButton("Add project")
        try await view.wait(for: "add local project") { model.edit == .register && view.window.attachedSheet != nil }
        model.input = "relative/path"
        await model.submit()
        #expect(model.error?.contains("absolute path") == true)
        model.input = root.path
        await model.submit()
        #expect(model.error != nil && model.edit == .register)
        let names = ["checkout-app", "checkout-config", "checkout-deploy", "accounts", "storefront"]
        for name in names {
            model.begin(.register)
            model.input = try fixtureCheckout(root, name: name).path
            await model.submit()
            try #require(model.error == nil)
        }
        #expect(model.directory.projects.count == 5)
        model.search = "CHECKOUT"
        #expect(model.directory.projects.count == 3)
        let member = try #require(model.directory.projects.first)
        let manage = "Manage " + model.checkoutName(member)
        let prior = model.catalog?.main?.projectID
        try await view.wait(for: "registration sheet closed") { view.window.attachedSheet == nil }
        try await view.clickButton(manage)
        try await view.wait(for: "project details") { model.inspected == member && view.window.attachedSheet != nil }
        #expect(model.catalog?.main?.projectID == prior)
        model.begin(.alias(member))
        #expect(!model.hasDraft)
        model.input = "New alias"
        #expect(model.hasDraft)
        model.closeLayer()
        #expect(model.inspected == member && !model.hasDraft)
        model.closeLayer()
        #expect(!model.showingDetails && model.search == "CHECKOUT")
        await model.use(member, target: target)
        #expect(model.catalog?.main?.projectID == member.id)
        await model.use(member, target: target, review: true)
        #expect(model.notice?.contains("Access verified at commit") == true)
        model.begin(.author(member))
        model.input = "Fixture"
        await model.submit()
        #expect(model.error != nil && model.input == "Fixture")
        model.email = "fixture@example.invalid"
        await model.submit()
        #expect(model.error == nil && model.email.isEmpty && model.input.isEmpty)
        model.begin(.clearAuthor(member))
        await model.submit()
        #expect(model.notice?.contains("cleared") == true)
        model.begin(.locate(member))
        model.input = root.appending(path: "storefront").path
        await model.submit()
        #expect(model.error != nil && model.directory.projects.contains(member))
        model.input = member.path
        await model.submit()
        #expect(model.error == nil)
        model.search = ""
        try await view.wait(for: "location saved") { view.window.attachedSheet == nil }
        #expect(!model.isCollapsed(nil))
        try await captureProjectView("projects-overview", host: view.host)
        try await view.clickButton("Ungrouped")
        try await view.wait(for: "collapsed folder group") { model.isCollapsed(nil) }
        try await view.clickButton("Ungrouped")
        try await view.wait(for: "expanded folder group") { !model.isCollapsed(nil) }
        model.begin(.create)
        model.input = "Payments"
        await model.submit()
        let group = try #require(model.groups.first)
        model.begin(.create)
        model.input = "payments"
        await model.submit()
        #expect(model.error?.contains("already exists") == true)
        model.begin(.rename(group))
        model.input = "Checkout"
        await model.submit()
        #expect(model.groups.first?.id == group.id)
        #expect(model.groups.first?.name == "Checkout")
        for project in model.directory.projects where project.name.hasPrefix("checkout-") {
            let selected = try #require(model.groups.first)
            await model.membership(selected, project, member: true, target: target)
        }
        let full = try #require(model.groups.first)
        #expect(full.projectIDs.count == 3)
        #expect(model.directory.sections.first?.projects.first?.id == member.id)
        #expect(model.directory.sections.last?.projects.count == 2)
        let outsider = try #require(model.directory.sections.last?.projects.first)
        await model.membership(group, outsider, member: true, target: target)
        #expect(model.error == NativeHostError.stale.message)
        await model.refresh()
        #expect(model.groups.first == full && model.directory.sections.last?.projects.count == 2)
        let visible = view.views(NSTextField.self).filter { !$0.isEditable }.map(\.stringValue)
        #expect(!visible.contains { $0.contains(root.path) })
        try await captureProjectView("projects", host: view.host)
        let second = ProjectSettingsModel()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let compact = HostedView(ProjectSettings(model: second, home: home, pasteboard: board)
            .environment(host).environment(\.accessibilityEnabled, true)
            .buttonStyle(AstraButtonStyle()).padding(10).astraPanel(), width: 475, height: 312)
        defer { compact.close() }
        try await compact.wait(for: "second project view") { second.catalog != nil && !second.busy }
        #expect(!second.isCollapsed(group.id))
        try await captureProjectView("compact-overview", host: compact.host)
        try await compact.clickButton("Checkout")
        try await compact.wait(for: "compact group collapsed") { second.isCollapsed(group.id) }
        second.filter = .group(group.id)
        #expect(!second.isCollapsed(group.id))
        #expect(second.directory.sections.compactMap(\.group) == [full])
        try await captureProjectView("compact", host: compact.host)
        try await compact.wait(for: "compact checkout list") {
            compact.views(NSScrollView.self).contains { $0.bounds.height > 80 }
        }
        try await compact.clickButton(manage)
        try await compact.wait(for: "compact checkout") { second.inspected == member && compact.window.attachedSheet != nil }
        let details = try #require(compact.window.attachedSheet)
        details.ignoresMouseEvents = true
        details.alphaValue = 0
        func copyButton() -> AnyObject? {
            guard let root = details.contentView else { return nil }
            root.layoutSubtreeIfNeeded()
            var seen = Set<ObjectIdentifier>()
            func find(_ nodes: [Any]) -> AnyObject? {
                for case let node as AnyObject in nodes where seen.insert(ObjectIdentifier(node)).inserted {
                    if node.accessibilityIdentifier?() == "copy-path", node.isAccessibilityEnabled?() == true { return node }
                    if let match = find(node.accessibilityChildren?() ?? []) { return match }
                }
                return nil
            }
            return find(root.accessibilityChildrenInNavigationOrder() ?? []) ?? find([root])
        }
        try await compact.wait(for: "copy checkout path") { copyButton() != nil }
        let copy = try #require(copyButton())
        try #require(copy.accessibilityPerformPress?() == true)
        try await compact.wait(for: "exact checkout path") { board.string(forType: .string) == member.path }
        second.closeLayer()
        try await compact.wait(for: "checkout details closed") { compact.window.attachedSheet == nil }
        second.begin(.delete(full))
        model.begin(.remove(full, member))
        await model.submit()
        #expect(second.needsReview)
        await second.submit()
        #expect(second.error?.contains("workspace changed") == true)
        #expect(model.groups.first?.projectIDs.count == 2)
        second.begin(nil)
        second.filter = .all
        #expect(second.isCollapsed(group.id))
        second.bind(home: root, host: host)
        #expect(second.edit == nil && second.catalog == nil && second.target == nil)
        let partial = try #require(model.groups.first)
        let next = try #require(model.directory.sections.first?.projects.first)
        model.begin(.remove(partial, next))
        #expect(model.groups.first?.projectIDs.count == 2)
        await model.submit()
        #expect(model.groups.first?.projectIDs.count == 1)
        model.begin(.delete(try #require(model.groups.first)))
        await model.submit()
        #expect(model.filter == .all && model.groups.isEmpty)
        #expect(model.directory.projects.count == names.count)
        #expect(FileManager.default.fileExists(atPath: member.path + "/.git"))
        model.begin(.alias(member))
        model.input = "accounts"
        await model.submit()
        let duplicates = model.directory.projects.filter { $0.name == "accounts" }
        #expect(Set(duplicates.map { model.checkoutName($0) }).count == 2)
        #expect(Set(duplicates.compactMap(model.directory.disambiguation)).count == 2)
        #expect(model.catalog?.main?.projectID == member.id)

        let cache = UsageCache()
        let scope = try #require(UsageCache.Scope(host: host, home: home))
        let report = try await cache.load(host: host, scope: scope, period: 7)
        #expect(Set(report.providers.map(\.id)) == ["codex", "claude", "cursor"])
        let csv = root.appending(path: "usage export.csv")
        try """
        Date,Model,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output Tokens,Total Tokens,Cost
        \(Date.now.ISO8601Format()),fixture,10,20,30,40,100,$0.35
        """.write(to: csv, atomically: true, encoding: .utf8)
        try await cache.importCursor(csv, host: host, scope: scope)
        #expect(report.series(providerID: "cursor", period: 7, cursor: cache.imported?.providers.first).totals.tokens == 100)
        cache.clearImport()
        #expect(cache.imported == nil)
        let reviewed = try #require(host.snapshot)
        try await host.stopForQuit(target: target, cursor: reviewed.cursor)
    }
}
