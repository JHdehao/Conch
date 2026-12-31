import Foundation

/// `QueuedFollowUp` and `conflictPendingPrompt` only carry text/attachments, so keep
/// a queued `/review` or `/compact` action here until the turn it belongs to starts.
@MainActor
private enum PendingFollowUpActions {
    static var queued: [UUID: CodexAppServerSession.Input.Action] = [:]
    static var conflict: [UUID: CodexAppServerSession.Input.Action] = [:]
}

extension AgentConversation {
    // MARK: Run loop & SSH reattach state machine

    /// `action` is Codex's: a message, /review or /compact.
    func start(_ prompt: String, attachments: [Attachment] = [], action: CodexAppServerSession.Input.Action = .message, forceTakeover: Bool = false) {
        if windingDown || runTask != nil {
            // The last turn's process is still up: queue and start once it has exited
            // so the same session never spawns two overlapping processes.
            let followUp = QueuedFollowUp(text: prompt, attachments: attachments)
            if case .message = action {
            } else {
                PendingFollowUpActions.queued[followUp.id] = action
            }
            queuedFollowUps.append(followUp)
            isRunning = true
            finishWindDown()
            return
        }
        conflictMessage = nil
        conflictPendingPrompt = nil
        conflictPendingAttachments = []
        PendingFollowUpActions.conflict[self.id] = nil
        isRunning = true
        #if os(iOS)
        // Start location keep-alive immediately while still in the foreground (don't wait for the 5 s timer).
        BackgroundKeeper.shared.evaluate()
        #endif
        deniedTools = []
        lastFailedPrompt = nil
        lastFailedAttachments = []
        stoppedByUser = false
        attachedRunDir = nil
        pid = nil
        lastActivity = .now
        AgentConversation.saveMode(mode, for: kind)

        suggestion = nil
        var run = AgentScripts.Run(kind: kind, cwd: cwd, prompt: prompt, sessionID: sessionID, mode: mode,
                                   allowedTools: kind == .claude ? allowedTools : [], model: modelOverride, effort: effortOverride,
                                   forceTakeover: forceTakeover)
        run.promptSuggestions = kind == .claude && Self.promptSuggestionsEnabled && !Self.lacksPromptSuggestions(target.hostID)
        runGeneration &+= 1
        let generation = runGeneration
        runTask = Task { [weak self] in
            guard let self else { return }
            var attachments = attachments
            var agyImages: [(mimeType: String, base64: String)] = []
            if !attachments.isEmpty {
                do {
                    preparing = String(localized: "正在上传 \(attachments.count) 个附件…")
                    try await prepare(&run, attachments: &attachments, agyImages: &agyImages)
                    preparing = nil
                } catch {
                    preparing = nil
                    if !(error is CancellationError) {
                        items.append(AgentItem(id: UUID().uuidString, kind: .notice(String(localized: "附件上传失败：\(TerminalSession.describe(error))"), isError: true)))
                        lastFailedPrompt = prompt
                        lastFailedAttachments = attachments
                    }
                    if runGeneration == generation {
                        isRunning = false
                        runTask = nil
                    }
                    return
                }
            }
            if kind == .codex {
                run.opening = CodexAppServerSession.opening(run)
                // 新会话的第一条消息带上 Conch 客户端能力说明（续接的会话已经带过）。
                let first = run.sessionID == nil || run.sessionID?.isEmpty == true
                codexSession = CodexAppServerSession(first: CodexAppServerSession.Input(text: first ? AgentScripts.clientPreamble(run.prompt) : run.prompt, imagePaths: run.imagePaths, action: action),
                                                     effort: run.effort, plan: run.mode == .codexPlan)
            } else if kind == .agy {
                if let home = connection.availability?.home, !home.isEmpty {
                    if run.cwd == "~" { run.cwd = home }
                    else if run.cwd.hasPrefix("~/") { run.cwd = home + String(run.cwd.dropFirst()) }
                }
                run.opening = AgyAcpSession.opening(run)
                let first = run.sessionID == nil || run.sessionID?.isEmpty == true
                let hub = AgentHub.shared
                let desiredModel = run.model ?? hub.cachedAgyDefaultModel(hostID: target.hostID)
                let desiredEffort = run.effort ?? hub.cachedAgyDefaultEffort(hostID: target.hostID)
                agySession = AgyAcpSession(first: AgyAcpSession.Input(text: first ? AgentScripts.clientPreamble(run.prompt) : run.prompt, images: agyImages),
                                           model: desiredModel, effort: desiredEffort, mode: run.mode)
            } else if run.messageFile == nil, run.kind == .claude {
                run.opening = [AgentAttachmentPrompt.claudeMessage(run.prompt)]
            }
            inputPipe = run.inputPipe
            runDir = run.runDir
            inputHolder = nil
            inputClosed = false
            unreadSteers = []
            agentIdle = false
            var parser: any AgentLineParser = AgentScripts.parser(for: run.kind)
            var finished = false
            var failure: String?
            var conflict: String?
            var rawTail: [String] = []
            var missing = false
            /// @@EXIT (or the run is gone): nothing more will come.
            var exited = false
            var runGone = false
            var launched = false
            /// Bytes of the run's log read so far: where a reattach picks up.
            var offset = 0
            var droppedAt: Date?
            var lastError: Error?
            var attempts = 0
            var script = AgentScripts.run(run)
            let linkID = run.runDir + "-link"

            // The agent runs detached on the computer. When the connection drops (weak
            // signal, the app in the background, a network change) the turn goes on there;
            // Conch reconnects and reads the log on from `offset`.
            reattach: while true {
                do {
                    // The run script sends a heartbeat every ~10 s, so 25 s of nothing is a stalled link.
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
                                launched = true
                            }
                            if line.hasPrefix("@@EXIT") {
                                exited = true
                                for update in parser.finish() {
                                    if case .finished(_, let error) = update { finished = true; failure = error }
                                    self.apply(update)
                                }
                            }
                            if line.hasPrefix("@@NORUN") {
                                exited = true
                                runGone = true
                            }
                            if line.hasPrefix("@@INPUT "), let holder = Int32(line.dropFirst(8)) {
                                inputHolder = holder
                                acceptsInput = kind.acceptsMidTurnInput && !inputClosed
                            }
                            if line.hasPrefix("@@MISSING") {
                                missing = true
                                exited = true
                            }
                            if line.hasPrefix("@@ERROR ") {
                                failure = String(line.dropFirst(8))
                                exited = true
                            }
                            if line.hasPrefix("@@CONFLICT ") {
                                conflict = String(line.dropFirst(11))
                                exited = true
                            }
                            return
                        }
                        offset += bytes
                        let updates: [AgentUpdate]
                        if let session = codexSession {
                            updates = session.consume(line)
                            writeInput(session.drainOutbox())
                        } else if let session = agySession {
                            updates = session.consume(line)
                            writeInput(session.drainOutbox())
                        } else {
                            updates = parser.consume(line)
                        }
                        if updates.isEmpty, !line.hasPrefix("{") {
                            // Non-JSON output is usually an error from the CLI or the shell.
                            let trimmed = line.trimmingCharacters(in: .whitespaces)
                            if !trimmed.isEmpty { rawTail = Array((rawTail + [trimmed]).suffix(12)) }
                        }
                        var turnEnded = false
                        for update in updates {
                            switch update {
                            case .finished(_, let error):
                                finished = true
                                turnEnded = true
                                agentIdle = true
                                // A later turn (started by a message sent mid-run) can recover.
                                failure = error
                            case .pickedUp(let text):
                                agentIdle = false
                                if windingDown {
                                    windingDown = false
                                    windDowns += 1
                                    isRunning = true
                                }
                                let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                if let index = unreadSteers.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == normalized }) {
                                    unreadSteers.remove(at: index)
                                }
                            case .upsert, .decision:
                                // Background task notification woke Claude up for another turn after
                                // an earlier `result`: cancel wind-down and return to running state.
                                if agentIdle || windingDown {
                                    agentIdle = false
                                    if windingDown {
                                        windingDown = false
                                        windDowns += 1
                                        isRunning = true
                                    }
                                }
                            default:
                                break
                            }
                            self.apply(update)
                        }
                        if turnEnded || codexSession != nil || agySession != nil { closeInputIfDone(claudeQueued: parser.queuedTurns) }
                    }
                } catch is CancellationError {
                    break
                } catch let error as TransportError {
                    lastError = error
                    switch error {
                    case .connectionLost: break
                    // Retrying can't fix these.
                    default: break reattach
                    }
                } catch {
                    lastError = error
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
                script = AgentScripts.attach(runDir: run.runDir, offset: offset)
            }
            items.removeAll { $0.id == linkID }
            // A newer task (e.g. joining another active run) took over this conversation.
            guard runGeneration == generation else { return }
            if runGone, !finished, failure == nil, !stoppedByUser {
                failure = launched
                    ? String(localized: "这一轮已经结束，但结果没有收全。重新打开这个对话可以看到完整记录。")
                    : lastError.map(TerminalSession.describe) ?? String(localized: "没能在电脑上启动 \(kind.label)。")
            } else if !exited, !finished, failure == nil, !stoppedByUser, let lastError {
                failure = TerminalSession.describe(lastError)
            }

            let followUpInterrupt = isInterruptingForFollowUp
            isInterruptingForFollowUp = false

            if let conflict {
                // 撤掉刚才预追加的用户气泡（若在末尾），避免重复显示，等待用户决定是否强接。
                if case .user(let lastText)? = items.last?.kind, lastText == prompt {
                    items.removeLast()
                }
                conflictMessage = conflict
                conflictPendingPrompt = prompt
                conflictPendingAttachments = attachments
                if case .message = action {
                } else {
                    PendingFollowUpActions.conflict[self.id] = action
                }
                windingDown = false
                decisions = []
                resetInput()
                pid = nil
                isRunning = false
                runTask = nil
                Task { [weak self] in
                    await self?.syncHistoryNow(skipSessionListRefresh: true)
                }
                return
            }

            if stoppedByUser {
                let message = followUpInterrupt
                    ? String(localized: "已打断当前回合，按新指令继续")
                    : String(localized: "已停止")
                items.append(AgentItem(id: UUID().uuidString, kind: .notice(message, isError: false)))
            } else if missing {
                failure = String(localized: "这台机器上找不到 \(kind.command) 命令。请先安装：\(kind.installHint)")
            } else if !finished, failure == nil {
                if !rawTail.isEmpty {
                    failure = rawTail.joined(separator: "\n")
                } else if case .notice(let text, _)? = items.last?.kind {
                    // Codex's last status line (e.g. a network error) explains the exit.
                    items.removeLast()
                    failure = text
                } else {
                    failure = String(localized: "\(kind.label) 意外退出了。")
                }
            }
            windingDown = false
            if let text = failure, run.promptSuggestions, text.contains("prompt-suggestions"), !finished {
                // An older Claude Code that doesn't know the flag: remember, and run the turn again without it.
                Self.setLacksPromptSuggestions(target.hostID)
                resetInput()
                pid = nil
                isRunning = false
                runTask = nil
                start(prompt, attachments: attachments)
                return
            }
            if let failure, !stoppedByUser {
                items.removeAll { $0.id == "claude-live" }
                items.append(AgentItem(id: UUID().uuidString, kind: .notice(Self.explain(failure, kind: kind), isError: true)))
                lastFailedPrompt = prompt
                lastFailedAttachments = attachments
            }
            if !unreadSteers.isEmpty, !stoppedByUser {
                notice(String(localized: "\(unreadSteers.count) 条中途发送的消息 \(kind.label) 没有读到。"))
            }
            decisions = []
            resetInput()
            pid = nil
            isRunning = false
            lastActivity = .now
            runTask = nil
            #if os(iOS)
            if !stoppedByUser {
                AgentNotifier.finished(self, failure: failure)
            }
            #endif
            if !queuedFollowUps.isEmpty {
                if followUpInterrupt || (!stoppedByUser && failure == nil) {
                    if followUpInterrupt, let pendingStop = stopTask {
                        // 等待远端旧进程优雅退出并释放锁，避免新旧回合并发互杀。
                        isRunning = true
                        await pendingStop.value
                        stopTask = nil
                        guard runGeneration == generation else { return }
                        isRunning = false
                    }
                    let queued = queuedFollowUps
                    queuedFollowUps = []
                    let queuedActions = queued.map { PendingFollowUpActions.queued.removeValue(forKey: $0.id) ?? .message }
                    let combinedText = queued.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
                    let combinedAttachments = queued.flatMap(\.attachments)
                    if !combinedAttachments.isEmpty {
                        items.append(AgentItem(id: UUID().uuidString, kind: .attachments(combinedAttachments)))
                    }
                    if !combinedText.isEmpty {
                        items.append(AgentItem(id: UUID().uuidString, kind: .user(combinedText)))
                    }
                    let nextAction: CodexAppServerSession.Input.Action
                    if queued.count == 1 {
                        nextAction = queuedActions[0]
                    } else if let nonMessage = queuedActions.first(where: {
                        if case .message = $0 { return false }
                        return true
                    }) {
                        nextAction = nonMessage
                    } else {
                        nextAction = .message
                    }
                    start(combinedText, attachments: combinedAttachments, action: nextAction)
                } else {
                    notice(String(localized: "排队的消息保留在输入框上方，可点按编辑或重发。"))
                }
            }
        }
    }

    func resetInput() {
        flushPendingStreamUpserts()
        inputPipe = nil
        runDir = nil
        inputHolder = nil
        inputClosed = false
        acceptsInput = false
        unreadSteers = []
        codexSession = nil
        agySession = nil
        inputWrites = nil
    }

    /// Uploads the attachments (once: a retry reuses them) and points the run at
    /// them: the paths listed in the prompt, images natively for each agent.
    func prepare(_ run: inout AgentScripts.Run, attachments: inout [Attachment],
                 agyImages: inout [(mimeType: String, base64: String)]) async throws {
        let folder: String
        if attachments.allSatisfy({ $0.remotePath != nil }), let first = attachments.first?.remotePath {
            folder = (first as NSString).deletingLastPathComponent
        } else {
            (attachments, folder) = try await connection.upload(attachments)
        }
        let images = attachments.filter { $0.category == .image }
        run.prompt = AgentAttachmentPrompt.compose(run.prompt, attachments: attachments)
        // agy 发图片已通过 ACP 原生 base64 image block 传递，不必把临时上传目录塞进 --add-dir 造成多工作区分叉。
        if kind != .agy || images.count < attachments.count {
            run.uploadFolder = folder
        }
        if kind == .codex {
            run.imagePaths = images.compactMap(\.remotePath)
        } else if kind == .claude, !images.isEmpty {
            let file = folder + "/message.jsonl"
            try await connection.put(AgentAttachmentPrompt.claudeMessage(run.prompt, attachments: attachments), at: file)
            run.messageFile = file
        } else if kind == .agy {
            for image in images {
                guard let url = image.localURL, let data = try? Data(contentsOf: url) else { continue }
                agyImages.append((mimeType: image.mediaType, base64: data.base64EncodedString()))
            }
        }
    }

    func apply(_ update: AgentUpdate) {
        switch update {
        case .session(let id, let model, let cwd):
            sessionID = id
            saveAgyChoice()
            if let model { self.model = model }
            if let cwd, !cwd.isEmpty { self.cwd = cwd }
            persistMetrics()
            if needsHistoryBackfill, backfillTask == nil {
                backfillHistoryIfNeeded()
            }
        case .denied(let tools):
            deniedTools = tools
        case .commands(let names, let skills):
            AgentHub.shared.rememberClaudeCommands(names: names, skills: skills, hostID: target.hostID)
        case .context(var usage):
            // Claude only reports its window at the end of a turn; keep the last one known.
            if usage.limit == 0 { usage.limit = contextUsage?.limit ?? 0 }
            if kind == .agy, usage.limit == 0 || usage.limit > Self.agyAutoCompactLimit {
                usage.limit = Self.agyAutoCompactLimit
            }
            if kind == .freehand, usage.limit == 0 {
                usage.limit = AgentHub.shared.freehandContextWindow[target.hostID]
                    ?? ModelContextWindows.inferredWindow(for: model ?? modelOverride ?? "")
                    ?? 0
            }
            if usage.limit == 0 {
                usage.limit = ModelContextWindows.inferredWindow(for: model ?? modelOverride ?? "") ?? 0
            }
            contextUsage = usage
            persistMetrics()
        case .metrics(let turn):
            guard !turn.isEmpty else { return }
            var merged = liveMetrics ?? AgentTurnMetrics()
            if let ttft = turn.ttftSeconds, ttft > 0 { merged.ttftSeconds = ttft }
            let isTurnSummary = turn.totalInputTokens > 0 || turn.outputTokens > 0
            if kind == .freehand, isTurnSummary {
                // Freehand's `result.usage` reports cumulative totals for the whole session.
                // Derive the per-run output delta for real generation TPS, and store
                // the true cumulative totals without double-counting across `--resume` runs.
                let prevInput = merged.totalInputTokens
                let prevCached = merged.cacheReadTokens
                let prevOutput = merged.outputTokens
                let deltaOutput = turn.outputTokens >= prevOutput ? (turn.outputTokens - prevOutput) : turn.outputTokens

                merged.totalInputTokens = max(prevInput, turn.totalInputTokens)
                merged.cacheReadTokens = max(prevCached, turn.cacheReadTokens)
                merged.outputTokens = max(prevOutput, turn.outputTokens)
                if let gen = turn.generationSeconds, gen >= 0.15, deltaOutput > 0 {
                    merged.tps = Double(deltaOutput) / gen
                } else if let tps = turn.tps, tps > 0 {
                    merged.tps = tps
                }
                turnCount += 1
                if let finalTps = merged.tps, finalTps > 0 {
                    tpsSum += finalTps
                    tpsSamples += 1
                }
            } else {
                if let tps = turn.tps, tps > 0 { merged.tps = tps }
                if isTurnSummary {
                    turnCount += 1
                    if let finalTps = merged.tps, finalTps > 0 {
                        tpsSum += finalTps
                        tpsSamples += 1
                    }
                }
                merged.cacheReadTokens += turn.cacheReadTokens
                merged.totalInputTokens += turn.totalInputTokens
                merged.outputTokens += turn.outputTokens
            }
            liveMetrics = merged
            if isTurnSummary { persistMetrics() }
        case .decision(let decision):
            // Already allowed for this conversation: no need to ask again.
            if case .approval(let approval) = decision.kind, !approval.isPlan,
               let tool = approval.toolName, allowedTools.contains(tool) {
                respond(to: decision, with: .allow(forConversation: false))
            } else {
                decisions.append(decision)
                #if os(iOS)
                AgentNotifier.decision(decision, conversation: self)
                #endif
            }
        case .decisionResolved(let id):
            decisions.removeAll { $0.id == id }
            #if os(iOS)
            AgentNotifier.resolved(id)
            #endif
        case .reply(let line):
            writeInput([line])
        case .promptSuggestion(let text):
            if !isRunning { suggestion = text }
            finishWindDown()
        case .agyCatalog(let models, let defaultModel, let defaultEffort):
            AgentHub.shared.rememberAgyCatalog(models: models, defaultModel: defaultModel, defaultEffort: defaultEffort, hostID: target.hostID)
        case .agyCommands(let commands):
            AgentHub.shared.rememberAgyCommands(commands, hostID: target.hostID)
        case .finished:
            flushPendingStreamUpserts()
            decisions = []
            #if os(iOS)
            AgentNotifier.refreshBadge()
            #endif
            items.removeAll { $0.id == "claude-live" }
            if (kind == .agy || kind == .freehand), let sid = sessionID, !sid.isEmpty {
                Task { [weak self] in
                    guard let self else { return }
                    await AgentUsageStore.shared.load(for: self, force: true)
                }
            }
        case .upsert(let item):
            let isStreamDelta: Bool = switch item.kind {
            case .text, .thinking: true
            default: false
            }
            if isStreamDelta, items.contains(where: { $0.id == item.id }) {
                pendingStreamUpserts[item.id] = item
                if streamFlushTask == nil {
                    streamFlushTask = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(65))
                        self?.flushPendingStreamUpserts()
                    }
                }
            } else {
                flushPendingStreamUpserts()
                AgentItem.apply(update, to: &items)
                if kind == .freehand, let sid = sessionID, !sid.isEmpty,
                   case .tool(let tool) = item.kind, tool.state == .running {
                    let now = Date.now
                    if lastFreehandLiveUsageAt.map({ now.timeIntervalSince($0) >= 5 }) ?? true {
                        lastFreehandLiveUsageAt = now
                        Task { [weak self] in
                            guard let self else { return }
                            await AgentUsageStore.shared.load(for: self, force: true)
                        }
                    }
                }
            }
        default:
            flushPendingStreamUpserts()
            AgentItem.apply(update, to: &items)
        }
    }

    func flushPendingStreamUpserts() {
        streamFlushTask?.cancel()
        streamFlushTask = nil
        guard !pendingStreamUpserts.isEmpty else { return }
        let batch = pendingStreamUpserts
        pendingStreamUpserts.removeAll(keepingCapacity: true)
        for (_, item) in batch {
            AgentItem.apply(.upsert(item), to: &items)
        }
    }

    /// Adds a plain-language hint to the errors people hit most.
    static func explain(_ message: String, kind: AgentKind) -> String {
        let lower = message.lowercased()
        if lower.contains("authenticate") || lower.contains("oauth") || lower.contains("login") || lower.contains("api key") {
            return String(localized: "\(message)\n\n\(kind.label) 在那台电脑上没有登录或登录已过期。请在电脑终端里运行 `\(kind.command)` 登录一次（或在 Conch 里连上终端后登录），然后重试。")
        }
        if lower.contains("no conversation found") || lower.contains("session not found") {
            return String(localized: "\(message)\n\n找不到要继续的会话，可能已被删除。新建一个对话试试。")
        }
        return message
    }

    // MARK: History

    func loadHistory(_ session: AgentSessionSummary) {
        if let cached = AgentHub.shared.transcript(for: session) {
            items = cached
            return
        }
        isLoadingHistory = true
        Task {
            do {
                let loaded = try await connection.history(session)
                items = loaded.items
                if let ctx = loaded.context, (contextUsage == nil || ctx.used > (contextUsage?.used ?? 0)) {
                    contextUsage = ctx
                    persistMetrics()
                }
                AgentHub.shared.storeTranscript(items, for: session)
            } catch {
                items = [AgentItem(id: UUID().uuidString, kind: .notice(String(localized: "读取历史记录失败：\(TerminalSession.describe(error))"), isError: true))]
            }
            isLoadingHistory = false
        }
    }

    /// 桌面端或其他设备继续聊了这同一个会话时，静默同步最新记录（不覆盖运行中状态、不清空旧内容闪烁）。
    func refreshHistoryIfStale(_ session: AgentSessionSummary, force: Bool = false) {
        guard !isRunning, !isLoadingHistory else { return }
        if !force, session.modified <= lastActivity.addingTimeInterval(2), !items.isEmpty {
            return
        }
        if !force, let cached = AgentHub.shared.transcript(for: session) {
            items = cached
            lastActivity = max(lastActivity, session.modified)
            return
        }
        let showSpinner = items.isEmpty
        if showSpinner { isLoadingHistory = true }
        Task {
            defer { if showSpinner { isLoadingHistory = false } }
            do {
                let loaded = try await connection.history(session)
                guard !isRunning else { return }
                if !loaded.items.isEmpty || items.isEmpty {
                    items = loaded.items
                }
                lastActivity = max(lastActivity, session.modified)
                if let ctx = loaded.context, (contextUsage == nil || ctx.used > (contextUsage?.used ?? 0)) {
                    contextUsage = ctx
                    persistMetrics()
                }
                AgentHub.shared.storeTranscript(items, for: session)
            } catch {
                if showSpinner {
                    items = [AgentItem(id: UUID().uuidString, kind: .notice(String(localized: "读取历史记录失败：\(TerminalSession.describe(error))"), isError: true))]
                }
            }
        }
    }

    /// 接管远端 run 时后台补拉完整历史记录并无缝前置合并到当前实时消息之前，不打断流式输出。
    func backfillHistoryIfNeeded() {
        guard needsHistoryBackfill, backfillTask == nil, let sid = sessionID, !sid.isEmpty else { return }
        backfillTask = Task { [weak self] in
            guard let self else { return }
            defer { self.backfillTask = nil }
            await self.performHistoryBackfill(sessionID: sid)
        }
    }

    @discardableResult
    private func performHistoryBackfill(sessionID sid: String) async -> Bool {
        let summary = AgentHub.shared.cachedSessions(hostID: target.hostID, kind: kind)
            .first { $0.id == sid }
            ?? AgentSessionSummary(id: sid, kind: kind, title: title, cwd: cwd, modified: .now, path: "")
        do {
            let loaded = try await connection.history(summary)
            guard !loaded.items.isEmpty else { return false }
            if !isRunning {
                // 已跑完：远端完整历史通常已涵盖本轮；若更长则直接采用完整历史。
                if loaded.items.count >= items.count {
                    items = loaded.items
                } else {
                    items = Self.mergeBackfill(history: loaded.items, live: items)
                }
            } else {
                items = Self.mergeBackfill(history: loaded.items, live: items)
            }
            needsHistoryBackfill = false
            if let ctx = loaded.context, (contextUsage == nil || ctx.used > (contextUsage?.used ?? 0)) {
                contextUsage = ctx
                persistMetrics()
            }
            AgentHub.shared.storeTranscript(items, for: summary)
            return true
        } catch {
            return false
        }
    }

    /// 把远端拉回的历史记录前置到当前实时接管的消息前，并去掉尾部已重叠的同一轮内容。
    private static func mergeBackfill(history: [AgentItem], live: [AgentItem]) -> [AgentItem] {
        guard !live.isEmpty else { return history }
        guard !history.isEmpty else { return live }
        let liveIDs = Set(live.map(\.id))
        var prefix = history.filter { !liveIDs.contains($0.id) }
        // 若 live 开头是一条用户消息，而 history 末尾也已落盘了同一条用户消息（及之后的输出），裁掉 history 中该重叠尾段，以实时流为准。
        if let firstLiveUser = live.first(where: {
            if case .user = $0.kind { return true }
            return false
        }), case .user(let livePrompt) = firstLiveUser.kind {
            let normLive = livePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normLive.isEmpty,
               let dupIdx = prefix.lastIndex(where: {
                   if case .user(let histPrompt) = $0.kind {
                       return histPrompt.trimmingCharacters(in: .whitespacesAndNewlines) == normLive
                   }
                   return false
               }),
               prefix.count - dupIdx <= max(live.count + 8, 16) {
                prefix = Array(prefix[..<dupIdx])
            }
        }
        return prefix + live
    }

    /// 手动刷新当前会话：先更新会话列表时间戳，再强制拉取最新历史记录。
    func syncHistory() {
        Task { await syncHistoryNow() }
    }

    /// 用户确认电脑端已关闭对应会话后，跳过本次防分叉拦截并继续发送刚才被挡下的消息。
    func forceTakeoverAndSend() {
        guard let prompt = conflictPendingPrompt else {
            conflictMessage = nil
            PendingFollowUpActions.conflict[self.id] = nil
            return
        }
        let pendingAttachments = conflictPendingAttachments
        let pendingAction = PendingFollowUpActions.conflict.removeValue(forKey: self.id) ?? .message
        conflictMessage = nil
        conflictPendingPrompt = nil
        conflictPendingAttachments = []
        if !pendingAttachments.isEmpty {
            items.append(AgentItem(id: UUID().uuidString, kind: .attachments(pendingAttachments)))
        }
        if !prompt.isEmpty {
            items.append(AgentItem(id: UUID().uuidString, kind: .user(prompt)))
        }
        start(prompt, attachments: pendingAttachments, action: pendingAction, forceTakeover: true)
    }

    func dismissConflict() {
        if let pending = conflictPendingPrompt, draft.isEmpty {
            draft = pending
        }
        if !conflictPendingAttachments.isEmpty, draftAttachments.isEmpty {
            draftAttachments = conflictPendingAttachments
        }
        conflictMessage = nil
        conflictPendingPrompt = nil
        conflictPendingAttachments = []
        PendingFollowUpActions.conflict[self.id] = nil
    }

    /// 聊天页可见期间的长连接实时同步循环：监听远端会话文件（AGY transcript.jsonl / Freehand transcript.json 等），
    /// 电脑端每落盘一步即在 ~350 ms 内静默增量刷新，无需退出界面重进。
    func watchExternalSyncLoop() async {
        var lastSyncAt = Date.distantPast
        while !Task.isCancelled {
            guard let sid = sessionID, !sid.isEmpty else {
                externalWriterBusy = false
                try? await Task.sleep(for: .milliseconds(600))
                continue
            }
            if isRunning {
                externalWriterBusy = false
                try? await Task.sleep(for: .milliseconds(600))
                continue
            }
            let cachedPath = AgentHub.shared.cachedSessions(hostID: target.hostID, kind: kind)
                .first { $0.id == sid }?.path
            let script = AgentScripts.watchSession(kind: kind, sessionID: sid, path: cachedPath)
            var fhParser = FreehandStreamParser()
            do {
                try await connection.stream(script, stallTimeout: .seconds(35)) { [weak self] line, _ in
                    guard let self else { return }
                    if self.isRunning || self.sessionID != sid { return }
                    if line.hasPrefix("@@FH_EV ") {
                        let jsonLine = String(line.dropFirst(8))
                        if let ev = JSONValue.parse(jsonLine), let et = ev["type"]?.string {
                            if et == "user", let rawText = ev["text"]?.string {
                                let clean = rawText.components(separatedBy: "</conch-client>").last?
                                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? rawText
                                if !clean.isEmpty {
                                    let isDup: Bool
                                    if case .user(let prev)? = self.items.last?.kind {
                                        isDup = prev.trimmingCharacters(in: .whitespacesAndNewlines) == clean
                                    } else {
                                        isDup = false
                                    }
                                    if !isDup {
                                        self.items.append(AgentItem(id: UUID().uuidString, kind: .user(clean)))
                                    }
                                }
                            } else if et == "turn_end" || et == "idle" {
                                for u in fhParser.finish() { self.apply(u) }
                                fhParser = FreehandStreamParser()
                                self.externalWriterBusy = false
                                Task { [weak self] in
                                    guard let self, !self.isRunning else { return }
                                    await self.syncHistoryNow(skipSessionListRefresh: true)
                                    await AgentUsageStore.shared.load(for: self, force: true)
                                }
                            } else {
                                for u in fhParser.consume(jsonLine) { self.apply(u) }
                            }
                        }
                    } else if line == "@@CHANGED" {
                        let now = Date.now
                        guard now.timeIntervalSince(lastSyncAt) >= 0.45 else { return }
                        lastSyncAt = now
                        Task { [weak self] in
                            guard let self, !self.isRunning else { return }
                            await self.syncHistoryNow(skipSessionListRefresh: true)
                            await AgentUsageStore.shared.load(for: self, force: true)
                        }
                    } else if line == "@@EXT_BUSY" {
                        self.externalWriterBusy = true
                    } else if line == "@@EXT_IDLE" {
                        self.externalWriterBusy = false
                    }
                }
            } catch {
                // 网络波动或锁屏断连后自动退避重连
            }
            externalWriterBusy = false
            if Task.isCancelled { break }
            try? await Task.sleep(for: .seconds(2))
        }
        externalWriterBusy = false
    }

    /// 可等待的手动/下拉刷新入口：运行中若缺历史则补拉前置合并，空闲时拉取最新完整历史。
    func syncHistoryNow(skipSessionListRefresh: Bool = false) async {
        guard let sid = sessionID, !sid.isEmpty else { return }
        if isRunning {
            if needsHistoryBackfill {
                _ = await performHistoryBackfill(sessionID: sid)
            }
            return
        }
        guard !isLoadingHistory else { return }
        if !skipSessionListRefresh {
            try? await AgentHub.shared.refreshSessions(connection: connection, kind: kind)
        }
        let summary = AgentHub.shared.cachedSessions(hostID: target.hostID, kind: kind)
            .first { $0.id == sid }
            ?? AgentSessionSummary(id: sid, kind: kind, title: title, cwd: cwd, modified: .now, path: "")
        let showSpinner = items.isEmpty
        if showSpinner { isLoadingHistory = true }
        defer { if showSpinner { isLoadingHistory = false } }
        do {
            let loaded = try await connection.history(summary)
            guard !isRunning else { return }
            if !loaded.items.isEmpty || items.isEmpty {
                items = loaded.items
                needsHistoryBackfill = false
            }
            lastActivity = max(lastActivity, summary.modified)
            if let ctx = loaded.context, (contextUsage == nil || ctx.used > (contextUsage?.used ?? 0)) {
                contextUsage = ctx
                persistMetrics()
            }
            AgentHub.shared.storeTranscript(items, for: summary)
        } catch {
            if showSpinner {
                items = [AgentItem(id: UUID().uuidString, kind: .notice(String(localized: "读取历史记录失败：\(TerminalSession.describe(error))"), isError: true))]
            }
        }
    }
}

#if DEBUG
extension AgentConversation {
    /// Demo mode: shows recorded agent output as if it had just arrived, without connecting.
    /// `history` is a session log, `live` lines the running turn sent since.
    func showDemo(history: [String], live: [String], model: String, context: AgentContextUsage, running: Bool) {
        let parsed = kind.driver.parseHistory(history.map { Substring($0) })
        items = parsed.items
        if kind == .claude {
            var stream = ClaudeStreamParser()
            for line in live { stream.consume(line).forEach { apply($0) } }
        }
        self.model = model
        contextUsage = context
        isRunning = running
        lastActivity = .now
    }
}
#endif
