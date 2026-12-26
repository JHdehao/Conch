import SwiftUI
import WidgetKit

// Home-screen and Lock Screen widgets. They show what the app last wrote (WidgetData)
// and reload when it writes again. Gallery names and descriptions can't come from the
// app, so they are Chinese only (简化: the extension has no string catalog of its own).

struct DataEntry: TimelineEntry {
    let date: Date
    let data: WidgetData
}

struct DataProvider: TimelineProvider {
    func placeholder(in context: Context) -> DataEntry { DataEntry(date: .now, data: WidgetData()) }

    func getSnapshot(in context: Context, completion: @escaping (DataEntry) -> Void) {
        completion(DataEntry(date: .now, data: .load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<DataEntry>) -> Void) {
        // The app reloads on every change; this is a fallback in case it can't.
        completion(Timeline(entries: [DataEntry(date: .now, data: .load())], policy: .after(.now + 30 * 60)))
    }
}

private let accent = AgentLiveActivity.accent

// MARK: - AI 编程

struct AgentsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Agents", provider: DataProvider()) { entry in
            AgentsView(data: entry.data)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("AI 编程")
        .description("Claude Code / Codex 对话进展，点开回到对话。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

private struct AgentsView: View {
    let data: WidgetData
    @Environment(\.widgetFamily) private var family

    /// Running first, then as the app lists them (newest first).
    private var agents: [WidgetData.Agent] {
        data.agents.filter { $0.state.phase == .running } + data.agents.filter { $0.state.phase != .running }
    }

    var body: some View {
        switch family {
        case .accessoryRectangular:
            if let agent = agents.first {
                VStack(alignment: .leading, spacing: 1) {
                    Label(agent.state.title, systemImage: agent.symbol).font(.headline).lineLimit(1)
                    Text(agent.state.step).lineLimit(1)
                    StatusLine(state: agent.state)
                }
                .widgetURL(WidgetLink.agent(agent.id))
            } else {
                Label(data.text(.noAgents), systemImage: "sparkles").widgetURL(WidgetLink.newAgent)
            }
        case .systemSmall:
            VStack(alignment: .leading, spacing: 6) {
                Header(title: data.text(.agents), symbol: "sparkles")
                if let agent = agents.first {
                    Spacer(minLength: 0)
                    Text(agent.state.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    Text(agent.state.step).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    Spacer(minLength: 0)
                    StatusLine(state: agent.state).font(.caption2)
                } else {
                    Empty(text: data.text(.noAgents), symbol: "plus.bubble")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .widgetURL(agents.first.map { WidgetLink.agent($0.id) } ?? WidgetLink.newAgent)
        default:
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Header(title: data.text(.agents), symbol: "sparkles")
                    Spacer()
                    Link(destination: WidgetLink.newAgent) {
                        Label(data.text(.newAgent), systemImage: "plus").font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(accent)
                }
                if agents.isEmpty {
                    Empty(text: data.text(.noAgents), symbol: "plus.bubble")
                } else {
                    ForEach(agents.prefix(3)) { agent in
                        Link(destination: WidgetLink.agent(agent.id)) { AgentRow(agent: agent) }
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct AgentRow: View {
    let agent: WidgetData.Agent

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: agent.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 24, height: 24)
                .background(accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(agent.state.title).font(.caption.weight(.semibold)).lineLimit(1)
                Text(agent.state.step.isEmpty ? agent.place : agent.state.step)
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            StatusLine(state: agent.state).font(.caption2)
        }
    }
}

/// "● 运行中 1:23", "✓ 完成".
private struct StatusLine: View {
    let state: AgentActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 3) {
            PhaseIcon(phase: state.phase)
            Text(state.status).lineLimit(1)
            if state.phase == .running {
                ElapsedTime(state: state).monospacedDigit().frame(maxWidth: 44)
            }
        }
        .foregroundStyle(.secondary)
    }
}

// MARK: - 快捷入口

struct ShortcutsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Shortcuts", provider: DataProvider()) { entry in
            ShortcutsView(data: entry.data)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("快捷入口")
        .description("新建 AI 编程对话，或直接打开最近用过的电脑的终端。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct ShortcutsView: View {
    let data: WidgetData
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if family == .systemSmall {
            // A small widget is a single tap target.
            VStack(alignment: .leading) {
                Image(systemName: "plus.bubble.fill").font(.title).foregroundStyle(accent)
                Spacer()
                Text(data.text(.newAgent)).font(.headline)
                Text(data.text(.agents)).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .widgetURL(WidgetLink.newAgent)
        } else {
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Link(destination: WidgetLink.newAgent) {
                        Tile(title: data.text(.newAgent), symbol: "plus.bubble.fill", color: accent)
                    }
                    host(at: 0)
                }
                GridRow {
                    host(at: 1)
                    host(at: 2)
                }
            }
        }
    }

    @ViewBuilder
    private func host(at index: Int) -> some View {
        if data.hosts.indices.contains(index) {
            let host = data.hosts[index]
            Link(destination: WidgetLink.host(host.id)) {
                Tile(title: host.name, symbol: "apple.terminal.fill", color: Color(light: host.tint.light, dark: host.tint.dark))
            }
        } else {
            Color.clear
        }
    }
}

private struct Tile: View {
    let title: String
    let symbol: String
    let color: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 20)
            Text(title).font(.caption.weight(.semibold)).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - 电脑状态

struct HostsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Hosts", provider: DataProvider()) { entry in
            HostsView(data: entry.data)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("电脑状态")
        .description("常用电脑在不在线，Linux 电脑的负载、CPU、内存和磁盘。Conch 运行时最多每 15 分钟更新。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

private struct HostsView: View {
    let data: WidgetData
    @Environment(\.widgetFamily) private var family

    private var limit: Int { family == .systemLarge ? 7 : 3 }

    var body: some View {
        VStack(alignment: .leading, spacing: family == .systemLarge ? 10 : 7) {
            HStack {
                Header(title: data.text(.hosts), symbol: "server.rack")
                Spacer()
                if let checked = data.hosts.compactMap(\.checkedAt).max() {
                    Text(checked, style: .time).font(.caption2).foregroundStyle(.tertiary)
                }
            }
            if data.hosts.isEmpty {
                Empty(text: data.text(.noHosts), symbol: "server.rack")
            } else if family == .systemSmall, let host = data.hosts.first {
                HostDetail(host: host, data: data)
            } else {
                ForEach(data.hosts.prefix(limit)) { host in
                    Link(destination: WidgetLink.host(host.id)) { HostRow(host: host, data: data) }
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(data.hosts.first.map { WidgetLink.host($0.id) })
    }
}

private struct HostRow: View {
    let host: WidgetData.Host
    let data: WidgetData

    var body: some View {
        HStack(spacing: 8) {
            OnlineDot(host: host)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name).font(.caption.weight(.semibold)).lineLimit(1)
                Text(summary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if let cpu = host.cpu { Meter(fraction: cpu, tint: Color(light: host.tint.light, dark: host.tint.dark)).frame(width: 44) }
        }
    }

    private var summary: String {
        guard host.online == true else {
            return host.online == false ? [data.text(.offline), host.problem].compactMap { $0 }.joined(separator: " · ")
                : data.text(.unchecked)
        }
        var parts = [data.text(.online)]
        if let cpu = host.cpu { parts.append("\(data.text(.cpu)) \(percent(cpu))") }
        if let memory = host.memory { parts.append("\(data.text(.memory)) \(percent(memory))") }
        if let load = host.load { parts.append("\(data.text(.load)) \(load.formatted(.number.precision(.fractionLength(1))))") }
        return parts.joined(separator: " · ")
    }
}

/// One computer filling a small widget.
private struct HostDetail: View {
    let host: WidgetData.Host
    let data: WidgetData

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                OnlineDot(host: host)
                Text(host.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            if host.online == true, host.memory != nil {
                metric(.cpu, host.cpu)
                metric(.memory, host.memory)
                metric(.disk, host.disk)
                if let load = host.load {
                    Text("\(data.text(.load)) \(load.formatted(.number.precision(.fractionLength(2))))\(host.cores.map { " / \($0)" } ?? "")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                Text(host.online == true ? data.text(.online) : host.online == false ? data.text(.offline) : data.text(.unchecked))
                    .font(.caption)
                if let problem = host.problem, host.online == false {
                    Text(problem).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func metric(_ label: WidgetData.Label, _ value: Double?) -> some View {
        if let value {
            HStack(spacing: 6) {
                Text(data.text(label)).font(.caption2).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
                Meter(fraction: value, tint: Color(light: host.tint.light, dark: host.tint.dark))
                Text(percent(value)).font(.caption2.monospacedDigit()).frame(width: 30, alignment: .trailing)
            }
        }
    }
}

private struct OnlineDot: View {
    let host: WidgetData.Host

    var body: some View {
        Circle()
            .fill(host.online == true ? .green : host.online == false ? .orange : .gray)
            .frame(width: 8, height: 8)
    }
}

private struct Meter: View {
    let fraction: Double
    let tint: Color

    var body: some View {
        Capsule()
            .fill(.quaternary)
            .overlay(alignment: .leading) {
                GeometryReader { geometry in
                    Capsule().fill(fraction > 0.9 ? .orange : tint)
                        .frame(width: max(4, geometry.size.width * min(max(fraction, 0), 1)))
                }
            }
            .frame(height: 5)
    }
}

private func percent(_ fraction: Double) -> String {
    fraction.formatted(.percent.precision(.fractionLength(0)))
}

// MARK: - Shared bits

private struct Header: View {
    let title: String
    let symbol: String

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(accent)
            .lineLimit(1)
    }
}

private struct Empty: View {
    let text: String
    let symbol: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.tertiary)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
