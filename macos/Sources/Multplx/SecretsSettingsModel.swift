import Foundation
import Observation

extension Workspace {
    var secretSettingsScope: WidgetSecretScope? {
        guard !demo, home == host.home, !updateHandoff, !widgets.quitting, widgetOverlay == nil else { return nil }
        return host.widgetSecretScope
    }
}

/// A separate user gesture opens each review. No route, search result or
/// ordinary widget approval can supply an address or select a secret.
enum SecretReview: Equatable {
    case add, replace(WidgetSecretRecord), authorize(WidgetSecretRecord)
    case revoke(WidgetSecretRecord), delete(WidgetSecretRecord)
    case repair(UUID)

    var record: WidgetSecretRecord? {
        switch self {
        case .add, .repair: nil
        case .replace(let item), .authorize(let item), .revoke(let item), .delete(let item): item
        }
    }
}

@MainActor @Observable
final class SecretsSettingsModel {
    /// Capture this value before queuing a mutation. The sheet keeps its ID
    /// across Back, but reviewing even the same address is a new confirmation.
    struct PresentedReview: Identifiable, Equatable, WidgetSecretRedacted {
        let id = UUID()
        let request: SecretReview
        private var step = UUID()
        fileprivate(set) var binding: WidgetSecretBinding? {
            didSet { step = UUID() }
        }

        init(_ request: SecretReview) { self.request = request }
    }

    /// An opening has its own lifetime even when the same record is reopened.
    /// Sheet callbacks consult this observable owner, never a captured view flag.
    struct Panel: Identifiable {
        enum Content {
            case unlock
            case permissions(WidgetSecretRecord)
        }

        let id = UUID()
        let content: Content
    }

    let vault: WidgetSecretVault
    let scope: WidgetSecretScope
    let ready: () -> Bool
    private let currentScope: () -> WidgetSecretScope?
    private let options: () -> [WidgetPrivateReadOption]
    private(set) var status: WidgetSecretStatus?
    private(set) var repairTicket: UUID?
    private(set) var records: [WidgetSecretRecord]?
    private(set) var saving = false
    private(set) var issue: String?
    private(set) var panel: Panel?
    private(set) var review: PresentedReview?
    private var loadID = UUID()
    var isCurrent: Bool { currentScope() == scope }

    init(scope: WidgetSecretScope, vault: WidgetSecretVault, ready: @escaping () -> Bool,
         currentScope: @escaping () -> WidgetSecretScope?, options: @escaping () -> [WidgetPrivateReadOption]) {
        self.scope = scope
        self.vault = vault
        self.ready = ready
        self.currentScope = currentScope
        self.options = options
    }

    var sources: [WidgetPrivateReadOption] {
        guard currentScope() == scope, scope.principal != nil else { return [] }
        let valid = options().filter { $0.source.valid }
        func key(_ option: WidgetPrivateReadOption) -> String {
            option.source.widgetID + "/" + option.source.name
        }
        let groups = Dictionary(grouping: valid, by: key)
        return valid.filter { groups[key($0)]?.count == 1 }
    }

    var availableOptions: [WidgetPrivateReadOption] {
        let used = Set((records ?? []).compactMap { $0.hasCurrentAccess ? $0.binding?.source : nil })
        return sources.filter { !used.contains($0.source) }
    }

    func available(_ source: WidgetSecretSource) -> Bool {
        availableOptions.contains { $0.source == source }
    }

    /// A move or disable/enable can remount unchanged widget code. Prefill
    /// only the exact previous request for this account, never a new release.
    func reconnectBinding(for record: WidgetSecretRecord) -> WidgetSecretBinding? {
        guard record.scope == scope, record.hasCurrentAccess, record.canBind,
              let binding = record.binding, binding.valid else { return nil }
        let prior = binding.source
        guard let next = availableOptions.map(\.source).first(where: { source in
            source.generation > prior.generation && source == WidgetSecretSource(
                widgetID: prior.widgetID, version: prior.version, generation: source.generation,
                digest: prior.digest, name: prior.name, fields: prior.fields
            )
        }) else { return nil }
        return WidgetSecretBinding(source: next, destination: binding.destination)
    }

    private func canConnect(_ item: WidgetSecretRecord, to binding: WidgetSecretBinding) -> Bool {
        ready() && item.canBind && binding.valid && available(binding.source)
            && (item.binding == nil || reconnectBinding(for: item) == binding)
    }

    func reviewConnection(_ binding: WidgetSecretBinding, in opened: PresentedReview) {
        guard !saving, opened == review, opened.binding == nil,
              case .authorize(let item) = opened.request, item.binding == nil else { return }
        guard canConnect(item, to: binding) else {
            issue = "This request is unavailable. Check the widget and address."
            return
        }
        issue = nil
        review?.binding = binding
    }

    func back(_ opened: PresentedReview) {
        guard !saving, opened == review else { return }
        review?.binding = nil
        issue = nil
    }

    // The picker suggests a short name that is free in the selected store.
    var names: [String] { names(temporary: false) }

    func names(temporary: Bool) -> [String] {
        let occupied = Set(records?.map { $0.alias.lowercased() } ?? [])
        return ["work", "personal", "team", "project", "test"].compactMap { base in
            (1...(occupied.count + 1)).lazy.map { $0 == 1 ? base : "\(base)-\($0)" }
                .first {
                    let alias = temporary ? WidgetSecretVault.temporaryAlias($0) : $0
                    return !occupied.contains(alias.lowercased()) && WidgetSecretVault.validAlias($0)
                }
        }
    }

