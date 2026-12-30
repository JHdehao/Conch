import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if canImport(Network)
import Network
#endif

/// Bytes from the server, queued by the transport and read synchronously by the RFB
/// client on its own thread (so the decoder can be plain sequential code).
final class RFBInput: @unchecked Sendable {
    private let condition = NSCondition()
    private var buffer: [UInt8] = []
    private var offset = 0
    private var ended = false
    private var failure: Error?
    /// When bytes last arrived, for spotting a link that went silent.
    private(set) var lastActivity = Date()

    func feed(_ data: Data) {
        condition.lock()
        buffer.append(contentsOf: data)
        lastActivity = Date()
        condition.signal()
        condition.unlock()
    }

    /// No more bytes will come; readers waiting for more get `error` (or `RFBError.closed`).
    func finish(_ error: Error? = nil) {
        condition.lock()
        if !ended {
            ended = true
            failure = error
        }
        condition.broadcast()
        condition.unlock()
    }

    /// Bytes have arrived that nobody has read yet.
    var hasUnread: Bool {
        condition.lock()
        defer { condition.unlock() }
        return buffer.count > offset
    }

    var secondsSinceActivity: TimeInterval {
        condition.lock()
        defer { condition.unlock() }
        return Date().timeIntervalSince(lastActivity)
    }

    /// Blocks until `count` bytes are available, then hands them to `body` in place.
    func read<T>(_ count: Int, _ body: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T {
        condition.lock()
        defer { condition.unlock() }
        while buffer.count - offset < count {
            if ended { throw failure ?? RFBError.closed }
            condition.wait()
        }
        let result = try buffer.withUnsafeBufferPointer { all in
            try body(UnsafeBufferPointer(rebasing: all[offset..<offset + count]))
        }
        offset += count
        // Drop what's been read once it's most of the buffer, so it doesn't grow forever.
        if offset > 1 << 20, offset * 2 > buffer.count {
            buffer.removeFirst(offset)
            offset = 0
        }
        return result
    }

    func bytes(_ count: Int) throws -> [UInt8] { try read(count) { Array($0) } }
    func skip(_ count: Int) throws {
        var left = count
        while left > 0 {
            let step = min(left, 1 << 16)
            try read(step) { _ in }
            left -= step
        }
    }
    func u8() throws -> UInt8 { try read(1) { $0[0] } }
    func u16() throws -> UInt16 { try read(2) { UInt16($0[0]) << 8 | UInt16($0[1]) } }
    func u32() throws -> UInt32 {
        try read(4) { UInt32($0[0]) << 24 | UInt32($0[1]) << 16 | UInt32($0[2]) << 8 | UInt32($0[3]) }
    }
    func s32() throws -> Int32 { Int32(bitPattern: try u32()) }
}

/// A byte pipe to a VNC server. Two kinds: a socket descriptor (Conch's own Tailscale
/// node hands one back) and an NWConnection (system networking, so VPNs like Shadowrocket
/// and the LAN work too).
protocol RFBTransport: AnyObject, Sendable {
    /// Starts delivering the server's bytes into `input`, finishing it when the link ends.
    func start(input: RFBInput)
    func send(_ data: Data)
    func close()
}

/// A connected stream socket (from `Tailscale.dial`); takes ownership of the descriptor.
final class RFBSocketTransport: RFBTransport, @unchecked Sendable {
    private let fd: Int32
    private let queue = DispatchQueue(label: "conch.vnc.socket")
    private var source: DispatchSourceRead?
    private var input: RFBInput?
    private var closed = false

    init(fd: Int32) {
        self.fd = fd
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    func start(input: RFBInput) {
        queue.async { [self] in
            guard !closed else {
                input.finish(nil)
                return
            }
            self.input = input
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            var chunk = [UInt8](repeating: 0, count: 1 << 16)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                let count = chunk.withUnsafeMutableBytes { recv(self.fd, $0.baseAddress, $0.count, 0) }
                if count > 0 {
                    input.feed(Data(chunk[..<count]))
                } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    let error: Error? = count == 0 ? nil : POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    self.shutDown(error)
                }
            }
            source.setCancelHandler { [fd] in _ = Self.closeDescriptor(fd) }
            self.source = source
            source.resume()
        }
    }

