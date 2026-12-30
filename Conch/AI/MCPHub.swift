import Foundation
import Network

/// A remote MCP server (streamable HTTP) whose tools the assistant can use.
/// The token lives in the keychain under `tokenAccount`.
struct MCPServer: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var url: String
    var enabled = true
    var confirm: MCPConfirm = .destructive

    var tokenAccount: String { "mcp-token-\(id.uuidString)" }
    var token: String? { Keychain.data(for: tokenAccount).map { String(decoding: $0, as: UTF8.self) } }
}

/// When to ask the user before calling one of a server's tools.
enum MCPConfirm: String, Codable, CaseIterable, Identifiable, Sendable {
    case never, destructive, always
    var id: String { rawValue }
    var label: String {
        switch self {
        case .never: String(localized: "从不")
        case .destructive: String(localized: "仅删除类")
        case .always: String(localized: "每次")
        }
    }
}

/// One tool a server offers, cached so the assistant has it before the first refresh.
struct MCPTool: Codable, Sendable {
    let server: UUID
    /// Name on the server.
    let name: String
    /// Name the model sees: `<server>__<tool>`, unique across servers.
    let exposed: String
    let description: String
    let schema: JSONValue
    let destructive: Bool
}

struct MCPStatus: Sendable {
    var tools: Int
    var error: String?
    var checkedAt = Date()
}

/// Connects to the user's MCP servers and offers their tools to the assistant.
@Observable
@MainActor
final class MCPHub {
    static let shared = MCPHub()

    private static let serversKey = "mcp-servers"
    private static let toolsKey = "mcp-tools-cache"
    private static let instructionsKey = "mcp-instructions"
    private static let protocolVersion = "2025-06-18"

    private(set) var servers: [MCPServer]
    private(set) var tools: [MCPTool]
    /// What each server asks the model to follow (from `initialize`).
    private(set) var instructions: [String: String]
    private(set) var status: [UUID: MCPStatus] = [:]
    private(set) var refreshing: Set<UUID> = []

    @ObservationIgnored private var sessions: [UUID: (id: String?, version: String)] = [:]
    @ObservationIgnored private var refreshedThisLaunch = false
    @ObservationIgnored private var nextRequestID = 1

    private init() {
        let defaults = UserDefaults.standard
        let decoder = JSONDecoder()
        servers = defaults.data(forKey: Self.serversKey).flatMap { try? decoder.decode([MCPServer].self, from: $0) } ?? []
        tools = defaults.data(forKey: Self.toolsKey).flatMap { try? decoder.decode([MCPTool].self, from: $0) } ?? []
        instructions = defaults.dictionary(forKey: Self.instructionsKey) as? [String: String] ?? [:]
    }

    // MARK: What the assistant sees

    private var enabledIDs: Set<UUID> { Set(servers.filter(\.enabled).map(\.id)) }

    var specs: [ToolSpec] {
        let enabled = enabledIDs
        return tools.filter { enabled.contains($0.server) }.map { tool in
            let server = servers.first { $0.id == tool.server }?.name ?? ""
            return ToolSpec(name: tool.exposed, description: "[MCP · \(server)] \(tool.description)", schema: tool.schema)
        }
    }

    func owns(_ name: String) -> Bool { tool(named: name) != nil }

    func activityLabel(for call: ToolCall) -> String? {
        switch call.name {
        case "add_mcp_server": return String(localized: "接入 MCP 服务器 \(call.input["name"]?.string ?? "")")
        case "list_mcp_servers": return String(localized: "查看 MCP 服务器")
        case "remove_mcp_server": return String(localized: "删除 MCP 服务器 \(call.input["name"]?.string ?? "")")
        default: break
        }
        guard let tool = tool(named: call.name), let server = servers.first(where: { $0.id == tool.server }) else { return nil }
        return "\(server.name)：\(tool.name)"
    }

    /// The servers' own instructions, appended to the system prompt.
    var promptSection: String {
        let parts = servers.filter(\.enabled).compactMap { server -> String? in
            guard let text = instructions[server.id.uuidString]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  tools.contains(where: { $0.server == server.id }) else { return nil }
            return "## MCP 服务器「\(server.name)」（工具名以 \(Self.slug(server.name))__ 开头）的使用说明\n\(text)"
        }
        return parts.isEmpty ? "" : "\n\n" + parts.joined(separator: "\n\n")
    }

