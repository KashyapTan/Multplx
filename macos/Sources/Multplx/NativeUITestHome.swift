#if MULTPLX_UI_TESTS
import Darwin
import Foundation

enum NativeUITestHome {
    static func validate(_ path: String, temporary: URL) -> URL? {
        // macOS moves XCTest-launched children into a per-service temporary
        // directory. The fixture owner is a sibling launched outside XCTest.
        let service = temporary.lastPathComponent == "com.apple.testmanagerd"
        let base = service ? temporary.deletingLastPathComponent() : temporary
        guard base.lastPathComponent == "T", let physical = realpath(base.path, nil) else { return nil }
        defer { free(physical) }
        let prefix = String(cString: physical) + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "Workspace",
              parts[0].hasPrefix("multplx-ui."), parts[0].count == 19,
              parts[0].suffix(8).allSatisfy({ $0.isASCII && ($0.isNumber || $0.isLetter) }),
              parts[1].hasPrefix("mx-ui-"),
              let id = UUID(uuidString: String(parts[1].dropFirst(6))),
              parts[1] == "mx-ui-" + id.uuidString else { return nil }

        var current = String(cString: physical)
        for (index, component) in parts.enumerated() {
            current += "/" + component
            var metadata = stat()
            guard lstat(current, &metadata) == 0, metadata.st_uid == geteuid() else { return nil }
            // The unavailable-workspace test places an unrelated private file
            // at the leaf and expects the host to refuse it without mutation.
            let kind = metadata.st_mode & S_IFMT
            let permissions = metadata.st_mode & 0o7777
            if index == 2, kind == S_IFREG, permissions == 0o600, metadata.st_nlink == 1 { continue }
            guard kind == S_IFDIR, permissions == 0o700 else { return nil }
        }
        return URL(filePath: current)
    }
}
#endif
