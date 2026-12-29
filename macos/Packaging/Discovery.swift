import CoreServices
import Foundation

let brewID = "com.kashyaptan.multplx.brew"

#if APPLICATION_LAUNCHER
// The companion cask seals its prefix into the launcher. Only follow this
// installation's current link, even after a formula-only upgrade.
struct Receipt: Decodable {
    struct Source: Decodable {
        struct Versions: Decodable { let stable: String }
        let tap, spec: String
        let versions: Versions
    }
    let source: Source
}

func installedApp(in prefix: URL) -> URL? {
    let keg = prefix.appending(path: "opt/multplx").resolvingSymlinksInPath()
    let app = keg.appending(path: "libexec/Multplx.app", directoryHint: .isDirectory)
    let receipt = keg.appending(path: "INSTALL_RECEIPT.json")
    guard keg.deletingLastPathComponent().path == prefix.appending(path: "Cellar/multplx").path,
          let version = UInt64(keg.lastPathComponent), version > 0, String(version) == keg.lastPathComponent,
          receipt.resolvingSymlinksInPath().path == receipt.path,
          let data = try? Data(contentsOf: receipt, options: .mappedIfSafe), data.count <= 1024 * 1024,
          let entry = try? JSONDecoder().decode(Receipt.self, from: data),
          entry.source.tap.lowercased() == "kashyaptan/multplx", entry.source.spec == "stable",
          entry.source.versions.stable == String(version),
          app.resolvingSymlinksInPath().path == app.path,
          let bundle = Bundle(url: app), bundle.bundleIdentifier == brewID,
          bundle.object(forInfoDictionaryKey: "MultplxChannel") as? String == "homebrew" else { return nil }
    return app
}

guard Bundle.main.bundleIdentifier == brewID + ".launcher",
      let file = Bundle.main.url(forResource: "prefix", withExtension: nil),
      let path = try? String(contentsOf: file, encoding: .utf8), path.hasPrefix("/"),
      let app = installedApp(in: URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath())
else { exit(1) }
_ = LSRegisterURL(app as CFURL, false)
let open = Process()
open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
open.arguments = [app.path]
try open.run()
open.waitUntilExit()
exit(open.terminationStatus)
#else
// Explicit source install or ordinary formula use. Never open the app here.
#if DEVELOPMENT_INSTALL
let identifier = "com.kashyaptan.multplx.dev"
#else
let identifier = brewID
#endif
guard CommandLine.arguments.count == 2 else { exit(2) }
let app = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
guard Bundle(url: app)?.bundleIdentifier == identifier else { exit(1) }
exit(LSRegisterURL(app as CFURL, false) == noErr ? 0 : 1)
#endif
