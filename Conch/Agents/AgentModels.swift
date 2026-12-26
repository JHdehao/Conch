import Foundation

/// The coding agents Conch can drive on a remote machine.
enum AgentKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case claude
    case codex
    case agy
    case pi
    case dsh
    case freehand

    var id: String { rawValue }

    var label: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .agy: "Antigravity"
        case .pi: "Pi"
        case .dsh: "DeepSeek Harness"
        case .freehand: "Freehand"
        }
    }

    var command: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .agy: "agy"
        case .pi: "pi"
        case .dsh: "dsh"
        case .freehand: "freehand"
        }
    }

    var symbol: String {
        switch self {
        case .claude: "asterisk"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .agy: "sparkles"
        case .pi: "function"
        case .dsh: "waveform"
        case .freehand: "scribble"
        }
    }

    var installHint: String {
        switch self {
        case .claude: "curl -fsSL https://claude.ai/install.sh | bash"
        case .codex: "npm install -g @openai/codex"
        case .agy: "安装 Antigravity CLI（agy）"
        case .pi: "mise use -g pi"
        case .dsh: "安装 DeepSeek Harness（dsh）"
        case .freehand: "uv tool install freehand-ai"
        }
    }

    var defaultMode: AgentMode { driver.capabilities.defaultMode }

    var supportsModelPicker: Bool { driver.capabilities.supportsModelPicker }

    /// Whether the running CLI keeps stdin open for mid-turn messages (stream-json / JSON-RPC).
    /// One-shot CLIs (Freehand, Pi, Dsh) take one prompt per process and queue follow-ups instead.
    var acceptsMidTurnInput: Bool { driver.capabilities.acceptsMidTurnInput }
}

/// How much the agent may do without asking; anything beyond it comes to the chat as
/// an approval card (AgentDecision).
enum AgentMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case claudeDefault
    case claudeAuto
    case claudeAcceptEdits
    case claudePlan
    case claudeBypass
    case codexReadOnly
    case codexPlan
    case codexWorkspaceWrite
    case codexAuto
    case codexFullAccess
    case agyDefault
    case agyAcceptEdits
    case agyAuto
    case agyPlan
    case agyBypass

    var id: String { rawValue }

    static func modes(for kind: AgentKind) -> [AgentMode] {
        kind.driver.capabilities.supportedModes
    }

    var label: String {
        switch self {
        case .claudeDefault: String(localized: "询问")
        case .claudeAuto, .agyAuto: String(localized: "自动")
        case .claudeAcceptEdits, .agyAcceptEdits: String(localized: "自动改文件")
        case .claudePlan, .codexPlan, .agyPlan: String(localized: "只做计划")
        case .claudeBypass, .agyBypass: String(localized: "全部允许")
        case .codexReadOnly: String(localized: "只读")
        case .codexWorkspaceWrite: String(localized: "可写项目")
        case .codexAuto: String(localized: "自动审批")
        case .codexFullAccess: String(localized: "完全访问")
        case .agyDefault: String(localized: "按电脑设置")
        }
    }

    var explanation: String {
        switch self {
        case .claudeDefault: String(localized: "只自动执行只读操作；改文件、跑命令前会先问你。")
        case .claudeAuto: String(localized: "由 Claude 自己判断：常规的改文件、跑命令直接执行，有风险的操作才拦下。")
        case .claudeAcceptEdits: String(localized: "可以直接修改项目里的文件，运行命令仍需允许。")
        case .claudePlan: String(localized: "只分析和给出方案，不改任何东西。")
        case .claudeBypass: String(localized: "不再询问，任何命令都会直接执行。只在你信任的环境里用。")
        case .codexReadOnly: String(localized: "只能读文件和运行只读命令。")
        case .codexPlan: String(localized: "只读，先和你商量方案：需要你拿主意时会弹出选项让你选。")
        case .codexWorkspaceWrite: String(localized: "可以修改项目目录里的文件、运行命令，不能联网。")
        case .codexAuto: String(localized: "可以修改项目、运行命令；需要超出沙盒的操作（联网、改项目外的文件）由 Codex 自动审核后执行。")
        case .codexFullAccess: String(localized: "不受沙盒限制，任何命令都会直接执行。只在你信任的环境里用。")
        case .agyDefault: String(localized: "跟随电脑上 Antigravity 的权限策略；需要确认时会弹审批卡片。")
        case .agyAcceptEdits: String(localized: "可以直接修改工作区文件，运行命令仍按权限确认。")
        case .agyAuto: String(localized: "常规改文件和安全命令自动执行，高风险或不可逆操作先问你。")
        case .agyPlan: String(localized: "只分析和制定计划，不改任何文件。")
        case .agyBypass: String(localized: "不再询问，任何工具和命令都会直接执行。只在你信任的环境里用。")
        }
    }

    var symbol: String {
        switch self {
        case .claudeDefault, .codexReadOnly: "hand.raised"
        case .agyDefault: "slider.horizontal.3"
        case .claudeAcceptEdits, .codexWorkspaceWrite, .agyAcceptEdits: "pencil"
        case .claudePlan, .codexPlan, .agyPlan: "list.bullet.clipboard"
        case .claudeAuto, .codexAuto, .agyAuto: "wand.and.stars"
        case .claudeBypass, .codexFullAccess, .agyBypass: "exclamationmark.shield"
        }
    }

    /// ACP `mode` config value for Antigravity; nil when bypass uses CLI flag instead.
    var agyAcpMode: String? {
        switch self {
        case .agyDefault: "default"
        case .agyAcceptEdits: "accept-edits"
        case .agyAuto: "auto"
        case .agyPlan: "plan"
        default: nil
        }
    }

    var isDangerous: Bool { self == .claudeBypass || self == .codexFullAccess || self == .agyBypass }
}

