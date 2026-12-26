#if os(iOS)
import BackgroundTasks
import Foundation
import SwiftData
import UIKit
import WidgetKit

/// Keeps the home-screen widgets' data (`WidgetData`) current: the open AI 编程
/// conversations, and the saved computers with how they're doing. Host stats are read
/// while Conch runs (in the foreground, kept alive in the background, or woken for a
/// background refresh), at most every 15 minutes.
@MainActor
final class WidgetSync {
    static let shared = WidgetSync()
    static let refreshTaskID = "com.tj.conch.widget-refresh"

    private var data = WidgetData.load()
    private var runStarts: [UUID: Date] = [:]
    private var runEnds: [UUID: Date] = [:]
    private var saving: Task<Void, Never>?
    private var lastReload = Date.distantPast
    private var lastShape: [String] = []
    private var checking: Task<Void, Never>?
    private var ticking: Task<Void, Never>?

    private static let statsInterval: TimeInterval = 15 * 60
    /// The widgets show at most this many computers.
    private static let maxHosts = 7

    // MARK: Conversations

    /// An AI 编程 conversation opened, closed or moved along.
    func agentsChanged() {
        let conversations = AgentHub.shared.conversations
        data.agents = conversations.map { conversation in
            let id = conversation.id
            if conversation.isRunning {
                if runStarts[id] == nil || runEnds[id] != nil { runStarts[id] = .now }
                runEnds[id] = nil
            } else if runStarts[id] != nil, runEnds[id] == nil {
                runEnds[id] = .now
            }
            var state = AgentLiveActivities.state(of: conversation, startedAt: runStarts[id] ?? .now)
            state.endedAt = conversation.isRunning ? nil : runEnds[id]
            return WidgetData.Agent(id: id, agent: conversation.kind.label, symbol: conversation.kind.symbol,
                                    place: "\(conversation.target.title) · \(conversation.projectName)", state: state)
        }
        scheduleSave()
    }

    // MARK: Computers

    /// The saved computers changed (added, renamed, recolored, used).
    func hostsChanged() {
        let hosts = Self.fetchHosts()
        data.hosts = hosts.prefix(Self.maxHosts).map { host in
            var entry = data.hosts.first { $0.id == host.id }
                ?? WidgetData.Host(id: host.id, name: host.displayName, tint: Self.tint(host.tint))
            entry.name = host.displayName
            entry.tint = Self.tint(host.tint)
            return entry
        }
        scheduleSave()
    }

    /// Starts the 15-minute rhythm for as long as the app runs; checks now if it's due.
    func start() {
        guard ticking == nil else { return refreshIfDue() }
        agentsChanged()  // conversations don't outlive the app; drop the last run's
        ticking = Task {
            while !Task.isCancelled {
                refreshIfDue()
                try? await Task.sleep(for: .seconds(Self.statsInterval))
            }
        }
    }

    func refreshIfDue() {
        let oldest = data.hosts.map { $0.checkedAt ?? .distantPast }.min() ?? .distantPast
        guard oldest.timeIntervalSinceNow < -Self.statsInterval + 60 else { return }
        checking = checking ?? Task { await refreshHosts(); checking = nil }
    }

    /// Checks every computer on the widgets: reachable or not, and for Linux ones that
    /// can log in without asking anything (key, or saved password, and a known host key),
    /// load, CPU, memory and disk.
    func refreshHosts() async {
        hostsChanged()
        let hosts = Self.fetchHosts().prefix(Self.maxHosts)
        await HostReachability.shared.refresh(Array(hosts), maxAge: 0)
        let known = KnownHosts.all
        let targets = hosts.compactMap { host -> ConnectionTarget? in
            guard HostReachability.shared.statuses[host.id] == .online,
                  known[KnownHosts.key(host: host.hostname, port: host.port)] != nil,
                  host.authMethod == .key || Keychain.string(for: host.passwordAccount) != nil else { return nil }
            return ConnectionTarget(host: host)
        }
        var stats: [UUID: Stats] = [:]
        await withTaskGroup(of: (UUID, Stats?).self) { group in
            for target in targets {
                group.addTask { await (target.hostID, Self.stats(of: target)) }
            }
            for await (id, result) in group { stats[id] = result }
        }
        for index in data.hosts.indices {
            let id = data.hosts[index].id
            guard let status = HostReachability.shared.statuses[id], status != .checking else { continue }
            var entry = data.hosts[index]
            entry.checkedAt = .now
            if case .offline(let problem) = status {
                entry.online = false
                entry.problem = problem
            } else {
                entry.online = true
                entry.problem = nil
            }
            let result = stats[id]
            entry.load = result?.load
            entry.cores = result?.cores
            entry.cpu = result?.cpu
            entry.memory = result?.memory
            entry.disk = result?.disk
            data.hosts[index] = entry
        }
        scheduleSave(now: true)
    }

    // MARK: Background refresh

