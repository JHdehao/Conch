import SwiftUI

/// Always-visible context window ring by the send button.
/// Tapping opens a compact popover showing context fill, 3-part composition breakdown
/// (system & rules / messages / tool output), TTFT/TPS/cache telemetry, and live
/// 5h / weekly quota pools (e.g. Gemini & Claude on Antigravity desktop).
struct ContextRing: View {
    let used: Int
    let limit: Int
    var conversation: AgentConversation? = nil
    var liveMetrics: AgentTurnMetrics? = nil
    var assistantTelemetry: AssistantTelemetry? = nil

    @State private var showingPopover = false

    private var fraction: Double { limit > 0 ? min(max(Double(used) / Double(limit), 0), 1) : 0 }
    private var percent: Int { Int((fraction * 100).rounded()) }
    private var isCritical: Bool { fraction >= 0.85 }
    private var tint: Color { isCritical ? .orange : (used > 0 ? .accentColor : .secondary) }

    var body: some View {
        Button { showingPopover = true } label: {
            ZStack {
                Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 2.5)
                if fraction > 0 {
                    Circle()
                        .trim(from: 0, to: max(fraction, 0.03))
                        .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: 16, height: 16)
            .frame(minWidth: 30, minHeight: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(limit > 0
              ? String(localized: "上下文已用 \(percent)%（\(formatTokens(used)) / \(formatTokens(limit))）")
              : String(localized: "查看上下文与实时额度"))
        .animation(.snappy(duration: 0.3), value: fraction)
        .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
            ContextQuotaPopover(used: used, limit: limit, conversation: conversation, fallbackMetrics: liveMetrics, assistantTelemetry: assistantTelemetry)
                .presentationCompactAdaptation(.popover)
        }
    }
}

private struct ContextQuotaPopover: View {
    let used: Int
    let limit: Int
    let conversation: AgentConversation?
    let fallbackMetrics: AgentTurnMetrics?
    let assistantTelemetry: AssistantTelemetry?

    @State private var store = AgentUsageStore.shared
    @State private var selectedGroupID: String?

    private var snapshot: AgentUsageSnapshot? {
        conversation.flatMap { store.snapshot(for: $0) }
    }

    private var isLoading: Bool {
        conversation.map { store.isLoading(for: $0) } ?? false
    }

    private var hasStartedSession: Bool {
        guard let conversation else { return used > 0 || !(fallbackMetrics?.isEmpty ?? true) }
        return !(conversation.sessionID?.isEmpty ?? true) || used > 0
    }

    private var sessionTelemetry: AgentUsageSnapshot.ContextTelemetry? {
        hasStartedSession ? snapshot?.telemetry : nil
    }

    private var effectiveUsed: Int {
        guard hasStartedSession else { return 0 }
        if let t = sessionTelemetry, t.usedTokens > 0 {
            return t.usedTokens
        }
        return used
    }

    private var effectiveLimit: Int {
        if let t = sessionTelemetry, t.maxTokens > 0 {
            return t.maxTokens
        }
        if limit > 0 { return limit }
        if let convLimit = conversation?.effectiveContextLimit, convLimit > 0 { return convLimit }
        if conversation?.kind == .agy { return AgentConversation.agyAutoCompactLimit }
        return 0
    }

    private var fraction: Double {
        effectiveLimit > 0 ? min(max(Double(effectiveUsed) / Double(effectiveLimit), 0), 1) : 0
    }

    private var usedPercent: Int { Int((fraction * 100).rounded()) }
    private var remainingPercent: Int { max(0, 100 - usedPercent) }
    private var isCritical: Bool { fraction >= 0.85 }

    private var segments: [AgentUsageSnapshot.ContextSegment] {
        guard effectiveUsed > 0 else { return [] }
        if let t = sessionTelemetry, !t.segments.isEmpty {
            return t.segments
        }
        if let segs = assistantTelemetry?.segments, !segs.isEmpty {
            return segs
        }
        if let segs = conversation?.estimatedSegments(limit: effectiveLimit), !segs.isEmpty {
            return segs
        }
        return AgentUsageSnapshot.fallbackSegments(used: effectiveUsed, limit: effectiveLimit)
    }

