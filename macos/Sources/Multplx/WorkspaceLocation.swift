import CryptoKit
import Foundation

/// Display names stay separate from the exact spelling copied to the clipboard.
enum WorkspaceLocation {
    static func label(_ value: String) -> String {
        guard ["/", "~/", "file://", "projects/", "./", "../"].contains(where: value.hasPrefix) else {
            return value
        }
        return pathLabel(value)
    }

    /// Use for a known filesystem value, including a relative file within a checkout.
    static func pathLabel(_ value: String) -> String {
        let leaf = (value as NSString).lastPathComponent
        return ["", "/", ".", ".."].contains(leaf) ? "Workspace" : leaf
    }

    static func aliases(_ values: [String]) -> String {
        values.filter { label($0) == $0 }.joined(separator: ", ")
    }

    static func distinguish(_ name: String, id: String) -> String {
        // Some legacy IDs are themselves paths. Use a stable short reference
        // rather than exposing a path fragment when names collide.
        let token = SHA256.hash(data: Data(id.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
        return name + " · " + token
    }
}

extension PortfolioProject {
    func label(in projects: [PortfolioProject]) -> String {
        let label = displayName
        return projects.contains { $0.id != id && $0.displayName == label }
            ? WorkspaceLocation.distinguish(label, id: id) : label
    }
}
