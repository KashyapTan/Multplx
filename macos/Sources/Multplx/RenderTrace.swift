import SwiftUI

#if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
import os.signpost

/// Points of Interest share a timeline with SwiftUI and Core Animation's
/// rendered frames in Instruments. No display link, frame polling or user
/// content. The only values are local view tokens, UI states and cursors.
enum RenderTrace {
    static let active = ProcessInfo.processInfo.environment["MX_RENDER_TRACE"] == "1"
    private static let log = OSLog(subsystem: "com.kashyaptan.multplx", category: .pointsOfInterest)

    static let snapshotDelayMS: Int? = {
        guard active, let raw = ProcessInfo.processInfo.environment["MX_RENDER_DELAY_MS"],
              let delay = Int(raw), [16, 40, 100, 250, 500].contains(delay) else { return nil }
        return delay
    }()

    static func event(_ name: StaticString, view: UInt64 = 0, value: UInt64) {
        guard active else { return }
        #if MULTPLX_UI_TESTS
        if writeFixture {
            let stamp = DispatchTime.now().uptimeNanoseconds
            writer.async {
                guard let file else { return }
                let entry = Record(uptimeNs: stamp, name: name.description, view: view, value: value)
                guard var data = try? JSONEncoder().encode(entry) else { return }
                data.append(0x0a)
                try? file.write(contentsOf: data)
            }
        }
        #endif
        os_signpost(.event, log: log, name: name, "view=%{public}llu value=%{public}llu", view, value)
    }
    #if MULTPLX_UI_TESTS
    // A fixture may correlate signposts with a separate video capture. Only
    // write to its validated, private parent, never inside a workspace.
    private struct Record: Encodable {
        let uptimeNs: UInt64
        let name: String
        let view, value: UInt64
    }
    private static let writeFixture = ProcessInfo.processInfo.environment["MX_RENDER_JSONL"] == "1"
    private static let writer = DispatchQueue(label: "multplx.test.render-trace", qos: .utility)
    private static let file: FileHandle? = {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard let path = ProcessInfo.processInfo.environment["MX_UI_TEST_HOME"],
              let home = NativeUITestHome.validate(path, temporary: temporary) else { return nil }
        let output = home.deletingLastPathComponent().appending(path: "render-\(getpid()).jsonl")
        let descriptor = open(output.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }()
    #endif
}

private struct RenderTraceModifier: ViewModifier {
    let kind: AstraTraceKind
    let opacity: Double?
    @Namespace private var token
    private var identity: UInt64 { UInt64(bitPattern: Int64(token.hashValue)) }
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused

    func body(content: Content) -> some View {
        content
            .onAppear {
                RenderTrace.event("View appeared", view: identity, value: kind.rawValue)
            }
            .onDisappear {
                RenderTrace.event("View disappeared", view: identity, value: kind.rawValue)
            }
            .onChange(of: identity, initial: true) { _, current in
                RenderTrace.event("View identity", view: current, value: kind.rawValue)
            }
            .onChange(of: enabled, initial: true) { _, current in
                RenderTrace.event("Control enabled", view: identity, value: current ? 1 : 0)
            }
            .onChange(of: opacity, initial: true) { _, current in
                if let current {
                    RenderTrace.event("Button opacity percent", view: identity, value: UInt64((current * 100).rounded()))
                }
            }
            .onChange(of: focused, initial: true) { _, current in
                RenderTrace.event("Focus", view: identity, value: current ? 1 : 0)
            }
            .onHover { inside in
                RenderTrace.event("Hover", view: identity, value: inside ? 1 : 0)
            }
    }
}
#endif

enum AstraTraceKind: UInt64 {
    case primary = 1, secondary, icon, selection, panel, field
}

extension View {
    @ViewBuilder func astraRenderTrace(_ kind: AstraTraceKind, opacity: Double? = nil) -> some View {
        #if DEBUG || (MULTPLX_UI_TESTS && MX_RENDER_DEBUG)
        if RenderTrace.active {
            modifier(RenderTraceModifier(kind: kind, opacity: opacity))
        } else {
            self
        }
        #else
        self
        #endif
    }
}
