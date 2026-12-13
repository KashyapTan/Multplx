import SwiftUI
import Testing
@testable import Multplx

@MainActor
extension NativeSessionTests {
    @Test func projectSettingsFitDisplayAndZoom() async {
        for display in [CGSize(width: 800, height: 600), CGSize(width: 1440, height: 860), CGSize(width: 1920, height: 1080)] {
            for scale: CGFloat in [0.8, 1, 1.3] {
                let size = RuntimeSetup.size(on: display, scale: scale)
                #expect(size.width * scale < display.width)
                #expect(size.height * scale < display.height)
                if display.width >= 1440 { #expect(size.width > 764 && size.height > 542) }
            }
        }
        let model = ProjectSettingsModel(environment: ["MX_MACOS_EXECUTABLE": "/nonexistent-test/mx", "HOME": "/test"])
        let longPath = "/test/big/" + String(repeating: "repository/", count: 25)
        #expect(model.displayPath(longPath) == "~" + longPath.dropFirst(5))
        #expect(model.displayPath("/test-2/big/repo") == "/test-2/big/repo")
        await model.run(home: nil)
        #expect(model.error?.contains("Connect") == true)
        await model.run(home: FileManager.default.temporaryDirectory)
        #expect(model.error != nil && !model.busy)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_MACOS_EXECUTABLE"] != nil))
    func projectSettingsEditLiveRegistryInDisposableHome() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let mx = try #require(ProcessInfo.processInfo.environment["MX_MACOS_EXECUTABLE"])
        let absolute = try #require(realpath(root.path, nil))
        defer { free(absolute) }
        let environment = ["HOME": String(cString: absolute), "MX_MACOS_EXECUTABLE": mx, "MX_ROOT_OVERRIDE": home.path,
                           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let model = ProjectSettingsModel(environment: environment)
        let workspace = Workspace(demo: false)
        workspace.home = home
        let size = RuntimeSetup.size(on: NSScreen.main?.visibleFrame.size, scale: 1)
        let view = HostedView(RuntimeSetup(workspace: workspace, restoreStatusItem: { "" }, projects: model),
                              width: size.width, height: size.height)
        defer { view.close() }
        func capture(_ name: String, host: NSView? = nil) async throws {
            guard let path = ProcessInfo.processInfo.environment["MX_PROJECT_SCREENSHOTS"] else { return }
            try await Task.sleep(for: .milliseconds(220))
            let host = host ?? view.host
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let data = try #require(image.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
        }
        try await view.wait(for: "navigation") { !view.views(NSScrollView.self).isEmpty }
        try await capture("workspace")
        try view.click(CGPoint(x: 52, y: 127))
        try await view.wait(for: "project list") { model.catalog != nil || model.error != nil }
        #expect(model.error == nil)
        #expect(model.catalog?.projects.isEmpty == true)
        try await capture("empty")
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
        try await capture("registered")
        try view.click(CGPoint(x: right - 175, y: 90))
        try await view.wait(for: "new group") { model.edit == .create }
        model.input = "Payments"
        try await capture("create")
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
        try view.click(CGPoint(x: right - 32, y: 364))
        try await view.wait(for: "added checkout") { model.selected?.checkoutIds.count == 1 }
        model.search = ""
        #expect(model.visibleProjects.first?.displayName == "checkout-app")
        for project in model.visibleProjects where project.displayName.hasPrefix("checkout-") && project.displayName != "checkout-app" {
            let checkout = try #require(project.checkouts.first)
            await model.run(home: home, arguments: ["group", "add", "Checkout", checkout.id])
        }
        #expect(model.selected?.checkoutIds.count == 3)
        #expect(model.displayPath(try #require(model.visibleProjects.first?.checkouts.first?.canonicalPath)) == "~/Developer/checkout-app")
        try await capture("projects")
        if ProcessInfo.processInfo.environment["MX_PROJECT_SCREENSHOTS"] != nil {
            view.window.appearance = NSAppearance(named: .aqua)
            try await capture("projects-light")
            view.window.appearance = nil
        }
        let second = ProjectSettingsModel(environment: environment)
        let compact = HostedView(ProjectSettings(model: second, home: home).buttonStyle(AstraButtonStyle())
            .padding(10).astraPanel().workspaceScale(1.3), width: 618, height: 405)
        defer { compact.close() }
        try await compact.wait(for: "second project view") { second.catalog != nil }
        second.selection = "Checkout"
        #expect(second.groups.first?.checkoutIds == model.selected?.checkoutIds)
        try await capture("compact", host: compact.host)
        second.begin(.delete("Checkout"))
        await second.submit(home: root)
        #expect(second.error?.contains("workspace changed") == true)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("data/projects.json").path))
        let member = try #require(model.visibleProjects.first { $0.displayName == "checkout-app" }?.checkouts.first)
        try view.click(CGPoint(x: right - 58, y: 364))
        try await view.wait(for: "removal confirmation") { model.edit == .remove("Checkout", member.id, member.canonicalPath) }
        #expect(model.selected?.checkoutIds.count == 3)
        try await capture("remove")
        await model.submit(home: home)
        #expect(model.selected?.checkoutIds.count == 2)
        try await view.wait(for: "restored membership controls") { view.views(NSScrollView.self).contains { $0.bounds.height <= 45 } }
        try view.click(CGPoint(x: right - 46, y: 217))
        try await view.wait(for: "group deletion confirmation") { model.edit == .delete("Checkout") }
        #expect(model.selected?.checkoutIds.count == 2)
        try await capture("delete")
        await model.submit(home: home)
        #expect(model.selection == nil && model.groups.isEmpty)
        #expect(model.visibleProjects.count == names.count)
        #expect(FileManager.default.fileExists(atPath: member.canonicalPath + "/.git"))
    }
}
