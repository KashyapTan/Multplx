import AppKit

@main
@MainActor
final class FullscreenWindowFixture: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?

    static func main() {
        let app = NSApplication.shared
        let fixture = FullscreenWindowFixture()
        app.delegate = fixture
        app.setActivationPolicy(.regular)
        withExtendedLifetime(fixture) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 640, height: 480),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        self.window = window
        window.title = "Fullscreen fixture"
        window.delegate = self
        window.collectionBehavior = .fullScreenPrimary
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        if CommandLine.arguments.contains("--windowed") {
            window.title = "Windowed fixture ready"
        } else {
            DispatchQueue.main.async { window.toggleFullScreen(nil) }
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        window?.title = "Fullscreen fixture ready"
    }
}
