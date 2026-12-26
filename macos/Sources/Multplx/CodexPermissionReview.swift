import SwiftUI

/// Only the native Codex adapter emits this exact header. The command or patch
/// after the first newline is opaque. It must be visible before a decision.
struct CodexPermissionReview {
    let original: String
    let directory: String
    let action: String

    init?(_ question: NativeQuestion, provider: String?) {
        guard question.kind == "permission" else { return nil }
        self.init(question.text, provider: provider)
    }

    init?(_ event: NativeEvent, provider: String?) {
        guard event.category == "permission", event.kind == "permission", event.actor == "provider" else { return nil }
        self.init(event.text, provider: provider)
    }

    private init?(_ text: String, provider: String?) {
        let prefix = "Allow once in "
        guard provider == "codex", text.hasPrefix(prefix + "/"),
              let end = text.firstIndex(of: "\n") else { return nil }
        let header = text[..<end]
        // The host permits any graphic ASCII item ID, never a space.
        // Anchor from the right because a directory may itself contain " (item ".
        guard header.hasSuffix(")?"), let boundary = header.range(of: " (item ", options: .backwards) else { return nil }
        let item = header[boundary.upperBound...].dropLast(2)
        let path = String(header[..<boundary.lowerBound].dropFirst(prefix.count))
        let operation = String(text[text.index(after: end)...])
        guard (1...256).contains(item.utf8.count), item.utf8.allSatisfy({ (33...126).contains($0) }),
              path.count > 1, path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                  .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !operation.isEmpty, operation.utf8.count <= 4096,
              !operation.utf8.contains(0), !operation.utf8.contains(13) else { return nil }
        original = text
        directory = path
        action = operation
    }

    // The one-line feed should show what is being requested. A command
    // and a patch share this envelope, so never infer a type from the text.
    var preview: String { action }

    var directoryLabel: String {
        let leaf = WorkspaceLocation.pathLabel(directory)
        // Managed working directories often have a digest for a basename.
        // Do not infer a project name or trust level from an opaque path.
        if (leaf.utf8.count >= 32 && leaf.allSatisfy(\.isHexDigit)) || UUID(uuidString: leaf) != nil {
            return "Working directory"
        }
        return "Working directory · " + leaf
    }
}

struct PermissionRequestText: View {
    let text: String
    let review: CodexPermissionReview?

    var body: some View {
        if let review, review.original.utf8.elementsEqual(text.utf8) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: review.action).font(.astra(.body))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text("Codex requires one-time confirmation for this operation.")
                    .font(.astra(.callout)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text(verbatim: review.directoryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                    WorkspacePathButton(path: review.directory, actionLabel: "Copy working directory path", showsReviewButton: true)
                }
                AstraDisclosure("Original request") {
                    Text(verbatim: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.astra(.body))
        } else {
            Text(verbatim: text).font(.astra(.body)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}
