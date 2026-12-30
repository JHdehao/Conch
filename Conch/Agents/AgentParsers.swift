import Foundation

/// One agent CLI's line protocol: each line of its stdout becomes chat updates.
protocol AgentLineParser {
    mutating func consume(_ line: String) -> [AgentUpdate]
    /// Messages the agent has read but not started on yet.
    var queuedTurns: Int { get }
    /// The process exited: close out whatever the parser was still holding.
    mutating func finish() -> [AgentUpdate]
}

extension AgentLineParser {
    mutating func finish() -> [AgentUpdate] { [] }
}

/// Turns Claude Code's `--output-format stream-json` lines (and the lines of its
/// session logs, which share the shape) into chat updates.
struct ClaudeStreamParser: AgentLineParser {
    /// Session logs include the user's own prompts; the live stream doesn't echo them.
    var includeUserText = false
    /// Messages Claude has read but not started on yet (from the last result).
    private(set) var queuedTurns = 0
    private var liveText = ""
    private static let liveID = "claude-live"
    /// Context window of the model in use, learned from the first result.
    private var contextWindow = 0
    private var contextUsed: Int?
    /// `total_cost_usd` adds up over the process, which can run several turns.
    private var costSoFar = 0.0
    /// Live stream (`--replay-user-messages`) emits an `isReplay: true` user line once
    /// Claude actually starts consuming our prompt; any empty `result` before that is
    /// Claude flushing a stale resume `task_notification`, not the end of our turn.
    private var sawUserReplay = false

    init(includeUserText: Bool = false) {
        self.includeUserText = includeUserText
    }

