import Foundation

/// Live quota & detailed context telemetry for a remote coding agent.
/// - For Antigravity (`.agy`), talks directly to the desktop Antigravity `language_server` via the
///   host's `obsidian-prism` `MetricsStore` (returns live Gemini + Claude 5h/weekly remaining quotas,
///   exact 512K context fill, TTFT/TPS, cache hit rate, and context breakdown), falling back to
///   Omarchy's `~/.local/state/omarchy/agents/usage/<id>.json` when unavailable.
/// - For Claude Code / Codex / DeepSeek / Pi, reads Omarchy's usage JSON and supports refreshing via
///   `omarchy-agent-usage-update --limits-only`.
struct AgentUsageSnapshot: Equatable, Sendable {
    struct QuotaWindow: Identifiable, Equatable, Sendable {
        var id: String
        /// Short row title: e.g. "5h 窗口", "周额度"
        var title: String
        /// Remaining fraction in 0...1 (matches Antigravity desktop plugin display).
        var remaining: Double
        var resetsAt: Date?
        /// True when the backing collector reported stale cached limits.
        var isStale: Bool = false
    }

    struct QuotaGroup: Identifiable, Equatable, Sendable {
        var id: String
        /// Short tab label (e.g. "Gemini", "Claude")
        var shortName: String
        /// Full header title (e.g. "Gemini", "Claude / GPT")
        var displayName: String
        var windows: [QuotaWindow]

        var minRemaining: Double? {
            windows.map(\.remaining).min()
        }
    }

    struct ContextSegment: Identifiable, Equatable, Sendable {
        enum Kind: String, Sendable {
            case system
            case messages
            case tools
        }

        var kind: Kind
        var tokens: Int
        /// Share of the full context window (0...1).
        var windowFraction: Double

        var id: String { kind.rawValue }
    }

    struct ContextTelemetry: Equatable, Sendable {
        var usedTokens: Int
        var maxTokens: Int
        var model: String?
        var ttftSeconds: Double?
        var tps: Double?
        var latestTps: Double?
        var cacheHitRate: Double?
        var inputTokens: Int?
        var cachedTokens: Int?
        var uncachedTokens: Int?
        var outputTokens: Int?
        var thinkingOutputTokens: Int?
        var responseOutputTokens: Int?
        var turnCount: Int? = nil
        var segments: [ContextSegment]
        var segmentsEstimated: Bool
    }

    struct Balance: Equatable, Sendable {
        var remaining: Double
        var funded: Double
        var spent: Double
        var currency: String
        var estimated: Bool
    }

    /// Weekly per-model token usage bound strictly to the model group's weekly quota reset cycle
    /// (`[resetsAt - 7d, resetsAt]`), priced using official Google / provider API list rates (USD).
    struct WeeklyModelUsage: Identifiable, Equatable, Sendable {
        var id: String
        var displayName: String
        var groupID: String
        var uncachedInput: Int
        var cacheRead: Int
        var cacheWrite: Int
        var output: Int
        var resetsAt: Date?

        var totalTokens: Int { uncachedInput + cacheRead + cacheWrite + output }

        /// Official API list price per 1M tokens (USD, Dec 2026 rates).
        /// Google Context Caching reads are 10% of standard input; Anthropic cache reads 10%, writes 125%.
        var estimatedCostUSD: Double {
            let r = Self.ratesPerMillion(for: id, name: displayName)
            let m = 1_000_000.0
            return (Double(uncachedInput) * r.input
                  + Double(cacheRead) * r.cacheRead
                  + Double(cacheWrite) * r.cacheWrite
                  + Double(output) * r.output) / m
        }

        private struct Rates {
            let input: Double
            let cacheRead: Double
            let cacheWrite: Double
            let output: Double
        }

        private static func ratesPerMillion(for id: String, name: String) -> Rates {
            let k = (id + " " + name).lowercased()
            // Google Gemini 4 family (Dec 2026 official Gemini API standard pricing)
            if k.contains("carbon") || k.contains("argon") {
                return Rates(input: 4.00, cacheRead: 0.40, cacheWrite: 4.00, output: 20.00)
            }
            if k.contains("neon") {
                return Rates(input: 3.00, cacheRead: 0.30, cacheWrite: 3.00, output: 15.00)
            }
            if k.contains("hydrogen") {
                return Rates(input: 1.50, cacheRead: 0.15, cacheWrite: 1.50, output: 7.50)
            }
            // Google Gemini 3.x / 2.5 family
            if (k.contains("3.8") || k.contains("3.6")) && k.contains("flash") {
                return Rates(input: 0.75, cacheRead: 0.075, cacheWrite: 0.75, output: 3.75)
            }
            if k.contains("3.5") && k.contains("lite") {
                return Rates(input: 0.30, cacheRead: 0.03, cacheWrite: 0.30, output: 2.50)
            }
            if k.contains("3.5") && k.contains("flash") {
                return Rates(input: 1.50, cacheRead: 0.15, cacheWrite: 1.50, output: 9.00)
            }
            if k.contains("3.1") && k.contains("lite") {
                return Rates(input: 0.25, cacheRead: 0.025, cacheWrite: 0.25, output: 1.50)
            }
            if k.contains("3.1") && k.contains("pro") || k.contains("g1-pro") {
                return Rates(input: 2.00, cacheRead: 0.20, cacheWrite: 2.00, output: 12.00)
            }
            if k.contains("2.5") && k.contains("lite") {
                return Rates(input: 0.10, cacheRead: 0.01, cacheWrite: 0.10, output: 0.40)
            }
            if k.contains("2.5") && k.contains("pro") {
                return Rates(input: 1.25, cacheRead: 0.125, cacheWrite: 1.25, output: 10.00)
            }
            if k.contains("2.5") && k.contains("flash") {
                return Rates(input: 0.30, cacheRead: 0.03, cacheWrite: 0.30, output: 2.50)
            }
            if k.contains("flash") {
                return Rates(input: 0.50, cacheRead: 0.05, cacheWrite: 0.50, output: 3.00)
            }
            // Anthropic Claude 5.5 / 5 / 4.x models available via Antigravity
            if k.contains("opus") && (k.contains("5.5") || k.contains("5-5")) {
                return Rates(input: 4.00, cacheRead: 0.40, cacheWrite: 5.00, output: 20.00)
            }
            if k.contains("opus") {
                return Rates(input: 5.00, cacheRead: 0.50, cacheWrite: 6.25, output: 25.00)
            }
            if k.contains("sonnet") && (k.contains("5.5") || k.contains("5-5")) {
                return Rates(input: 2.00, cacheRead: 0.20, cacheWrite: 2.50, output: 10.00)
            }
            if k.contains("sonnet") {
                return Rates(input: 3.00, cacheRead: 0.30, cacheWrite: 3.75, output: 15.00)
            }
            if k.contains("haiku") {
                return Rates(input: 0.50, cacheRead: 0.05, cacheWrite: 0.625, output: 2.50)
            }
            if k.contains("gpt") {
                return Rates(input: 2.50, cacheRead: 0.25, cacheWrite: 2.50, output: 10.00)
            }
            // Default Gemini Pro-class fallback
            return Rates(input: 3.00, cacheRead: 0.30, cacheWrite: 3.00, output: 15.00)
        }
    }

