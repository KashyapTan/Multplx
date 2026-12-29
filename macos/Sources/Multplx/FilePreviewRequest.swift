import CryptoKit
import Foundation

/// A user-selected destination. Parsing is lexical only: constructing a link
/// or rendering a message must never probe the filesystem.
struct FilePreviewRequest: Identifiable, Hashable, Sendable {
    enum Source: Equatable, Sendable {
        case artifact(PortfolioArtifact)
        case attachment(ChatAttachment)
        case sent(SentAttachment, name: String)
        case inline(name: String, html: String, source: String?)
        case route(String)
        case file(String)
        case relative(String)
        case invalid
    }

    let source: Source
    let line: Int?
    let fragment: String?
    private(set) var verifiedCheckout: String?
    var id: Self { self }

    func hash(into hasher: inout Hasher) {
        hasher.combine(line)
        hasher.combine(fragment)
        hasher.combine(verifiedCheckout)
        switch source {
        case .artifact(let file): hasher.combine(file)
        case .attachment(let file): hasher.combine(file.id)
        case .sent(let item, let name): hasher.combine(item); hasher.combine(name)
        case .inline(let name, let html, let source):
            hasher.combine(name)
            hasher.combine(html)
            hasher.combine(source)
        case .route(let path), .file(let path), .relative(let path): hasher.combine(path)
        case .invalid: break
        }
    }

    var artifact: PortfolioArtifact? {
        if case .artifact(let file) = source { return file }
        return nil
    }

    var attachment: ChatAttachment? {
        if case .attachment(let file) = source { return file }
        return nil
    }

    var sent: SentAttachment? {
        if case .sent(let item, _) = source { return item }
        return nil
    }

    var isReceipt: Bool {
        artifact?.nativeTarget != nil && artifact?.copyPath == nil
    }

    var inlineHTML: String? {
        if case .inline(_, let html, _) = source { return html }
        return nil
    }

    var inlineSource: String? {
        if case .inline(_, let html, let original) = source { return original ?? html }
        return nil
    }

    var displayName: String {
        switch source {
        case .artifact(let file): file.displayTitle
        case .attachment(let file): WorkspaceLocation.pathLabel(file.name)
        case .sent(_, let name): name
        case .inline(let name, _, _): WorkspaceLocation.pathLabel(name)
        case .file(let path), .relative(let path): WorkspaceLocation.pathLabel(path)
        case .route(let route): WorkspaceLocation.pathLabel(route.removingPercentEncoding ?? route)
        case .invalid: "File"
        }
    }

    var path: String? {
        switch source {
        case .artifact(let file): file.copyPath
        case .file(let path): path
        default: nil
        }
    }

    /// Only a local file establishes a base for subsequent relative links.
    /// Catalog paths, private attachment copies and inline documents do not.
    var baseDirectory: String? {
        if case .file(let path) = source { return (path as NSString).deletingLastPathComponent }
        return nil
    }

    var needsBaseDirectory: Bool {
        if case .relative = source { return true }
        return false
    }

    var fileExtension: String {
        // An agent's summary can end in ".html" or ".md". A native
        // receipt must keep its checks and limitations visible verbatim.
        if isReceipt { return "" }
        return artifact?.fileExtension ?? (displayName as NSString).pathExtension.lowercased()
    }

    private init(_ source: Source, line: Int? = nil, fragment: String? = nil) {
        self.source = source
        self.line = line
        self.fragment = fragment
    }

    init(artifact: PortfolioArtifact) { self.init(.artifact(artifact)) }
    init(attachment: ChatAttachment) { self.init(.attachment(attachment)) }
    init(sent: SentAttachment, name: String) { self.init(.sent(sent, name: name)) }

    /// A host-verified checkout can live outside the registered project.
    /// A plain baseDirectory by itself grants no additional access.
    init(target: String, worktree: ProjectWorkSnapshot) {
        self.init(target: target, baseDirectory: worktree.path)
        bind(to: worktree.path)
    }

    func child(_ href: String) -> Self {
        var child = Self(target: href, baseDirectory: baseDirectory)
        child.bind(to: verifiedCheckout)
        return child
    }

    private mutating func bind(to root: String?) {
        guard let root, root.hasPrefix("/"), root != "/", case .file(let path) = source,
              LibraryValueFile.systemPath(path).hasPrefix(LibraryValueFile.systemPath(root) + "/") else { return }
        verifiedCheckout = root
    }

