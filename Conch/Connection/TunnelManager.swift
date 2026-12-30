import Citadel
import Foundation
import Network
import NIOCore
import NIOSSH

/// Local port forwarding, the way `ssh -L` works: a port on this device is
/// listened on, and every connection to it is carried over the SSH connection to
/// a host and port the server can reach. Use it to open a dev server or dashboard
/// running on the far machine in Conch's browser.
@MainActor
@Observable
final class TunnelManager {
    static let shared = TunnelManager()

    struct Tunnel: Identifiable, Codable, Hashable {
        var id = UUID()
        var hostID: UUID
        var localPort: Int
        var remoteHost: String = "127.0.0.1"
        var remotePort: Int
        var label: String = ""
    }

    enum State: Equatable {
        case stopped
        case starting
        case running
        case failed(String)
    }

    private(set) var states: [UUID: State] = [:]
    private(set) var all: [UUID: [Tunnel]]
    private var listeners: [UUID: NWListener] = [:]
    private var clients: [UUID: SSHClient] = [:]
    /// Invalidates an in-flight `start` when the tunnel is stopped, removed or restarted.
    private var generations: [UUID: Int] = [:]
    private let defaultsKey = "tunnels"

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([UUID: [Tunnel]].self, from: data) {
            all = decoded
        } else {
            all = [:]
        }
    }

    // MARK: Stored per server

    func tunnels(for hostID: UUID) -> [Tunnel] {
        all[hostID] ?? []
    }

    func add(_ tunnel: Tunnel) {
        var list = all[tunnel.hostID] ?? []
        guard !list.contains(where: { $0.localPort == tunnel.localPort }) else { return }
        list.append(tunnel)
        all[tunnel.hostID] = list
        save()
    }

    func remove(_ tunnel: Tunnel) {
        stop(tunnel)
        var list = all[tunnel.hostID] ?? []
        list.removeAll { $0.id == tunnel.id }
        all[tunnel.hostID] = list
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    // MARK: Running

    func start(_ tunnel: Tunnel, target: ConnectionTarget) async {
        guard states[tunnel.id] != .running, states[tunnel.id] != .starting else { return }
        let generation = (generations[tunnel.id] ?? 0) + 1
        generations[tunnel.id] = generation
        states[tunnel.id] = .starting

        let password: String?
        if target.authMethod == .key {
            password = nil
        } else {
            password = target.isLinux ? (Keychain.string(for: target.passwordAccount) ?? "") : Keychain.string(for: target.passwordAccount)
        }
        let prompts = TransportPrompts(confirmHostKey: { _, _ in false })

        do {
            let connection = try await SSHConnector.connect(target: target, password: password, prompts: prompts)
            let client = connection.client
            guard generations[tunnel.id] == generation,
                  states[tunnel.id] == .starting,
                  all[tunnel.hostID]?.contains(where: { $0.id == tunnel.id }) == true else {
                try? await client.close()
                return
            }
            do {
                guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: tunnel.localPort)) else {
                    throw TunnelError.badPort
                }
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
                let listener = try NWListener(using: parameters)
                listener.newConnectionHandler = { [weak self] peer in
                    Task { @MainActor in
                        self?.serve(peer, tunnel: tunnel, client: client)
                    }
                }
                listener.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor [weak self] in
                        switch state {
                        case .ready:
                            guard let self, self.generations[tunnel.id] == generation else { return }
                            self.states[tunnel.id] = .running
                        case .failed(let error):
                            guard let self, self.generations[tunnel.id] == generation else { return }
                            self.teardown(tunnel)
                            self.states[tunnel.id] = .failed(error.localizedDescription)
                        default: break
                        }
                    }
                }
                listener.start(queue: .main)
                listeners[tunnel.id] = listener
                clients[tunnel.id] = client
            } catch {
                try? await client.close()
                throw error
            }
        } catch {
            if generations[tunnel.id] == generation {
                states[tunnel.id] = .failed(error.localizedDescription)
            }
        }
    }

    func stop(_ tunnel: Tunnel) {
        generations[tunnel.id, default: 0] += 1
        teardown(tunnel)
        states[tunnel.id] = .stopped
    }

    private func teardown(_ tunnel: Tunnel) {
        listeners[tunnel.id]?.cancel()
        listeners[tunnel.id] = nil
        if let client = clients[tunnel.id] {
            Task { try? await client.close() }
        }
        clients[tunnel.id] = nil
    }

    private func serve(_ connection: NWConnection, tunnel: Tunnel, client: SSHClient) {
        Task {
            do {
                let origin = try SocketAddress(ipAddress: "127.0.0.1", port: tunnel.localPort)
                _ = try await client.createDirectTCPIPChannel(
                    using: .init(targetHost: tunnel.remoteHost, targetPort: tunnel.remotePort, originatorAddress: origin)
                ) { channel in
                    channel.pipeline.addHandler(TunnelBridge(connection: connection))
                }
            } catch {
                connection.cancel()
            }
        }
    }
}

enum TunnelError: LocalizedError {
    case badPort
    var errorDescription: String? { "本地端口无效" }
}

/// Copies bytes between one accepted local connection and one SSH direct-tcpip
/// channel, closing each side when the other ends.
final class TunnelBridge: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    static let queue = DispatchQueue(label: "com.tj.conch.tunnel", qos: .userInitiated)

    private let connection: NWConnection
    private let lock = NSLock()
    private var context: ChannelHandlerContext?
    private var receiving = false

    init(connection: NWConnection) { self.connection = connection }

    private var handlerContext: ChannelHandlerContext? {
        lock.withLock { context }
    }

    func handlerAdded(context: ChannelHandlerContext) {
        lock.withLock { self.context = context }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receiveLoop()
            case .failed, .cancelled:
                self?.handlerContext?.close(promise: nil)
            default:
                break
            }
        }
        connection.start(queue: Self.queue)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        guard let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty else { return }
        connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
            guard let self, error != nil else { return }
            self.handlerContext?.close(promise: nil)
            self.connection.cancel()
        })
    }

    func channelInactive(context: ChannelHandlerContext) {
        lock.withLock { self.context = nil }
        connection.cancel()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private func receiveLoop() {
        guard !receiving else { return }
        receiving = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.receiving = false
            if let data, !data.isEmpty, let context = self.handlerContext {
                var buffer = context.channel.allocator.buffer(capacity: data.count)
                buffer.writeBytes(data)
                context.eventLoop.execute {
                    context.writeAndFlush(NIOAny(buffer), promise: nil)
                }
            }
            if isComplete || error != nil {
                self.handlerContext?.close(promise: nil)
            } else {
                self.receiveLoop()
            }
        }
    }
}