    private func tool(named exposed: String) -> MCPTool? {
        let enabled = enabledIDs
        return tools.first { $0.exposed == exposed && enabled.contains($0.server) }
    }

    // MARK: Tools for managing servers (the assistant can connect one itself)

    static let managementNames: Set<String> = ["add_mcp_server", "list_mcp_servers", "remove_mcp_server"]

    static let managementSpecs: [ToolSpec] = [
        ToolSpec(name: "add_mcp_server", description: "接入一个 MCP 服务器（Streamable HTTP），同名的会更新地址和 Token。接上后它的工具马上可以调用。用户给出地址（和 Token）时才用；执行前会请用户确认。不要把 Token 复述给用户。", schema: [
            "type": "object",
            "properties": [
                "name": ["type": "string", "description": "显示名，如「档案库」"],
                "url": ["type": "string", "description": "完整地址，如 http://100.64.0.10:8710/mcp"],
                "token": ["type": "string", "description": "Bearer Token；没有就不传，更新时不传则保留原来的"],
                "confirm": ["type": "string", "enum": ["never", "destructive", "always"], "description": "调用它的工具前何时问用户，默认 destructive（只问删除类）"],
            ],
            "required": ["name", "url"],
        ]),
        ToolSpec(name: "list_mcp_servers", description: "列出已接入的 MCP 服务器：地址、是否启用、连接状态和工具数。", schema: [
            "type": "object", "properties": [:],
        ]),
        ToolSpec(name: "remove_mcp_server", description: "删除一个已接入的 MCP 服务器（连同保存的 Token）。执行前会请用户确认。", schema: [
            "type": "object", "properties": ["name": ["type": "string", "description": "服务器名称"]], "required": ["name"],
        ]),
    ]

    func executeManagement(_ name: String, _ input: JSONValue, confirm: (ConfirmationRequest) async -> Bool) async throws -> String {
        switch name {
        case "add_mcp_server": return try await addServer(input, confirm: confirm)
        case "list_mcp_servers": return listServers()
        case "remove_mcp_server": return try await removeServer(input, confirm: confirm)
        default: throw AgentToolbox.ToolError("没有这个工具：\(name)")
        }
    }