    private var activeModelDisplay: String? {
        if let m = sessionTelemetry?.model, !m.isEmpty { return m }
        if let m = assistantTelemetry?.modelName, !m.isEmpty { return m }
        guard let conversation else { return nil }
        let label = conversation.shortModelLabel
        return label.isEmpty ? conversation.model : label
    }

    private var effectiveLiveMetrics: AgentTurnMetrics? {
        conversation?.liveMetrics ?? fallbackMetrics
    }

    private var displayTps: Double? {
        guard hasStartedSession else { return nil }
        if let rate = sessionTelemetry?.latestTps, rate > 0 { return rate }
        if let rate = sessionTelemetry?.tps, rate > 0 { return rate }
        if let rate = effectiveLiveMetrics?.tps, rate > 0 { return rate }
        return nil
    }

    private var averageTps: Double? {
        guard hasStartedSession else { return nil }
        if let avg = sessionTelemetry?.tps, avg > 0,
           let latest = sessionTelemetry?.latestTps, latest > 0,
           abs(avg - latest) >= 3 {
            return avg
        }
        if let avg = assistantTelemetry?.averageTps, avg > 0,
           let latest = effectiveLiveMetrics?.tps, latest > 0,
           abs(avg - latest) >= 3 {
            return avg
        }
        if let avg = conversation?.averageTps, avg > 0,
           let latest = effectiveLiveMetrics?.tps, latest > 0,
           abs(avg - latest) >= 3 {
            return avg
        }
        return nil
    }

    private var displayTtft: Double? {
        guard hasStartedSession else { return nil }
        if let ttft = sessionTelemetry?.ttftSeconds, ttft > 0 { return ttft }
        if let ttft = effectiveLiveMetrics?.ttftSeconds, ttft > 0 { return ttft }
        return nil
    }

    /// Unified full-session cache counters (picks whichever of remote telemetry or live metrics is fresher).
    private var cumulativeCachePair: (cached: Int, input: Int)? {
        let localIn = effectiveLiveMetrics?.totalInputTokens ?? 0
        let localCached = effectiveLiveMetrics?.cacheReadTokens ?? 0
        let remoteIn = sessionTelemetry?.inputTokens ?? 0
        let remoteCached = sessionTelemetry?.cachedTokens ?? 0
        if remoteIn >= localIn, remoteIn > 0 {
            return (min(remoteCached, remoteIn), remoteIn)
        }
        if localIn > 0 {
            return (min(localCached, localIn), localIn)
        }
        return nil
    }

    private var displayCacheHitRate: Double? {
        guard hasStartedSession else { return nil }
        if let pair = cumulativeCachePair, pair.input > 0 {
            return min(max(Double(pair.cached) / Double(pair.input), 0), 1)
        }
        if let hit = sessionTelemetry?.cacheHitRate, hit.isFinite, hit >= 0 {
            return min(max(hit, 0), 1)
        }
        return nil
    }

    private var displayCacheDetail: String? {
        guard hasStartedSession else { return nil }
        if let pair = cumulativeCachePair {
            return "\(formatTokens(pair.cached)) / \(formatTokens(pair.input))"
        }
        return nil
    }

    private var activeWeeklyModels: [AgentUsageSnapshot.WeeklyModelUsage] {
        guard let models = snapshot?.weeklyModels, !models.isEmpty else { return [] }
        let now = Date.now
        return models.filter { item in
            guard item.totalTokens > 0 else { return false }
            if let reset = item.resetsAt, reset <= now { return false }
            return true
        }
    }

    private var weeklyTotalCostUSD: Double {
        activeWeeklyModels.reduce(0) { $0 + $1.estimatedCostUSD }
    }

    private static func formatUSD(_ amount: Double) -> String {
        if amount > 0 && amount < 0.01 { return "<$0.01" }
        if amount >= 1000 { return String(format: "$%.0f", amount) }
        return String(format: "$%.2f", amount)
    }

