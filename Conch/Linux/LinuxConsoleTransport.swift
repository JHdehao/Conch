import Foundation

extension ConnectionTarget {
    /// Stands in for a host id on the built-in Linux's terminal tabs.
    static let linuxID = UUID(uuidString: "00000000-0000-0000-0000-00000000C0C4")!

    /// The built-in Debian 13 (Kernarium) SSH target (`127.0.0.1:2222`).
    static var linux: ConnectionTarget {
        var target = ConnectionTarget(host: Host())
        target.hostID = linuxID
        target.title = "Linux"
        target.hostname = "127.0.0.1"
        target.port = Int(LinuxVM.sshPort)
        target.username = "root"
        target.authMethod = .password
        target.tmuxSession = ""
        return target
    }

    var isLinux: Bool { hostID == Self.linuxID }
}

/// A terminal tab attached to the built-in Linux's serial console (`ttyS0`).
/// Closing the tab only detaches: the VM keeps running for other tabs and for the assistant.
final class LinuxConsoleTransport: TerminalTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var listener: UUID?
    private var finished: CheckedContinuation<Void, Never>?
    private var isClosed = false

    func run(initialSize: TerminalSize, output: @escaping @Sendable (Data) -> Void) async throws {
        let id = LinuxVM.console.addListener(output: output) { [weak self] in self?.end() }
        let closedAlready = lock.withLock {
            listener = id
            return isClosed
        }
        if closedAlready {
            LinuxVM.console.removeListener(id)
            return
        }

        do {
            try await LinuxVM.shared.start()
        } catch {
            end()
            throw error
        }

        LinuxVM.console.resize(initialSize)

        await withCheckedContinuation { continuation in
            let shouldEnd = lock.withLock {
                finished = continuation
                return isClosed
            }
            if shouldEnd { end() }
        }
    }

    func send(_ data: Data) {
        LinuxVM.console.send(data)
    }

    func resize(_ size: TerminalSize) {
        LinuxVM.console.resize(size)
    }

    func close() {
        end()
    }

    private func end() {
        let (id, continuation) = lock.withLock {
            isClosed = true
            defer { listener = nil; finished = nil }
            return (listener, finished)
        }
        if let id { LinuxVM.console.removeListener(id) }
        continuation?.resume()
    }
}
