import Foundation

/// One remote coding-agent conversation (Claude Code, Codex, Antigravity, Freehand, Pi, Dsh).
/// Run loop / SSH reattach lives in `AgentRunController.swift`; slash commands in `AgentCommandHandler.swift`.
@MainActor
@Observable
final class AgentConversation: Identifiable {
    let id = UUID()
    let connection: AgentConnection
    let kind: AgentKind
    var cwd: String
    var sessionID: String? {
        willSet {
            guard let old = sessionID, !old.isEmpty, old != newValue else { return }
            // 切换前先把草稿归到旧会话名下，避免 didSet 把它写到新 sessionID。
            Self.storeDraft(draft, hostID: target.hostID, kind: kind, sessionID: old)
        }
        didSet {
            guard sessionID != oldValue, !draft.isEmpty else { return }
            // 只有刚从「无会话」拿到 id 时，当前草稿才属于新会话。
            if oldValue == nil || oldValue?.isEmpty == true { saveDraft() }
        }
    }
    var model: String?
    /// 未发送的输入框草稿：返回其他页面或切换会话再回来时不丢失，并按 sessionID 持久保存。
    var draft: String = "" {
        didSet {
            if draft != oldValue { saveDraft() }
        }
    }
    /// 未发送的待上传附件：同一会话内切换页面返回时保留。
    var draftAttachments: [Attachment] = []
    var items: [AgentItem] = []
    var isRunning = false
    var isLoadingHistory = false
    /// Tools the last turn wanted but wasn't allowed to use.
    var deniedTools: [String] = []
    var lastActivity = Date()
    var mode: AgentMode
    /// Tools approved for this conversation (Claude's --allowedTools).
    var allowedTools: [String] = []
    /// Questions and approvals the running agent is waiting on, oldest first.
    var decisions: [AgentDecision] = []
    /// Claude's guess at what the user types next, shown greyed in the empty composer.
    var suggestion: String?
    /// The turn is over (the chat shows it done) but Claude's process stays a few seconds
    /// for its prompt suggestion; a message sent meanwhile goes straight to it.
    @ObservationIgnored var windingDown = false
    /// Counts wind-downs, so a timer only ends the one it was started for.
    @ObservationIgnored var windDowns = 0
    /// How long a finished turn waits for the suggestion before letting Claude exit.
    static let suggestionWait: Duration = .seconds(25)
    /// Set when a run fails so the chat can offer a retry.
    var lastFailedPrompt: String?
    var lastFailedAttachments: [Attachment] = []
    /// 防分叉拦截：检测到电脑端已推进或正在占用同一会话时阻断续发，保留待发内容供用户一键强接。
    var conflictMessage: String?
    var conflictPendingPrompt: String?
    var conflictPendingAttachments: [Attachment] = []
    /// 电脑端正在此会话写入中（由远端文件实时监视流上报）。
    var externalWriterBusy = false
    /// What the running turn is doing before the agent starts, e.g. uploading attachments.
    var preparing: String?
    /// Chosen with /model; passed to the agent on every following turn.
    var modelOverride: String?
    /// Chosen with /effort (or in the model picker); nil keeps the agent's default.
    var effortOverride: String?
    /// Set by /resume to show the session picker.
    var showingResume = false
    /// Set by /model and /effort to show the model picker.
    var showingModelPicker = false
    /// Antigravity triggers auto-compaction at 512K context tokens.
    static let agyAutoCompactLimit = 512_000

    /// Context window use on the agent's latest request (the ring by the send button).
    var contextUsage: AgentContextUsage?
    /// Conversation-scoped live TPS / TTFT / prompt cache telemetry (fallback when host sidecar telemetry isn't available).
    var liveMetrics: AgentTurnMetrics?
    /// Cumulative turn counters for average TPS and session totals in ContextRing.
    var turnCount = 0
    @ObservationIgnored var tpsSum: Double = 0
    @ObservationIgnored var tpsSamples = 0
    @ObservationIgnored var lastFreehandLiveUsageAt: Date?

    var averageTps: Double? {
        tpsSamples > 0 ? (tpsSum / Double(tpsSamples)) : nil
    }

    /// Effective context window limit shown by the ring (512K auto-compact threshold for AGY).
    var effectiveContextLimit: Int {
        let reported = contextUsage?.limit ?? 0
        if kind == .agy {
            return (reported > 0 && reported <= Self.agyAutoCompactLimit) ? reported : Self.agyAutoCompactLimit
        }
        if reported > 0 { return reported }
        if kind == .freehand, let hostLimit = AgentHub.shared.freehandContextWindow[target.hostID], hostLimit > 0 {
            return hostLimit
        }
        return ModelContextWindows.inferredWindow(for: model ?? modelOverride ?? "") ?? 0
    }

    /// Syncs context fill from live host telemetry (e.g. when reopening an AGY conversation).
    func syncContextUsage(used: Int, limit: Int) {
        guard used > 0 else { return }
        let effective = kind == .agy && (limit <= 0 || limit > Self.agyAutoCompactLimit)
            ? Self.agyAutoCompactLimit
            : (limit > 0 ? limit : effectiveContextLimit)
        contextUsage = AgentContextUsage(used: used, limit: effective)
        persistMetrics()
    }

