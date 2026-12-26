import Foundation
import Observation

/// The host resolves the reviewed profile and file. Neither paths nor instruction
/// contents belong in workspace snapshots, settings defaults or chat drafts.
@MainActor @Observable
final class PersonalInstructions {
    struct Profile: Equatable {
        let source: ProviderSignIn
        let account: String?
        let home, owner: String
        let version: String
    }

    private struct Document: Decodable, Sendable {
        let authSource: String
        let exists: Bool
        let text, revision: String
        let editable: Bool
        let reason: String?
        let limitBytes: Int

        enum CodingKeys: String, CodingKey {
            case authSource = "auth_source", exists, text, revision, editable, reason
            case limitBytes = "limit_bytes"
        }
    }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let action: Action
        struct Action: Encodable, Sendable {
            let kind, authSource: String
            var expected, text: String?
        }
    }

    private let host: NativeHostStore
    private let demo: Bool
    private var document: Document?
    private var reviewed: Profile?
    private(set) var conflict = false
    private(set) var busy = false
    private(set) var issue: String?
    private var savedProfile: Profile?
    @ObservationIgnored private var presentations: Set<UUID> = []
    @ObservationIgnored private var releaseAfterRequest = false
    var draft = ""

    init(host: NativeHostStore, demo: Bool) {
        self.host = host
        self.demo = demo
    }

    // Settings can be replaced by an external Inbox or chat route. Keep the
    // unsaved document bound to its reviewed profile in this workspace only.
    // A nested Settings sheet may still be editing when another one closes.
    func attach(_ presentation: UUID) {
        presentations.insert(presentation)
        releaseAfterRequest = false
    }

    func detach(_ presentation: UUID) {
        guard presentations.remove(presentation) != nil, presentations.isEmpty else { return }
        if busy { releaseAfterRequest = true }
        else if !hasUnsavedChanges { clear() }
    }

    private func finishRequest() {
        busy = false
        if releaseAfterRequest {
            releaseAfterRequest = false
            if !hasUnsavedChanges { clear() }
        }
    }

    private var provider: NativeProviderInfo? {
        guard !demo, host.hasLiveSnapshot else { return nil }
        return host.snapshot?.providers.first { $0.id == "codex" }
    }

    var profile: Profile? {
        guard let provider, let main = host.snapshot?.main, !main.archived,
              let version = provider.version, !version.isEmpty else { return nil }
        let source: ProviderSignIn
        switch ProviderAccount(provider).status {
        case .connected:
            guard let method = provider.accountSource,
                  method != .cli || provider.personalInstructionsApproved else { return nil }
            source = method
        case .installed, .signedOut:
            guard !provider.supportsCLILogin, provider.account == nil, provider.authSource != "cli" else { return nil }
            source = .workspace
        default: return nil
        }
        return Profile(source: source, account: provider.account, home: main.target.homeID,
                       owner: main.target.ownerID, version: version)
    }

    var unavailableReason: String? {
        guard profile == nil else { return nil }
        if demo { return "Open your workspace to edit personal instructions." }
        guard let provider else { return "Connect the workspace to check your Codex profile." }
        if provider.state == "connected", provider.accountSource == .cli, !provider.personalInstructionsApproved {
            return "To use your CLI instructions, disconnect and reconnect the CLI profile in Models & accounts."
        }
        return "Set up or verify Codex in Models & accounts to edit personal instructions."
    }

    var hasUnsavedChanges: Bool {
        guard let document else { return false }
        return !draft.utf8.elementsEqual(document.text.utf8)
    }
    var saved: Bool { savedProfile != nil && savedProfile == profile && !hasUnsavedChanges }
    var editing: Bool { document != nil }
    var locked: Bool { editing || busy }
    var profileChanged: Bool { editing && reviewed != profile }
    var limit: Int { document?.limitBytes ?? 65_536 }
    var newFile: Bool { document?.exists == false }
    var canOpen: Bool { profile != nil && !locked }
    var needsPrivateApproval: Bool {
        reviewed?.source == .workspace && reviewed?.account != nil &&
            provider?.personalInstructionsApproved == false && (document?.exists == true || !draft.isEmpty)
    }

    // Match the host's plain UTF-8 text contract without normalizing the file.
    private static func valid(_ text: String) -> Bool {
        !text.unicodeScalars.contains { scalar in
            scalar.properties.generalCategory == .control && ![9, 10, 13].contains(scalar.value)
        }
    }

    var validationError: String? {
        if draft.utf8.count > limit { return "Shorten the instructions to 64 KB or less." }
        return Self.valid(draft) ? nil : "Remove unsupported control characters before saving."
    }

    var canSave: Bool {
        guard editing, !busy, !conflict, !profileChanged, host.hasLiveSnapshot,
              validationError == nil else { return false }
        // A private user may explicitly approve an existing, unchanged file.
        return needsPrivateApproval || hasUnsavedChanges
    }

    func open() async {
        guard canOpen, let selected = profile else { return }
        await load(selected)
    }

    private func load(_ selected: Profile) async {
        busy = true
        issue = nil
        savedProfile = nil
        defer { finishRequest() }
        do {
            let file = try await read(selected)
            guard file.editable else {
                issue = file.reason == "Wait for active Codex work to finish."
                    ? Self.message("busy") : "Personal instructions are read-only. Check the file permissions and try again."
                return
            }
            reviewed = selected
            conflict = false
            document = file
            draft = file.text
        } catch {
            if !Task.isCancelled { issue = Self.message((error as? NativeHostError)?.code) }
        }
    }

    func save() async {
        guard canSave, let selected = reviewed, let document, let target = host.snapshot?.main?.target else { return }
        busy = true
        issue = nil
        defer { finishRequest() }
        let submitted = draft
        guard await host.readySnapshot(for: target)?.main?.target == target,
              draft.utf8.elementsEqual(submitted.utf8), profile == selected, !Task.isCancelled,
              validationError == nil else {
            issue = "Couldn’t verify the workspace. Your edits are still here."
            return
        }
        var received = false
        let action = Request.Action(kind: "save_personal_instructions", authSource: selected.source.rawValue,
                                    expected: document.revision, text: submitted)
        do {
            let receipt: NativeReceipt = try await host.request("settings", Request(target: target, action: action))
            received = true
            guard receipt.status == "saved", profile == selected,
                  host.snapshot?.main?.target == target else { throw NativeHostError.stale }
            let checked = try await read(selected)
            guard checked.exists, checked.editable, checked.text.utf8.elementsEqual(submitted.utf8),
                  draft.utf8.elementsEqual(submitted.utf8) else {
                throw NativeHostError.stale
            }
            self.document = checked
            savedProfile = selected
        } catch {
            let code = (error as? NativeHostError)?.code
            // Never retry a potentially completed write using an old revision.
            let uncertain = received || MutationOutcome.afterDispatch(error) == .uncertain
            conflict = code == "conflict" || code == "stale_target" || uncertain
            if conflict {
                let reason = uncertain ? "Couldn’t confirm the save." : "The file or profile changed."
                issue = reason + " Copy any edits you need, then select Revert to reopen the file."
            } else {
                issue = Self.message(code)
            }
        }
    }

    func revert() async {
        guard let document, let reviewed, !busy, !profileChanged else { return }
        if conflict {
            // An unconfirmed save may have reached disk. Retain the draft
            // until reopening the reviewed file succeeds.
            await load(reviewed)
        } else {
            draft = document.text
            issue = nil
        }
    }

    func cancel() {
        guard !busy else { return }
        clear()
    }

    private func clear() {
        document = nil
        reviewed = nil
        draft = ""
        conflict = false
        issue = nil
        savedProfile = nil
    }

    private func read(_ selected: Profile) async throws -> Document {
        struct Reply: Decodable, Sendable { let value: Document }
        guard profile == selected, let target = host.snapshot?.main?.target,
              await host.readySnapshot(for: target)?.main?.target == target,
              profile == selected else { throw NativeHostError.stale }
        let action = Request.Action(kind: "personal_instructions", authSource: selected.source.rawValue)
        let reply: Reply = try await host.request("settings", Request(target: target, action: action))
        let file = reply.value
        guard await host.readySnapshot(for: target)?.main?.target == target,
              profile == selected, file.authSource == selected.source.rawValue,
              file.limitBytes == 65_536, file.text.utf8.count <= file.limitBytes, Self.valid(file.text),
              file.exists || file.text.isEmpty, !file.editable || !file.revision.isEmpty else { throw NativeHostError.stale }
        return file
    }

    private static func message(_ code: String?) -> String {
        switch code {
        case "busy": "Wait for active Codex work to finish, then try again."
        case "unsafe": "Check file permissions. Use a plain UTF-8 AGENTS.md up to 64 KB, without links or AGENTS.override.md."
        case "unavailable": "Verify the Codex profile in Models & accounts, then try again."
        case "stale_target", "conflict": "The file or profile changed. Reopen personal instructions."
        default: "Couldn’t confirm the file. Check the workspace connection and try again."
        }
    }
}
