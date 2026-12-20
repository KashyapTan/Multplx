import Foundation

/// Preferences contain opaque host identifiers and the selected source only.
/// The host rechecks the saved revision, scope and exact names on every bind.
@MainActor final class LibraryBindings {
    static let shared: LibraryBindings = {
        #if !MULTPLX_UI_TESTS
        if Bundle.main.bundleURL.pathExtension == "app" {
            return LibraryBindings(defaults: .standard, vault: LibraryKeychain())
        }
        #endif
        // Fake transports never use persistent settings or the real Keychain.
        return LibraryBindings(defaults: nil, vault: LibraryKeychain())
    }()
    private let defaults: UserDefaults?
    private let vault: any LibraryVault
    private let variable: (String) -> String?

    nonisolated static func lookup(_ name: String) -> String? {
        getenv(name).flatMap { String(validatingCString: $0) }
    }

    init(defaults: UserDefaults?, vault: any LibraryVault,
         variable: @escaping (String) -> String? = LibraryBindings.lookup) {
        self.defaults = defaults
        self.vault = vault
        self.variable = variable
    }

    private struct Record: Codable, Equatable {
        let revision: String
        let project: String?
        let keychain: Bool
        var files: [String: LibraryValueFile] = [:]
    }

    private func key(_ home: String) -> String { "multplx.library.bindings.v1." + home }

    private func records(_ home: String) -> [String: Record] {
        guard let data = defaults?.data(forKey: key(home)) else { return [:] }
        return (try? JSONDecoder().decode([String: Record].self, from: data)) ?? [:]
    }

    private func set(_ record: Record?, home: String, id: String) {
        var index = records(home)
        index[id] = record
        if index.isEmpty { defaults?.removeObject(forKey: key(home)) }
        else { defaults?.set(try? JSONEncoder().encode(index), forKey: key(home)) }
    }

    func source(home: String, item: LibraryItem) -> String? {
        guard let record = records(home)[item.id], record.revision == item.revision else { return nil }
        if record.keychain { return record.files.isEmpty ? "Keychain on this Mac" : "Keychain and linked files" }
        return record.files.isEmpty ? "the app environment" : "linked files"
    }

    func files(home: String, item: LibraryItem) -> [String: LibraryValueFile] {
        guard let record = records(home)[item.id], record.revision == item.revision else { return [:] }
        return record.files
    }

    static func invalidate(home: String, ids: [String]) async -> String? {
        var notice: String?
        for id in ids {
            do { try await shared.remove(home: home, id: id) }
            catch { notice = "Automatic access was removed. Unlock your Mac and check Keychain for the previous Multplx entry." }
        }
        return notice
    }

    func remove(home: String, id: String, revision: String? = nil) async throws {
        guard let record = records(home)[id], revision == nil || record.revision == revision else { return }
        set(nil, home: home, id: id)
        if record.keychain {
            try await vault.remove(home: home, id: id, revision: record.revision)
        }
    }

    func remember(home: String, item: LibraryItem, values: [String: String],
                  files: [String: LibraryValueFile] = [:]) async throws {
        guard item.imported, item.enabled, !item.changed, item.blocked == nil,
              !values.isEmpty || !files.isEmpty, Set(values.keys).isDisjoint(with: files.keys),
              Set(values.keys).union(files.keys).isSubset(of: item.environment),
              values.isEmpty || ServiceCredentials.valid(values, required: Array(values.keys)) else { throw NativeHostError.stale }
        let record = Record(revision: item.revision, project: item.projectID, keychain: !values.isEmpty, files: files)
        set(record, home: home, id: item.id)
        guard record.keychain else { return }
        do {
            try await vault.store(home: home, id: item.id, revision: item.revision, values: values)
        } catch {
            if records(home)[item.id] == record { set(nil, home: home, id: item.id) }
            throw error
        }
    }

    private struct Request: Encodable, Sendable {
        let target: NativeTarget
        let action: List
        struct List: Encodable, Sendable {
            let kind = "library_list"
            let projectID: String?
        }
        struct Reply: Decodable, Sendable { let value: LibraryCatalog }
    }

