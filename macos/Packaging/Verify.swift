import Foundation

@main
enum Verify {
    static func main() {
        let app: Bundle
        if CommandLine.arguments.count == 1 {
            app = .main
        } else if CommandLine.arguments.count == 2, let target = Bundle(path: CommandLine.arguments[1]) {
            app = target
        } else {
            exit(2)
        }
        do {
            try BundleManifest.verify(app)
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }
}
