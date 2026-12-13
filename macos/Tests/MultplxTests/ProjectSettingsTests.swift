import SwiftUI
import Testing
@testable import Multplx

@MainActor
extension NativeSessionTests {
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
                #expect(size.width * scale <= display.width * 0.9)
                #expect(size.height * scale <= display.height * 0.9)
                #expect(size.width >= min(1280, floor(display.width * 0.8 / scale)))
                #expect(size.height >= min(900, floor(display.height * 0.8 / scale)))
                if display.width >= 1440 { #expect(size.width > 764 && size.height > 542) }
            }
        }
        let model = ProjectSettingsModel(environment: ["MX_MACOS_EXECUTABLE": "/nonexistent-test/mx", "HOME": "/test"])
        let longPath = "/test/big/" + String(repeating: "repository/", count: 25)
        #expect(WorkspaceLocation.label(longPath) == "repository")
        #expect(WorkspaceLocation.label("/") == "Workspace")
        #expect(WorkspaceLocation.aliases(["api", "/private/project", "~/test", "file:///test", "projects/private"]) == "api")
        let first = PortfolioProject(id: "/test/a/app", name: "app", path: "/test/a/app", aliases: [], checkouts: [], registered: true)
        let second = PortfolioProject(id: "/test/b/app", name: "app", path: "/test/b/app", aliases: [], checkouts: [], registered: true)
        #expect(first.label(in: [first]) == "app")
        #expect(first.label(in: [first, second]) != second.label(in: [first, second]))
        #expect(!first.label(in: [second, first]).contains("/"))
        let linked = RegisteredProjects.Project.Checkout(checkoutId: "linked", canonicalPath: "/private/test/link")
        let project = RegisteredProjects.Project(projectId: "one", displayName: "app", aliases: [],
            checkouts: [linked, .init(checkoutId: "source", canonicalPath: "/private/app")])
        #expect(model.checkoutName(project, linked).hasPrefix("app · link · "))
        #expect(!model.checkoutName(project, linked).contains("/"))
        await model.run(home: nil)
        #expect(model.error?.contains("Connect") == true)
        await model.run(home: FileManager.default.temporaryDirectory)
        #expect(model.error != nil && !model.busy)
    }

    @Test func projectSettingsPickerCopiesWithoutSelectingOrShowingFolders() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let path = "/private/dev/Console Café #1/日本語/other test/"
        let project = PortfolioProject(id: "first", name: "Console", path: path,
                                       aliases: ["front-end", "/private/dev/one"], checkouts: [path], registered: true)
        var selection: String?
        let duplicate = PortfolioProject(id: "second", name: "Console", path: "/other/folder", aliases: ["legacy"], checkouts: [], registered: true)
        let view = HostedView(ProjectChooser(projects: [project, duplicate],
            selection: Binding(get: { selection }, set: { selection = $0 }), readOnly: true,
            pasteboard: board, refresh: {}), width: 345, height: 360)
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

        let workspace = Workspace(demo: true)
        let snapshot = try #require(workspace.store.snapshot)
        let task = try #require(snapshot.tasks.first { $0.taskID == "checkout" })
        let detail = HostedView(TaskDetail(task: task, snapshot: snapshot, readOnly: true, reply: { _ in }, open: { _ in },
            message: { _ in }, showAgent: { _ in }, showTask: { _ in }).astraPanel(), width: 810, height: 660)
        defer { detail.close() }
        try await detail.wait(for: "project in task") {
            detail.views(NSTextField.self).contains { $0.stringValue == task.title }
        }
        #expect(!detail.views(NSTextField.self).contains { $0.stringValue == task.project.path })
        try await captureProjectView("task", host: detail.host)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_MACOS_EXECUTABLE"] != nil))
    func projectSettingsEditLiveRegistryInDisposableHome() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let mx = try #require(ProcessInfo.processInfo.environment["MX_MACOS_EXECUTABLE"])
        let environment = ["HOME": root.path, "MX_MACOS_EXECUTABLE": mx, "MX_ROOT_OVERRIDE": home.path,
                           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let model = ProjectSettingsModel(environment: environment)
        let workspace = Workspace(demo: false, settingsEnvironment: environment)
        workspace.home = home
        let size = RuntimeSetup.size(on: NSScreen.main?.visibleFrame.size, scale: 1)
        let view = HostedView(RuntimeSetup(workspace: workspace, restoreStatusItem: { "" }, projects: model),
                              width: size.width, height: size.height)
        defer { view.close() }
        try await view.wait(for: "navigation") { !view.views(NSScrollView.self).isEmpty }
        try await captureProjectView("workspace", host: view.host)
        try view.click(CGPoint(x: 52, y: 127))
        try await view.wait(for: "project list") { model.catalog != nil || model.error != nil }
        #expect(model.error == nil)
        #expect(model.catalog?.projects.isEmpty == true)
        try await captureProjectView("empty", host: view.host)
        let right = view.host.bounds.maxX - 24
        try view.click(CGPoint(x: right - 60, y: 90))
        try await view.wait(for: "add local project") { model.edit == .register }
        model.input = "relative/path"
        await model.submit(home: home)
        #expect(model.error?.contains("absolute path") == true)
        model.input = root.path
        await model.submit(home: home)
        #expect(model.error != nil && model.edit == .register)
        let names = ["checkout-app", "checkout-config", "checkout-deploy", "accounts", "storefront"]
        let developer = root.appendingPathComponent("Developer")
        try FileManager.default.createDirectory(at: developer, withIntermediateDirectories: true)
        for name in names {
            let path = developer.appendingPathComponent(name).path
            for args in [["init", "--quiet", path],
                         ["-C", path, "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                          "commit", "-q", "--allow-empty", "-m", "Base"]] {
                _ = try await ChatRuntime.command(URL(fileURLWithPath: "/usr/bin/git"), args, environment: environment)
            }
            model.begin(.register)
            model.input = path
            await model.submit(home: home)
            #expect(model.error == nil)
        }
        #expect(model.visibleProjects.count == names.count)
        model.search = "CHECKOUT"
        #expect(model.visibleProjects.count == 3)
        model.search = ""
        try await captureProjectView("registered", host: view.host)
        try view.click(CGPoint(x: right - 175, y: 90))
        try await view.wait(for: "new group") { model.edit == .create }
        model.input = "Payments"
        try await captureProjectView("create", host: view.host)
        try await view.wait(for: "group name field") { view.views(NSTextField.self).contains { $0.stringValue == "Payments" } }
        try view.click(CGPoint(x: right - 42, y: 196))
        try await view.wait(for: "saved group") { model.selection == "Payments" }
        model.begin(.create)
        model.input = "payments"
        await model.submit(home: home)
        #expect(model.error?.contains("already exists") == true)
        model.begin(.rename("Payments"))
        model.input = "Checkout"
        await model.submit(home: home)
        #expect(model.selection == "Checkout")
        model.search = "checkout-app"
        try await view.wait(for: "single visible checkout") { view.views(NSTextField.self).contains { $0.stringValue == "checkout-app" } }
        try view.click(CGPoint(x: right - 32, y: 341))
        try await view.wait(for: "added checkout") { model.selected?.checkoutIds.count == 1 }
        model.search = ""
        #expect(model.visibleProjects.first?.displayName == "checkout-app")
        for project in model.visibleProjects where project.displayName.hasPrefix("checkout-") && project.displayName != "checkout-app" {
            let checkout = try #require(project.checkouts.first)
            await model.run(home: home, arguments: ["group", "add", "Checkout", checkout.id])
        }
        #expect(model.selected?.checkoutIds.count == 3)
        let visible = view.views(NSTextField.self).filter { !$0.isEditable }.map(\.stringValue)
        #expect(!visible.contains { $0.contains("/Developer/") })
        try await captureProjectView("projects", host: view.host)
        if ProcessInfo.processInfo.environment["MX_PROJECT_SCREENSHOTS"] != nil {
            view.window.appearance = NSAppearance(named: .aqua)
            try await captureProjectView("projects-light", host: view.host)
            view.window.appearance = nil
        }
        let second = ProjectSettingsModel(environment: environment)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let compact = HostedView(ProjectSettings(model: second, home: home, pasteboard: board).buttonStyle(AstraButtonStyle())
            .padding(10).astraPanel().workspaceScale(1.3), width: 618, height: 405)
        defer { compact.close() }
        try await compact.wait(for: "second project view") { second.catalog != nil }
        second.selection = "Checkout"
        #expect(second.groups.first?.checkoutIds == model.selected?.checkoutIds)
        try await captureProjectView("compact", host: compact.host)
        // The compact fixture is 618 points wide with 130% zoom. Wait for
        // the membership picker and click the icon beside the first member.
        try await compact.wait(for: "compact checkout list") {
            compact.views(NSScrollView.self).contains { $0.bounds.height > 100 }
        }
        await Task.yield()
        try compact.click(CGPoint(x: 182, y: 228))
        let path = try #require(second.visibleProjects.first?.checkouts.first?.canonicalPath)
        try await compact.wait(for: "exact checkout path") { board.string(forType: .string) == path }
        try await captureProjectView("copied", host: compact.host)
        second.begin(.delete("Checkout"))
        await second.submit(home: root)
        #expect(second.error?.contains("workspace changed") == true)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("data/projects.json").path))
        let member = try #require(model.visibleProjects.first { $0.displayName == "checkout-app" }?.checkouts.first)
        try view.click(CGPoint(x: right - 58, y: 348))
        try await view.wait(for: "removal confirmation") { model.edit == .remove("Checkout", member.id, "checkout-app") }
        #expect(model.selected?.checkoutIds.count == 3)
        try await captureProjectView("remove", host: view.host)
        await model.submit(home: home)
        #expect(model.selected?.checkoutIds.count == 2)
        try await view.wait(for: "restored membership controls") { view.views(NSScrollView.self).contains { $0.bounds.height <= 45 } }
        try view.click(CGPoint(x: right - 46, y: 217))
        try await view.wait(for: "group deletion confirmation") { model.edit == .delete("Checkout") }
        #expect(model.selected?.checkoutIds.count == 2)
        try await captureProjectView("delete", host: view.host)
        await model.submit(home: home)
        #expect(model.selection == nil && model.groups.isEmpty)
        #expect(model.visibleProjects.count == names.count)
        #expect(FileManager.default.fileExists(atPath: member.canonicalPath + "/.git"))
    }
}
