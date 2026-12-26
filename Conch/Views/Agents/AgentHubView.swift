import SwiftData
import SwiftUI

enum AgentHubSelection: Hashable {
    case new
    case conversation(UUID)
}

/// The remote Claude Code / Codex area: open conversations on the left, the
/// chat (or the launcher) on the right. A window on Mac, full screen on iPhone.
struct AgentHubView: View {
    @ObserveHotReload var hotReload  // 热重载：换入新代码后重算 body（HotReload.swift）
    static let windowID = "agents"
    var onAddHost: () -> Void = {}
    var onOpenTerminal: ((AgentConversation) -> Void)? = nil
    #if os(iOS)
    /// Non-nil when presented modally (shows a "完成" close button); nil when embedded as a root tab.
    var onClose: (() -> Void)? = nil
    /// Optional trailing assistant trigger when embedded as a root tab on iPhone.
    var onAskAssistant: (() -> Void)? = nil
    /// Reports whether an actual chat window is open (used by the root TabView to hide the tab bar).
    var onChatActiveChange: ((Bool) -> Void)? = nil
    #endif
    /// Nil shows the conversation list on iPhone; side-by-side layouts show the launcher.
    @State private var selection: AgentHubSelection?
    @State private var showingQuickOpen = false
    @State private var hub = AgentHub.shared
    /// Narrows "最近" to one computer; nil shows them all.
    @State private var recentHostID: UUID?
    /// Narrows "最近" to one agent kind; nil shows them all.
    @State private var recentKind: AgentKind?
    @AppStorage("agent.lastHost") private var lastHostID = ""
    @AppStorage("agent.lastKind") private var lastKind = AgentKind.freehand
    @Query private var hosts: [Host]
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var isCompact: Bool { sizeClass == .compact }
    #else
    private let isCompact = false
    #endif

    /// Where to land when nothing specific is selected.
    private var home: AgentHubSelection? { isCompact ? nil : .new }

