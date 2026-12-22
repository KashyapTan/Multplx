import Foundation

extension LibraryItem {
    var isMarketplace: Bool { native?.needsInstallation == true }

    var section: LibrarySection {
        if native == nil { return imported ? .managed : .local }
        if imported || enabled || savedEnabled || exclusionRequested { return .assigned }
        if isMarketplace { return .marketplace }
        if let native, native.installed == true || native.authenticated == true || native.available {
            return .connected
        }
        return .provider
    }
}

enum LibrarySection: String, CaseIterable {
    case managed = "In Multplx"
    case assigned = "Provider assignments"
    case connected = "Installed or connected"
    case local = "Found locally"
    case provider = "Other provider tools"
    case marketplace = "Not installed"
}

/// Keep row numbers into the immutable catalog. Filtering never builds another
/// array of large item payloads, and rendering only materializes one page.
struct LibraryIndex: Sendable {
    var positions: [String: Int] = [:]
    var sources: [String] = []
    var types: [String] = []
    var savedFiles = 0
    struct Name: Hashable {
        let provider, kind, name: String
    }
    var nativeNames: [Name: [Int]] = [:]

    static func build(_ items: [LibraryItem]) async -> LibraryIndex {
        var index = Self()
        var sources = Set<String>()
        var types = Set<String>()
        for (row, item) in items.enumerated() {
            index.positions[item.id] = row
            sources.formUnion(item.sources)
            types.insert(item.typeLabel)
            if item.native == nil && item.imported { index.savedFiles += 1 }
            if let native = item.native, native.available && item.blocked == nil {
                let key = Name(provider: native.provider, kind: item.kind, name: item.name)
                index.nativeNames[key, default: []].append(row)
            }
        }
        index.sources = sources.sorted()
        index.types = types.sorted()
        return index
    }
}

struct LibraryResults: Sendable {
    static let pageSize = 60
    var rows: [Int] = []
    var selectable: [Int] = []
    var compatibleProviders = Set<String>()

    var pages: Int { (rows.count + Self.pageSize - 1) / Self.pageSize }

    func page(_ number: Int) -> ArraySlice<Int> {
        guard (0..<pages).contains(number) else { return [] }
        return rows.dropFirst(number * Self.pageSize).prefix(Self.pageSize)
    }

    static func search(_ items: [LibraryItem], source: String, query: String,
                       filters: LibraryFilters) -> LibraryResults {
        var result = Self()
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var sections: [LibrarySection: [Int]] = [:]
        for (row, item) in items.enumerated() {
            if row.isMultiple(of: 128), Task.isCancelled { return Self() }
            guard source.isEmpty || item.sources.contains(source),
                  filters.matches(item, term: term) else { continue }
            sections[item.section, default: []].append(row)
            if item.imported || !item.compatible.isEmpty {
                result.selectable.append(row)
                if !item.imported { result.compatibleProviders.formUnion(item.compatible) }
            }
        }
        result.rows = LibrarySection.allCases.flatMap { sections[$0] ?? [] }
        return result
    }

    static func backgroundSearch(_ items: [LibraryItem], source: String, query: String,
                                 filters: LibraryFilters) async -> LibraryResults {
        search(items, source: source, query: query, filters: filters)
    }
}
