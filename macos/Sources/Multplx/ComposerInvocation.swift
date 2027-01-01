import Foundation

/// A completion is bound to the editor's actual insertion point. Pasting a
/// path, an address or a URL must never replace an unrelated part of a draft.
struct ComposerToken: Equatable {
    let query: String
    let marker: Character
    let range: NSRange

    init?(_ text: String, selection: NSRange) {
        guard selection.length == 0, let cursor = Range(selection, in: text)?.lowerBound,
              cursor == text.endIndex || text[cursor].isWhitespace else { return nil }
        let before = text[..<cursor].suffix(132)
        let start = before.lastIndex(where: \.isWhitespace).map { before.index(after: $0) } ?? before.startIndex
        self.init(text, covering: start..<cursor)
    }

    var chatPhrase: Bool { marker == "@" && query.contains(" ") }

    // Only extend the invocation that is still open. After Escape, typing
    // ordinary prose must never resurrect an earlier @ on the same line.
    static func edited(_ text: String, from old: String, selection: NSRange, continuing previous: Self?) -> Self? {
        guard selection.length == 0, let cursor = Range(selection, in: text)?.lowerBound else { return nil }
        let delta = text.utf16.count - old.utf16.count
        if let previous, previous.marker == "@", previous.range.length + delta > 0,
           let original = Range(previous.range, in: old) {
            let next = NSRange(location: previous.range.location, length: previous.range.length + delta)
            if let range = Range(next, in: text), range.lowerBound < cursor, cursor <= range.upperBound,
               old[..<original.lowerBound] == text[..<range.lowerBound],
               old[original.upperBound...] == text[range.upperBound...],
               let updated = Self(text, covering: range) {
                return updated
            }
        }
        if let word = Self(text, selection: selection) { return word }
        // A paste or IME commit can insert a whole name in one change.
        guard delta > 2, let start = text[..<cursor].suffix(257).lastIndex(of: "@"),
              NSRange(start..<cursor, in: text).length <= delta else { return nil }
        return Self(text, covering: start..<cursor)
    }

    func contains(_ selection: NSRange) -> Bool {
        selection.location > range.location && NSMaxRange(selection) <= NSMaxRange(range)
            && (marker == "@" || selection.location == NSMaxRange(range))
    }

    func valid(in text: String) -> Bool {
        guard let span = Range(range, in: text) else { return false }
        return Self(text, covering: span) == self
    }

    private init?(_ text: String, covering span: Range<String.Index>) {
        let start = span.lowerBound, cursor = span.upperBound
        guard start == text.startIndex || text[text.index(before: start)].isWhitespace,
              cursor == text.endIndex || text[cursor].isWhitespace else { return nil }
        let token = text[span]
        guard let marker = token.first, "/@$".contains(marker) else { return nil }
        let term = token.dropFirst()
        if marker == "@", term.contains(" ") {
            guard term.utf8.count <= 256, !term.hasPrefix(" "), !term.contains("  "),
                  term.allSatisfy({ $0 == " " || $0 == "·" || Self.allowed($0) }) else { return nil }
        } else {
            guard term.utf8.count <= 128, term.allSatisfy(Self.allowed) else { return nil }
        }
        // A mention in a code span or fenced example is literal text.
        if marker == "@" {
            let prefix = text[..<start]
            let line = prefix.reversed().prefix(while: { !$0.isNewline }).reversed()
            guard !line.starts(with: "    "), !line.starts(with: "\t"),
                  line.filter({ $0 == "`" }).count.isMultiple(of: 2),
                  !prefix.contains("```") || prefix.components(separatedBy: "```").count % 2 == 1,
                  !prefix.contains("~~~") || prefix.components(separatedBy: "~~~").count % 2 == 1 else { return nil }
        }
        self.marker = marker
        query = String(token.dropFirst())
        range = NSRange(start..<cursor, in: text)
    }

    static func allowed(_ char: Character) -> Bool {
        char.isLetter || char.isNumber || "._-:".contains(char)
    }
}

/// References are checked by the host twice. Native commands and tool
/// mentions are visible, editable requests and never trigger a call here.
enum ComposerInvocation: Equatable, Sendable {
    case attach(String)
    case chat(ChatReference)
    case request(String)