/// One row in an agent chat.
struct AgentItem: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case user(String)
        /// Files sent with the next user message, shown above it.
        case attachments([Attachment])
        case text(String)
        case thinking(String)
        case tool(AgentTool)
        case notice(String, isError: Bool)
        /// A one-tap message back to the agent (e.g. hand it the failing checks).
        case action(String, prompt: String)
    }

    let id: String
    var kind: Kind
}

/// A tool call the agent made, with its result once it arrives.
struct AgentTool: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case running
        case done
        case failed
    }

    var name: String
    var symbol: String
    var title: String
    /// One line: the command, file or pattern.
    var subject: String
    /// Longer input worth showing: a diff, a file body, a todo list.
    var body: String?
    var isDiff = false
    var output: String?
    /// Images the tool returned (a screenshot, an image file it read); live runs only.
    var images: [Data] = []
    /// Remote image files referenced by the tool (e.g. Antigravity ACP `read_file` on an image,
    /// which returns a placeholder string instead of inline base64). Downloaded on demand over SFTP.
    var remoteImages: [Attachment] = []
    var state: State = .running
}

/// A past conversation found on the remote machine.
struct AgentSessionSummary: Identifiable, Hashable, Sendable, Codable {
    var id: String
    var kind: AgentKind
    var title: String
    var cwd: String
    var modified: Date
    var path: String

    /// Sessions that never got a real prompt (opened and closed, or only a /command) aren't worth listing.
    var isListable: Bool { !title.isEmpty && !AgentPrompt.isInjected(title) }
}

/// Text that sits in a session's log as a user message but wasn't typed by the user.
enum AgentPrompt {
    /// Codex puts the project's AGENTS.md ("# AGENTS.md instructions for …") and its
    /// environment (`<environment_context>`) in front of every conversation as user
    /// messages; other clients add their own instructions the same way. None of it is
    /// a title, and none of it should show as something the user said.
    static func isInjected(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("<")
            || text.hasPrefix("# AGENTS.md instructions")
            || (text.hasPrefix("# ") && text.contains("<INSTRUCTIONS>"))
            || (text.hasPrefix("# Options") && text.contains("You have a way to give a user"))
    }
}

/// What a parser pulled out of one line of agent output.
enum AgentUpdate: Sendable {
    case session(id: String, model: String?, cwd: String?)
    case upsert(AgentItem)
    case remove(String)
    case toolResult(id: String, output: String, failed: Bool, images: [Data] = [])
    case denied([String])
    case finished(summary: String?, error: String?)
    /// The slash commands and skills the agent reported at startup (Claude Code).
    case commands(names: [String], skills: [String])
    /// How full the context window was on the agent's latest model request.
    case context(AgentContextUsage)
    /// Turn-level throughput (TPS / TTFT) and prompt cache hit telemetry.
    case metrics(AgentTurnMetrics)
    /// The agent picked up a message sent while it was working (Claude Code's replay of its text).
    case pickedUp(String)
    /// The agent waits for the user: questions to answer or an action to approve.
    case decision(AgentDecision)
    /// The agent withdrew a decision it was waiting for.
    case decisionResolved(String)
    /// A line to write back to the agent at once (an answer to a request Conch can't show).
    case reply(String)
    /// Claude Code's guess at the user's next prompt (--prompt-suggestions), after a turn.
    case promptSuggestion(String)
    /// Antigravity ACP's live model catalog & defaults from the remote machine.
    case agyCatalog(models: [AgentModelOption], defaultModel: String?, defaultEffort: String?)
    /// Antigravity ACP's live slash commands and skills.
    case agyCommands([(name: String, description: String)])
}