    func send(_ data: Data) {
        queue.async { [self] in
            guard !closed else { return }
            var sent = 0
            data.withUnsafeBytes { raw in
                while sent < raw.count {
                    let count = Self.sendBytes(fd, raw.baseAddress! + sent, raw.count - sent)
                    if count > 0 {
                        sent += count
                    } else if count < 0, errno == EAGAIN || errno == EINTR {
                        var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let ready = poll(&poller, 1, 5000)
                        if ready > 0 {
                            if Int32(poller.revents) & (POLLERR | POLLHUP | POLLNVAL) != 0 {
                                shutDown(POSIXError(.EPIPE))
                                return
                            }
                        } else if ready == 0 {
                            shutDown(POSIXError(.ETIMEDOUT))
                            return
                        } else if errno != EINTR {
                            shutDown(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                            return
                        }
                    } else {
                        shutDown(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                        return
                    }
                }
            }
        }
    }

    func close() {
        queue.async { [self] in shutDown(nil) }
    }

    private func shutDown(_ error: Error?) {
        guard !closed else { return }
        closed = true
        input?.finish(error)
        if let source {
            source.cancel()
        } else {
            _ = Self.closeDescriptor(fd)
        }
    }

    private static func sendBytes(_ fd: Int32, _ pointer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.send(fd, pointer, count, 0)
        #else
        Glibc.send(fd, pointer, count, Int32(MSG_NOSIGNAL))
        #endif
    }

    private static func closeDescriptor(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.close(fd)
        #else
        Glibc.close(fd)
        #endif
    }
}

#if canImport(Network)
/// System networking, so whatever the phone routes (Shadowrocket's Tailscale, the LAN,
/// cellular) is reachable.
final class RFBNetworkTransport: RFBTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "conch.vnc.network")

    private init(connection: NWConnection) {
        self.connection = connection
    }

    struct ConnectError: LocalizedError {
        let errorDescription: String?
    }

    /// Connects, waiting up to `timeout` for the link to be ready.
    static func connect(host: String, port: Int, timeout: TimeInterval = 15) async throws -> RFBNetworkTransport {
        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw ConnectError(errorDescription: String(localized: "端口无效：\(port)"))
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: NWParameters(tls: nil, tcp: tcp))
        let transport = RFBNetworkTransport(connection: connection)
        let once = Once()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RFBNetworkTransport, Error>) in
                var lastProblem: NWError?
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.run { continuation.resume(returning: transport) }
                    case .waiting(let error):
                        lastProblem = error
                    case .failed(let error):
                        once.run { continuation.resume(throwing: error) }
                    case .cancelled:
                        once.run { continuation.resume(throwing: CancellationError()) }
                    default:
                        break
                    }
                }
                connection.start(queue: transport.queue)
                transport.queue.asyncAfter(deadline: .now() + timeout) {
                    once.run {
                        connection.cancel()
                        let reason = lastProblem.map { "（\($0.localizedDescription)）" } ?? ""
                        continuation.resume(throwing: ConnectError(errorDescription: String(localized: "连接 \(host):\(port) 超时\(reason)。")))
                    }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    func start(input: RFBInput) {
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed(let error): input.finish(error)
            case .cancelled: input.finish(nil)
            default: break
            }
        }
        receive(into: input)
    }

    private func receive(into input: RFBInput) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] data, _, isComplete, error in
            if let data, !data.isEmpty { input.feed(data) }
            if let error {
                input.finish(error)
            } else if isComplete {
                input.finish(nil)
            } else {
                self?.receive(into: input)
            }
        }
    }

    func send(_ data: Data) {
        connection.send(content: data, completion: .idempotent)
    }

    func close() {
        connection.cancel()
    }
}

/// Runs a closure at most once across threads (continuations must resume exactly once).
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}
#endif
