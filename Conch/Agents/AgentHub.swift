import Foundation
#if os(iOS)
import UIKit
#endif

/// All agent conversations, shared by every window so they keep running when
/// the chat isn't on screen.
@MainActor
@Observable
final class AgentHub {
    static let shared = AgentHub()

    private(set) var conversations: [AgentConversation] = [] {
        didSet {
            #if os(iOS)
            WidgetSync.shared.agentsChanged()
            #endif
        }
    }
    var selectedID: UUID?
    /// A conversation to show as soon as the AI 编程 screen opens.
    @ObservationIgnored var focusOnOpen: AgentHubSelection?
    @ObservationIgnored private var connections: [UUID: AgentConnection] = [:]
    /// Connections replaced after their host's settings changed but still held by
    /// open conversations; kept until those conversations close, then disconnected.
    @ObservationIgnored private var retiredConnections: [AgentConnection] = []

    func connection(for host: Host) -> AgentConnection {
        connection(for: ConnectionTarget(host: host))
    }

    /// Shared with the server-status page, which only has the terminal's target.
    func connection(for target: ConnectionTarget) -> AgentConnection {
        if let existing = connections[target.hostID] {
            // Settings changed since the connection was made.
            if existing.target == target { return existing }
            // Open conversations hold the old connection directly and may still be
            // using it; never disconnect it under them. Reuse a retired matching one
            // if a previous target flip left one behind, else make a fresh connection.
            if let reused = retiredConnections.first(where: { $0.target == target }) {
                retiredConnections.removeAll { $0 === reused }
                retire(existing)
                connections[target.hostID] = reused
                return reused
            }
            retire(existing)
        }
        let connection = AgentConnection(target: target)
        connections[target.hostID] = connection
        return connection
    }

    private func retire(_ connection: AgentConnection) {
        if conversations.contains(where: { $0.connection === connection }) {
            if !retiredConnections.contains(where: { $0 === connection }) { retiredConnections.append(connection) }
        } else {
            connection.disconnect()
        }
    }

    private func pruneRetiredConnections() {
        let stale = retiredConnections.filter { connection in
            !connections.values.contains { $0 === connection }
                && !conversations.contains { $0.connection === connection }
        }
        guard !stale.isEmpty else { return }
        retiredConnections.removeAll { connection in stale.contains { $0 === connection } }
        stale.forEach { $0.disconnect() }
    }

    @discardableResult
    func start(host: Host, kind: AgentKind, cwd: String, resuming session: AgentSessionSummary? = nil) -> AgentConversation {
        if let session, let open = conversations.first(where: {
            $0.sessionID == session.id && $0.target.hostID == host.id && $0.kind == kind
        }) {
            selectedID = open.id
            if let live = activeRun(forHostID: host.id, kind: kind, sessionID: session.id) {
                open.join(active: live)
                removeRemoteActiveRun(live.runID, forHostID: host.id)
            } else {
                open.refreshHistoryIfStale(session)
            }
            return open
        }
        // 同会话若已在远端运行，直接接管而不是打开一个假装空闲的新窗口。
        if let session, let live = activeRun(forHostID: host.id, kind: kind, sessionID: session.id) {
            return attach(host: host, run: live)
        }
        host.lastConnectedAt = .now
        let conversation = AgentConversation(connection: connection(for: host), kind: kind, cwd: cwd, resuming: session)
        conversations.insert(conversation, at: 0)
        selectedID = conversation.id
        rememberProject(cwd, for: host)
        return conversation
    }

    /// 从工作台以外（比如终端页）直接开一个会话：这里没有 Host 模型，只要连接目标。
    @discardableResult
    func start(target: ConnectionTarget, kind: AgentKind, cwd: String) -> AgentConversation {
        let conversation = AgentConversation(connection: connection(for: target), kind: kind, cwd: cwd)
        conversations.insert(conversation, at: 0)
        selectedID = conversation.id
        return conversation
    }

