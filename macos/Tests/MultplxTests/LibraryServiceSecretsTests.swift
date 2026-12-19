import Foundation
import Testing
@testable import Multplx

extension ExtensionSettingsTests {
    @Test func serviceCredentialsUseOnlyApprovedNamesAndNeverResendOnForget() async throws {
        let peer = ExtensionSettingsPeer([
            .catalog(#"{"supplied":true}"#), .catalog(#"{"supplied":false}"#)
        ])
        let host = await peer.connect()
        let target = try #require(ExtensionSettings.current(host))
        let fixture = """
        {
          "id":"files","revision":"current","name":"files","source":"codex","kind":"mcp",
          "summary":"Files","detail":"https://example.org","warnings":[],"conflicts":[],"incompatible":{},
          "disabled":false,"manual":false,"environment":["FILES_TOKEN"],"imported":true,"changed":false,
          "providers":["codex"],"roles":["researcher"],"enabled":true,"saved_enabled":true
        }
        """
        let item = try JSONDecoder().decode(LibraryItem.self, from: Data(fixture.utf8))
        let value = "synthetic-only"
        for invalid in [[:], ["OTHER_KEY": value], ["FILES_TOKEN": ""], ["FILES_TOKEN": "one\ntwo"],
                        ["FILES_TOKEN": value, "EXTRA_KEY": value]] {
            #expect(ServiceCredentials(target: target, item: item, values: invalid) == nil)
        }
        let submit = try #require(ServiceCredentials(target: target, item: item, values: ["FILES_TOKEN": value]))
        #expect(!String(reflecting: submit).contains(value))
        let forget = try #require(ServiceCredentials(target: target, item: item, values: nil))
        try await submit.send(to: host)
        try await forget.send(to: host)
        #expect(await peer.kinds == ["library_environment", "library_forget_environment"])
        let calls = await peer.calls
        let action = try extensionAction(calls[0])
        #expect(action["id"] as? String == item.id)
        #expect(action["revision"] as? String == item.revision)
        let fields = try #require(action["values"] as? [String: String])
        #expect(Array(fields.keys) == ["FILES_TOKEN"])
        #expect(try extensionAction(calls[1])["values"] == nil)
        await peer.advance()
        await host.refresh()
        await #expect(throws: NativeHostError.self) { try await submit.send(to: host) }
        #expect(await peer.calls.count == 2)
    }
}
