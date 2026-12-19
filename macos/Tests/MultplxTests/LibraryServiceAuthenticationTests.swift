import Foundation
import Testing
@testable import Multplx

extension ExtensionSettingsTests {
    @Test func libraryOAuthConsent() async throws {
        let peer = ExtensionSettingsPeer([
            .catalog(#"{"status":"busy","attempt":"fixture"}"#),
            .catalog(#"{"status":"review","issuer":"https://files.example","resource":"https://files.example/mcp","scopes":["read"],"registration":false}"#),
            .catalog(#"{"status":"busy","attempt":"fixture"}"#),
            .catalog(#"{"status":"required"}"#),
            .catalog(#"{"status":"disconnected","revoked":false}"#),
            .catalog(#"{"items":[],"warnings":[]}"#)
        ])
        let host = await peer.connect()
        let target = try #require(ExtensionSettings.current(host))
        func send(_ action: String, attempt: String? = nil, client: String? = nil) async throws -> LibraryServiceAuthentication.Result {
            try await LibraryServiceAuthentication.exchange(
                .init(action: action, attempt: attempt, clientID: client),
                host: host, target: target, id: "files", revision: "current"
            )
        }

        let start = try await send("review")
        let review = try await send("poll", attempt: start.attempt)
        #expect(review.resource == "https://files.example/mcp")
        #expect(review.scopes == ["read"])
        #expect(review.registration == false)
        #expect(await peer.kinds == ["library_auth", "library_auth"])
        let pending = try await send("authorize", attempt: start.attempt, client: "desktop")
        #expect(pending.attempt == "fixture")
        let canceled = try await send("cancel", attempt: pending.attempt)
        #expect(canceled.status == "required")
        let ended = try await send("disconnect")
        #expect(ended.revoked == false)
        let model = LibraryModel()
        await LibraryServiceAuthentication.refresh(ended, name: "files", model: model, host: host)
        #expect(model.result?.contains("Remove remaining permission") == true)
        #expect(model.catalog != nil)
        let calls = await peer.calls
        let authorize = try extensionAction(calls[2])
        #expect(authorize["id"] as? String == "files")
        #expect(authorize["revision"] as? String == "current")
        let step = try #require(authorize["step"] as? [String: String])
        #expect(step == ["action": "authorize", "attempt": "fixture", "client_id": "desktop"])
    }
}
