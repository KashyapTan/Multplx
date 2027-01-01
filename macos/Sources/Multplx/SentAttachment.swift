import Foundation

/// Only the original user row supplies a target. Replays and draft archives
/// retain opaque references without acquiring a preview route.
struct SentAttachment: Encodable, Hashable, Sendable {
    let target: NativeTarget
    let messageID: String
    let attachmentID: String

    init?(target: NativeTarget, messageID: String, file: ChatAttachment) {
        guard let handle = file.reference, handle.hasPrefix("att_"), handle.utf8.count == 36,
              handle.utf8.dropFirst(4).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        self.target = target
        self.messageID = messageID
        attachmentID = handle
    }
}

extension NativeMessage {
    func canPreviewFiles(in agent: NativeAgent) -> Bool {
        !attachments.isEmpty && role == "user" && status == "completed" &&
            agent.sentFilePreviews?.contains(id) == true &&
            agent.questionAccountMatches == true && !agent.handoffPending && agent.target.taskID != "side_chat"
    }
}

extension NativeHostStore {
    func canRead(_ item: SentAttachment?) -> Bool {
        guard let item, hasLiveSnapshot, let snapshot, snapshot.ownerID == item.target.ownerID,
              let agent = snapshot.agents.first(where: { $0.id == item.target.conversationID }),
              let row = agent.messages.first(where: { $0.id == item.messageID }) else { return false }
        // A reply settling clears only the turn ID. Keep an authorized file
        // visible across that transition. Never retarget the host read.
        let current = agent.target
        guard current == item.target ||
                (item.target.turnID != nil && current.turnID == nil && current.belongsToAssignment(item.target)
                 && current.ownerID == item.target.ownerID && current.epoch == item.target.epoch
                 && current.executionID == item.target.executionID && current.sessionID == item.target.sessionID)
        else { return false }
        return row.canPreviewFiles(in: agent) && row.attachments.contains(item.attachmentID)
    }

    func preview(_ item: SentAttachment) async -> FilePreviewResult {
        guard canRead(item), await readySnapshot(for: item.target) != nil,
              canRead(item), !Task.isCancelled else { return .failure(.unavailable) }
        do {
            let reply: SentAttachmentReply = try await request("read_sent_attachment", item, decodeInBackground: true)
            guard canRead(item), !Task.isCancelled else { return .failure(.unavailable) }
            let result = await PortfolioWork.run { reply.render(for: item) }
            guard canRead(item), !Task.isCancelled else { return .failure(.unavailable) }
            return result
        } catch {
            return .failure(.unavailable)
        }
    }
}

struct SentAttachmentReply: Decodable, Sendable {
    let messageID, attachmentID, mime: String
    let data: Data

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id", attachmentID = "attachment_id", mime, data
    }

    // Never interpret links, markup or code in a sent file. The existing
    // raster decoder bounds source dimensions, pixel count and output size.
    func render(for item: SentAttachment) -> FilePreviewResult {
        guard messageID == item.messageID, attachmentID == item.attachmentID,
              data.count <= 512 * 1024 else { return .failure(.unavailable) }
        switch mime {
        case "text/plain":
            guard let text = String(data: data, encoding: .utf8),
                  !data.contains(where: { $0 < 32 && ![9, 10, 12, 13].contains($0) })
            else { return .failure(.unsupported) }
            return .text(text)
        case "image/png", "image/jpeg", "image/gif", "image/webp":
            guard let image = FilePreviewLoader.thumbnail(data) else { return .failure(.unsupported) }
            return .image(image)
        default: return .failure(.unsupported)
        }
    }
}