    private func findServer(named name: String) -> MCPServer? {
        servers.first { $0.name.compare(name, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }
    }

    private func addServer(_ input: JSONValue, confirm: (ConfirmationRequest) async -> Bool) async throws -> String {
        let name = input["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let url = input["url"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { throw AgentToolbox.ToolError("缺少 name") }
        guard let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""), parsed.host() != nil else {
            throw AgentToolbox.ToolError("地址要是完整的 http(s) 网址：\(url)")
        }
        let token = input["token"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = findServer(named: name)
        var server = existing ?? MCPServer(name: name, url: url)
        server.url = url
        server.enabled = true
        if let raw = input["confirm"]?.string, let mode = MCPConfirm(rawValue: raw) { server.confirm = mode }
        let detail = url + (token?.isEmpty == false ? "\n" + String(localized: "带 Token（存进钥匙串）") : "")
        let approved = await confirm(ConfirmationRequest(
            title: existing == nil ? String(localized: "接入 MCP 服务器「\(name)」？") : String(localized: "更新 MCP 服务器「\(name)」？"),
            detail: detail, isDestructive: false))
        guard approved else { throw AgentToolbox.ToolError("用户没有同意") }
        if let failure = save(server, token: token?.isEmpty == false ? token : nil) {
            throw AgentToolbox.ToolError("保存 Token 失败：\(failure.localizedDescription)")
        }
        let status = await refresh(server)
        if let error = status.error {
            return "已保存「\(name)」，但连接失败：\(error)。请用户检查地址、Token 和网络（Tailscale）后再试。"
        }
        let names = tools.filter { $0.server == server.id }.map(\.exposed).joined(separator: "、")
        return "已接入「\(name)」，\(status.tools) 个工具，现在就能调用：\(names)"
    }

    private func listServers() -> String {
        guard !servers.isEmpty else { return "还没有接入任何 MCP 服务器。" }
        return servers.map { server in
            let count = tools.filter { $0.server == server.id }.count
            let state = !server.enabled ? "已停用" : (status[server.id]?.error.map { "连接失败：\($0)" } ?? (status[server.id] == nil ? "本次启动还没连过" : "已连接"))
            return "「\(server.name)」 \(server.url) · \(state) · \(count) 个工具 · 调用前确认：\(server.confirm.rawValue)" + (server.token == nil ? "" : " · 有 Token")
        }.joined(separator: "\n")
    }

    private func removeServer(_ input: JSONValue, confirm: (ConfirmationRequest) async -> Bool) async throws -> String {
        let name = input["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let server = findServer(named: name) else {
            throw AgentToolbox.ToolError("没有叫「\(name)」的 MCP 服务器。已有：\(servers.map(\.name).joined(separator: "、"))")
        }
        let approved = await confirm(ConfirmationRequest(title: String(localized: "删除 MCP 服务器「\(server.name)」？"),
                                                         detail: server.url, isDestructive: true))
        guard approved else { throw AgentToolbox.ToolError("用户没有同意") }
        delete(server)
        return "已删除「\(server.name)」"
    }

    // MARK: Settings

    /// Saves the server and its token. Returns the keychain error without persisting
    /// any server changes if writing the token fails.
    @discardableResult
    func save(_ server: MCPServer, token: String?) -> Error? {
        if let token {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                Keychain.delete(server.tokenAccount)
            } else {
                do {
                    try Keychain.set(trimmed, for: server.tokenAccount)
                } catch {
                    return error
                }
            }
        }
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            if servers[index].url != server.url { sessions[server.id] = nil }
            servers[index] = server
        } else {
            servers.append(server)
        }
        sessions[server.id] = nil
        persist()
        return nil
    }

    func delete(_ server: MCPServer) {
        servers.removeAll { $0.id == server.id }
        tools.removeAll { $0.server == server.id }
        instructions[server.id.uuidString] = nil
        status[server.id] = nil
        sessions[server.id] = nil
        Keychain.delete(server.tokenAccount)
        persist()
    }

    private func persist() {
        let defaults = UserDefaults.standard
        let encoder = JSONEncoder()
        defaults.set(try? encoder.encode(servers), forKey: Self.serversKey)
        defaults.set(try? encoder.encode(tools), forKey: Self.toolsKey)
        defaults.set(instructions, forKey: Self.instructionsKey)
    }

    // MARK: Refresh

    /// First message after launch: reconnect and pick up tool changes (cached tools stay usable if it fails).
    func refreshIfNeeded() async {
        guard !refreshedThisLaunch, !servers.filter(\.enabled).isEmpty else { return }
        refreshedThisLaunch = true
        await withTaskGroup(of: Void.self) { group in
            for server in servers where server.enabled {
                group.addTask { _ = await self.refresh(server, timeout: 8) }
            }
        }
    }

