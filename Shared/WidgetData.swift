#if os(iOS)
import Foundation

/// What the home-screen widgets show. The app writes it into the App Group container
/// whenever something on it changes; the widgets only read it, so they are as fresh as
/// the app's last run (the times on them say how old). Text arrives localized by the
/// app, as for the Live Activity.
struct WidgetData: Codable {
    struct Host: Codable, Identifiable, Hashable {
        var id: UUID
        var name: String
        /// The host's tag color as 0xRRGGBB in light and dark mode.
        var tint: Tint
        /// Nil until checked.
        var online: Bool?
        var problem: String?
        /// Linux only, read over SSH: 1-minute load, cores, and 0...1 fractions.
        var load: Double?
        var cores: Int?
        var cpu: Double?
        var memory: Double?
        var disk: Double?
        var checkedAt: Date?
    }

    struct Tint: Codable, Hashable {
        var light: UInt32
        var dark: UInt32
    }

    struct Agent: Codable, Identifiable, Hashable {
        var id: UUID
        /// "Claude Code" or "Codex", its SF Symbol, and "电脑 · 项目".
        var agent: String
        var symbol: String
        var place: String
        var state: AgentActivityAttributes.ContentState
    }

    enum Label: String, Codable {
        case agents, newAgent, noAgents, hosts, noHosts, online, offline, unchecked, load, cpu, memory, disk
    }

    /// Most recently used first.
    var hosts: [Host] = []
    /// Open conversations, newest first.
    var agents: [Agent] = []
    var labels: [Label: String] = [:]

    func text(_ label: Label) -> String { labels[label] ?? Self.fallback[label] ?? "" }

    /// Before the app has written anything.
    private static let fallback: [Label: String] = [
        .agents: "AI 编程", .newAgent: "新对话", .noAgents: "没有对话", .hosts: "电脑", .noHosts: "还没有电脑",
        .online: "在线", .offline: "离线", .unchecked: "未检查", .load: "负载", .cpu: "CPU", .memory: "内存", .disk: "磁盘",
    ]

    /// "group.<the app's bundle ID>": SideStore and tools/push-tailnet.sh give both targets that group.
    private static var fileURL: URL? {
        let id = Bundle.main.bundleIdentifier ?? ""
        let app = id.hasSuffix(".Widgets") ? String(id.dropLast(".Widgets".count)) : id
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.\(app)")?
            .appending(path: "widget-data.json")
    }

    static func load() -> WidgetData {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return WidgetData() }
        return (try? JSONDecoder().decode(WidgetData.self, from: data)) ?? WidgetData()
    }

    func save() {
        guard let url = Self.fileURL, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// Where a tap on a widget goes; handled in ContentView.
enum WidgetLink {
    static let scheme = "conch"
    static let agents = URL(string: "conch://agents")!
    static let newAgent = URL(string: "conch://agents/new")!
    static func agent(_ id: UUID) -> URL { URL(string: "conch://agents/\(id.uuidString)")! }
    static func host(_ id: UUID) -> URL { URL(string: "conch://host/\(id.uuidString)")! }
}
#endif