    private static func list(host: NativeHostStore, target: NativeTarget, projectID: String?) async throws -> [LibraryItem] {
        guard ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
        let request = Request(target: target, action: .init(projectID: projectID))
        let reply: Request.Reply = try await host.request("settings", request)
        guard ExtensionSettings.current(host) == target else { throw NativeHostError.stale }
        return reply.value.items
    }

    /// Run only after a successful, explicitly approved save. A passive scan
    /// cannot opt an old service in or undo a user's Forget.
    static func changed(host: NativeHostStore, target: NativeTarget, projectID: String?, ids: [String],
                        items: [LibraryItem]? = nil) async -> (needsRefresh: Bool, notice: String?) {
        do {
            let approved: [LibraryItem]
            if let items { approved = items }
            else { approved = try await list(host: host, target: target, projectID: projectID) }
            return await shared.bind(host: host, target: target, ids: ids, items: approved)
        } catch {
            return (false, "Check credentials in the Tool Library before using this server.")
        }
    }

    func bind(host: NativeHostStore, target: NativeTarget, ids: [String], items: [LibraryItem]) async
        -> (needsRefresh: Bool, notice: String?) {
        var refreshed = false
        var notice: String?
        for item in items where ids.contains(item.id) && item.sourceValues == true && !item.environment.isEmpty
            && item.enabled && item.imported && !item.changed && item.blocked == nil {
            guard ExtensionSettings.current(host) == target, !Task.isCancelled else {
                return (refreshed, "The workspace changed. Review saved credentials in the Tool Library.")
            }
            set(Record(revision: item.revision, project: item.projectID, keychain: false),
                home: target.homeID, id: item.id)
            do {
                if try await restore(host: host, target: target, item: item) { refreshed = true }
            } catch {
                notice = "Check the requested variables for \(item.name) in the Tool Library."
            }
        }
        return (refreshed, notice)
    }

    /// At reconnect, inspect only the saved scopes with active bindings.
    func restore(host: NativeHostStore, target: NativeTarget) async {
        let index = records(target.homeID)
        for project in Set(index.values.map(\.project)) {
            guard let items = try? await Self.list(host: host, target: target, projectID: project) else { continue }
            for item in items where item.projectID == project && index[item.id]?.revision == item.revision {
                _ = try? await restore(host: host, target: target, item: item)
            }
        }
    }

    func restore(host: NativeHostStore, target: NativeTarget, item: LibraryItem) async throws -> Bool {
        let home = target.homeID
        guard let record = records(home)[item.id], record.revision == item.revision, record.project == item.projectID,
              item.kind == "mcp", item.imported, item.enabled, !item.disabled, !item.changed, item.blocked == nil,
              item.authentication != nil, !item.environment.isEmpty,
              ExtensionSettings.current(host) == target else { return false }
        let saved = record.keychain ? try await vault.load(home: home, id: item.id, revision: item.revision) : [:]
        guard records(home)[item.id] == record else { return false }
        let values = try Self.resolve(item, typed: saved, files: record.files, variable: variable)
        guard records(home)[item.id] == record,
              let request = ServiceCredentials(target: target, item: item, values: values) else { return false }
        try await request.send(to: host)
        return true
    }

    static func resolve(_ item: LibraryItem, typed: [String: String], files: [String: LibraryValueFile],
                        variable: (String) -> String? = LibraryBindings.lookup) throws -> [String: String] {
        guard Set(files.keys).isSubset(of: item.environment), item.kind == "mcp", item.imported,
              item.enabled, !item.changed, item.blocked == nil else { throw NativeHostError.stale }
        let linked = try files.mapValues { try $0.value() }
        let supplied = typed.merging(linked) { typed, _ in typed }
        return supplied.merging(environment(item, excluding: Set(supplied.keys), variable: variable)) { value, _ in value }
    }

    static func environment(_ item: LibraryItem, excluding: Set<String> = [],
                            variable: (String) -> String? = LibraryBindings.lookup) -> [String: String] {
        guard item.sourceValues == true, item.enabled, !item.changed, item.imported, item.blocked == nil else { return [:] }
        var values = [String: String]()
        for name in item.environment where !excluding.contains(name) {
            if let value = variable(name), ServiceCredentials.valid([name: value], required: [name]) {
                values[name] = value
            }
        }
        return values
    }
}
