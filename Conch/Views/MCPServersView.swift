import SwiftUI

/// Row in AI settings that opens the MCP server list.
struct MCPServersEntry: View {
    @State private var showing = false

    var body: some View {
        let count = MCPHub.shared.servers.count
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("MCP 服务器")
                Spacer()
                Button(count == 0 ? String(localized: "添加") : String(localized: "管理（\(count)）")) { showing = true }
                    .buttonStyle(.borderless)
            }
            Text("接入你自己的 MCP 服务（比如项目档案库），助手就能直接调用它的工具。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .sheet(isPresented: $showing) { MCPServersView() }
    }
}

struct MCPServersView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var editing: MCPServer?

    var body: some View {
        let hub = MCPHub.shared
        NavigationStack {
            List {
                Section {
                    ForEach(hub.servers) { server in
                        Button { editing = server } label: { row(server, hub: hub) }
                            .buttonStyle(.plain)
                    }
                    .onDelete { offsets in
                        for server in offsets.map({ hub.servers[$0] }) { hub.delete(server) }
                    }
                    if hub.servers.isEmpty {
                        Text("还没有服务器。点右上角 ＋ 添加。")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("支持 Streamable HTTP 方式的 MCP 服务器。Tailscale 内网地址会自动经内置 Tailscale 访问。服务器自带的使用说明会一并交给助手。")
                }
            }
            .navigationTitle("MCP 服务器")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { editing = MCPServer(name: "", url: "") } label: { Image(systemName: "plus") }
                }
            }
            .sheet(item: $editing) { MCPServerEditor(server: $0) }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 380)
        #endif
    }

    private func row(_ server: MCPServer, hub: MCPHub) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "puzzlepiece.extension")
                .foregroundStyle(server.enabled ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name).font(.body.weight(.medium))
                Text(server.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if hub.refreshing.contains(server.id) {
                ProgressView().controlSize(.small)
            } else if !server.enabled {
                Text("已停用").font(.caption).foregroundStyle(.secondary)
            } else if let error = hub.status[server.id]?.error {
                Text(error).font(.caption).foregroundStyle(.red).lineLimit(1)
            } else {
                let count = hub.tools.filter { $0.server == server.id }.count
                Text("\(count) 个工具").font(.caption).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

struct MCPServerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var server: MCPServer
    @State private var token = ""
    @State private var hasToken = false
    @State private var result: String?
    @State private var testing = false

    init(server: MCPServer) {
        _server = State(initialValue: server)
    }

    private var isNew: Bool { !MCPHub.shared.servers.contains { $0.id == server.id } }
    private var canSave: Bool {
        !server.name.trimmingCharacters(in: .whitespaces).isEmpty && !server.url.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        let tools = MCPHub.shared.tools.filter { $0.server == server.id }
        NavigationStack {
            Form {
                Section {
                    TextField("名称（如 档案库）", text: $server.name)
                    TextField("地址，如 http://100.x.x.x:8710/mcp", text: $server.url)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    SecureField(hasToken ? String(localized: "Token 已保存（留空则不修改）") : String(localized: "Token（可选，作为 Bearer 发送）"), text: $token)
                }
                Section {
                    Toggle("启用", isOn: $server.enabled)
                    Picker("调用前确认", selection: $server.confirm) {
                        ForEach(MCPConfirm.allCases) { Text($0.label).tag($0) }
                    }
                } footer: {
                    Text("“仅删除类”：工具声明会破坏数据、或名字含 delete / remove / clear 等时，先问你再执行。")
                }
                Section {
                    Button {
                        Task { await saveAndConnect() }
                    } label: {
                        HStack {
                            Text("保存并连接")
                            Spacer()
                            if testing { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(testing || !canSave)
                    if let result {
                        Text(result).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !tools.isEmpty {
                    Section("工具（\(tools.count)）") {
                        ForEach(tools, id: \.exposed) { tool in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tool.name).font(.callout.monospaced())
                                Text(tool.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                }
                if !isNew {
                    Section {
                        Button("删除这个服务器", role: .destructive) {
                            MCPHub.shared.delete(server)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(isNew ? String(localized: "添加 MCP 服务器") : server.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        MCPHub.shared.save(server, token: token.isEmpty ? nil : token)
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
            .onAppear { hasToken = server.token != nil }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }

    private func saveAndConnect() async {
        server.name = server.name.trimmingCharacters(in: .whitespaces)
        server.url = server.url.trimmingCharacters(in: .whitespaces)
        MCPHub.shared.save(server, token: token.isEmpty ? nil : token)
        token = ""
        hasToken = server.token != nil
        testing = true
        let status = await MCPHub.shared.refresh(server)
        testing = false
        if let error = status.error {
            result = "❌ \(error)"
        } else {
            result = String(localized: "✅ 已连接，\(status.tools) 个工具")
        }
    }
}
