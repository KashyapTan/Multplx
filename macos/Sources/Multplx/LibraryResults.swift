import CryptoKit
import Foundation

extension LibraryItem {
    var isMarketplace: Bool { native?.needsInstallation == true }

    /// A provider can load a tool without a saved assignment. A tool that
    /// still needs assignment must remain selectable even when installed.
    var alreadyAvailable: Bool {
        let inherited = effective?["assigned"]?.isEmpty == false
        if effective?.isEmpty == false { return effective?["available"]?.isEmpty == false || inherited }
        return native?.hasExclusions != true && (active || (native?.available == true &&
            native?.selectable == false && !exclusionRequested && blocked == nil))
    }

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
    private var duplicateNames = Set<String>()
    private var duplicateOrigins = Set<String>()
    var sources: [String] = []
    var types: [String] = []
    var savedFiles = 0
    struct Name: Hashable {
        let provider, kind, name: String
    }
    var nativeNames: [Name: [Int]] = [:]

    struct ControlIdentity: Equatable {
        let label: String
        let suffix: String
    }

    private static func caption(_ item: LibraryItem) -> String {
        let source = item.native != nil ? "Native" : item.source == "multplx" ? "Multplx" : "Local"
        return "\(item.name), \(item.originLabel), \(source)"
    }

    /// Detect collisions across the whole inventory, including other pages.
    /// Host IDs and project paths are opaque to the accessibility tree.
    func controlIdentity(_ item: LibraryItem, projectID: String?) -> ControlIdentity {
        let project = item.native == nil ? item.projectID : projectID
        let caption = Self.caption(item)
        let label = caption + (project == nil ? ", Workspace" : ", Project")
        guard duplicateNames.contains(item.name) else { return ControlIdentity(label: label, suffix: item.name) }
        let fields = [item.id, item.kind, item.source, item.native?.provider ?? "", project ?? ""]
        let digest = SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8))
            .prefix(12).map { String(format: "%02x", $0) }.joined()
        let detail = duplicateOrigins.contains(caption) ? ", reference \(digest.prefix(6))" : ""
        return ControlIdentity(label: label + detail, suffix: "source-" + digest)
    }

    static func build(_ items: [LibraryItem]) async -> LibraryIndex {
        var index = Self()
        var sources = Set<String>()
        var types = Set<String>()
        var names = Set<String>()
        for (row, item) in items.enumerated() {
            index.positions[item.id] = row
            if !names.insert(item.name).inserted { index.duplicateNames.insert(item.name) }
            sources.formUnion(item.sources)
            types.insert(item.typeLabel)
            if item.native == nil && item.imported { index.savedFiles += 1 }
            if let native = item.native, native.available && item.blocked == nil {
                let key = Name(provider: native.provider, kind: item.kind, name: item.name)
                index.nativeNames[key, default: []].append(row)
            }
        }
        if !index.duplicateNames.isEmpty {
            var origins = Set<String>()
            for item in items where index.duplicateNames.contains(item.name) {
                let origin = Self.caption(item)
                if !origins.insert(origin).inserted { index.duplicateOrigins.insert(origin) }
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

    func pageLabel(_ number: Int) -> String {
        let total = rows.count
        if total == 0 { return "0 results" }
        if total == 1 { return "1 result" }
        let start = number * Self.pageSize
        return "\(start + 1)–\(min(total, start + Self.pageSize)) of \(total) results"
    }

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
                                 filters: LibraryFilters, previous: LibraryCatalog? = nil,
                                 order: [Int] = []) async -> LibraryResults {
        var result = search(items, source: source, query: query, filters: filters)
        guard let previous, !order.isEmpty, !Task.isCancelled else { return result }
        // During refresh retain the order the user is working with. New
        // matches append, even if discovery would normally rank them first.
        // A new search or change of filters restores the normal ranking.
        var remaining = Dictionary(uniqueKeysWithValues: result.rows.map { (items[$0].id, $0) })
        let retained = order.compactMap { remaining.removeValue(forKey: previous.items[$0].id) }
        result.rows = retained + result.rows.filter { remaining[items[$0].id] != nil }
        return result
    }
}
