import Foundation

// Ordinary verification may download a comparison archive. Only an explicit
// installation gets the host's 600-second installer budget plus verification.
public func hostRequestTimeout(_ operation: String?, ordinary: TimeInterval, request: Data? = nil) -> TimeInterval {
    guard operation == "adopt_provider" else { return ordinary }
    struct Install: Decodable { let install_with_homebrew: Bool }
    if let request, (try? JSONDecoder().decode(Install.self, from: request))?.install_with_homebrew == true {
        return 720
    }
    return 120
}

private final class ResultSlot<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: CheckedContinuation<Value, Error>?

    init(_ reply: CheckedContinuation<Value, Error>) { self.reply = reply }

    func finish(_ result: Result<Value, Error>) {
        let pending = lock.withLock {
            defer { reply = nil }
            return reply
        }
        pending?.resume(with: result)
    }
}

private final class Notifications: NSObject, ViewerRPC, @unchecked Sendable {
    let lock = NSLock()
    var update: (@Sendable (String, UInt64) -> Void)?
    var lost: (@Sendable () -> Void)?

    func changed(_ owner: String, cursor: UInt64, acknowledge: @escaping () -> Void) {
        lock.withLock { update }?(owner, cursor)
        acknowledge()
    }
}

// A broken connection never reconnects by sending a mutation on the same
// NSXPCConnection. Only a new hello can establish a new session.
private actor Connection {
    let notices = Notifications()
    private var session: NSXPCConnection?
    private var token = UUID()
    private var ready = false
    private var pending = 0

    func disconnect(_ expected: UUID? = nil, report: Bool = false) {
        guard expected == nil || expected == token else { return }
        token = UUID()
        ready = false
        session?.invalidate()
        session = nil
        if report { notices.lock.withLock { notices.lost }?() }
    }

    private func request<T: Sendable>(_ connection: NSXPCConnection, operation: String? = nil, bytes: Data? = nil,
                                     _ send: (HostRPC, ResultSlot<T>) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let slot = ResultSlot(continuation)
            DispatchQueue.global().asyncAfter(deadline: .now() + hostRequestTimeout(operation, ordinary: 20, request: bytes)) {
                slot.finish(.failure(BridgeFailure.interrupted))
            }
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
                slot.finish(.failure(BridgeFailure.interrupted))
            }) as? HostRPC else { return slot.finish(.failure(BridgeFailure.interrupted)) }
            send(proxy, slot)
        }
    }

    func exchange(_ bytes: Data, registration: Registration) async throws -> Data {
        let frame = try Wire.decode(bytes, request: true)
        guard pending < 32 else { throw BridgeFailure.busy }
        pending += 1
        defer { pending -= 1 }
        let identity = registration.identity
        if frame.op == "hello" {
            disconnect()
            try identity.verifyInstallation(service: false)
            let connection = NSXPCConnection(machServiceName: identity.label, options: [])
            let nonce = token
            connection.setCodeSigningRequirement(identity.serviceRequirement)
            connection.exportedInterface = NSXPCInterface(with: ViewerRPC.self)
            connection.exportedObject = notices
            connection.remoteObjectInterface = NSXPCInterface(with: HostRPC.self)
            connection.interruptionHandler = { [weak self] in
                Task { await self?.disconnect(nonce, report: true) }
            }
            connection.invalidationHandler = connection.interruptionHandler
            session = connection
            connection.resume()
            let matched: Bool = try await request(connection) { proxy, slot in
                proxy.identify(identity.fingerprint) { slot.finish(.success($0)) }
            }
            guard matched, nonce == token, ServiceIdentity.accepts(connection) else {
                disconnect(nonce)
                throw BridgeFailure.identity
            }
        } else if !ready {
            throw BridgeFailure.interrupted
        }
        guard let session, registration.status.allowsConnection else { throw BridgeFailure.permission }
        let nonce = token
        do {
            try Task.checkCancellation()
            let result: Data = try await request(session, operation: frame.op, bytes: bytes) { proxy, slot in
                proxy.exchange(bytes) { response in
                    if let response { slot.finish(.success(response)) }
                    else { slot.finish(.failure(BridgeFailure.interrupted)) }
                }
            }
            let response = try Wire.decode(result, request: false)
            guard nonce == token, response.id == frame.id else { throw BridgeFailure.invalid }
            if frame.isShutdown, response.type == "receipt" { disconnect(nonce) }
            if response.type == "snapshot" {
                let data = try Wire.present(result)
                ready = true
                return data
            }
            return result
        } catch {
            disconnect(nonce)
            throw error
        }
    }
}

public final class BackgroundHost: Sendable {
    private let registration: Registration?
    private let unavailable: BackgroundStatus
    private let connection = Connection()

    public init() {
        do {
            registration = Registration(identity: try ServiceIdentity.load(service: false))
            unavailable = BackgroundStatus(BridgeFailure.unavailable.localizedDescription)
        } catch {
            registration = nil
            // Ad hoc and fixture builds have no registration capability.
            // A signed copy with unverifiable ownership must fail closed.
            let unsigned = Bundle.main.object(forInfoDictionaryKey: "MultplxTeamIdentifier") == nil
            unavailable = BackgroundStatus(error.localizedDescription, foreground: unsigned)
        }
    }

    public var status: BackgroundStatus { registration?.status ?? unavailable }

    public func onCursor(_ handler: @escaping @Sendable (String, UInt64) -> Void) {
        let notices = connection.notices
        notices.lock.withLock { notices.update = handler }
    }

    public func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
        let notices = connection.notices
        notices.lock.withLock { notices.lost = handler }
    }

    public func enable() async throws {
        guard let registration else { throw BridgeFailure.unavailable }
        try registration.enable()
    }

    public func retryRegistration() async throws {
        guard let registration else { throw BridgeFailure.unavailable }
        try registration.enable(.retry)
    }

    public func disable() async throws {
        guard let registration else { throw BridgeFailure.unavailable }
        try await registration.disable()
        await connection.disconnect()
    }

    public func exchange(_ request: Data) async throws -> Data {
        guard let registration, status.allowsConnection else { throw BridgeFailure.unavailable }
        return try await connection.exchange(request, registration: registration)
    }
}