    /// 3-part context breakdown (system & rules / messages / tool outputs) normalized to real `used` tokens.
    func estimatedSegments(limit: Int) -> [AgentUsageSnapshot.ContextSegment] {
        let used = contextUsage?.used ?? 0
        guard used > 0 else { return [] }
        var msgChars = 0
        var toolChars = 0
        for item in items {
            switch item.kind {
            case .user(let s), .text(let s), .thinking(let s):
                msgChars += s.count
            case .tool(let tool):
                toolChars += tool.subject.count + (tool.body?.count ?? 0) + (tool.output?.count ?? 0) + 64
            case .attachments(let list):
                msgChars += list.count * 240
            case .notice, .action:
                break
            }
        }
        // Baseline system prompt + tool schema estimate (~4K–8K tokens depending on agent kind).
        let baseSysTokens: Double = kind == .freehand ? 4_500 : 8_000
        let msgWeight = Double(msgChars) / 2.2
        let toolWeight = Double(toolChars) / 2.8
        let sysWeight = min(Double(used), max(baseSysTokens * 0.4, min(baseSysTokens, Double(used) * 0.85)))
        let totalWeight = sysWeight + msgWeight + toolWeight
        guard totalWeight > 0 else { return [] }

        let sysTok = min(used, max(1, Int((Double(used) * sysWeight / totalWeight).rounded())))
        let toolTok = toolWeight > 0 ? max(1, Int((Double(used) * toolWeight / totalWeight).rounded())) : 0
        let msgTok = max(0, used - sysTok - toolTok)
        let denom = Double(limit > 0 ? limit : used)
        var result: [AgentUsageSnapshot.ContextSegment] = [
            .init(kind: .system, tokens: sysTok, windowFraction: Double(sysTok) / denom),
            .init(kind: .messages, tokens: msgTok, windowFraction: Double(msgTok) / denom),
        ]
        if toolTok > 0 {
            result.append(.init(kind: .tools, tokens: toolTok, windowFraction: Double(toolTok) / denom))
        }
        return result
    }

    /// Persists the latest context usage and live metrics for this remote session across app restarts.
    func persistMetrics() {
        guard let sid = sessionID, !sid.isEmpty else { return }
        let used = contextUsage?.used ?? 0
        guard used > 0 || !(liveMetrics?.isEmpty ?? true) else { return }
        AgentSessionMetricsStore.save(
            hostID: target.hostID,
            kind: kind,
            sessionID: sid,
            record: SavedAgentMetrics(
                usedTokens: used,
                limitTokens: effectiveContextLimit,
                tps: liveMetrics?.tps,
                tpsSum: tpsSum,
                tpsSamples: tpsSamples,
                ttftSeconds: liveMetrics?.ttftSeconds,
                cacheReadTokens: liveMetrics?.cacheReadTokens ?? 0,
                totalInputTokens: liveMetrics?.totalInputTokens ?? 0,
                outputTokens: liveMetrics?.outputTokens ?? 0,
                turns: turnCount,
                model: model,
                updatedAt: .now
            )
        )
    }

    func restoreSavedMetrics(sessionID sid: String) {
        guard let saved = AgentSessionMetricsStore.load(hostID: target.hostID, kind: kind, sessionID: sid) else { return }
        if model == nil, let m = saved.model, !m.isEmpty { model = m }
        if saved.usedTokens > 0 {
            let limit = saved.limitTokens > 0 ? saved.limitTokens : effectiveContextLimit
            contextUsage = AgentContextUsage(used: saved.usedTokens, limit: limit)
        }
        turnCount = saved.turns
        tpsSum = saved.tpsSum
        tpsSamples = saved.tpsSamples
        var m = AgentTurnMetrics()
        m.tps = saved.tps
        m.ttftSeconds = saved.ttftSeconds
        m.cacheReadTokens = saved.cacheReadTokens
        m.totalInputTokens = saved.totalInputTokens
        m.outputTokens = saved.outputTokens
        if !m.isEmpty { liveMetrics = m }
    }

    /// The running agent reads more input (Claude Code, Codex, Antigravity), so a
    /// message sent now reaches it mid-turn; otherwise it waits for the turn to end.
    var acceptsInput = false

