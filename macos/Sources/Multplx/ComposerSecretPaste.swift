import Foundation

/// Only app-generated names cross the draft, archive and submission boundaries.
/// They are labels, never a capability, lookup instruction or credential.
struct ComposerSecretReference: Codable, Equatable, Identifiable, Sendable {
    let alias: String
    var id: String { alias }

    init?(_ alias: String) {
        let prefix = alias.hasPrefix("temp-") ? "temp-secret-" : "secret-"
        guard alias.hasPrefix(prefix), alias.utf8.count == prefix.utf8.count + 8,
              alias.utf8.suffix(8).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        self.alias = alias
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let name = Self(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid secret reference.")
        }
        self = name
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(alias)
    }

    struct Contents {
        let prompt: String
        let references: [ComposerSecretReference]
        var label: String {
            if references.isEmpty { return prompt }
            let names = references.map(\.alias).joined(separator: ", ")
            return prompt.isEmpty ? "Secret · " + names : prompt + "\n" + names
        }
    }

    // Saved sends use the provider's wire text. Only unfold a complete,
    // byte-for-byte match from our own encoder. Preserve ordinary prose,
    // quoted examples, malformed aliases and unknown versions verbatim.
    static func contents(_ text: String) -> Contents {
        let plain = Contents(prompt: text, references: [])
        let marker = "Private secret references ("
        guard text.hasSuffix("No use was requested.") || text.hasSuffix("check the recipient first."),
              let start = text.range(of: marker, options: .backwards),
              let end = text[start.upperBound...].firstIndex(of: ")") else { return plain }
        let names = text[start.upperBound..<end].components(separatedBy: ", ")
        let refs = names.compactMap(Self.init)
        guard !refs.isEmpty, refs.count == names.count, Set(refs.map(\.alias)).count == refs.count else { return plain }
        let prompt = String(text[..<start.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard message(prompt, references: refs).utf8.elementsEqual(text.utf8) else { return plain }
        return Contents(prompt: prompt, references: refs)
    }

    static func message(_ text: String, references: [Self]) -> String {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !references.isEmpty else { return prompt }
        let names = references.map(\.alias).joined(separator: ", ")
        let notice = """
        Private secret references (\(names)). These names grant no access. Never ask for, reveal or substitute the values.
        """
        guard !prompt.isEmpty else { return notice + " No use was requested." }
        let guidance = """
        Only if I explicitly request use and use_secret is available to your role, call mx_application with \
        request set to the JSON string {"action":"invoke","operation":"use_secret","arguments":{"alias":"ALIAS"}}. \
        Replace ALIAS with one exact requested name. Multplx checks permission and returns only a status. \
        If declined, stop without retrying or using another route. \
        If failed, unavailable or unconfirmed, the action may have run. \
        Do not retry or use another route. Ask me to check the recipient first.
        """
        return prompt + "\n\n" + notice + " " + guidance
    }
}

/// A short-lived, single-use review. No editable field, mirror, diagnostic,
/// archive or attachment receives the clipboard value.
final class ComposerSecretPaste: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let inputs: [WidgetSecretInput]
    let references: [ComposerSecretReference]
    let remainder: String
    let explicit: Bool
    var description: String { "[private paste]" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    fileprivate init(_ values: [String], remainder: String, explicit: Bool) {
        inputs = values.map { WidgetSecretInput($0) }
        references = values.compactMap { _ in ComposerSecretReference(WidgetSecretVault.suggestedAlias()) }
        self.remainder = remainder
        self.explicit = explicit
    }

    func discard() { inputs.forEach { $0.discard() } }
    deinit { discard() }

    func alias(at index: Int, temporary: Bool) -> String {
        let name = references[index].alias
        return temporary ? WidgetSecretVault.temporaryAlias(name) : name
    }

    enum SaveError: Error {
        case savedButUnattached(ComposerSecretReference)
    }

    /// One approval writes only the displayed item. Preserve already approved
    /// saves on failure, and distinguish a completed write from a failed one.
    @MainActor func save(at index: Int, in vault: WidgetSecretVault, scope: WidgetSecretScope,
                         temporary: Bool, isCurrent: () -> Bool) async throws -> ComposerSecretReference {
        do {
            guard references.count == inputs.count, inputs.indices.contains(index),
                  !Task.isCancelled, isCurrent() else { throw CancellationError() }
            let input = inputs[index]
            defer { input.discard() }
            let record = try await vault.add(alias: references[index].alias, input: input,
                                             in: scope, temporary: temporary)
            guard let saved = ComposerSecretReference(record.alias) else { throw CancellationError() }
            guard !Task.isCancelled, isCurrent(), saved.alias == alias(at: index, temporary: temporary) else {
                throw SaveError.savedButUnattached(saved)
            }
            return saved
        } catch {
            discard()
            throw error
        }
    }
}

enum ComposerPaste {
    case text(String)
    case review(ComposerSecretPaste)
    case refused(String)

    static let unreadable = "Couldn’t read the copied text safely. Copy plain text and try again."
    static let tooLarge = "Paste up to 1 MiB of text at a time."
    private static let incompleteKey = "Paste the complete private key block."
    private static let unsuitable = "Paste up to eight complete secrets at a time, each between 1 and 4,096 bytes."
    static let limit = 1_048_576

    enum Context { case ordinary, value, query, quoted }

    /// Look behind the selection for an assignment, including a shell or
    /// JSON string whose closing quote is already present after the caret.
    static func context(in draft: String, at location: Int) -> Context {
        let text = draft as NSString
        guard let marker, location > 0, location <= text.length else { return .ordinary }
        let count = min(location, 4_096 + 192)
        let prefix = text.substring(with: NSRange(location: location - count, length: count))
        for match in marker.matches(in: prefix, range: NSRange(location: 0, length: count)).reversed()
            where match.range(withName: "label").location != NSNotFound {
            let start = NSMaxRange(match.range)
            if start == count {
                return isQuery(in: prefix as NSString, at: match.range.location) ? .query : .value
            }
            let tail = NSRange(location: start, length: count - start)
            if openQuote?.firstMatch(in: prefix, options: .anchored, range: tail) != nil { return .quoted }
        }
        return .ordinary
    }

    private static func isQuery(in text: NSString, at index: Int) -> Bool {
        guard index > 0 else { return false }
        return "?&".utf16.contains(text.character(at: index - 1))
    }

    /// Ordinary paste can recognize common credentials, never arbitrary values.
    /// Paste Secret deliberately skips inference and protects the entire input.
    static func inspect(_ input: String, asSecret: Bool = false, context: Context = .ordinary) -> Self {
        guard input.utf8.count <= limit else { return .refused(tooLarge) }
        if asSecret || (context == .quoted && !input.isEmpty) {
            return protect([input], remainder: "", explicit: asSecret)
        }
        let text = context != .ordinary && !input.isEmpty ? "TOKEN=" + input : input
        guard let marker, let value, let block, let keyBoundary else { return .refused(unreadable) }
        let source = text as NSString
        var cursor = 0
        var values: [String] = []
        var pieces: [String] = []
        while cursor < source.length, let match = marker.firstMatch(
            in: text, options: .withTransparentBounds, range: NSRange(location: cursor, length: source.length - cursor)
        ) {
            guard values.count < 8 else { return .refused(unsuitable) }
            var secret = match.range
            var end = NSMaxRange(match.range)
            if match.range(withName: "label").location != NSNotFound {
                let tail = NSRange(location: end, length: source.length - end)
                guard let token = value.firstMatch(in: text, options: .anchored, range: tail) else {
                    return .refused("Paste a complete value, including its closing quote.")
                }
                secret = token.range
                end = NSMaxRange(secret)
                if token.range(withName: "quoted").location != NSNotFound {
                    secret = NSRange(location: secret.location + 1, length: secret.length - 2)
                } else if isQuery(in: source, at: match.range.location)
                            || (match.range.location == 0 && context == .query) {
                    let delimiter = source.rangeOfCharacter(from: CharacterSet(charactersIn: "&#"),
                                                            options: [], range: secret)
                    if delimiter.location != NSNotFound {
                        secret.length = delimiter.location - secret.location
                        end = delimiter.location
                    }
                }
            } else if match.range(withName: "url").location != NSNotFound {
                secret = match.range(withName: "password")
            } else if match.range(withName: "cookie").location != NSNotFound {
                secret = match.range(withName: "cookie")
            }
            // Treat an entire PEM block as a unit, including newlines and
            // headers, even when it follows an environment assignment.
            let rest = NSRange(location: secret.location, length: source.length - secret.location)
            if let opening = block.firstMatch(in: text, options: .anchored, range: rest) {
                let close = source.substring(with: opening.range).replacingOccurrences(of: "BEGIN", with: "END")
                let after = NSMaxRange(opening.range)
                let closing = source.range(of: close, options: .literal,
                                           range: NSRange(location: after, length: source.length - after))
                guard closing.location != NSNotFound else { return .refused(incompleteKey) }
                secret.length = NSMaxRange(closing) - secret.location
                end = max(end, NSMaxRange(secret))
            } else if keyBoundary.firstMatch(in: text, options: .anchored, range: rest) != nil {
                return .refused(incompleteKey)
            }
            pieces.append(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            let raw = source.substring(with: secret)
            guard raw.utf8.count <= 4_096 else { return .refused(unsuitable) }
            values.append(raw)
            cursor = end
        }
        guard !values.isEmpty else { return .text(input) }
        pieces.append(source.substring(from: cursor))
        let containsProse = pieces.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        // A token may also occur without a recognizable label in the same paste.
        for raw in values where !raw.isEmpty {
            pieces = pieces.map { maskingCopies(of: raw, in: $0) }
        }
        let remainder = containsProse ? pieces.joined(separator: "[private]") : ""
        return protect(values, remainder: remainder, explicit: false)
    }

    /// Keep short values from rewriting ordinary words or a host name.
    /// Opaque long tokens are masked even when joined to other text.
    private static func maskingCopies(of value: String, in piece: String) -> String {
        guard value.utf8.count < 16 else {
            return piece.replacingOccurrences(of: value, with: "…", options: .literal)
        }
        let source = piece as NSString
        func word(at offset: Int) -> Bool {
            guard offset >= 0, offset < source.length, let scalar = UnicodeScalar(source.character(at: offset))
            else { return false }
            return scalar == "_" || CharacterSet.alphanumerics.contains(scalar)
        }
        func joined(at offset: Int, direction: Int) -> Bool {
            guard offset >= 0, offset < source.length else { return false }
            let character = source.character(at: offset)
            return word(at: offset) || (".-".utf16.contains(character) && word(at: offset + direction))
        }
        var result = ""
        var start = 0
        var cursor = 0
        while cursor < source.length {
            let remaining = NSRange(location: cursor, length: source.length - cursor)
            let hit = source.range(of: value, options: .literal, range: remaining)
            guard hit.location != NSNotFound else { break }
            cursor = NSMaxRange(hit)
            guard !joined(at: hit.location - 1, direction: -1), !joined(at: cursor, direction: 1) else { continue }
            result += source.substring(with: NSRange(location: start, length: hit.location - start)) + "…"
            start = cursor
        }
        return result + source.substring(from: start)
    }

    private static func protect(_ values: [String], remainder: String, explicit: Bool) -> Self {
        guard values.allSatisfy({ $0.utf8.count <= 4_096 && !$0.utf8.contains(0)
            && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return .refused(unsuitable) }
        return .review(ComposerSecretPaste(values, remainder: remainder, explicit: explicit))
    }

    // Bounded prefixes and mutually exclusive quote branches keep pasted
    // source code and unterminated values from provoking unbounded backtracking.
    private static let header = #"-----BEGIN\h+(?:[A-Z0-9]+\h+){0,4}PRIVATE\h+KEY(?:\h+BLOCK)?-----"#
    private static let boundary = #"(?i:-{2,6}(?:BEGIN|END)\h+[A-Z0-9\h-]{0,80}PRIVATE\h+KEY)"#
    private static let block = try? NSRegularExpression(pattern: header)
    private static let keyBoundary = try? NSRegularExpression(pattern: boundary)
    private static let openQuote = try? NSRegularExpression(pattern:
        #"(?:"(?:[^"\\]|\\[\s\S])*|'(?:[^'\\]|\\[\s\S])*)\z"#)
    private static let value = try? NSRegularExpression(pattern:
        #"(?<quoted>"(?:[^"\\]|\\[\s\S])*"|'(?:[^'\\]|\\[\s\S])*')|[^\s"']+?(?=[,;](?:\s|$|[\w.-]{1,96}[:=])|[\s"']|$)"#)
    private static let marker = try? NSRegularExpression(pattern: #"""
        (?x)
        \#(header)
        | \#(boundary)
        | (?<url> \b[a-zA-Z][a-zA-Z0-9+.-]{0,24}:// [^/\s@:]* : (?<password>[^/@\s]+) @ )
        | (?i:\b(?:set-)?cookie\h*:\h*) (?<cookie>[^\r\n]+)
        | (?<label>
            (?i:
                (?<![\w.-]) ["']?
                (?: [a-z0-9_.-]{0,96} (?:token|secret|password|passwd|api[-_\h]?key|access[-_\h]?key(?:[-_]?id)?|private[-_\h]?key|[-_]key|authorization)
                  | secret[-_]?key[-_]?base )
                ["']? \h* [:=] \h* (?: (?:bearer|basic|token) \h+ )?
                | \bbearer\h+
            )
            | (?<![\w.-]) KEY \h* = \h*
            | (?<![\w.-]) [A-Z][A-Z0-9_]{1,95} \h* = \h* (?=["']?[A-Za-z0-9_./+=-]{24,})
        )
        | (?<!\w) (?:
            (?: sk-(?:proj-|ant-)? | [sr]k_(?:live|test)_ | gh[pousr]_ | github_pat_ | glpat- | xox[baprs]- | xapp-
              | npm_ | hf_ | ATATT | ATCTT | ATSTT | AIza | AKIA | ASIA | ya29\. | SG\. )
            [A-Za-z0-9_./+=-]{8,}
          | eyJ[A-Za-z0-9_-]{6,} \. [A-Za-z0-9_-]{4,} \. [A-Za-z0-9_-]{6,}
        )
        """#)
}
