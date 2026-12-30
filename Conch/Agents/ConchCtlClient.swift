import Foundation
import Observation

// MARK: - 跨端编排 / 讨论室 / 同步数据模型（与桌面端 conch-rune ctl 100% 协议一致）

struct RemoteWorkerInfo: Codable, Identifiable, Hashable, Sendable {
    let convID: String
    let title: String
    let role: String
    let hostID: String
    let hostName: String
    let agent: String
    let cwd: String
    let status: String
    let active: Bool
    let waiting: Bool
    let worktreeBranch: String
    let runDir: String?
    let sessionID: String?
    let verifyOK: Bool?
    let latest: String

    var id: String { convID }

    enum CodingKeys: String, CodingKey {
        case convID = "conv_id"
        case title, role, agent, cwd, status, active, waiting, latest
        case hostID = "host_id"
        case hostName = "host_name"
        case worktreeBranch = "worktree_branch"
        case runDir = "run_dir"
        case sessionID = "session_id"
        case verifyOK = "verify_ok"
    }
}

struct RemoteOrchestration: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let createdAt: UInt64
    let commanderConvID: String
    let commanderHost: String
    let commanderHostName: String
    let commanderAgent: String
    let commanderCwd: String
    let commanderStatus: String
    let commanderActive: Bool
    let commanderWaiting: Bool
    let commanderRunDir: String?
    let commanderSessionID: String?
    let commanderLatest: String
    let workers: [RemoteWorkerInfo]

    enum CodingKeys: String, CodingKey {
        case id, title, workers
        case createdAt = "created_at"
        case commanderConvID = "commander_conv_id"
        case commanderHost = "commander_host"
        case commanderHostName = "commander_host_name"
        case commanderAgent = "commander_agent"
        case commanderCwd = "commander_cwd"
        case commanderStatus = "commander_status"
        case commanderActive = "commander_active"
        case commanderWaiting = "commander_waiting"
        case commanderRunDir = "commander_run_dir"
        case commanderSessionID = "commander_session_id"
        case commanderLatest = "commander_latest"
    }
}

struct RemoteRoomParticipant: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let alias: String
    let agent: String
    let hostName: String
    let status: String

    enum CodingKeys: String, CodingKey {
        case id, alias, agent, status
        case hostName = "host_name"
    }
}

struct RemoteRoom: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let topic: String
    let cwd: String
    let status: String
    let active: Bool
    let mode: String
    let readOnly: Bool
    let turnsUsed: Int
    let maxTurns: Int
    let msgCount: Int
    let hasSummary: Bool
    let endReason: String
    let createdAt: UInt64
    let participants: [RemoteRoomParticipant]

    enum CodingKeys: String, CodingKey {
        case id, topic, cwd, status, active, mode, participants
        case readOnly = "read_only"
        case turnsUsed = "turns_used"
        case maxTurns = "max_turns"
        case msgCount = "msg_count"
        case hasSummary = "has_summary"
        case endReason = "end_reason"
        case createdAt = "created_at"
    }
}

struct RemoteRoomMessage: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let speakerName: String
    let speakerAgent: String?
    let hostName: String
    let isUser: Bool
    let isSummary: Bool
    let isSystem: Bool
    let text: String
    let ts: UInt64
    let streaming: Bool

    enum CodingKeys: String, CodingKey {
        case id, text, ts, streaming
        case speakerName = "speaker_name"
        case speakerAgent = "speaker_agent"
        case hostName = "host_name"
        case isUser = "is_user"
        case isSummary = "is_summary"
        case isSystem = "is_system"
    }
}

struct RemoteProposedAction: Codable, Hashable, Sendable {
    let text: String
    let checked: Bool
}

