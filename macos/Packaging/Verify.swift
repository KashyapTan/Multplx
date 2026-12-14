import Foundation

@main
enum Verify {
    static func main() {
        guard CommandLine.arguments.count == 2, let app = Bundle(path: CommandLine.arguments[1]) else { exit(2) }
        do {
            try BundleManifest.verify(app)
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }
}
