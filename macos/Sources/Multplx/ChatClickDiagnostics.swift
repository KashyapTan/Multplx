#if MULTPLX_UI_TESTS
import Darwin
import Foundation

/// Aggregate event routing in the signed UI fixture. The only output is
/// integer counts under a fixed set of keys. Never capture the event itself.
enum ChatClickDiagnostics {
    enum Phase: String {
        case installed, down, outside, armed, drag, up, invalidated, linked, committed, closed, shown, hidden
    }

    private static let writer = DispatchQueue(label: "Multplx.UITests.ChatClickDiagnostics")
    @MainActor private static var counts = [String: Int]()
    @MainActor private static var pending = false

    @MainActor static func record(_ phase: Phase) {
        counts[phase.rawValue, default: 0] += 1
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async {
            pending = false
            let snapshot = counts
            writer.async { save(snapshot) }
        }
    }

    private static func save(_ counts: [String: Int]) {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard let path = ProcessInfo.processInfo.environment["MX_UI_TEST_HOME"],
              let home = NativeUITestHome.validate(path, temporary: temporary) else { return }
        let directory = home.deletingLastPathComponent().appending(path: ".host-e2e")
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o7777 == 0o700,
              let data = try? JSONEncoder().encode(counts) else { return }
        let file = directory.appending(path: "message-click.json")
        if lstat(file.path, &info) == 0 {
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return }
        } else if errno != ENOENT { return }
        try? data.write(to: file, options: .atomic)
    }
}
#endif