    /// A follow-up message queued while a one-shot CLI (e.g. Freehand) or attachment turn is running.
    struct QueuedFollowUp: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var attachments: [Attachment]
    }

    /// Messages queued to run next (or immediately when the user taps "立即插话").
    var queuedFollowUps: [QueuedFollowUp] = []
    /// User tapped "立即插话" on a queued follow-up: stop the current process and launch queued messages right away.
    var isInterruptingForFollowUp = false

    @ObservationIgnored var runTask: Task<Void, Never>?
    @ObservationIgnored var stopTask: Task<Void, Never>?
    /// Monotonic token so a cancelled/superseded run task never overwrites a newer task's state.
    @ObservationIgnored var runGeneration: UInt64 = 0
    @ObservationIgnored var pid: Int32?
    @ObservationIgnored var stoppedByUser = false
    @ObservationIgnored var inputPipe: String?
    /// The running turn's folder on the computer (AgentScripts.Run.runDir).
    @ObservationIgnored var runDir: String?
    /// The run this conversation joined from another device, while it is still going:
    /// stopping only stops reading here, and the run's folder is left alone.
    var attachedRunDir: String?
    /// 接管远端正在运行的 run 时的初始标题（在日志尚未出现首条用户消息前显示）。
    @ObservationIgnored var attachedTitle: String?
    /// 通过 attach 接管远端 run 时若本地无历史缓存，标记需在后台把更早的历史记录前置回补进来。
    @ObservationIgnored var needsHistoryBackfill = false
    @ObservationIgnored var backfillTask: Task<Void, Never>?
    /// The process holding the pipe open; killing it closes the agent's input.
    @ObservationIgnored var inputHolder: Int32?
    @ObservationIgnored var inputClosed = false
    /// Writes to the pipe, chained so they go out one at a time and in order.
    @ObservationIgnored var inputWrites: Task<Void, Never>?
    /// Messages sent mid-turn that Claude hasn't picked up yet.
    @ObservationIgnored var unreadSteers: [String] = []
    /// Claude has answered and isn't working on anything we sent.
    @ObservationIgnored var agentIdle = false
    @ObservationIgnored var codexSession: CodexAppServerSession?
    @ObservationIgnored var agySession: AgyAcpSession?
    /// Coalesces rapid streaming text/thinking updates (~65 ms) so long local-model reasoning chains stay smooth.
    @ObservationIgnored var pendingStreamUpserts: [String: AgentItem] = [:]
    @ObservationIgnored var streamFlushTask: Task<Void, Never>?

    init(connection: AgentConnection, kind: AgentKind, cwd: String, resuming session: AgentSessionSummary? = nil) {
        self.connection = connection
        self.kind = kind
        self.cwd = cwd
        mode = AgentConversation.savedMode(for: kind)
        if let session {
            sessionID = session.id
            draft = Self.loadDraft(hostID: connection.target.hostID, kind: kind, sessionID: session.id)
            lastActivity = session.modified
            restoreSavedMetrics(sessionID: session.id)
            loadHistory(session)
            // agy 每次 resume 都回到默认模型，把这个会话上次选的模型/强度找回来重新应用。
            if kind == .agy, let saved = Self.savedAgyChoice(session: session.id) {
                modelOverride = saved.model
                effortOverride = saved.effort
            }
            // 冷启动或缓存未刷新时从「最近」点进一个正在电脑上跑的会话：后台探测并自动接管，
            // 避免窗口显示空闲后用户再发消息，把同一 session 分裂成两个并行进程。
            let sid = session.id
            Task { [weak self] in
                guard let self, !self.isRunning, self.runTask == nil else { return }
                guard let runs = try? await self.connection.activeRuns(timeout: 8) else { return }
                AgentHub.shared.recordActiveRuns(runs, forHostID: self.target.hostID)
                guard !self.isRunning, self.runTask == nil else { return }
                if let live = runs.first(where: { $0.kind == self.kind && $0.sessionID == sid }) {
                    self.join(active: live)
                    AgentHub.shared.removeRemoteActiveRun(live.runID, forHostID: self.target.hostID)
                }
            }
        }
        AgentHub.shared.loadCommandsIfNeeded(for: self)
        if kind == .agy {
            Task { [weak self] in
                guard let self else { return }
                let hub = AgentHub.shared
                if hub.cachedAgyModels(hostID: target.hostID).isEmpty || hub.agyDefaultModel[target.hostID] == nil {
                    await kind.driver.loadModels(for: self, hub: hub)
                }
                await AgentUsageStore.shared.load(for: self, force: false)
            }
        } else if kind == .freehand {
            Task { [weak self] in
                guard let self else { return }
                if AgentHub.shared.freehandModels[target.hostID] == nil {
                    await kind.driver.loadModels(for: self, hub: AgentHub.shared)
                }
            }
        }
        #if os(iOS)
        AgentLiveActivities.shared.watch(self)
        #endif
    }

    /// Joins a run another device started (AgentScripts.listRuns): reads its log from the
    /// start, and messages sent here go into the same input pipe. Nothing new is started,
    /// and stopping only stops reading; when the run ends, the next message starts a normal
    /// run resuming the session id found in the log.
    init(connection: AgentConnection, kind: AgentKind, cwd: String, attaching active: ActiveRun) {
        self.connection = connection
        self.kind = kind
        self.cwd = active.cwd.isEmpty ? cwd : active.cwd
        mode = AgentConversation.savedMode(for: kind)
        isRunning = true
        stoppedByUser = false
        lastActivity = .now
        attachedRunDir = active.runDir
        if !active.title.isEmpty {
            attachedTitle = active.title
        }
        if let sid = active.sessionID, !sid.isEmpty {
            sessionID = sid
            draft = Self.loadDraft(hostID: connection.target.hostID, kind: kind, sessionID: sid)
            restoreSavedMetrics(sessionID: sid)
            if kind == .agy, let saved = Self.savedAgyChoice(session: sid) {
                modelOverride = saved.model
                effortOverride = saved.effort
            }
            if let summary = AgentHub.shared.cachedSessions(hostID: connection.target.hostID, kind: kind).first(where: { $0.id == sid }),
               let cached = AgentHub.shared.transcript(for: summary), !cached.isEmpty {
                items = cached
            } else {
                needsHistoryBackfill = true
            }
        } else {
            needsHistoryBackfill = true
        }
        AgentHub.shared.loadCommandsIfNeeded(for: self)
        if kind == .agy {
            Task { [weak self] in
                guard let self else { return }
                let hub = AgentHub.shared
                if hub.cachedAgyModels(hostID: target.hostID).isEmpty || hub.agyDefaultModel[target.hostID] == nil {
                    await kind.driver.loadModels(for: self, hub: hub)
                }
                await AgentUsageStore.shared.load(for: self, force: false)
            }
        }
        #if os(iOS)
        AgentLiveActivities.shared.watch(self)
        #endif
        followAttached(active)
        if needsHistoryBackfill, sessionID != nil {
            backfillHistoryIfNeeded()
        }
    }

    /// 接管同一个对话会话的新 run（通常是 App 重启后旧窗口还开着、又连上了同一 session）。
    /// 复用这个窗口而不是再开一个：历史留着，之后的消息写进同一根输入管道。
    func join(active: ActiveRun) {
        if let sid = active.sessionID, !sid.isEmpty { sessionID = sid }
        if !active.title.isEmpty, items.isEmpty, attachedTitle == nil { attachedTitle = active.title }
        let alreadyFollowing = (attachedRunDir.map(ActiveRun.normalizedRunID) == active.runID
            || runDir.map(ActiveRun.normalizedRunID) == active.runID)
        guard !(alreadyFollowing && (isRunning || runTask != nil)) else { return }
        runTask?.cancel()
        windingDown = false
        windDowns += 1
        attachedRunDir = active.runDir
        stoppedByUser = false
        isRunning = true
        lastActivity = .now
        followAttached(active)
    }

    /// The last turn ended because the user pressed stop.
    var wasStoppedByUser: Bool { stoppedByUser }

    /// What the composer offers after "/".
    var commands: [AgentSlashCommand] {
        AgentHub.shared.commands(for: kind, hostID: target.hostID)
    }

    var target: ConnectionTarget { connection.target }

    var title: String {
        for item in items {
            if case .user(let text) = item.kind, !text.hasPrefix("/") { return String(text.prefix(40)) }
        }
        if let attachedTitle, !attachedTitle.isEmpty { return attachedTitle }
        return projectName
    }

    var projectName: String {
        let trimmed = cwd.count > 1 && cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
        if trimmed == "~" || trimmed.isEmpty { return String(localized: "主目录") }
        // 会话记录里 cwd 常是绝对路径：远端家目录（/home/alice、/Users/x）不是项目名。
        if let home = connection.availability?.home, !home.isEmpty {
            let normalized = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
            if trimmed == normalized { return String(localized: "主目录") }
        }
        let parts = trimmed.split(separator: "/")
        if parts.count == 2, parts[0] == "home" || parts[0] == "Users" {
            return String(localized: "主目录")
        }
        let name = (trimmed as NSString).lastPathComponent
        return name.isEmpty ? String(localized: "主目录") : name
    }

    // MARK: Draft persistence

    private static let draftStoreKey = "agent.drafts.v1"

    private static func draftKey(hostID: UUID, kind: AgentKind, sessionID: String) -> String {
        "\(hostID.uuidString):\(kind.rawValue):\(sessionID)"
    }

    private static func loadDraft(hostID: UUID, kind: AgentKind, sessionID: String) -> String {
        guard !sessionID.isEmpty,
              let map = UserDefaults.standard.dictionary(forKey: draftStoreKey) as? [String: String] else {
            return ""
        }
        return map[draftKey(hostID: hostID, kind: kind, sessionID: sessionID)] ?? ""
    }

    private static func storeDraft(_ text: String, hostID: UUID, kind: AgentKind, sessionID: String) {
        guard !sessionID.isEmpty else { return }
        let key = draftKey(hostID: hostID, kind: kind, sessionID: sessionID)
        var map = (UserDefaults.standard.dictionary(forKey: draftStoreKey) as? [String: String]) ?? [:]
        if text.isEmpty {
            guard map.removeValue(forKey: key) != nil else { return }
        } else {
            map[key] = text
            if map.count > 50 {
                // 防止草稿字典无限增长：超限时清理多余条目（保留当前这条）。
                for k in map.keys where k != key {
                    map.removeValue(forKey: k)
                    if map.count <= 50 { break }
                }
            }
        }
        UserDefaults.standard.set(map, forKey: draftStoreKey)
    }

    private func saveDraft() {
        guard let sid = sessionID, !sid.isEmpty else { return }
        Self.storeDraft(draft, hostID: target.hostID, kind: kind, sessionID: sid)
    }

    // MARK: Sending

    func send(_ text: String, attachments: [Attachment] = []) {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || !attachments.isEmpty else { return }
        guard !isRunning || !prompt.hasPrefix("/") else { return }
        suggestion = nil
        if windingDown, kind.acceptsMidTurnInput, attachments.isEmpty, !prompt.hasPrefix("/"), !inputClosed {
            if !prompt.isEmpty { items.append(AgentItem(id: UUID().uuidString, kind: .user(prompt))) }
            windingDown = false
            windDowns += 1
            isRunning = true
            agentIdle = false
            #if os(iOS)
            BackgroundKeeper.shared.evaluate()
            #endif
            steer(prompt)
            return
        }
        if windingDown || (!isRunning && runTask != nil) {
            // 旧进程还在收尾（如带附件不能走 stdin 管道，或刚取消但尚未退出）：排队等其退出后再启新轮，
            // 不在这里提前写入 items，避免旧进程结束自动发送 queuedFollowUps 时重复气泡或并发双开。
            queuedFollowUps.append(QueuedFollowUp(text: prompt, attachments: attachments))
            isRunning = true
            finishWindDown()
            return
        }
        if isRunning {
            if kind.acceptsMidTurnInput, acceptsInput, attachments.isEmpty {
                if !prompt.isEmpty { items.append(AgentItem(id: UUID().uuidString, kind: .user(prompt))) }
                if shouldInterrupt(prompt) {
                    interruptAndSteerClaude(prompt)
                } else {
                    steer(prompt)
                }
            } else {
                // One-shot CLIs (Freehand, Pi, Dsh) or turns with attachments queue above the
                // composer so messages don't interleave with the still-streaming output.
                queuedFollowUps.append(QueuedFollowUp(text: prompt, attachments: attachments))
            }
            return
        }
        if !attachments.isEmpty { items.append(AgentItem(id: UUID().uuidString, kind: .attachments(attachments))) }
        if !prompt.isEmpty { items.append(AgentItem(id: UUID().uuidString, kind: .user(prompt))) }
        if attachments.isEmpty, prompt.hasPrefix("/"), handleCommand(prompt) { return }
        start(prompt, attachments: attachments)
    }

    /// Removes a queued follow-up so the user can edit or discard it.
    func unqueueFollowUp(_ id: UUID) -> QueuedFollowUp? {
        guard let index = queuedFollowUps.firstIndex(where: { $0.id == id }) else { return nil }
        return queuedFollowUps.remove(at: index)
    }

    /// Stops the current one-shot turn and immediately runs the queued follow-up(s) via `--resume`.
    func interruptAndSendQueued() {
        guard isRunning, !queuedFollowUps.isEmpty, !isInterruptingForFollowUp else { return }
        isInterruptingForFollowUp = true
        stop(forFollowUp: true)
    }

    /// Sends any queued follow-ups now (used when the previous turn was stopped or failed).
    func sendQueuedNow() {
        guard !isRunning, !queuedFollowUps.isEmpty else { return }
        let queued = queuedFollowUps
        queuedFollowUps = []
        let combinedText = queued.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let combinedAttachments = queued.flatMap(\.attachments)
        send(combinedText, attachments: combinedAttachments)
    }

    /// Sends an interrupt control request followed by the new user prompt in a single ordered pipe write.
    private func interruptAndSteerClaude(_ text: String) {
        lastActivity = .now
        items.append(AgentItem(id: UUID().uuidString, kind: .notice(String(localized: "已打断当前回合，按新指令继续"), isError: false)))
        let id = "interrupt-\(UUID().uuidString)"
        let interruptLine = #"{"type":"control_request","request_id":"\#(id)","request":{"subtype":"interrupt","cancel_queued":false}}"#
        let messageLine = AgentAttachmentPrompt.claudeMessage(text)
        unreadSteers.append(text)
        writeInput([interruptLine, messageLine]) { [weak self] in
            guard let self, let index = unreadSteers.firstIndex(of: text) else { return }
            unreadSteers.remove(at: index)
            closeInputIfDone(claudeQueued: 0)
        }
    }

    // MARK: Mid-turn input

    /// 只有明确要求停止/纠正时才打断；问句和补充信息都留到回合边界，不杀长任务。
    private func shouldInterrupt(_ text: String) -> Bool {
        guard kind == .claude, isRunning, acceptsInput, !windingDown else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasSuffix("?") || trimmed.hasSuffix("？") { return false }
        let passive = ["顺便", "补充", "另外", "还有", "再加", "进展", "状态", "怎么样", "到哪了", "做完没",
                       "好了吗", "btw", "also"]
        if passive.contains(where: { trimmed.localizedCaseInsensitiveContains($0) }) { return false }
        let stops = ["停一下", "停下", "停止", "别用", "别动", "不要", "取消", "打断", "错了", "不对",
                     "先不", "等一下", "改成", "换成", "重新", "stop", "wait", "cancel", "hold on", "instead"]
        return stops.contains { trimmed.localizedCaseInsensitiveContains($0) }
    }

    /// A message for the agent while it works.
    private func steer(_ text: String) {
        lastActivity = .now
        if let codexSession {
            codexSession.add(CodexAppServerSession.Input(text: text))
            writeInput(codexSession.drainOutbox())
        } else if let agySession {
            agySession.add(AgyAcpSession.Input(text: text), model: modelOverride, effort: effortOverride)
            writeInput(agySession.drainOutbox())
        } else if kind == .freehand {
            let payload: [String: String] = ["type": "steer", "text": text]
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let line = String(data: data, encoding: .utf8) else { return }
            writeInput([line]) { [weak self] in
                guard let self, isRunning else { return }
                queuedFollowUps.append(QueuedFollowUp(text: text, attachments: []))
            }
        } else if kind == .claude {
            unreadSteers.append(text)
            writeInput([AgentAttachmentPrompt.claudeMessage(text)]) { [weak self] in
                guard let self, let index = unreadSteers.firstIndex(of: text) else { return }
                unreadSteers.remove(at: index)
                closeInputIfDone(claudeQueued: 0)
            }
        }
    }

    func writeInput(_ lines: [String], onFailure: (@MainActor () -> Void)? = nil) {
        guard !lines.isEmpty else { return }
        guard let pipe = inputPipe, let pid, !inputClosed else {
            onFailure?()
            return
        }
        let dir = runDir
        let payloadData = Data(lines.map { $0 + "\n" }.joined().utf8)
        let previous = inputWrites
        inputWrites = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let output: String?
            if payloadData.count > 48_000, let dir {
                let name = "in-\(UUID().uuidString.prefix(8).lowercased()).jsonl"
                let sftpPath = (dir.hasPrefix("~/") ? String(dir.dropFirst(2)) : dir) + "/" + name
                let shellPath = dir + "/" + name
                if (try? await connection.put(payloadData, at: sftpPath)) != nil {
                    output = try? await connection.capture(AgentScripts.injectFile(shellPath, pipe: pipe, pid: pid), timeout: 45)
                } else {
                    output = nil
                }
            } else {
                output = try? await connection.capture(AgentScripts.inject(lines, pipe: pipe, pid: pid), timeout: 30)
            }
            guard output?.contains("@@SENT") != true else { return }
            onFailure?()
            if isRunning, onFailure != nil {
                notice(String(localized: "消息没有送到 \(kind.label)，它可能已经结束了这一轮。"))
            }
        }
    }

    /// Lets the agent exit once nothing more is coming: after its last turn, with no
    /// message of ours still unread.
    func closeInputIfDone(claudeQueued: Int) {
        guard inputPipe != nil, !inputClosed, inputHolder != nil else { return }
        if let codexSession {
            guard codexSession.isIdle else { return }
        } else if let agySession {
            guard agySession.isIdle else { return }
        } else {
            guard agentIdle, unreadSteers.isEmpty, claudeQueued == 0 else { return }
            if suggestionsWanted, !windingDown, queuedFollowUps.isEmpty {
                windingDown = true
                isRunning = false
                windDowns += 1
                let windDown = windDowns
                Task { [weak self] in
                    try? await Task.sleep(for: Self.suggestionWait)
                    guard let self, windDowns == windDown else { return }
                    finishWindDown()
                }
                return
            }
        }
        closeInput()
    }

    /// Lets a winding-down Claude exit now (its suggestion came, or something needs a fresh run).
    func finishWindDown() {
        guard windingDown else { return }
        windingDown = false
        closeInput()
    }

    private var suggestionsWanted: Bool {
        kind == .claude && Self.promptSuggestionsEnabled && !AgentConversation.lacksPromptSuggestions(target.hostID)
            && items.filter({ if case .text = $0.kind { true } else if case .tool = $0.kind { true } else { false } }).count >= 2
    }

    private func closeInput() {
        guard inputPipe != nil, !inputClosed, let holder = inputHolder else { return }
        inputClosed = true
        acceptsInput = false
        let previous = inputWrites
        Task { [weak self] in
            await previous?.value
            _ = try? await self?.connection.capture(AgentScripts.closeInput(holder: holder), timeout: 15)
        }
    }

    // MARK: @ completion

    @ObservationIgnored private var fileIndex: (cwd: String, files: [String], fetched: Date)?
    @ObservationIgnored private var fileIndexTask: Task<[String], Never>?

    func projectFiles() async -> [String] {
        if let fileIndex, fileIndex.cwd == cwd, Date.now.timeIntervalSince(fileIndex.fetched) < 60 { return fileIndex.files }
        if let fileIndexTask { return await fileIndexTask.value }
        let cwd = cwd
        let task = Task { (try? await connection.projectFiles(in: cwd)) ?? [] }
        fileIndexTask = task
        let files = await task.value
        fileIndexTask = nil
        fileIndex = (cwd, files, .now)
        return files
    }

    // MARK: Decisions

    func answer(_ decision: AgentDecision, with answer: AgentDecisionAnswer) {
        let wasPending = decisions.contains { $0.id == decision.id }
        decisions.removeAll { $0.id == decision.id }
        #if os(iOS)
        AgentNotifier.resolved(decision.id)
        #endif
        lastActivity = .now
        var addedTool: String?
        var priorMode: AgentMode?
        if case .approval(let approval) = decision.kind {
            if case .allow(true) = answer, let tool = approval.toolName, !allowedTools.contains(tool) {
                allowedTools.append(tool)
                addedTool = tool
            }
            if approval.isPlan, case .allow = answer, mode == .claudePlan {
                priorMode = mode
                mode = .claudeDefault
            }
        }
        respond(to: decision, with: answer) { [weak self] in
            guard let self else { return }
            if let addedTool { self.allowedTools.removeAll { $0 == addedTool } }
            if let priorMode { self.mode = priorMode }
            if wasPending, !self.decisions.contains(where: { $0.id == decision.id }) {
                self.decisions.insert(decision, at: 0)
                #if os(iOS)
                AgentNotifier.decision(decision, conversation: self)
                #endif
            }
            self.items.append(AgentItem(id: "decision-failed-\(decision.id)",
                                        kind: .notice(String(localized: "权限回复没有送到 \(self.kind.label)，请重试。"), isError: true)))
        }
    }

    func respond(to decision: AgentDecision, with answer: AgentDecisionAnswer,
                 onFailure: (@MainActor () -> Void)? = nil) {
        let lines: [String]
        if let codexSession {
            codexSession.answer(decision, with: answer)
            lines = codexSession.drainOutbox()
        } else if let agySession {
            agySession.answer(decision, with: answer)
            lines = agySession.drainOutbox()
        } else if kind == .claude {
            lines = [ClaudeStreamParser.reply(to: decision, with: answer)]
        } else {
            onFailure?()
            return
        }
        guard !lines.isEmpty else {
            onFailure?()
            return
        }
        writeInput(lines, onFailure: onFailure)
    }

    // MARK: Model & effort preferences

    func chooseModel(_ id: String?) {
        choose(model: id, effort: effortOverride)
    }

    func chooseEffort(_ effort: String?) {
        choose(model: modelOverride, effort: effort)
    }

    /// Sets both at once; nil goes back to the computer's default. Says so in one line.
    func choose(model: String?, effort: String?) {
        let model = model?.trimmingCharacters(in: .whitespaces)
        modelOverride = model?.isEmpty == true ? nil : model
        effortOverride = effort
        if kind == .agy, let id = modelOverride,
           let option = AgentHub.shared.cachedAgyModels(hostID: target.hostID).first(where: { $0.id == id }),
           let level = effortOverride, !option.efforts.contains(level) {
            effortOverride = option.supportsEffort ? option.efforts.last : nil
        }
        // 切回默认时清掉上一轮残留的 runtime model 字符串，避免输入框继续显示旧档位（如 Neon · 高）。
        if modelOverride == nil && effortOverride == nil {
            self.model = nil
        }
        if let modelOverride { AgentHub.shared.rememberModel(modelOverride, kind: kind, hostID: target.hostID) }
        saveAgyChoice()
        notice(String(localized: "之后的回复使用：\(modelSummary)"))
    }

    private static func agyChoiceKey(_ session: String) -> String { "agent.agyChoice.\(session)" }

    private static func savedAgyChoice(session: String) -> (model: String?, effort: String?)? {
        guard let list = UserDefaults.standard.stringArray(forKey: agyChoiceKey(session)), list.count == 2 else { return nil }
        return (list[0].isEmpty ? nil : list[0], list[1].isEmpty ? nil : list[1])
    }

    func saveAgyChoice() {
        guard kind == .agy, let sid = sessionID, !sid.isEmpty else { return }
        if modelOverride == nil && effortOverride == nil {
            UserDefaults.standard.removeObject(forKey: Self.agyChoiceKey(sid))
        } else {
            UserDefaults.standard.set([modelOverride ?? "", effortOverride ?? ""], forKey: Self.agyChoiceKey(sid))
        }
    }

    /// e.g. "sonnet · 思考强度 高".
    var modelSummary: String {
        let name: String = {
            guard let id = modelOverride else { return String(localized: "默认模型") }
            if kind == .agy, let matched = AgentHub.shared.cachedAgyModels(hostID: target.hostID).first(where: { $0.id == id }) {
                return matched.title
            }
            return id
        }()
        guard let effortOverride else { return name }
        return String(localized: "\(name) · 思考强度 \(AgentModels.effortLabel(effortOverride))")
    }

    /// Compact label shown in the top toolbar pill (e.g. `Neon · 高`).
    var shortModelLabel: String {
        let driver = kind.driver
        let hub = AgentHub.shared
        let options = driver.modelOptions(hub: hub, hostID: target.hostID)
        let defaultModel = driver.defaultModel(hub: hub, hostID: target.hostID)
        let defaultEffort = driver.defaultEffort(hub: hub, hostID: target.hostID)
        let activeModel = modelOverride ?? model ?? defaultModel
        let activeEffort = effortOverride ?? (modelOverride == nil ? defaultEffort : nil)
        return AgentModels.shortLabel(model: activeModel, effort: activeEffort, kind: kind, options: options)
    }

    // MARK: Actions

    /// Allows what the last turn was refused and asks the agent to carry on.
    func allowDeniedAndContinue() {
        guard !deniedTools.isEmpty, !isRunning else { return }
        for tool in deniedTools where !allowedTools.contains(tool) { allowedTools.append(tool) }
        let names = deniedTools.joined(separator: "、")
        deniedTools = []
        items.append(AgentItem(id: UUID().uuidString, kind: .notice(String(localized: "已允许 \(names)"), isError: false)))
        start(String(localized: "我已经允许你使用 \(names)，请继续刚才的任务。"))
    }

    func retry() {
        guard let prompt = lastFailedPrompt, !isRunning else { return }
        start(prompt, attachments: lastFailedAttachments)
    }

    func stop(forFollowUp: Bool = false) {
        stoppedByUser = true
        if !forFollowUp { isInterruptingForFollowUp = false }
        if let agySession {
            agySession.cancel()
            writeInput(agySession.drainOutbox())
        }
        let pid = pid
        let runDir = runDir
        runTask?.cancel()
        // Joined another device's run: this only stops reading, the run goes on.
        guard let pid, attachedRunDir == nil else { return }
        stopTask = Task { [weak self] in
            _ = try? await self?.connection.capture(AgentScripts.stop(pid: pid, runDir: runDir), timeout: 12)
        }
    }

    /// Follows a joined run. The session id and everything said so far arrive from its log,
    /// so nothing is fetched here; the input pipe is shared, and this device never closes it.
    private func followAttached(_ active: ActiveRun) {
        runDir = active.runDir
        inputPipe = active.runDir + "/in"
        inputHolder = nil
        inputClosed = false
        acceptsInput = false
        unreadSteers = []
        agentIdle = false
        let linkID = active.runDir + "-link"
        runGeneration &+= 1
        let generation = runGeneration
        runTask = Task { [weak self] in
            guard let self else { return }
            var parser = AgentScripts.parser(for: kind)
            var offset = 0
            var failure: String?
            var finished = false
            var exited = false
            var rawTail: [String] = []
            var droppedAt: Date?
            var attempts = 0
            var script = AgentScripts.attach(runDir: active.runDir, offset: 0, removeOnExit: false)
            reattach: while true {
                do {
                    try await connection.stream(script, stallTimeout: .seconds(25)) { [weak self] line, bytes in
                        guard let self else { return }
                        if droppedAt != nil {
                            droppedAt = nil
                            attempts = 0
                            items.removeAll { $0.id == linkID }
                        }
                        if line.hasPrefix("@@") {
                            if line.hasPrefix("@@PID "), let pid = Int32(line.dropFirst(6)) {
                                self.pid = pid
                            }
                            if line.hasPrefix("@@EXIT") {
                                exited = true
                                for update in parser.finish() {
                                    if case .finished(_, let error) = update { finished = true; failure = error }
                                    self.apply(update)
                                }
                            }
                            if line.hasPrefix("@@NORUN") { exited = true }
                            if line.hasPrefix("@@INPUT "), let holder = Int32(line.dropFirst(8)) {
                                inputHolder = holder
                                acceptsInput = kind.acceptsMidTurnInput && !inputClosed
                            }
                            if line.hasPrefix("@@ERROR ") {
                                failure = String(line.dropFirst(8))
                                exited = true
                            }
                            return
                        }
                        offset += bytes
                        let updates = parser.consume(line)
                        if updates.isEmpty, !line.hasPrefix("{") {
                            let trimmed = line.trimmingCharacters(in: .whitespaces)
                            if !trimmed.isEmpty { rawTail = Array((rawTail + [trimmed]).suffix(12)) }
                        }
                        for update in updates {
                            if case .finished(_, let error) = update {
                                finished = true
                                agentIdle = true
                                failure = error
                            }
                            if case .pickedUp(let text) = update {
                                agentIdle = false
                                let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                if let index = unreadSteers.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == normalized }) {
                                    unreadSteers.remove(at: index)
                                }
                            }
                            self.apply(update)
                        }
                    }
                } catch is CancellationError {
                    break
                } catch let error as TransportError {
                    switch error {
                    case .connectionLost: break
                    default: break reattach
                    }
                } catch {
                }
                if exited || stoppedByUser || Task.isCancelled { break }
                let since = droppedAt ?? .now
                droppedAt = since
                if Date.now.timeIntervalSince(since) > 15 * 60 {
                    failure = String(localized: "连接断开超过 15 分钟，不再重连。这一轮可能还在电脑上运行，稍后重新打开这个对话可以看到结果。")
                    break
                }
                if !items.contains(where: { $0.id == linkID }) {
                    items.append(AgentItem(id: linkID, kind: .notice(String(localized: "连接断开，正在重连…（这一轮在电脑上继续运行）"), isError: false)))
                }
                attempts += 1
                try? await Task.sleep(for: .seconds(min(2 * attempts, 15)))
                if Task.isCancelled { break }
                script = AgentScripts.attach(runDir: active.runDir, offset: offset, removeOnExit: false)
            }
            items.removeAll { $0.id == linkID }
            guard runGeneration == generation else { return }
            if !exited, !finished, failure == nil, !stoppedByUser, !rawTail.isEmpty {
                failure = rawTail.joined(separator: "\n")
            }
            decisions = []
            #if os(iOS)
            AgentNotifier.refreshBadge()
            #endif
            resetInput()
            attachedRunDir = nil
            pid = nil
            isRunning = false
            lastActivity = .now
            runTask = nil
            if needsHistoryBackfill, sessionID != nil {
                backfillHistoryIfNeeded()
            }
            #if os(iOS)
            if !stoppedByUser {
                AgentNotifier.finished(self, failure: failure)
            }
            #endif
            if stoppedByUser {
                items.append(AgentItem(id: UUID().uuidString, kind: .notice(String(localized: "已停止接收这个会话（对话仍在电脑上运行）"), isError: false)))
            } else if let failure {
                items.append(AgentItem(id: UUID().uuidString, kind: .notice(Self.explain(failure, kind: kind), isError: true)))
            }
            if !queuedFollowUps.isEmpty, !stoppedByUser, failure == nil {
                let queued = queuedFollowUps
                queuedFollowUps = []
                let combinedText = queued.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
                let combinedAttachments = queued.flatMap(\.attachments)
                if !combinedAttachments.isEmpty {
                    items.append(AgentItem(id: UUID().uuidString, kind: .attachments(combinedAttachments)))
                }
                if !combinedText.isEmpty {
                    items.append(AgentItem(id: UUID().uuidString, kind: .user(combinedText)))
                }
                start(combinedText, attachments: combinedAttachments)
            }
        }
    }

    // MARK: Preferences

    static let promptSuggestionsKey = "agent.promptSuggestions"
    static var promptSuggestionsEnabled: Bool { UserDefaults.standard.object(forKey: promptSuggestionsKey) as? Bool ?? true }

    static func lacksPromptSuggestions(_ hostID: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: "agent.noPromptSuggestions." + hostID.uuidString)
    }

    static func setLacksPromptSuggestions(_ hostID: UUID) {
        UserDefaults.standard.set(true, forKey: "agent.noPromptSuggestions." + hostID.uuidString)
    }

    static func savedMode(for kind: AgentKind) -> AgentMode {
        guard let saved = UserDefaults.standard.string(forKey: "agent.mode.\(kind.rawValue)").flatMap(AgentMode.init(rawValue:)) else {
            return kind.defaultMode
        }
        if AgentMode.modes(for: kind).contains(saved) { return saved }
        if kind == .agy, saved == .claudeBypass { return .agyBypass }
        return kind.defaultMode
    }

    static func saveMode(_ mode: AgentMode, for kind: AgentKind) {
        UserDefaults.standard.set(mode.rawValue, forKey: "agent.mode.\(kind.rawValue)")
    }
}

