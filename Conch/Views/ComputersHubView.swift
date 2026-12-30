#if os(iOS)
import SwiftData
import SwiftUI

/// iPhone「电脑」Tab 内部的单层导航目标：AI 对话、新建对话，或终端 / VNC / Linux / 浏览器工作台。
enum ComputersRoute: Hashable {
    case conversation(UUID)
    case newConversation(UUID?, AgentKind? = nil)
    case workspace
    case antigravityRemote
    case orchestration
}

/// iPhone 统一「电脑」中心：以主机为一等公民，把 AI 编程工作位与终端 / VNC / Linux / 浏览器合二为一。
/// - 顶层仅在有活跃任务（等你回答 / 运行中 / 已打开标签页）时展示，平时零占位；
/// - 每台电脑一张卡：右侧一键进终端/桌面，下方按「代理工作位」直达最新会话或一键 `+` 新开；
/// - 单层 NavigationStack 推入子页，原生右滑返回。
struct ComputersHubView: View {
    @ObserveHotReload var hotReload
    let workspace: Workspace
    @Binding var route: ComputersRoute?
    let onNewHost: () -> Void
    let onEditHost: (Host) -> Void
    let onShareHost: (Host) -> Void
    let onConnectHost: (Host) -> Void
    let onOpenNewTerminalTab: (Host) -> Void
    let onOpenTerminalForConversation: (AgentConversation) -> Void
    let onOpenBrowser: () -> Void
    let onOpenLinux: () -> Void
    let onShowTab: (WorkspaceTab) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(\.serverActions) private var serverActions
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \Host.name) private var hosts: [Host]
    @State private var hub = AgentHub.shared
    @State private var tailRemoteStore = TailRemoteStore.shared
    @State private var showingQuickOpen = false
    @State private var activeTailRemote: TailRemoteTarget?
    @State private var configuringTailRemoteHost: Host?
    @AppStorage("agent.lastHost") private var lastHostID = ""
    @AppStorage("agent.lastKind") private var lastKind = AgentKind.claude

    private let reachability = HostReachability.shared

    /// 按最近使用排序的主机列表。
    private var orderedHosts: [Host] {
        hosts.sorted { a, b in
            let aDate = latestActivity(for: a)
            let bDate = latestActivity(for: b)
            if aDate != bDate { return aDate > bDate }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
    }

    /// 归一化主机地址，用于把同地址的独立 VNC 主机自动收纳进对应的 SSH 主机卡片长按菜单。
    private static func normalizedAddress(_ host: Host) -> String {
        host.hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 与某台 SSH 主机同地址的独立 VNC 主机（按 SSH 主机 id 索引）。
    private var foldedVNCBySSHID: [UUID: Host] {
        let sshHosts = orderedHosts.filter { $0.connectionProtocol.usesSSH }
        let vncHosts = orderedHosts.filter { $0.connectionProtocol == .vnc }
        var map: [UUID: Host] = [:]
        for ssh in sshHosts {
            let key = Self.normalizedAddress(ssh)
            guard !key.isEmpty else { continue }
            if let match = vncHosts.first(where: { Self.normalizedAddress($0) == key }) {
                map[ssh.id] = match
            }
        }
        return map
    }

    /// 已收纳进 SSH 卡片的 VNC 主机不再单独占一张大卡片，减少主页占用面积。
    private var visibleHosts: [Host] {
        let foldedIDs = Set(foldedVNCBySSHID.values.map(\.id))
        return orderedHosts.filter { !foldedIDs.contains($0.id) }
    }

    /// 删除主机时联动清理该主机的 TailRemote 配置（含 Keychain Token）、
    /// AI 会话/连接与按主机缓存的 UserDefaults 状态。
    private func deleteHost(_ host: Host) {
        let hostID = host.id
        let id = hostID.uuidString
        tailRemoteStore.set(nil, for: hostID)
        for conversation in hub.conversations where conversation.target.hostID == hostID {
            hub.close(conversation)
        }
        hub.connection(for: host).disconnect()
        hub.recordActiveRuns([], forHostID: hostID)
        let defaults = UserDefaults.standard
        var keys = [
            "agent.projects.\(id)",
            "agent.agyModels.\(id)",
            "agent.agyDefaultModel.\(id)",
            "agent.agyDefaultEffort.\(id)",
            "agent.agyCommands.\(id)",
            "agent.freehandCommands.\(id)",
            "agent.claudeCommands.\(id)",
            "agent.claudeSkills.\(id)",
            "agent.noPromptSuggestions.\(id)",
        ]
        keys += AgentKind.allCases.map { "agent.recentModels.\($0.rawValue).\(id)" }
        for key in keys { defaults.removeObject(forKey: key) }
        if lastHostID == id { lastHostID = "" }
        Host.delete(host, in: modelContext)
    }

    private func latestActivity(for host: Host) -> Date {
        let openDate = hub.conversations
            .filter { $0.target.hostID == host.id }
            .map(\.lastActivity)
            .max()
        let activeRunDate = hub.unattachedActiveRuns(for: host.id).first?.modified
        let cacheDate = AgentKind.allCases
            .compactMap { hub.cachedSessions(hostID: host.id, kind: $0).first?.modified }
            .max()
        return [openDate, activeRunDate, cacheDate, host.lastConnectedAt, host.createdAt].compactMap { $0 }.max() ?? .distantPast
    }

    /// 需要立刻关注的内容：等你回答、本机正在运行、远端后台运行中（App 被杀前或他端发起）、以及已打开标签页。
    private var waitingConversations: [AgentConversation] {
        hub.conversations.filter { !$0.decisions.isEmpty }
    }

    /// 所有还开着的对话窗口（不含等你回答的）。回复结束也不会自动消失——
    /// 只有用户滑动「关闭」或「停止」才会移出，这样刚结束的回复总能在这里找回。
    private var openConversations: [AgentConversation] {
        hub.conversations
            .filter { $0.decisions.isEmpty }
            .sorted { $0.lastActivity > $1.lastActivity }
    }

    private var remoteRunningEntries: [(host: Host, run: ActiveRun)] {
        hub.unattachedActiveRuns(for: orderedHosts)
    }

    private var hasActiveSection: Bool {
        !waitingConversations.isEmpty || !openConversations.isEmpty || !remoteRunningEntries.isEmpty || !workspace.tabs.isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                if hasActiveSection {
                    activeSection
                }
                if visibleHosts.isEmpty {
                    emptyHostsSection
                } else {
                    ForEach(visibleHosts) { host in
                        hostCardSection(host)
                    }
                }
                localToolsSection
            }
            .listSectionSpacing(16)
            .conchGroupedBackground()
            .navigationTitle("电脑")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { route = .orchestration } label: {
                        Label("编排与讨论", systemImage: "square.grid.2x2")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingQuickOpen = true } label: {
                        Label("快速打开", systemImage: "magnifyingglass")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { route = .newConversation(nil) } label: {
                            Label("新建 AI 对话", systemImage: "plus.bubble")
                        }
                        Button { route = .orchestration } label: {
                            Label("编排与多代理讨论", systemImage: "square.grid.2x2")
                        }
                        Button(action: onNewHost) {
                            Label("添加电脑", systemImage: "desktopcomputer")
                        }
                        Divider()
                        if LinuxVM.isSupported {
                            Button(action: onOpenLinux) {
                                Label("本机 Linux", systemImage: "terminal")
                            }
                        }
                        Button(action: onOpenBrowser) {
                            Label("内置浏览器", systemImage: "globe")
                        }
                        Button { route = .antigravityRemote } label: {
                            Label("Antigravity 远程控制", systemImage: "antenna.radiowaves.left.and.right")
                        }
                    } label: {
                        Label("新建", systemImage: "plus")
                    }
                }
            }
            .navigationDestination(item: $route) { dest in
                destinationView(for: dest)
            }
        }
        .onAppear {
            AgentNotifier.prepare()
            consumeFocusIfNeeded()
            Task {
                async let runs: Void = hub.refreshActiveRuns(for: hosts, maxAge: 10)
                async let sessions: Void = hub.refreshSessions(for: hosts, maxAge: 15)
                _ = await (runs, sessions)
            }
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
        .onChange(of: route) { _, newRoute in
            if newRoute == nil {
                Task {
                    async let runs: Void = hub.refreshActiveRuns(for: hosts, maxAge: 8)
                    async let sessions: Void = hub.refreshSessions(for: hosts, maxAge: 15)
                    _ = await (runs, sessions)
                }
            }
        }
        .onChange(of: hub.selectedID) {
            if let id = hub.selectedID, case .conversation = route {
                route = .conversation(id)
            }
        }
        .onChange(of: workspace.tabs.isEmpty) { _, isEmpty in
            if isEmpty, case .workspace = route {
                route = nil
            }
        }
        .task(id: hosts.map(\.id)) {
            async let reach: Void = reachability.refresh(hosts)
            async let runs: Void = hub.refreshActiveRuns(for: hosts)
            async let sessions: Void = hub.refreshSessions(for: hosts)
            _ = await (reach, runs, sessions)
        }
        .refreshable {
            async let reach: Void = reachability.refresh(hosts, maxAge: 0)
            async let runs: Void = hub.refreshActiveRuns(for: hosts, maxAge: 0)
            async let sessions: Void = hub.refreshSessions(for: hosts, maxAge: 0)
            _ = await (reach, runs, sessions)
        }
        .sheet(isPresented: $showingQuickOpen) {
            AgentQuickOpen(hosts: hosts, onConversation: { id in
                hub.selectedID = id
                route = .conversation(id)
            }, onSession: { session, host in
                openSession(session, on: host)
            })
        }
        .sheet(item: $configuringTailRemoteHost) { host in
            TailRemoteConfigSheet(host: host)
        }
        #if os(iOS)
        .fullScreenCover(item: $activeTailRemote) { target in
            TailRemoteView(hostName: target.hostName, config: target.config) {
                activeTailRemote = nil
            }
        }
        #else
        .sheet(item: $activeTailRemote) { target in
            TailRemoteView(hostName: target.hostName, config: target.config) {
                activeTailRemote = nil
            }
        }
        #endif
        .hotReloadable()
    }

    // MARK: - Destination

    @ViewBuilder
    private func destinationView(for dest: ComputersRoute) -> some View {
        switch dest {
        case .conversation(let id):
            if let conversation = hub.conversations.first(where: { $0.id == id }) {
                AgentChatView(conversation: conversation, onOpenTerminal: onOpenTerminalForConversation)
                    .id(conversation.id)
            } else {
                AgentLauncherView(onStarted: { openConversation($0) }, onAddHost: onNewHost)
                    .toolbar(.hidden, for: .tabBar)
            }
        case .newConversation(let presetHostID, let presetKind):
            AgentLauncherView(initialHostID: presetHostID, initialKind: presetKind, onStarted: { openConversation($0) }, onAddHost: onNewHost)
                .toolbar(.hidden, for: .tabBar)
        case .workspace:
            DetailView(
                workspace: workspace,
                hosts: Array(orderedHosts.prefix(6)),
                onConnect: onConnectHost,
                onNewHost: onNewHost,
                onOpenBrowser: onOpenBrowser
            )
            .toolbar(.hidden, for: .tabBar)
        case .antigravityRemote:
            AntigravityRemoteView()
        case .orchestration:
            OrchestrationHubView(hosts: orderedHosts)
        }
    }

    // MARK: - 活跃任务（仅在有运行/待答/打开标签时显示，平时零占位）

    private var activeSection: some View {
        Section {
            ForEach(waitingConversations) { conversation in
                Button { openConversation(conversation) } label: {
                    ActiveAgentRow(conversation: conversation, state: .waiting)
                }
                .buttonStyle(.plain)
                .swipeActions {
                    Button(role: .destructive) { closeConversation(conversation) } label: { Label("关闭", systemImage: "xmark") }
                }
            }
            ForEach(openConversations) { conversation in
                Button { openConversation(conversation) } label: {
                    ActiveAgentRow(conversation: conversation,
                                   state: conversation.isRunning ? .running : .finished)
                }
                .buttonStyle(.plain)
                .swipeActions {
                    if conversation.isRunning {
                        Button { conversation.stop() } label: { Label("停止", systemImage: "stop.fill") }.tint(.orange)
                    }
                    Button(role: .destructive) { closeConversation(conversation) } label: { Label("关闭", systemImage: "xmark") }
                }
            }
            ForEach(remoteRunningEntries, id: \.run.id) { entry in
                Button { attachRun(entry.run, on: entry.host) } label: {
                    RemoteActiveRunRow(hostName: entry.host.displayName, run: entry.run)
                }
                .buttonStyle(.plain)
            }
            ForEach(workspace.tabs) { tab in
                ActiveWorkspaceTabRow(tab: tab, title: workspace.title(of: tab), hosts: hosts) {
                    onShowTab(tab)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        withAnimation { workspace.close(tab) }
                    } label: { Label("关闭", systemImage: "xmark") }
                }
            }
        } header: {
            HStack {
                Text("正在进行")
                Spacer()
                if hub.isRefreshingActiveRuns {
                    ProgressView().controlSize(.mini)
                } else {
                    Button {
                        Task { await hub.refreshActiveRuns(for: hosts, maxAge: 0) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("刷新正在进行")
                }
            }
        }
        .conchCard()
    }

    // MARK: - 主机卡片（每台电脑一张卡：终端直连 + 各自代理工作位）

    @MainActor
    private struct AgentLane: Identifiable {
        let kind: AgentKind
        let openConversation: AgentConversation?
        let activeRun: ActiveRun?
        let latestSession: AgentSessionSummary?
        var id: String { kind.rawValue }

        var title: String {
            if let openConversation { return openConversation.title }
            if let activeRun { return activeRun.displayTitle }
            if let latestSession { return latestSession.title }
            return ""
        }

        var activityDate: Date {
            [openConversation?.lastActivity, activeRun?.modified, latestSession?.modified]
                .compactMap { $0 }
                .max() ?? .distantPast
        }

        var isRunning: Bool { openConversation?.isRunning == true || activeRun != nil }
        var isWaiting: Bool { openConversation?.decisions.isEmpty == false }
    }

    private func lanes(for host: Host) -> [AgentLane] {
        guard host.connectionProtocol.usesSSH else { return [] }
        let unattached = hub.unattachedActiveRuns(for: host.id)
        var result: [AgentLane] = []
        for kind in AgentKind.allCases {
            let open = hub.conversations
                .filter { $0.target.hostID == host.id && $0.kind == kind }
                .sorted { $0.lastActivity > $1.lastActivity }
                .first
            let active = unattached
                .filter { $0.kind == kind }
                .sorted { $0.modified > $1.modified }
                .first
            let cached = hub.cachedSessions(hostID: host.id, kind: kind)
                .sorted { $0.modified > $1.modified }
                .first
            if open != nil || active != nil || cached != nil {
                result.append(AgentLane(kind: kind, openConversation: open, activeRun: active, latestSession: cached))
            }
        }
        return result.sorted { $0.activityDate > $1.activityDate }
    }

    private func hostCardSection(_ host: Host) -> some View {
        let hostLanes = lanes(for: host)
        let status = reachability.statuses[host.id]
        let isVNC = host.connectionProtocol == .vnc
        let tailRemote = tailRemoteStore.config(for: host.id)
        let linkedVNC = foldedVNCBySSHID[host.id]
        return Section {
            // 主机头行：身份 + 在线灯 + 一键进终端/桌面
            HStack(spacing: 10) {
                HostIcon(tint: host.tint.color, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(host.displayName)
                            .font(.headline)
                            .lineLimit(1)
                        HostStatusDot(status: status, isConnected: serverActions.isConnected(host))
                    }
                    Text(host.subtitle)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if !isVNC, let tailRemote, tailRemote.hasTailRemote {
                    Button {
                        activeTailRemote = TailRemoteTarget(hostName: host.displayName, config: tailRemote)
                    } label: {
                        Label(String(localized: "桌面"), systemImage: "display")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(.tint)
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    if isVNC, let tailRemote, tailRemote.hasTailRemote {
                        activeTailRemote = TailRemoteTarget(hostName: host.displayName, config: tailRemote)
                    } else {
                        onConnectHost(host)
                    }
                } label: {
                    Label(isVNC ? String(localized: "桌面") : String(localized: "终端"),
                          systemImage: isVNC ? "display" : "terminal")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 2)
            .contextMenu {
                // 1. 终端与开发（高频）
                Button {
                    if isVNC, let tailRemote, tailRemote.hasTailRemote {
                        activeTailRemote = TailRemoteTarget(hostName: host.displayName, config: tailRemote)
                    } else {
                        onConnectHost(host)
                    }
                } label: {
                    let open = serverActions.isOpen(host)
                    Label(open ? "前往标签页" : (isVNC ? "连接桌面" : "打开终端"),
                          systemImage: open ? "arrow.right.square" : (isVNC ? "display" : "terminal"))
                }
                if serverActions.isOpen(host) {
                    Button { serverActions.openNewTab(host) } label: {
                        Label("在新标签页中打开", systemImage: "plus.square.on.square")
                    }
                }
                if host.connectionProtocol.usesSSH {
                    Button { route = .newConversation(host.id) } label: {
                        Label("新建 AI 对话", systemImage: "plus.bubble")
                    }
                    Button {
                        MonitorPresenter.shared.request = MonitorRequest(target: ConnectionTarget(host: host))
                    } label: {
                        Label("服务器状态", systemImage: "gauge.with.dots.needle.33percent")
                    }
                }

                // 2. 远程桌面（TailRemote + VNC 统一收纳）
                Divider()
                if let tailRemote, tailRemote.hasTailRemote {
                    Button {
                        activeTailRemote = TailRemoteTarget(hostName: host.displayName, config: tailRemote)
                    } label: {
                        Label("TailRemote 桌面", systemImage: "display")
                    }
                }
                if let linkedVNC {
                    Button {
                        onConnectHost(linkedVNC)
                    } label: {
                        Label("VNC 桌面", systemImage: "rectangle.on.rectangle")
                    }
                } else if let tailRemote, tailRemote.hasVNC, let port = tailRemote.vncPort {
                    Button {
                        workspace.openVNC(for: host, hostname: tailRemote.vncHost, port: port)
                        route = .workspace
                    } label: {
                        Label("VNC 桌面", systemImage: "rectangle.on.rectangle")
                    }
                }
                Button {
                    configuringTailRemoteHost = host
                } label: {
                    Label(tailRemote != nil ? "编辑远程桌面…" : "配置远程桌面…", systemImage: "gearshape")
                }

                // 3. 主机管理
                Divider()
                Button { onEditHost(host) } label: {
                    Label("编辑主机…", systemImage: "pencil")
                }
                if let linkedVNC {
                    Button { onEditHost(linkedVNC) } label: {
                        Label("编辑 VNC 主机…", systemImage: "slider.horizontal.3")
                    }
                }
                Button {
                    UIPasteboard.general.string = host.subtitle
                } label: {
                    Label("拷贝地址", systemImage: "doc.on.doc")
                }
                Button { onShareHost(host) } label: {
                    Label("发送到其他设备…", systemImage: "laptopcomputer.and.iphone")
                }

                // 4. 危险操作沉底
                Divider()
                Button(role: .destructive) {
                    deleteHost(host)
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
            .swipeActions(edge: .trailing) {
                Button { onEditHost(host) } label: { Label("编辑", systemImage: "pencil") }.tint(.gray)
            }

            // 该电脑的 AI 编程工作位：点击进最新会话，点右侧 + 直接开新对话
            if host.connectionProtocol.usesSSH {
                if hostLanes.isEmpty {
                    Button {
                        route = .newConversation(host.id)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "plus.bubble")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.tint)
                                .frame(width: 28, height: 28)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            Text("开始 AI 对话")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    ForEach(hostLanes) { lane in
                        HStack(spacing: 10) {
                            Button {
                                enterLane(lane, on: host)
                            } label: {
                                HStack(spacing: 10) {
                                    ZStack(alignment: .bottomTrailing) {
                                        Image(systemName: lane.kind.symbol)
                                            .font(.system(size: 12, weight: .semibold))
                                            .frame(width: 28, height: 28)
                                            .background(
                                                (lane.isWaiting ? Color.orange : Color.accentColor).opacity(0.14),
                                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            )
                                            .foregroundStyle(lane.isWaiting ? Color.orange : Color.accentColor)
                                        if lane.isWaiting || lane.isRunning {
                                            Circle()
                                                .fill(lane.isWaiting ? Color.orange : Color.accentColor)
                                                .frame(width: 7, height: 7)
                                                .offset(x: 2, y: 2)
                                        }
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(lane.kind.label)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            if lane.isWaiting {
                                                Text("等你回答")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(.orange)
                                            } else if lane.isRunning {
                                                Text("工作中")
                                                    .font(.caption2.weight(.medium))
                                                    .foregroundStyle(.tint)
                                            } else {
                                                Text(lane.activityDate, format: .relative(presentation: .named))
                                                    .font(.caption2)
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                        if !lane.title.isEmpty {
                                            Text(lane.title)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Menu {
                                Button {
                                    route = .newConversation(host.id, lane.kind)
                                } label: {
                                    Label("选择目录新建…", systemImage: "folder.badge.plus")
                                }
                                Button {
                                    startNewInLane(lane, on: host)
                                } label: {
                                    Label("快速新建对话", systemImage: "plus.bubble")
                                    Text(shortProjectName(laneCwd(lane, on: host)))
                                }
                                if lane.kind == .agy {
                                    Divider()
                                    Button {
                                        route = .antigravityRemote
                                    } label: {
                                        Label("打开官方远程控制", systemImage: "antenna.radiowaves.left.and.right")
                                    }
                                }
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, height: 28)
                                    .background(Color.primary.opacity(0.06), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("新建 \(lane.kind.label) 对话")
                        }
                    }
                    Button {
                        route = .newConversation(host.id, nil)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            Text("选目录 / 新建 AI 对话")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .conchCard()
    }

    // MARK: - 空态 & 本机工具

    private var emptyHostsSection: some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text("还没有添加电脑")
                    .font(.headline)
                Text("添加一台 Mac 或 Linux 电脑，即可在一个地方同时管理它的 AI 编程助手与终端。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(action: onNewHost) {
                    Label("添加电脑", systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.vertical, 12)
        }
        .conchCard()
    }

    private var localToolsSection: some View {
        Section("本机") {
            if LinuxVM.isSupported {
                Button(action: onOpenLinux) {
                    HStack(spacing: 10) {
                        Image(systemName: "terminal")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 28, height: 28)
                            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .foregroundStyle(.primary)
                        Text("本机 Linux")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(linuxStatusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Button(action: onOpenBrowser) {
                HStack(spacing: 10) {
                    Image(systemName: "globe")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .foregroundStyle(.primary)
                    Text("内置浏览器")
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .conchCard()
    }

    private var linuxStatusText: String {
        switch LinuxVM.shared.phase {
        case .running: String(localized: "运行中")
        case .booting, .installing: String(localized: "启动中…")
        default: String(localized: "未启动")
        }
    }

    // MARK: - Actions

    private func consumeFocusIfNeeded() {
        guard let focus = hub.focusOnOpen else { return }
        hub.focusOnOpen = nil
        switch focus {
        case .new:
            route = .newConversation(nil)
        case .conversation(let id):
            hub.selectedID = id
            route = .conversation(id)
        }
    }

    private func openConversation(_ conversation: AgentConversation) {
        hub.selectedID = conversation.id
        route = .conversation(conversation.id)
    }

    private func openSession(_ session: AgentSessionSummary, on host: Host) {
        lastHostID = host.id.uuidString
        lastKind = session.kind
        let cwd = session.cwd.isEmpty ? "~" : session.cwd
        let conversation = hub.start(host: host, kind: session.kind, cwd: cwd, resuming: session)
        route = .conversation(conversation.id)
    }

    private func enterLane(_ lane: AgentLane, on host: Host) {
        lastHostID = host.id.uuidString
        lastKind = lane.kind
        if let open = lane.openConversation {
            openConversation(open)
        } else if let run = lane.activeRun {
            attachRun(run, on: host)
        } else if let session = lane.latestSession {
            openSession(session, on: host)
        } else {
            startNewInLane(lane, on: host)
        }
    }

    private func attachRun(_ run: ActiveRun, on host: Host) {
        lastHostID = host.id.uuidString
        lastKind = run.kind
        let conversation = hub.attach(host: host, run: run)
        openConversation(conversation)
    }

    private func laneCwd(_ lane: AgentLane, on host: Host) -> String {
        let cwd = lane.openConversation?.cwd
            ?? lane.activeRun?.cwd
            ?? lane.latestSession?.cwd
            ?? hub.recentProjects(for: host).first
            ?? "~"
        return cwd.isEmpty ? "~" : cwd
    }

    private func shortProjectName(_ path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        if trimmed == "~" || trimmed.isEmpty { return String(localized: "主目录") }
        let parts = trimmed.split(separator: "/")
        if parts.count == 2, parts[0] == "home" || parts[0] == "Users" {
            return String(localized: "主目录")
        }
        let name = (trimmed as NSString).lastPathComponent
        return name.isEmpty ? String(localized: "主目录") : name
    }

    private func startNewInLane(_ lane: AgentLane, on host: Host) {
        lastHostID = host.id.uuidString
        lastKind = lane.kind
        let conversation = hub.start(host: host, kind: lane.kind, cwd: laneCwd(lane, on: host))
        route = .conversation(conversation.id)
    }

    private func closeConversation(_ conversation: AgentConversation) {
        hub.close(conversation)
        if case .conversation(conversation.id) = route { route = nil }
    }
}

// MARK: - Subviews

private struct HostStatusDot: View {
    let status: HostReachability.Status?
    let isConnected: Bool

    var body: some View {
        if isConnected {
            Circle().fill(.green).frame(width: 7, height: 7)
        } else {
            switch status {
            case .online?:
                Circle().fill(.green.opacity(0.85)).frame(width: 7, height: 7)
            case .checking?:
                Circle().strokeBorder(.secondary, lineWidth: 1).frame(width: 7, height: 7)
            case .offline?, nil:
                EmptyView()
            }
        }
    }
}

private struct ActiveAgentRow: View {
    enum RowState { case waiting, running, finished }

    let conversation: AgentConversation
    let state: RowState

    private var tint: Color {
        switch state {
        case .waiting: .orange
        case .running: .accentColor
        case .finished: .secondary
        }
    }

    private var statusText: String {
        switch state {
        case .waiting: String(localized: "等你回答")
        case .running: String(localized: "工作中")
        case .finished: String(localized: "已结束")
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: conversation.kind.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .background(tint.opacity(state == .finished ? 0.1 : 0.16),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .foregroundStyle(tint)
                switch state {
                case .waiting, .running:
                    Circle()
                        .fill(tint)
                        .frame(width: 8, height: 8)
                        .offset(x: 2, y: 2)
                case .finished:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .background(Circle().fill(.background).frame(width: 11, height: 11))
                        .offset(x: 2, y: 2)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(conversation.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text(statusText)
                        .foregroundStyle(state == .waiting ? .orange : state == .running ? .accentColor : .secondary)
                    Text(verbatim: "·")
                    Text("\(conversation.target.title) · \(conversation.kind.label)")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

private struct RemoteActiveRunRow: View {
    let hostName: String
    let run: ActiveRun

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: run.kind.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .background(Color.green.opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .foregroundStyle(.green)
                Circle()
                    .fill(Color.green)
                    .frame(width: 8, height: 8)
                    .offset(x: 2, y: 2)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(run.displayTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text("后台运行中 · 点击接入")
                        .foregroundStyle(.green)
                    Text(verbatim: "·")
                    Text("\(hostName) · \(run.kind.label)")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

private struct ActiveWorkspaceTabRow: View {
    let tab: WorkspaceTab
    let title: String
    let hosts: [Host]
    let action: () -> Void

    private var symbol: String {
        if tab.browser != nil { return "globe" }
        if tab.vnc != nil { return "display" }
        return "terminal"
    }

    private var subtitle: String {
        if tab.browser != nil { return String(localized: "浏览器标签页") }
        if tab.vnc != nil { return String(localized: "远程桌面") }
        if tab.focusedPane?.target.isLinux == true { return String(localized: "本机 Linux") }
        return String(localized: "终端")
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif
