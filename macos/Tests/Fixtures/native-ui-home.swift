import Foundation

@main
struct VerifyNativeUITestHome {
    static func main() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.resolvingSymlinksInPath()
        let service = base.appending(path: "com.apple.testmanagerd")
        let uuid = UUID().uuidString
        let lab = base.appending(path: "multplx-ui." + uuid.prefix(8))
        let owner = lab.appending(path: "mx-ui-" + uuid)
        let leaf = owner.appending(path: "Workspace")
        let privateMode: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try manager.createDirectory(at: lab, withIntermediateDirectories: false, attributes: privateMode)
        defer { try? manager.removeItem(at: lab) }
        try manager.createDirectory(at: owner, withIntermediateDirectories: false, attributes: privateMode)
        try manager.createDirectory(at: leaf, withIntermediateDirectories: false, attributes: privateMode)
        func physicalPath(_ url: URL) -> String {
            guard let resolved = realpath(url.path, nil) else { fatalError("Cannot resolve test fixture") }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let path = physicalPath(leaf)
        func accepted(_ candidate: String, in directory: URL = service) -> Bool {
            NativeUITestHome.validate(candidate, temporary: directory)?.path == candidate
        }
        precondition(accepted(path, in: base) && accepted(path))
        let second = lab.appending(path: "mx-ui-" + UUID().uuidString)
        let other = second.appending(path: "Workspace")
        try manager.createDirectory(at: second, withIntermediateDirectories: false, attributes: privateMode)
        try manager.createDirectory(at: other, withIntermediateDirectories: false, attributes: privateMode)
        func preferences(_ workspace: String) -> UserDefaults? {
            NativeUITestHome.preferences(for: workspace, temporary: service)
        }
        let otherPath = physicalPath(other)
        guard let first = preferences(path), let fresh = preferences(otherPath) else {
            fatalError("Missing private test preferences")
        }
        first.set(110, forKey: "workspaceZoom")
        first.set(467, forKey: "agentSideChatWidth")
        precondition(first.synchronize())
        precondition(fresh.object(forKey: "workspaceZoom") == nil)
        precondition(fresh.object(forKey: "agentSideChatWidth") == nil)
        fresh.set(90, forKey: "workspaceZoom")
        precondition(fresh.synchronize())
        precondition(preferences(path)?.integer(forKey: "workspaceZoom") == 110)
        precondition(preferences(path)?.integer(forKey: "agentSideChatWidth") == 467)
        precondition(preferences(otherPath)?.integer(forKey: "workspaceZoom") == 90)
        let plist = owner.appending(path: "ui-preferences.plist")
        let alias = owner.appending(path: "alias")
        try manager.linkItem(at: plist, to: alias)
        precondition(preferences(path) == nil)
        try manager.removeItem(at: alias)
        try manager.moveItem(at: plist, to: alias)
        try manager.createSymbolicLink(at: plist, withDestinationURL: alias)
        precondition(preferences(path) == nil)
        try manager.removeItem(at: plist)
        try manager.removeItem(at: alias)
        precondition(preferences(path + "/child") == nil)

        let unbound = NativeUITestHome.unboundHome(in: lab).deletingLastPathComponent()
        try manager.createDirectory(at: unbound, withIntermediateDirectories: false, attributes: privateMode)
        guard let standalone = NativeUITestHome.preferences(for: nil, temporary: lab) else {
            fatalError("Missing standalone test preferences")
        }
        standalone.set(100, forKey: "workspaceZoom")
        precondition(standalone.synchronize())
        precondition(manager.fileExists(atPath: unbound.appending(path: "ui-preferences.plist").path))
        precondition(NativeUITestHome.preferences(for: "", temporary: lab) == nil)
        precondition(NativeUITestHome.preferences(for: "invalid", temporary: lab) == nil)
        precondition(preferences(otherPath)?.integer(forKey: "workspaceZoom") == 90)

        let profile = owner.appending(path: "user")
        func libraryProfile() -> String? {
            NativeUITestHome.libraryProfile(path, for: leaf.resolvingSymlinksInPath(), temporary: service)
        }
        precondition(libraryProfile() == nil)
        try manager.createSymbolicLink(at: profile, withDestinationURL: leaf)
        precondition(libraryProfile() == nil)
        try manager.removeItem(at: profile)
        try manager.createDirectory(at: profile, withIntermediateDirectories: false, attributes: privateMode)
        precondition(libraryProfile() == String(path.dropLast("Workspace".count)) + "user")
        precondition(NativeUITestHome.libraryProfile(path, for: profile, temporary: service) == nil)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: profile.path)
        precondition(libraryProfile() == nil)
        precondition(!accepted(path, in: base.appending(path: "another-service")))
        precondition(!accepted(path.replacingOccurrences(of: "multplx-ui.", with: "other-app.")))
        precondition(!accepted(path.replacingOccurrences(of: uuid, with: "unbound")))
        precondition(!accepted(path.replacingOccurrences(of: "/Workspace", with: "/../Workspace")))
        precondition(!accepted(path + "/child") && !accepted(path + "/"))
        for url in [lab, owner, leaf] {
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            precondition(!accepted(path))
            try manager.setAttributes(privateMode, ofItemAtPath: url.path)
            let moved = url.appendingPathExtension("held")
            try manager.moveItem(at: url, to: moved)
            precondition(!accepted(path))
            try manager.createSymbolicLink(at: url, withDestinationURL: moved)
            precondition(!accepted(path))
            try manager.removeItem(at: url)
            try manager.moveItem(at: moved, to: url)
        }
        try manager.removeItem(at: leaf)
        precondition(manager.createFile(atPath: path, contents: Data(), attributes: [.posixPermissions: 0o600]))
        precondition(accepted(path))
        try manager.linkItem(at: leaf, to: owner.appending(path: "alias"))
        precondition(!accepted(path))
        print("Isolated test home accepted. Unsafe names, parents, permissions and links refused.")
    }
}
