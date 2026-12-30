import Foundation
#if os(iOS)
import UIKit
#endif

struct ToolSpec: Sendable {
    let name: String
    let description: String
    let schema: JSONValue
}

struct ToolCall: Sendable {
    let id: String
    let name: String
    let input: JSONValue
}

struct ToolOutput: Sendable {
    let callID: String
    let content: String
    let isError: Bool
    /// Pictures that go with the result (browser screenshots).
    var images: [ToolImage] = []
}

struct ToolImage: Sendable {
    let mediaType: String
    let base64: String
}

struct ModelTurn: Sendable {
    var text: String
    var toolCalls: [ToolCall]
    /// Set when the model stopped for a reason the user should hear about.
    var notice: String?
    /// The conversation's size after this reply: what the request sent plus the reply.
    var contextTokens: Int?
    /// Total input tokens reported for this turn (including cache read/write).
    var inputTokens: Int?
    /// Output tokens reported for this turn.
    var outputTokens: Int?
    /// Cached input tokens read from prompt cache.
    var cacheReadTokens: Int?
    /// Time from request send to first streamed thinking/text delta.
    var ttftSeconds: Double?
    /// Approximate output throughput (tokens/sec) over the streaming phase.
    var tps: Double?
    /// What the model thought before answering, as far as the service shows it.
    var thinking = ""
}

/// Measures TTFT and streaming TPS for one LLM request.
final class TurnMetricsTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let startedAt: Date
    private var firstDeltaAt: Date?
    private var streamedChars = 0

    init(startedAt: Date = .now) {
        self.startedAt = startedAt
    }

    func wrap(_ handler: ReplyHandler?) -> ReplyHandler? {
        guard let handler else { return nil }
        return { [self] delta in
            let piece: String = switch delta {
            case .thinking(let s), .text(let s): s
            }
            if !piece.isEmpty {
                lock.withLock {
                    if firstDeltaAt == nil { firstDeltaAt = .now }
                    streamedChars += piece.count
                }
            }
            handler(delta)
        }
    }

    func apply(to turn: inout ModelTurn, inputTokens: Int?, outputTokens: Int?, cacheReadTokens: Int?) {
        let now = Date.now
        let (first, chars) = lock.withLock { (firstDeltaAt, streamedChars) }
        turn.inputTokens = inputTokens
        turn.outputTokens = outputTokens
        turn.cacheReadTokens = cacheReadTokens
        if let first {
            turn.ttftSeconds = max(0.05, first.timeIntervalSince(startedAt))
            let effectiveOut: Int = {
                if let out = outputTokens, out > 0 { return out }
                let fallbackChars = chars > 0 ? chars : (turn.thinking.count + turn.text.count)
                return fallbackChars > 0 ? max(1, Int((Double(fallbackChars) / 2.6).rounded())) : 0
            }()
            if effectiveOut > 0 {
                let genSeconds = max(0.05, now.timeIntervalSince(first))
                turn.tps = Double(effectiveOut) / genSeconds
            }
        }
    }
}

/// A piece of a reply as it streams in.
enum ReplyDelta: Sendable {
    case thinking(String)
    case text(String)
}

typealias ReplyHandler = @Sendable (ReplyDelta) -> Void

enum LLMError: LocalizedError {
    case http(Int, String)
    case badResponse
    case invalidURL
    /// A streamed reply went quiet: the connection died without saying so.
    case stalled

    var errorDescription: String? {
        switch self {
        case .http(let status, let body):
            switch status {
            case 401: String(localized: "API Key 无效或已过期（401）。请在设置 → AI 助手里检查。")
            case 403: String(localized: "没有权限访问这个模型（403）。")
            case 404: String(localized: "接口地址或模型名不对（404）。\n\(body.prefix(300))")
            case 429: String(localized: "请求太频繁或额度用完了（429），稍后再试。")
            case 529, 503: String(localized: "AI 服务暂时繁忙（\(status)），稍后再试。")
            default: String(localized: "AI 服务返回错误（\(status)）：\(body.prefix(400))")
            }
        case .badResponse: String(localized: "无法解析 AI 服务的响应。")
        case .invalidURL: String(localized: "API 地址格式不正确。")
        case .stalled: String(localized: "AI 服务很久没有返回新内容，连接可能已经断了。可以重新发送。")
        }
    }
}

