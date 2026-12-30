import Foundation

/// One `agy acp --stdio` run: the JSON-RPC client side for Antigravity (Agent Client Protocol).
/// Connects to the computer's Antigravity 2.0 desktop data directory (`~/.gemini/antigravity`)
/// when present so conversations, models, skills and MCP tools stay in sync with the GUI,
/// falling back to `antigravity-cli` on headless servers.
///
/// Requests go out through the run's input pipe (`outbox`, drained by the conversation);
/// responses, notifications and permission requests come back as lines through `consume`.
@MainActor
final class AgyAcpSession {
    struct Input {
        var text: String
        var images: [(mimeType: String, base64: String)] = []
    }

    private(set) var sessionID: String?
    /// JSON lines waiting to be written to the ACP server.
    private(set) var outbox: [String] = []

    private let prefix = UUID().uuidString
    private var nextID = 10
    private let openRequest = 2
    /// The session couldn't be opened; nothing more will run.
    private var gaveUp = false
    private var pending: [Input] = []
    private var promptRequest: Int?
    private var turnStartedAt: Date?
    private var firstOutputAt: Date?

    private var desiredModel: String?
    private var desiredEffort: String?
    private let desiredMode: AgentMode
    /// Full variant model IDs reported by ACP (`gemini-4-neon-high`, `gemini-pro-orchestrator-neon`, …).
    private var availableModelIDs: Set<String> = []
    /// Family model IDs from `configOptions` (`gemini-4-neon`, `claude-opus-5-5`, …).
    private var configModelIDs: Set<String> = []
    /// Currently active model family and thought level reported by ACP.
    private var currentModelFamily: String?
    private var currentThoughtLevel: String?
    /// 设置类请求（模式/模型/思考强度）的 id → 名称，被 agy 拒绝时给聊天一行提示，不再静默吞掉。
    private var settingRequests: [Int: String] = [:]

    /// Pending permission requests (AgentDecision id → ACP request id + option ids).
    private struct PendingPermission {
        let requestID: JSONValue
        let allowOnce: String?
        let allowAlways: String?
        let reject: String?
    }
    private var waiting: [String: PendingPermission] = [:]

    /// Streaming text & thought buffers; segmented whenever tools interleave so timeline order stays intact.
    private var liveTextID: String?
    private var liveText = ""
    private var liveThoughtID: String?
    private var liveThought = ""
    private var segmentCounter = 0
    /// Tool calls seen in this run, by ACP `toolCallId`, so updates merge cleanly.
    private var tools: [String: AgentTool] = [:]