/// Persisted per-session context fill and throughput metrics for remote coding agents
/// (AGY, Claude Code, Codex, Freehand…), kept across app restarts.
struct SavedAgentMetrics: Codable, Equatable {
    var usedTokens: Int
    var limitTokens: Int
    var tps: Double?
    var tpsSum: Double
    var tpsSamples: Int
    var ttftSeconds: Double?
    var cacheReadTokens: Int
    var totalInputTokens: Int
    var outputTokens: Int
    var turns: Int
    var model: String?
    var updatedAt: Date
}

@MainActor
enum AgentSessionMetricsStore {
    private static let maxEntries = 200
    private static var cache: [String: SavedAgentMetrics]?

    private static var file: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("AgentSessionMetrics.json")
    }

    private static func key(hostID: UUID, kind: AgentKind, sessionID: String) -> String {
        "\(hostID.uuidString)|\(kind.rawValue)|\(sessionID)"
    }

    private static func ensureLoaded() -> [String: SavedAgentMetrics] {
        if let cache { return cache }
        let loaded = (try? Data(contentsOf: file)).flatMap {
            try? JSONDecoder().decode([String: SavedAgentMetrics].self, from: $0)
        } ?? [:]
        cache = loaded
        return loaded
    }

    static func load(hostID: UUID, kind: AgentKind, sessionID: String) -> SavedAgentMetrics? {
        ensureLoaded()[key(hostID: hostID, kind: kind, sessionID: sessionID)]
    }

    static func save(hostID: UUID, kind: AgentKind, sessionID: String, record: SavedAgentMetrics) {
        var dict = ensureLoaded()
        dict[key(hostID: hostID, kind: kind, sessionID: sessionID)] = record
        if dict.count > maxEntries {
            let trimmed = dict.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(maxEntries)
            dict = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        cache = dict
        if let data = try? JSONEncoder().encode(dict) {
            try? data.write(to: file, options: .atomic)
        }
    }
}
