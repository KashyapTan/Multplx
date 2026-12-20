import SwiftUI
import Testing
@testable import Multplx

@MainActor @Test func recoveryCopiesTheFolderAndOpaqueReportEntriesSeparately() async throws {
    let path = "/fixture/Example #1/Recovered"
    let issue = "Checkout or disk changed at \(path). Expected original disk."
    let record = "Example · managed · \(path) · Git /fixture/other/…"
    let preview = LegacyPreview(path: path, digest: String(repeating: "a", count: 64),
                                homes: 1, projects: 2, tasks: 3, files: 4, blockers: [issue],
                                records: [record], canImport: false)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let view = HostedView(VStack { LegacyInspection(preview: preview, pasteboard: board) }
        .environment(\.accessibilityEnabled, true), width: 620, height: 360)
    defer { view.close() }
    try await view.wait(for: "recovery warning") {
        view.widgetElements().contains { $0.label.contains("Archiving is blocked") || $0.value.contains("Archiving is blocked") }
    }
    #expect(!view.widgetElements().contains { $0.id == "copy-report-entry" })
    try await view.pressWidget("Copy inspected workspace path")
    try await view.wait(for: "inspected path") { board.string(forType: .string) == path }
    try await view.pressWidget("Review recovery")
    try await view.pressWidget("Copy reported issue 1")
    try await view.wait(for: "original issue") { board.string(forType: .string) == issue }
    try await view.pressWidget("Copy reported record 1")
    try await view.wait(for: "original record") { board.string(forType: .string) == record }
    #expect(view.displayedText { $0.contains("/fixture/") } == nil)
    let exported = try JSONDecoder().decode(LegacyPreview.self, from: JSONEncoder().encode(preview))
    #expect(exported.blockers == [issue] && exported.records == [record] && exported.path == path)
}

@Test func legacyBlockedOrMalformedReportsCannotOfferImport() throws {
    let digest = String(repeating: "0a", count: 32)
    func preview(_ id: String, _ approved: Bool, _ blockers: [String]) -> LegacyPreview {
        .init(path: "/selected", digest: id, homes: 65, projects: 1, tasks: 5, files: 78,
              blockers: blockers, records: [], canImport: approved)
    }
    #expect(!preview(digest, false, []).eligible)
    #expect(!preview(digest, true, ["Unverified writer"]).eligible)
    #expect(!preview(digest.uppercased(), true, []).eligible)
    #expect(!preview("../", true, []).eligible)
    let bytes = try JSONEncoder().encode(preview(digest, true, []))
    #expect(try JSONDecoder().decode(LegacyPreview.self, from: bytes).eligible)
    let data = try JSONEncoder().encode(LegacyAction(kind: "rollback_legacy", digest: digest))
    let actual = try JSONDecoder().decode([String: String].self, from: data)
    #expect(actual == ["kind": "rollback_legacy", "digest": digest])
}

private actor LegacyPeer: NativeHostTransport {
    private var revision = 1
    private(set) var operations: [String] = []

    func changeOwnerRevision() { revision += 1 }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: Any])
        let target: [String: Any] = [
            "home_id": "home", "owner_id": "owner", "epoch": 2, "conversation_id": "main",
            "task_id": "main", "attempt_id": "attempt", "generation": 1, "revision": revision, "execution_id": "execution"
        ]
        var response: [String: Any] = ["v": 1, "id": id]
        if body["op"] as? String == "settings" {
            let action = try #require(body["action"] as? [String: String])
            let kind = try #require(action["kind"])
            operations.append(kind)
            let actual = try #require(body["target"] as? NSDictionary)
            #expect(actual.isEqual(to: target))
            if kind == "legacy_status" {
                response["type"] = "settings"
                response["value"] = ["status": "archived", "message": "Verified", "digest": action["digest"] ?? ""]
            } else {
                response["type"] = "receipt"
                response["status"] = "saved"
                response["cursor"] = revision
                response["message"] = "Accepted"
            }
        } else {
            response["type"] = "snapshot"
            let agent: [String: Any] = ["target": target, "provider": "codex", "name": "Main",
                                        "role": "orchestrator", "state": "idle"]
            response["snapshot"] = ["home_id": "home", "owner_id": "owner", "cursor": revision,
                                    "service": "foreground", "read_only": false, "observed_at_ms": 1, "agents": [agent]]
        }
        return try JSONSerialization.data(withJSONObject: response)
    }
}

@MainActor @Test func legacyConsentUsesOriginalOwnerAndNeverRetriesAnArchive() async throws {
    let peer = LegacyPeer()
    let host = NativeHostStore(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                               transport: peer)
    await host.refresh()
    let selected = try #require(host.snapshot?.main?.target)
    let request = LegacyAction(kind: "import_legacy", path: "/selected", digest: String(repeating: "a", count: 64))
    await peer.changeOwnerRevision()
    await host.refresh()
    do {
        _ = try await request.perform(host, target: selected)
        Issue.record("An outdated consent was accepted.")
    } catch { #expect(error as? NativeHostError == .stale) }
    #expect(await peer.operations.isEmpty)
    let archived = try await request.perform(host, target: host.snapshot?.main?.target)
    #expect(archived.status == "archived")
    #expect(await peer.operations == ["import_legacy", "legacy_status"])
}
