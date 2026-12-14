import Foundation
import Testing
@testable import Multplx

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