    /// Joins a run another device or a previous app session started (AgentScripts.listRuns),
    /// so this device follows the same live log and writes into the same input pipe.
    @discardableResult
    func attach(host: Host, run: ActiveRun) -> AgentConversation {
        if let open = conversations.first(where: { conv in
            conv.target.hostID == host.id && (
                Self.matchesRun(conv, runID: run.runID)
                // 同一个 session 只留一个窗口：旧窗口就算已经结束，也让它接管新 run。
                || (conv.kind == run.kind && run.sessionID != nil && conv.sessionID == run.sessionID)
            )
        }) {
            open.join(active: run)
            selectedID = open.id
            removeRemoteActiveRun(run.runID, forHostID: host.id)
            return open
        }
        host.lastConnectedAt = .now
        let conversation = AgentConversation(connection: connection(for: host), kind: run.kind,
                                             cwd: run.cwd.isEmpty ? "~" : run.cwd, attaching: run)
        conversations.insert(conversation, at: 0)
        selectedID = conversation.id
        rememberProject(conversation.cwd, for: host)
        removeRemoteActiveRun(run.runID, forHostID: host.id)
        return conversation
    }

    // MARK: Remote active runs (other devices or previous app sessions)

    /// 各台主机上仍在后台运行中的远端任务（App 被杀重开或其他设备发起的 run）。
    private(set) var remoteActiveRuns: [UUID: [ActiveRun]] = [:]
    private(set) var isRefreshingActiveRuns = false
    @ObservationIgnored private var activeRunsUpdatedAt: Date = .distantPast
    @ObservationIgnored private var activeRunsRefreshTask: Task<Void, Never>?

    private static func matchesRun(_ conversation: AgentConversation, runID: String) -> Bool {
        if let attached = conversation.attachedRunDir, ActiveRun.normalizedRunID(attached) == runID {
            return true
        }
        if let dir = conversation.runDir, ActiveRun.normalizedRunID(dir) == runID {
            return true
        }
        return false
    }

    func removeRemoteActiveRun(_ runID: String, forHostID hostID: UUID) {
        guard var list = remoteActiveRuns[hostID] else { return }
        list.removeAll { $0.runID == runID }
        remoteActiveRuns[hostID] = list.isEmpty ? nil : list
    }

    /// 某台主机上指定 (kind, sessionID) 当前最新的远端活跃 run（如有）。
    func activeRun(forHostID hostID: UUID, kind: AgentKind, sessionID: String) -> ActiveRun? {
        guard !sessionID.isEmpty, let runs = remoteActiveRuns[hostID], !runs.isEmpty else { return nil }
        return runs
            .filter { $0.kind == kind && $0.sessionID == sessionID }
            .max(by: { $0.modified < $1.modified })
    }

    /// 某台主机上尚未在本机打开/接入、但远端仍在运行的任务（同时按 runID 与 sessionID 去重）。
    func unattachedActiveRuns(for hostID: UUID) -> [ActiveRun] {
        guard let runs = remoteActiveRuns[hostID], !runs.isEmpty else { return [] }
        let localIDs: Set<String> = Set(conversations.compactMap { conv -> [String] in
            guard conv.target.hostID == hostID else { return [] }
            return [conv.attachedRunDir, conv.runDir].compactMap { $0.map(ActiveRun.normalizedRunID) }
        }.flatMap { $0 })
        let localSessions: Set<String> = Set(conversations.compactMap { conv -> String? in
            guard conv.target.hostID == hostID, let sid = conv.sessionID, !sid.isEmpty else { return nil }
            return "\(conv.kind.rawValue):\(sid)"
        })
        var seenSessions = Set<String>()
        return runs.sorted { $0.modified > $1.modified }.filter { run in
            if localIDs.contains(run.runID) { return false }
            if let sid = run.sessionID, !sid.isEmpty {
                let key = "\(run.kind.rawValue):\(sid)"
                if localSessions.contains(key) || !seenSessions.insert(key).inserted {
                    return false
                }
            }
            return true
        }
    }

    /// 跨主机聚合所有尚未接入的远端活跃任务（按最新输出时间降序）。
    func unattachedActiveRuns(for hosts: [Host]) -> [(host: Host, run: ActiveRun)] {
        hosts.flatMap { host in
            unattachedActiveRuns(for: host.id).map { (host: host, run: $0) }
        }
        .sorted { $0.run.modified > $1.run.modified }
    }