    func nameAvailable(_ name: String, temporary: Bool) -> Bool {
        guard let records, names(temporary: temporary).contains(name) || WidgetSecretVault.validCustomAlias(name)
        else { return false }
        let alias = temporary ? WidgetSecretVault.temporaryAlias(name) : name
        return !records.contains { $0.alias.lowercased() == alias.lowercased() }
    }

    func load() async {
        guard currentScope() == scope else { close(); return }
        guard !saving, vault.storage != .unavailable else { return }
        let request = UUID()
        loadID = request
        do {
            let state = await vault.status(in: scope)
            let rows = try await vault.list(in: scope).filter { $0.storage != .archive || state == .unlocked }
            let repair = state == .unlocked ? await vault.agentPermissionRepair(in: scope) : nil
            guard request == loadID, !Task.isCancelled, currentScope() == scope else { return }
            if let item = review?.request.record, !rows.contains(item) { review = nil }
            if case .permissions(let item) = panel?.content, !rows.contains(item) { panel = nil }
            if case .repair(let ticket) = review?.request, ticket != repair { review = nil }
            status = state
            repairTicket = repair
            records = rows
            issue = nil
        } catch {
            guard request == loadID, !Task.isCancelled, currentScope() == scope else { return }
            status = nil
            repairTicket = nil
            records = nil
            review = nil
            panel = nil
            issue = Self.message(for: error)
        }
    }

    func present(_ content: Panel.Content) {
        guard isCurrent, !saving, panel == nil, review == nil, let records else { return }
        switch content {
        case .unlock:
            guard status == .locked else { return }
        case .permissions(let item):
            guard item.scope == scope, records.contains(item) else { return }
        }
        panel = Panel(content: content)
    }

    func isShowing(_ opened: Panel) -> Bool {
        guard isCurrent, opened.id == panel?.id else { return false }
        switch opened.content {
        case .unlock:
            // A successful unlock can update status before the await returns.
            return true
        case .permissions(let item):
            return item.scope == scope && records?.contains(item) == true
        }
    }

    func dismiss(_ opened: Panel) {
        if opened.id == panel?.id { panel = nil }
    }

    func open(_ next: SecretReview) {
        guard !saving, panel == nil, review == nil, currentScope() == scope, let records,
              next.record.map(records.contains) ?? true else { return }
        if case .repair(let ticket) = next, ticket != repairTicket { return }
        var opened = PresentedReview(next)
        if case .authorize(let item) = next, item.binding != nil {
            guard let renewal = reconnectBinding(for: item) else { return }
            opened.binding = renewal
        }
        issue = nil
        review = opened
    }

    func cancel(_ opened: PresentedReview) {
        guard !saving, review?.id == opened.id else { return }
        review = nil
        issue = nil
    }

    func close() {
        loadID = UUID()
        panel = nil
        review = nil
        status = nil
        repairTicket = nil
        records = nil
        issue = nil
    }

    func lock() async {
        guard !saving, isCurrent, status == .unlocked, review == nil, panel == nil else { return }
        close()
        saving = true
        await vault.lock()
        saving = false
        await load()
    }

    /// The vault checks record identity again at mutation time. A changed
    /// account, widget revision or source cannot inherit a pending approval.
    func apply(_ opened: PresentedReview, alias: String? = nil, input: WidgetSecretInput? = nil,
               confirming: WidgetSecretBinding? = nil, temporary: Bool = false) async {
        defer { input?.discard() }
        guard currentScope() == scope else { close(); return }
        let request = opened.request
        guard !saving, !Task.isCancelled, opened == review,
              let records, request.record.map(records.contains) ?? true else { return }
        loadID = UUID()
        saving = true
        issue = nil
        do {
            defer { saving = false }
            switch request {
            case .repair(let ticket):
                guard status == .unlocked, ticket == repairTicket else { return }
                try await vault.repairAgentPermissions(ticket, in: scope)
            case .add:
                guard WidgetSecretStorageAction(storage: vault.storage, status: status, temporary: temporary)
                        == .save(temporary: temporary),
                      let alias, nameAvailable(alias, temporary: temporary), let input else {
                    issue = "Choose another name and enter the value again."
                    return
                }
                _ = try await vault.add(alias: alias, input: input, in: scope, temporary: temporary)
            case .replace(let record):
                guard let input else { return }
                _ = try await vault.rotate(record, input: input, in: scope)
            case .authorize(let record):
                guard let binding = opened.binding, confirming == binding, canConnect(record, to: binding) else {
                    review?.binding = nil
                    issue = "The requested access is unavailable. Review the widget and try again."
                    return
                }
                _ = try await vault.bind(record, to: binding, in: scope)
            case .revoke(let record):
                _ = try await vault.revoke(record, in: scope)
            case .delete(let record):
                try await vault.delete(record, in: scope)
            }
        } catch {
            if currentScope() == scope, opened == review { issue = Self.message(for: error) }
            return
        }
        guard currentScope() == scope, opened == review else { return }
        review = nil
        await load()
    }

    static func message(for error: Error) -> String {
        if error as? WidgetSecretError == .invalidAlias {
            return "Choose a different name, then enter the value again."
        }
        return (error as? WidgetSecretError)?.errorDescription ?? "Couldn’t update secrets. Try again."
    }
}