    /// Asks iOS to wake Conch in a while to refresh the widgets (it decides when).
    func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshTaskID)
        request.earliestBeginDate = .now + Self.statsInterval
        try? BGTaskScheduler.shared.submit(request)
    }

    func backgroundRefresh() async {
        scheduleBackgroundRefresh()
        await refreshHosts()
        await saving?.value
    }

    // MARK: Stats

    struct Stats: Sendable {
        var load: Double?
        var cores: Int?
        var cpu: Double?
        var memory: Double?
        var disk: Double?
    }

    /// Linux /proc counters (CPU over one second) and the root partition; nothing installed.
    private static let script = """
        cat /proc/loadavg; getconf _NPROCESSORS_ONLN; head -n1 /proc/stat; sleep 1; head -n1 /proc/stat
        grep -E '^(MemTotal|MemAvailable):' /proc/meminfo; df -P / | tail -n1
        """

    private static func stats(of target: ConnectionTarget) async -> Stats? {
        let connection = AgentConnection(target: target)
        defer { connection.disconnect() }
        // Only hosts that need no answer get here (see refreshHosts): a changed host key fails outright.
        return (try? await connection.capture(script, timeout: 15)).flatMap(parse)
    }

    nonisolated static func parse(_ output: String) -> Stats? {
        var stats = Stats()
        var cpuLines: [[Double]] = []
        var memory: [String: Double] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let first = fields.first else { continue }
            if first == "cpu" {
                cpuLines.append(fields.dropFirst().compactMap { Double($0) })
            } else if first.hasSuffix(":"), fields.count >= 2 {
                memory[String(first.dropLast())] = Double(fields[1])
            } else if fields.count == 5, fields[3].contains("/") {
                stats.load = Double(first)
            } else if fields.count == 1, let cores = Int(first) {
                stats.cores = cores
            } else if fields.count >= 6, fields[4].hasSuffix("%") {
                stats.disk = Double(fields[4].dropLast()).map { $0 / 100 }
            }
        }
        if cpuLines.count == 2, cpuLines[0].count >= 4, cpuLines[1].count >= 4 {
            // user nice system idle iowait …: busy share of the ticks in between.
            let total = zip(cpuLines[1], cpuLines[0]).map { $0 - $1 }.reduce(0, +)
            let idle = (cpuLines[1][3] - cpuLines[0][3]) + (cpuLines[1].count > 4 ? cpuLines[1][4] - cpuLines[0][4] : 0)
            if total > 0 { stats.cpu = min(max((total - idle) / total, 0), 1) }
        }
        if let total = memory["MemTotal"], let available = memory["MemAvailable"], total > 0 {
            stats.memory = 1 - available / total
        }
        return stats.load == nil && stats.memory == nil ? nil : stats
    }

    // MARK: Writing

    private static func tint(_ tint: HostTint) -> WidgetData.Tint {
        func hex(_ style: UIUserInterfaceStyle) -> UInt32 {
            var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            UIColor(tint.color).resolvedColor(with: UITraitCollection(userInterfaceStyle: style)).getRed(&r, green: &g, blue: &b, alpha: &a)
            return [r, g, b].reduce(0) { $0 << 8 | UInt32(($1 * 255).rounded()) }
        }
        return WidgetData.Tint(light: hex(.light), dark: hex(.dark))
    }

    private static func fetchHosts() -> [Host] {
        let hosts = (try? ModelContext(ConchApp.container).fetch(FetchDescriptor<Host>())) ?? []
        return hosts.sorted {
            ($0.lastConnectedAt ?? .distantPast, $1.displayName) > ($1.lastConnectedAt ?? .distantPast, $0.displayName)
        }
    }

    /// Coalesces bursts of changes. iOS rations widget reloads for apps not on screen,
    /// so in the background only a change of shape (a conversation's phase, the computer
    /// list, fresh stats) reloads them right away; step-by-step progress waits 5 minutes.
    private func scheduleSave(now: Bool = false) {
        saving?.cancel()
        saving = Task {
            if !now { try? await Task.sleep(for: .seconds(2)) }
            guard !Task.isCancelled else { return }
            data.labels = Self.labels
            data.save()
            let shape = data.agents.map { "\($0.id)\($0.state.phase)\($0.state.status)\($0.state.title)" }
                + data.hosts.map { "\($0.id)\($0.name)\($0.tint.light)" }
            let active = UIApplication.shared.applicationState == .active
            if now || active || shape != lastShape || lastReload.timeIntervalSinceNow < -5 * 60 {
                lastShape = shape
                lastReload = .now
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    private static var labels: [WidgetData.Label: String] {
        [
            .agents: String(localized: "AI 编程"), .newAgent: String(localized: "新对话"),
            .noAgents: String(localized: "没有对话"), .hosts: String(localized: "电脑"),
            .noHosts: String(localized: "还没有电脑"), .online: String(localized: "在线"),
            .offline: String(localized: "离线"), .unchecked: String(localized: "未检查"),
            .load: String(localized: "负载"), .cpu: "CPU", .memory: String(localized: "内存"), .disk: String(localized: "磁盘"),
        ]
    }
}
#endif