    var label: String {
        switch self {
        case .attach: "Attach"
        case .chat: "Reference"
        case .request(let syntax): syntax.contains(" ") ? "Mention" : syntax
        }
    }

    func apply(to message: MessageDraft, replacing token: ComposerToken? = nil) throws {
        guard !message.unconfirmed, !message.busy else {
            throw ChatFailure.unavailable("Finish the current action or check delivery in this chat first.")
        }
        var body = message.text
        if let token {
            guard let range = Range(token.range, in: body), token.valid(in: body) else { throw NativeHostError.stale }
            if token.chatPhrase {
                guard case .chat(let chat) = self, chat.matches(token.query) else { throw NativeHostError.stale }
            }
            body.removeSubrange(range)
        }
        switch self {
        case .chat(let chat):
            guard chat.valid, token == nil || token?.marker == "@" else { throw NativeHostError.stale }
            if !message.chatReferences.contains(where: { $0.id == chat.id }) {
                guard message.chatReferences.count < ChatReference.limit else {
                    throw ChatFailure.unavailable("Remove a chat reference to add another. You can attach up to four.")
                }
                // Labels follow the live graph. Keep the archived reference identical to the host's.
                message.chatReferences.append(chat.labeled(nil))
            }
        case .attach(let reference):
            guard ChatAttachment.skillName(reference) != nil else { throw NativeHostError.stale }
            if let existing = message.attachments.first(where: \.isSkill) {
                guard existing.reference == reference else {
                    throw ChatFailure.unavailable("Remove the current skill in this chat before choosing another.")
                }
            } else {
                guard message.attachments.count < 8 else {
                    throw ChatFailure.unavailable("Remove an attachment in this chat to make room for the skill.")
                }
                message.attachments.insert(ChatAttachment(reference: reference), at: 0)
            }
        case .request(let syntax):
            // Slash commands need to lead the prompt on Claude and Cursor.
            if !Self.contains(syntax, in: body) {
                if let current = Self.leadingCommand(body) {
                    if !syntax.contains(" ") && syntax != current {
                        throw ChatFailure.unavailable("Only one command can lead a message. Edit the existing command before choosing another.")
                    }
                    if syntax.contains(" ") && !body.hasSuffix(syntax) { body += "\n" + syntax }
                } else {
                    body = syntax + " " + body
                }
            }
        }
        if message.text != body { message.text = body }
        message.error = nil
    }

    static func leadingCommand(_ text: String) -> String? {
        let first = text.drop(while: \.isWhitespace).prefix(130).prefix(while: { !$0.isWhitespace })
        guard let marker = first.first, "/@$".contains(marker), (2...129).contains(first.utf8.count),
              first.dropFirst().allSatisfy(ComposerToken.allowed) else { return nil }
        return String(first)
    }

    /// Claude's array input carries the original prompt and files as text.
    /// The visible request is reversible and never sends or discards files.
    static let claudeRequest = "Ask the assigned Claude Skill tool to handle this request with the attached files.\n"

    static func toggleClaudeRequest(_ draft: MessageDraft) {
        guard !draft.busy, !draft.unconfirmed else { return }
        if draft.text.hasPrefix(claudeRequest) {
            draft.text.removeFirst(claudeRequest.count)
        } else if !draft.attachments.isEmpty && leadingCommand(draft.text)?.first == "/" {
            draft.text = claudeRequest + draft.text
        }
    }

    static func contains(_ syntax: String, in text: String) -> Bool {
        text == syntax || text.hasPrefix(syntax + " ") || text.hasPrefix(syntax + "\n")
    }
}

struct ComposerChoice: Identifiable, Equatable, Sendable {
    let id, name, summary, source: String
    let skill, assigned: Bool
    let invocation: ComposerInvocation?
    let path: String?
    let reason: String?

    var enabled: Bool { invocation != nil && reason == nil }

    struct Selection: Sendable {
        let reference: String?
        let chatIDs: [String]
        let prefix: String

        init(_ draft: MessageDraft?) {
            chatIDs = draft?.chatReferences.map(\.id) ?? []
            reference = draft?.attachments.first(where: \.isSkill)?.reference
            prefix = String(draft?.text.prefix(256) ?? "")
        }