    var providerID: String
    var providerName: String
    var tierLabel: String
    var usageStatusText: String
    var authHelpText: String
    var groups: [QuotaGroup]
    var balance: Balance?
    var telemetry: ContextTelemetry?
    var weeklyModels: [WeeklyModelUsage] = []
    var todayTotalTokens: Int
    var updatedAt: Date?

    var hasQuotaContent: Bool {
        !groups.isEmpty || balance != nil || !usageStatusText.isEmpty || !authHelpText.isEmpty || todayTotalTokens > 0 || !weeklyModels.isEmpty
    }

    /// Returns a copy containing only account/host-level quota info, stripping session-specific telemetry
    /// so a freshly opened conversation never inherits the previous session's context ring or metrics.
    func quotaOnly() -> AgentUsageSnapshot {
        var copy = self
        copy.telemetry = nil
        return copy
    }

    /// Picks the default quota group matching the active model name (matches desktop `qPk`).
    func defaultGroupID(forModel modelName: String?) -> String? {
        guard !groups.isEmpty else { return nil }
        let m = (modelName ?? telemetry?.model ?? "").lowercased()
        if m.contains("claude") || m.contains("anthropic") || m.contains("sonnet") || m.contains("opus") || m.contains("haiku") || m.contains("gpt") {
            if let g = groups.first(where: { $0.id == "3p" || $0.shortName.lowercased().contains("claude") }) {
                return g.id
            }
        }
        if let g = groups.first(where: { $0.id == "gemini" || $0.shortName.lowercased().contains("gemini") }) {
            return g.id
        }
        return groups.first?.id
    }

    /// Computes a 3-segment breakdown (system & rules / messages / tool output) for any context usage,
    /// matching desktop Obsidian Prism's formula when exact transcript stats aren't present.
    static func fallbackSegments(used: Int, limit: Int, modelSeconds: Double = 0, toolSeconds: Double = 0) -> [ContextSegment] {
        guard used > 0, limit > 0 else { return [] }
        let totalFrac = min(max(Double(used) / Double(limit), 0), 1)
        let sysCap = min(max(14_000.0 / Double(limit), 0.02), 0.12)
        let sysFrac = min(totalFrac * 0.34, sysCap)
        let rest = max(0, totalFrac - sysFrac)
        let toolShare: Double = (modelSeconds + toolSeconds) > 0.05
            ? min(max(toolSeconds / (modelSeconds + toolSeconds), 0.16), 0.42)
            : 0.24
        let toolFrac = rest * toolShare
        let msgFrac = max(0, rest - toolFrac)
        let sysTok = Int((sysFrac * Double(limit)).rounded())
        let toolTok = Int((toolFrac * Double(limit)).rounded())
        let msgTok = max(0, used - sysTok - toolTok)
        return [
            ContextSegment(kind: .system, tokens: sysTok, windowFraction: sysFrac),
            ContextSegment(kind: .messages, tokens: msgTok, windowFraction: msgFrac),
            ContextSegment(kind: .tools, tokens: toolTok, windowFraction: toolFrac),
        ]
    }

