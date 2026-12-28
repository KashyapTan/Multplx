import Foundation

extension NativeAgent {
    var handoffModel: String? { preferences?.model ?? requestedModel ?? actualModel }

    /// Display continuity only. A changed provider without a new committed
    /// handoff must still detach the old graph selection from the live chat.
    func receivedHandoff(from previous: NativeAgent) -> Bool {
        guard target.taskID != "main", let handoffID, !handoffID.isEmpty, handoffID != previous.handoffID,
              target.executionID != previous.target.executionID, target.belongsToAssignment(previous.target),
              target.ownerID == previous.target.ownerID, target.epoch == previous.target.epoch,
              parentID != nil, parentID == previous.parentID,
              role == previous.role, projectID == previous.projectID else { return false }
        return true
    }
}

/// Freeze the source when the picker opens. Streaming text can change, but
/// the exact turn, assignment and preferences may never be silently replaced.
struct AgentHandoff: Identifiable, Sendable {
    static let noteLimit = 4_096
    let source: NativeAgent
    var id: NativeTarget { source.target }
    var stopsLiveTurn: Bool {
        id.turnID?.isEmpty == false && !id.executionID.isEmpty &&
            (source.state == "busy" || source.state == "blocked")
    }

    init?(_ source: NativeAgent) {
        guard source.target.taskID != "main", source.role != "orchestrator",
              let parent = source.parentID, !parent.isEmpty, parent != source.id,
              source.canHandoff || source.handoffUnavailable != nil || source.handoffPending else { return nil }
        self.source = source
    }

    func current(in snapshot: NativeHostSnapshot?) -> NativeAgent? {
        guard let snapshot, !snapshot.readOnly, snapshot.ownerID == id.ownerID,
              let live = snapshot.settingsAgent(id), live.sameRecipient(as: source),
              live.handoffID == source.handoffID, live.handoffModel == source.handoffModel,
              live.preferences?.revision == source.preferences?.revision else { return nil }
        return live
    }

    func destinations(in snapshot: NativeHostSnapshot) -> [ModelEditor.ProviderOption] {
        guard let live = current(in: snapshot), live.canHandoff, !live.handoffPending,
              !live.archived, live.preferences != nil else { return [] }
        return ChatHarness.allCases.compactMap { harness in
            guard let info = snapshot.providers.first(where: { $0.id == harness.rawValue }),
                  info.roles?.contains(live.role) == true, !info.executionBlocked,
                  info.denialExpiry() == nil else { return nil }
            let sameAccount = info.id == live.provider && !live.handoffAccountChanged
            let option = ModelEditor.ProviderOption(harness, info: info, excluding: sameAccount ? live.handoffModel : nil)
            return option.models.isEmpty ? nil : option
        }
    }

    struct Selection: Equatable, Sendable {
        var choice: ModelChoice
        let provider: NativeProviderInfo

        func matches(_ option: ModelEditor.ProviderOption) -> Bool {
            guard option.id == choice.harness, option.models.contains(choice.model), let info = option.info,
                  provider.matchesModelReview(info), choice.supportsOptions(in: info) else { return false }
            return choice.effort == "default" || choice.efforts(in: info).contains(choice.effort)
        }
    }

    /// No defaults, permissions, existing approvals, draft or transcript
    /// travel with this write. The host builds the bounded continuation.
    struct Request: Encodable, Sendable {
        let target: NativeTarget
        let revision: UInt64
        let provider, account, model: String
        let effort: String?
        let options: [String: String]?
        let note: String?
    }

    func request(_ selection: Selection, note: String, in snapshot: NativeHostSnapshot) -> Request? {
        let direction = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard direction.utf8.count <= Self.noteLimit, let revision = source.preferences?.revision,
              let account = selection.provider.account,
              destinations(in: snapshot).contains(where: selection.matches) else { return nil }
        let choice = selection.choice
        return Request(target: id, revision: revision, provider: selection.provider.id, account: account,
                       model: choice.model, effort: choice.effort == "default" ? nil : choice.effort,
                       options: choice.options, note: direction.isEmpty ? nil : direction)
    }
}
