import Foundation
import Observation

/// Settings edits only an operation that the user already reviewed in the
/// Inbox. It cannot choose a recipient, create an approval or run a request.
@MainActor @Observable
final class SecretPermissionsModel {
    enum Change: Equatable {
        case ask, always, revoke

        var title: String {
            switch self {
            case .ask: "Always ask"
            case .always: "Always allow"
            case .revoke: "Revoke"
            }
        }
    }

    let vault: WidgetSecretVault
    let record: WidgetSecretRecord
    private let visible: () -> Bool
    private let ready: () -> Bool
    private let foreground: () -> Bool
    private var request = UUID()
    private var closed = false
    private(set) var entries: [WidgetSecretPermission]?
    private(set) var selection: WidgetSecretPermission?
    private(set) var revoking = false
    private(set) var forgettingAll = false
    private(set) var saving = false
    private(set) var issue: String?

    init(vault: WidgetSecretVault, record: WidgetSecretRecord, visible: @escaping () -> Bool,
         ready: @escaping () -> Bool, foreground: @escaping () -> Bool) {
        self.vault = vault
        self.record = record
        self.visible = visible
        self.ready = ready
        self.foreground = foreground
    }

    var current: Bool { !closed && visible() }

    var change: Change? {
        guard let selection else { return nil }
        if revoking { return .revoke }
        return selection.mode == .always ? .ask : .always
    }

    var canConfirm: Bool {
        guard current, record.scope.principal != nil, !saving, let selection, let change else { return false }
        // Removing access doesn't require a running agent or a runnable program.
        return change != .always || (ready() && selection.recipient.reviewDestination != nil)
    }

    func load() async {
        guard current, !saving else { return }
        guard record.scope.principal != nil else { entries = []; return }
        let ticket = UUID()
        request = ticket
        do {
            let rows = try await vault.listAgentPermissions(for: record, in: record.scope)
            guard ticket == request, current, !Task.isCancelled else { return }
            guard Set(rows.map(\.id)).count == rows.count else { throw WidgetSecretError.stale }
            if let chosen = selection, !rows.contains(chosen) {
                selection = nil
                revoking = false
            }
            entries = rows
            issue = nil
        } catch {
            guard ticket == request, current, !Task.isCancelled else { return }
            invalidate(error)
        }
    }

    func hasNamesake(_ requester: SecretActionRequester) -> Bool {
        entries?.contains { entry in
            entry.requester.name == requester.name && entry.requester.principal != requester.principal
        } == true
    }

    func review(_ permission: WidgetSecretPermission) {
        guard current, !saving, !forgettingAll, selection == nil, entries?.contains(permission) == true else { return }
        selection = permission
        issue = nil
    }

    func reviewRevocation() {
        guard current, !saving, selection != nil else { return }
        revoking = true
    }

    func back() {
        guard !saving else { return }
        if !revoking { selection = nil }
        revoking = false
        forgettingAll = false
    }

    func close() {
        closed = true
        request = UUID()
        entries = nil
        selection = nil
        revoking = false
        forgettingAll = false
        issue = nil
    }

    func reviewForgetAll() {
        guard current, !saving, selection == nil, entries != nil else { return }
        forgettingAll = true
    }

    /// A person may remove permissions left in other sessions without
    /// discovering their recipients, count, or even whether they exist.
    func forgetAll() async {
        guard current, foreground(), !saving, forgettingAll, selection == nil, !Task.isCancelled else { return }
        request = UUID()
        saving = true
        defer { saving = false }
        do {
            try await vault.forgetAllAgentPermissions(for: record, in: record.scope)
            close()
        } catch {
            if current { invalidate(error) }
        }
    }

    /// The selected permission includes an opaque revision. The vault also
    /// checks the exact record, account, policy and current program identity
    /// at mutation time. A lock or a later edit invalidates this review.
    func apply(_ edit: Change, confirming reviewed: WidgetSecretPermission) async -> Bool {
        guard canConfirm, foreground(), !Task.isCancelled, selection == reviewed,
              change == edit, entries?.contains(reviewed) == true else { return false }
        request = UUID()
        saving = true
        defer { saving = false }
        do {
            let fresh = try await vault.listAgentPermissions(for: record, in: record.scope)
            guard current, foreground(), !Task.isCancelled, fresh.contains(reviewed),
                  edit != .always || ready() else { throw WidgetSecretError.stale }
            switch edit {
            case .ask, .always:
                try await vault.setMode(edit == .always ? .always : .ask, for: reviewed,
                                        record: record, in: record.scope)
            case .revoke:
                try await vault.revoke(reviewed, record: record, in: record.scope)
            }
            close()
            return true
        } catch {
            if current { invalidate(error) }
            return false
        }
    }

    private func invalidate(_ error: Error) {
        entries = nil
        selection = nil
        revoking = false
        forgettingAll = false
        if let error = error as? WidgetSecretError, error == .permissionStorage {
            issue = error.errorDescription
        } else {
            issue = "Couldn’t verify this permission. Check the secret and recipient, then try again."
        }
    }
}
