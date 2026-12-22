import Foundation
#if canImport(HostBridge)
import HostBridge

// The same IPC contract drives both modes. A lost permission or failed XPC
// handshake must never allow another foreground owner to start.
actor NativeHostConnection: NativeHostTransport {
    private let background: BackgroundHost
    private let pipe: NativeHostPipe
    private var backgroundRoute: Bool?

    init(home: URL, background: BackgroundHost) {
        self.background = background
        pipe = NativeHostPipe(home: home, executable: Bundle.main.bundleURL.appending(path: "Contents/MacOS/multplx-host"))
    }

    func exchange(_ request: Data, id: String, observe: @escaping @Sendable (NativeHostChange) -> Void) async throws -> Data {
        struct Operation: Decodable { let op: String }
        let operation = try JSONDecoder().decode(Operation.self, from: request).op
        if operation == "hello" {
            do { try BundleManifest.verify() }
            catch {
                throw NativeHostError(code: "invalid_bundle",
                    message: "Multplx could not verify the bundled runtime. Reinstall the app before reconnecting.")
            }
        }
        #if MULTPLX_UI_TESTS
        let useBackground = false
        #else
        let status = background.status
        guard status.allowsConnection || status.allowsForeground else {
            throw NativeHostError(code: "background_unavailable", message: status.message)
        }
        let useBackground = status.allowsConnection
        #endif
        if operation == "hello", backgroundRoute == nil { backgroundRoute = useBackground }
        guard backgroundRoute == useBackground else {
            throw NativeHostError(code: "background_unavailable",
                message: "Background settings changed. Verify the active session in Settings before reconnecting.")
        }
        let response: Data
        if useBackground {
            background.onCursor { owner, cursor in observe(.changed(owner: owner, cursor: cursor)) }
            background.onDisconnect { observe(.disconnected(.disconnected)) }
            do { response = try await background.exchange(request) }
            catch is CancellationError { throw CancellationError() }
            catch let error as BridgeFailure {
                switch error {
                case .timeout: throw NativeHostError.timedOut
                case .busy: throw NativeHostError.overloaded
                case .invalid: throw NativeHostError.invalidFrame
                case .exited(let status, let signal): throw NativeHostError.exited(status, signalled: signal)
                case .identity, .signature, .permission, .location, .unavailable:
                    throw NativeHostError(code: "background_unavailable", message: error.localizedDescription)
                case .interrupted, .shutdown: throw NativeHostError.disconnected
                }
            }
        } else {
            response = try await pipe.exchange(request, id: id, observe: observe)
        }
        if operation == "hello" || operation == "snapshot" {
            let frame = try NativeFrame.decode(response)
            if let current = frame.snapshot, current.service != "recovery",
               current.service != (useBackground ? "background" : "foreground") {
                throw NativeHostError.invalidFrame
            }
        }
        return response
    }

    func backgroundDisabled() {
        if backgroundRoute == true { backgroundRoute = nil }
    }

    func waitForShutdown() async throws {
        if backgroundRoute == false { try await pipe.waitForShutdown() }
        backgroundRoute = nil
    }
}
#endif
