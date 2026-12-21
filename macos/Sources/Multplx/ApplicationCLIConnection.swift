import CryptoKit
import Darwin
import Foundation

/// Client of an ephemeral mx socket. The app never listens or publishes a
/// workspace endpoint. A pairing code is conveyed by the user, never over IPC.
/// Only the serial queue accesses the codec. Cancellation may shut down the
/// immutable descriptor concurrently, but deinit alone closes it after I/O.
final class ApplicationCLIConnection: @unchecked Sendable {
    enum Failure: Error { case invalid, closed }
    private let queue = DispatchQueue(label: "Multplx.ApplicationCLI")
    private let fd: Int32
    private let path: String
    private var codec: Codec

    static func valid(_ code: String) -> Bool {
        code.utf8.count == 32 && code.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    init(code: String) throws {
        guard Self.valid(code) else { throw Failure.invalid }
        let digest = SHA256.hash(data: Data(code.utf8)).map { String(format: "%02x", $0) }.joined()
        path = "/tmp/mx-app-\(digest)/pair"
        codec = Codec(code: code)
        fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.closed }
    }

    deinit { Darwin.close(fd) }

    func cancel() {
        Darwin.shutdown(fd, SHUT_RDWR)
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    func open() async throws {
        try await perform { [self] in
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let bytes = Array(path.utf8) + [UInt8(0)]
            guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.invalid }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            var ignorePipe: Int32 = 1
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &ignorePipe, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.closed }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            var uid = uid_t.max
            var gid = gid_t.max
            guard connected == 0, fcntl(fd, F_SETFL, 0) == 0,
                  getpeereid(fd, &uid, &gid) == 0, uid == geteuid(), uid != 0 else { throw Failure.invalid }
            // Even if cancellation raced connect(), never wait indefinitely for a proof.
            var limit = timeval(tv_sec: 15, tv_usec: 0)
            guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size)) == 0
            else { throw Failure.closed }
            codec.binding = try read(count: 16)
            let challenge = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
            try write(codec.seal(challenge))
            codec.binding.append(challenge)
            guard try receive(maximum: 16) == Data("mx.app.v1".utf8) else { throw Failure.invalid }
            limit.tv_sec = 300
            guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size)) == 0
            else { throw Failure.closed }
        }
    }

    func request() async throws -> Data {
        try await perform { [self] in try receive(maximum: 32 * 1024) }
    }

    func respond(_ response: Data) async throws {
        guard response.count <= NativeFrame.byteLimit else { throw Failure.invalid }
        try await perform { [self] in try write(codec.seal(response)) }
    }

    private func receive(maximum: Int) throws -> Data {
        let length = try read(count: 4).reduce(0) { ($0 << 8) | Int($1) }
        guard (28...(maximum + 28)).contains(length) else { throw Failure.invalid }
        return try codec.open(read(count: length))
    }

    private func read(count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            guard let start = buffer.baseAddress else { throw Failure.invalid }
            var offset = 0
            while offset < count {
                let n = Darwin.read(fd, start.advanced(by: offset), count - offset)
                if n == 0 && offset == 0 { throw Failure.closed }
                guard n > 0 else { throw Failure.invalid }
                offset += n
            }
        }
        return data
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { throw Failure.invalid }
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.write(fd, start.advanced(by: offset), buffer.count - offset)
                guard n > 0 else { throw Failure.closed }
                offset += n
            }
        }
    }

    /// Matches crates/multplx-cli/src/app/pairing.rs. The two random
    /// challenges and alternating frame number authenticate order and direction.
    struct Codec {
        private let key: SymmetricKey
        var binding = Data()
        private var sequence: UInt64 = 0

        init(code: String) { key = SymmetricKey(data: Data(code.utf8)) }

        private mutating func aad() -> Data {
            defer { sequence += 1 }
            return binding + withUnsafeBytes(of: sequence.bigEndian) { Data($0) }
        }

        mutating func seal(_ plain: Data) throws -> Data {
            let context = aad()
            let sealed = try ChaChaPoly.seal(plain, using: key, authenticating: context).combined
            return withUnsafeBytes(of: UInt32(sealed.count).bigEndian) { Data($0) } + sealed
        }

        mutating func open(_ combined: Data) throws -> Data {
            let context = aad()
            return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: combined), using: key, authenticating: context)
        }
    }
}