    mutating func consume(_ line: String) -> [AgentUpdate] {
        guard let event = JSONValue.parse(line), let type = event["type"]?.string else { return [] }
        if event["isSidechain"]?.bool == true || event["isMeta"]?.bool == true { return [] }

        switch type {
        case "system":
            if event["subtype"]?.string == "init", let id = event["session_id"]?.string {
                var updates: [AgentUpdate] = [.session(id: id, model: event["model"]?.string, cwd: event["cwd"]?.string)]
                let terminalOnly = Set((event["terminal_slash_commands"]?.array ?? []).compactMap(\.string))
                let names = (event["slash_commands"]?.array ?? []).compactMap(\.string).filter { !terminalOnly.contains($0) }
                if !names.isEmpty {
                    updates.append(.commands(names: names, skills: (event["skills"]?.array ?? []).compactMap(\.string)))
                }
                return updates
            }
            return []

        case "stream_event":
            return streamEvent(event["event"])

        case "assistant":
            let messageID = event["message"]?["id"]?.string ?? event["uuid"]?.string ?? UUID().uuidString
            var updates: [AgentUpdate] = []
            // What this request sent: the context in use, as Claude Code counts it.
            if !includeUserText, let usage = event["message"]?["usage"], let input = usage["input_tokens"]?.int {
                let cacheRead: Int = usage["cache_read_input_tokens"]?.int ?? 0
                let cacheWrite: Int = usage["cache_creation_input_tokens"]?.int ?? 0
                let used = input + cacheRead + cacheWrite
                // Newer Claude Code sends zeros here; the real figure comes on message_delta.
                if used > 0, used != contextUsed {
                    contextUsed = used
                    updates.append(.context(AgentContextUsage(used: used, limit: contextWindow)))
                }
            }
            for (index, block) in (event["message"]?["content"]?.array ?? []).enumerated() {
                switch block["type"]?.string {
                case "text":
                    let text = block["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !text.isEmpty else { continue }
                    updates.append(.remove(Self.liveID))
                    liveText = ""
                    updates.append(.upsert(AgentItem(id: "\(messageID)-\(index)-\(text.hashValue)", kind: .text(text))))
                case "thinking":
                    let text = block["thinking"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !text.isEmpty else { continue }
                    updates.append(.upsert(AgentItem(id: "\(messageID)-\(index)-thinking", kind: .thinking(text))))
                case "tool_use":
                    guard let id = block["id"]?.string else { continue }
                    let tool = Self.describeTool(name: block["name"]?.string ?? "tool", input: block["input"] ?? .null)
                    updates.append(.upsert(AgentItem(id: id, kind: .tool(tool))))
                default:
                    continue
                }
            }
            return updates

        case "user":
            let content = event["message"]?["content"]
            if event["isReplay"]?.bool == true {
                sawUserReplay = true
                let text = content?.string ?? (content?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n")
                return [.pickedUp(text)]
            }
            if let text = content?.string {
                return userText(text, id: event["uuid"]?.string)
            }
            var updates: [AgentUpdate] = []
            for block in content?.array ?? [] {
                switch block["type"]?.string {
                case "tool_result":
                    guard let id = block["tool_use_id"]?.string else { continue }
                    updates.append(.toolResult(id: id, output: Self.flatten(block["content"]), failed: block["is_error"]?.bool == true,
                                               images: Self.images(in: block["content"])))
                case "text":
                    updates += userText(block["text"]?.string ?? "", id: event["uuid"]?.string)
                default:
                    continue
                }
            }
            return updates

        // --permission-prompt-tool stdio: Claude asks before a tool outside the mode, and
        // AskUserQuestion always asks. It waits until the answer comes back on stdin.
        case "control_request":
            guard let requestID = event["request_id"]?.string, let request = event["request"] else { return [] }
            guard request["subtype"]?.string == "can_use_tool", let tool = request["tool_name"]?.string else {
                let error: JSONValue = ["type": "control_response",
                                        "response": ["subtype": "error", "request_id": .string(requestID), "error": "Not supported by Conch"]]
                return [.reply(error.jsonString)]
            }
            let input = request["input"] ?? .object([:])
            if tool == "AskUserQuestion" {
                let questions = (input["questions"]?.array ?? []).compactMap { question -> AgentQuestion? in
                    guard let text = question["question"]?.string else { return nil }
                    let options = (question["options"]?.array ?? []).compactMap { option in
                        option["label"]?.string.map { AgentQuestion.Option(label: $0, description: option["description"]?.string ?? "") }
                    }
                    return AgentQuestion(id: text, header: question["header"]?.string ?? "", text: text, options: options,
                                         multiSelect: question["multiSelect"]?.bool ?? false, allowsOther: true, isSecret: false)
                }
                return [.decision(AgentDecision(id: requestID, kind: .questions(questions), input: input))]
            }
            let approval = AgentApproval(tool: Self.describeTool(name: tool, input: input), reason: request["description"]?.string,
                                         isPlan: tool == "ExitPlanMode", toolName: tool)
            return [.decision(AgentDecision(id: requestID, kind: .approval(approval), input: input))]

        case "prompt_suggestion":
            let text = event["suggestion"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? [] : [.promptSuggestion(text)]

        case "control_cancel_request":
            return event["request_id"]?.string.map { [.decisionResolved($0)] } ?? []

        case "result":
            var updates: [AgentUpdate] = [.remove(Self.liveID)]
            queuedTurns = event["queued_turn_count"]?.int ?? 0
            if case .object(let models)? = event["modelUsage"],
               let window = models.values.compactMap({ $0["contextWindow"]?.int }).max(), window > 0 {
                contextWindow = window
                if let contextUsed { updates.append(.context(AgentContextUsage(used: contextUsed, limit: window))) }
            }
            var denied: [String] = []
            for name in (event["permission_denials"]?.array ?? []).compactMap({ $0["tool_name"]?.string }) where !denied.contains(name) {
                denied.append(name)
            }
            if !denied.isEmpty { updates.append(.denied(denied)) }
            let isError = event["is_error"]?.bool == true
            let numTurns = event["num_turns"]?.int
            let stopReason = event["stop_reason"]?.string
            let originKind = event["origin"]?["kind"]?.string
            let resultText = event["result"]?.string ?? ""
            // Claude Code resuming a session with an unfinished background task emits an
            // empty `result` (`num_turns: 0, stop_reason: null, origin.kind: "task-notification"`)
            // before reading the user's actual prompt. Treating it as `.finished` would close
            // stdin prematurely, mark the chat idle, and let the next send spawn a duplicate run.
            let isTaskNotificationPreResult = originKind == "task-notification" && (numTurns ?? 0) == 0
            let isPrePromptEmptyResult = !includeUserText && !sawUserReplay && numTurns == 0
                && (stopReason == nil || stopReason?.isEmpty == true) && resultText.isEmpty
            if !isError && (isTaskNotificationPreResult || isPrePromptEmptyResult) {
                if let total = event["total_cost_usd"]?.number { costSoFar = total }
                return updates
            }
            if isError {
                let message = event["result"]?.string ?? (event["errors"]?.array?.compactMap(\.string).joined(separator: "\n")) ?? String(localized: "出错了")
                updates.append(.finished(summary: nil, error: message))
            } else {
                if let m = turnMetrics(of: event), !m.isEmpty { updates.append(.metrics(m)) }
                updates.append(.finished(summary: summary(of: event), error: nil))
            }
            if let total = event["total_cost_usd"]?.number { costSoFar = total }
            return updates

        default:
            return []
        }
    }

    private mutating func streamEvent(_ event: JSONValue?) -> [AgentUpdate] {
        guard let event else { return [] }
        switch event["type"]?.string {
        case "message_start", "content_block_start":
            if !liveText.isEmpty {
                liveText = ""
                return [.remove(Self.liveID)]
            }
            return []
        case "message_delta":
            // Claude Code 2.1.x reports the request's real usage here; message_start and
            // the assistant message carry zeros, so this is the only live source for the ring.
            guard !includeUserText, let usage = event["usage"], let input = usage["input_tokens"]?.int else { return [] }
            let used = input + (usage["cache_read_input_tokens"]?.int ?? 0) + (usage["cache_creation_input_tokens"]?.int ?? 0)
            guard used > 0, used != contextUsed else { return [] }
            contextUsed = used
            return [.context(AgentContextUsage(used: used, limit: contextWindow))]
        case "content_block_delta":
            guard event["delta"]?["type"]?.string == "text_delta", let delta = event["delta"]?["text"]?.string else { return [] }
            liveText += delta
            return [.upsert(AgentItem(id: Self.liveID, kind: .text(liveText)))]
        default:
            return []
        }
    }

    private func userText(_ text: String, id: String?) -> [AgentUpdate] {
        guard includeUserText else { return [] }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Slash-command plumbing and system reminders, not something the user typed.
        guard !trimmed.isEmpty, !AgentPrompt.isInjected(trimmed), !trimmed.hasPrefix("Caveat:"),
              !trimmed.hasPrefix("[Request interrupted") else { return [] }
        return AgentAttachmentPrompt.items(for: trimmed, id: id ?? UUID().uuidString).map { .upsert($0) }
    }

    /// Duration, model requests, this turn's tokens as billed, and its cost.
    private func summary(of event: JSONValue) -> String? {
        var parts: [String] = []
        if let ms = event["duration_ms"]?.int, ms > 0 { parts.append(formatDuration(ms)) }
        if let turns = event["num_turns"]?.int, turns > 1 { parts.append(String(localized: "\(turns) 轮")) }
        if let usage = event["usage"] {
            // Per turn; `input_tokens` excludes the cache.
            let bill = AgentTokenBill(input: usage["input_tokens"]?.int ?? 0, cacheRead: usage["cache_read_input_tokens"]?.int ?? 0,
                                      cacheWrite: usage["cache_creation_input_tokens"]?.int ?? 0, output: usage["output_tokens"]?.int ?? 0)
            if !bill.isEmpty { parts.append(bill.summary) }
        }
        if let total = event["total_cost_usd"]?.number, total - costSoFar > 0 { parts.append(String(format: "$%.3f", total - costSoFar)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func turnMetrics(of event: JSONValue) -> AgentTurnMetrics? {
        guard let usage = event["usage"] else { return nil }
        let input = usage["input_tokens"]?.int ?? 0
        let cacheRead = usage["cache_read_input_tokens"]?.int ?? 0
        let cacheWrite = usage["cache_creation_input_tokens"]?.int ?? 0
        let output = usage["output_tokens"]?.int ?? 0
        let totalInput = input + cacheRead + cacheWrite
        let durationMs = event["duration_api_ms"]?.int ?? event["duration_ms"]?.int ?? 0
        let tps: Double? = (output > 0 && durationMs >= 100) ? (Double(output) / (Double(durationMs) / 1000.0)) : nil
        return AgentTurnMetrics(
            tps: tps,
            ttftSeconds: nil,
            cacheReadTokens: cacheRead,
            totalInputTokens: totalInput,
            outputTokens: output
        )
    }

    /// Inline images in a tool result (base64 blocks), at most four; history logs
    /// have them stripped (AgentScripts.history), so this only fills in live.
    /// Data arrives on the main actor, so cap each block before decoding it: a 2 MB
    /// base64 string (~1.5 MB image) is plenty for a thumbnail and keeps a huge
    /// screenshot from freezing the chat while it decodes.
    static func images(in content: JSONValue?) -> [Data] {
        (content?.array ?? []).lazy
            .filter { $0["type"]?.string == "image" }
            .compactMap { $0["source"]?["data"]?.string }
            .filter { $0.utf8.count <= 2 << 20 }
            .compactMap { Data(base64Encoded: $0) }
            .prefix(4)
            .map { $0 }
    }

    static func flatten(_ content: JSONValue?) -> String {
        if let text = content?.string { return text.clipped(to: 6000) }
        let pieces = (content?.array ?? []).compactMap { block -> String? in
            if let text = block["text"]?.string { return text }
            if block["type"]?.string == "image" { return String(localized: "［图片］") }
            return nil
        }
        return pieces.joined(separator: "\n").clipped(to: 6000)
    }

    /// The control_response that answers a can_use_tool request.
    static func reply(to decision: AgentDecision, with answer: AgentDecisionAnswer) -> String {
        let response: JSONValue
        switch answer {
        case .answers(let answers):
            // Keyed by question text; several choices joined, as Claude Code's own picker does.
            var input: [String: JSONValue] = [:]
            if case .object(let original) = decision.input { input = original }
            input["answers"] = .object(answers.mapValues { .string($0.joined(separator: ", ")) })
            response = ["behavior": "allow", "updatedInput": .object(input)]
        case .allow:
            response = ["behavior": "allow", "updatedInput": decision.input]
        case .deny:
            var isPlan = false
            if case .approval(let approval) = decision.kind { isPlan = approval.isPlan }
            response = ["behavior": "deny",
                        "message": isPlan ? "The user wants to keep refining the plan before any changes are made. Ask what to change."
                                          : "The user declined this. Don't retry it; ask what they would like instead."]
        }
        let message: JSONValue = ["type": "control_response",
                                  "response": ["subtype": "success", "request_id": .string(decision.id), "response": response]]
        return message.jsonString
    }

    static func describeTool(name: String, input: JSONValue) -> AgentTool {
        let path = input["file_path"]?.string ?? input["notebook_path"]?.string ?? input["path"]?.string ?? ""
        switch name {
        case "Bash":
            let description = input["description"]?.string ?? ""
            return AgentTool(name: name, symbol: "terminal", title: description.isEmpty ? String(localized: "运行命令") : description,
                             subject: input["command"]?.string ?? "")
        case "BashOutput", "KillShell", "KillBash", "Monitor":
            return AgentTool(name: name, symbol: "terminal", title: String(localized: "查看后台命令"), subject: input["bash_id"]?.string ?? input["shell_id"]?.string ?? "")
        case "Read":
            return AgentTool(name: name, symbol: "doc.text", title: String(localized: "读取"), subject: shortPath(path))
        case "Write":
            return AgentTool(name: name, symbol: "doc.badge.plus", title: String(localized: "写入"), subject: shortPath(path),
                             body: input["content"]?.string?.clipped(to: 3000))
        case "Edit":
            return AgentTool(name: name, symbol: "pencil", title: String(localized: "编辑"), subject: shortPath(path),
                             body: diff(old: input["old_string"]?.string ?? "", new: input["new_string"]?.string ?? ""), isDiff: true)
        case "MultiEdit":
            let edits = (input["edits"]?.array ?? []).map { diff(old: $0["old_string"]?.string ?? "", new: $0["new_string"]?.string ?? "") }
            return AgentTool(name: name, symbol: "pencil", title: String(localized: "编辑"), subject: shortPath(path),
                             body: edits.joined(separator: "\n⋯\n"), isDiff: true)
        case "NotebookEdit":
            return AgentTool(name: name, symbol: "pencil", title: String(localized: "编辑笔记本"), subject: shortPath(path),
                             body: input["new_source"]?.string?.clipped(to: 3000))
        case "Grep":
            let scope = path.isEmpty ? "" : " · \(shortPath(path))"
            return AgentTool(name: name, symbol: "magnifyingglass", title: String(localized: "搜索"), subject: (input["pattern"]?.string ?? "") + scope)
        case "Glob":
            return AgentTool(name: name, symbol: "folder", title: String(localized: "查找文件"), subject: input["pattern"]?.string ?? "")
        case "LS":
            return AgentTool(name: name, symbol: "folder", title: String(localized: "列出目录"), subject: shortPath(path))
        case "WebFetch":
            return AgentTool(name: name, symbol: "globe", title: String(localized: "打开网页"), subject: input["url"]?.string ?? "")
        case "WebSearch":
            return AgentTool(name: name, symbol: "globe", title: String(localized: "搜索网页"), subject: input["query"]?.string ?? "")
        case "TodoWrite":
            return AgentTool(name: name, symbol: "checklist", title: String(localized: "更新待办"), subject: "", body: todoList(input["todos"]))
        case "Task", "Agent":
            return AgentTool(name: name, symbol: "person.2", title: String(localized: "子任务"), subject: input["description"]?.string ?? "",
                             body: input["prompt"]?.string?.clipped(to: 1500))
        case "AskUserQuestion":
            let questions = (input["questions"]?.array ?? []).compactMap { $0["question"]?.string }
            return AgentTool(name: name, symbol: "questionmark.bubble", title: String(localized: "提问"), subject: questions.joined(separator: "；"))
        case "ExitPlanMode":
            return AgentTool(name: name, symbol: "list.bullet.clipboard", title: String(localized: "计划"), subject: "", body: input["plan"]?.string)
        default:
            let compact = input.jsonString
            return AgentTool(name: name, symbol: "wrench.and.screwdriver", title: name.replacingOccurrences(of: "mcp__", with: ""),
                             subject: compact == "{}" ? "" : compact.clipped(to: 200))
        }
    }

    private static func todoList(_ todos: JSONValue?) -> String {
        (todos?.array ?? []).map { todo in
            let mark = switch todo["status"]?.string {
            case "completed": "☑"
            case "in_progress": "◐"
            default: "☐"
            }
            return "\(mark) \(todo["content"]?.string ?? "")"
        }.joined(separator: "\n")
    }

    static func diff(old: String, new: String) -> String {
        let removed = old.isEmpty ? [] : old.components(separatedBy: "\n").map { "- \($0)" }
        let added = new.isEmpty ? [] : new.components(separatedBy: "\n").map { "+ \($0)" }
        return (removed + added).joined(separator: "\n").clipped(to: 4000)
    }

    static func shortPath(_ path: String) -> String {
        let parts = path.split(separator: "/")
        return parts.count > 3 ? "…/" + parts.suffix(3).joined(separator: "/") : path
    }
}

/// Codex's session logs (`~/.codex/sessions/…/rollout-*.jsonl`); live runs go through
/// CodexAppServerSession.
enum CodexRollout {
    /// `/bin/zsh -lc 'npm test'` → `npm test`
    static func unwrapShell(_ command: String) -> String {
        for prefix in ["/bin/zsh -lc ", "/bin/bash -lc ", "bash -lc ", "zsh -lc ", "/bin/sh -c "] where command.hasPrefix(prefix) {
            var rest = String(command.dropFirst(prefix.count))
            if rest.count >= 2, let first = rest.first, first == "'" || first == "\"", rest.last == first {
                rest = String(rest.dropFirst().dropLast())
            }
            return rest
        }
        return command
    }

    /// Replays a Codex rollout file (`~/.codex/sessions/…/rollout-*.jsonl`).
    static func history(_ lines: [Substring]) -> [AgentItem] {
        var items: [AgentItem] = []
        var toolIndex: [String: Int] = [:]
        for (number, line) in lines.enumerated() {
            guard let entry = JSONValue.parse(String(line)), let payload = entry["payload"] else { continue }
            let id = "h\(number)"
            switch (entry["type"]?.string, payload["type"]?.string) {
            case ("response_item", "message"):
                // Present in every Codex version (the event_msg forms changed in 0.15x).
                let text = (payload["content"]?.array ?? []).compactMap { $0["text"]?.string }
                    // Codex wraps each attached image in <image name=… path=…> … </image> text parts.
                    .filter { !($0.hasPrefix("<image ") && $0.hasSuffix(">")) && $0 != "</image>" }
                    .joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                switch payload["role"]?.string {
                case "user" where !AgentPrompt.isInjected(text): items += AgentAttachmentPrompt.items(for: text, id: id)
                case "assistant": items.append(AgentItem(id: id, kind: .text(text)))
                default: continue
                }
            case ("response_item", "function_call"), ("response_item", "custom_tool_call"), ("response_item", "local_shell_call"):
                let arguments = payload["arguments"]?.string.flatMap(JSONValue.parse) ?? payload["input"] ?? payload["action"] ?? .null
                let command: String = {
                    if let cmd = arguments["cmd"]?.string ?? arguments["command"]?.string { return cmd }
                    if let parts = arguments["command"]?.array { return unwrapShell(parts.compactMap(\.string).joined(separator: " ")) }
                    return payload["input"]?.string?.clipped(to: 300) ?? ""
                }()
                let name = payload["name"]?.string ?? "shell"
                var tool = AgentTool(name: name, symbol: name.contains("patch") ? "pencil" : "terminal",
                                     title: name.contains("patch") ? String(localized: "修改文件") : String(localized: "运行命令"), subject: command)
                tool.state = .done
                if let callID = payload["call_id"]?.string { toolIndex[callID] = items.count }
                items.append(AgentItem(id: id, kind: .tool(tool)))
            case ("response_item", "function_call_output"), ("response_item", "custom_tool_call_output"):
                guard let callID = payload["call_id"]?.string, let index = toolIndex[callID],
                      case .tool(var tool) = items[index].kind else { continue }
                var output = payload["output"]?.string ?? payload["output"]?["output"]?.string ?? ""
                // Recorded shell output starts with a "Chunk ID / Wall time / …" preamble.
                if output.hasPrefix("Chunk ID:"), let body = output.range(of: "\nOutput:\n") {
                    output = String(output[body.upperBound...])
                }
                tool.output = output.clipped(to: 4000)
                items[index].kind = .tool(tool)
            default:
                continue
            }
        }
        return items
    }
}

func formatDuration(_ milliseconds: Int) -> String {
    let seconds = milliseconds / 1000
    if seconds < 60 { return String(localized: "\(max(seconds, 1)) 秒") }
    return String(localized: "\(seconds / 60) 分 \(seconds % 60) 秒")
}

func formatTokens(_ count: Int) -> String {
    if count >= 999_950 { return String(format: "%.1fM", Double(count) / 1_000_000) }
    if count >= 1000 { return String(format: "%.1fk", Double(count) / 1000) }
    return "\(count)"
}

// MARK: - Antigravity (`agy --output-format stream-json`)

/// Lines look like `{"event":"init","conversation_id":…}`,
/// `{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":…}}`
/// and a final `{"event":"result","result":{"status":"SUCCESS",…}}`.
struct AgyStreamParser: AgentLineParser {
    var queuedTurns: Int { 0 }
    private var text = ""
    /// 每轮一个新实例，id 必须唯一，否则新回复会覆盖上一轮的气泡
    private let textID = UUID().uuidString
    private var currentStep = -1

    // ACP JSON-RPC 流式状态（供 followAttached 接入正在运行的 `agy acp --stdio` 使用）
    private var seenSessionID: String?
    private var liveUser = ""
    private var liveThought = ""
    private var liveThoughtID: String?
    private var liveText = ""
    private var liveTextID: String?
    private var segmentCounter = 0
    private var acpTools: [String: AgentTool] = [:]
    /// 本轮主 prompt 是否已开始产生 session/update（设置类辅助请求出错不应结束整轮）。
    private var promptActive = false

    mutating func consume(_ line: String) -> [AgentUpdate] {
        guard let event = JSONValue.parse(line) else { return [] }
        // 新版 `agy acp --stdio`（JSON-RPC 2.0）
        if event["jsonrpc"]?.string == "2.0" {
            return consumeAcp(event)
        }
        // 兼容旧版 CLI 事件流
        guard let name = event["event"]?.string else { return [] }
        switch name {
        case "init":
            guard let id = event["conversation_id"]?.string else { return [] }
            return [.session(id: id, model: event["init"]?["model"]?.string, cwd: event["init"]?["cwd"]?.string)]
        case "step_update":
            guard let step = event["step_update"] else { return [] }
            let index = step["step_index"]?.int ?? 0
            if step["step_type"]?.string == "tool" {
                let info = step["tool_info"]
                var tool = Self.describeAgyTool(step["tool_name"]?.string ?? "", params: info?["parameters"])
                if step["state"]?.string == "DONE" {
                    tool.state = .done
                    tool.output = info?["output"]?.string
                }
                return [.upsert(AgentItem(id: textID + "-tool-\(index)", kind: .tool(tool)))]
            }
            guard step["step_type"]?.string == "agent_response", let delta = step["text_delta"]?.string else { return [] }
            if index != currentStep { currentStep = index; text = "" }
            text += delta
            return [.upsert(AgentItem(id: textID + "-step-\(index)", kind: .text(text.trimmingCharacters(in: .whitespacesAndNewlines))))]
        case "result":
            guard let result = event["result"] else { return [] }
            let status = result["status"]?.string ?? ""
            let error = status == "SUCCESS" ? nil : (result["error"]?.string ?? status)
            return [.finished(summary: nil, error: error)]
        default:
            return []
        }
    }

    mutating func finish() -> [AgentUpdate] {
        flushUserIfNeeded()
    }

    private mutating func flushUserIfNeeded() -> [AgentUpdate] {
        let trimmed = liveUser.trimmingCharacters(in: .whitespacesAndNewlines)
        liveUser = ""
        guard !trimmed.isEmpty, !AgentPrompt.isInjected(trimmed) else { return [] }
        segmentCounter += 1
        return AgentAttachmentPrompt.items(for: trimmed, id: "\(textID)-u-\(segmentCounter)").map { .upsert($0) }
    }

    private mutating func consumeAcp(_ message: JSONValue) -> [AgentUpdate] {
        var updates: [AgentUpdate] = []
        if let method = message["method"]?.string {
            guard method == "session/update", let params = message["params"], let update = params["update"] else {
                return []
            }
            if seenSessionID == nil, let sid = params["sessionId"]?.string, !sid.isEmpty {
                seenSessionID = sid
                updates.append(.session(id: sid, model: nil, cwd: nil))
            }
            switch update["sessionUpdate"]?.string {
            case "user_message_chunk":
                promptActive = true
                liveThoughtID = nil
                liveThought = ""
                liveTextID = nil
                liveText = ""
                if let piece = update["content"]?["text"]?.string {
                    liveUser += piece
                }
            case "agent_thought_chunk":
                promptActive = true
                updates += flushUserIfNeeded()
                liveTextID = nil
                liveText = ""
                guard let piece = update["content"]?["text"]?.string, !piece.isEmpty else { return updates }
                if liveThoughtID == nil {
                    segmentCounter += 1
                    liveThoughtID = "\(textID)-think-\(segmentCounter)"
                }
                liveThought += piece
                let shown = liveThought.trimmingCharacters(in: .whitespacesAndNewlines)
                if !shown.isEmpty, let id = liveThoughtID {
                    updates.append(.upsert(AgentItem(id: id, kind: .thinking(shown))))
                }
            case "agent_message_chunk":
                promptActive = true
                updates += flushUserIfNeeded()
                liveThoughtID = nil
                liveThought = ""
                guard let piece = update["content"]?["text"]?.string, !piece.isEmpty else { return updates }
                if liveTextID == nil {
                    segmentCounter += 1
                    liveTextID = "\(textID)-msg-\(segmentCounter)"
                }
                liveText += piece
                let shown = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !shown.isEmpty, let id = liveTextID {
                    updates.append(.upsert(AgentItem(id: id, kind: .text(shown))))
                }
            case "tool_call", "tool_call_update":
                promptActive = true
                updates += flushUserIfNeeded()
                liveThoughtID = nil
                liveThought = ""
                liveTextID = nil
                liveText = ""
                guard let callID = update["toolCallId"]?.string else { return updates }
                let tool = AgyAcpSession.mergeTool(existing: acpTools[callID], update: update)
                acpTools[callID] = tool
                updates.append(.upsert(AgentItem(id: "\(textID)-tool-\(callID)", kind: .tool(tool))))
            case "usage_update":
                if let used = update["used"]?.int, used > 0 {
                    let rawLimit = update["size"]?.int ?? 0
                    let limit = (rawLimit > 0 && rawLimit <= 1_000_000) ? rawLimit : 512_000
                    updates.append(.context(AgentContextUsage(used: used, limit: limit)))
                }
            default:
                break
            }
            return updates
        }

        // JSON-RPC 响应（`session/new` / `session/resume` / `session/prompt`）
        guard let id = message["id"]?.int else { return [] }
        let errMessage = message["error"]?["message"]?.string ?? message["error"]?["data"]?.string
        if id == 2 {
            if let sid = message["result"]?["sessionId"]?.string, !sid.isEmpty {
                seenSessionID = sid
                let activeModel = message["result"]?["models"]?["currentModelId"]?.string
                updates.append(.session(id: sid, model: activeModel, cwd: nil))
            } else if let errMessage {
                updates.append(.finished(summary: nil, error: errMessage))
            }
            return updates
        }
        if let result = message["result"], result["stopReason"]?.string != nil {
            promptActive = false
            updates += flushUserIfNeeded()
            liveThoughtID = nil
            liveThought = ""
            liveTextID = nil
            liveText = ""
            updates.append(.finished(summary: nil, error: nil))
            return updates
        }
        if id >= 10, let errMessage {
            if promptActive {
                promptActive = false
                updates += flushUserIfNeeded()
                liveThoughtID = nil
                liveThought = ""
                liveTextID = nil
                liveText = ""
                updates.append(.finished(summary: nil, error: errMessage))
            } else {
                // 设置/辅助请求的错误不终止整轮，只在时间线提示。
                updates.append(.upsert(AgentItem(id: "\(textID)-agy-rpc-\(id)",
                                                  kind: .notice(errMessage, isError: true))))
            }
        }
        return updates
    }
}

extension AgyStreamParser {
    /// agy 的工具名 → 中文标题/图标/一行摘要（和 Claude 的卡片同风格，不铺 JSON）
    static func describeAgyTool(_ name: String, params: JSONValue?) -> AgentTool {
        let path = params?["path"]?.string ?? params?["file_path"]?.string ?? params?["TargetFile"]?.string ?? ""
        let title: String
        let symbol: String
        let subject: String
        switch name {
        case "run_command":
            title = String(localized: "运行命令"); symbol = "terminal"
            subject = params?["CommandLine"]?.string ?? ""
        case "view_file", "read_file", "read_resource":
            title = String(localized: "读取"); symbol = "doc.text"; subject = path
        case "write_to_file":
            title = String(localized: "写入"); symbol = "doc.badge.plus"; subject = path
        case "replace_file_content", "multi_replace_file_content", "sed_file":
            title = String(localized: "修改"); symbol = "square.and.pencil"; subject = path
        case "list_dir":
            title = String(localized: "列目录"); symbol = "folder"; subject = path
        case "grep_search", "find_by_name":
            title = String(localized: "搜索"); symbol = "magnifyingglass"
            subject = params?["Query"]?.string ?? params?["Pattern"]?.string ?? params?["query"]?.string ?? ""
        case "search_web", "read_url_content", "open_browser_url":
            title = String(localized: "联网查询"); symbol = "globe"
            subject = params?["query"]?.string ?? params?["Url"]?.string ?? params?["url"]?.string ?? ""
        case "generate_image":
            title = String(localized: "生成图片"); symbol = "photo"; subject = ""
        case "browser_subagent", "capture_browser_screenshot":
            title = String(localized: "浏览器"); symbol = "safari"; subject = ""
        case "invoke_subagent", "define_subagent":
            title = String(localized: "子代理"); symbol = "person.2"; subject = ""
        default:
            title = String(localized: "工具"); symbol = "wrench.and.screwdriver"; subject = name
        }
        return AgentTool(name: name, symbol: symbol, title: title, subject: subject)
    }
}

// MARK: - Pi (`pi -p --mode json`)

/// `{"type":"session","id":…}` opens the run; assistant turns end with
/// `{"type":"message_end","message":{"role":"assistant","content":[…]}}`.
struct PiStreamParser: AgentLineParser {
    var queuedTurns: Int { 0 }
    private var text = ""
    private let textID = UUID().uuidString

    mutating func consume(_ line: String) -> [AgentUpdate] {
        guard let event = JSONValue.parse(line), let type = event["type"]?.string else { return [] }
        switch type {
        case "session":
            guard let id = event["id"]?.string else { return [] }
            return [.session(id: id, model: event["model"]?.string, cwd: event["cwd"]?.string)]
        case "message_end":
            guard let message = event["message"], message["role"]?.string == "assistant" else { return [] }
            if let error = message["errorMessage"]?.string { return [.finished(summary: nil, error: error)] }
            let body = (message["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined()
            guard !body.isEmpty else { return [] }
            text = body
            return [.upsert(AgentItem(id: textID, kind: .text(body))), .finished(summary: nil, error: nil)]
        default:
            return []
        }
    }
}

// MARK: - DeepSeek Harness (`dsh --profile headless`)

/// Headless dsh prints plain text and exits; every line is assistant output.
struct DshTextParser: AgentLineParser {
    var queuedTurns: Int { 0 }
    private var text = ""
    private let textID = UUID().uuidString

    mutating func consume(_ line: String) -> [AgentUpdate] {
        if line.trimmingCharacters(in: .whitespaces) == "dsh: reasoning:" { return [] }
        text += (text.isEmpty ? "" : "\n") + line
        let shown = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !shown.isEmpty else { return [] }
        return [.upsert(AgentItem(id: textID, kind: .text(shown)))]
    }

    /// Headless dsh prints its reasoning first, then a blank line, then the answer.
    mutating func finish() -> [AgentUpdate] {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return [.finished(summary: nil, error: nil)] }
        guard let split = body.range(of: "\n\n") else {
            // 没有空行：退一步，找第一行含中文的作为正文起点
            let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
            if let index = lines.firstIndex(where: { $0.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } }) {
                let reasoning = lines[..<index].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                let answer = lines[index...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                var updates: [AgentUpdate] = [.remove(textID)]
                if !reasoning.isEmpty { updates.append(.upsert(AgentItem(id: textID + "-think", kind: .thinking(reasoning)))) }
                updates.append(.upsert(AgentItem(id: textID + "-answer", kind: .text(answer))))
                updates.append(.finished(summary: nil, error: nil))
                return updates
            }
            return [.remove(textID), .upsert(AgentItem(id: textID + "-answer", kind: .text(body))), .finished(summary: nil, error: nil)]
        }
        let reasoning = String(body[..<split.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let answer = String(body[split.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else {
            return [.remove(textID), .upsert(AgentItem(id: textID + "-answer", kind: .text(body))), .finished(summary: nil, error: nil)]
        }
        var updates: [AgentUpdate] = [.remove(textID)]
        if !reasoning.isEmpty { updates.append(.upsert(AgentItem(id: textID + "-think", kind: .thinking(reasoning)))) }
        updates.append(.upsert(AgentItem(id: textID + "-answer", kind: .text(answer))))
        updates.append(.finished(summary: nil, error: nil))
        return updates
    }
}

// MARK: - Freehand (`freehand -p ... --json`)

/// Freehand prints one JSON object per line: `session`, `text` / `reasoning` deltas,
/// `model_call`, `tool_start` / `tool_end`, `retry` / `compaction*`, and a final `result`.
struct FreehandStreamParser: AgentLineParser {
    var queuedTurns: Int { 0 }
    private var sessionID: String?
    private var text = ""
    private var reasoning = ""
    private var textSeq = 0
    private var reasoningSeq = 0
    /// One parser per run; the prefix keeps a second turn from overwriting the first.
    private let runID = UUID().uuidString
    private var textID: String { "freehand-\(runID)-text-\(textSeq)" }
    private var reasoningID: String { "freehand-\(runID)-thinking-\(reasoningSeq)" }
    private var running: [(id: String, name: String)] = []
    private var toolSeq = 0
    private var gotMetaContext = false
    /// Live local-model telemetry: TTFT and approximate streaming tok/s.
    private var callStartedAt: Date?
    private var firstTokenAt: Date?
    private var lastDeltaAt: Date?
    private var streamedTokens: Double = 0
    private var runStreamedTokens: Double = 0
    private var runGenSeconds: Double = 0
    private var lastMetricsEmitAt: Date?
    private var lastTTFT: Double?

    /// Estimate token count for streaming deltas: CJK/non-ASCII (~0.72 tok/char) vs ASCII (~0.27 tok/char).
    private static func estimateTokens(_ text: String) -> Double {
        var tokens = 0.0
        for scalar in text.unicodeScalars {
            tokens += scalar.isASCII ? 0.27 : 0.72
        }
        return tokens
    }

    private mutating func closeGenerationSegment(upTo end: Date? = nil) {
        if let first = firstTokenAt, let last = end ?? lastDeltaAt {
            let dt = last.timeIntervalSince(first)
            if dt > 0 { runGenSeconds += dt }
        }
        firstTokenAt = nil
        lastDeltaAt = nil
    }

    mutating func consume(_ line: String) -> [AgentUpdate] {
        guard let event = JSONValue.parse(line), let type = event["type"]?.string else { return [] }

        switch type {
        case "session":
            guard let id = event["id"]?.string, !id.isEmpty else { return [] }
            sessionID = id
            callStartedAt = Date()
            firstTokenAt = nil
            lastDeltaAt = nil
            streamedTokens = 0
            runStreamedTokens = 0
            runGenSeconds = 0
            lastMetricsEmitAt = nil
            return [.session(id: id, model: event["model"]?.string, cwd: nil)]

        case "model_call":
            // Start a fresh text/reasoning segment on each subsequent model call so paragraphs never glue together.
            closeGenerationSegment()
            if !text.isEmpty { text = ""; textSeq += 1 }
            if !reasoning.isEmpty { reasoning = ""; reasoningSeq += 1 }
            callStartedAt = Date()
            streamedTokens = 0
            lastMetricsEmitAt = nil
            return []

        case "text":
            guard let delta = event["delta"]?.string, !delta.isEmpty else { return [] }
            text += delta
            var updates: [AgentUpdate] = [.upsert(AgentItem(id: textID, kind: .text(text)))]
            if let m = recordStreamDelta(delta) { updates.append(.metrics(m)) }
            return updates

        case "reasoning":
            guard let delta = event["delta"]?.string, !delta.isEmpty else { return [] }
            reasoning += delta
            var updates: [AgentUpdate] = [.upsert(AgentItem(id: reasoningID, kind: .thinking(reasoning)))]
            if let m = recordStreamDelta(delta) { updates.append(.metrics(m)) }
            return updates

        case "tool_start":
            // A tool call ends the current generation segment; include tool-call JSON generation up to tool_start
            // so `runGenSeconds` aligns with `deltaOutput` (which includes tool_call tokens), while excluding tool runtime.
            closeGenerationSegment(upTo: Date())
            if !text.isEmpty { text = ""; textSeq += 1 }
            if !reasoning.isEmpty { reasoning = ""; reasoningSeq += 1 }
            let name = event["name"]?.string ?? "bash"
            let args = event["args"]
            let id = "freehand-\(runID)-tool-\(toolSeq)"
            toolSeq += 1
            running.append((id: id, name: name))
            let tool = Self.makeTool(name: name, args: args, state: .running)
            return [.upsert(AgentItem(id: id, kind: .tool(tool)))]

        case "tool_end":
            guard !running.isEmpty else { return [] }
            let name = event["name"]?.string
            let index = name.flatMap { n in running.firstIndex { $0.name == n } } ?? 0
            let entry = running.remove(at: index)
            let result = event["result"]?.string ?? ""
            return [.toolResult(id: entry.id, output: result, failed: Self.failed(result))]

        case "retry":
            let reason = event["error"]?.string ?? event["reason"]?.string ?? ""
            let msg = reason.isEmpty
                ? String(localized: "请求出错，正在重试…")
                : String(localized: "请求出错，正在重试：\(reason.prefix(120))")
            return [.upsert(AgentItem(id: "freehand-\(runID)-retry", kind: .notice(msg, isError: false)))]

        case "compaction_start":
            return [.upsert(AgentItem(id: "freehand-\(runID)-compact", kind: .notice(String(localized: "正在压缩上下文…"), isError: false)))]

        case "compaction":
            return [.upsert(AgentItem(id: "freehand-\(runID)-compact", kind: .notice(String(localized: "已压缩上下文"), isError: false)))]

        case "compaction_failed":
            let reason = event["error"]?.string ?? ""
            let msg = reason.isEmpty
                ? String(localized: "上下文压缩失败")
                : String(localized: "上下文压缩失败：\(reason.prefix(120))")
            return [.upsert(AgentItem(id: "freehand-\(runID)-compact", kind: .notice(msg, isError: false)))]

        case "conch_meta":
            let used = event["last_context_tokens"]?.int ?? 0
            let limit = event["context_window"]?.int ?? 0
            guard used > 0 else { return [] }
            gotMetaContext = true
            return [.context(AgentContextUsage(used: used, limit: limit))]

        case "result":
            var updates: [AgentUpdate] = [.remove("freehand-\(runID)-retry")]
            let status = event["status"]?.string ?? ""
            let summary = event["summary"]?.string
            let failed = status == "error" || status == "stopped_usage_limit"
            if let sid = sessionID, let model = event["model"]?.string, !model.isEmpty {
                updates.append(.session(id: sid, model: model, cwd: nil))
            }
            // Close any tool still marked running if the turn ended abruptly.
            for leftover in running {
                updates.append(.toolResult(id: leftover.id, output: "", failed: failed))
            }
            running.removeAll()
            if !failed, text.isEmpty, let summary, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                text = summary
                updates.append(.upsert(AgentItem(id: textID, kind: .text(text))))
            }
            closeGenerationSegment()
            if let usage = event["usage"] {
                let input = usage["input_tokens"]?.int ?? usage["prompt_tokens"]?.int ?? 0
                let cached = usage["cached_tokens"]?.int
                    ?? usage["cache_read_input_tokens"]?.int
                    ?? usage["prompt_cache_hit_tokens"]?.int
                    ?? usage["prompt_tokens_details"]?["cached_tokens"]?.int
                    ?? 0
                let output = usage["output_tokens"]?.int ?? usage["completion_tokens"]?.int ?? 0
                let calls = usage["model_calls"]?.int ?? 0
                if input > 0 || output > 0 {
                    // Note: Freehand's `usage` is cumulative across the entire session, so exact
                    // delta-based TPS is computed in AgentRunController using `generationSeconds`.
                    let fallbackTPS: Double? = (runGenSeconds >= 0.15 && runStreamedTokens > 0)
                        ? (runStreamedTokens / runGenSeconds)
                        : nil
                    updates.append(.metrics(AgentTurnMetrics(
                        tps: fallbackTPS,
                        ttftSeconds: lastTTFT,
                        cacheReadTokens: cached,
                        totalInputTokens: input,
                        outputTokens: output,
                        generationSeconds: runGenSeconds > 0 ? runGenSeconds : nil
                    )))
                }
                // `usage.input_tokens` is cumulative across all model calls; only use it as a
                // fallback when there was a single call and `conch_meta` hasn't arrived yet.
                if !gotMetaContext, calls <= 1, input > 0 {
                    updates.append(.context(AgentContextUsage(used: input + output, limit: 0)))
                }
            }
            updates.append(.finished(summary: summary, error: failed ? (summary ?? status) : nil))
            return updates

        default:
            return []
        }
    }

    mutating func finish() -> [AgentUpdate] {
        guard !running.isEmpty else { return [] }
        let updates = running.map { AgentUpdate.toolResult(id: $0.id, output: "", failed: true) }
        running.removeAll()
        return updates
    }

    static func makeTool(name: String, args: JSONValue?, state: AgentTool.State) -> AgentTool {
        if name == "bash" {
            let command = args?["command"]?.string ?? ""
            let description = args?["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return AgentTool(
                name: name,
                symbol: "terminal",
                title: description.isEmpty ? String(localized: "运行命令") : description,
                subject: command,
                body: nil,
                state: state
            )
        }
        let subject: String = {
            if case .object(let dict)? = args {
                for key in ["path", "file", "query", "url", "command", "name", "id"] {
                    if let s = dict[key]?.string, !s.isEmpty { return s }
                }
                if let first = dict.values.compactMap(\.string).first(where: { !$0.isEmpty }) { return first }
            }
            return ""
        }()
        let body: String? = {
            guard let args, case .object(let dict) = args, !dict.isEmpty else { return nil }
            return args.jsonString.clipped(to: 4000)
        }()
        return AgentTool(
            name: name,
            symbol: "wrench.and.screwdriver",
            title: name,
            subject: subject,
            body: body,
            state: state
        )
    }

    /// Tracks TTFT and live streaming speed with CJK/ASCII-weighted token estimation.
    private mutating func recordStreamDelta(_ delta: String) -> AgentTurnMetrics? {
        let now = Date()
        let deltaTokens = Self.estimateTokens(delta)
        streamedTokens += deltaTokens
        runStreamedTokens += deltaTokens
        lastDeltaAt = now
        if firstTokenAt == nil {
            firstTokenAt = now
            if let started = callStartedAt {
                let ttft = max(0.05, now.timeIntervalSince(started))
                lastTTFT = ttft
                lastMetricsEmitAt = now
                return AgentTurnMetrics(tps: nil, ttftSeconds: ttft)
            }
            return nil
        }
        guard let first = firstTokenAt else { return nil }
        if let last = lastMetricsEmitAt, now.timeIntervalSince(last) < 0.5 { return nil }
        let elapsed = now.timeIntervalSince(first)
        guard elapsed > 0.25 else { return nil }
        lastMetricsEmitAt = now
        return AgentTurnMetrics(tps: streamedTokens / elapsed, ttftSeconds: lastTTFT)
    }

    /// `tool_end` ends with `[exit 0, 0.1s]`; anything but 0 means the command failed.
    static func failed(_ output: String) -> Bool {
        guard let range = output.range(of: "[exit ", options: [.caseInsensitive, .backwards]) else { return false }
        let digits = output[range.upperBound...].prefix { $0.isNumber }
        return !digits.isEmpty && digits != "0"
    }
}


// MARK: - Freehand transcripts

/// `~/.freehand/sessions/<id>/transcript.json`: `{"items":[{"role","content","reasoning_content","tool_calls","tool_call_id"}]}`.
/// User turns carry a `<context>` block (environment, AGENTS.md) and `[harness]` status lines; both are
/// machinery, not conversation, and are dropped here while tool calls and results are restored.
enum FreehandTranscript {
    static func items(from lines: [Substring]) -> [AgentItem] {
        let text = lines.joined(separator: "\n")
        guard let root = JSONValue.parse(text), let items = root["items"]?.array else { return [] }
        var out: [AgentItem] = []
        var toolIndexByCallID: [String: Int] = [:]

        for (index, item) in items.enumerated() {
            guard let role = item["role"]?.string else { continue }
            let content = item["content"]?.string ?? ""

            switch role {
            case "user":
                var body = content
                if let end = body.range(of: "</context>") { body = String(body[end.upperBound...]) }
                if let end = body.range(of: "</conch-client>") { body = String(body[end.upperBound...]) }
                body = body.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty, !body.hasPrefix("[harness]") else { continue }
                out.append(contentsOf: AgentAttachmentPrompt.items(for: body, id: "fh-history-\(index)-user"))

            case "assistant":
                let reasoning = item["reasoning_content"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !reasoning.isEmpty {
                    out.append(AgentItem(id: "fh-history-\(index)-think", kind: .thinking(reasoning)))
                }
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    out.append(AgentItem(id: "fh-history-\(index)-text", kind: .text(trimmed)))
                }
                for (tIdx, call) in (item["tool_calls"]?.array ?? []).enumerated() {
                    let callID = call["id"]?.string ?? "fh-history-\(index)-tool-\(tIdx)"
                    let fn = call["function"]
                    let name = fn?["name"]?.string ?? call["name"]?.string ?? "bash"
                    let rawArgs = fn?["arguments"] ?? call["arguments"]
                    let parsedArgs: JSONValue? = {
                        if let str = rawArgs?.string { return JSONValue.parse(str) }
                        return rawArgs
                    }()
                    let tool = FreehandStreamParser.makeTool(name: name, args: parsedArgs, state: .done)
                    toolIndexByCallID[callID] = out.count
                    out.append(AgentItem(id: callID, kind: .tool(tool)))
                }

            case "tool":
                let callID = item["tool_call_id"]?.string ?? ""
                if let idx = toolIndexByCallID[callID], case .tool(var tool) = out[idx].kind {
                    let output = content.clipped(to: 12000)
                    tool.output = output
                    tool.state = FreehandStreamParser.failed(content) ? .failed : .done
                    out[idx].kind = .tool(tool)
                }

            default:
                continue
            }
        }
        return out
    }

    /// Parses the last `[harness] turn N | context 31,708 / 262,144 tokens` line for the context ring.
    static func lastContext(from lines: [Substring]) -> AgentContextUsage? {
        let text = lines.joined(separator: "\n")
        guard let root = JSONValue.parse(text), let items = root["items"]?.array else { return nil }
        for item in items.reversed() {
            guard item["role"]?.string == "user",
                  let content = item["content"]?.string,
                  content.hasPrefix("[harness]"),
                  let match = content.firstMatch(of: /context\s+([0-9,]+)\s*\/\s*([0-9,]+)\s+tokens/) else { continue }
            let used = Int(match.1.replacingOccurrences(of: ",", with: "")) ?? 0
            let limit = Int(match.2.replacingOccurrences(of: ",", with: "")) ?? 0
            if used > 0 { return AgentContextUsage(used: used, limit: limit) }
        }
        return nil
    }
}