        func contains(_ choice: ComposerChoice) -> Bool {
            switch choice.invocation {
            case .chat(let chat): chatIDs.contains(chat.id)
            case .attach(let handle): handle == reference
            case .request(let syntax): ComposerInvocation.contains(syntax, in: prefix)
            case nil: false
            }
        }
    }

    func selected(in draft: MessageDraft) -> Bool { Selection(draft).contains(self) }

    static func ambiguousCommands(_ items: [LibraryItem], for agent: NativeAgent) -> Set<String> {
        var seen = Set<String>()
        var duplicates = Set<String>()
        for item in items {
            guard !item.isMarketplace, let syntax = item.commandKey, item.canUse(in: agent) else { continue }
            if !seen.insert(syntax).inserted { duplicates.insert(syntax) }
        }
        return duplicates
    }

    static func choices(_ items: [LibraryItem], legacy: [SkillCatalog.Skill], for agent: NativeAgent) -> [Self] {
        let provider = LibraryAudience.label(agent.provider)
        // A catalog can include thousands of marketplace listings. Discard
        // unrelated offers before constructing display labels and search text.
        let candidates = items.filter { item in
            guard item.inScope(of: agent) else { return false }
            guard let native = item.native else { return item.imported }
            if item.imported || item.savedEnabled || item.exclusionRequested { return true }
            if item.isMarketplace { return false }
            if item.kind == "skill" || item.kind == "command" { return true }
            return native.provider == agent.provider && native.available
        }
        let duplicates = ambiguousCommands(candidates, for: agent)
        var result: [Self] = candidates.compactMap { item in
            guard ActivityText.clean(item.name) == item.name,
                  ["skill", "command", "mcp", "tool", "app", "connector", "plugin"].contains(item.kind)
            else { return nil }
            let action = item.composerInvocation
            let reason: String?
            if item.native.map({ $0.provider != agent.provider }) == true || item.incompatible[agent.provider] != nil {
                reason = "Unavailable on \(provider)"
            } else if item.native?.excluded(for: agent) == true {
                reason = "Excluded for this chat"
            } else if let syntax = item.commandKey, duplicates.contains(syntax) {
                reason = "Duplicate name · Review Tools"
            } else if item.native?.provider == "claude" && item.kind == "command" {
                reason = "Claude CLI only"
            } else if !item.canUse(in: agent) {
                if let status = item.accessStatus(for: agent),
                   !["available", "assigned", "connected", "configured"].contains(status) {
                    reason = LibraryAccess.reason(status)
                } else if item.native?.selectable == true && item.native?.available == true && !item.assigned {
                    reason = "Assign in Tools"
                } else if item.kind == "mcp" && item.native == nil && item.active {
                    reason = item.isLocal ? "Needs Full access" : "Needs Workspace edit"
                } else {
                    reason = item.active ? "Check agent access" : "Check Tools · \(item.status)"
                }
            } else if action == nil {
                reason = "No safe invocation"
            } else {
                reason = nil
            }
            let source = item.unverifiedCommand ? "Cursor · Unverified command" :
                item.originLabel + (item.native == nil ? " · Library" : " · Native")
            return Self(id: item.id, name: item.name, summary: ActivityText.clean(item.summary) ?? "",
                        source: source, skill: item.kind == "skill",
                        assigned: item.assigned || item.accessStatus(for: agent) == "assigned", invocation: action,
                        path: item.sourcePath, reason: reason)
        }
        // Legacy copies have independent references. Project basenames are
        // ambiguous, so only use a project's ID-bound library catalog here.
        for row in legacy where row.source == "custom" && row.project == nil {
            guard ActivityText.clean(row.name) == row.name else { continue }
            let action = row.usableInvocation.map(ComposerInvocation.attach)
            let reason = !row.providers.contains(agent.provider) ? "Unavailable on \(provider)"
                : action == nil ? "Check Skills in Settings" : nil
            result.append(Self(id: "custom-" + row.id, name: row.name,
                               summary: ActivityText.clean(row.description) ?? "", source: row.sourceLabel,
                               skill: true, assigned: true, invocation: action, path: nil, reason: reason))
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }

    static func recent(_ choices: [Self], messages: [NativeMessage]) -> [String] {
        // A large catalog and a long conversation must not produce a scan
        // of every native item for each message on the main thread.
        var references = [String: String]()
        var commands = [String: String]()
        for choice in choices where choice.enabled && choice.skill {
            switch choice.invocation {
            case .attach(let reference): references[reference] = choice.id
            case .request(let syntax): commands[syntax] = choice.id
            case nil, .chat: break
            }
        }
        var recent = [String]()
        for row in messages.reversed() where row.role == "user" {
            var ids = row.attachments.compactMap { references[$0] }
            if let marker = row.text.first, "/@$".contains(marker),
               let id = commands[String(row.text.prefix(130).prefix(while: { !$0.isWhitespace }))] {
                ids.append(id)
            }
            for id in ids where !recent.contains(id) {
                recent.append(id)
                if recent.count == 5 { return recent }
            }
        }
        return recent
    }
}

extension LibraryItem {
    /// Equal visible requests cannot identify which integration to target.
    /// Compare both native syntax and plain mentions across all provider pages.
    var commandKey: String? {
        if let syntax = native?.invocation { return syntax }
        guard !["hook", "command", "skill"].contains(kind) else { return nil }
        return "Use “\(name)”."
    }