/// Something the agent can't go on without: Claude's AskUserQuestion / Codex's
/// request_user_input, or a tool call outside the chosen mode.
struct AgentDecision: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case questions([AgentQuestion])
        case approval(AgentApproval)
    }

    /// The request's id, as the agent will expect it in the answer.
    let id: String
    let kind: Kind
    /// What the agent sent, echoed back in Claude's answer (`updatedInput`).
    let input: JSONValue
}

struct AgentQuestion: Identifiable, Equatable, Sendable {
    struct Option: Equatable, Hashable, Sendable {
        let label: String
        let description: String
    }

    /// Codex's question id; Claude keys answers by the question text.
    let id: String
    let header: String
    let text: String
    let options: [Option]
    let multiSelect: Bool
    /// A typed answer is allowed besides the options.
    let allowsOther: Bool
    let isSecret: Bool
}

struct AgentApproval: Equatable, Sendable {
    let tool: AgentTool
    /// Why the agent wants it, when it says.
    let reason: String?
    /// Claude's ExitPlanMode: approving starts the work.
    let isPlan: Bool
    /// Claude's tool name, remembered by "allow for this conversation".
    let toolName: String?
}

enum AgentDecisionAnswer: Sendable {
    /// Per question id: the chosen labels, or the typed answer.
    case answers([String: [String]])
    case allow(forConversation: Bool)
    case deny
}

/// Context window use, as the agent's own app shows it: what the latest request sent.
struct AgentContextUsage: Equatable, Sendable {
    var used: Int
    var limit: Int

    var fraction: Double { limit > 0 ? min(Double(used) / Double(limit), 1) : 0 }
}

/// Live throughput & prompt cache telemetry accumulated for a single conversation.
struct AgentTurnMetrics: Equatable, Sendable {
    var tps: Double?
    var ttftSeconds: Double?
    var cacheReadTokens: Int = 0
    var totalInputTokens: Int = 0
    var outputTokens: Int = 0
    /// Most recent turn's prompt cache numbers (used for live cache hit rate, avoiding cold-start dilution).
    var latestCacheReadTokens: Int = 0
    var latestInputTokens: Int = 0
    /// Pure model generation duration (excluding tool execution waits) for the latest run.
    var generationSeconds: Double? = nil

    /// Full-session cumulative prompt cache counters (aligned with "本会话累计").
    var displayCacheRead: Int { cacheReadTokens }

    var displayCacheInput: Int { totalInputTokens }

    var cacheHitRate: Double? {
        let denom = displayCacheInput
        guard denom > 0 else { return nil }
        return min(max(Double(displayCacheRead) / Double(denom), 0), 1)
    }

    var isEmpty: Bool {
        (tps ?? 0) <= 0 && (ttftSeconds ?? 0) <= 0 && totalInputTokens <= 0 && outputTokens <= 0
    }
}

/// Tokens billed for one turn, split the way both providers price them:
/// fresh input, cache reads (about a tenth of the price), cache writes, output.
struct AgentTokenBill: Equatable, Sendable {
    var input = 0
    var cacheRead = 0
    var cacheWrite = 0
    var output = 0

    var isEmpty: Bool { input + cacheRead + cacheWrite + output == 0 }

    /// "输入 350 · 缓存 26.5k · 输出 85"
    var summary: String {
        var parts = [String(localized: "输入 \(formatTokens(input))")]
        if cacheRead > 0 { parts.append(String(localized: "缓存 \(formatTokens(cacheRead))")) }
        if cacheWrite > 0 { parts.append(String(localized: "写缓存 \(formatTokens(cacheWrite))")) }
        parts.append(String(localized: "输出 \(formatTokens(output))"))
        return parts.joined(separator: " · ")
    }
}

/// A `/command` offered in the composer.
struct AgentSlashCommand: Identifiable, Hashable, Sendable {
    enum Action: Hashable, Sendable {
        /// Sent to the agent as the prompt (Claude Code runs these itself).
        case send
        /// Handled by Conch (new chat, model switch, git diff…).
        case local
        /// A Codex custom prompt from ~/.codex/prompts, expanded before sending.
        case codexPrompt(path: String)
    }

    var name: String
    var description: String
    var action: Action = .send
    var takesArguments = false

    var id: String { name }
}