    /// 手动覆盖某台主机的远端运行列表（例如启动器单机刷新后同步给全局）。
    func recordActiveRuns(_ runs: [ActiveRun], forHostID hostID: UUID) {
        remoteActiveRuns[hostID] = runs.isEmpty ? nil : runs
    }

    /// 并发探测各台可静默连接的 SSH 主机上仍在跑的 run（绝不弹密码框）。
    func refreshActiveRuns(for hosts: [Host], maxAge: TimeInterval = 12) async {
        let sshHosts = hosts.filter { $0.connectionProtocol.usesSSH }
        let validIDs = Set(sshHosts.map(\.id))
        for key in Array(remoteActiveRuns.keys) where !validIDs.contains(key) {
            remoteActiveRuns.removeValue(forKey: key)
        }
        guard !sshHosts.isEmpty else { return }

        if maxAge > 0, Date.now.timeIntervalSince(activeRunsUpdatedAt) < maxAge {
            return
        }
        if let existing = activeRunsRefreshTask {
            await existing.value
            if maxAge > 0, Date.now.timeIntervalSince(activeRunsUpdatedAt) < maxAge {
                return
            }
        }

        let targets: [(hostID: UUID, connection: AgentConnection)] = sshHosts.compactMap { host in
            let conn = connection(for: host)
            guard conn.canConnectSilently else { return nil }
            return (host.id, conn)
        }
        guard !targets.isEmpty else { return }

        let task = Task { [weak self] in
            guard let self else { return }
            self.isRefreshingActiveRuns = true
            defer {
                self.isRefreshingActiveRuns = false
                self.activeRunsUpdatedAt = .now
                self.activeRunsRefreshTask = nil
            }
            await withTaskGroup(of: (UUID, [ActiveRun]?).self) { group in
                for item in targets {
                    group.addTask {
                        let runs = try? await item.connection.activeRuns(timeout: 12)
                        return (item.hostID, runs)
                    }
                }
                for await (hostID, runs) in group {
                    guard let runs else { continue }
                    self.remoteActiveRuns[hostID] = runs.isEmpty ? nil : runs
                }
            }
        }
        activeRunsRefreshTask = task
        await task.value
    }

    /// Probes every agent connection (after returning to the foreground).
    func checkConnections() {
        (Array(connections.values) + retiredConnections).forEach { $0.probe() }
    }

    /// Any open agent chat that is actively working or still holds a live SSH connection.
    var hasActiveConnections: Bool {
        conversations.contains { $0.isRunning || $0.connection.isConnected }
    }