struct RemoteRoomDetail: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let topic: String
    let cwd: String
    let status: String
    let active: Bool
    let paused: Bool
    let mode: String
    let readOnly: Bool
    let turnsUsed: Int
    let maxTurns: Int
    let endReason: String
    let summary: String
    let participants: [RemoteRoomParticipant]
    let messages: [RemoteRoomMessage]
    let proposedActions: [RemoteProposedAction]

    enum CodingKeys: String, CodingKey {
        case id, topic, cwd, status, active, paused, mode, summary, participants, messages
        case readOnly = "read_only"
        case turnsUsed = "turns_used"
        case maxTurns = "max_turns"
        case endReason = "end_reason"
        case proposedActions = "proposed_actions"
    }
}

struct RemotePresetMember: Codable, Hashable, Sendable {
    let agent: String
    let alias: String
    let hostID: String

    enum CodingKeys: String, CodingKey {
        case agent, alias
        case hostID = "host_id"
    }
}

struct RemoteTeamPreset: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let mode: String
    let readOnly: Bool
    let maxTurns: Int
    let members: [RemotePresetMember]

    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name, mode, members
        case readOnly = "read_only"
        case maxTurns = "max_turns"
    }
}

struct RemoteLedgerEntry: Codable, Hashable, Sendable {
    let version: UInt64
    let ts: UInt64
    let source: String
    let summary: String
}

struct RemoteCtlHost: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let online: Bool
    let agents: [String]
    let lastCwd: String

    enum CodingKeys: String, CodingKey {
        case id, name, online, agents
        case lastCwd = "last_cwd"
    }
}

struct RemoteSyncInfo: Codable, Sendable {
    let presets: [RemoteTeamPreset]
    let ledger: [String: [RemoteLedgerEntry]]
    let pinnedKeys: [String]
    let archivedKeys: [String]
    let customTitles: [String: String]
    let hostLastCwd: [String: String]
    let hosts: [RemoteCtlHost]
    let orchCount: Int
    let roomCount: Int

    enum CodingKeys: String, CodingKey {
        case presets, ledger, hosts
        case pinnedKeys = "pinned_keys"
        case archivedKeys = "archived_keys"
        case customTitles = "custom_titles"
        case hostLastCwd = "host_last_cwd"
        case orchCount = "orch_count"
        case roomCount = "room_count"
    }
}

enum ConchCtlError: LocalizedError {
    case noControlHost
    case binaryNotFound(String)
    case remoteError(String)
    case invalidJSON(String)

    var errorDescription: String? {
        switch self {
        case .noControlHost:
            return "未找到正在运行 Conch-Rune 控制面的电脑主机（请确认主力机已启动 conch-rune）"
        case .binaryNotFound(let hostName):
            return "\(hostName) 未安装 conch-rune（期望路径 ~/.local/bin/conch-rune）"
        case .remoteError(let msg):
            return msg
        case .invalidJSON(let raw):
            return "控制面返回格式异常：\(raw.prefix(160))"
        }
    }
}

// MARK: - 手机端控制面客户端（直接复用现有 SSH 连接，零新增端口/鉴权）

@MainActor
@Observable
final class ConchCtlStore {
    static let shared = ConchCtlStore()

    private static let savedHostKey = "conch.ctl.preferredHostID"

    private(set) var connectedHostID: UUID?
    private(set) var connectedHostName: String = ""
    private(set) var orchestrations: [RemoteOrchestration] = []
    private(set) var rooms: [RemoteRoom] = []
    private(set) var syncInfo: RemoteSyncInfo?
    private(set) var isRefreshing = false
    private(set) var lastError: String?
    private(set) var lastSyncedAt: Date?

    var activeCount: Int {
        let activeOrchs = orchestrations.filter { o in
            o.commanderActive || o.workers.contains(where: \.active)
        }.count
        let activeRooms = rooms.filter(\.active).count
        return activeOrchs + activeRooms
    }