/// One model provider. Each owns its conversation history in its own wire format.
protocol LLMBackend: AnyObject, Sendable {
    /// A user message, with any files attached to it.
    func appendUser(_ text: String, attachments: [Attachment])
    /// Adds an earlier assistant reply as plain text (when rebuilding a saved chat).
    func appendAssistant(_ text: String)
    /// With `onDelta`, the reply is streamed and its thinking and text arrive there as they come.
    func send(system: String, tools: [ToolSpec], onDelta: ReplyHandler?) async throws -> ModelTurn
    func appendToolResults(_ results: [ToolOutput])
    func reset()
    /// The conversation in the provider's own wire format, for saving and restoring.
    var history: JSONValue { get set }
}

extension LLMBackend {
    func appendUser(_ text: String) { appendUser(text, attachments: []) }

    func send(system: String, tools: [ToolSpec]) async throws -> ModelTurn {
        try await send(system: system, tools: tools, onDelta: nil)
    }
}

func post(_ url: URL, headers: [String: String], body: JSONValue) async throws -> JSONValue {
    // Replies aren't streamed and a model may think for minutes before answering.
    var request = URLRequest(url: url, timeoutInterval: 600)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    request.httpBody = body.encoded()

    let (data, response): (Data, URLResponse)
    do {
        (data, response) = try await URLSession.shared.data(for: request)
    } catch let error as URLError where error.code == .networkConnectionLost {
        // A reused connection the server had already closed; one fresh attempt.
        (data, response) = try await URLSession.shared.data(for: request)
    }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
        throw LLMError.http(status, String(decoding: data, as: UTF8.self))
    }
    return try JSONValue.parse(data)
}

/// Which streaming events a request gets back.
enum StreamFormat {
    case anthropic
    case chatCompletions
    case responses
}

/// Like `post`, but streamed when there's someone to show the reply to: thinking and
/// text go to `onDelta` as they arrive, and the events are put back together into the
/// JSON a non-streamed request returns, so the backends read it the same way.
func streamPost(_ url: URL, headers: [String: String], body: JSONValue, format: StreamFormat,
                        onDelta: ReplyHandler?, includeUsage: Bool = true) async throws -> JSONValue {
    guard let onDelta, case .object(var fields) = body else { return try await post(url, headers: headers, body: body) }
    AppResume.start()
    fields["stream"] = true
    // Chat Completions only reports usage at the end of a stream when asked.
    if format == .chatCompletions, includeUsage { fields["stream_options"] = ["include_usage": true] }

    // The timeout is for a pause between pieces, not for the whole reply.
    var request = URLRequest(url: url, timeoutInterval: 600)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    request.httpBody = JSONValue.object(fields).encoded()

    let (bytes, response): (URLSession.AsyncBytes, URLResponse)
    do {
        (bytes, response) = try await URLSession.shared.bytes(for: request)
    } catch let error as URLError where error.code == .networkConnectionLost {
        // A reused connection the server had already closed; one fresh attempt.
        (bytes, response) = try await URLSession.shared.bytes(for: request)
    }
    let http = response as? HTTPURLResponse
    let status = http?.statusCode ?? 0
    let streamed = http?.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true
    guard (200..<300).contains(status), streamed else {
        var data = Data()
        for try await byte in bytes { data.append(byte) }
        guard (200..<300).contains(status) else {
            let detail = String(decoding: data, as: UTF8.self)
            if status == 400, format == .chatCompletions, includeUsage, detail.contains("stream_options") {
                return try await streamPost(url, headers: headers, body: body, format: format, onDelta: onDelta, includeUsage: false)
            }
            // A service (or option, like Anthropic's server-side fallback) that can't stream: ask in one piece.
            if status == 400, detail.lowercased().contains("stream") {
                return try await post(url, headers: headers, body: body)
            }
            throw LLMError.http(status, detail)
        }
        // The service ignored `stream` and answered in one piece.
        return try JSONValue.parse(data)
    }

    let assembler = StreamAssembler(format: format, onDelta: onDelta)
    let watch = StreamWatch()
    let watchdog = Task { [task = bytes.task] in
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
            if watch.isStalled() { task.cancel(); return }
        }
    }
    defer { watchdog.cancel() }
    do {
        for try await line in bytes.lines {
            watch.touch() // keep-alive comments count too
            // Only `data:` lines matter (`lines` doesn't promise to yield the blank ones between events).
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let event = JSONValue.parse(payload) else { continue }
            try assembler.add(event)
        }
    } catch {
        throw watch.didStall ? LLMError.stalled : error
    }
    return try assembler.result()
}

