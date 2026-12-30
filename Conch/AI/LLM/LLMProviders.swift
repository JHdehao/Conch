import Foundation

/// Serially gates a backend's whole request/response turn so a cancelled request
/// that is still winding down can't interleave history with the next request.
private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !busy {
                busy = true
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

/// Whether a 400 body actually says the service/model rejects images or PDFs,
/// rather than deleting all media on any unrelated 400.
private func isMediaUnsupported(_ detail: String) -> Bool {
    let text = detail.lowercased()
    let mentionsMedia = ["image", "vision", "pdf", "document", "media", "multimodal", "multi-modal",
                         "图片", "图像", "媒体", "文档"].contains { text.contains($0) }
    guard mentionsMedia else { return false }
    return ["support", "not accept", "doesn't", "does not", "cannot", "can't", "invalid",
            "unknown", "only text", "text-only", "not allowed", "unrecognized",
            "不支持", "仅支持", "无法"].contains { text.contains($0) }
}

// MARK: - Anthropic Messages API

final class AnthropicBackend: LLMBackend, @unchecked Sendable {
    private let config: AIConfiguration
    private let lock = NSLock()
    private let sendGate = AsyncGate()
    private var messages: [JSONValue] = []
    private var session = UUID().uuidString
    /// Incremented by `reset()`: a request from before the reset must not append to the new history.
    private var messageEpoch = 0
    /// Disabled automatically if a third-party Anthropic-compatible proxy rejects block-level cache_control.
    private var supportsBlockCache = true

    init(config: AIConfiguration) {
        self.config = config
    }

    private var isFirstParty: Bool {
        URL(string: config.baseURL)?.host?.hasSuffix("anthropic.com") == true
    }

    /// Claude models that take adaptive thinking. Opus 4.6–4.8 and Sonnet 4.6 don't think
    /// unless asked; the 5 family does by default, but saying so is harmless. Other
    /// models behind an Anthropic-style endpoint (MiniMax, Qwen…) get no thinking field.
    private var thinksAdaptively: Bool {
        config.model.lowercased().range(of: #"claude-(opus|sonnet|fable|mythos)-(5|4-6|4-7|4-8)"#, options: .regularExpression) != nil
    }

    func appendUser(_ text: String, attachments: [Attachment]) {
        let content: JSONValue = attachments.isEmpty
            ? .string(text)
            : AssistantAttachments.anthropicContent(AssistantAttachments.parts(text: text, attachments: attachments, nativePDF: true))
        lock.withLock {
            // Right after another user turn (tool results, or a request the user interrupted):
            // one user turn, since not every Anthropic-style service merges two in a row.
            if case .object(var last)? = messages.last, last["role"]?.string == "user",
               let blocks = last["content"]?.array ?? last["content"]?.string.map({ [["type": "text", "text": .string($0)]] }) {
                let extra = content.array ?? [["type": "text", "text": content]]
                last["content"] = .array(blocks + extra)
                messages[messages.count - 1] = .object(last)
            } else {
                messages.append(["role": "user", "content": content])
            }
            messages = AssistantAttachments.agingOut(messages, textType: "text")
        }
    }

    func appendAssistant(_ text: String) {
        lock.withLock { messages.append(["role": "assistant", "content": .string(text)]) }
    }

    var history: JSONValue {
        get { lock.withLock { .array(messages) } }
        set { lock.withLock { messages = newValue.array ?? [] } }
    }

    func appendToolResults(_ results: [ToolOutput]) {
        // All results for one assistant turn go back in a single user message.
        var blocks: [JSONValue] = results.map {
            ["type": "tool_result", "tool_use_id": .string($0.callID), "content": .string($0.content), "is_error": .bool($0.isError)]
        }
        // Screenshots follow the results as ordinary image blocks, where aging-out finds them.
        if let parts = AssistantAttachments.screenshotParts(results) {
            blocks += AssistantAttachments.anthropicContent(parts).array ?? []
        }
        lock.withLock {
            messages.append(["role": "user", "content": .array(blocks)])
            messages = AssistantAttachments.agingOut(messages, textType: "text")
        }
    }

    func reset() {
        lock.withLock {
            messages.removeAll()
            session = UUID().uuidString
            messageEpoch += 1
        }
    }

    func send(system: String, tools: [ToolSpec], onDelta: ReplyHandler?) async throws -> ModelTurn {
        await sendGate.acquire()
        defer { sendGate.release() }
        try Task.checkCancellation()
        return try await performSend(system: system, tools: tools, onDelta: onDelta)
    }

    private func performSend(system: String, tools: [ToolSpec], onDelta: ReplyHandler?) async throws -> ModelTurn {
        guard let url = URL(string: config.anthropicBaseURL + "/v1/messages") else { throw LLMError.invalidURL }

        let snapshot = lock.withLock { (messages, messageEpoch) }
        let history = snapshot.0
        let epoch = snapshot.1
        let useBlockCache = !isFirstParty && lock.withLock { supportsBlockCache }
        let systemPayload: JSONValue = useBlockCache
            ? .array([["type": "text", "text": .string(system), "cache_control": ["type": "ephemeral"]]])
            : .string(system)
        var body: [String: JSONValue] = [
            "model": .string(config.model),
            "max_tokens": 16000,
            "system": systemPayload,
            "messages": .array(history),
        ]
        if !tools.isEmpty {
            var encodedTools: [[String: JSONValue]] = tools.map {
                ["name": .string($0.name), "description": .string($0.description), "input_schema": $0.schema]
            }
            if useBlockCache, !encodedTools.isEmpty {
                encodedTools[encodedTools.count - 1]["cache_control"] = ["type": "ephemeral"]
            }
            body["tools"] = .array(encodedTools.map { .object($0) })
        }
        var headers = commonHeaders(config, session: lock.withLock { session })
        headers["x-api-key"] = config.apiKey
        headers["anthropic-version"] = "2023-06-01"
        if thinksAdaptively {
            body["thinking"] = ["type": "adaptive"]
        }
        if isFirstParty {
            // If a safety classifier declines, let the API retry on a fallback model.
            headers["anthropic-beta"] = "server-side-fallback-2026-07-01"
            body["fallbacks"] = "default"
            // The tools, system prompt and history repeat on every request; cache them.
            body["cache_control"] = ["type": "ephemeral"]
        }

        let metrics = TurnMetricsTracker()
        let response: JSONValue
        do {
            response = try await streamPost(url, headers: headers, body: .object(body), format: .anthropic, onDelta: metrics.wrap(onDelta))
        } catch LLMError.http(400, let detail) where useBlockCache && detail.lowercased().contains("cache") {
            guard lock.withLock({ messageEpoch == epoch }) else { throw CancellationError() }
            lock.withLock { supportsBlockCache = false }
            return try await performSend(system: system, tools: tools, onDelta: onDelta)
        } catch LLMError.http(400, let detail) where isMediaUnsupported(detail) && AssistantAttachments.containsMedia(lock.withLock { messages }) {
            guard lock.withLock({ messageEpoch == epoch }) else { throw CancellationError() }
            // Likely a model (MiniMax, Qwen…) that doesn't take images or PDFs.
            lock.withLock { messages = AssistantAttachments.withoutMedia(messages, textType: "text") }
            var turn = try await performSend(system: system, tools: tools, onDelta: onDelta)
            turn.notice = [AssistantAttachments.unsupportedNotice, turn.notice].compactMap { $0 }.joined(separator: "\n")
            return turn
        }
        guard let content = response["content"]?.array else { throw LLMError.badResponse }

        // Keep the full content (thinking blocks included) for the next request.
        let appended = lock.withLock { () -> Bool in
            guard messageEpoch == epoch else { return false }
            messages.append(["role": "assistant", "content": .array(content)])
            return true
        }
        guard appended else { throw CancellationError() }

        var turn = ModelTurn(text: "", toolCalls: [])
        for block in content {
            switch block["type"]?.string {
            case "text":
                turn.text += block["text"]?.string ?? ""
            case "thinking":
                turn.thinking += block["thinking"]?.string ?? ""
            case "tool_use":
                if let id = block["id"]?.string, let name = block["name"]?.string {
                    turn.toolCalls.append(ToolCall(id: id, name: name, input: block["input"] ?? [:]))
                }
            default:
                break
            }
        }
        if let usage = response["usage"], let input = usage["input_tokens"]?.int {
            // Split up: one long `?? 0` sum times out the type checker on slower Macs.
            let cacheRead: Int = usage["cache_read_input_tokens"]?.int ?? 0
            let cacheWrite: Int = usage["cache_creation_input_tokens"]?.int ?? 0
            let output: Int = usage["output_tokens"]?.int ?? 0
            let totalInput = input + cacheRead + cacheWrite
            turn.contextTokens = totalInput + output
            metrics.apply(to: &turn, inputTokens: totalInput, outputTokens: output, cacheReadTokens: cacheRead)
        } else {
            metrics.apply(to: &turn, inputTokens: nil, outputTokens: nil, cacheReadTokens: nil)
        }
        switch response["stop_reason"]?.string {
        case "refusal":
            turn.notice = String(localized: "模型拒绝了这个请求。换个说法试试。")
        case "max_tokens":
            turn.notice = String(localized: "回复太长被截断了。")
        default:
            break
        }
        return turn
    }
}

// MARK: - OpenAI-compatible Chat Completions

final class OpenAICompatibleBackend: LLMBackend, @unchecked Sendable {
    private let config: AIConfiguration
    private let lock = NSLock()
    private let sendGate = AsyncGate()
    private var messages: [JSONValue] = []
    private var session = UUID().uuidString
    private var messageEpoch = 0

    init(config: AIConfiguration) {
        self.config = config
    }

    func appendUser(_ text: String, attachments: [Attachment]) {
        // Chat Completions only takes images; PDFs go in as their text.
        let content: JSONValue = attachments.isEmpty
            ? .string(text)
            : AssistantAttachments.chatCompletionsContent(AssistantAttachments.parts(text: text, attachments: attachments, nativePDF: false))
        lock.withLock {
            messages.append(["role": "user", "content": content])
            messages = AssistantAttachments.agingOut(messages, textType: "text")
        }
    }

    func appendAssistant(_ text: String) {
        lock.withLock { messages.append(["role": "assistant", "content": .string(text)]) }
    }

    var history: JSONValue {
        get { lock.withLock { .array(messages) } }
        set { lock.withLock { messages = newValue.array ?? [] } }
    }

    func appendToolResults(_ results: [ToolOutput]) {
        lock.withLock {
            for result in results {
                messages.append(["role": "tool", "tool_call_id": .string(result.callID), "content": .string(result.content)])
            }
            // Tool messages only take text, so screenshots come as a user message after them.
            if let parts = AssistantAttachments.screenshotParts(results) {
                messages.append(["role": "user", "content": AssistantAttachments.chatCompletionsContent(parts)])
                messages = AssistantAttachments.agingOut(messages, textType: "text")
            }
        }
    }

    func reset() {
        lock.withLock {
            messages.removeAll()
            session = UUID().uuidString
            messageEpoch += 1
        }
    }

    func send(system: String, tools: [ToolSpec], onDelta: ReplyHandler?) async throws -> ModelTurn {
        await sendGate.acquire()
        defer { sendGate.release() }
        try Task.checkCancellation()
        return try await performSend(system: system, tools: tools, onDelta: onDelta)
    }

    private func performSend(system: String, tools: [ToolSpec], onDelta: ReplyHandler?) async throws -> ModelTurn {
        let base = config.baseURL.hasSuffix("/") ? String(config.baseURL.dropLast()) : config.baseURL
        guard let url = URL(string: base + "/chat/completions") else { throw LLMError.invalidURL }

        let snapshot = lock.withLock { (messages, messageEpoch) }
        let history = snapshot.0
        let epoch = snapshot.1
        var body: [String: JSONValue] = [
            "model": .string(config.model),
            "messages": .array([["role": "system", "content": .string(system)]] + history),
        ]
        if !tools.isEmpty {
            body["tools"] = .array(tools.map {
                ["type": "function", "function": ["name": .string($0.name), "description": .string($0.description), "parameters": $0.schema]]
            })
        }
        var headers = commonHeaders(config, session: lock.withLock { session })
        headers["Authorization"] = "Bearer \(config.apiKey)"
        let metrics = TurnMetricsTracker()
        let response: JSONValue
        do {
            response = try await streamPost(url, headers: headers, body: .object(body), format: .chatCompletions, onDelta: metrics.wrap(onDelta))
        } catch LLMError.http(400, let detail) where isMediaUnsupported(detail) && AssistantAttachments.containsMedia(history) {
            guard lock.withLock({ messageEpoch == epoch }) else { throw CancellationError() }
            // Text-only models (DeepSeek and others) reject image parts.
            lock.withLock { messages = AssistantAttachments.withoutMedia(messages, textType: "text") }
            var turn = try await performSend(system: system, tools: tools, onDelta: onDelta)
            turn.notice = [AssistantAttachments.unsupportedNotice, turn.notice].compactMap { $0 }.joined(separator: "\n")
            return turn
        }
        guard let choice = response["choices"]?.array?.first, let message = choice["message"] else {
            throw LLMError.badResponse
        }

        var stored = message
        if case .object(var object) = stored {
            // Some providers reject their own extra fields when echoed back. DeepSeek's
            // thinking mode needs reasoning_content returned alongside tool calls.
            object = object.filter { ["role", "content", "tool_calls", "reasoning_content"].contains($0.key) }
            if object["content"] == nil { object["content"] = .null }
            stored = .object(object)
        }
        let appended = lock.withLock { () -> Bool in
            guard messageEpoch == epoch else { return false }
            messages.append(stored)
            return true
        }
        guard appended else { throw CancellationError() }

        var turn = ModelTurn(text: message["content"]?.string ?? "", toolCalls: [])
        turn.thinking = message["reasoning_content"]?.string ?? message["reasoning"]?.string ?? ""
        for call in message["tool_calls"]?.array ?? [] {
            guard let id = call["id"]?.string, let function = call["function"], let name = function["name"]?.string else { continue }
            let arguments = function["arguments"]?.string.flatMap { JSONValue.parse($0) } ?? [:]
            turn.toolCalls.append(ToolCall(id: id, name: name, input: arguments))
        }
        if choice["finish_reason"]?.string == "length" { turn.notice = String(localized: "回复太长被截断了。") }
        if let usage = response["usage"] {
            let promptTokens = usage["prompt_tokens"]?.int
            let outputTokens = usage["completion_tokens"]?.int
            let cached = usage["prompt_tokens_details"]?["cached_tokens"]?.int
                ?? usage["prompt_cache_hit_tokens"]?.int
                ?? usage["cache_read_input_tokens"]?.int
                ?? usage["opencode"]?["tokens"]?["cache_read"]?.int
            turn.contextTokens = usage["total_tokens"]?.int
                ?? ((promptTokens ?? 0) + (outputTokens ?? 0) > 0 ? (promptTokens ?? 0) + (outputTokens ?? 0) : nil)
            metrics.apply(to: &turn, inputTokens: promptTokens, outputTokens: outputTokens, cacheReadTokens: cached)
        } else {
            metrics.apply(to: &turn, inputTokens: nil, outputTokens: nil, cacheReadTokens: nil)
        }
        return turn
    }
}

// MARK: - OpenAI Responses API

/// Stateless use of /responses: the whole input list is sent each time, so it
/// works with services that don't keep server-side conversation state.
final class OpenAIResponsesBackend: LLMBackend, @unchecked Sendable {
    private let config: AIConfiguration
    private let lock = NSLock()
    private let sendGate = AsyncGate()
    private var input: [JSONValue] = []
    private var session = UUID().uuidString
    private var messageEpoch = 0
    /// Off once a service turns down encrypted reasoning.
    private var carriesReasoning = true
    /// Off once a service (or a model that doesn't reason) turns down reasoning summaries.
    private var asksSummary = true

    init(config: AIConfiguration) {
        self.config = config
    }

    func appendUser(_ text: String, attachments: [Attachment]) {
        let content: JSONValue = attachments.isEmpty
            ? .string(text)
            : AssistantAttachments.responsesContent(AssistantAttachments.parts(text: text, attachments: attachments, nativePDF: true))
        lock.withLock {
            input.append(["role": "user", "content": content])
            input = AssistantAttachments.agingOut(input, textType: "input_text")
        }
    }

    func appendAssistant(_ text: String) {
        lock.withLock { input.append(["role": "assistant", "content": .string(text)]) }
    }

    var history: JSONValue {
        get { lock.withLock { .array(input) } }
        set { lock.withLock { input = newValue.array ?? [] } }
    }

    func appendToolResults(_ results: [ToolOutput]) {
        lock.withLock {
            for result in results {
                input.append(["type": "function_call_output", "call_id": .string(result.callID), "output": .string(result.content)])
            }
            // Not every Responses-style service takes images in a function output; a user message they all do.
            if let parts = AssistantAttachments.screenshotParts(results) {
                input.append(["role": "user", "content": AssistantAttachments.responsesContent(parts)])
                input = AssistantAttachments.agingOut(input, textType: "input_text")
            }
        }
    }

    func reset() {
        lock.withLock {
            input.removeAll()
            session = UUID().uuidString
            messageEpoch += 1
        }
    }

    func send(system: String, tools: [ToolSpec], onDelta: ReplyHandler?) async throws -> ModelTurn {
        await sendGate.acquire()
        defer { sendGate.release() }
        try Task.checkCancellation()
        return try await performSend(system: system, tools: tools, onDelta: onDelta)
    }

    private func performSend(system: String, tools: [ToolSpec], onDelta: ReplyHandler?) async throws -> ModelTurn {
        let base = config.baseURL.hasSuffix("/") ? String(config.baseURL.dropLast()) : config.baseURL
        guard let url = URL(string: base + "/responses") else { throw LLMError.invalidURL }

        let snapshot = lock.withLock { (input, messageEpoch) }
        let epoch = snapshot.1
        var body: [String: JSONValue] = [
            "model": .string(config.model),
            "instructions": .string(system),
            "input": .array(snapshot.0),
            "store": false,
        ]
        if !tools.isEmpty {
            // Not strict: strict mode would require every optional parameter.
            body["tools"] = .array(tools.map {
                ["type": "function", "name": .string($0.name), "description": .string($0.description), "parameters": $0.schema, "strict": false]
            })
        }
        var headers = commonHeaders(config, session: lock.withLock { session })
        headers["Authorization"] = "Bearer \(config.apiKey)"
        // Without stored state, the model's reasoning only survives between tool calls
        // if it comes back encrypted and is sent again, as Codex does.
        let reasoning = lock.withLock { carriesReasoning }
        if reasoning { body["include"] = ["reasoning.encrypted_content"] }
        // The reasoning itself is never shown; a summary of it is, when streaming.
        let summary = onDelta != nil && lock.withLock { asksSummary }
        if summary { body["reasoning"] = ["summary": "auto"] }
        let metrics = TurnMetricsTracker()
        let response: JSONValue
        do {
            response = try await streamPost(url, headers: headers, body: .object(body), format: .responses, onDelta: metrics.wrap(onDelta))
        } catch LLMError.http(400, let detail) where summary && (detail.contains("summar") || detail.contains("reasoning")) {
            guard lock.withLock({ messageEpoch == epoch }) else { throw CancellationError() }
            // If it was the encrypted reasoning after all, the retry ends up in the case below.
            lock.withLock { asksSummary = false }
            return try await performSend(system: system, tools: tools, onDelta: onDelta)
        } catch LLMError.http(400, let detail) where reasoning && (detail.contains("include") || detail.contains("encrypted")) {
            guard lock.withLock({ messageEpoch == epoch }) else { throw CancellationError() }
            lock.withLock {
                carriesReasoning = false
                input = input.filter { $0["type"]?.string != "reasoning" }
            }
            return try await performSend(system: system, tools: tools, onDelta: onDelta)
        } catch LLMError.http(400, let detail) where isMediaUnsupported(detail) && AssistantAttachments.containsMedia(lock.withLock { input }) {
            guard lock.withLock({ messageEpoch == epoch }) else { throw CancellationError() }
            lock.withLock { input = AssistantAttachments.withoutMedia(input, textType: "input_text") }
            var turn = try await performSend(system: system, tools: tools, onDelta: onDelta)
            turn.notice = [AssistantAttachments.unsupportedNotice, turn.notice].compactMap { $0 }.joined(separator: "\n")
            return turn
        }
        if let message = response["error"]?["message"]?.string { throw LLMError.http(200, message) }
        guard let output = response["output"]?.array else { throw LLMError.badResponse }

        var turn = ModelTurn(text: "", toolCalls: [])
        var replay: [JSONValue] = []
        for item in output {
            switch item["type"]?.string {
            case "message":
                let text = (item["content"]?.array ?? []).compactMap { part -> String? in
                    part["type"]?.string == "output_text" ? part["text"]?.string : nil
                }.joined()
                turn.text += text
                if !text.isEmpty { replay.append(["role": "assistant", "content": .string(text)]) }
            case "function_call":
                guard let callID = item["call_id"]?.string, let name = item["name"]?.string else { continue }
                let arguments = item["arguments"]?.string ?? "{}"
                turn.toolCalls.append(ToolCall(id: callID, name: name, input: JSONValue.parse(arguments) ?? [:]))
                // Replayed without server ids: with store=false they can't be looked up.
                replay.append(["type": "function_call", "call_id": .string(callID), "name": .string(name), "arguments": .string(arguments)])
            case "reasoning":
                let parts = (item["summary"]?.array ?? []) + (item["content"]?.array ?? [])
                let thought = parts.compactMap { $0["text"]?.string }.joined(separator: "\n\n")
                if !thought.isEmpty { turn.thinking += (turn.thinking.isEmpty ? "" : "\n\n") + thought }
                // Sent back as is (minus the server id, which can't be looked up with store=false).
                guard reasoning, let encrypted = item["encrypted_content"]?.string else { continue }
                replay.append(["type": "reasoning", "encrypted_content": .string(encrypted), "summary": item["summary"] ?? .array([])])
            default:
                continue
            }
        }
        let appended = lock.withLock { () -> Bool in
            guard messageEpoch == epoch else { return false }
            input += replay
            return true
        }
        guard appended else { throw CancellationError() }
        if let usage = response["usage"] {
            let inputTokens = usage["input_tokens"]?.int
            let outputTokens = usage["output_tokens"]?.int
            let cached = usage["input_tokens_details"]?["cached_tokens"]?.int
            turn.contextTokens = usage["total_tokens"]?.int
                ?? ((inputTokens ?? 0) + (outputTokens ?? 0) > 0 ? (inputTokens ?? 0) + (outputTokens ?? 0) : nil)
            metrics.apply(to: &turn, inputTokens: inputTokens, outputTokens: outputTokens, cacheReadTokens: cached)
        } else {
            metrics.apply(to: &turn, inputTokens: nil, outputTokens: nil, cacheReadTokens: nil)
        }
        if response["status"]?.string == "incomplete" {
            turn.notice = response["incomplete_details"]?["reason"]?.string == "max_output_tokens" ? String(localized: "回复太长被截断了。") : String(localized: "回复没有完整生成。")
        }
        return turn
    }
}
