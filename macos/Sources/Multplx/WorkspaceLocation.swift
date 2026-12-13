import CryptoKit
import Foundation

/// Display names stay separate from the exact spelling copied to the clipboard.
enum WorkspaceLocation {
    static func label(_ value: String) -> String {
        guard value.hasPrefix("/") || value.hasPrefix("~/") || value.hasPrefix("file://") || value.hasPrefix("projects/") else {
            return value
        }
        let leaf = (value as NSString).lastPathComponent
        return leaf == "/" ? "Workspace" : leaf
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
        projects.contains { $0.id != id && $0.name == name }
            ? WorkspaceLocation.distinguish(name, id: id) : name
    }
}
