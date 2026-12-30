import SwiftUI

struct TunnelRequest: Identifiable {
    let id = UUID()
    let target: ConnectionTarget
}

/// Local port forwarding: `127.0.0.1:<local>` on this device → `<remoteHost>:<remotePort>`
/// as seen from the server, carried over the same SSH path as the terminal.
struct TunnelSheet: View {
    let target: ConnectionTarget
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var localPort = ""
    @State private var remoteHost = "127.0.0.1"
    @State private var remotePort = ""
    @State private var errorMessage: String?

    private var manager: TunnelManager { .shared }
    private var tunnels: [TunnelManager.Tunnel] { manager.tunnels(for: target.hostID) }

    private var parsed: (local: Int, remote: Int)? {
        guard let local = Int(localPort), let remote = Int(remotePort),
              (1...65535).contains(local), (1...65535).contains(remote) else { return nil }
        return (local, remote)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("转发") {
                    if tunnels.isEmpty {
                        Text("还没有转发。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(tunnels) { tunnel in
                        row(tunnel)
                    }
                }
                Section {
                    HStack(spacing: 4) {
                        Text("127.0.0.1:").monospaced()
                        TextField("8080", text: $localPort)
                            .keyboardType(.numberPad)
                            .monospaced()
                        Text("→").foregroundStyle(.secondary)
                        TextField("127.0.0.1", text: $remoteHost)
                            .monospaced()
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        Text(":").foregroundStyle(.secondary)
                        TextField("3000", text: $remotePort)
                            .keyboardType(.numberPad)
                            .monospaced()
                    }
                    Button("添加并启动") { add() }
                        .disabled(parsed == nil)
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("添加")
                } footer: {
                    Text("在 Conch 的浏览器里打开 http://127.0.0.1:本地端口，访问服务器上的服务。转发只在 Conch 运行时有效。")
                }
            }
            .navigationTitle("端口转发")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onChange(of: localPort) { errorMessage = nil }
        }
    }

    private func row(_ tunnel: TunnelManager.Tunnel) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("127.0.0.1:\(tunnel.localPort) → \(tunnel.remoteHost):\(tunnel.remotePort)")
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(stateText(tunnel))
                    .font(.caption)
                    .foregroundStyle(stateColor(tunnel))
            }
            Spacer(minLength: 0)
            switch manager.states[tunnel.id] ?? .stopped {
            case .running:
                Button("停止") { manager.stop(tunnel) }
                    .buttonStyle(.bordered)
            case .starting:
                ProgressView().controlSize(.small)
            default:
                Button("启动") {
                    Task { await manager.start(tunnel, target: target) }
                }
                .buttonStyle(.bordered)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard let url = URL(string: "http://127.0.0.1:\(tunnel.localPort)/") else { return }
            openURL(url)
        }
        .swipeActions {
            Button("删除", role: .destructive) { manager.remove(tunnel) }
        }
    }

    private func stateText(_ tunnel: TunnelManager.Tunnel) -> String {
        switch manager.states[tunnel.id] ?? .stopped {
        case .stopped: "已停止"
        case .starting: "正在连接…"
        case .running: "转发中"
        case .failed(let message): message
        }
    }

    private func stateColor(_ tunnel: TunnelManager.Tunnel) -> Color {
        switch manager.states[tunnel.id] ?? .stopped {
        case .running: .green
        case .starting: .orange
        case .failed: .red
        case .stopped: .secondary
        }
    }

    private func add() {
        guard let parsed else { return }
        guard !tunnels.contains(where: { $0.localPort == parsed.local }) else {
            errorMessage = "本地端口 \(parsed.local) 已有转发，请换一个端口或先删除原有转发。"
            return
        }
        errorMessage = nil
        let host = remoteHost.trimmingCharacters(in: .whitespaces)
        let tunnel = TunnelManager.Tunnel(
            hostID: target.hostID,
            localPort: parsed.local,
            remoteHost: host.isEmpty ? "127.0.0.1" : host,
            remotePort: parsed.remote
        )
        manager.add(tunnel)
        localPort = ""
        remotePort = ""
        Task { await manager.start(tunnel, target: target) }
    }
}
