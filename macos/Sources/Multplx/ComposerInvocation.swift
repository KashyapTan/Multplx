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
        let token = before[start...]
        guard let marker = token.first, "/@$".contains(marker), token.utf8.count <= 129,
              token.dropFirst().allSatisfy(Self.allowed) else { return nil }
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
enum ComposerInvocation: Equatable {
    case attach(String)
    case request(String)

    var label: String {
        switch self {
        case .attach: "Attach"
        case .request(let syntax): syntax.contains(" ") ? "Mention" : syntax
        }
    }

    func apply(to message: MessageDraft, replacing token: ComposerToken? = nil) throws {
        guard !message.unconfirmed, !message.busy else {
            throw ChatFailure.unavailable("Finish the current action or check delivery in this chat first.")
        }
        var body = message.text
        if let token {
            guard let range = Range(token.range, in: body),
                  ComposerToken(body, selection: NSRange(location: NSMaxRange(token.range), length: 0)) == token
            else { throw NativeHostError.stale }
            body.removeSubrange(range)
        }
        switch self {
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
                body = syntax + " " + body
            }
        }
        if message.text != body { message.text = body }
        message.error = nil
    }

    static func contains(_ syntax: String, in text: String) -> Bool {
        text == syntax || text.hasPrefix(syntax + " ") || text.hasPrefix(syntax + "\n")
    }
}

struct ComposerChoice: Identifiable, Equatable {
    let id, name, summary, source: String
    let skill: Bool
    let invocation: ComposerInvocation?
    let path: String?
    let reason: String?

    var enabled: Bool { invocation != nil && reason == nil }

    func selected(in draft: MessageDraft) -> Bool {
        switch invocation {
        case .attach(let reference): draft.attachments.contains { $0.reference == reference }
        case .request(let syntax): ComposerInvocation.contains(syntax, in: draft.text)
        case nil: false
        }
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [name, summary, source].contains { $0.localizedCaseInsensitiveContains(query) }
    }

    static func choices(_ items: [LibraryItem], legacy: [SkillCatalog.Skill], for agent: NativeAgent) -> [Self] {
        let provider = LibraryAudience.label(agent.provider)
        let nativeNames = Dictionary(grouping: items.compactMap { item in
            item.native?.provider == agent.provider && item.canUse(in: agent) ? item.native?.invocation : nil
        }, by: { $0 })
        var result: [Self] = items.compactMap { item in
            guard item.inScope(of: agent), item.imported || item.native != nil,
                  item.roles.isEmpty || item.roles.contains(agent.role), ActivityText.clean(item.name) == item.name,
                  ["skill", "command", "mcp", "tool", "app", "connector", "plugin"].contains(item.kind)
            else { return nil }
            let action = item.composerInvocation
            let reason: String?
            if item.native.map({ $0.provider != agent.provider }) == true || item.incompatible[agent.provider] != nil {
                reason = "Unavailable on \(provider)"
            } else if let syntax = item.native?.invocation, (nativeNames[syntax]?.count ?? 0) > 1 {
                reason = "Duplicate name · Review Tools"
            } else if item.native?.provider == "claude" && item.kind == "command" {
                reason = "Claude CLI only"
            } else if !item.canUse(in: agent) {
                if item.native?.selectable == true && item.native?.available == true && !item.assigned {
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
                        source: source, skill: item.kind == "skill", invocation: action,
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
                               skill: true, invocation: action, path: nil, reason: reason))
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
            case nil: break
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
        return .request("Use “\(name)”.")
    }
}