/// Notices a stream that has gone quiet. Its connection can die without an error reaching
/// the app (iOS tearing down a backgrounded app's sockets, a VPN in the path dropping it),
/// and the request would then wait out the 10-minute timeout.
private final class StreamWatch: @unchecked Sendable {
    /// Services send keep-alives far more often (Strata every 10 s while it reads the
    /// prompt, Anthropic pings); this leaves room for a model thinking without showing it.
    static let idleLimit: TimeInterval = 150
    /// Back in the foreground: a live connection catches up within moments.
    static let afterResume: TimeInterval = 30

    private let lock = NSLock()
    private var last = Date.now
    private var stalled = false

    func touch() { lock.withLock { last = .now } }

    var didStall: Bool { lock.withLock { stalled } }

    func isStalled() -> Bool {
        let resumed = AppResume.last
        return lock.withLock {
            let now = Date.now
            if now.timeIntervalSince(last) > Self.idleLimit
                || (resumed > last && now.timeIntervalSince(resumed) > Self.afterResume) {
                stalled = true
            }
            return stalled
        }
    }
}

/// When the app last came back to the foreground.
private enum AppResume {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var resumed = Date.distantPast
    nonisolated(unsafe) private static let observer = NotificationCenter.default.addObserver(
        forName: .conchDidBecomeActive, object: nil, queue: nil) { _ in lock.withLock { resumed = .now } }

    static var last: Date {
        _ = observer
        return lock.withLock { resumed }
    }

    /// Starts listening (before the first stream, so a switch away during it is seen).
    static func start() { _ = observer }
}

/// Rebuilds a whole response from its streamed events.
private final class StreamAssembler {
    private let format: StreamFormat
    private let onDelta: ReplyHandler

    // Anthropic: the message from message_start, its content blocks by index, and
    // tool inputs, which arrive as pieces of a JSON string.
    private var message: [String: JSONValue] = [:]
    private var blocks: [Int: [String: JSONValue]] = [:]
    private var partialInputs: [Int: String] = [:]

    // Chat Completions.
    private var content = ""
    private var reasoning = ""
    /// DeepSeek and most others say reasoning_content; OpenRouter and Ollama say reasoning.
    private var reasoningKey = "reasoning_content"
    private var calls: [(id: String, name: String, arguments: String)] = []
    private var finishReason: JSONValue = .null
    private var usage: JSONValue = .null

    // Responses: the final response, or failing that the finished output items.
    private var completed: JSONValue?
    private var items: [JSONValue] = []

    init(format: StreamFormat, onDelta: @escaping ReplyHandler) {
        self.format = format
        self.onDelta = onDelta
    }

    func add(_ event: JSONValue) throws {
        switch format {
        case .anthropic: try addAnthropic(event)
        case .chatCompletions: try addChatCompletions(event)
        case .responses: try addResponses(event)
        }
    }

    func result() throws -> JSONValue {
        switch format {
        case .anthropic:
            guard !message.isEmpty || !blocks.isEmpty else { throw LLMError.badResponse }
            var message = message
            message["content"] = .array(blocks.sorted { $0.key < $1.key }.map { .object($0.value) })
            return .object(message)
        case .chatCompletions:
            var reply: [String: JSONValue] = ["role": "assistant", "content": content.isEmpty && !calls.isEmpty ? .null : .string(content)]
            if !reasoning.isEmpty { reply[reasoningKey] = .string(reasoning) }
            if !calls.isEmpty {
                reply["tool_calls"] = .array(calls.enumerated().map { index, call in
                    ["id": .string(call.id.isEmpty ? "call_\(index)" : call.id), "type": "function",
                     "function": ["name": .string(call.name), "arguments": .string(call.arguments)]]
                })
            }
            return ["choices": [["message": .object(reply), "finish_reason": finishReason]], "usage": usage]
        case .responses:
            if let completed { return completed }
            guard !items.isEmpty else { throw LLMError.badResponse }
            return ["output": .array(items)]
        }
    }

    private func emit(_ delta: ReplyDelta) {
        switch delta {
        case .thinking(let text), .text(let text):
            if !text.isEmpty { onDelta(delta) }
        }
    }

