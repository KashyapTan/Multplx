import Foundation
import Observation

/// The broker owns the data. Keep only the latest condition per declared
/// source while this release is active in the selected workspace session.
@MainActor @Observable final class WidgetExtensionData {
    private enum Issue: Int {
        case privateData, project, earlyRead, unavailable, stale

        var label: String {
            switch self {
            case .privateData: "No data. Check Secrets"
            case .project: "Choose a project"
            case .earlyRead: "Data requested too early"
            case .unavailable: "No data available"
            case .stale: "Showing older data"
            }
        }

        var explanation: String {
            switch self {
            case .privateData: "A private data source is unavailable. Its access is managed in Settings → Secrets."
            case .project: "The widget needs a project for its Git data."
            case .earlyRead: "The widget tried to read data before startup finished. Subscribe during initialization or read on the live ready event."
            case .unavailable: "A data source is unavailable."
            case .stale: "The widget is showing older data."
            }
        }
    }

    fileprivate struct Source: Hashable {
        let id: String
        let version, generation: UInt64
        let name: String
        let privateDigest: String?

        func matches(_ item: WidgetExtensionItem) -> Bool {
            guard item.id == id, item.enabled, item.version == version, item.generation == generation,
                  item.active?.manifest.permissions.contains(name) == true else { return false }
            if let privateDigest {
                return item.privateReadOptions.contains { $0.source.name == name && $0.source.digest == privateDigest }
            }
            return item.grants.contains(name)
        }
    }

    struct Read {
        fileprivate let source: Source
        fileprivate let id = UUID()
    }

    private var issues: [Source: Issue] = [:]
    @ObservationIgnored private var latest: [Source: UUID] = [:]

    func retain(_ items: [WidgetExtensionItem]) {
        latest = latest.filter { source, _ in items.contains(where: source.matches) }
        issues = issues.filter { source, _ in items.contains(where: source.matches) }
    }

    func begin(_ args: String, for item: WidgetExtensionItem) -> Read? {
        guard let fields = try? JSONDecoder().decode([String: String].self, from: Data(args.utf8)),
              fields.count == 1, let name = fields["name"], let source = source(name, for: item) else { return nil }
        let read = Read(source: source)
        latest[source] = read.id
        return read
    }

    // An initializer can catch a local SDK error before the broker sees
    // any request. Never supersede a real read or use arbitrary frame text.
    func reportEarlyReads(_ names: [String], for item: WidgetExtensionItem) {
        for name in names {
            guard let key = source(name, for: item), latest[key] == nil, issues[key] == nil else { continue }
            issues[key] = .earlyRead
        }
    }

    private func source(_ name: String, for item: WidgetExtensionItem) -> Source? {
        guard let release = item.active else { return nil }
        let digest = item.privateReadOptions.first { $0.source.name == name }?.source.digest
        guard digest != nil || ["git.changes", "workspace.summary"].contains(name) ||
                release.manifest.sources?.contains(where: { $0.name == name }) == true else { return nil }
        let source = Source(id: item.id, version: release.version, generation: item.generation,
                            name: name, privateDigest: digest)
        return source.matches(item) ? source : nil
    }

    // Presence and nullness are sufficient. An empty array or object is a
    // valid response. Never decode a source's contents or display its errors.
    private enum Response: Decodable {
        case pending, current, stale, missing(String?)
        enum Keys: String, CodingKey { case version, retry_after_ms, data, stale, error, reason }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            if !values.contains(.version), values.contains(.retry_after_ms) {
                self = .pending
                return
            }
            _ = try values.decode(UInt64.self, forKey: .version)
            if try values.decodeNil(forKey: .data) {
                self = .missing(try values.decodeIfPresent(String.self, forKey: .reason))
            } else {
                let error = try values.contains(.error) && !values.decodeNil(forKey: .error)
                self = try values.decode(Bool.self, forKey: .stale) || error ? .stale : .current
            }
        }
    }

    func finish(_ read: Read?, with result: Data?) {
        guard let read, latest[read.source] == read.id else { return }
        let source = read.source
        latest[source] = nil
        let issue: Issue?
        switch result.flatMap({ try? JSONDecoder().decode(Response.self, from: $0) }) {
        case .pending: return
        case .current: issue = nil
        case .stale: issue = .stale
        case .missing where source.privateDigest != nil: issue = .privateData
        case .missing("project") where source.name == "git.changes": issue = .project
        default: issue = .unavailable
        }
        if issues[source] != issue { issues[source] = issue }
    }

    private func issue(for item: WidgetExtensionItem) -> Issue? {
        guard item.enabled, let manifest = item.active?.manifest else { return nil }
        // Older releases may refer to sources the host no longer supports.
        // Keep them editable and diagnosable even if no data request runs.
        let available = Set(["storage", "workspace.summary", "git.changes", "agent.draft",
                             "notifications.propose", "window.open"] + (manifest.sources?.map(\.name) ?? []))
            .union(item.privateReadOptions.map { $0.source.name })
        if !manifest.permissions.allSatisfy(available.contains) { return .unavailable }
        return issues.compactMap { source, issue in source.matches(item) ? issue : nil }
            .min { $0.rawValue < $1.rawValue }
    }

    func problem(for item: WidgetExtensionItem) -> String? {
        issue(for: item)?.label
    }

    // A project can move while retaining its registered ID. The broker
    // checks the whole binding, so let the user select that ID again.
    func projectMissing(for item: WidgetExtensionItem) -> Bool {
        issues.contains { source, issue in issue == .project && source.matches(item) }
    }

    func help(for item: WidgetExtensionItem) -> String? {
        // Only the host's short identifier may enter a draft. The display
        // name, URLs, project, raw error and payload are untrusted.
        guard let issue = issue(for: item),
              item.id.wholeMatch(of: #/[a-z][a-z0-9-]{0,47}/#) != nil else { return nil }
        return """
        Can you help me troubleshoot widget `\(item.id)`? \(issue.explanation) \
        What setup or code change would fix it without exposing credentials or private data?
        """
    }
}

extension Workspace {
    func prepareWidgetHelp(_ item: WidgetExtensionItem) -> Bool {
        let registry = widgets.extensions
        guard sheet?.isSettings == true, widgetSurfacesAvailable, registry.catalogLoaded, host.isReady,
              registry.items.contains(item), !registry.busy.contains(item.id),
              let help = registry.data.help(for: item),
              let main = chat.main, !main.archived, main.target == host.snapshot?.main?.target,
              main.target == store.snapshot?.primary?.nativeTarget, chat.showsComposer(for: main),
              chat.drafts.drafts(for: main.target).prepareUnsentDraft(help) else { return false }
        widgets.presentation.dismiss()
        showPrimaryChat()
        return true
    }
}
