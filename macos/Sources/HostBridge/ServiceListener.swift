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

// Every authenticated XPC connection owns a separate render scope. An app
// can request release of its own scope without a current chat projection.
struct WidgetViewerScope: Sendable {
    // Only inspect the envelope. Forward the private payload as opaque bytes.
    private struct PrivateEnvelope: Decodable {
        enum Keys: String, CodingKey { case op, viewer }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            guard try fields.decode(String.self, forKey: .op) == "private_https_execute",
                  !fields.contains(.viewer) else { throw BridgeFailure.invalid }
        }
    }

    let id = UUID()

    func bind(_ data: Data, operation: String?) throws -> Data? {
        if operation == "private_https_execute" {
            guard data.last == 0x7d, (try? JSONDecoder().decode(PrivateEnvelope.self, from: data)) != nil
            else { throw BridgeFailure.invalid }
            var frame = Data(data.dropLast())
            frame.append(contentsOf: #","viewer":"\#(id.uuidString)"}"#.utf8)
            guard frame.count <= Wire.limit else { throw BridgeFailure.invalid }
            return frame
        }
        guard operation == "settings" || operation == "release_widget_viewer"
                || operation == "release_widget_mount" else { return nil }
        guard var frame = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              frame["op"] as? String == operation else { throw BridgeFailure.invalid }
        if operation == "release_widget_mount" {
            guard Set(frame.keys) == ["v", "id", "op", "token"],
                  frame["token"] is String else { throw BridgeFailure.invalid }
            frame["viewer"] = id.uuidString
        } else if operation == "release_widget_viewer" {
            guard Set(frame.keys) == ["v", "id", "op"] else { throw BridgeFailure.invalid }
            frame["viewer"] = id.uuidString
        } else {
            guard var action = frame["action"] as? [String: Any],
                  let kind = action["kind"] as? String, kind == "widgets" || kind == "secret_use" else { return nil }
            guard action["viewer"] == nil else { throw BridgeFailure.invalid }
            action["viewer"] = id.uuidString
            frame["action"] = action
        }
        return try JSONSerialization.data(withJSONObject: frame, options: [.withoutEscapingSlashes])
    }
}

final class Viewer: NSObject, HostRPC, @unchecked Sendable {
    private let lock = NSLock()
    // Relay events can take lock during synchronous admission. Keep the
    // order of admission and disconnect independent of that event lock.
    private let widgetOrder = NSLock()
    private let scope = WidgetViewerScope()
    private var usedWidgets = false
    private var detached = false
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
            guard !detached else { return false }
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
        do {
            if let scoped = try scope.bind(request, operation: frame.op) {
                return widgetOrder.withLock {
                    guard lock.withLock({ !detached }) else { return reply(nil) }
                    usedWidgets = true
                    relay.exchange(scoped) { responder.send($0) }
                }
            }
        } catch { return reply(nil) }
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

    func detach(_ completed: @escaping @Sendable () -> Void) {
        widgetOrder.withLock {
            guard lock.withLock({
                guard !detached else { return false }
                detached = true
                identified = false
                greeted = false
                latest = nil
                return true
            }) else { return }
            if usedWidgets {
                relay.releaseWidgets(scope.id, completed: completed)
            } else {
                completed()
            }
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
        connection.invalidationHandler = { [viewers, viewer] in
            // Hold this viewer's admission until the host has processed its
            // cleanup or exited. There can be at most eight such requests.
            viewer.detach {
                viewers.lock.withLock { viewers.all[key] = nil }
            }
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
