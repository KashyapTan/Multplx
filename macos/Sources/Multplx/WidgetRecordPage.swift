import Foundation

/// Ephemeral read only. No event markers, receipts, account changes or
/// snapshot refreshes are issued by a page reader.
struct NativeWidgetPage<Row: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    let ownerID, homeID: String
    let cursor: UInt64
    let projectID: String?
    let rows: [Row]
    let nextBefore: String?

    enum CodingKeys: String, CodingKey {
        case ownerID = "owner_id", homeID = "home_id", projectID = "project_id"
        case cursor, rows, nextBefore = "next_before"
    }

    func validate(snapshot: NativeHostSnapshot, projectID: String?, before: String?) throws {
        guard snapshot.homeID == homeID, snapshot.ownerID == ownerID, snapshot.cursor == cursor,
              self.projectID == projectID else { throw NativeHostError.stale }
        guard rows.count <= 40,
              nextBefore == nil || (nextBefore?.isEmpty == false && nextBefore != before && !rows.isEmpty)
        else { throw NativeHostError.invalidFrame }
    }
}

private struct RecordRead: Encodable, Sendable {
    let target: NativeTarget
    let projectID, before: String?
    let limit = 40
}

private struct RecordReply<Row: Codable & Equatable & Sendable>: Decodable, Sendable {
    let page: NativeWidgetPage<Row>
}

extension NativeHostStore {
    func recordPage<Row>(_ operation: String, snapshot expected: NativeHostSnapshot,
                         projectID: String?, before: String?) async throws -> NativeWidgetPage<Row> {
        try Task.checkCancellation()
        guard isReady, let target = expected.main?.target, !expected.readOnly,
              snapshot?.ownerID == expected.ownerID, snapshot?.homeID == expected.homeID,
              snapshot?.cursor == expected.cursor, snapshot?.main?.target == target,
              projectID == nil || expected.projects.contains(where: { $0.id == projectID })
        else { throw NativeHostError.stale }
        let request = RecordRead(target: target, projectID: projectID, before: before)
        // As in NativeEventFeed, finish an in-flight exchange on dismissal
        // and suppress publication. Never reconnect on behalf of a widget.
        let reply: RecordReply<Row> = try await Task { @MainActor () throws -> RecordReply<Row> in
            try await self.request(operation, request)
        }.value
        try Task.checkCancellation()
        guard isReady, let current = snapshot, current.main?.target == target,
              current.cursor == expected.cursor else { throw NativeHostError.stale }
        try reply.page.validate(snapshot: current, projectID: projectID, before: before)
        return reply.page
    }
}
