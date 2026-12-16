import Foundation
import Testing
@testable import PowerLease

/// Exercise the generated control flow without AppleScript or authorization.
/// Replace every utility except awk, reject remaining executable paths and
/// disable PATH lookup before running the fixture.
private func trial(_ action: PowerRequest.Action, stamp: Int = 100, live: String = "false",
                   connected: Bool = true, delivery: String = "yes", parent: Int = 7) throws -> String {
    let source = try #require(PowerRequest.make(action, parent: 7, child: 8, token: UUID(),
                                                now: Date(timeIntervalSince1970: 100)))
    var shell = try #require(source.components(separatedBy: "do shell script \"").last)
        .components(separatedBy: "\" with administrator privileges")[0]
        .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
    for name in ["pmset", "notifyutil", "plutil", "caffeinate"] {
        shell = shell.replacingOccurrences(of: "/usr/bin/" + name, with: "fake_" + name)
    }
    for name in ["ps", "cat", "sleep", "date"] {
        shell = shell.replacingOccurrences(of: "/bin/" + name, with: "fake_" + name)
    }
    shell = shell.replacingOccurrences(of: "/usr/sbin/ioreg", with: "fake_ioreg")
    let sanitized = shell.replacingOccurrences(of: "/usr/bin/awk", with: "")
    try #require(!sanitized.contains("/bin") && !sanitized.contains("/usr") && !sanitized.contains("/sbin"))
    let mocks = #"""
    fake_ioreg() { echo "$live"; }
    fake_plutil() { read word || return 1; echo "$word"; }
    fake_pmset() {
      if [ "$1" = "-g" ]; then
        echo "System-wide power settings:"
        [ "$live" = true ] && echo ' SleepDisabled 1'
        echo 'Currently in use:'
      else
        echo "write $2"
        [ "$2" = 1 ] && live=true || live=false
      fi
    }
    fake_notifyutil() {
      if [ "$1" = '-q' ]; then
        if [ "$connected" != 1 ]; then echo "$3 0"
        elif [ "$live" = true ] && [ "$delivery" = yes ] && [ "${result+x}" = x ]; then echo "$3 2"
        else echo "$3 1"
        fi
      elif [ "$delivery" = error ]; then echo 'Failed with code 2'
      fi
      return 0
    }
    fake_ps() { echo "$parent fake_cat"; }
    fake_caffeinate() { echo "wait $*"; }
    fake_date() { echo "$stamp"; }
    fake_sleep() { echo "delay $1"; }
    """#
    let runner = Process()
    runner.executableURL = URL(fileURLWithPath: "/bin/sh")
    runner.arguments = ["-c", mocks + "\n" + shell]
    runner.environment = ["PATH": "/dev/null", "live": live, "stamp": String(stamp), "parent": String(parent),
                          "delivery": delivery, "connected": connected ? "1" : "0"]
    runner.standardInput = FileHandle.nullDevice
    let output = Pipe()
    runner.standardOutput = output
    runner.standardError = output
    try runner.run()
    let data = try output.fileHandleForReading.readToEnd() ?? Data()
    runner.waitUntilExit()
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
}

@Test func powerLeaseRequiresAcknowledgementBeforeLongWait() throws {
    #expect(try trial(.start(90)) == "write 1\nwait -i -w 8 -t 90\nwrite 0")
    #expect(try trial(.start(90), stamp: 187) == "write 1\nwait -i -w 8 -t 3\nwrite 0")
    #expect(try trial(.start(90), delivery: "error") == "write 1\nwrite 0")
    #expect(try trial(.start(90), delivery: "lost") == "write 1\ndelay 1\nwrite 0")
    #expect(try trial(.start(90), stamp: 190).isEmpty)
    #expect(try trial(.start(90), stamp: 99).isEmpty)
    #expect(try trial(.start(90), live: "unknown").isEmpty)
    #expect(try trial(.start(90), live: "true", delivery: "pending").isEmpty)
    #expect(try trial(.start(90), connected: false).isEmpty)
}

@Test func powerLeaseRecoveryRejectsLateApprovalOrDepartedOwner() throws {
    #expect(try trial(.restore, live: "true", delivery: "pending") == "write 0")
    #expect(try trial(.restore, stamp: 220, live: "true", delivery: "pending").isEmpty)
    #expect(try trial(.restore, live: "true", connected: false, delivery: "pending").isEmpty)
    #expect(try trial(.restore, live: "true", delivery: "pending", parent: 1).isEmpty)
    #expect(try trial(.restore, live: "false").isEmpty)
}
