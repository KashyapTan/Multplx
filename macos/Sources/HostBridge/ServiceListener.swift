import Foundation

@objc protocol HostRPC {
    func identify(_ fingerprint: String, reply: @escaping (Bool) -> Void)
    func exchange(_ request: Data, reply: @escaping (Data?) -> Void)
}

@objc protocol ViewerRPC {
    func changed(_ owner: String, cursor: UInt64, acknowledge: @escaping () -> Void)
}

// NSXPC supplies a thread-safe one-shot reply but imports the ObjC block
// without a Sendable annotation.
private struct XPCReply: @unchecked Sendable {
    let send: (Data?) -> Void
}

final class Viewer: NSObject, HostRPC, @unchecked Sendable {
    private let lock = NSLock()
    private let relay: HostRelay
    private let fingerprint: String
    private weak var connection: NSXPCConnection?
    private var identified = false
    private var greeted = false
    private var sending = false
    private var latest: (String, UInt64)?

    init(connection: NSXPCConnection, relay: HostRelay, fingerprint: String) {
        self.connection = connection
        self.relay = relay
        self.fingerprint = fingerprint
    }

    func identify(_ fingerprint: String, reply: @escaping (Bool) -> Void) {
        reply(lock.withLock {
            greeted = false
            identified = self.fingerprint == fingerprint
            return identified
        })
    }

    func exchange(_ request: Data, reply: @escaping (Data?) -> Void) {
        guard let frame = try? Wire.decode(request, request: true),
              lock.withLock({ identified && (greeted || frame.op == "hello") })
        else { return reply(nil) }
        let responder = XPCReply(send: reply)
        relay.exchange(request) { [weak self] data in
            if let self, let data, frame.op == "hello" || frame.isShutdown,
               let response = try? Wire.decode(data, request: false) {
                self.lock.withLock {
                    if frame.op == "hello", response.type == "snapshot" { self.greeted = true }
                    if frame.isShutdown, response.type == "receipt" {
                        self.greeted = false
                        self.identified = false
                    }
                }
            }
            responder.send(data)
        }
    }

    func invalidate() { connection?.invalidate() }

    // At most one outstanding invalidation per viewer. A lagging viewer
    // fetches the current snapshot, never an unbounded queue of old events.
    func offer(_ owner: String, _ cursor: UInt64) {
        let ready = lock.withLock {
            guard identified else { return false }
            if sending { latest = (owner, cursor); return false }
            sending = true
            return true
        }
        if ready { send(owner, cursor) }
    }

    private func send(_ owner: String, _ cursor: UInt64) {
        let proxy = connection?.remoteObjectProxyWithErrorHandler { [weak self] _ in self?.invalidate() }
        (proxy as? ViewerRPC)?.changed(owner, cursor: cursor) { [weak self] in
            guard let self else { return }
            let next = self.lock.withLock {
                defer { self.latest = nil }
                self.sending = self.latest != nil
                return self.latest
            }
            if let next { self.send(next.0, next.1) }
        }
    }
}

private final class Viewers: @unchecked Sendable {
    let lock = NSLock()
    var all: [UUID: Viewer] = [:]
    var current: [Viewer] { lock.withLock { Array(all.values) } }
}

final class ServiceListener: NSObject, NSXPCListenerDelegate {
    let identity: ServiceIdentity
    let relay: HostRelay
    private let viewers = Viewers()

    init(_ identity: ServiceIdentity) {
        self.identity = identity
        let clients = viewers
        relay = HostRelay(launch: {
            let mode = Preference(identity)
            let lease = try ModeLock(mode.directory)
            guard mode.choice == .on else { throw BridgeFailure.permission }
            try identity.verifyInstallation(service: true)
            return HostLaunch(executable: identity.executable, home: identity.home, lease: lease)
        }, changed: { owner, cursor in
            for client in clients.current { client.offer(owner, cursor) }
        }, lost: {
            for client in clients.current { client.invalidate() }
        })
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard ServiceIdentity.accepts(connection), Preference(identity).choice == .on else { return false }
        let key = UUID()
        let viewer = Viewer(connection: connection, relay: relay, fingerprint: identity.fingerprint)
        guard viewers.lock.withLock({
            guard viewers.all.count < 8 else { return false }
            viewers.all[key] = viewer
            return true
        }) else { return false }
        connection.exportedInterface = NSXPCInterface(with: HostRPC.self)
        connection.exportedObject = viewer
        connection.remoteObjectInterface = NSXPCInterface(with: ViewerRPC.self)
        connection.invalidationHandler = { [viewers] in
            viewers.lock.withLock { viewers.all[key] = nil }
        }
        connection.interruptionHandler = { [weak viewer] in viewer?.invalidate() }
        connection.resume()
        return true
    }
}

public enum BackgroundService {
    public static func run() throws -> Never {
        let identity = try ServiceIdentity.load(service: true)
        let delegate = ServiceListener(identity)
        let listener = NSXPCListener(machServiceName: identity.label)
        listener.setConnectionCodeSigningRequirement(identity.appRequirement)
        listener.delegate = delegate
        listener.resume()
        return withExtendedLifetime((listener, delegate)) { dispatchMain() }
    }
}