extension String {
    /// Keeps chat rows light: long tool output is cut from the middle.
    func clipped(to limit: Int) -> String {
        guard count > limit else { return self }
        let head = prefix(limit * 2 / 3)
        let tail = suffix(limit / 3)
        return String(localized: "\(head)\n… 省略 \(count - limit) 个字符 …\n\(tail)")
    }
}

/// A model offered by the /model picker.
struct AgentModelOption: Identifiable, Hashable, Sendable, Codable {
    /// What `--model` / `-m` / ACP receives.
    var id: String
    var title: String
    var detail: String
    /// Reasoning levels the model supports; empty means the agent's usual set (when `supportsEffort` is true).
    var efforts: [String] = []
    /// False for models without separate thinking levels (e.g. Antigravity Orchestrators).
    var supportsEffort: Bool = true
}

enum AgentModels {
    /// Claude Code's aliases always point at the latest model of each family.
    static let claude: [AgentModelOption] = [
        AgentModelOption(id: "fable", title: "Fable", detail: String(localized: "最新一代的 Fable 模型")),
        AgentModelOption(id: "opus", title: "Opus", detail: String(localized: "能力最强，适合复杂任务")),
        AgentModelOption(id: "sonnet", title: "Sonnet", detail: String(localized: "速度和能力均衡，适合日常编程")),
        AgentModelOption(id: "haiku", title: "Haiku", detail: String(localized: "最快、最省，适合简单任务")),
    ]

    static func efforts(for kind: AgentKind) -> [String] {
        kind.driver.capabilities.supportedEfforts
    }

    static func effortLabel(_ effort: String) -> String {
        switch effort {
        case "minimal": String(localized: "最低")
        case "low": String(localized: "低")
        case "medium": String(localized: "中")
        case "high": String(localized: "高")
        case "xhigh": String(localized: "很高")
        case "max": String(localized: "最高")
        default: effort
        }
    }

    private static let agyEffortOrder = ["low", "medium", "high", "xhigh", "max"]

    /// Splits an Antigravity variant ID like `gemini-4-neon-high` into (`gemini-4-neon`, `high`).
    /// Leaves fixed-tier models like `gemini-pro-orchestrator-neon` intact (`effort == nil`).
    static func splitAgyModelID(_ id: String) -> (family: String, effort: String?) {
        for level in agyEffortOrder {
            let suffix = "-\(level)"
            if id.hasSuffix(suffix), id.count > suffix.count {
                return (String(id.dropLast(suffix.count)), level)
            }
        }
        return (id, nil)
    }

    /// Strips a trailing `(High)` / `(Medium)` / `(Low)` / `(XHigh)` / `(Max)` from a display name.
    private static func stripEffortSuffix(_ displayName: String) -> String {
        for label in [" (Low)", " (Medium)", " (High)", " (XHigh)", " (Max)", " (Extra)"] {
            if displayName.hasSuffix(label) {
                return String(displayName.dropLast(label.count))
            }
        }
        return displayName
    }