    /// The handshake written when the process starts: `initialize`, then `session/new` or `session/resume`.
    static func opening(_ run: AgentScripts.Run) -> [String] {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let initReq: JSONValue = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": 1,
                "clientCapabilities": .object([:]),
                "clientInfo": ["name": "conch", "version": .string(version)],
            ],
        ]
        // Keep session params minimal (no `_meta.antigravity.systemPrompt`):
        // passing custom systemPrompt metadata in ACP tags the session as a custom agent
        // (risking 4x quota metering per Antigravity CLI #1890) and stacks on every resume,
        // breaking prompt caching. Image/video display works via `read_file` + local media parsing.
        var sessionParams: [String: JSONValue] = [
            "cwd": .string(run.cwd),
            "mcpServers": .array([]),
        ]
        let openReq: JSONValue
        if let id = run.sessionID, !id.isEmpty {
            sessionParams["sessionId"] = .string(id)
            openReq = ["jsonrpc": "2.0", "id": 2, "method": "session/resume", "params": .object(sessionParams)]
        } else {
            openReq = ["jsonrpc": "2.0", "id": 2, "method": "session/new", "params": .object(sessionParams)]
        }
        return [initReq.jsonString, openReq.jsonString]
    }

    init(first: Input, model: String?, effort: String?, mode: AgentMode) {
        self.pending = [first]
        self.desiredModel = model
        self.desiredEffort = effort
        self.desiredMode = mode
    }

    /// Nothing running and nothing waiting to run: the input pipe can be closed.
    var isIdle: Bool {
        (sessionID != nil || gaveUp) && promptRequest == nil && pending.isEmpty && waiting.isEmpty
    }

    func drainOutbox() -> [String] {
        defer { outbox.removeAll() }
        return outbox
    }

    /// Queues another message to run in the same ACP process right after the current turn finishes.
    func add(_ input: Input, model: String?, effort: String?) {
        desiredModel = model
        desiredEffort = effort
        pending.append(input)
        startNextTurnIfReady()
    }

    /// Asks ACP to cancel the active prompt gracefully.
    func cancel() {
        guard let sessionID, promptRequest != nil else { return }
        let note: JSONValue = [
            "jsonrpc": "2.0",
            "method": "session/cancel",
            "params": ["sessionId": .string(sessionID)],
        ]
        outbox.append(note.jsonString)
    }

    func consume(_ line: String) -> [AgentUpdate] {
        guard let message = JSONValue.parse(line) else { return [] }
        if let method = message["method"]?.string {
            if let id = message["id"] {
                return serverRequest(id: id, method: method, params: message["params"] ?? .null)
            }
            return notification(method, message["params"] ?? .null)
        }
        guard let id = message["id"]?.int else { return [] }
        let errMessage = message["error"]?["message"]?.string
            ?? message["error"]?["data"]?.string
        return response(id: id, result: message["result"], error: errMessage)
    }

    // MARK: Requests

    @discardableResult
    private func request(_ method: String, _ params: JSONValue) -> Int {
        nextID += 1
        outbox.append(JSONValue.object([
            "jsonrpc": "2.0",
            "id": .number(Double(nextID)),
            "method": .string(method),
            "params": params,
        ]).jsonString)
        return nextID
    }

    private func setting(_ label: String, _ method: String, _ params: JSONValue) {
        settingRequests[request(method, params)] = label
    }

    private func applyDesiredSettings(sessionID: String) {
        // Execution mode (skipped when --dangerously-skip-permissions was already passed).
        if let acpMode = desiredMode.agyAcpMode {
            setting("模式", "session/set_config_option", [
                "sessionId": .string(sessionID),
                "configId": "mode",
                "value": .string(acpMode),
            ])
        }
        // Model & thinking level: use configOptions when targeting a model family so
        // model + thought_level compose cleanly without CLI conflict errors.
        if let model = desiredModel, !model.isEmpty {
            if configModelIDs.contains(model) {
                if model != currentModelFamily {
                    setting("模型", "session/set_config_option", [
                        "sessionId": .string(sessionID),
                        "configId": "model",
                        "value": .string(model),
                    ])
                }
                if let effort = desiredEffort, !effort.isEmpty, effort != currentThoughtLevel {
                    setting("思考强度", "session/set_config_option", [
                        "sessionId": .string(sessionID),
                        "configId": "thought_level",
                        "value": .string(effort),
                    ])
                }
            } else {
                // Full variant ID (e.g. gemini-pro-orchestrator-neon or custom variant).
                setting("模型", "session/set_model", [
                    "sessionId": .string(sessionID),
                    "modelId": .string(model),
                ])
            }
        } else if let effort = desiredEffort, !effort.isEmpty, effort != currentThoughtLevel {
            setting("思考强度", "session/set_config_option", [
                "sessionId": .string(sessionID),
                "configId": "thought_level",
                "value": .string(effort),
            ])
        }
    }

    private func startNextTurnIfReady() {
        guard let sessionID, promptRequest == nil, !pending.isEmpty else { return }
        let input = pending.removeFirst()
        applyDesiredSettings(sessionID: sessionID)
        var blocks: [JSONValue] = []
        if !input.text.isEmpty {
            blocks.append(["type": "text", "text": .string(input.text)])
        }
        for image in input.images {
            blocks.append(["type": "image", "data": .string(image.base64), "mimeType": .string(image.mimeType)])
        }
        guard !blocks.isEmpty else { return }
        liveTextID = nil
        liveText = ""
        liveThoughtID = nil
        liveThought = ""
        turnStartedAt = .now
        firstOutputAt = nil
        promptRequest = request("session/prompt", [
            "sessionId": .string(sessionID),
            "prompt": .array(blocks),
        ])
    }

    // MARK: Permission requests

    private func serverRequest(id: JSONValue, method: String, params: JSONValue) -> [AgentUpdate] {
        guard method == "session/request_permission" else {
            outbox.append(JSONValue.object([
                "jsonrpc": "2.0",
                "id": id,
                "error": ["code": -32601, "message": .string("Conch does not support \(method)")],
            ]).jsonString)
            return []
        }
        let decisionID = "agy-" + id.jsonString
        let toolCall = params["toolCall"] ?? .null
        let toolName = toolCall["name"]?.string ?? toolCall["title"]?.string ?? "tool"
        let tool = Self.describeTool(toolCall)
        var allowOnce: String?
        var allowAlways: String?
        var reject: String?
        for opt in params["options"]?.array ?? [] {
            guard let oid = opt["optionId"]?.string else { continue }
            switch opt["kind"]?.string {
            case "allow_once": if allowOnce == nil { allowOnce = oid }
            case "allow_always": if allowAlways == nil { allowAlways = oid }
            case "reject_once", "reject_always": if reject == nil { reject = oid }
            default:
                if oid.contains("allow_always"), allowAlways == nil { allowAlways = oid }
                else if oid.contains("allow"), allowOnce == nil { allowOnce = oid }
                else if oid.contains("reject") || oid.contains("deny"), reject == nil { reject = oid }
            }
        }
        waiting[decisionID] = PendingPermission(requestID: id, allowOnce: allowOnce, allowAlways: allowAlways, reject: reject)
        let approval = AgentApproval(tool: tool, reason: toolCall["title"]?.string, isPlan: false, toolName: toolName)
        return [.decision(AgentDecision(id: decisionID, kind: .approval(approval), input: params))]
    }

    func answer(_ decision: AgentDecision, with answer: AgentDecisionAnswer) {
        guard let pending = waiting.removeValue(forKey: decision.id) else { return }
        let outcome: JSONValue
        switch answer {
        case .allow(let forConversation):
            if let oid = (forConversation ? (pending.allowAlways ?? pending.allowOnce) : pending.allowOnce) {
                outcome = ["outcome": "selected", "optionId": .string(oid)]
            } else {
                outcome = ["outcome": "cancelled"]
            }
        case .deny, .answers:
            if let oid = pending.reject {
                outcome = ["outcome": "selected", "optionId": .string(oid)]
            } else {
                outcome = ["outcome": "cancelled"]
            }
        }
        outbox.append(JSONValue.object([
            "jsonrpc": "2.0",
            "id": pending.requestID,
            "result": ["outcome": outcome],
        ]).jsonString)
    }

    // MARK: Responses

    private func response(id: Int, result: JSONValue?, error: String?) -> [AgentUpdate] {
        if id == openRequest {
            guard let result, let sid = result["sessionId"]?.string, error == nil else {
                pending.removeAll()
                gaveUp = true
                return [.finished(summary: nil, error: error ?? String(localized: "Antigravity 没能打开这个会话。"))]
            }
            self.sessionID = sid
            var updates: [AgentUpdate] = []
            let catalog = parseSessionCatalog(result)
            let activeModel = result["models"]?["currentModelId"]?.string
                ?? Self.composeModelLabel(family: currentModelFamily, effort: currentThoughtLevel)
            updates.append(.session(id: sid, model: activeModel, cwd: nil))
            if !catalog.models.isEmpty {
                updates.append(.agyCatalog(models: catalog.models, defaultModel: catalog.defaultModel, defaultEffort: catalog.defaultEffort))
            }
            startNextTurnIfReady()
            return updates
        }
        if id == promptRequest {
            promptRequest = nil
            waiting.removeAll()
            liveTextID = nil
            liveText = ""
            liveThoughtID = nil
            liveThought = ""
            let endTime = Date.now
            let elapsedMs = turnStartedAt.map { Int(endTime.timeIntervalSince($0) * 1000) } ?? 0
            let ttftSeconds: Double? = if let start = turnStartedAt, let first = firstOutputAt {
                max(first.timeIntervalSince(start), 0)
            } else {
                nil
            }
            let streamSeconds = firstOutputAt.map { endTime.timeIntervalSince($0) }
                ?? (Double(elapsedMs) / 1000.0)
            turnStartedAt = nil
            firstOutputAt = nil
            if let error {
                pending.removeAll()
                return [.finished(summary: nil, error: error)]
            }
            let stopReason = result?["stopReason"]?.string
            let (summary, metrics) = stopReason == "cancelled"
                ? (nil, nil)
                : Self.turnStats(usage: result?["usage"], elapsedMs: elapsedMs, streamSeconds: streamSeconds, ttftSeconds: ttftSeconds)
            var updates: [AgentUpdate] = []
            if let metrics, !metrics.isEmpty { updates.append(.metrics(metrics)) }
            updates.append(.finished(summary: summary, error: nil))
            startNextTurnIfReady()
            return updates
        }
        if let label = settingRequests.removeValue(forKey: id), let error {
            return [.upsert(AgentItem(id: "agy-setting-\(id)",
                                      kind: .notice(String(localized: "Antigravity 没有切换\(label)：\(error)"), isError: true)))]
        }
        // Responses to set_config_option / set_model may return updated configOptions.
        if let options = result?["configOptions"]?.array {
            return parseConfigOptionsUpdate(options)
        }
        return []
    }

    private func parseSessionCatalog(_ result: JSONValue) -> (models: [AgentModelOption], defaultModel: String?, defaultEffort: String?) {
        let rawAvailable = result["models"]?["availableModels"]?.array ?? []
        availableModelIDs = Set(rawAvailable.compactMap { $0["modelId"]?.string })
        var pairs: [(id: String, name: String)] = rawAvailable.compactMap { entry in
            guard let id = entry["modelId"]?.string, !id.isEmpty else { return nil }
            return (id, entry["name"]?.string ?? id)
        }
        let grouped = AgentModels.groupAgyModels(pairs)
        var defaultModel: String?
        var defaultEffort: String?
        if let configOptions = result["configOptions"]?.array {
            for option in configOptions {
                switch option["id"]?.string {
                case "model":
                    defaultModel = option["currentValue"]?.string
                    currentModelFamily = defaultModel
                    configModelIDs = Set((option["options"]?.array ?? []).compactMap { $0["value"]?.string })
                    if grouped.isEmpty {
                        pairs = (option["options"]?.array ?? []).compactMap { o in
                            guard let v = o["value"]?.string else { return nil }
                            return (v, o["name"]?.string ?? v)
                        }
                    }
                case "thought_level":
                    defaultEffort = option["currentValue"]?.string
                    currentThoughtLevel = defaultEffort
                default:
                    break
                }
            }
        }
        if defaultModel == nil, let cur = result["models"]?["currentModelId"]?.string {
            let split = AgentModels.splitAgyModelID(cur)
            defaultModel = split.family
            defaultEffort = split.effort
            currentModelFamily = split.family
            currentThoughtLevel = split.effort
        }
        let models = grouped.isEmpty ? AgentModels.groupAgyModels(pairs) : grouped
        return (models, defaultModel, defaultEffort)
    }

    private func parseConfigOptionsUpdate(_ options: [JSONValue]) -> [AgentUpdate] {
        for option in options {
            switch option["id"]?.string {
            case "model":
                currentModelFamily = option["currentValue"]?.string
                configModelIDs = Set((option["options"]?.array ?? []).compactMap { $0["value"]?.string })
            case "thought_level":
                currentThoughtLevel = option["currentValue"]?.string
            default:
                break
            }
        }
        guard let sessionID, let label = Self.composeModelLabel(family: currentModelFamily, effort: currentThoughtLevel) else { return [] }
        return [.session(id: sessionID, model: label, cwd: nil)]
    }

    private static func composeModelLabel(family: String?, effort: String?) -> String? {
        guard let family, !family.isEmpty else { return nil }
        if let effort, !effort.isEmpty, !family.hasSuffix("-" + effort) {
            return "\(family)-\(effort)"
        }
        return family
    }

    // MARK: Notifications

    private func notification(_ method: String, _ params: JSONValue) -> [AgentUpdate] {
        guard method == "session/update", let update = params["update"] else { return [] }
        switch update["sessionUpdate"]?.string {
        case "agent_thought_chunk":
            guard let text = Self.chunkText(update), !text.isEmpty else { return [] }
            if firstOutputAt == nil { firstOutputAt = .now }
            liveTextID = nil
            liveText = ""
            if liveThoughtID == nil {
                segmentCounter += 1
                liveThoughtID = "\(prefix)-think-\(segmentCounter)"
            }
            liveThought += text
            let shown = liveThought.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !shown.isEmpty, let id = liveThoughtID else { return [] }
            return [.upsert(AgentItem(id: id, kind: .thinking(shown)))]

        case "agent_message_chunk":
            guard let text = Self.chunkText(update), !text.isEmpty else { return [] }
            if firstOutputAt == nil { firstOutputAt = .now }
            liveThoughtID = nil
            liveThought = ""
            if liveTextID == nil {
                segmentCounter += 1
                liveTextID = "\(prefix)-msg-\(segmentCounter)"
            }
            liveText += text
            let shown = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !shown.isEmpty, let id = liveTextID else { return [] }
            return [.upsert(AgentItem(id: id, kind: .text(shown)))]

        case "tool_call", "tool_call_update":
            liveTextID = nil
            liveText = ""
            liveThoughtID = nil
            liveThought = ""
            guard let callID = update["toolCallId"]?.string else { return [] }
            let tool = Self.mergeTool(existing: tools[callID], update: update)
            tools[callID] = tool
            return [.upsert(AgentItem(id: "\(prefix)-tool-\(callID)", kind: .tool(tool)))]

        case "usage_update":
            guard let used = update["used"]?.int, used > 0 else { return [] }
            let rawLimit = update["size"]?.int ?? 0
            let limit = (rawLimit > 0 && rawLimit <= AgentConversation.agyAutoCompactLimit)
                ? rawLimit
                : AgentConversation.agyAutoCompactLimit
            return [.context(AgentContextUsage(used: used, limit: limit))]

        case "available_commands_update":
            let cmds = (update["availableCommands"]?.array ?? []).compactMap { entry -> (String, String)? in
                guard let name = entry["name"]?.string, !name.isEmpty else { return nil }
                return (name, entry["description"]?.string ?? "")
            }
            return cmds.isEmpty ? [] : [.agyCommands(cmds)]

        case "config_option_update":
            return parseConfigOptionsUpdate(update["configOptions"]?.array ?? [])

        default:
            return []
        }
    }

    // MARK: History replay (`session/load`)

    /// Replays ACP `session/update` lines captured from `agy acp` `session/load`.
    nonisolated static func history(_ lines: [Substring]) -> [AgentItem] {
        var items: [AgentItem] = []
        var toolIndex: [String: Int] = [:]
        var userBuffer = ""
        var thoughtBuffer = ""
        var textBuffer = ""
        var counter = 0

        func flushUser() {
            let trimmed = userBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            userBuffer = ""
            guard !trimmed.isEmpty, !AgentPrompt.isInjected(trimmed) else { return }
            counter += 1
            items += AgentAttachmentPrompt.items(for: trimmed, id: "h-u-\(counter)")
        }
        func flushThought() {
            let trimmed = thoughtBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            thoughtBuffer = ""
            guard !trimmed.isEmpty else { return }
            counter += 1
            items.append(AgentItem(id: "h-th-\(counter)", kind: .thinking(trimmed)))
        }
        func flushText() {
            let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            textBuffer = ""
            guard !trimmed.isEmpty else { return }
            counter += 1
            items.append(AgentItem(id: "h-a-\(counter)", kind: .text(trimmed)))
        }

        for line in lines {
            guard let message = JSONValue.parse(String(line)),
                  message["method"]?.string == "session/update",
                  let update = message["params"]?["update"] else { continue }
            switch update["sessionUpdate"]?.string {
            case "user_message_chunk":
                flushThought()
                flushText()
                if let text = chunkText(update) { userBuffer += text }
            case "agent_thought_chunk":
                flushUser()
                flushText()
                if let text = chunkText(update) { thoughtBuffer += text }
            case "agent_message_chunk":
                flushUser()
                flushThought()
                if let text = chunkText(update) { textBuffer += text }
            case "tool_call", "tool_call_update":
                flushUser()
                flushThought()
                flushText()
                guard let callID = update["toolCallId"]?.string else { continue }
                if let existingIdx = toolIndex[callID], case .tool(let existing) = items[existingIdx].kind {
                    items[existingIdx].kind = .tool(mergeTool(existing: existing, update: update))
                } else {
                    var tool = mergeTool(existing: nil, update: update)
                    if tool.state == .running { tool.state = .done }
                    toolIndex[callID] = items.count
                    items.append(AgentItem(id: "h-t-\(callID)", kind: .tool(tool)))
                }
            default:
                continue
            }
        }
        flushUser()
        flushThought()
        flushText()
        return items
    }

    // MARK: Formatting helpers

    private nonisolated static func chunkText(_ update: JSONValue) -> String? {
        update["content"]?["text"]?.string
    }

    private nonisolated static func turnStats(
        usage: JSONValue?,
        elapsedMs: Int,
        streamSeconds: Double,
        ttftSeconds: Double?
    ) -> (summary: String?, metrics: AgentTurnMetrics?) {
        var parts: [String] = []
        if elapsedMs > 0 { parts.append(formatDuration(elapsedMs)) }
        var metrics: AgentTurnMetrics?
        if let usage {
            let rawInput = usage["inputTokens"]?.int ?? usage["input_tokens"]?.int ?? 0
            let cacheRead = usage["cachedReadTokens"]?.int ?? usage["cache_read_tokens"]?.int ?? 0
            let cacheWrite = usage["cachedWriteTokens"]?.int ?? usage["cache_write_tokens"]?.int ?? 0
            let output = usage["outputTokens"]?.int ?? usage["output_tokens"]?.int ?? 0
            let total = usage["totalTokens"]?.int ?? usage["total_tokens"]?.int ?? 0
            // Antigravity ACP reports uncached input separately (`inputTokens + cachedReadTokens + cachedWriteTokens + outputTokens == totalTokens`).
            let uncachedInput: Int
            if total > 0 && rawInput + cacheRead + cacheWrite + output == total {
                uncachedInput = rawInput
            } else if rawInput >= cacheRead {
                uncachedInput = rawInput - cacheRead
            } else {
                uncachedInput = rawInput
            }
            let bill = AgentTokenBill(input: uncachedInput, cacheRead: cacheRead, cacheWrite: cacheWrite, output: output)
            if !bill.isEmpty { parts.append(bill.summary) }
            let totalInput = uncachedInput + cacheRead + cacheWrite
            let effectiveSec = streamSeconds >= 0.1 ? streamSeconds : (Double(elapsedMs) / 1000.0)
            let tps: Double? = (output > 0 && effectiveSec >= 0.1) ? (Double(output) / effectiveSec) : nil
            metrics = AgentTurnMetrics(
                tps: tps,
                ttftSeconds: ttftSeconds,
                cacheReadTokens: cacheRead,
                totalInputTokens: totalInput,
                outputTokens: output
            )
        }
        return (parts.isEmpty ? nil : parts.joined(separator: " · "), metrics)
    }

    /// Builds or updates an `AgentTool` from an ACP `tool_call` / `tool_call_update` payload.
    nonisolated static func mergeTool(existing: AgentTool?, update: JSONValue) -> AgentTool {
        var tool = existing ?? describeTool(update)
        // Fill in missing fields if an update carries richer metadata.
        if existing != nil, update["name"]?.string != nil || update["rawInput"] != nil {
            let fresh = describeTool(update)
            if tool.subject.isEmpty { tool.subject = fresh.subject }
            if tool.body == nil { tool.body = fresh.body; tool.isDiff = fresh.isDiff }
        }

        // Diff blocks from ACP `content` (e.g. `edit_file`, `write_file`).
        if let contentBlocks = update["content"]?.array {
            var diffs: [String] = []
            var texts: [String] = []
            var images: [Data] = []
            for block in contentBlocks {
                switch block["type"]?.string {
                case "diff":
                    let old = block["oldText"]?.string ?? ""
                    let new = block["newText"]?.string ?? ""
                    let d = ClaudeStreamParser.diff(old: old, new: new)
                    if !d.isEmpty { diffs.append(d) }
                case "content":
                    if let inner = block["content"] {
                        if let t = inner["text"]?.string, !t.isEmpty {
                            texts.append(t)
                        } else if inner["type"]?.string == "image",
                                  let b64 = inner["data"]?.string, b64.utf8.count <= 2 << 20,
                                  let data = Data(base64Encoded: b64) {
                            images.append(data)
                        }
                    }
                default:
                    if let t = block["text"]?.string, !t.isEmpty { texts.append(t) }
                }
            }
            if !diffs.isEmpty {
                tool.body = diffs.joined(separator: "\n⋯\n").clipped(to: 4000)
                tool.isDiff = true
            }
            if !images.isEmpty {
                tool.images = Array(images.prefix(4))
            }
            if !texts.isEmpty {
                let raw = texts.joined(separator: "\n")
                tool.output = cleanOutput(raw, isCommand: tool.symbol == "terminal").clipped(to: 6000)
            }
        }

        // Fallback to `rawOutput` when `content` wasn't populated.
        if let rawOut = update["rawOutput"] {
            if tool.output == nil {
                let text = rawOut["output"]?.string ?? rawOut.string ?? ""
                if !text.isEmpty {
                    tool.output = cleanOutput(text, isCommand: tool.symbol == "terminal").clipped(to: 6000)
                }
            }
            if let code = rawOut["exit_code"]?.int, code != 0 {
                tool.state = .failed
                if tool.output?.contains("退出码") != true {
                    tool.output = (tool.output.map { $0 + "\n" } ?? "") + String(localized: "退出码 \(code)")
                }
                return tool
            }
        }

        switch update["status"]?.string {
        case "failed", "error", "cancelled":
            tool.state = .failed
        case "completed":
            if tool.state != .failed { tool.state = .done }
        case "pending", "in_progress":
            tool.state = .running
        default:
            break
        }

        // Antigravity ACP doesn't inline base64 bytes for image files read via `read_file`
        // (it returns `"Showing binary file of type image/..."` instead). Extract the remote
        // image path(s) so Conch fetches and renders them inline over SFTP, live and in history.
        if tool.images.isEmpty, tool.state != .failed {
            let paths = Self.extractRemoteImagePaths(from: update, toolOutput: tool.output)
            if !paths.isEmpty {
                var existingPaths = Set(tool.remoteImages.compactMap(\.remotePath))
                for path in paths where !existingPaths.contains(path) {
                    if let att = AgentMedia.imageAttachment(for: path, allowUnknownExtension: false) {
                        tool.remoteImages.append(att)
                        existingPaths.insert(path)
                        if tool.remoteImages.count >= 4 { break }
                    }
                }
            }
        }
        return tool
    }

    private nonisolated static func extractRemoteImagePaths(from update: JSONValue, toolOutput: String?) -> [String] {
        let name = update["name"]?.string ?? ""
        let kind = update["kind"]?.string ?? ""
        let rawOutText = update["rawOutput"]?.string ?? update["rawOutput"]?["output"]?.string ?? toolOutput ?? ""
        let isImageHint = rawOutText.localizedCaseInsensitiveContains("image/")
        let isImageCapableTool = isImageHint
            || name == "read_file" || name == "view_file" || name == "generate_image"
            || kind == "read"
        guard isImageCapableTool else { return [] }

        var candidates: [String] = []
        let params = update["rawInput"] ?? update["args"] ?? .null
        for key in ["Path", "path", "file_path", "TargetFile", "OutputPath", "output_path", "ImagePath", "image_path"] {
            if let p = params[key]?.string, !p.isEmpty { candidates.append(p) }
        }
        if let rawOut = update["rawOutput"] {
            for key in ["path", "Path", "file_path", "output_path", "image_path"] {
                if let p = rawOut[key]?.string, !p.isEmpty { candidates.append(p) }
            }
        }
        for loc in update["locations"]?.array ?? [] {
            if let p = loc["path"]?.string, !p.isEmpty { candidates.append(p) }
        }
        return candidates.filter { AgentMedia.isImagePath($0) }
    }

    nonisolated static func describeTool(_ update: JSONValue) -> AgentTool {
        let name = update["name"]?.string ?? ""
        let params = update["rawInput"] ?? update["args"] ?? .null
        let kind = update["kind"]?.string ?? ""
        let acpTitle = update["title"]?.string ?? ""
        let rawPath = params["Path"]?.string
            ?? params["path"]?.string
            ?? params["file_path"]?.string
            ?? params["TargetFile"]?.string
            ?? update["locations"]?.array?.first?["path"]?.string
            ?? ""
        let short = rawPath.isEmpty ? "" : ClaudeStreamParser.shortPath(rawPath)

        switch name {
        case "run_command":
            let summary = params["toolSummary"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cmd = params["CommandLine"]?.string ?? params["command"]?.string ?? acpTitle
            return AgentTool(name: name, symbol: "terminal",
                             title: summary.isEmpty ? String(localized: "运行命令") : summary,
                             subject: cmd)
        case "manage_task", "command_status", "send_command_input":
            return AgentTool(name: name, symbol: "terminal",
                             title: String(localized: "管理后台任务"),
                             subject: params["Action"]?.string ?? params["TaskId"]?.string ?? acpTitle)
        case "read_file", "view_file", "read_resource":
            return AgentTool(name: name, symbol: "doc.text",
                             title: String(localized: "读取"),
                             subject: short.isEmpty ? acpTitle : short)
        case "write_file", "write_to_file":
            return AgentTool(name: name, symbol: "doc.badge.plus",
                             title: String(localized: "写入"),
                             subject: short.isEmpty ? acpTitle : short,
                             body: params["Content"]?.string?.clipped(to: 3000) ?? params["CodeContent"]?.string?.clipped(to: 3000))
        case "edit_file", "replace_file_content", "multi_replace_file_content", "sed_file", "notebook_edit":
            let old = params["Target"]?.string ?? params["TargetContent"]?.string ?? ""
            let new = params["Replacement"]?.string ?? params["ReplacementContent"]?.string ?? ""
            let diffBody = (!old.isEmpty || !new.isEmpty) ? ClaudeStreamParser.diff(old: old, new: new) : nil
            return AgentTool(name: name, symbol: "pencil",
                             title: String(localized: "编辑"),
                             subject: short.isEmpty ? acpTitle : short,
                             body: diffBody, isDiff: diffBody != nil)
        case "list_dir":
            return AgentTool(name: name, symbol: "folder",
                             title: String(localized: "列出目录"),
                             subject: short.isEmpty ? acpTitle : short)
        case "find_by_name":
            return AgentTool(name: name, symbol: "folder",
                             title: String(localized: "查找文件"),
                             subject: params["Pattern"]?.string ?? short)
        case "grep_search":
            let query = params["Query"]?.string ?? params["query"]?.string ?? ""
            let scope = short.isEmpty ? "" : " · \(short)"
            return AgentTool(name: name, symbol: "magnifyingglass",
                             title: String(localized: "搜索"),
                             subject: query + scope)
        case "search_web":
            return AgentTool(name: name, symbol: "globe",
                             title: String(localized: "搜索网页"),
                             subject: params["query"]?.string ?? acpTitle)
        case "read_url_content", "open_browser_url":
            return AgentTool(name: name, symbol: "globe",
                             title: String(localized: "打开网页"),
                             subject: params["Url"]?.string ?? params["url"]?.string ?? acpTitle)
        case "invoke_subagent", "define_subagent", "manage_subagents", "swarm", "run_workflow":
            let role = params["Role"]?.string ?? params["Description"]?.string ?? params["name"]?.string ?? acpTitle
            return AgentTool(name: name, symbol: "person.2",
                             title: String(localized: "子代理"),
                             subject: role)
        case "call_mcp_tool":
            let server = params["ServerName"]?.string ?? ""
            let tool = params["ToolName"]?.string ?? acpTitle
            return AgentTool(name: name, symbol: "wrench.and.screwdriver",
                             title: server.isEmpty ? tool : "\(server) · \(tool)",
                             subject: "")
        case "generate_image":
            return AgentTool(name: name, symbol: "photo",
                             title: String(localized: "生成图片"),
                             subject: params["Prompt"]?.string?.clipped(to: 120) ?? acpTitle)
        case "ask_question":
            return AgentTool(name: name, symbol: "questionmark.bubble",
                             title: String(localized: "提问"),
                             subject: acpTitle)
        case "schedule":
            return AgentTool(name: name, symbol: "clock",
                             title: String(localized: "定时任务"),
                             subject: params["CronExpression"]?.string ?? acpTitle)
        case let n where n.hasPrefix("browser_") || n.contains("browser"):
            return AgentTool(name: name, symbol: "safari",
                             title: String(localized: "浏览器"),
                             subject: acpTitle)
        default:
            let (symbol, fallbackTitle): (String, String) = switch kind {
            case "execute": ("terminal", String(localized: "运行命令"))
            case "read": ("doc.text", String(localized: "读取"))
            case "edit": ("pencil", String(localized: "编辑"))
            case "search": ("magnifyingglass", String(localized: "搜索"))
            case "fetch": ("globe", String(localized: "联网查询"))
            default: ("wrench.and.screwdriver", name.isEmpty ? String(localized: "工具") : name)
            }
            return AgentTool(name: name.isEmpty ? "tool" : name, symbol: symbol,
                             title: fallbackTitle,
                             subject: !short.isEmpty ? short : acpTitle)
        }
    }

    /// Strips Antigravity's `Created At / Completed At / Command exited with code N` header from command outputs.
    private nonisolated static func cleanOutput(_ raw: String, isCommand: Bool) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        if isCommand, let range = normalized.range(of: "\nCommand output:\n") {
            return String(normalized[range.upperBound...]).trimmingCharacters(in: .newlines)
        }
        return normalized.trimmingCharacters(in: .newlines)
    }
}
