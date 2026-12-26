import Foundation

struct LibraryHeldSelection: Identifiable {
    let id, name, reason: String
    let excluding: Bool
    let original: LibraryItem
    // Keep the last reviewed account binding through any number of
    // accountless snapshots. This stays in memory with the project draft.
    let binding: LibraryContext
    let interrupted: Bool

    init(item: LibraryItem, binding: LibraryContext, reason: String, excluding: Bool, interrupted: Bool = false) {
        self.original = item
        self.binding = binding
        self.interrupted = interrupted
        id = item.id
        name = item.name
        self.reason = reason
        self.excluding = excluding
    }
}

extension LibraryItem {
    /// A host revision protects the source, while assignment, compatibility,
    /// and account data may also change independently of that revision.
    func change(from previous: LibraryItem) -> String? {
        if projectID != previous.projectID || kind != previous.kind || source != previous.source ||
            native?.provider != previous.native?.provider || plugin != previous.plugin || name != previous.name {
            return "The source or scope changed."
        }
        if blocked != previous.blocked || compatible != previous.compatible || disabled != previous.disabled ||
            native?.selectable != previous.native?.selectable || native?.excludable != previous.native?.excludable ||
            native?.available != previous.native?.available || native?.exclusions != previous.native?.exclusions {
            return "Provider access or compatible destinations changed."
        }
        if enabled != previous.enabled || savedEnabled != previous.savedEnabled || imported != previous.imported ||
            Set(roles) != Set(previous.roles) || Set(providers) != Set(previous.providers) ||
            conversationID != previous.conversationID || autostart != previous.autostart {
            return "The saved assignment or startup setting changed."
        }
        if environment != previous.environment || sourceValues != previous.sourceValues ||
            envFile != previous.envFile || envFileExternal != previous.envFileExternal ||
            serviceAuth != previous.serviceAuth || authentication != previous.authentication {
            return "Credentials or file requirements changed."
        }
        if revision != previous.revision || changed != previous.changed || localStdio != previous.localStdio {
            return "The tool configuration changed."
        }
        return nil
    }

    func accessStatus(for agent: NativeAgent) -> String? {
        effective?.first { $0.value.contains(agent.id) }?.key
    }

    var management: String {
        switch origin {
        case "organization": return "Managed by your organization"
        case "application": return "Provider application"
        case "project": return "Project configuration"
        case "library": return "Managed by Multplx"
        case "plugin": return "Managed by a plugin"
        default:
            if plugin != nil { return "Managed by a plugin" }
            if let native { return "Managed by " + LibraryAudience.label(native.provider) }
            return imported ? "Managed by Multplx" : "Local configuration"
        }
    }

    var sharing: String {
        if let native {
            return "Only through \(LibraryAudience.label(native.provider)). Changes apply on future turns. A provider may require a new session to reload its tools."
        }
        if compatible.isEmpty { return "Standalone import unavailable. Provider access is separate." }
        return "Can be shared with \(LibraryAudience.names(compatible)). Changes apply on future turns."
    }

    var providerPluginOnly: Bool {
        native == nil && !imported && !disabled && authentication == nil && serviceAuth != "required"
            && blockedDestinations && (plugin != nil || origin == "plugin")
    }
}

/// Only inputs to agent access belong here. In particular, unrelated
/// streaming updates and usage samples leave the library alone.
struct LibraryVersion: Equatable, Sendable {
    struct Member: Equatable, Sendable {
        let provider, role: String
        let archive: Bool
        let project, permission: String?
        let checkout, attempt: String
        let session: String?
        let generation: UInt64
    }

    let members: [String: Member]
    let application, native: UInt64?

    @MainActor init(_ host: NativeHostStore) {
        application = host.snapshot?.applicationRevision
        native = host.snapshot?.nativeRevision
        members = Dictionary(uniqueKeysWithValues: (host.snapshot?.agents ?? []).map { agent in
            (agent.id, Member(provider: agent.provider, role: agent.role, archive: agent.archived,
                              project: agent.projectID, permission: agent.preferences?.permission,
                              checkout: agent.target.homeID, attempt: agent.target.attemptID,
                              session: agent.target.sessionID, generation: agent.target.generation))
        })
    }
}

/// A draft retains only the selected source metadata, never an inventory
/// for every project or consent to read files, bind values or start servers.
struct LibraryDraft {
    let context: LibraryContext
    let originals: [String: LibraryItem]
    let selected: [String: LibraryAudience]
    let held: [String: LibraryHeldSelection]
    let audience: LibraryAudience
    let query, source: String
    let filters: LibraryFilters
    let expanded, accessExpanded, reviewExpanded, exclusions: Set<String>
    let anchor, reviewAnchor: String?
    let reviewOrder: [String]
    let page: Int
    let reviewing, directReview: Bool
}