    var preferredHostID: UUID? {
        get { UserDefaults.standard.string(forKey: Self.savedHostKey).flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: Self.savedHostKey) }
    }

    func selectControlHost(_ host: Host) {
        preferredHostID = host.id
        connectedHostID = host.id
        connectedHostName = host.displayName
    }

    /// 通过既有 SSH 连接向主力机 `conch-rune ctl json <b64>` 发起一次强类型控制面调用。
    func callRaw(host: Host, action: String, params: [String: Any] = [:], timeout: TimeInterval = 15) async throws -> Data {
        let payloadObj: [String: Any] = ["action": action, "params": params]
        let reqData = try JSONSerialization.data(withJSONObject: payloadObj)
        let b64 = reqData.base64EncodedString()
        let script = """
        BIN="${CONCH_RUNE_BIN:-$HOME/.local/bin/conch-rune}"
        [ -x "$BIN" ] || BIN=$(command -v conch-rune 2>/dev/null || echo "$HOME/data/projects/conch-rune/target/release/conch-rune")
        if [ ! -x "$BIN" ]; then
          echo "@@NO_CTL_BIN"
          exit 0
        fi
        "$BIN" ctl json "\(b64)" 2>&1
        """
        let output = try await AgentHub.shared.connection(for: host).capture(script, timeout: timeout, limit: 256_000)
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("@@NO_CTL_BIN") {
            throw ConchCtlError.binaryNotFound(host.displayName)
        }
        if trimmed.hasPrefix("错误：") || trimmed.hasPrefix("无法连接") {
            throw ConchCtlError.remoteError(trimmed)
        }
        // 提取第一个 '{' 开始的 JSON 正文，过滤掉可能的前置 shell 提示
        guard let startIdx = trimmed.firstIndex(of: "{") else {
            throw ConchCtlError.invalidJSON(trimmed)
        }
        let jsonStr = String(trimmed[startIdx...])
        guard let data = jsonStr.data(using: .utf8) else {
            throw ConchCtlError.invalidJSON(jsonStr)
        }
        return data
    }

    /// 在所有 SSH 主机中寻找运行着 Conch-Rune 控制面的主机（优先用户选定或上次成功主机）。
    /// 用户显式指定的主机 ping 失败时抛出原始错误（而不是吞掉变成"未找到控制主机"）。
    func resolveHost(from hosts: [Host], explicit: Host? = nil) async throws -> Host? {
        let sshHosts = hosts.filter { $0.connectionProtocol.usesSSH }
        if let explicit {
            guard sshHosts.contains(where: { $0.id == explicit.id }) else {
                throw ConchCtlError.remoteError("\(explicit.displayName) 不是 SSH 主机，无法连接 Conch-Rune 控制面")
            }
            _ = try await callRaw(host: explicit, action: "ping", timeout: 6)
            selectControlHost(explicit)
            return explicit
        }

        var ordered: [Host] = []
        if let prefID = preferredHostID, let pref = sshHosts.first(where: { $0.id == prefID }) {
            ordered.append(pref)
        }
        for h in sshHosts where !ordered.contains(where: { $0.id == h.id }) {
            ordered.append(h)
        }

        for h in ordered {
            if (try? await callRaw(host: h, action: "ping", timeout: 6)) != nil {
                selectControlHost(h)
                return h
            }
        }
        return nil
    }

    private var refreshQueued = false
    private var queuedHosts: [Host] = []
    private var queuedExplicit: Host?
    @ObservationIgnored private var refreshWaiters: [CheckedContinuation<Void, Never>] = []

    func refresh(hosts: [Host], explicitHost: Host? = nil) async {
        // 正在刷新时记下最新一次请求，本轮结束后补跑，不静默丢掉（切控制主机/新建后刷新都靠它）。
        if isRefreshing {
            refreshQueued = true
            queuedHosts = hosts
            // 保留已排队的显式切主机意图，别被后续普通刷新（nil）冲掉。
            if let explicitHost {
                queuedExplicit = explicitHost
            }
            // 等正在进行的刷新和后续合并补跑真正结束后再返回。
            await withCheckedContinuation { continuation in
                refreshWaiters.append(continuation)
            }
            return
        }
        isRefreshing = true
        var currentHosts = hosts
        var currentExplicit = explicitHost
        while true {
            refreshQueued = false
            await performRefresh(hosts: currentHosts, explicitHost: currentExplicit)
            guard refreshQueued else { break }
            currentHosts = queuedHosts
            currentExplicit = queuedExplicit
            queuedExplicit = nil
        }
        isRefreshing = false
        let waiters = refreshWaiters
        refreshWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func performRefresh(hosts: [Host], explicitHost: Host?) async {
        do {
            guard let host = try await resolveHost(from: hosts, explicit: explicitHost) else {
                lastError = ConchCtlError.noControlHost.localizedDescription
                return
            }
            async let orchData = callRaw(host: host, action: "orch-list")
            async let roomData = callRaw(host: host, action: "room-list")
            async let syncData = callRaw(host: host, action: "sync-pull")
            let (od, rd, sd) = try await (orchData, roomData, syncData)

            struct OrchWrap: Codable { let orchestrations: [RemoteOrchestration] }
            struct RoomWrap: Codable { let rooms: [RemoteRoom] }

            let decoder = JSONDecoder()
            self.orchestrations = try decoder.decode(OrchWrap.self, from: od).orchestrations
            self.rooms = try decoder.decode(RoomWrap.self, from: rd).rooms
            self.syncInfo = try decoder.decode(RemoteSyncInfo.self, from: sd)
            self.lastError = nil
            self.lastSyncedAt = .now
        } catch {
            self.lastError = error.localizedDescription
            // 切到显式指定的主机失败时，别继续展示上一台主机的数据、也别保留旧主机勾选或回弹旧偏好。
            if explicitHost != nil {
                orchestrations = []
                rooms = []
                syncInfo = nil
                connectedHostID = nil
                connectedHostName = ""
                preferredHostID = nil
            }
        }
    }

    func startOrchestration(host: Host, targetHostID: String, agent: String, cwd: String, goal: String) async throws -> String {
        let data = try await callRaw(
            host: host,
            action: "orch-start",
            params: [
                "host": targetHostID,
                "agent": agent,
                "cwd": cwd,
                "goal": goal,
            ],
            timeout: 20
        )
        struct Resp: Codable { let orch_id: String }
        return try JSONDecoder().decode(Resp.self, from: data).orch_id
    }

    func startRoom(host: Host, topic: String, cwd: String, preset: String?, readOnly: Bool) async throws -> String {
        var params: [String: Any] = [
            "topic": topic,
            "cwd": cwd,
            "read_only": readOnly,
        ]
        if let preset, !preset.isEmpty {
            params["preset"] = preset
        }
        let data = try await callRaw(host: host, action: "room-start", params: params, timeout: 20)
        struct Resp: Codable { let room_id: String }
        return try JSONDecoder().decode(Resp.self, from: data).room_id
    }

    func fetchRoomDetail(host: Host, roomID: String) async throws -> RemoteRoomDetail {
        let data = try await callRaw(host: host, action: "room-detail", params: ["room_id": roomID], timeout: 15)
        return try JSONDecoder().decode(RemoteRoomDetail.self, from: data)
    }

    func sendRoomMessage(host: Host, roomID: String, message: String) async throws {
        _ = try await callRaw(host: host, action: "room-say", params: ["room_id": roomID, "message": message], timeout: 15)
    }

    func roomAction(host: Host, roomID: String, op: String) async throws {
        _ = try await callRaw(host: host, action: "room-action", params: ["room_id": roomID, "op": op], timeout: 20)
    }

    func unpinMeta(host: Host, key: String) async throws {
        _ = try await callRaw(host: host, action: "sync-meta", params: ["unpin": key], timeout: 10)
    }

}