    func close(_ conversation: AgentConversation) {
        let wasRunning = conversation.isRunning
        if wasRunning { conversation.stop() }
        #if os(iOS)
        AgentLiveActivities.shared.remove(conversation)
        #endif
        conversations.removeAll { $0.id == conversation.id }
        if selectedID == conversation.id { selectedID = conversations.first?.id }
        if wasRunning {
            // stop() sends its stop script over the connection (10 s timeout), so give
            // it time to finish before tearing down a retired connection it still uses.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                self?.pruneRetiredConnections()
            }
        } else {
            pruneRetiredConnections()
        }
        #if os(iOS)
        BackgroundKeeper.shared.evaluate()
        #endif
    }

    var selected: AgentConversation? {
        conversations.first { $0.id == selectedID }
    }

    /// Opens a fresh conversation next to an existing one (/new or changing directory).
    func startNew(like conversation: AgentConversation, cwd: String? = nil) {
        let targetCwd = cwd.flatMap { $0.isEmpty ? nil : $0 } ?? conversation.cwd
        let fresh = AgentConversation(connection: conversation.connection, kind: conversation.kind, cwd: targetCwd)
        fresh.mode = conversation.mode
        conversations.insert(fresh, at: 0)
        selectedID = fresh.id
        rememberProject(targetCwd, forHostID: conversation.target.hostID)
    }

    // MARK: Session cache

    /// Past sessions per host and agent, kept on disk so the list shows instantly
    /// and only changed files are re-read from the remote machine.
    private var sessionCache: [String: [AgentSessionSummary]] = AgentHub.loadSessionCache()
    @ObservationIgnored private var refreshing: [String: Task<Void, Error>] = [:]
    /// Transcripts already downloaded this run, keyed by session file and its modification time.
    /// Only the most recently used few are kept, and all are dropped on a memory warning:
    /// the remote session file is the original, so a dropped one is just read again.
    @ObservationIgnored private var transcripts: [String: (modified: Date, items: [AgentItem])] = [:]
    /// Keys of `transcripts`, least recently used first.
    @ObservationIgnored private var transcriptOrder: [String] = []
    private static let transcriptLimit = 10
    @ObservationIgnored private var memoryWarning: NSObjectProtocol?

    private init() {
        #if os(iOS)
        memoryWarning = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                AgentHub.shared.transcripts.removeAll()
                AgentHub.shared.transcriptOrder.removeAll()
            }
        }
        #endif
    }

    private static var sessionCacheFile: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("AgentSessionCache.json")
    }

    private static func loadSessionCache() -> [String: [AgentSessionSummary]] {
        guard let data = try? Data(contentsOf: sessionCacheFile),
              let cache = try? JSONDecoder().decode([String: [AgentSessionSummary]].self, from: data) else { return [:] }
        // Titles taken from injected text (older versions used Codex's AGENTS.md message,
        // or the whole file list the Codex app sends before the request):
        // forget those entries so the next refresh reads their real titles.
        return cache.mapValues { sessions in
            sessions.filter {
                !AgentPrompt.isInjected($0.title)
                && !$0.title.hasPrefix(AgentAttachmentPrompt.codexFilesHeader)
                // Drop stale Antigravity entries from older builds that kept ".db" in session.id or lacked cwd.
                && !($0.kind == .agy && ($0.id.hasSuffix(".db") || $0.cwd.isEmpty))
            }
        }
    }

    private static func cacheKey(_ hostID: UUID, _ kind: AgentKind) -> String {
        "\(hostID.uuidString)-\(kind.rawValue)"
    }

    func cachedSessions(hostID: UUID, kind: AgentKind) -> [AgentSessionSummary] {
        (sessionCache[Self.cacheKey(hostID, kind)] ?? []).filter(\.isListable)
    }

    /// 这台电脑上缓存里有记录的那些 agent（用来知道该刷新哪几种）。
    func cachedKinds(hostID: UUID) -> [AgentKind] {
        AgentKind.allCases.filter { !(sessionCache[Self.cacheKey(hostID, $0)]?.isEmpty ?? true) }
    }

    /// The newest cached sessions across every computer and agent, for the home list.
    /// The newest sessions not open right now, across computers or on just one (`hostID`).
    func recentSessions(limit: Int = 8, hostID only: UUID? = nil) -> [(hostID: UUID, session: AgentSessionSummary)] {
        let open = Set(conversations.compactMap(\.sessionID))
        return sessionCache.flatMap { key, sessions -> [(hostID: UUID, session: AgentSessionSummary)] in
            guard let hostID = UUID(uuidString: String(key.prefix(36))), only == nil || only == hostID else { return [] }
            return sessions.filter { $0.isListable && !open.contains($0.id) }.map { (hostID, $0) }
        }
        .sorted { $0.session.modified > $1.session.modified }
        .prefix(limit)
        .map { $0 }
    }

    func isRefreshingSessions(hostID: UUID, kind: AgentKind) -> Bool {
        refreshing[Self.cacheKey(hostID, kind)] != nil
    }

    /// Brings the cached list up to date; concurrent callers share one refresh.
    func refreshSessions(connection: AgentConnection, kind: AgentKind) async throws {
        let key = Self.cacheKey(connection.target.hostID, kind)
        if let running = refreshing[key] { return try await running.value }
        let task = Task { @MainActor in
            let updated = try await connection.sessions(kind, cached: self.sessionCache[key] ?? [])
            self.sessionCache[key] = updated
            try? JSONEncoder().encode(self.sessionCache).write(to: Self.sessionCacheFile, options: .atomic)
        }
        refreshing[key] = task
        defer { refreshing[key] = nil }
        try await task.value
    }

    func transcript(for session: AgentSessionSummary) -> [AgentItem]? {
        guard let cached = transcripts[session.path], cached.modified == session.modified else { return nil }
        touchTranscript(session.path)
        return cached.items
    }

    func storeTranscript(_ items: [AgentItem], for session: AgentSessionSummary) {
        transcripts[session.path] = (session.modified, items)
        touchTranscript(session.path)
        while transcriptOrder.count > Self.transcriptLimit {
            transcripts[transcriptOrder.removeFirst()] = nil
        }
    }

    private func touchTranscript(_ key: String) {
        transcriptOrder.removeAll { $0 == key }
        transcriptOrder.append(key)
    }

    @ObservationIgnored private var sessionsBatchUpdatedAt: Date = .distantPast
    @ObservationIgnored private var sessionsBatchTask: Task<Void, Never>?

    /// 并发静默刷新各台免密 SSH 主机上已使用代理的会话列表，并同步已打开空闲会话的新消息。
    func refreshSessions(for hosts: [Host], maxAge: TimeInterval = 20) async {
        let sshHosts = hosts.filter { $0.connectionProtocol.usesSSH }
        guard !sshHosts.isEmpty else { return }
        if maxAge > 0, Date.now.timeIntervalSince(sessionsBatchUpdatedAt) < maxAge {
            return
        }
        if let existing = sessionsBatchTask {
            await existing.value
            if maxAge > 0, Date.now.timeIntervalSince(sessionsBatchUpdatedAt) < maxAge {
                return
            }
        }

        var pairs: [(hostID: UUID, connection: AgentConnection, kind: AgentKind)] = []
        for host in sshHosts {
            let conn = connection(for: host)
            guard conn.canConnectSilently else { continue }
            var kinds = Set(cachedKinds(hostID: host.id))
            for conv in conversations where conv.target.hostID == host.id {
                kinds.insert(conv.kind)
            }
            for run in remoteActiveRuns[host.id] ?? [] {
                kinds.insert(run.kind)
            }
            if kinds.isEmpty, let installed = conn.availability?.installed {
                kinds.formUnion(installed)
            }
            for kind in kinds {
                pairs.append((host.id, conn, kind))
            }
        }
        guard !pairs.isEmpty else { return }

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.sessionsBatchUpdatedAt = .now
                self.sessionsBatchTask = nil
            }
            await withTaskGroup(of: Void.self) { group in
                for item in pairs {
                    group.addTask {
                        try? await self.refreshSessions(connection: item.connection, kind: item.kind)
                    }
                }
            }
            for conv in self.conversations where !conv.isRunning {
                guard let sid = conv.sessionID, !sid.isEmpty else { continue }
                if let latest = self.cachedSessions(hostID: conv.target.hostID, kind: conv.kind).first(where: { $0.id == sid }) {
                    conv.refreshHistoryIfStale(latest)
                }
            }
        }
        sessionsBatchTask = task
        await task.value
    }

    /// Opens an earlier session next to `conversation`, on the same connection (/resume).
    func resume(_ session: AgentSessionSummary, from conversation: AgentConversation) {
        let hostID = conversation.target.hostID
        if let open = conversations.first(where: {
            $0.sessionID == session.id && $0.target.hostID == hostID && $0.kind == session.kind
        }) {
            selectedID = open.id
            if let live = activeRun(forHostID: hostID, kind: session.kind, sessionID: session.id) {
                open.join(active: live)
                removeRemoteActiveRun(live.runID, forHostID: hostID)
            } else {
                open.refreshHistoryIfStale(session)
            }
            return
        }
        if let live = activeRun(forHostID: hostID, kind: session.kind, sessionID: session.id) {
            let attached = AgentConversation(connection: conversation.connection, kind: session.kind,
                                             cwd: live.cwd.isEmpty ? (session.cwd.isEmpty ? conversation.cwd : session.cwd) : live.cwd,
                                             attaching: live)
            attached.mode = conversation.mode
            conversations.insert(attached, at: 0)
            selectedID = attached.id
            removeRemoteActiveRun(live.runID, forHostID: hostID)
            return
        }
        let resumed = AgentConversation(connection: conversation.connection, kind: session.kind,
                                        cwd: session.cwd.isEmpty ? conversation.cwd : session.cwd, resuming: session)
        resumed.mode = conversation.mode
        conversations.insert(resumed, at: 0)
        selectedID = resumed.id
    }

    // MARK: Slash commands, per host

    @ObservationIgnored private var codexPrompts: [UUID: [(name: String, description: String, path: String)]] = [:]
    private var commandsVersion = 0
    @ObservationIgnored private var loadingCommands: Set<String> = []

    func commands(for kind: AgentKind, hostID: UUID) -> [AgentSlashCommand] {
        _ = commandsVersion
        return kind.driver.slashCommands(hub: self, hostID: hostID)
    }

    func codexPrompts(for hostID: UUID) -> [(name: String, description: String, path: String)] {
        codexPrompts[hostID] ?? []
    }

    func loadCodexPrompts(for conversation: AgentConversation) async {
        guard let output = try? await conversation.connection.capture(AgentScripts.codexPrompts, timeout: 20) else { return }
        codexPrompts[conversation.target.hostID] = output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            return fields.count == 3 ? (fields[0], fields[1], fields[2]) : nil
        }
        commandsVersion += 1
    }

    func rememberAgyCommands(_ commands: [(name: String, description: String)], hostID: UUID) {
        let encoded = commands.map { [$0.name, $0.description] }
        guard let data = try? JSONEncoder().encode(encoded) else { return }
        let key = "agent.agyCommands.\(hostID.uuidString)"
        guard UserDefaults.standard.data(forKey: key) != data else { return }
        UserDefaults.standard.set(data, forKey: key)
        commandsVersion += 1
    }

    func rememberFreehandCommands(_ commands: [(name: String, description: String)], hostID: UUID) {
        let encoded = commands.map { [$0.name, $0.description] }
        guard let data = try? JSONEncoder().encode(encoded) else { return }
        let key = "agent.freehandCommands.\(hostID.uuidString)"
        guard UserDefaults.standard.data(forKey: key) != data else { return }
        UserDefaults.standard.set(data, forKey: key)
        commandsVersion += 1
    }

    func rememberClaudeCommands(names: [String], skills: [String], hostID: UUID) {
        let defaults = UserDefaults.standard
        guard defaults.stringArray(forKey: "agent.claudeCommands.\(hostID.uuidString)") != names else { return }
        defaults.set(names, forKey: "agent.claudeCommands.\(hostID.uuidString)")
        defaults.set(skills, forKey: "agent.claudeSkills.\(hostID.uuidString)")
        commandsVersion += 1
    }

    /// Fetches the command list once per host and session of the app.
    func loadCommandsIfNeeded(for conversation: AgentConversation) {
        let key = "\(conversation.target.hostID.uuidString)-\(conversation.kind.rawValue)"
        guard !loadingCommands.contains(key) else { return }
        loadingCommands.insert(key)
        Task {
            await conversation.kind.driver.loadSlashCommands(for: conversation, hub: self)
        }
    }

    // MARK: Models, per host

    /// Codex's models on each computer, plus the model its config.toml names.
    private(set) var codexModels: [UUID: [AgentModelOption]] = [:]
    /// Freehand's model catalog on each computer.
    private(set) var freehandModels: [UUID: [AgentModelOption]] = [:]
    /// Freehand's configured default model and effort on each computer.
    private(set) var freehandDefaultModel: [UUID: String] = [:]
    private(set) var freehandDefaultEffort: [UUID: String] = [:]
    /// Freehand's configured context window on each computer (nil until loaded).
    private(set) var freehandContextWindow: [UUID: Int] = [:]
    private(set) var codexDefaultModel: [UUID: String] = [:]
    private(set) var codexDefaultEffort: [UUID: String] = [:]

    /// Antigravity's models on each computer (grouped by family), plus its default model & thinking level.
    private(set) var agyModels: [UUID: [AgentModelOption]] = [:]
    private(set) var agyDefaultModel: [UUID: String] = [:]
    private(set) var agyDefaultEffort: [UUID: String] = [:]
    /// Hosts whose Antigravity default came from the user's `settings.json` (takes precedence over ACP's hardcoded `high`).
    @ObservationIgnored private var agySettingsAuthoritative: Set<UUID> = []

    func cachedAgyModels(hostID: UUID) -> [AgentModelOption] {
        if let loaded = agyModels[hostID], !loaded.isEmpty { return loaded }
        guard let data = UserDefaults.standard.data(forKey: "agent.agyModels.\(hostID.uuidString)"),
              let saved = try? JSONDecoder().decode([AgentModelOption].self, from: data) else { return [] }
        return saved
    }

    func cachedAgyDefaultModel(hostID: UUID) -> String? {
        if let v = agyDefaultModel[hostID], !v.isEmpty { return v }
        let saved = UserDefaults.standard.string(forKey: "agent.agyDefaultModel.\(hostID.uuidString)")
        return saved?.isEmpty == false ? saved : nil
    }

    func cachedAgyDefaultEffort(hostID: UUID) -> String? {
        if let v = agyDefaultEffort[hostID], !v.isEmpty { return v }
        let saved = UserDefaults.standard.string(forKey: "agent.agyDefaultEffort.\(hostID.uuidString)")
        return saved?.isEmpty == false ? saved : nil
    }

    func rememberAgyCatalog(models: [AgentModelOption], defaultModel: String?, defaultEffort: String?, hostID: UUID, fromSettings: Bool = false) {
        if !models.isEmpty {
            agyModels[hostID] = models
            if let data = try? JSONEncoder().encode(models) {
                UserDefaults.standard.set(data, forKey: "agent.agyModels.\(hostID.uuidString)")
            }
        }
        // `agy acp --stdio` ignores `~/.gemini/antigravity-cli/settings.json` and always reports `high`;
        // once we have read the user's real PC setting, don't let ACP's hardcoded default overwrite it.
        if fromSettings {
            if let defaultModel, !defaultModel.isEmpty {
                agySettingsAuthoritative.insert(hostID)
                agyDefaultModel[hostID] = defaultModel
                UserDefaults.standard.set(defaultModel, forKey: "agent.agyDefaultModel.\(hostID.uuidString)")
            }
            if let defaultEffort, !defaultEffort.isEmpty {
                agySettingsAuthoritative.insert(hostID)
                agyDefaultEffort[hostID] = defaultEffort
                UserDefaults.standard.set(defaultEffort, forKey: "agent.agyDefaultEffort.\(hostID.uuidString)")
            }
        } else if !agySettingsAuthoritative.contains(hostID) {
            if cachedAgyDefaultModel(hostID: hostID) == nil, let defaultModel, !defaultModel.isEmpty {
                agyDefaultModel[hostID] = defaultModel
            }
            if cachedAgyDefaultEffort(hostID: hostID) == nil, let defaultEffort, !defaultEffort.isEmpty {
                agyDefaultEffort[hostID] = defaultEffort
            }
        }
    }

    func loadAgyModels(for conversation: AgentConversation) async {
        guard conversation.kind == .agy,
              let output = try? await conversation.connection.capture(AgentScripts.agyModels, timeout: 25) else { return }
        let models = AgentModels.parseAgyModels(output)
        var configuredDisplay: String?
        for line in output.split(separator: "\n") where line.hasPrefix("@@DEFAULT\t") {
            configuredDisplay = String(line.dropFirst(10)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let hostID = conversation.target.hostID
        if let configuredDisplay, let resolved = AgentModels.resolveAgySetting(configuredDisplay, options: models) {
            rememberAgyCatalog(models: models, defaultModel: resolved.model, defaultEffort: resolved.effort, hostID: hostID, fromSettings: true)
        } else {
            rememberAgyCatalog(models: models, defaultModel: nil, defaultEffort: nil, hostID: hostID, fromSettings: false)
        }
    }

    func loadCodexModels(for conversation: AgentConversation) async {
        guard conversation.kind == .codex,
              let output = try? await conversation.connection.capture(AgentScripts.codexModels, timeout: 20) else { return }
        var models: [AgentModelOption] = []
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if fields.first == "@@MODEL", fields.count >= 5, !fields[1].isEmpty {
                models.append(AgentModelOption(id: fields[1], title: fields[2].isEmpty ? fields[1] : fields[2], detail: fields[3],
                                               efforts: fields[4].split(separator: ",").map(String.init)))
            } else if fields.first == "@@CONFIG", fields.count >= 2,
                      let match = fields[1].firstMatch(of: /^\s*model\s*=\s*"([^"]+)"/) {
                codexDefaultModel[conversation.target.hostID] = String(match.1)
            } else if fields.first == "@@CONFIG", fields.count >= 2,
                      let match = fields[1].firstMatch(of: /^\s*model_reasoning_effort\s*=\s*"([^"]+)"/) {
                codexDefaultEffort[conversation.target.hostID] = String(match.1)
            }
        }
        codexModels[conversation.target.hostID] = models
    }

    func loadFreehandModels(for conversation: AgentConversation) async {
        guard conversation.kind == .freehand,
              let output = try? await conversation.connection.capture(AgentScripts.freehandModels, timeout: 20) else { return }
        let hostID = conversation.target.hostID
        var models: [AgentModelOption] = []
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if fields.first == "@@MODEL", fields.count >= 3, !fields[1].isEmpty {
                let title = fields[2].isEmpty ? fields[1] : fields[2]
                let detail = fields.count >= 4 ? fields[3] : ""
                models.append(AgentModelOption(id: fields[1], title: title, detail: detail))
            } else if fields.first == "@@DEFAULT", fields.count >= 2 {
                if !fields[1].isEmpty { freehandDefaultModel[hostID] = fields[1] }
                if fields.count >= 3, !fields[2].isEmpty { freehandDefaultEffort[hostID] = fields[2] }
            } else if fields.first == "@@CTX", fields.count >= 2, let window = Int(fields[1]), window > 0 {
                freehandContextWindow[hostID] = window
            }
        }
        freehandModels[hostID] = models
    }

    func recentModels(kind: AgentKind, hostID: UUID) -> [String] {
        _ = commandsVersion
        return UserDefaults.standard.stringArray(forKey: "agent.recentModels.\(kind.rawValue).\(hostID.uuidString)") ?? []
    }

    func rememberModel(_ model: String, kind: AgentKind, hostID: UUID) {
        let key = "agent.recentModels.\(kind.rawValue).\(hostID.uuidString)"
        let list = [model] + recentModels(kind: kind, hostID: hostID).filter { $0 != model }
        UserDefaults.standard.set(Array(list.prefix(6)), forKey: key)
        commandsVersion += 1
    }

    // MARK: Recent projects, per host

    func recentProjects(for host: Host) -> [String] {
        UserDefaults.standard.stringArray(forKey: "agent.projects.\(host.id.uuidString)") ?? []
    }

    func rememberProject(_ path: String, for host: Host) {
        rememberProject(path, forHostID: host.id)
    }

    func rememberProject(_ path: String, forHostID hostID: UUID) {
        let key = "agent.projects.\(hostID.uuidString)"
        var list = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { $0 != path }
        list.insert(path, at: 0)
        UserDefaults.standard.set(Array(list.prefix(12)), forKey: key)
    }
}

#if DEBUG
extension AgentHub {
    /// Demo mode: conversations made without a connection of the hub's.
    func addDemo(_ demo: [AgentConversation]) {
        conversations += demo
    }

    /// Demo mode: past sessions per computer, as if just listed.
    func seedDemoSessions(_ sessions: [UUID: [AgentSessionSummary]]) {
        for (hostID, list) in sessions {
            for kind in AgentKind.allCases {
                sessionCache[Self.cacheKey(hostID, kind)] = list.filter { $0.kind == kind }
            }
        }
    }

    /// Demo mode: the made-up computers have no commands to fetch.
    func skipDemoCommands(hostID: UUID, kind: AgentKind) {
        loadingCommands.insert("\(hostID.uuidString)-\(kind.rawValue)")
    }
}
#endif
