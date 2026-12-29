// Read-only Launch Services probe for the disposable Homebrew runner.
// Never register the bundle as part of proving it can be found.
import AppKit

let arguments = CommandLine.arguments
let expected = URL(fileURLWithPath: arguments[2]).resolvingSymlinksInPath()
for _ in 0..<(Int(arguments[3]) ?? 1) {
    let matches = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: arguments[1])
    if matches.contains(where: { $0.resolvingSymlinksInPath().path == expected.path }) {
        print("Launch Services found \(arguments[1]) at \(expected.path)")
        exit(0)
    }
    Thread.sleep(forTimeInterval: 0.5)
}
print("Launch Services has not listed \(arguments[1]) at \(expected.path)")
exit(1)
