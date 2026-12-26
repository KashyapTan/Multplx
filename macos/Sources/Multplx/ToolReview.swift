import SwiftUI

/// Display projection of the host's existing "executable [JSON arguments]"
/// review. Never split on whitespace, run shell syntax or change a grant.
struct ToolCommand {
    let executable: String
    let arguments: [String]

    init?(detail: String) {
        guard detail.hasPrefix("/") else { return nil }
        for boundary in detail.ranges(of: " [") {
            let suffix = detail[detail.index(after: boundary.lowerBound)...]
            if let values = try? JSONDecoder().decode([String].self, from: Data(suffix.utf8)) {
                let path = String(detail[..<boundary.lowerBound])
                guard case .path = ToolArgument(path, executable: true) else { return nil }
                executable = path
                arguments = values
                return
            }
        }
        return nil
    }
}

/// Only a single path can become a copy target. Never copy a whole option,
/// a URL, a shell fragment or a value following a credential flag.
enum ToolArgument: Equatable {
    case path(option: String, value: String)
    case literal(String)
    case hidden

    init(_ value: String, previous: String? = nil, executable: Bool = false, serverRequest: Bool = false) {
        let assignment = value.firstRange(of: #/^-{1,2}[\w.-]+=/#)
        let option = assignment.map { String(value[$0].dropLast()) } ?? ""
        let candidate = assignment.map { String(value[$0.upperBound...]) } ?? value
        let previousFlag = previous.flatMap { $0.hasPrefix("-") && !$0.contains("=") ? $0 : nil }
        let rooted = ["/", "./", "../", "~/"].contains(where: candidate.hasPrefix)
        // In a structured server request, a rooted argv entry may be a POSIX
        // filename containing "#". Keep URLs and credential options protected.
        let localFile = serverRequest && rooted && !candidate.hasPrefix("//") && !candidate.contains("://")
        let privateFlag = [option, previousFlag ?? ""].contains { flag in
            if serverRequest, flag.wholeMatch(of: #/(?i)--pass[-_]?through/#) != nil { return false }
            return Self.privateOption(flag)
        }
        if privateFlag
            || value.range(of: #"(?i)(bearer\s|(?:key|token|password|secret|auth)\s*[:=])"#, options: .regularExpression) != nil
            || value.contains("?") || (!localFile && value.contains("#")) || (value.contains("://") && value.contains("@")) {
            self = .hidden
        } else if rooted {
            guard !candidate.hasPrefix("//"), !candidate.contains("://"),
                  candidate.range(of: #"\s(?:-\S|/|[\w.-]+=)"#, options: .regularExpression) == nil,
                  candidate.rangeOfCharacter(from: .controlCharacters) == nil,
                  !candidate.contains(where: { "|;\u{60}$".contains($0) }),
                  !candidate.contains("&") || (executable && candidate.range(of: #"(?<!\w)&|&(?!\w)"#, options: .regularExpression) == nil) else {
                self = .literal(value)
                return
            }
            self = .path(option: option, value: candidate)
        } else {
            self = .literal(value)
        }
    }

    private static func privateOption(_ flag: String) -> Bool {
        flag.range(of: #"(?i)(token|secret|pass(w(or)?d)?|key|auth|cookie|credential|header|bearer)"#,
                   options: .regularExpression) != nil
    }
}

struct ToolArguments: View {
    let values: [String]
    var pasteboard: NSPasteboard = .general

    var body: some View {
        ForEach(values.indices, id: \.self) { index in
            let label = "Argument \(index + 1)"
            let argument = ToolArgument(values[index], previous: index > 0 ? values[index - 1] : nil)
            let title = Text(label).font(.astra(.callout)).foregroundStyle(AstraStyle.muted)
            switch argument {
            case let .path(option, value):
                let path = HStack(spacing: 6) {
                    Text(verbatim: WorkspaceLocation.pathLabel(value)).lineLimit(1).truncationMode(.middle)
                    WorkspacePathButton(path: value, actionLabel: "Copy argument \(index + 1) path",
                                        pasteboard: pasteboard, showsReviewButton: true)
                        .fixedSize()
                }
                let heading = HStack(spacing: 6) {
                    title
                    if !option.isEmpty { Text(verbatim: option + "=") }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { heading; path }.fixedSize()
                    VStack(alignment: .leading, spacing: 2) { heading; path }
                }
            case .literal(let text):
                HStack { title; Text(verbatim: text).textSelection(.enabled) }
            case .hidden:
                HStack { title; Text("Private value · Check the source") }
            }
        }
    }
}

struct ToolCommandSummary: View {
    let command: String
    let arguments: [String]
    var pasteboard: NSPasteboard = .general

    var body: some View {
        if case .path(_, let path) = ToolArgument(command, executable: true) {
            HStack(spacing: 6) {
                Text(verbatim: WorkspaceLocation.pathLabel(path)).font(.astra(.callout, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                WorkspacePathButton(path: path, actionLabel: "Copy executable path",
                                    pasteboard: pasteboard, showsReviewButton: true)
            }
        } else {
            Text("Check the executable in the source settings.")
        }
        if !arguments.isEmpty {
            AstraDisclosure(arguments.count == 1 ? "1 argument" : "\(arguments.count) arguments") {
                ToolArguments(values: arguments, pasteboard: pasteboard)
            }
        }
    }
}

struct ToolEndpoint: View {
    let address: String

    var body: some View {
        let value = address.prefix { !"?#".contains($0) }
        let stripped = value.range(of: "://").map { value[$0.upperBound...] } ?? value
        let host = stripped.prefix { $0 != "/" }
        if host.isEmpty || host.contains("@") {
            Text("Check the server address in the source settings.")
        } else if stripped.count > host.count {
            AstraDisclosure(String(host)) {
                Text(verbatim: String(value)).font(.astra(.callout)).textSelection(.enabled)
            }
        } else {
            Text(verbatim: String(host)).font(.astra(.callout))
        }
    }
}

/// A legal filename can itself end in " (executable)". Only strip the
/// annotation when the host confirms this exact entry was marked.
struct ToolFileEntry {
    let path: String
    let executable: Bool
    let ambiguous: Bool

    init(_ entry: String, index: Int, executableIndices: [Int]?) {
        let marker = " (executable)"
        executable = executableIndices?.contains(index) == true
        ambiguous = executableIndices == nil && entry.hasSuffix(marker)
        path = executable && entry.hasSuffix(marker) ? String(entry.dropLast(marker.count)) : entry
    }
}

struct ToolSupportingFiles: View {
    static let prefix = "SKILL.md · References · "
    let detail: String
    let executableIndices: [Int]?

    var body: some View {
        let files = String(detail.dropFirst(Self.prefix.count)).components(separatedBy: ", ").enumerated().map {
            ToolFileEntry($0.element, index: $0.offset, executableIndices: executableIndices)
        }
        let executable = files.filter(\.executable).count
        let count = files.count == 1 ? "1 supporting file" : "\(files.count) supporting files"
        let suffix = files.contains(where: \.ambiguous) ? " · Check executable markers" :
            executable > 0 ? " · \(executable) executable" : ""
        AstraDisclosure(count + suffix) {
            ForEach(files.indices, id: \.self) { index in
                let file = files[index]
                HStack(spacing: 6) {
                    Text(verbatim: WorkspaceLocation.pathLabel(file.path) + (file.executable ? " (executable)" : ""))
                    WorkspacePathButton(path: file.path,
                                        actionLabel: file.ambiguous ? "Copy reported entry" : "Copy supporting file \(index + 1) path",
                                        showsReviewButton: true)
                }
            }
            if files.contains(where: \.ambiguous) {
                Text("Check executable permissions at the source. A marker may be part of a filename.")
            }
        }
    }
}

struct ToolDetail: View {
    let item: LibraryItem

    @ViewBuilder var body: some View {
        if !item.detail.isEmpty {
            if item.isLocal || item.summary == "Local command" {
                if let launch = ToolCommand(detail: item.detail) {
                    ToolCommandSummary(command: launch.executable, arguments: launch.arguments)
                } else {
                    Text("Check the command in the source settings.")
                }
            } else if item.kind == "mcp" {
                ToolEndpoint(address: item.detail)
            } else if item.detail.hasPrefix(ToolSupportingFiles.prefix) {
                ToolSupportingFiles(detail: item.detail, executableIndices: item.skillExecutableIndices)
            } else {
                Text(verbatim: item.detail).font(.astra(.callout))
            }
        }
    }
}

/// Host diagnostics may append one filesystem location after the message.
/// Keep the action visible even when its path needs several lines.
struct ToolNotice: View {
    let message: String
    var pasteboard: NSPasteboard = .general

    // The host puts the complete filesystem path last in these messages.
    // Punctuation and whitespace are valid parts of the filename.
    var location: (title: String, path: String)? {
        for prefix in ["Cannot read ", "Broken link at ", "Cannot resolve ", "Expected a regular file at ",
                       "Local command · ", "Remote URL · ", "MCP server · "] where message.hasPrefix(prefix) {
            let path = String(message.dropFirst(prefix.count))
            guard ["/", "~/", "./", "../"].contains(where: path.hasPrefix) else { return nil }
            return (String(prefix.dropLast()), path)
        }
        return nil
    }

    var body: some View {
        if let location {
            HStack(spacing: 6) {
                Text(verbatim: location.title)
                Text(verbatim: WorkspaceLocation.pathLabel(location.path)).lineLimit(1).truncationMode(.middle)
                WorkspacePathButton(path: location.path, actionLabel: "Copy affected path", pasteboard: pasteboard)
            }
        } else if let start = message.range(of: #"(?<!\S)(?:/|~/|\.\.?/)"#, options: .regularExpression)?.lowerBound {
            let title = message[..<start].trimmingCharacters(in: .whitespaces)
            AstraDisclosure(title.isEmpty ? "Source details" : title) {
                Text(verbatim: message).font(.astra(.callout)).textSelection(.enabled)
            }
        } else {
            Text(verbatim: message).font(.astra(.callout)).textSelection(.enabled)
        }
    }
}
