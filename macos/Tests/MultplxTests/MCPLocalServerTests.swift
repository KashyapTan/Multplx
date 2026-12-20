import Foundation
import Testing
@testable import Multplx

private let emptyProfiles = #"{"servers":[],"warnings":[]}"#
private let localPreview = """
{"items":[{"id":"manual","revision":"preview-1","source":"multplx","name":"example.test",
  "kind":"mcp","local_stdio":true,"autostart":false,"disabled":false,"manual":false,
  "environment":["EXAMPLE_DB","ZONE"],"source_values":true,
  "warnings":[],"detail":"node app.js","summary":"Local command","conflicts":[],"incompatible":{},
  "providers":[],"roles":[],"enabled":false,"changed":false,"saved_enabled":false,"imported":false}],
 "warnings":[]}
"""

private func exampleDraft() -> MCPDraft {
    MCPDraft(name: "example.test", remote: false, command: "node",
             arguments: [.init("app.js"), .init("--verbose"), .init("--verbose")],
             cwd: "/tmp/local tools", environment: "ZONE, EXAMPLE_DB",
             audience: LibraryAudience(destinations: ["cursor"], recipients: ["reviewer"]))
}

@Test func MCPManualLocalInputUsesNamedReferencesAndLiteralArguments() throws {
    var draft = exampleDraft()
    #expect(draft.usesLibrary && !draft.autostart)
    let request = try MCPLocalServer(draft)
    #expect(request.envVars == ["ZONE", "EXAMPLE_DB"])
    #expect(request.args == ["app.js", "--verbose", "--verbose"])
    for text in ["ZONE, ZONE", "KEY=value", "bad key", "A,", "1_KEY"] {
        draft.environment = text
        #expect(throws: WorkspaceFailure.self) { try MCPLocalServer(draft) }
    }
    draft.environment = ""
    draft.command = "./bin/serve"
    #expect(try MCPLocalServer(draft).envVars.isEmpty)
    draft.cwd = ""
    #expect(throws: WorkspaceFailure.self) { try MCPLocalServer(draft) }
    draft.cwd = "relative"
    #expect(throws: WorkspaceFailure.self) { try MCPLocalServer(draft) }
    draft.cwd = "/tmp"
    draft.audience.recipients = []
    #expect(throws: WorkspaceFailure.self) { try MCPLocalServer(draft) }
}

extension ExtensionSettingsTests {
    @Test func mcpManualLocalDefaultsToOnDemandWithoutCredentials() async throws {
        let preview = localPreview.replacingOccurrences(of: #"["EXAMPLE_DB","ZONE"]"#, with: "[]")
            .replacingOccurrences(of: #""source_values":true"#, with: #""source_values":false"#)
        let peer = ExtensionSettingsPeer([.catalog(emptyProfiles), .catalog(preview), .saved, .catalog(emptyProfiles)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        model.show(.add)
        model.draft = exampleDraft()
        model.draft.environment = ""
        await model.reviewLocal(host: host)
        await model.confirm(host: host)
        try #require(model.error == nil)
        try #require(await peer.kinds == ["mcp", "library_preview_local", "library_add_local", "mcp"])
        let add = try extensionAction(await peer.calls[2])
        let choice = try #require(add["choice"] as? [String: Any])
        #expect(choice["enabled"] as? Bool == true)
        #expect(choice["autostart"] as? Bool == false)
        #expect(choice["approve_environment"] as? Bool == false)
    }

    @Test func mcpManualLocalPreviewBindsStartupAndNamedEnvironmentToOneServer() async throws {
        let peer = ExtensionSettingsPeer([.catalog(emptyProfiles), .catalog(localPreview), .saved,
            .catalog(#"{"items":[],"warnings":[]}"#), .catalog(emptyProfiles)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        model.show(.add)
        model.draft = exampleDraft()
        model.draft.autostart = true
        await model.reviewLocal(host: host)
        try #require(model.error == nil)
        await model.confirm(host: host)
        #expect(await peer.kinds == ["mcp", "library_preview_local"])
        model.approveEnvironment = true
        model.draft = MCPDraft()
        await model.confirm(host: host)
        #expect(model.result == "Added example.test to Tool library.")
        try #require(await peer.kinds == ["mcp", "library_preview_local", "library_add_local", "library_list", "mcp"])
        let preview = try extensionAction(await peer.calls[1])
        let add = try extensionAction(await peer.calls[2])
        let server = try #require(add["server"] as? [String: Any])
        #expect((preview["server"] as? NSDictionary)?.isEqual(to: server) == true)
        #expect(server["args"] as? [String] == ["app.js", "--verbose", "--verbose"])
        #expect(server["cwd"] as? String == "/tmp/local tools")
        #expect(server["env_vars"] as? [String] == ["ZONE", "EXAMPLE_DB"])
        #expect(server["env"] == nil)
        let choice = try #require(add["choice"] as? [String: Any])
        #expect(choice["providers"] as? [String] == ["cursor"])
        #expect(choice["roles"] as? [String] == ["reviewer"])
        #expect(choice["revision"] as? String == "preview-1")
        #expect(choice["approve_environment"] as? Bool == true)
        #expect(choice["autostart"] as? Bool == true)
    }

    @Test func mcpManualLocalRequiresFreshConsentAndHonorsProviderConflicts() async throws {
        let conflict = localPreview.replacingOccurrences(of: #""incompatible":{}"#,
            with: #""incompatible":{"cursor":"Disable the conflict first."}"#)
        let peer = ExtensionSettingsPeer([.catalog(emptyProfiles), .catalog(conflict),
                                          .catalog(localPreview), .catalog(localPreview)])
        let host = await peer.connect()
        let model = MCPSettingsModel()
        await model.refresh(host: host)
        model.show(.add)
        model.draft = exampleDraft()
        await model.reviewLocal(host: host)
        #expect(model.error?.contains("Disable the conflict") == true)
        await model.reviewLocal(host: host)
        model.approveEnvironment = true
        model.show(.add)
        await model.reviewLocal(host: host)
        #expect(!model.approveEnvironment)
        model.approveEnvironment = true
        await peer.advance()
        await host.refresh()
        await model.confirm(host: host)
        #expect(model.error?.contains("changed") == true)
        #expect(await peer.kinds == ["mcp", "library_preview_local", "library_preview_local", "library_preview_local"])
    }
}