    private func addAnthropic(_ event: JSONValue) throws {
        let index = event["index"]?.int
        switch event["type"]?.string {
        case "message_start":
            if case .object(let start)? = event["message"] { message = start }
        case "content_block_start":
            guard let index, case .object(let block)? = event["content_block"] else { return }
            blocks[index] = block
            emit(.thinking(block["thinking"]?.string ?? ""))
            emit(.text(block["text"]?.string ?? ""))
        case "content_block_delta":
            guard let index, let delta = event["delta"], var block = blocks[index] else { return }
            func append(_ field: String, _ piece: String?) {
                block[field] = .string((block[field]?.string ?? "") + (piece ?? ""))
            }
            switch delta["type"]?.string {
            case "text_delta":
                append("text", delta["text"]?.string)
                emit(.text(delta["text"]?.string ?? ""))
            case "thinking_delta":
                append("thinking", delta["thinking"]?.string)
                emit(.thinking(delta["thinking"]?.string ?? ""))
            case "signature_delta":
                append("signature", delta["signature"]?.string)
            case "input_json_delta":
                partialInputs[index, default: ""] += delta["partial_json"]?.string ?? ""
            default:
                break
            }
            blocks[index] = block
        case "content_block_stop":
            guard let index, let json = partialInputs.removeValue(forKey: index) else { return }
            blocks[index]?["input"] = JSONValue.parse(json) ?? [:]
        case "message_delta":
            if case .object(let delta)? = event["delta"] {
                for (key, value) in delta { message[key] = value }
            }
            if case .object(let update)? = event["usage"] {
                guard case .object(var usage)? = message["usage"] else { message["usage"] = .object(update); return }
                for (key, value) in update where value != .null { usage[key] = value }
                message["usage"] = .object(usage)
            }
        case "error":
            let error = event["error"]
            throw LLMError.http(error?["type"]?.string == "overloaded_error" ? 529 : 200,
                                error?["message"]?.string ?? event.jsonString)
        default:
            break
        }
    }

    private func addChatCompletions(_ event: JSONValue) throws {
        if let error = event["error"], error != .null {
            throw LLMError.http(200, error["message"]?.string ?? error.jsonString)
        }
        if let usage = event["usage"], usage != .null { self.usage = usage }
        guard let choice = event["choices"]?.array?.first else { return }
        if let reason = choice["finish_reason"], reason != .null { finishReason = reason }
        guard let delta = choice["delta"] else { return }
        if let text = delta["content"]?.string {
            content += text
            emit(.text(text))
        }
        for key in ["reasoning_content", "reasoning"] {
            guard let text = delta[key]?.string, !text.isEmpty else { continue }
            reasoning += text
            reasoningKey = key
            emit(.thinking(text))
            break
        }
        for call in delta["tool_calls"]?.array ?? [] {
            // Pieces of one call share its index; a service that leaves it out sends each call whole.
            let index: Int
            if let raw = call["index"]?.int {
                guard (0..<256).contains(raw) else { continue }
                index = raw
            } else {
                index = calls.count
            }
            guard index < 256 else { continue }
            while calls.count <= index { calls.append(("", "", "")) }
            if let id = call["id"]?.string, !id.isEmpty { calls[index].id = id }
            if let name = call["function"]?["name"]?.string, !name.isEmpty { calls[index].name = name }
            calls[index].arguments += call["function"]?["arguments"]?.string ?? ""
        }
    }

    private func addResponses(_ event: JSONValue) throws {
        switch event["type"]?.string {
        case "response.output_text.delta":
            emit(.text(event["delta"]?.string ?? ""))
        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            emit(.thinking(event["delta"]?.string ?? ""))
        case "response.reasoning_summary_part.added":
            // Summaries come in parts, each a short paragraph with its own heading.
            if (event["summary_index"]?.int ?? 0) > 0 { emit(.thinking("\n\n")) }
        case "response.output_item.done":
            if let item = event["item"] { items.append(item) }
        case "response.completed", "response.incomplete":
            completed = event["response"]
        case "response.failed":
            throw LLMError.http(200, event["response"]?["error"]?["message"]?.string ?? event.jsonString)
        case "error":
            throw LLMError.http(200, event["message"]?.string ?? event["error"]?["message"]?.string ?? event.jsonString)
        default:
            break
        }
    }
}

