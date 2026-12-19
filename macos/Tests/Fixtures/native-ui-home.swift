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
        guard let physical = realpath(leaf.path, nil) else { fatalError("Cannot resolve test fixture") }
        defer { free(physical) }
        let path = String(cString: physical)
        func accepted(_ candidate: String, in directory: URL = service) -> Bool {
            NativeUITestHome.validate(candidate, temporary: directory)?.path == candidate
        }
        precondition(accepted(path, in: base) && accepted(path))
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