    var body: some View {
        Group {
            if isCompact {
                // Single-level NavigationStack on iPhone avoids iOS TabView + NavigationSplitView
                // leaving a ghost tab-bar safe-area inset after popping and re-entering a chat.
                NavigationStack {
                    sidebarList
                        .navigationDestination(item: $selection) { dest in
                            detailContent(for: dest)
                        }
                }
            } else {
                NavigationSplitView {
                    sidebarList
                } detail: {
                    NavigationStack {
                        detailContent(for: selection)
                    }
                }
            }
        }
        .onChange(of: hub.selectedID) {
            // Conversations started elsewhere (e.g. by the Conch assistant) come to the front.
            if let id = hub.selectedID { selection = .conversation(id) }
        }
        .onAppear {
            #if os(iOS)
            AgentNotifier.prepare()
            #endif
            if let focus = hub.focusOnOpen {
                // Opened to show a specific conversation (e.g. one the assistant started) or a new one (a widget).
                hub.focusOnOpen = nil
                selection = focus
            } else if selection == nil {
                selection = isCompact ? nil : hub.selectedID.map { .conversation($0) } ?? .new
            }
            Task {
                async let runs: Void = hub.refreshActiveRuns(for: hosts, maxAge: 10)
                async let sessions: Void = hub.refreshSessions(for: hosts, maxAge: 15)
                _ = await (runs, sessions)
            }
        }
        .task(id: hosts.map(\.id)) {
            async let runs: Void = hub.refreshActiveRuns(for: hosts)
            async let sessions: Void = hub.refreshSessions(for: hosts)
            _ = await (runs, sessions)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task {
                    async let runs: Void = hub.refreshActiveRuns(for: hosts, maxAge: 6)
                    async let sessions: Void = hub.refreshSessions(for: hosts, maxAge: 12)
                    _ = await (runs, sessions)
                }
            }
        }
        .sheet(isPresented: $showingQuickOpen) {
            AgentQuickOpen(hosts: hosts, onConversation: { id in
                selection = .conversation(id)
            }, onSession: { session, host in
                resume(session, on: host)
            })
        }
        .hotReloadable()
    }

    @ViewBuilder
    private func detailContent(for target: AgentHubSelection?) -> some View {
        switch target {
        case .conversation(let id):
            if let conversation = hub.conversations.first(where: { $0.id == id }) {
                AgentChatView(conversation: conversation, onOpenTerminal: onOpenTerminal)
                    .id(conversation.id)
            } else {
                launcher
            }
        case .new:
            launcher
        case nil:
            if isCompact {
                Color.clear
            } else {
                launcher
            }
        }
    }

    private var sidebarList: some View {
        List(selection: isCompact ? nil : $selection) {
            quickStartSection
            // The one thing you look for after being away: who is blocked on you.
            let waiting = hub.conversations.filter { !$0.decisions.isEmpty }
            if !waiting.isEmpty {
                Section {
                    ForEach(waiting) { conversation in
                        if isCompact {
                            Button {
                                selection = .conversation(conversation.id)
                            } label: {
                                WaitingRow(conversation: conversation)
                            }
                            .buttonStyle(.plain)
                        } else {
                            NavigationLink(value: AgentHubSelection.conversation(conversation.id)) {
                                WaitingRow(conversation: conversation)
                            }
                        }
                    }
                } header: {
                    Label("等你回答（\(waiting.count)）", systemImage: "bell.badge.fill")
                }
                .conchCard()
            }
            let remoteRuns = hub.unattachedActiveRuns(for: hosts)
            if !remoteRuns.isEmpty {
                Section {
                    ForEach(remoteRuns, id: \.run.id) { entry in
                        Button {
                            let conversation = hub.attach(host: entry.host, run: entry.run)
                            selection = .conversation(conversation.id)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "dot.radiowaves.left.and.right")
                                    .foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.run.displayTitle)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Text("\(entry.host.displayName) · \(entry.run.kind.label) · 后台运行中")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Label("后台运行中（\(remoteRuns.count)）", systemImage: "dot.radiowaves.left.and.right")
                }
                .conchCard()
            }
            if !hub.conversations.isEmpty {
                Section("对话") {
                    ForEach(hub.conversations) { conversation in
                        if isCompact {
                            Button {
                                selection = .conversation(conversation.id)
                            } label: {
                                ConversationRow(conversation: conversation)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if conversation.isRunning {
                                    Button { conversation.stop() } label: { Label("停止", systemImage: "stop.fill") }
                                }
                                Button(role: .destructive) { close(conversation) } label: { Label("关闭", systemImage: "xmark") }
                            }
                            .swipeActions {
                                Button(role: .destructive) { close(conversation) } label: { Label("关闭", systemImage: "xmark") }
                            }
                        } else {
                            NavigationLink(value: AgentHubSelection.conversation(conversation.id)) {
                                ConversationRow(conversation: conversation)
                            }
                            .contextMenu {
                                if conversation.isRunning {
                                    Button { conversation.stop() } label: { Label("停止", systemImage: "stop.fill") }
                                }
                                Button(role: .destructive) { close(conversation) } label: { Label("关闭", systemImage: "xmark") }
                            }
                            .swipeActions {
                                Button(role: .destructive) { close(conversation) } label: { Label("关闭", systemImage: "xmark") }
                            }
                        }
                    }
                }
                .conchCard()
            }
            // Computers and agent kinds with past sessions, newest first, for the filters.
            let allRecent = hub.recentSessions(limit: .max)
            let recentHosts = allRecent.reduce(into: [Host]()) { list, entry in
                if !list.contains(where: { $0.id == entry.hostID }), let host = hosts.first(where: { $0.id == entry.hostID }) { list.append(host) }
            }
            let recentKinds = allRecent.reduce(into: [AgentKind]()) { list, entry in
                if !list.contains(entry.session.kind) { list.append(entry.session.kind) }
            }
            let hostFilter = recentHosts.contains { $0.id == recentHostID } ? recentHostID : nil
            let kindFilter = recentKinds.contains { $0 == recentKind } ? recentKind : nil
            let recent = hub.recentSessions(limit: 30, hostID: hostFilter)
                .filter { kindFilter == nil || $0.session.kind == kindFilter }
                .prefix(15)
                .compactMap { entry in
                    hosts.first { $0.id == entry.hostID }.map { (host: $0, session: entry.session) }
                }
            if !recent.isEmpty {
                Section("最近") {
                    if recentHosts.count > 1 {
                        RecentHostFilter(hosts: recentHosts, selection: $recentHostID)
                    }
                    if recentKinds.count > 1 {
                        RecentKindFilter(kinds: recentKinds, selection: $recentKind)
                    }
                    ForEach(recent, id: \.session.id) { entry in
                        Button { resume(entry.session, on: entry.host) } label: {
                            RecentSessionRow(session: entry.session, hostName: entry.host.displayName)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .conchCard()
            }
        }
        .conchGroupedBackground()
        .navigationTitle("AI 编程")
        #if os(macOS)
        .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showingQuickOpen = true } label: {
                    Label("快速打开", systemImage: "magnifyingglass")
                }
            }
        }
        #else
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成", action: onClose)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingQuickOpen = true } label: {
                    Label("快速打开", systemImage: "magnifyingglass")
                }
            }
            if let onAskAssistant {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onAskAssistant) {
                        Label("AI 助手", systemImage: "sparkles")
                    }
                }
            }
        }
        #endif
    }

    @ViewBuilder
    private var quickStartSection: some View {
        Section {
            if let quickHost = quickStartHost {
                let dirs = quickStartDirs(for: quickHost)
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        quickStart(host: quickHost, kind: lastKind, cwd: dirs.first ?? "~")
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: lastKind.symbol)
                                .font(.system(size: 14, weight: .semibold))
                                .frame(width: 30, height: 30)
                                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("快速开始 · \(lastKind.label)")
                                    .font(.subheadline.weight(.semibold))
                                Text("\(quickHost.displayName) · \(shortDir(dirs.first ?? "~"))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "arrow.right.circle.fill")
                                .foregroundStyle(.tint)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if dirs.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(dirs.dropFirst().prefix(3)), id: \.self) { path in
                                    Button {
                                        quickStart(host: quickHost, kind: lastKind, cwd: path)
                                    } label: {
                                        Label(shortDir(path), systemImage: "folder")
                                            .font(.caption)
                                            .lineLimit(1)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .background(Color.primary.opacity(0.06), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            if isCompact {
                Button {
                    selection = .new
                } label: {
                    HStack {
                        Label("新对话（选电脑 / 代理 / 目录）", systemImage: "plus.bubble")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                NavigationLink(value: AgentHubSelection.new) {
                    Label("新对话（选电脑 / 代理 / 目录）", systemImage: "plus.bubble")
                }
            }
        } footer: {
            if hub.conversations.isEmpty {
                Text("在你的电脑上运行 Freehand、Antigravity、Claude Code 或 Codex。点“快速开始”一键开聊，或进“新对话”切换电脑与代理。")
            }
        }
        .conchCard()
    }

    private var launcher: some View {
        AgentLauncherView(onStarted: { selection = .conversation($0.id) }, onAddHost: onAddHost)
    }

    private var quickStartHost: Host? {
        let sshHosts = hosts.filter(\.connectionProtocol.usesSSH)
        if let id = UUID(uuidString: lastHostID), let matched = sshHosts.first(where: { $0.id == id }) {
            return matched
        }
        return sshHosts.first
    }

    private func quickStartDirs(for host: Host) -> [String] {
        var dirs = hub.recentProjects(for: host)
        for entry in hub.recentSessions(limit: 10, hostID: host.id) {
            let cwd = entry.session.cwd
            if !cwd.isEmpty, !dirs.contains(cwd) { dirs.append(cwd) }
        }
        return dirs
    }

    private func shortDir(_ path: String) -> String {
        if path.isEmpty || path == "~" { return String(localized: "主目录") }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    private func quickStart(host: Host, kind: AgentKind, cwd: String) {
        lastHostID = host.id.uuidString
        lastKind = kind
        let conversation = hub.start(host: host, kind: kind, cwd: cwd)
        selection = .conversation(conversation.id)
    }

    private func resume(_ session: AgentSessionSummary, on host: Host) {
        lastHostID = host.id.uuidString
        lastKind = session.kind
        let conversation = hub.start(host: host, kind: session.kind, cwd: session.cwd.isEmpty ? "~" : session.cwd, resuming: session)
        selection = .conversation(conversation.id)
    }

    private func close(_ conversation: AgentConversation) {
        hub.close(conversation)
        if case .conversation(conversation.id) = selection { selection = home }
    }
}

/// "全部" plus one chip per computer, above the recent sessions.
private struct RecentHostFilter: View {
    let hosts: [Host]
    @Binding var selection: UUID?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip(String(localized: "全部"), id: nil)
                ForEach(hosts) { chip($0.displayName, id: $0.id) }
            }
        }
        .listRowSeparator(.hidden)
    }

    private func chip(_ title: String, id: UUID?) -> some View {
        let isSelected = selection == id
        return Button {
            withAnimation(.snappy(duration: 0.2)) { selection = id }
        } label: {
            Text(verbatim: title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06), in: Capsule())
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

/// "全部" plus one chip per agent kind, above the recent sessions.
private struct RecentKindFilter: View {
    let kinds: [AgentKind]
    @Binding var selection: AgentKind?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip(String(localized: "全部代理"), symbol: nil, kind: nil)
                ForEach(kinds) { chip($0.label, symbol: $0.symbol, kind: $0) }
            }
        }
        .listRowSeparator(.hidden)
    }

    private func chip(_ title: String, symbol: String?, kind: AgentKind?) -> some View {
        let isSelected = selection == kind
        return Button {
            withAnimation(.snappy(duration: 0.2)) { selection = kind }
        } label: {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol).font(.system(size: 10, weight: .semibold)) }
                Text(verbatim: title)
            }
            .font(.caption.weight(isSelected ? .semibold : .regular))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06), in: Capsule())
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

