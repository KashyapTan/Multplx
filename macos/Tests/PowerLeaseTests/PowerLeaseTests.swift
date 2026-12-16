import Foundation
import Testing
@testable import PowerLease

@Test func powerLeaseRequiresMatchingKernelAndStoredState() {
    let header = "System-wide power settings:\n"
    let current = "Currently in use:\n sleep 0\n"
    let off = header + " SleepDisabled 0\n" + current
    let on = header + " SleepDisabled\t\t1\n" + current
    #expect(SleepReport.reconcile(live: false, report: header + current) == false)
    #expect(SleepReport.reconcile(live: false, report: off) == false)
    #expect(SleepReport.reconcile(live: true, report: on) == true)
    #expect(SleepReport.reconcile(live: true, report: off) == nil)
    #expect(SleepReport.reconcile(live: false, report: on) == nil)
    #expect(SleepReport.reconcile(live: nil, report: header + current) == nil)
    for malformed in ["", header, current, on + on, on + "SleepDisabled 0", header + "SleepDisabled ??\n" + current] {
        #expect(SleepReport.reconcile(live: false, report: malformed) == nil)
    }
}

@Test func powerLeaseActionIsBoundedAndCannotBeRetargeted() throws {
    let token = UUID()
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    for invalid in [Int.min, -1, 0, 86_341, Int.max] {
        #expect(PowerRequest.make(.start(invalid), parent: 7, child: 8, token: token, now: now) == nil)
    }
    #expect(PowerRequest.make(.start(90), parent: 7, child: 7, token: token, now: now) == nil)
    let source = try #require(PowerRequest.make(.start(90), parent: 7, child: 8, token: token, now: now))
    #expect(source.contains("2000000090 - stamp"))
    #expect(source.contains("state false && present 1 && budget || exit 1"))
    #expect(source.contains("/bin/ps -p 8 -o ppid=,comm="))
    #expect(source.contains(token.uuidString))
    #expect(source.contains("/usr/bin/caffeinate -i -w 8 -t"))
    #expect(source.contains("trap release EXIT"))
    #expect(source.components(separatedBy: "/usr/bin/pmset disablesleep 1").count == 2)
    let repair = try #require(PowerRequest.make(.restore, parent: 7, child: 8, token: token, now: now))
    #expect(repair.contains("2000000120 - stamp"))
    #expect(repair.contains(token.uuidString))
    #expect(repair.contains("/bin/ps -p 8 -o ppid=,comm="))
    #expect(!repair.contains("disablesleep 1"))
    #expect(repair.contains("state true && present 1 && budget || exit 1"))
    for action in [source, repair] {
        #expect(action.contains("with administrator privileges"))
        #expect(action.components(separatedBy: "/usr/bin/pmset disablesleep 0").count == 2)
        for term in ["sudo", "password", "eval ", "launchctl", "sleepnow", "ssh", "displaysleep"] {
            #expect(!action.contains(term))
        }
    }
}

@Test func powerLeaseOnlyInvokesFixedSystemTools() throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Sources")
    func swiftFiles(_ dir: String) throws -> [URL] {
        let folder = root.appending(path: dir)
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }
    let code = try swiftFiles("PowerLease").map { try String(contentsOf: $0, encoding: .utf8) }.joined()
    let compact = code.filter { !$0.isWhitespace }
    #expect(compact.components(separatedBy: "Process()").count == 4)
    #expect(compact.components(separatedBy: ".executableURL=").count == 4)
    #expect(compact.components(separatedBy: ".arguments=").count == 4)
    for path in ["/usr/bin/pmset", "/bin/cat", "/usr/bin/osascript"] {
        #expect(compact.contains(".executableURL=URL(fileURLWithPath:\"\(path)\")"))
    }
    #expect(compact.contains(#"report.arguments=["-g"]"#))
    #expect(compact.contains(#"child.arguments=[]"#))
    #expect(compact.contains(#"runner.arguments=["-l","AppleScript"]"#))
    for term in ["ProcessInfo", "getenv", "NSAppleScript", "posix_spawn", "popen(", "system(", "SwiftTerm"] {
        #expect(!code.contains(term))
    }
    for dir in ["Multplx", "HostBridge", "MultplxService"] where FileManager.default.fileExists(atPath: root.appending(path: dir).path) {
        for file in try swiftFiles(dir) where file.lastPathComponent != "StayAwakeWidgetPower.swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains("import PowerLease"), "Unexpected power access in \(file.lastPathComponent)")
        }
    }
}