    init(inlineHTML: String, name: String = "Preview.html", source: String? = nil) {
        self.init(.inline(name: name, html: inlineHTML, source: source))
    }

    // Matches Host::scratch_path and Target::lease_id. A handoff replaces
    // execution/session identifiers while preserving this directory.
    static func scratchDirectory(for target: NativeTarget, home: URL) -> String {
        let separate = target.isWorkerThread || (target.taskID == "main" && target.conversationID != "main")
            || (target.taskID == "side_chat" && target.conversationID.hasPrefix("side-"))
        let key = separate ? target.conversationID : target.homeID
        let folder = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return home.appending(path: "artifacts/scratch/\(folder)", directoryHint: .isDirectory).path
    }

    init(target: String, baseDirectory: String? = nil) {
        guard target.utf8.count <= 4 * MAXPATHLEN, Self.isPlain(target) else {
            self.init(.invalid)
            return
        }
        var value = target.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("<"), value.hasSuffix(">") { value = String(value.dropFirst().dropLast()) }
        for byte in " ()[]#?".utf8 {
            let character = String(UnicodeScalar(byte))
            value = value.replacingOccurrences(of: "\\" + character, with: String(format: "%%%02X", byte))
        }
        let parts = value.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        value = String(parts[0])
        let anchor = parts.count == 2 ? parts[1].removingPercentEncoding : nil
        var line: Int?
        if let anchor, let range = anchor.range(of: #"^[Ll][0-9]+"#, options: .regularExpression) {
            line = Int(anchor[range].dropFirst())
        }
        if let range = value.range(of: #":[0-9]+(?::[0-9]+)?$"#, options: .regularExpression),
           value[..<range.lowerBound].contains(where: { $0 == "/" || $0 == "." }) {
            line = line ?? value[range].split(separator: ":").first.flatMap { Int($0) }
            value.removeSubrange(range)
        }
        self.init(Self.resolve(value, baseDirectory: baseDirectory),
                  line: line.flatMap { $0 > 0 ? $0 : nil },
                  fragment: anchor.flatMap { Self.isPlain($0) ? $0 : nil })
    }

    private static func isPlain(_ text: String) -> Bool {
        text.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func resolve(_ target: String, baseDirectory: String?) -> Source {
        guard !target.isEmpty, !target.contains("?") else { return .invalid }
        if target.hasPrefix("/artifact/") {
            return PortfolioEndpoint.isArtifactRoute(target) ? .route(target) : .invalid
        }
        var path = target
        let scheme = path.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression)
        if let scheme {
            guard ["file:", "sandbox:"].contains(path[scheme].lowercased()) else { return .invalid }
            path.removeSubrange(scheme)
            if path.hasPrefix("//") {
                path.removeFirst(2)
                if path.lowercased().hasPrefix("localhost/") { path.removeFirst("localhost".count) }
            }
            guard path.hasPrefix("/") else { return .invalid }
        }
        guard !path.hasPrefix("//") else { return .invalid }
        var components = [String]()
        for component in path.split(separator: "/") {
            // A plain filesystem path may contain a literal percent. URLs
            // require well-formed escapes. Never decode a second time.
            let decoded = component.removingPercentEncoding ?? (scheme == nil ? String(component) : nil)
            guard let part = decoded, isPlain(part),
                  !part.contains("/"), !part.contains("\\"), part != ".." else { return .invalid }
            if part != "." { components.append(part) }
        }
        guard !components.isEmpty else { return .invalid }
        if path.hasPrefix("/") { return .file("/" + components.joined(separator: "/")) }
        let base: String
        if components.first == "~" {
            components.removeFirst()
            base = FileManager.default.homeDirectoryForCurrentUser.path
        } else {
            guard !path.hasPrefix("~") else { return .invalid }
            guard let baseDirectory else { return .relative(components.joined(separator: "/")) }
            base = baseDirectory
        }
        // The trusted base is already a filesystem path. Never URL-decode it.
        let directory = base.split(separator: "/")
        guard base.hasPrefix("/"), !base.hasPrefix("//"), isPlain(base),
              !directory.contains(".."), !directory.contains("."), !components.isEmpty else { return .invalid }
        return .file("/" + (directory.map(String.init) + components).joined(separator: "/"))
    }
}