private struct RecentSessionRow: View {
    let session: AgentSessionSummary
    let hostName: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: session.kind.symbol)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title).lineLimit(1)
                HStack(spacing: 4) {
                    Text("\(hostName) · \((session.cwd as NSString).lastPathComponent) ·")
                    Text(session.modified, format: .relative(presentation: .named))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

/// A conversation whose agent is waiting for an answer or an approval.
private struct WaitingRow: View {
    let conversation: AgentConversation

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.badge.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.orange)
                .frame(width: 28, height: 28)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.title).lineLimit(1)
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var summary: String {
        guard let decision = conversation.decisions.first else { return "" }
        switch decision.kind {
        case .questions(let questions):
            return questions.first?.text ?? questions.first?.header ?? String(localized: "有问题要回答")
        case .approval(let approval):
            return String(localized: "要批准：") + approval.tool.title
        }
    }
}

private struct ConversationRow: View {
    let conversation: AgentConversation

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: conversation.kind.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .foregroundStyle(.tint)
                if conversation.isRunning {
                    Circle().fill(.green).frame(width: 8, height: 8)
                        .overlay { Circle().strokeBorder(.background, lineWidth: 1.5) }
                        .offset(x: 2, y: 2)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.title).lineLimit(1)
                Text("\(conversation.target.title) · \(conversation.projectName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
