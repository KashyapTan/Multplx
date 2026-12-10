import Foundation
import Testing
@testable import Multplx

@Test(.enabled(if: ProcessInfo.processInfo.environment["MX_TEST_INSTALLED_CODEX_HOME"] != nil))
@MainActor func installedCodexConnectsChatToThePackagedLauncher() async throws {
    let variables = ProcessInfo.processInfo.environment
    let workspace = try #require(variables["MX_TEST_INSTALLED_CODEX_HOME"])
    let binary = try #require(variables["MX_TEST_INSTALLED_CODEX_BINARY"])
    let providerHome = try #require(variables["MX_TEST_INSTALLED_CODEX_PROVIDER_HOME"])
    let path = try #require(variables["MX_TEST_INSTALLED_CODEX_PATH"])
    let home = URL(fileURLWithPath: workspace, isDirectory: true).resolvingSymlinksInPath()
    let lab = home.deletingLastPathComponent()
    try #require(lab.lastPathComponent.hasPrefix("mx-codex-owner-live."))
    try #require(lab.deletingLastPathComponent().path == URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().path)
    try #require(home.lastPathComponent == "home")
    try #require(URL(fileURLWithPath: binary).resolvingSymlinksInPath().path == lab.path + "/runtime/target/release/mx")
    try #require(URL(fileURLWithPath: providerHome).resolvingSymlinksInPath().path == lab.path + "/codex-home")
    let environment = ["MX_HOME": workspace, "CODEX_HOME": providerHome,
                       "PATH": path, "MX_MACOS_EXECUTABLE": binary, "LC_ALL": "C"]
    let original = try #require(ChatRuntime.target(home: home))
    #expect(original.socket != nil)

    let controller = ChatController(environment: environment)
    defer { controller.configure(home: nil) }
    controller.configure(home: home)
    try #require(await chatEventually { controller.status == .ready && controller.pendingPrompts.count == 1 })
    let previousApproval = try #require(controller.pendingPrompts.first)
    #expect(previousApproval.detail?.contains("mx-session-start.sh") == true)
    #expect(controller.needsNativeInput)
    controller.reconnect()
    try #require(await chatEventually { controller.status == .ready && controller.pendingPrompts.count == 1 })
    let approval = try #require(controller.pendingPrompts.first)
    controller.resolve(previousApproval, approve: true)
    #expect(controller.pendingPrompts.count == 1)
    #expect(!FileManager.default.fileExists(atPath: home.path + "/state/.pr-check-migration-v1"))
    controller.resolve(approval, approve: true)
    controller.resolve(approval, approve: true)
    try #require(await chatEventually {
        controller.pendingPrompts.isEmpty && !controller.isWorking
            && controller.messages.contains { $0.text.contains("Fixture startup") }
    })

    let context = try #require(controller.primarySlashContext)
    guard case .model(let models) = try await context.execute(SlashInvocation("/model")) else {
        Issue.record("Codex did not expose native model choices.")
        return
    }
    let alternate = try #require(models.models.first { $0.id != models.currentModel && $0.efforts.count > 1 })
    let initialEffort = try #require(alternate.efforts.first).id
    try await models.apply(alternate, initialEffort)

    guard case .model(let effort) = try await context.execute(SlashInvocation("/effort")) else {
        Issue.record("Codex did not expose native reasoning choices.")
        return
    }
    let model = try #require(effort.models.first)
    #expect(model.id == alternate.id)
    let level = try #require(model.efforts.first { $0.id != effort.currentEffort }).id
    try await effort.apply(model, level)

    guard case .setting(let permissions) = try await context.execute(SlashInvocation("/permissions")) else {
        Issue.record("Codex did not expose native permission profiles.")
        return
    }
    let options = permissions.sections.flatMap(\.options)
    #expect(permissions.detail?.contains("Read-only filesystem.") == true)
    let next = try #require(options.first { $0.id == "permissions-:workspace" })
    #expect(next.confirmation != nil)
    try await permissions.apply(next.id)

    controller.reconnect()
    try #require(await chatEventually { controller.status == .ready && !controller.isWorking })
    let reconnected = try #require(controller.primarySlashContext)
    let discover = try #require(reconnected.capabilities)
    let capabilities = try await discover()
    #expect(capabilities.sessionID == original.thread)
    #expect(ChatRuntime.target(home: home) == original)
    #expect(controller.pendingPrompts.isEmpty)
    #expect(controller.messages.contains { $0.text.contains("Fixture startup") })
    guard case .model(let verifiedEffort) = try await reconnected.execute(SlashInvocation("/effort")),
          case .setting(let verifiedPermissions) = try await reconnected.execute(SlashInvocation("/permissions")) else {
        Issue.record("The reconnected conversation did not expose its effective settings.")
        return
    }
    #expect(verifiedEffort.currentEffort == level)
    #expect(verifiedEffort.currentModel == alternate.id)
    #expect(verifiedPermissions.sections.flatMap(\.options).first { $0.id == next.id }?.isSelected == true)
    await #expect(throws: ChatFailure.self) { try await permissions.apply(next.id) }
}
