import SwiftData
import SwiftUI

// MARK: - Sidebar

struct HostSidebar: View {
    let hosts: [Host]
    let workspace: Workspace?
    @Binding var selection: UUID?
    let onConnect: (Host) -> Void
    let onEdit: (Host) -> Void
    let onDelete: (Host) -> Void
    let onOpenAgents: (Host) -> Void
    let onShare: (Host) -> Void
    let onOpenNewTab: (Host) -> Void
    var onOpenLinux: (() -> Void)? = nil
    @State private var showingLinuxDisplay = false
    @State private var pendingDelete: Host?

    var body: some View {
        list
    }

    /// Stands in for the server list while it's empty.
    @ViewBuilder
    private var emptyHint: some View {
        if hosts.isEmpty {
            Section("服务器") {
                Label("还没有服务器，点击 + 添加", systemImage: "server.rack")
                    .foregroundStyle(.secondary)
            }
        }
    }

    #if os(macOS)
    /// Mac: click selects, double-click connects, right-click for more.
    private var list: some View {
        List(selection: $selection) {
            emptyHint
            ForEach(groups, id: \.name) { group in
                Section(group.name) {
                    ForEach(group.hosts) { host in
                        HostRow(host: host, isConnected: workspace?.isConnected(host) ?? false) { onEdit(host) }
                            .tag(host.id)
                    }
                }
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let host = host(for: ids) {
                menuItems(for: host)
            }
        } primaryAction: { ids in
            if let host = host(for: ids) { onConnect(host) }
        }
    }
    #else
    /// iOS: tap connects, swipe to edit or delete, long-press for more.
    private var list: some View {
        List {
            if let onOpenLinux, LinuxVM.isSupported {
                Section("本机") {
                    Button(action: onOpenLinux) {
                        LinuxSidebarRow()
                    }
                    .tint(.primary)
                    .contextMenu {
                        Button(action: onOpenLinux) {
                            Label("打开终端", systemImage: "terminal")
                        }
                        Button { showingLinuxDisplay = true } label: {
                            Label("图形画面", systemImage: "macwindow")
                        }
                        if LinuxVM.shared.isRunning {
                            Button(role: .destructive) { LinuxVM.shared.stop() } label: {
                                Label("停止 Linux", systemImage: "stop.circle")
                            }
                        }
                    }
                }
                .conchCard()
            }
            emptyHint.conchCard()
            ForEach(groups, id: \.name) { group in
                Section(group.name) {
                    ForEach(group.hosts) { host in
                        Button { onConnect(host) } label: {
                            HostRow(host: host, isConnected: workspace?.isConnected(host) ?? false) { onEdit(host) }
                        }
                        .tint(.primary)
                        .contextMenu { menuItems(for: host) }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { pendingDelete = host } label: { Label("删除", systemImage: "trash") }
                            Button { onEdit(host) } label: { Label("编辑", systemImage: "pencil") }
                                .tint(.gray)
                        }
                    }
                }
                .conchCard()
            }
        }
        .conchGroupedBackground()
        .sheet(isPresented: $showingLinuxDisplay) {
            LinuxDisplaySheet()
        }
        .confirmationDialog("删除这台服务器？", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let host = pendingDelete {
                    pendingDelete = nil
                    onDelete(host)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会从本机删除这台服务器及其钥匙串中的密码，无法撤销。")
        }
    }
    #endif

    private func menuItems(for host: Host) -> some View {
        HostMenuItems(host: host, isOpen: isOpen(host),
                      onConnect: { onConnect(host) }, onOpenNewTab: { onOpenNewTab(host) },
                      onOpenAgents: { onOpenAgents(host) }, onEdit: { onEdit(host) },
                      onShare: { onShare(host) }, onDelete: { onDelete(host) })
    }

    private var groups: [(name: String, hosts: [Host])] {
        let grouped = Dictionary(grouping: hosts) { $0.group.trimmingCharacters(in: .whitespaces) }
        return grouped.keys.sorted { lhs, rhs in
            // Ungrouped hosts come first.
            if lhs.isEmpty != rhs.isEmpty { return lhs.isEmpty }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }.map { key in
            (key.isEmpty ? String(localized: "服务器") : key, grouped[key] ?? [])
        }
    }

    private func isOpen(_ host: Host) -> Bool {
        (workspace?.tabs ?? []).contains { $0.panes.contains { $0.target.hostID == host.id } }
    }

    private func host(for ids: Set<UUID>) -> Host? {
        guard ids.count == 1, let id = ids.first else { return nil }
        return hosts.first { $0.id == id }
    }

}

/// A server's menu (right-click / long-press), the same wherever the server is listed.
struct HostMenuItems: View {
    let host: Host
    let isOpen: Bool
    let onConnect: () -> Void
    let onOpenNewTab: () -> Void
    let onOpenAgents: () -> Void
    let onEdit: () -> Void
    let onShare: () -> Void
    let onDelete: () -> Void