    static func parse(_ data: Data, kind: AgentKind) -> AgentUsageSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if (root["source"] as? String) == "obsidian-prism" {
            return parseObsidianPrism(root)
        }
        if (root["source"] as? String) == "freehand-live" {
            return parseFreehandLive(root)
        }
        return parseOmarchyUsage(root, kind: kind)
    }

    // MARK: - Antigravity desktop live snapshot (obsidian-prism / language_server)

    private static func parseObsidianPrism(_ root: [String: Any]) -> AgentUsageSnapshot? {
        var parsedGroups: [QuotaGroup] = []
        if let rawGroups = root["groups"] as? [[String: Any]] {
            for g in rawGroups {
                let rawID = g["id"] as? String ?? ""
                let rawName = g["name"] as? String ?? rawID
                let lower = (rawID + " " + rawName).lowercased()
                let shortName: String
                let displayName: String
                if lower.contains("claude") || lower.contains("gpt") || rawID == "3p" {
                    shortName = "Claude"
                    displayName = "Claude / GPT"
                } else if lower.contains("argon") {
                    shortName = "Argon"
                    displayName = "Gemini (Argon)"
                } else if lower.contains("gemini") || lower.contains("google") {
                    shortName = "Gemini"
                    displayName = "Gemini"
                } else {
                    shortName = String(rawName.prefix(10))
                    displayName = rawName.isEmpty ? String(localized: "模型配额") : rawName
                }

                var windows: [QuotaWindow] = []
                if let winMap = g["windows"] as? [String: Any] {
                    if let w5 = winMap["5h"] as? [String: Any], let q = parsePrismWindow(w5, id: "\(rawID)-5h", title: String(localized: "5h 窗口")) {
                        windows.append(q)
                    }
                    if let ww = winMap["weekly"] as? [String: Any], let q = parsePrismWindow(ww, id: "\(rawID)-weekly", title: String(localized: "周额度")) {
                        windows.append(q)
                    }
                }
                if !windows.isEmpty {
                    parsedGroups.append(QuotaGroup(
                        id: rawID.isEmpty ? shortName.lowercased() : rawID,
                        shortName: shortName,
                        displayName: displayName,
                        windows: windows
                    ))
                }
            }
        }

        var telemetry: ContextTelemetry?
        if let sp = root["speed"] as? [String: Any] {
            let ctx = sp["context"] as? [String: Any]
            let used = (ctx?["usedTokens"] as? NSNumber)?.intValue ?? 0
            let rawMax = (ctx?["maxTokens"] as? NSNumber)?.intValue ?? 0
            let maxTok = rawMax > 0 ? rawMax : AgentConversation.agyAutoCompactLimit
            let model = (ctx?["model"] as? String) ?? (sp["model"] as? String)
            let ttft = (sp["ttftSeconds"] as? NSNumber)?.doubleValue
            let tps = (sp["tps"] as? NSNumber)?.doubleValue
            let latestTps = (sp["latestTps"] as? NSNumber)?.doubleValue
            let modelSec = (sp["modelSeconds"] as? NSNumber)?.doubleValue ?? 0
            let toolSec = (sp["toolSeconds"] as? NSNumber)?.doubleValue ?? 0

            let cache = sp["cache"] as? [String: Any]
            let hitRate = (cache?["hitRate"] as? NSNumber)?.doubleValue
            let cachedTok = (cache?["cachedTokens"] as? NSNumber)?.intValue
            let uncachedTok = (cache?["uncachedTokens"] as? NSNumber)?.intValue
            let inputTok = (cache?["inputTokens"] as? NSNumber)?.intValue
                ?? ((cachedTok != nil || uncachedTok != nil) ? ((cachedTok ?? 0) + (uncachedTok ?? 0)) : nil)
            let outputTok = (cache?["outputTokens"] as? NSNumber)?.intValue

            let counts = sp["counts"] as? [String: Any]
            let thinkOut = (counts?["thinkingOutput"] as? NSNumber)?.intValue
            let respOut = (counts?["responseOutput"] as? NSNumber)?.intValue
            let turnCount = (sp["turns"] as? NSNumber)?.intValue

            var segments: [ContextSegment] = []
            var estimated = true
            if used > 0, let ts = sp["transcriptStats"] as? [String: Any],
               let total = (ts["totalTokens"] as? NSNumber)?.intValue, total > 0 {
                let sysRaw = Double((ts["systemTokens"] as? NSNumber)?.intValue ?? 0)
                let msgRaw = Double(((ts["userTokens"] as? NSNumber)?.intValue ?? 0) + ((ts["assistantTokens"] as? NSNumber)?.intValue ?? 0))
                let toolRaw = Double((ts["toolTokens"] as? NSNumber)?.intValue ?? 0)
                let sum = max(sysRaw + msgRaw + toolRaw, 1)
                let usedD = Double(used)
                let limitD = Double(maxTok)
                let sysTok = Int((usedD * (sysRaw / sum)).rounded())
                let toolTok = Int((usedD * (toolRaw / sum)).rounded())
                let msgTok = max(0, used - sysTok - toolTok)
                segments = [
                    ContextSegment(kind: .system, tokens: sysTok, windowFraction: Double(sysTok) / limitD),
                    ContextSegment(kind: .messages, tokens: msgTok, windowFraction: Double(msgTok) / limitD),
                    ContextSegment(kind: .tools, tokens: toolTok, windowFraction: Double(toolTok) / limitD),
                ]
                estimated = (ts["estimated"] as? Bool) ?? false
            } else if used > 0 {
                segments = fallbackSegments(used: used, limit: maxTok, modelSeconds: modelSec, toolSeconds: toolSec)
                estimated = true
            }

            telemetry = ContextTelemetry(
                usedTokens: used,
                maxTokens: maxTok,
                model: model,
                ttftSeconds: ttft,
                tps: tps,
                latestTps: latestTps,
                cacheHitRate: hitRate,
                inputTokens: inputTok,
                cachedTokens: cachedTok,
                uncachedTokens: uncachedTok,
                outputTokens: outputTok,
                thinkingOutputTokens: thinkOut,
                responseOutputTokens: respOut,
                turnCount: turnCount,
                segments: segments,
                segmentsEstimated: estimated
            )
        }

        var weeklyModels: [WeeklyModelUsage] = []
        if let rawWeekly = root["weeklyModels"] as? [[String: Any]] {
            for item in rawWeekly {
                guard let id = item["id"] as? String, !id.isEmpty else { continue }
                let uncached = (item["uncachedInput"] as? NSNumber)?.intValue ?? 0
                let cacheRead = (item["cacheRead"] as? NSNumber)?.intValue ?? 0
                let cacheWrite = (item["cacheWrite"] as? NSNumber)?.intValue ?? 0
                let output = (item["output"] as? NSNumber)?.intValue ?? 0
                guard uncached + cacheRead + cacheWrite + output > 0 else { continue }
                let displayName = (item["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
                let groupID = (item["groupId"] as? String) ?? "gemini"
                let resetsAt = (item["resetsAt"] as? String).flatMap(Self.parseISO8601)
                weeklyModels.append(WeeklyModelUsage(
                    id: id,
                    displayName: displayName,
                    groupID: groupID,
                    uncachedInput: uncached,
                    cacheRead: cacheRead,
                    cacheWrite: cacheWrite,
                    output: output,
                    resetsAt: resetsAt
                ))
            }
            weeklyModels.sort { $0.totalTokens > $1.totalTokens }
        }

        return AgentUsageSnapshot(
            providerID: "agy",
            providerName: "Antigravity",
            tierLabel: (root["tierLabel"] as? String) ?? "",
            usageStatusText: "",
            authHelpText: "",
            groups: parsedGroups,
            balance: nil,
            telemetry: telemetry,
            weeklyModels: weeklyModels,
            todayTotalTokens: 0,
            updatedAt: .now
        )
    }

    // MARK: - Freehand live session telemetry (.state/meta.json + transcript.json)

    private static func parseFreehandLive(_ root: [String: Any]) -> AgentUsageSnapshot? {
        let ctx = root["context"] as? [String: Any]
        let used = (ctx?["usedTokens"] as? NSNumber)?.intValue ?? 0
        let maxTok = (ctx?["maxTokens"] as? NSNumber)?.intValue ?? 0
        let model = (ctx?["model"] as? String) ?? (root["model"] as? String)
        let cache = root["cache"] as? [String: Any]
        let inputTok = (cache?["inputTokens"] as? NSNumber)?.intValue
        let cachedTok = (cache?["cachedTokens"] as? NSNumber)?.intValue
        let uncachedTok = (cache?["uncachedTokens"] as? NSNumber)?.intValue
        let outputTok = (cache?["outputTokens"] as? NSNumber)?.intValue
        let hitRate = (cache?["hitRate"] as? NSNumber)?.doubleValue
        let turnCount = (root["turns"] as? NSNumber)?.intValue

        guard used > 0 || (inputTok ?? 0) > 0 || (outputTok ?? 0) > 0 else { return nil }

        var segments: [ContextSegment] = []
        var estimated = true
        if used > 0, maxTok > 0, let ts = root["transcriptStats"] as? [String: Any],
           let total = (ts["totalTokens"] as? NSNumber)?.intValue, total > 0 {
            let sysRaw = Double((ts["systemTokens"] as? NSNumber)?.intValue ?? 0)
            let msgRaw = Double(((ts["userTokens"] as? NSNumber)?.intValue ?? 0) + ((ts["assistantTokens"] as? NSNumber)?.intValue ?? 0))
            let toolRaw = Double((ts["toolTokens"] as? NSNumber)?.intValue ?? 0)
            let sum = max(sysRaw + msgRaw + toolRaw, 1)
            let usedD = Double(used)
            let limitD = Double(maxTok)
            let sysTok = Int((usedD * (sysRaw / sum)).rounded())
            let toolTok = Int((usedD * (toolRaw / sum)).rounded())
            let msgTok = max(0, used - sysTok - toolTok)
            segments = [
                ContextSegment(kind: .system, tokens: sysTok, windowFraction: Double(sysTok) / limitD),
                ContextSegment(kind: .messages, tokens: msgTok, windowFraction: Double(msgTok) / limitD),
                ContextSegment(kind: .tools, tokens: toolTok, windowFraction: Double(toolTok) / limitD),
            ]
            estimated = (ts["estimated"] as? Bool) ?? true
        } else if used > 0, maxTok > 0 {
            segments = fallbackSegments(used: used, limit: maxTok)
        }

        let telemetry = ContextTelemetry(
            usedTokens: used,
            maxTokens: maxTok,
            model: model,
            ttftSeconds: nil,
            tps: nil,
            latestTps: nil,
            cacheHitRate: hitRate,
            inputTokens: inputTok,
            cachedTokens: cachedTok,
            uncachedTokens: uncachedTok,
            outputTokens: outputTok,
            thinkingOutputTokens: nil,
            responseOutputTokens: nil,
            turnCount: turnCount,
            segments: segments,
            segmentsEstimated: estimated
        )

        return AgentUsageSnapshot(
            providerID: "freehand",
            providerName: "Freehand",
            tierLabel: "",
            usageStatusText: "",
            authHelpText: "",
            groups: [],
            balance: nil,
            telemetry: telemetry,
            weeklyModels: [],
            todayTotalTokens: 0,
            updatedAt: .now
        )
    }

    private static func parsePrismWindow(_ raw: [String: Any], id: String, title: String) -> QuotaWindow? {
        if (raw["available"] as? Bool) == false || (raw["disabled"] as? Bool) == true { return nil }
        let expired = (raw["expired"] as? Bool) == true
        let remaining: Double
        if expired {
            remaining = 1.0
        } else if let r = (raw["remaining"] as? NSNumber)?.doubleValue, r.isFinite {
            remaining = min(max(r, 0), 1)
        } else {
            return nil
        }
        let resetAt = (raw["resetAt"] as? String).flatMap(Self.parseISO8601)
        return QuotaWindow(id: id, title: title, remaining: remaining, resetsAt: resetAt)
    }

    // MARK: - Omarchy agents panel JSON fallback (Claude / Codex / DeepSeek / headless agy)

    private static func parseOmarchyUsage(_ root: [String: Any], kind: AgentKind) -> AgentUsageSnapshot? {
        guard let id = root["id"] as? String else { return nil }
        let name = (root["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? kind.label
        let tier = root["tierLabel"] as? String ?? ""
        let statusText = root["usageStatusText"] as? String ?? ""
        let authHelp = root["authHelpText"] as? String ?? ""
        let limitsStale = root["limitsStale"] as? Bool ?? false
        let todayTokens = (root["todayTotalTokens"] as? NSNumber)?.intValue ?? 0
        let updatedAt = (root["updatedAt"] as? String).flatMap(Self.parseISO8601)

        var windows: [QuotaWindow] = []
        if let rawLimits = root["limits"] as? [[String: Any]] {
            for (idx, item) in rawLimits.enumerated() {
                guard let usedPercent = (item["percent"] as? NSNumber)?.doubleValue, usedPercent >= 0 else { continue }
                let label = item["label"] as? String ?? ""
                let rawTitle = item["title"] as? String ?? ""
                let title = Self.localizedWindowTitle(label: label, title: rawTitle)
                let resetsAt = (item["resetsAt"] as? String).flatMap(Self.parseISO8601)
                let remaining = min(max(1.0 - usedPercent, 0), 1)
                windows.append(QuotaWindow(
                    id: "\(idx)-\(rawTitle)-\(label)",
                    title: title,
                    remaining: remaining,
                    resetsAt: resetsAt,
                    isStale: limitsStale
                ))
            }
        }

        let groups: [QuotaGroup] = windows.isEmpty ? [] : [
            QuotaGroup(id: id, shortName: name, displayName: name, windows: windows)
        ]

        var balance: Balance?
        if let rawBalance = root["balance"] as? [String: Any],
           let remaining = (rawBalance["remaining"] as? NSNumber)?.doubleValue {
            balance = Balance(
                remaining: remaining,
                funded: (rawBalance["funded"] as? NSNumber)?.doubleValue ?? 0,
                spent: (rawBalance["spent"] as? NSNumber)?.doubleValue ?? 0,
                currency: rawBalance["currency"] as? String ?? "USD",
                estimated: rawBalance["estimated"] as? Bool ?? false
            )
        }

        return AgentUsageSnapshot(
            providerID: id,
            providerName: name,
            tierLabel: tier,
            usageStatusText: statusText,
            authHelpText: authHelp,
            groups: groups,
            balance: balance,
            telemetry: nil,
            todayTotalTokens: todayTokens,
            updatedAt: updatedAt
        )
    }

    private static func localizedWindowTitle(label: String, title: String) -> String {
        let lowerLabel = label.lowercased()
        let lowerTitle = title.lowercased()
        if lowerTitle == "session" || lowerLabel.contains("5-hour") || lowerLabel.contains("5h") {
            return String(localized: "5h 窗口")
        }
        if lowerTitle == "weekly" || lowerLabel == "weekly (7-day)" || (lowerLabel.contains("7-day") && lowerTitle.isEmpty) {
            return String(localized: "周额度")
        }
        if lowerTitle == "monthly" || lowerLabel.contains("30-day") {
            return String(localized: "月额度")
        }
        if !title.isEmpty { return title }
        if !label.isEmpty { return label }
        return String(localized: "额度")
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    /// Compact countdown matching desktop plugin: `3h32m`, `5d21h`, `18m`.
    static func formatShortReset(until date: Date?, now: Date = .now) -> String? {
        guard let date else { return nil }
        let seconds = Int(date.timeIntervalSince(now))
        guard seconds > 0 else { return nil }
        let minutes = max(seconds / 60, 1)
        let hours = minutes / 60
        let days = hours / 24
        if days > 0 { return "\(days)d\(hours % 24)h" }
        if hours > 0 { return "\(hours)h\(minutes % 60)m" }
        return "\(minutes)m"
    }
}

/// Caches and refreshes live agent quota + context telemetry per conversation / host.
@MainActor
@Observable
final class AgentUsageStore {
    static let shared = AgentUsageStore()

    private struct Key: Hashable {
        let hostID: UUID
        let kind: AgentKind
        let sessionID: String
    }

    private struct Entry {
        var snapshot: AgentUsageSnapshot?
        var fetchedAt: Date
    }

    private var cache: [Key: Entry] = [:]
    private var loadingKeys: Set<Key> = []

    private func key(for conversation: AgentConversation) -> Key {
        Key(hostID: conversation.target.hostID, kind: conversation.kind, sessionID: conversation.sessionID ?? "")
    }

    func snapshot(for conversation: AgentConversation) -> AgentUsageSnapshot? {
        let sid = conversation.sessionID ?? ""
        if !sid.isEmpty, let exact = cache[key(for: conversation)]?.snapshot {
            return exact
        }
        // Share account/host-level quota pools across sessions, but NEVER leak another
        // session's context usage / TPS / cache telemetry into a new or different window.
        if let exactNoSession = cache[Key(hostID: conversation.target.hostID, kind: conversation.kind, sessionID: "")]?.snapshot {
            return exactNoSession.quotaOnly()
        }
        return cache.first { $0.key.hostID == conversation.target.hostID && $0.key.kind == conversation.kind }?.value.snapshot?.quotaOnly()
    }

    func isLoading(for conversation: AgentConversation) -> Bool {
        loadingKeys.contains(key(for: conversation))
    }

    func load(for conversation: AgentConversation, force: Bool = false) async {
        let requestedSID = conversation.sessionID
        let k = Key(hostID: conversation.target.hostID, kind: conversation.kind, sessionID: requestedSID ?? "")
        let ttl: TimeInterval = conversation.isRunning ? 3 : 20
        if !force, let cached = cache[k], Date.now.timeIntervalSince(cached.fetchedAt) < ttl {
            return
        }
        guard !loadingKeys.contains(k) else { return }
        loadingKeys.insert(k)
        defer { loadingKeys.remove(k) }

        let script = Self.fetchScript(kind: conversation.kind, sessionID: requestedSID, refresh: force)
        do {
            let data = try await conversation.connection.captureData(script, timeout: force ? 20 : 12, limit: 256_000)
            let parsed = AgentUsageSnapshot.parse(data, kind: conversation.kind)
            let stored = (requestedSID?.isEmpty ?? true) ? parsed?.quotaOnly() : parsed
            cache[k] = Entry(snapshot: stored, fetchedAt: .now)
            if let sid = requestedSID, !sid.isEmpty,
               conversation.sessionID == sid,
               let ctx = stored?.telemetry, ctx.usedTokens > 0, ctx.maxTokens > 0 {
                conversation.syncContextUsage(used: ctx.usedTokens, limit: ctx.maxTokens)
            }
        } catch {
            if cache[k] == nil {
                cache[k] = Entry(snapshot: nil, fetchedAt: .now)
            }
        }
    }

    private static func usageFileIDs(for kind: AgentKind) -> [String] {
        kind.driver.capabilities.usageFileIDs
    }

    private static func fetchScript(kind: AgentKind, sessionID: String?, refresh: Bool) -> String {
        let ids = usageFileIDs(for: kind)
        let primary = ids.first ?? kind.rawValue
        let list = ids.map { ShellQuoting.quote($0) }.joined(separator: " ")

        let omarchyFallback: String = {
            let refreshLine = refresh
                ? #"if command -v omarchy-agent-usage-update >/dev/null 2>&1; then omarchy-agent-usage-update --limits-only \#(ShellQuoting.quote(primary)) >/dev/null 2>&1 || true; fi"#
                : ""
            return """
            \(refreshLine)
            dir="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/agents/usage"
            for id in \(list); do
              if [ -r "$dir/$id.json" ]; then
                cat "$dir/$id.json"
                exit 0
              fi
            done
            """
        }()

        if kind == .freehand {
            guard let rawSID = sessionID, !rawSID.isEmpty else { return omarchyFallback }
            let sid = ShellQuoting.quote(rawSID)
            return """
            if command -v python3 >/dev/null 2>&1; then
              CONCH_FH_SID=\(sid) python3 - <<'PY' 2>/dev/null && exit 0
            import json, os, sys
            sid = os.environ.get("CONCH_FH_SID", "").strip()
            if not sid or "/" in sid or ".." in sid:
                sys.exit(1)
            sdir = os.path.join(os.path.expanduser("~/.freehand/sessions"), sid)
            if not os.path.isdir(sdir):
                sys.exit(1)
            meta = {}
            try:
                meta = json.load(open(os.path.join(sdir, ".state", "meta.json"), encoding="utf-8"))
            except Exception:
                pass
            cfg = {}
            for p in (os.path.join(sdir, "config.json"), os.path.expanduser("~/.freehand/config.json")):
                try:
                    c = json.load(open(p, encoding="utf-8"))
                    if isinstance(c, dict):
                        if not cfg.get("model") and c.get("model"):
                            cfg["model"] = c.get("model")
                        if not cfg.get("context_window") and c.get("context_window"):
                            cfg["context_window"] = c.get("context_window")
                except Exception:
                    pass
            used = int(meta.get("last_context_tokens") or 0)
            limit = int(cfg.get("context_window") or 0)
            inp = int(meta.get("input_tokens") or 0)
            cached = int(meta.get("cached_tokens") or 0)
            out_tok = int(meta.get("output_tokens") or 0)
            turns = int(meta.get("model_calls") or meta.get("turn") or 0)
            if used <= 0 and inp <= 0 and out_tok <= 0:
                sys.exit(1)
            uncached = max(0, inp - cached)
            hit_rate = (cached / inp) if inp > 0 else 0.0
            sys_c = usr_c = asst_c = tool_c = 0
            try:
                pm = os.path.join(sdir, "prompt.md")
                if os.path.isfile(pm):
                    sys_c += len(open(pm, encoding="utf-8", errors="ignore").read())
            except Exception:
                pass
            tr = None
            for tp in (os.path.join(sdir, "transcript.json"), os.path.join(sdir, ".state", "transcript.last_good.json")):
                try:
                    tr = json.load(open(tp, encoding="utf-8"))
                    break
                except Exception:
                    pass
            def text_len(v):
                if isinstance(v, str):
                    return len(v)
                if isinstance(v, list):
                    return sum(text_len(x) for x in v)
                if isinstance(v, dict):
                    return sum(text_len(x) for x in v.values())
                return 0
            if isinstance(tr, dict):
                for it in tr.get("items") or []:
                    if not isinstance(it, dict):
                        continue
                    role = it.get("role") or ""
                    c = it.get("content")
                    if role == "system":
                        sys_c += text_len(c)
                    elif role == "tool":
                        tool_c += text_len(c)
                    elif role == "user":
                        if isinstance(c, str):
                            rem = c
                            for tag in ("</context>", "</conch-client>"):
                                if tag in rem:
                                    pre, rem = rem.split(tag, 1)
                                    sys_c += len(pre) + len(tag)
                            usr_c += len(rem)
                        else:
                            usr_c += text_len(c)
                    elif role == "assistant":
                        asst_c += text_len(c) + text_len(it.get("reasoning_content")) + text_len(it.get("tool_calls"))
            total_c = sys_c + usr_c + asst_c + tool_c
            out = {
                "source": "freehand-live",
                "model": cfg.get("model") or "",
                "turns": turns,
                "context": {"usedTokens": used, "maxTokens": limit, "model": cfg.get("model") or ""},
                "cache": {
                    "inputTokens": inp,
                    "cachedTokens": cached,
                    "uncachedTokens": uncached,
                    "outputTokens": out_tok,
                    "hitRate": hit_rate,
                },
            }
            if total_c > 0:
                out["transcriptStats"] = {
                    "systemTokens": max(1, sys_c // 3) if sys_c > 0 else 0,
                    "userTokens": max(1, usr_c // 3) if usr_c > 0 else 0,
                    "assistantTokens": max(1, asst_c // 3) if asst_c > 0 else 0,
                    "toolTokens": max(1, tool_c // 3) if tool_c > 0 else 0,
                    "totalTokens": max(1, total_c // 3),
                    "estimated": True,
                }
            print(json.dumps(out, ensure_ascii=False))
            PY
            fi
            \(omarchyFallback)
            """
        }

        guard kind == .agy else { return omarchyFallback }

        let sid = ShellQuoting.quote(sessionID ?? "")
        let forceFlag = refresh ? "1" : "0"
        return """
        PRISM_STORE="$HOME/.gemini/config/plugins/obsidian-prism/vendor/pulse-dashboard/sidecars/panel/store.mjs"
        if [ -r "$PRISM_STORE" ] && command -v node >/dev/null 2>&1; then
          CONCH_SID=\(sid) CONCH_FORCE=\(forceFlag) node --input-type=module - <<'JS' 2>/dev/null && exit 0
        import fs from "node:fs";
        import path from "node:path";
        import os from "node:os";
        const sid = process.env.CONCH_SID || "";
        const safeSid = (typeof sid === "string" && /^[A-Za-z0-9._-]+$/.test(sid) && !sid.includes("..")) ? sid : "";
        const force = process.env.CONCH_FORCE === "1";
        const home = os.homedir();
        const panelDir = path.join(home, ".gemini/config/plugins/obsidian-prism/vendor/pulse-dashboard/sidecars/panel");
        const storePath = path.join(panelDir, "store.mjs");
        const dataDir = path.join(home, ".gemini/antigravity/sidecar_data/obsidian-prism/telemetry");
        const { MetricsStore } = await import(storePath);
        const { trajectoryMetrics } = await import(path.join(panelDir, "metrics.mjs"));
        const s = new MetricsStore({ dataDir });
        // Never selectLatest when sid is empty: a brand-new window must start at 0% and only fetch quota pools.
        const snap = await s.snapshot({ conversationId: sid || null, force, quotaRefresh: true, selectLatest: false });
        let sp = sid ? (snap.speed || null) : null;
        // CLI/ACP sessions may not appear in desktop GetAllCascadeTrajectories summaries immediately;
        // query GetCascadeTrajectory directly so live TPS, cache hit rate and context fill still work.
        if (sid && !sp) {
          try {
            await s.client.discover();
            const raw = await s.client.call("GetCascadeTrajectory", { cascadeId: sid });
            if (raw?.trajectory) sp = trajectoryMetrics(raw);
          } catch {}
        }
        let savedStats = null;
        if (safeSid) {
          const histRoot = path.join(dataDir, "history-v1");
          try {
            for (const acc of fs.readdirSync(histRoot)) {
              const f = path.join(histRoot, acc, safeSid + ".json");
              if (fs.existsSync(f)) {
                const j = JSON.parse(fs.readFileSync(f, "utf8"));
                if (j?.metrics?.transcriptStats?.totalTokens > 0) { savedStats = j.metrics.transcriptStats; break; }
              }
            }
          } catch {}
        }

        // Reconcile stale desktop language_server snapshots against live transcript logs on disk:
        // CLI/ACP runs append every step to ~/.gemini/antigravity/brain/<sid>/.system_generated/logs/,
        // while GetCascadeTrajectory often stays stuck on the initial few steps.
        let liveTranscript = null;
        if (safeSid) {
          try {
            const logsDir = path.join(home, ".gemini/antigravity/brain", safeSid, ".system_generated/logs");
            const fullPath = path.join(logsDir, "transcript_full.jsonl");
            const compactPath = path.join(logsDir, "transcript.jsonl");
            let tp = null;
            try {
              const st = fs.statSync(fullPath);
              if (st.size > 0 && st.size <= 25 * 1024 * 1024) tp = fullPath;
            } catch {}
            if (!tp && fs.existsSync(compactPath)) tp = compactPath;
            if (tp) {
              const estTok = (str) => (str ? Math.ceil(Buffer.byteLength(str, "utf8") / 3.5) : 0);
              let reqCount = 0, userTurns = 0, sumU = 0, sumCR = 0, sumCW = 0, sumO = 0;
              let firstPrompt = 0, firstUserTok = 0, gotFirstUser = false, lastPrompt = 0, prevPrompt = 0;
              let msgEst = 0, toolEst = 0, extraSysEst = 0, lastModel = null;
              for (const line of fs.readFileSync(tp, "utf8").split("\\n")) {
                if (!line.trim()) continue;
                let j;
                try { j = JSON.parse(line); } catch { continue; }
                if (j.type === "USER_INPUT") {
                  userTurns++;
                  const t = estTok(typeof j.content === "string" ? j.content : JSON.stringify(j.content || ""));
                  if (!gotFirstUser) { firstUserTok = t; gotFirstUser = true; }
                  msgEst += t;
                } else if (j.type === "SYSTEM_MESSAGE") {
                  extraSysEst += estTok(typeof j.content === "string" ? j.content : JSON.stringify(j.content || ""));
                } else if (j.type === "GENERIC") {
                  toolEst += estTok(typeof j.content === "string" ? j.content : JSON.stringify(j.content || ""));
                } else if (j.type === "PLANNER_RESPONSE") {
                  const u = Number(j.input_tokens) || 0;
                  const cr = Number(j.cache_read_tokens) || 0;
                  const cw = Number(j.cache_write_tokens) || 0;
                  const o = Number(j.output_tokens) || 0;
                  const prompt = u + cr + cw;
                  if (prompt > 0 || o > 0) {
                    reqCount++;
                    sumU += u; sumCR += cr; sumCW += cw; sumO += o;
                    if (!firstPrompt && prompt > 0) firstPrompt = prompt;
                    if (prevPrompt > 40000 && prompt > 0 && prompt < prevPrompt * 0.65) {
                      msgEst = 0; toolEst = 0; extraSysEst = 0;
                    }
                    if (prompt > 0) { lastPrompt = prompt; prevPrompt = prompt; }
                  }
                  if (j.model) lastModel = j.model;
                  msgEst += estTok(typeof j.content === "string" ? j.content : "") + estTok(typeof j.thinking === "string" ? j.thinking : "");
                  if (j.tool_calls) toolEst += estTok(JSON.stringify(j.tool_calls));
                }
              }
              if (reqCount > 0 && lastPrompt > 0) {
                const totalInput = sumU + sumCR + sumCW;
                const baseSys = firstPrompt > 0 ? Math.max(2000, firstPrompt - firstUserTok) : 12000;
                const sysTok = Math.min(Math.round(baseSys + extraSysEst * 0.5), Math.round(lastPrompt * 0.5));
                const rem = Math.max(0, lastPrompt - sysTok);
                const contentSum = Math.max(msgEst + toolEst, 1);
                const toolTok = Math.round(rem * (toolEst / contentSum));
                const msgTok = Math.max(0, rem - toolTok);
                liveTranscript = {
                  reqCount,
                  userTurns,
                  lastModel,
                  usedTokens: lastPrompt,
                  cache: {
                    hitRate: totalInput > 0 ? sumCR / totalInput : 0,
                    inputTokens: totalInput,
                    cachedTokens: sumCR,
                    uncachedTokens: sumU,
                    outputTokens: sumO
                  },
                  transcriptStats: {
                    systemTokens: sysTok,
                    userTokens: msgTok,
                    assistantTokens: 0,
                    toolTokens: toolTok,
                    totalTokens: lastPrompt,
                    estimated: false
                  }
                };
              }
            }
          } catch {}
        }

        let tierLabel = "";
        try {
          const agyJson = path.join(process.env.XDG_STATE_HOME || path.join(home, ".local/state"), "omarchy/agents/usage/agy.json");
          if (fs.existsSync(agyJson)) tierLabel = JSON.parse(fs.readFileSync(agyJson, "utf8")).tierLabel || "";
        } catch {}

        // Per-model weekly token aggregation bound strictly to each quota group's weekly reset cycle
        // (`[resetAt - 7d, resetAt]`). Models with 0 usage in the current cycle are omitted.
        const WEEK_MS = 7 * 24 * 60 * 60 * 1000;
        const nowMs = Date.now();
        const groupWindows = {};
        let fallbackWin = null;
        for (const g of (snap.groups || [])) {
          const resetStr = g?.windows?.weekly?.resetAt;
          const endMs = resetStr ? Date.parse(resetStr) : NaN;
          if (Number.isFinite(endMs) && endMs > 0) {
            const w = { startMs: endMs - WEEK_MS, endMs, resetAt: resetStr };
            groupWindows[g.id] = w;
            if (!fallbackWin) fallbackWin = w;
          }
        }
        if (!fallbackWin) fallbackWin = { startMs: nowMs - WEEK_MS, endMs: nowMs + 60000, resetAt: null };
        const minStartMs = Math.min(...Object.values(groupWindows).map(w => w.startMs), fallbackWin.startMs);
        function normModel(raw) {
          const v = String(raw || "").trim();
          if (!v) return null;
          const l = v.toLowerCase();
          if (l.includes("neon")) return { id: "gemini-4-neon", name: "Gemini 4 Neon", group: "gemini" };
          if (l.includes("carbon")) return { id: "gemini-4-carbon", name: "Gemini 4 Carbon", group: "gemini" };
          if (l.includes("hydrogen")) return { id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen", group: "gemini" };
          if (l.includes("argon")) return { id: "gemini-4-argon", name: "Gemini 4 Argon", group: "gemini" };
          if (l.includes("3.8") && l.includes("flash")) return { id: "gemini-3.8-flash", name: "Gemini 3.8 Flash", group: "gemini" };
          if (l.includes("3.6") && l.includes("flash")) return { id: "gemini-3.6-flash", name: "Gemini 3.6 Flash", group: "gemini" };
          if (l.includes("3.5") && l.includes("lite")) return { id: "gemini-3.5-flash-lite", name: "Gemini 3.5 Flash-Lite", group: "gemini" };
          if (l.includes("3.5") && l.includes("flash")) return { id: "gemini-3.5-flash", name: "Gemini 3.5 Flash", group: "gemini" };
          if (l.includes("3.1") && l.includes("lite")) return { id: "gemini-3.1-flash-lite", name: "Gemini 3.1 Flash-Lite", group: "gemini" };
          if (l.includes("3.1") && l.includes("pro")) return { id: "gemini-3.1-pro", name: "Gemini 3.1 Pro", group: "gemini" };
          if (l.includes("g1-pro") || l.includes("orchestrator")) return { id: "gemini-4-carbon", name: "Gemini 4 Carbon", group: "gemini" };
          if (l.includes("opus") && (l.includes("5.5") || l.includes("5-5"))) return { id: "claude-opus-5.5", name: "Claude Opus 5.5", group: "3p" };
          if (l.includes("sonnet") && (l.includes("5.5") || l.includes("5-5"))) return { id: "claude-sonnet-5.5", name: "Claude Sonnet 5.5", group: "3p" };
          if (l.includes("haiku") && (l.includes("5.5") || l.includes("5-5"))) return { id: "claude-haiku-5.5", name: "Claude Haiku 5.5", group: "3p" };
          if (l.includes("opus")) return { id: "claude-opus", name: "Claude Opus", group: "3p" };
          if (l.includes("sonnet")) return { id: "claude-sonnet", name: "Claude Sonnet", group: "3p" };
          if (l.includes("claude")) return { id: l, name: v, group: "3p" };
          if (l.includes("gpt")) return { id: l, name: v, group: "3p" };
          return { id: l.replace(/-(xhigh|high|medium|low)$/, ""), name: v, group: "gemini" };
        }
        function formatModelLabel(raw) {
          const info = normModel(raw);
          if (!info) return null;
          const l = String(raw || "").toLowerCase();
          const eff = l.endsWith("-xhigh") ? " (XHigh)" : l.endsWith("-high") ? " (High)" : l.endsWith("-medium") ? " (Medium)" : l.endsWith("-low") ? " (Low)" : "";
          return info.name + eff;
        }
        if (liveTranscript) {
          const spReqs = sp?.cache?.measuredRequests || 0;
          const spUsed = sp?.context?.usedTokens || 0;
          if (!sp || liveTranscript.reqCount > spReqs || liveTranscript.usedTokens > spUsed) {
            const maxTok = sp?.context?.maxTokens || 512000;
            const usedTok = liveTranscript.usedTokens;
            const usedFrac = maxTok > 0 ? Math.min(Math.max(usedTok / maxTok, 0), 1) : 0;
            const label = formatModelLabel(liveTranscript.lastModel) || sp?.model || sp?.context?.model || null;
            sp = {
              ...(sp || {}),
              model: label,
              turns: liveTranscript.userTurns > 0 ? liveTranscript.userTurns : (sp?.turns ?? null),
              cache: liveTranscript.cache,
              counts: null,
              context: {
                ...(sp?.context || {}),
                usedTokens: usedTok,
                maxTokens: maxTok,
                remainingTokens: Math.max(0, maxTok - usedTok),
                usedFraction: usedFrac,
                remainingFraction: Math.max(0, 1 - usedFrac),
                estimated: false,
                model: label
              },
              transcriptStats: liveTranscript.transcriptStats
            };
          }
        }
        const ts = (sp?.transcriptStats?.totalTokens > 0 ? sp.transcriptStats : null) || savedStats;
        const histModelMap = new Map();
        try {
          const histRoot = path.join(dataDir, "history-v1");
          for (const acc of fs.readdirSync(histRoot)) {
            const accDir = path.join(histRoot, acc);
            for (const fn of fs.readdirSync(accDir)) {
              if (!fn.endsWith(".json")) continue;
              try {
                const j = JSON.parse(fs.readFileSync(path.join(accDir, fn), "utf8"));
                const m = j?.metrics?.model || j?.metrics?.context?.model;
                if (m) histModelMap.set(fn.slice(0, -5), m);
              } catch {}
            }
          }
        } catch {}
        const weeklyAgg = new Map();
        try {
          const brainRoot = path.join(home, ".gemini/antigravity/brain");
          for (const ent of fs.readdirSync(brainRoot, { withFileTypes: true })) {
            if (!ent.isDirectory()) continue;
            const tp = path.join(brainRoot, ent.name, ".system_generated/logs/transcript.jsonl");
            let st;
            try { st = fs.statSync(tp); } catch { continue; }
            if (st.mtimeMs < minStartMs) continue;
            const rows = [];
            let fileModel = null;
            for (const line of fs.readFileSync(tp, "utf8").split("\\n")) {
              if (!line.includes('"PLANNER_RESPONSE"')) continue;
              let j;
              try { j = JSON.parse(line); } catch { continue; }
              if (j.type !== "PLANNER_RESPONSE") continue;
              if (j.model && !fileModel) fileModel = j.model;
              rows.push(j);
            }
            const fallbackM = fileModel || histModelMap.get(ent.name) || null;
            let activeModel = null;
            for (const j of rows) {
              if (j.model) activeModel = j.model;
              const reqMs = j.created_at ? Date.parse(j.created_at) : NaN;
              if (!Number.isFinite(reqMs) || reqMs < minStartMs) continue;
              const info = normModel(j.model || activeModel || fallbackM);
              if (!info) continue;
              const win = groupWindows[info.group] || fallbackWin;
              if (reqMs < win.startMs || reqMs > win.endMs) continue;
              const uncached = Number(j.input_tokens) || 0;
              const cacheRead = Number(j.cache_read_tokens) || 0;
              const cacheWrite = Number(j.cache_write_tokens) || 0;
              const output = Number(j.output_tokens) || 0;
              if (uncached + cacheRead + cacheWrite + output <= 0) continue;
              let cur = weeklyAgg.get(info.id);
              if (!cur) {
                cur = { id: info.id, displayName: info.name, groupId: info.group, uncachedInput: 0, cacheRead: 0, cacheWrite: 0, output: 0, resetsAt: win.resetAt };
                weeklyAgg.set(info.id, cur);
              }
              cur.uncachedInput += uncached;
              cur.cacheRead += cacheRead;
              cur.cacheWrite += cacheWrite;
              cur.output += output;
            }
          }
        } catch {}
        const weeklyModels = [...weeklyAgg.values()].sort((a, b) =>
          (b.uncachedInput + b.cacheRead + b.cacheWrite + b.output) - (a.uncachedInput + a.cacheRead + a.cacheWrite + a.output)
        );
        console.log(JSON.stringify({
          source: "obsidian-prism",
          tierLabel,
          groups: snap.groups || [],
          weeklyModels,
          speed: sp ? {
            model: sp.model || sp.context?.model || null,
            turns: sp.turns ?? null,
            ttftSeconds: sp.ttftSeconds ?? null,
            tps: sp.tps ?? null,
            latestTps: sp.latestTps ?? null,
            modelSeconds: sp.modelSeconds ?? null,
            toolSeconds: sp.toolSeconds ?? null,
            cache: sp.cache ? {
              hitRate: sp.cache.hitRate,
              inputTokens: sp.cache.inputTokens,
              cachedTokens: sp.cache.cachedTokens,
              uncachedTokens: sp.cache.uncachedTokens,
              outputTokens: sp.cache.outputTokens
            } : null,
            counts: sp.counts || null,
            context: sp.context || null,
            transcriptStats: ts || null
          } : null
        }));
        process.exit(0);
        JS
        fi
        \(omarchyFallback)
        """
    }
}