    private var activeGroup: AgentUsageSnapshot.QuotaGroup? {
        guard let snapshot, !snapshot.groups.isEmpty else { return nil }
        if let selectedGroupID, let hit = snapshot.groups.first(where: { $0.id == selectedGroupID }) {
            return hit
        }
        if let preferred = snapshot.defaultGroupID(forModel: activeModelDisplay),
           let hit = snapshot.groups.first(where: { $0.id == preferred }) {
            return hit
        }
        return snapshot.groups.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            header
            contextOverview
            if !segments.isEmpty {
                breakdownList
            }
            telemetryMetadata
            if let conversation {
                conversationTotalsSection(for: conversation)
                quotaSection(for: conversation)
            } else if let assistantTelemetry {
                assistantDetailsSection(assistantTelemetry)
            }
        }
        .padding(14)
        .frame(width: 312)
        .task(id: "\(conversation?.id.uuidString ?? "")-\(conversation?.sessionID ?? "")") {
            guard let conversation, !Task.isCancelled else { return }
            await store.load(for: conversation, force: conversation.isRunning)
            // 同一会话已有刷新在跑时 load 会早退；等它结束再同步，避免把旧快照当新结果。
            while store.isLoading(for: conversation) {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled,
                  self.conversation?.id == conversation.id,
                  self.conversation?.sessionID == conversation.sessionID else { return }
            if let t = store.snapshot(for: conversation)?.telemetry, t.usedTokens > 0 {
                conversation.syncContextUsage(used: t.usedTokens, limit: t.maxTokens)
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: conversation?.kind.symbol ?? (assistantTelemetry != nil ? "sparkles" : "chart.pie"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.tint)
            Text("上下文窗口")
                .font(.subheadline.weight(.semibold))
            if conversation?.kind == .agy {
                Text("512K 自动压缩")
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                    .foregroundStyle(.secondary)
            } else if let tier = snapshot?.tierLabel, !tier.isEmpty {
                Text(tier)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(.tint)
            } else if let provider = assistantTelemetry?.providerName, !provider.isEmpty {
                Text(provider)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(.tint)
            } else if let conversation {
                Text(conversation.kind.label)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(.tint)
            }
            Spacer(minLength: 4)
            if let conversation {
                Button {
                    Task { await store.load(for: conversation, force: true) }
                } label: {
                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 22, height: 22)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
                .help("刷新实时额度")
            }
        }
    }

    // MARK: - Context summary + segmented bar

    private var contextOverview: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                if effectiveLimit > 0 {
                    Text("\(usedPercent)% 已用 · \(remainingPercent)% 剩余")
                        .font(.callout.weight(.semibold).monospacedDigit())
                        .foregroundStyle(isCritical ? .orange : (hasStartedSession ? .primary : .secondary))
                } else if effectiveUsed > 0 {
                    Text(verbatim: "\(formatTokens(effectiveUsed)) tok 已用")
                        .font(.callout.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                } else {
                    Text("尚未开始对话")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !hasStartedSession, effectiveLimit > 0 {
                    Text("新会话")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(spacing: 4) {
                if effectiveLimit > 0 {
                    Text(verbatim: "\(formatTokens(effectiveUsed)) / \(formatTokens(effectiveLimit)) tok")
                        .monospacedDigit()
                } else if effectiveUsed > 0 {
                    Text(verbatim: "\(formatTokens(effectiveUsed)) tok")
                        .monospacedDigit()
                }
                Spacer()
                if effectiveLimit > 0, effectiveUsed > 0 {
                    Text("剩余 \(formatTokens(max(effectiveLimit - effectiveUsed, 0)))")
                        .monospacedDigit()
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            SegmentedContextBar(
                segments: segments,
                fallbackFraction: fraction,
                critical: isCritical,
                compactThreshold: 0.85
            )
        }
    }

    // MARK: - 3-part composition breakdown

    private var breakdownList: some View {
        VStack(spacing: 4) {
            ForEach(segments) { seg in
                let pct = seg.windowFraction * 100
                HStack(spacing: 7) {
                    Circle()
                        .fill(Self.color(for: seg.kind, critical: isCritical))
                        .frame(width: 7, height: 7)
                    Text(Self.label(for: seg.kind))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(verbatim: "\(formatTokens(seg.tokens))")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.primary)
                    Text(verbatim: String(format: "%.1f%%", pct))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .frame(width: 38, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - TPS / Cache Hit / Model

    @ViewBuilder
    private var telemetryMetadata: some View {
        let hasMetricsCard = displayTps != nil || displayCacheHitRate != nil
        if hasMetricsCard || displayTtft != nil || activeModelDisplay != nil {
            VStack(alignment: .leading, spacing: 7) {
                if hasMetricsCard {
                    performanceMetricsRow
                } else if let ttft = displayTtft {
                    Text(verbatim: String(format: "TTFT %.2fs", ttft))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let model = activeModelDisplay, !model.isEmpty {
                    HStack(spacing: 8) {
                        Text("当前模型")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(model)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
        }
    }

    private var performanceMetricsRow: some View {
        HStack(spacing: 8) {
            metricTile(
                symbol: "bolt.fill",
                symbolColor: .orange,
                title: "输出速率",
                value: displayTps.map { String(format: "%.1f", $0) } ?? "—",
                unit: displayTps != nil ? "tok/s" : nil,
                valueColor: .primary,
                subtitle: tpsSubtitle
            )
            metricTile(
                symbol: "memorychip",
                symbolColor: cacheHitTint,
                title: "缓存命中",
                value: displayCacheHitRate.map { String(format: "%.1f%%", $0 * 100) } ?? "—",
                unit: nil,
                valueColor: displayCacheHitRate != nil ? cacheHitTint : .secondary,
                subtitle: displayCacheDetail
            )
        }
    }

    private var tpsSubtitle: String? {
        var parts: [String] = []
        if let avg = averageTps { parts.append(String(format: "均 %.1f", avg)) }
        if let ttft = displayTtft { parts.append(String(format: "TTFT %.1fs", ttft)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var cacheHitTint: Color {
        guard let hit = displayCacheHitRate else { return .secondary }
        if hit >= 0.70 { return .green }
        if hit >= 0.30 { return .accentColor }
        return .primary
    }

    private func metricTile(
        symbol: String,
        symbolColor: Color,
        title: LocalizedStringKey,
        value: String,
        unit: String?,
        valueColor: Color,
        subtitle: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(symbolColor)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(verbatim: value)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(valueColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if let unit {
                    Text(verbatim: unit)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            if let subtitle {
                Text(verbatim: subtitle)
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Conversation cumulative totals (Freehand / Claude / Codex / AGY)

    @ViewBuilder
    private func conversationTotalsSection(for conversation: AgentConversation) -> some View {
        let local = conversation.liveMetrics
        let remote = snapshot?.telemetry
        let localIn = local?.totalInputTokens ?? 0
        let remoteIn = remote?.inputTokens ?? 0
        let useRemote = remote != nil && (remoteIn >= localIn) && (remoteIn > 0 || (remote?.outputTokens ?? 0) > 0)
        let totalIn = useRemote ? remoteIn : localIn
        let totalCache = useRemote ? (remote?.cachedTokens ?? 0) : (local?.cacheReadTokens ?? 0)
        let totalOut = useRemote ? (remote?.outputTokens ?? 0) : (local?.outputTokens ?? 0)
        let turns = max(remote?.turnCount ?? 0, conversation.turnCount)
        if totalIn > 0 || totalOut > 0 {
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text("本会话累计")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if turns > 0 {
                        Text(verbatim: "\(turns) 轮")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                HStack(spacing: 6) {
                    compactStat(label: "输入", value: formatTokens(totalIn))
                    compactStat(label: "缓存", value: formatTokens(totalCache))
                    compactStat(label: "输出", value: formatTokens(totalOut))
                }
            }
        }
    }

    // MARK: - Assistant details (lazy tool groups & session totals)

    @ViewBuilder
    private func assistantDetailsSection(_ info: AssistantTelemetry) -> some View {
        Divider()
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("按需工具")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: "\(info.activeToolCount) / \(info.totalToolCount)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.primary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    toolChip("核心", accent: true)
                    ForEach(info.activeGroups, id: \.self) { group in
                        toolChip("+\(group)", accent: false)
                    }
                }
            }

            if info.turns > 0 {
                HStack(spacing: 8) {
                    Text("本会话累计")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(verbatim: "\(info.turns) 轮")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                HStack(spacing: 6) {
                    compactStat(label: "输入", value: formatTokens(info.totalInputTokens))
                    compactStat(label: "缓存", value: formatTokens(info.totalCacheReadTokens))
                    compactStat(label: "输出", value: formatTokens(info.totalOutputTokens))
                }
            }
        }
    }

    private func toolChip(_ title: String, accent: Bool) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(accent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.07), in: Capsule())
            .foregroundStyle(accent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
    }

    private func compactStat(label: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Text(verbatim: value)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Live quota section (Gemini / Claude switchable + 5h & Weekly)

    @ViewBuilder
    private func quotaSection(for conversation: AgentConversation) -> some View {
        if let snapshot, snapshot.hasQuotaContent {
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                if !snapshot.usageStatusText.isEmpty || !snapshot.authHelpText.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        if !snapshot.usageStatusText.isEmpty {
                            Text(snapshot.usageStatusText)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                        if !snapshot.authHelpText.isEmpty {
                            Text(snapshot.authHelpText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                if let balance = snapshot.balance {
                    balanceRow(balance)
                }

                if let group = activeGroup {
                    HStack(spacing: 6) {
                        Text(group.displayName)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        if let minRem = group.minRemaining {
                            paceBadge(remaining: minRem)
                        }
                        Spacer(minLength: 4)
                        if snapshot.groups.count > 1 {
                            HStack(spacing: 2) {
                                ForEach(snapshot.groups) { g in
                                    let selected = g.id == group.id
                                    Button {
                                        selectedGroupID = g.id
                                    } label: {
                                        Text(g.shortName)
                                            .font(.system(size: 11, weight: selected ? .semibold : .medium))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(selected ? Color.accentColor.opacity(0.2) : Color.clear, in: Capsule())
                                            .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(2)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                    }

                    ForEach(group.windows) { window in
                        quotaWindowRow(window)
                    }
                }

                if !activeWeeklyModels.isEmpty {
                    weeklyModelsSection
                }

                if snapshot.todayTotalTokens > 0 || snapshot.updatedAt != nil {
                    HStack(spacing: 6) {
                        if snapshot.todayTotalTokens > 0 {
                            Text("今日 \(formatTokens(snapshot.todayTotalTokens))")
                                .monospacedDigit()
                        }
                        Spacer()
                        if let updatedAt = snapshot.updatedAt {
                            Text(updatedAt, format: .relative(presentation: .named))
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
            }
        } else if isLoading {
            Divider()
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在连接实时额度接口…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        }
    }

    private var weeklyModelsSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("本周模型用量")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(verbatim: "≈ \(Self.formatUSD(weeklyTotalCostUSD))")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
            }
            VStack(spacing: 4) {
                ForEach(activeWeeklyModels) { item in
                    HStack(spacing: 6) {
                        Text(item.displayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(verbatim: formatTokens(item.totalTokens))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(verbatim: Self.formatUSD(item.estimatedCostUSD))
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(minWidth: 48, alignment: .trailing)
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text("按 Google 官方 API 标准估价 · 随周额度周期清零")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
    }

    private func paceBadge(remaining: Double) -> some View {
        let (text, color): (LocalizedStringKey, Color) = if remaining <= 0.15 {
            ("额度偏低", .red)
        } else if remaining <= 0.35 {
            ("余量偏紧", .orange)
        } else {
            ("充裕", .green)
        }
        return Text(text)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    private func quotaWindowRow(_ window: AgentUsageSnapshot.QuotaWindow) -> some View {
        let remPct = Int((window.remaining * 100).rounded())
        let barColor: Color = window.remaining <= 0.15 ? .red : (window.remaining <= 0.35 ? .orange : .accentColor)
        let reset = AgentUsageSnapshot.formatShortReset(until: window.resetsAt)
        let rightText = reset.map { "\(remPct)% · \($0)" } ?? "\(remPct)%"
        return HStack(spacing: 8) {
            Text(window.title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 50, alignment: .leading)
                .lineLimit(1)
            UsageMeterBar(value: window.remaining, tint: barColor)
            Text(verbatim: rightText)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(window.remaining <= 0.15 ? .red : .primary)
                .frame(minWidth: 74, alignment: .trailing)
                .lineLimit(1)
        }
    }

    private func balanceRow(_ balance: AgentUsageSnapshot.Balance) -> some View {
        let ratio = balance.funded > 0 ? min(max(balance.remaining / balance.funded, 0), 1) : 0
        let tint: Color = balance.funded > 0 && ratio <= 0.1 ? .orange : .accentColor
        let symbol = balance.currency.uppercased() == "USD" ? "$" : balance.currency + " "
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text("预付余额")
                    .font(.caption.weight(.medium))
                Spacer()
                Text(verbatim: String(format: "%@%.2f", symbol, balance.remaining))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(tint == .orange ? .orange : .primary)
            }
            if balance.funded > 0 {
                UsageMeterBar(value: ratio, tint: tint)
                Text(verbatim: String(format: "已用 %@%.2f / %@%.2f", symbol, balance.spent, symbol, balance.funded))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static func label(for kind: AgentUsageSnapshot.ContextSegment.Kind) -> LocalizedStringKey {
        switch kind {
        case .system: "系统与规则"
        case .messages: "对话消息"
        case .tools: "工具输出"
        }
    }

    private static func color(for kind: AgentUsageSnapshot.ContextSegment.Kind, critical: Bool) -> Color {
        kind.segmentColor(critical: critical)
    }
}

private extension AgentUsageSnapshot.ContextSegment.Kind {
    func segmentColor(critical: Bool) -> Color {
        switch (self, critical) {
        case (.system, true): Color(red: 0.78, green: 0.34, blue: 0.08)
        case (.messages, true): Color(red: 0.96, green: 0.62, blue: 0.04)
        case (.tools, true): Color(red: 1.0, green: 0.86, blue: 0.28)
        case (.system, false): Color(red: 0.11, green: 0.29, blue: 0.70)
        case (.messages, false): Color(red: 0.19, green: 0.53, blue: 1.0)
        case (.tools, false): Color(red: 0.36, green: 0.78, blue: 0.99)
        }
    }
}

/// Multi-segment context progress bar with an 85% auto-compaction marker tick.
private struct SegmentedContextBar: View {
    let segments: [AgentUsageSnapshot.ContextSegment]
    let fallbackFraction: Double
    let critical: Bool
    let compactThreshold: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.09))
                if !segments.isEmpty {
                    HStack(spacing: 1) {
                        ForEach(segments) { seg in
                            let segW = max(0, w * min(max(seg.windowFraction, 0), 1))
                            if segW > 0.5 {
                                Rectangle()
                                    .fill(seg.kind.segmentColor(critical: critical))
                                    .frame(width: segW)
                            }
                        }
                    }
                    .clipShape(Capsule())
                } else if fallbackFraction > 0 {
                    Capsule()
                        .fill(critical ? Color.orange : Color.accentColor)
                        .frame(width: max(w * min(fallbackFraction, 1), 5))
                }

                // 85% auto-compaction warning tick
                Rectangle()
                    .fill(Color.orange.opacity(0.75))
                    .frame(width: 1.5, height: 9)
                    .offset(x: w * compactThreshold)
            }
        }
        .frame(height: 7)
    }
}

private struct UsageMeterBar: View {
    let value: Double
    var tint: Color = .accentColor

    private var clamped: Double { min(max(value, 0), 1) }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.09))
                Capsule()
                    .fill(tint)
                    .frame(width: clamped > 0 ? max(geo.size.width * clamped, 5) : 0)
            }
        }
        .frame(height: 6)
        .animation(.snappy(duration: 0.25), value: clamped)
    }
}