    var composerInvocation: ComposerInvocation? {
        if native == nil && kind == "skill" {
            let reference = "skill_\(id)_\(revision)_\(name)"
            guard ChatAttachment.skillName(reference) == name else { return nil }
            return .attach(reference)
        }
        if native?.provider == "claude" && kind == "command" { return nil }
        if let syntax = native?.invocation {
            guard let marker = syntax.first, "/@$".contains(marker), (2...129).contains(syntax.utf8.count),
                  syntax.dropFirst().allSatisfy(ComposerToken.allowed) else { return nil }
            guard ActivityText.clean(syntax) == syntax else { return nil }
            return .request(syntax)
        }
        guard !["hook", "command", "skill"].contains(kind), (1...128).contains(name.utf8.count),
              ActivityText.clean(name) == name,
              name.allSatisfy({ ComposerToken.allowed($0) || $0 == " " }) else { return nil }
        return commandKey.map(ComposerInvocation.request)
    }
}

/// Prepared once per catalog, outside the editor's actor. The list includes
/// all valid commands when resolving namesakes, even across display pages.
struct ComposerIndex: Sendable {
    struct Entry: Sendable {
        let choice: ComposerChoice
        let name, details: String
        let priority: Int
    }

    let entries: [Entry]
    let recent: [String]

    init(items: [LibraryItem], legacy: [SkillCatalog.Skill], agent: NativeAgent, selection: ComposerChoice.Selection) {
        let choices = ComposerChoice.choices(items, legacy: legacy, for: agent)
        let recent = ComposerChoice.recent(choices, messages: agent.messages)
        self.recent = recent
        entries = choices.map { item in
            let priority: Int
            if !item.enabled { priority = 10 }
            else if selection.contains(item) { priority = 0 }
            else if let index = recent.firstIndex(of: item.id) { priority = index + 1 }
            else { priority = item.assigned ? 6 : 7 }
            return Entry(choice: item, name: Self.fold(item.name),
                         details: Self.fold(item.source + "\n" + item.summary), priority: priority)
        }.sorted { a, b in
            if a.priority != b.priority { return a.priority < b.priority }
            return a.name == b.name ? a.choice.id < b.choice.id : a.name < b.name
        }
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    /// Preserve the prepared order within each match group. Filtering does
    /// no per-keystroke sorting and retains only integer row positions.
    func matches(_ text: String, skills: Bool?) -> [Int] {
        let query = Self.fold(text)
        var exact = [Int](), prefixes = [Int](), others = [Int](), disabled = [Int]()
        for (offset, entry) in entries.enumerated() {
            if let skills, entry.choice.skill != skills { continue }
            guard query.isEmpty || entry.name.contains(query) || entry.details.contains(query) else { continue }
            if !entry.choice.enabled { disabled.append(offset) }
            else if !query.isEmpty && entry.name == query { exact.append(offset) }
            else if !query.isEmpty && entry.name.hasPrefix(query) { prefixes.append(offset) }
            else { others.append(offset) }
        }
        return exact + prefixes + others + disabled
    }
}