    /// Resolves an Antigravity `settings.json` `"model"` entry such as `"Gemini 4 Neon (Medium)"`
    /// or `"gemini-4-neon-medium"` into its canonical `(family, effort)` pair.
    static func resolveAgySetting(_ raw: String, options: [AgentModelOption]) -> (model: String, effort: String?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // 1. Direct ID form (e.g. `gemini-4-neon-medium` or `gemini-4-neon`).
        let byID = splitAgyModelID(trimmed)
        if options.contains(where: { $0.id.caseInsensitiveCompare(byID.family) == .orderedSame }) {
            let canonical = options.first(where: { $0.id.caseInsensitiveCompare(byID.family) == .orderedSame })?.id ?? byID.family
            return (canonical, byID.effort)
        }
        // 2. Display-name form from `~/.gemini/antigravity-cli/settings.json` (e.g. `Gemini 4 Neon (Medium)`).
        let suffixMap: [(String, String)] = [
            (" (Low)", "low"),
            (" (Medium)", "medium"),
            (" (High)", "high"),
            (" (XHigh)", "xhigh"),
            (" (Max)", "max"),
            (" (Extra)", "xhigh"),
        ]
        var effort: String?
        var baseName = trimmed
        for (suffix, level) in suffixMap {
            if baseName.lowercased().hasSuffix(suffix.lowercased()) {
                effort = level
                baseName = String(baseName.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        if let matched = options.first(where: { $0.title.caseInsensitiveCompare(baseName) == .orderedSame }) {
            return (matched.id, effort)
        }
        // Fallback when options haven't been loaded yet: map common display names.
        let lower = baseName.lowercased()
        let fallbackID: String? = switch lower {
        case "gemini 4 neon": "gemini-4-neon"
        case "gemini 4 carbon": "gemini-4-carbon"
        case "gemini 4 hydrogen": "gemini-4-hydrogen"
        case "claude opus 5.5": "claude-opus-5-5"
        case "claude sonnet 5.5": "claude-sonnet-5-5"
        default: nil
        }
        if let fallbackID { return (fallbackID, effort) }
        return nil
    }

    /// Groups flat Antigravity variant pairs (`gemini-4-neon-high` / `Gemini 4 Neon (High)`) into
    /// clean family rows with their supported thinking levels, preserving server order.
    static func groupAgyModels(_ pairs: [(id: String, name: String)]) -> [AgentModelOption] {
        var order: [String] = []
        var titles: [String: String] = [:]
        var efforts: [String: [String]] = [:]
        var hasVariant: Set<String> = []

        for pair in pairs where !pair.id.isEmpty {
            let split = splitAgyModelID(pair.id)
            let family = split.family
            if !order.contains(family) {
                order.append(family)
                titles[family] = split.effort != nil ? stripEffortSuffix(pair.name) : pair.name
            }
            if let level = split.effort {
                hasVariant.insert(family)
                var list = efforts[family] ?? []
                if !list.contains(level) { list.append(level) }
                efforts[family] = list
            }
        }

        return order.map { family in
            let supported = (efforts[family] ?? []).sorted {
                (agyEffortOrder.firstIndex(of: $0) ?? 99) < (agyEffortOrder.firstIndex(of: $1) ?? 99)
            }
            let detail = supported.isEmpty
                ? String(localized: "固定档位模型")
                : supported.map(effortLabel).joined(separator: " / ")
            return AgentModelOption(
                id: family,
                title: titles[family] ?? family,
                detail: detail,
                efforts: supported,
                supportsEffort: hasVariant.contains(family)
            )
        }
    }

    /// Parses `agy models 2>/dev/null` tab-separated output (`id\tDisplay Name`).
    static func parseAgyModels(_ output: String) -> [AgentModelOption] {
        let pairs: [(String, String)] = output.split(separator: "\n").compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("@@") else { return nil }
            let fields = line.split(separator: "\t", maxSplits: 1)
            if fields.count == 2 {
                return (String(fields[0]).trimmingCharacters(in: .whitespaces),
                        String(fields[1]).trimmingCharacters(in: .whitespaces))
            }
            // Fallback: 2+ spaces separator when stdout was formatted as columns.
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard let first = parts.first, !first.contains("Fetching") else { return nil }
            let name = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : String(first)
            return (String(first), name)
        }
        return groupAgyModels(pairs)
    }

    /// Compact label for the top toolbar model pill (e.g. `Neon · 高`, `Opus 5.5 · 中`, `默认`).
    static func shortLabel(model: String?, effort: String?, kind: AgentKind, options: [AgentModelOption] = []) -> String {
        guard let raw = model, !raw.isEmpty else {
            if let effort, !effort.isEmpty { return String(localized: "默认 · \(effortLabel(effort))") }
            return String(localized: "模型")
        }
        let split = kind == .agy ? splitAgyModelID(raw) : (family: raw, effort: nil)
        let effectiveEffort = effort ?? split.effort
        let baseTitle: String = {
            if let matched = options.first(where: { $0.id == split.family || $0.id == raw }) {
                return matched.title
            }
            switch split.family.lowercased() {
            case "gemini-4-neon": return "Neon"
            case "gemini-4-carbon": return "Carbon"
            case "gemini-4-hydrogen": return "Hydrogen"
            case "claude-opus-5-5": return "Opus 5.5"
            case "claude-sonnet-5-5": return "Sonnet 5.5"
            case "gemini-pro-orchestrator-neon": return "Orch Neon"
            case "gemini-pro-orchestrator": return "Orch Carbon"
            case "gemini-pro-orchestrator-argon": return "Orch Argon"
            default:
                return split.family
                    .replacingOccurrences(of: "gemini-4-", with: "")
                    .replacingOccurrences(of: "claude-", with: "")
            }
        }()
        let compact = baseTitle
            .replacingOccurrences(of: "Gemini 4 ", with: "")
            .replacingOccurrences(of: "Claude ", with: "")
            .replacingOccurrences(of: "Orchestrator ", with: "Orch ")
        if let effectiveEffort, !effectiveEffort.isEmpty {
            return "\(compact) · \(effortLabel(effectiveEffort))"
        }
        return compact
    }
}
