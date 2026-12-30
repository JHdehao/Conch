import CryptoKit
import Foundation
import TailscaleC
import os

private let log = Logger(subsystem: "com.tj.conch", category: "wda-bridge")

/// Serves the WebDriverAgent Conch started to the user's computers over Conch's own
/// Tailscale node. While Conch's session runs it holds the phone's RemotePairing service,
/// so a computer can't open its own tunnel to the phone (vendor/conch-wda wda-keeper);
/// instead it connects to this node's port 8100, sends the token and a newline, and from
/// then on talks to 127.0.0.1:8100. The token is the hex SHA-256 of "conch-wda-bridge" +
/// the pairing file's private key, which only the computers holding that file have.
/// Runs while Conch's WebDriverAgent does (WDALauncher); bridged use counts as phone use,
/// so the idle timer doesn't end WebDriverAgent under a computer that's using it.
@MainActor
enum WDABridge {
    nonisolated static let port = 8100
    private static var running: Flag?

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    static func start(pairing: URL) {
        #if os(iOS)
        guard running == nil, Tailscale.shared.isRunning, let token = token(pairing) else { return }
        let listener: Int32
        do {
            listener = try Tailscale.shared.listen(port: port)
        } catch {
            log.error("listen failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        let stop = Flag()
        running = stop
        Thread.detachNewThread { acceptLoop(listener, token: token, stop: stop) }
        #endif
    }

    static func stop() {
        running?.set()
        running = nil
    }

    private static func token(_ pairing: URL) -> String? {
        guard let data = try? Data(contentsOf: pairing),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let key = plist["private_key"] as? Data else { return nil }
        return SHA256.hash(data: Data("conch-wda-bridge".utf8) + key).map { String(format: "%02x", $0) }.joined()
    }

    /// Takes connections until stopped, or until the node goes away (the listener hangs up).
    nonisolated private static func acceptLoop(_ listener: Int32, token: String, stop: Flag) {
        defer {
            Tailscale.closeListener(listener)
            Task { @MainActor in if running === stop { running = nil } }
        }
        while !stop.isSet {
            var poller = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, 1000)
            if ready < 0, errno != EINTR { return }
            guard ready > 0 else { continue }
            var conn: tailscale_conn = -1
            guard tailscale_accept(listener, &conn) == 0 else { return }
            Thread.detachNewThread { serve(conn, token: token) }
        }
    }

    nonisolated private static func serve(_ conn: Int32, token: String) {
        defer { shutdown(conn, SHUT_RDWR); close(conn) }
        noSigPipe(conn)
        guard readLine(conn, max: token.utf8.count + 1, seconds: 5) == token else { return }
        Task { @MainActor in PhoneToolbox.lastUse = .now }
        let wda = socket(AF_INET, SOCK_STREAM, 0)
        guard wda >= 0 else { return }
        defer { close(wda) }
        noSigPipe(wda)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(wda, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return }
        pump(conn, wda)
        Task { @MainActor in PhoneToolbox.lastUse = .now }
    }

    /// Writing to a closed socket would otherwise raise SIGPIPE and end the app.
    nonisolated private static func noSigPipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    nonisolated private static func readLine(_ fd: Int32, max: Int, seconds: Int) -> String? {
        let deadline = CFAbsoluteTimeGetCurrent() + Double(seconds)
        defer {
            var timeout = timeval()
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
        var line: [UInt8] = []
        var byte: UInt8 = 0
        while line.count < max {
            let remaining = deadline - CFAbsoluteTimeGetCurrent()
            guard remaining > 0 else { return nil }
            let whole = Int(remaining)
            let micros = Int32((remaining - Double(whole)) * 1_000_000)
            var timeout = timeval(tv_sec: whole, tv_usec: micros)
            if timeout.tv_sec == 0 && timeout.tv_usec == 0 { timeout.tv_usec = 1_000 }
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            guard read(fd, &byte, 1) == 1 else { return nil }
            if byte == UInt8(ascii: "\n") { return String(decoding: line, as: UTF8.self) }
            line.append(byte)
        }
        return nil
    }

    /// Copies both ways until either side closes.
    nonisolated private static func pump(_ a: Int32, _ b: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        var fds = [pollfd(fd: a, events: Int16(POLLIN), revents: 0), pollfd(fd: b, events: Int16(POLLIN), revents: 0)]
        var lastTouch = CFAbsoluteTimeGetCurrent()
        while true {
            if poll(&fds, 2, -1) < 0 {
                if errno == EINTR { continue }
                return
            }
            for (index, entry) in fds.enumerated() where entry.revents != 0 {
                let count = read(entry.fd, &buffer, buffer.count)
                guard count > 0, writeAll(index == 0 ? b : a, buffer, count) else { return }
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastTouch >= 1 {
                    lastTouch = now
                    Task { @MainActor in PhoneToolbox.lastUse = .now }
                }
            }
        }
    }

    nonisolated private static func writeAll(_ fd: Int32, _ buffer: [UInt8], _ count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let written = buffer.withUnsafeBytes { write(fd, $0.baseAddress! + sent, count - sent) }
            guard written > 0 else { return false }
            sent += written
        }
        return true
    }
}