    init(host: Host, isOpen: Bool, onConnect: @escaping () -> Void, onOpenNewTab: @escaping () -> Void,
         onOpenAgents: @escaping () -> Void, onEdit: @escaping () -> Void, onShare: @escaping () -> Void,
         onDelete: @escaping () -> Void) {
        self.host = host
        self.isOpen = isOpen
        self.onConnect = onConnect
        self.onOpenNewTab = onOpenNewTab
        self.onOpenAgents = onOpenAgents
        self.onEdit = onEdit
        self.onShare = onShare
        self.onDelete = onDelete
    }

    init(host: Host, isOpen: Bool, actions: ServerActions, onEdit: @escaping () -> Void,
         onShare: @escaping () -> Void, onDelete: @escaping () -> Void) {
        self.init(host: host, isOpen: isOpen,
                  onConnect: { actions.connect(host) }, onOpenNewTab: { actions.openNewTab(host) },
                  onOpenAgents: { actions.openAgents(host) }, onEdit: onEdit, onShare: onShare, onDelete: onDelete)
    }

    var body: some View {
        Button(action: onConnect) {
            Label(isOpen ? "前往标签页" : "连接", systemImage: isOpen ? "arrow.right.square" : "play.fill")
        }
        if isOpen {
            Button(action: onOpenNewTab) { Label("在新标签页中打开", systemImage: "plus.square.on.square") }
        }
        if host.connectionProtocol.usesSSH {
            Button(action: onOpenAgents) {
                Label("在这台电脑上用 Claude Code / Codex…", systemImage: "chevron.left.forwardslash.chevron.right")
            }
            Button {
                MonitorPresenter.shared.request = MonitorRequest(target: ConnectionTarget(host: host))
            } label: {
                Label("服务器状态", systemImage: "gauge.with.dots.needle.33percent")
            }
        }
        Button(action: onEdit) { Label("编辑…", systemImage: "pencil") }
        Button { copy(host.subtitle) } label: { Label("拷贝地址", systemImage: "doc.on.doc") }
        Button(action: onShare) { Label("发送到其他设备…", systemImage: "laptopcomputer.and.iphone") }
        Divider()
        Button(role: .destructive, action: onDelete) { Label("删除", systemImage: "trash") }
    }

    private func copy(_ string: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #else
        UIPasteboard.general.string = string
        #endif
    }
}

struct HostRow: View {
    let host: Host
    let isConnected: Bool
    /// iOS: a trailing ⓘ that edits (Mac shows it on hover instead).
    var showsInfo = true
    let onEdit: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            HostIcon(host: host, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(host.displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if host.connectionProtocol != .ssh {
                        ConchTag(text: host.connectionProtocol.label.uppercased())
                    }
                }
                Text(host.subtitle)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            #if os(iOS)
            if isConnected { connectedDot }
            if showsInfo {
                Button(action: onEdit) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 19))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("编辑 \(host.displayName)")
            }
            #else
            if hovering {
                Button(action: onEdit) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("编辑服务器")
                .accessibilityLabel("编辑 \(host.displayName)")
            } else if isConnected {
                connectedDot
            }
            #endif
        }
        .padding(.vertical, 3)
        .onHover { hovering = $0 }
    }

    private var connectedDot: some View {
        Circle()
            .fill(.green)
            .frame(width: 7, height: 7)
            .shadow(color: .green.opacity(0.6), radius: 3)
            .accessibilityLabel("已连接")
    }
}

private struct LinuxSidebarRow: View {
    @State private var vm = LinuxVM.shared

    var body: some View {
        HStack(spacing: 10) {
            HostIcon(tint: .teal, size: 28, symbol: HostIcon.terminal)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text("Linux")
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    ConchTag(text: String(localized: "本机"))
                }
                Text(subtitle)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if vm.isRunning {
                Circle()
                    .fill(.green)
                    .frame(width: 7, height: 7)
                    .shadow(color: .green.opacity(0.6), radius: 3)
                    .accessibilityLabel("运行中")
            }
        }
        .padding(.vertical, 3)
    }

    private var subtitle: String {
        switch vm.phase {
        case .running: "Debian 13 · \(vm.vCPUCount)C \(vm.memoryMB)M"
        case .booting: String(localized: "正在启动…")
        case .installing: String(localized: "正在准备镜像…")
        default: "Debian 13 · arm64"
        }
    }
}

/// A server's tile: its color as a soft wash with the glyph in the color itself,
/// rather than a saturated app-icon square.
struct HostIcon: View {
    let tint: Color
    var size: CGFloat = 28
    var symbol = HostIcon.terminal
    @Environment(\.colorScheme) private var colorScheme

    static let terminal = "apple.terminal.fill"
    static let screen = "rectangle.on.rectangle"

    init(tint: Color, size: CGFloat = 28, symbol: String = HostIcon.terminal) {
        self.tint = tint
        self.size = size
        self.symbol = symbol
    }

    init(host: Host, size: CGFloat = 28) {
        self.init(tint: host.tint.color, size: size, symbol: host.connectionProtocol == .vnc ? Self.screen : Self.terminal)
    }

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(tint.opacity(colorScheme == .dark ? 0.26 : 0.17))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.48, weight: .medium))
                    .foregroundStyle(tint)
            }
    }
}