    /// Connects and lists the tools; returns the outcome (also kept in `status`).
    @discardableResult
    func refresh(_ server: MCPServer, timeout: TimeInterval = 15) async -> MCPStatus {
        refreshing.insert(server.id)
        defer { refreshing.remove(server.id) }
        let result: MCPStatus
        do {
            sessions[server.id] = nil
            let listed = try await withSession(server, timeout: timeout) { try await self.listTools(server, timeout: timeout) }
            var taken = Set(tools.filter { $0.server != server.id }.map(\.exposed))
            let prefix = Self.slug(server.name)
            let mine = listed.compactMap { item -> MCPTool? in
                guard let name = item["name"]?.string else { return nil }
                var exposed = String("\(prefix)__\(Self.slug(name))".prefix(64))
                var n = 2
                while taken.contains(exposed) { exposed = String("\(prefix)__\(Self.slug(name))".prefix(60)) + "_\(n)"; n += 1 }
                taken.insert(exposed)
                let annotations = item["annotations"]
                let destructive = annotations?["destructiveHint"]?.bool == true
                    || name.range(of: #"(^|_)(delete|remove|drop|destroy|purge|clear|wipe)"#, options: [.regularExpression, .caseInsensitive]) != nil
                return MCPTool(server: server.id, name: name, exposed: exposed,
                               description: item["description"]?.string ?? annotations?["title"]?.string ?? name,
                               schema: item["inputSchema"] ?? ["type": "object", "properties": [:]], destructive: destructive)
            }
            tools.removeAll { $0.server == server.id }
            tools.append(contentsOf: mine)
            persist()
            result = MCPStatus(tools: mine.count)
        } catch {
            result = MCPStatus(tools: tools.filter { $0.server == server.id }.count, error: error.localizedDescription)
        }
        status[server.id] = result
        return result
    }

    private func listTools(_ server: MCPServer, timeout: TimeInterval) async throws -> [JSONValue] {
        var all: [JSONValue] = []
        var cursor: String?
        repeat {
            var params: [String: JSONValue] = [:]
            if let cursor { params["cursor"] = .string(cursor) }
            let reply = try await request(server, method: "tools/list", params: .object(params), timeout: timeout)
            all += reply["tools"]?.array ?? []
            cursor = reply["nextCursor"]?.string
        } while cursor != nil && all.count < 500
        return all
    }

    // MARK: Calling a tool

    func call(_ call: ToolCall, confirm: (ConfirmationRequest) async -> Bool) async throws -> String {
        guard let tool = tool(named: call.name), let server = servers.first(where: { $0.id == tool.server }) else {
            throw AgentToolbox.ToolError("没有这个 MCP 工具：\(call.name)")
        }
        let ask = server.confirm == .always || (server.confirm == .destructive && tool.destructive)
        if ask {
            let approved = await confirm(ConfirmationRequest(
                title: String(localized: "让 \(server.name) 执行 \(tool.name)？"),
                detail: call.input.jsonString.clipped(to: 600),
                isDestructive: tool.destructive))
            guard approved else { throw AgentToolbox.ToolError("用户拒绝了这次调用") }
        }
        let arguments: JSONValue
        if case .object = call.input { arguments = call.input } else { arguments = .object([:]) }
        let reply = try await withSession(server, timeout: 120) {
            try await self.request(server, method: "tools/call",
                                   params: ["name": .string(tool.name), "arguments": arguments],
                                   timeout: 120)
        }
        var parts: [String] = []
        for item in reply["content"]?.array ?? [] {
            let type = item["type"]?.string ?? ""
            switch type {
            case "text": parts.append(item["text"]?.string ?? "")
            case "resource": parts.append(item["resource"]?["text"]?.string ?? item["resource"]?["uri"]?.string ?? "")
            case "resource_link": parts.append("\(item["name"]?.string ?? "") \(item["uri"]?.string ?? "")")
            case "": break
            default: parts.append("[\(type)]")
            }
        }
        if parts.allSatisfy(\.isEmpty), let structured = reply["structuredContent"] { parts = [structured.jsonString] }
        let text = parts.joined(separator: "\n").clipped(to: 60_000)
        if reply["isError"]?.bool == true { throw AgentToolbox.ToolError(text.isEmpty ? "工具报错" : text) }
        return text.isEmpty ? String(localized: "（工具没有返回内容）") : text
    }

    // MARK: Transport (streamable HTTP)

    private struct SessionExpired: Error {}

    struct MCPError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Runs `operation` in an initialized session, re-initializing once if the server dropped it.
    private func withSession<T>(_ server: MCPServer, timeout: TimeInterval, _ operation: () async throws -> T) async throws -> T {
        if sessions[server.id] == nil { try await initialize(server, timeout: timeout) }
        do {
            return try await operation()
        } catch is SessionExpired {
            sessions[server.id] = nil
            try await initialize(server, timeout: timeout)
            return try await operation()
        }
    }

    private func initialize(_ server: MCPServer, timeout: TimeInterval) async throws {
        sessions[server.id] = (nil, Self.protocolVersion)
        do {
            let reply = try await request(server, method: "initialize", params: [
                "protocolVersion": .string(Self.protocolVersion),
                "capabilities": [:],
                "clientInfo": ["name": "Conch", "version": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")],
            ], timeout: timeout)
            let version = reply["protocolVersion"]?.string ?? Self.protocolVersion
            sessions[server.id] = (sessions[server.id]?.id, version)
            instructions[server.id.uuidString] = reply["instructions"]?.string
            _ = try? await send(server, ["jsonrpc": "2.0", "method": "notifications/initialized"], expectReply: false, timeout: timeout)
        } catch {
            sessions[server.id] = nil
            throw error
        }
    }

    /// A JSON-RPC request; returns `result`.
    private func request(_ server: MCPServer, method: String, params: JSONValue, timeout: TimeInterval) async throws -> JSONValue {
        let id = nextRequestID
        nextRequestID += 1
        let body: JSONValue = ["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params]
        guard let reply = try await send(server, body, expectReply: true, timeout: timeout) else {
            throw MCPError(String(localized: "服务器没有回复"))
        }
        if let error = reply["error"] {
            throw MCPError(error["message"]?.string ?? error.jsonString)
        }
        return reply["result"] ?? [:]
    }

    private func send(_ server: MCPServer, _ body: JSONValue, expectReply: Bool, timeout: TimeInterval) async throws -> JSONValue? {
        guard let url = URL(string: server.url.trimmingCharacters(in: .whitespacesAndNewlines)), let host = url.host(), !host.isEmpty else {
            throw MCPError(String(localized: "地址无效：\(server.url)"))
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token = server.token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let session = sessions[server.id] {
            if let id = session.id { request.setValue(id, forHTTPHeaderField: "Mcp-Session-Id") }
            request.setValue(session.version, forHTTPHeaderField: "MCP-Protocol-Version")
        }
        request.httpBody = body.encoded()

        let (data, response) = try await session(for: host).data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if let id = http.value(forHTTPHeaderField: "Mcp-Session-Id"), sessions[server.id] != nil {
            sessions[server.id]?.id = id
        }
        switch http.statusCode {
        case 200..<300: break
        case 404 where sessions[server.id]?.id != nil: throw SessionExpired()
        case 401, 403: throw MCPError(String(localized: "鉴权失败（\(http.statusCode)），请检查 token"))
        default:
            let text = String(decoding: data.prefix(300), as: UTF8.self)
            throw MCPError("HTTP \(http.statusCode) \(text)")
        }
        guard expectReply, !data.isEmpty else { return nil }
        let raw = String(decoding: data, as: UTF8.self)
        let wanted = body["id"]
        if (http.value(forHTTPHeaderField: "Content-Type") ?? "").contains("text/event-stream") {
            // Events are separated by blank lines; an event's data may span several `data:` lines.
            for event in raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n") {
                let payload = event.split(separator: "\n")
                    .filter { $0.hasPrefix("data:") }
                    .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }
                    .joined(separator: "\n")
                if let json = JSONValue.parse(payload), json["id"] == wanted { return json }
            }
            throw MCPError(String(localized: "服务器回复里没有这次请求的结果"))
        }
        guard let json = JSONValue.parse(raw) else { throw URLError(.cannotParseResponse) }
        return json
    }

    /// Tailnet hosts go through the built-in Tailscale node's SOCKS5 proxy when it's running,
    /// so the archive is reachable without the system VPN.
    private func session(for host: String) async throws -> URLSession {
        guard Tailscale.shared.routes(host) else { return .shared }
        let proxy = try await Tailscale.shared.socksProxy()
        guard let port = NWEndpoint.Port(rawValue: proxy.port) else { return .shared }
        var configuration = ProxyConfiguration(socksv5Proxy: .hostPort(host: NWEndpoint.Host(proxy.host), port: port))
        configuration.applyCredential(username: "tsnet", password: proxy.credential)
        let settings = URLSessionConfiguration.ephemeral
        settings.proxyConfigurations = [configuration]
        return URLSession(configuration: settings)
    }

    // MARK: Helpers

    /// Lowercase letters, digits, `_` and `-` only (what every model API accepts in a tool name).
    static func slug(_ text: String) -> String {
        let mapped = text.lowercased().map { ch -> Character in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") ? ch : "_"
        }
        let trimmed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return trimmed.isEmpty ? "mcp" : String(trimmed.prefix(24))
    }
}
