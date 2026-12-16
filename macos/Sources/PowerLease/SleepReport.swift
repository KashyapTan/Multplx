import Foundation
import IOKit

/// A valid system-wide report may omit an unset SleepDisabled preference. A
/// missing report or live flag, inconsistent observations and malformed values
/// must never grant permission to change power settings or forget an intent.
enum SleepReport {
    static func reconcile(live: Bool?, report: String) -> Bool? {
        let lines = report.components(separatedBy: .newlines)
        guard let live, let header = lines.firstIndex(of: "System-wide power settings:"),
              let current = lines.firstIndex(of: "Currently in use:"), header < current,
              lines.lastIndex(of: lines[header]) == header,
              lines.lastIndex(of: lines[current]) == current else { return nil }
        var saved: Bool?
        for (index, line) in lines.enumerated() where line.contains("SleepDisabled") {
            let words = line.split(whereSeparator: \.isWhitespace)
            guard index > header, index < current, saved == nil, words.count == 2,
                  words[0] == "SleepDisabled", ["0", "1"].contains(words[1]) else { return nil }
            saved = words[1] == "1"
        }
        return live == (saved ?? false) ? live : nil
    }

    static func live() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(service, "SleepDisabled" as CFString,
                                                       kCFAllocatorDefault, 0)?.takeRetainedValue(),
              CFGetTypeID(raw) == CFBooleanGetTypeID() else { return nil }
        return raw as? Bool
    }

    static func read() async -> Bool? {
        await Task.detached(priority: .utility) {
            let report = Process()
            report.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            report.arguments = ["-g"]
            report.environment = ["LC_ALL": "C"]
            report.standardInput = FileHandle.nullDevice
            report.standardError = FileHandle.nullDevice
            let pipe = Pipe()
            report.standardOutput = pipe
            do {
                try report.run()
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                    if report.isRunning { report.terminate() }
                }
                defer { try? pipe.fileHandleForReading.close() }
                let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
                report.waitUntilExit()
                guard report.terminationStatus == 0, data.count <= 262_144,
                      let output = String(data: data, encoding: .utf8) else { return nil }
                return reconcile(live: live(), report: output)
            } catch { return nil }
        }.value
    }
}
