import SwiftData
import SwiftUI

struct ContentView: View {
    @ObserveHotReload var hotReload  // 热重载：换入新代码后重算 body（HotReload.swift）
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Host.name) private var hosts: [Host]
    @State private var workspace = Workspace()
    @State private var router = AppRouter()
    @State private var selection: UUID?
    @State private var search = ""
    @State private var compactColumn = NavigationSplitViewColumn.sidebar
    @State private var assistant = Assistant()
    #if os(macOS)
    @State private var showingAssistant = false
    #endif
    @AppStorage(AppearanceKey.followSystem) private var followSystem = true
    @AppStorage(AppearanceKey.darkTheme) private var darkTheme = TerminalTheme.claudeDark.id
    #if os(iOS)
    enum PhoneTab: String, Hashable {
        case assistant
        case computers
        case settings

        init?(rawValue: String) {
            switch rawValue {
            case "assistant": self = .assistant
            case "computers", "agents", "workspace": self = .computers
            case "settings": self = .settings
            default: return nil
            }
        }
    }
    @AppStorage("ui.phoneTab") private var phoneTab = PhoneTab.assistant
    @State private var computersRoute: ComputersRoute?
    @State private var didAutoStartLinux = false
    #else
    @Environment(\.openWindow) private var openWindow
    #endif

    @ViewBuilder
    private var splitWorkspace: some View {
        NavigationSplitView(preferredCompactColumn: $compactColumn) {
            sidebar
        } detail: {
            DetailView(workspace: workspace, hosts: recentHosts, onConnect: connect, onNewHost: { router.presentSheet(.hostEditor(.new)) }, onOpenBrowser: openBrowser)
                .toolbar {
                    // iPhone: the browser lives in the tab's ⋯ menu, so the title keeps its room.
                    if !isPhone || workspace.selectedTab == nil {
                        ToolbarItem(placement: .primaryAction) {
                            Button(action: openBrowser) { Label("浏览器", systemImage: "globe") }
                                .help("新建浏览器标签页（⌘⇧B）")
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button(action: toggleAssistant) { Label("AI 助手", systemImage: "sparkles") }
                            .help("AI 助手（⌘J）")
                    }
                }
        }
    }

    var body: some View {
        Group {
            #if os(iOS)
            if isPhone {
                TabView(selection: $phoneTab) {
                    AssistantView(assistant: assistant, embedded: true)
                        .tabItem { Label("助手", systemImage: "sparkles") }
                        .tag(PhoneTab.assistant)

                    ComputersHubView(
                        workspace: workspace,
                        route: $computersRoute,
                        onNewHost: { router.presentSheet(.hostEditor(.new)) },
                        onEditHost: { router.presentSheet(.hostEditor(.edit($0))) },
                        onShareHost: { router.presentSheet(.shareHost($0)) },
                        onConnectHost: connect,
                        onOpenNewTerminalTab: { host in
                            workspace.openNewTab(host)
                            computersRoute = .workspace
                            phoneTab = .computers
                        },
                        onOpenTerminalForConversation: openTerminal(for:),
                        onOpenBrowser: openBrowser,
                        onOpenLinux: openLinux,
                        onShowTab: { tab in
                            workspace.selectedTabID = tab.id
                            computersRoute = .workspace
                            phoneTab = .computers
                        }
                    )
                    .tabItem { Label("电脑", systemImage: "desktopcomputer") }
                    .tag(PhoneTab.computers)

                    NavigationStack {
                        SettingsView(embedded: true)
                    }
                    .tabItem { Label("设置", systemImage: "slider.horizontal.3") }
                    .tag(PhoneTab.settings)
                }
            } else {
                splitWorkspace
            }
            #else
            splitWorkspace
            #endif
        }
        #if os(macOS)
        .inspector(isPresented: $showingAssistant) {
            AssistantView(assistant: assistant)
                .inspectorColumnWidth(min: 300, ideal: 380, max: 560)
        }
        #endif
        .onChange(of: followSystem) { AppColorScheme.apply() }
        .onChange(of: darkTheme) { AppColorScheme.apply() }
        #if os(iOS)
        .onChange(of: hosts.map { "\($0.id)\($0.displayName)\($0.tintRaw)\($0.lastConnectedAt?.timeIntervalSince1970 ?? 0)" }) {
            WidgetSync.shared.hostsChanged()
        }
        #endif
        .onAppear {
            AppColorScheme.apply()
            assistant.attach(modelContext: modelContext, workspace: workspace, openHost: connect,
                             openAgents: { openAgents(nil) }, revealWorkspace: {
                                 #if os(iOS)
                                 if isPhone {
                                     computersRoute = .workspace
                                     phoneTab = .computers
                                 } else {
                                     compactColumn = .detail
                                 }
                                 #else
                                 compactColumn = .detail
                                 #endif
                             }, openTailRemote: { target in
                                 #if os(iOS)
                                 router.presentFullScreen(.tailRemote(target))
                                 #endif
                             })
            #if os(iOS)
            BackgroundKeeper.shared.register { [workspace] in workspace.allSessions.contains { $0.state.isActive } }
            if !didAutoStartLinux, ProcessInfo.processInfo.environment["CONCH_AUTOSTART_LINUX"] == "1" {
                didAutoStartLinux = true
                openLinux()
            }
            #endif
            #if DEBUG
            if DemoMode.isOn { openDemo() }
            #endif
        }
        .onChange(of: MonitorPresenter.shared.request?.id) {
            guard let request = MonitorPresenter.shared.request else { return }
            MonitorPresenter.shared.request = nil
            router.presentSheet(.monitor(request))
        }
        .sheet(item: $router.activeSheet, onDismiss: router.handleDismiss) { route in
            sheetContent(for: route)
        }
        .onOpenURL { url in
            #if os(iOS)
            if url.scheme == WidgetLink.scheme { return openWidgetLink(url) }
            #endif
            if url.isFileURL, url.pathExtension == ConchFile.fileExtension {
                router.presentSheet(.importShare(url))
            } else if url.isFileURL {
                receiveFile(url)
            }
        }
        // Files opened from Finder go to the window that's already open, not a new one.
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        #if os(iOS)
        .onChange(of: workspace.tabs.isEmpty) { _, isEmpty in
            // Closing the last tab lands back on the home page.
            if isEmpty, isPhone { compactColumn = .sidebar }
        }
        .fullScreenCover(item: $router.activeFullScreen, onDismiss: router.handleDismiss) { route in
            fullScreenContent(for: route)
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .conchOpenLink)) { note in
            if let url = note.object as? URL { openLink(url) }
        }
        // Markdown links in SwiftUI Text, here and in the sheets below.
        .environment(\.openURL, OpenURLAction { url in
            guard url.isWebLink else { return .systemAction }
            openLink(url)
            return .handled
        })
        .onReceive(NotificationCenter.default.publisher(for: .conchDidBecomeActive)) { _ in
            workspace.checkConnections()
            AgentHub.shared.checkConnections()
            #if os(iOS)
            AgentNotifier.appBecameActive()
            #endif
        }
        // 点了「agent 在等你」的通知：进到那个对话。
        .onReceive(NotificationCenter.default.publisher(for: .conchOpenAgentConversation)) { note in
            if let id = note.object as? UUID { openAgentConversation(id) }
        }
        .environment(\.serverActions, actions)
        .focusedSceneValue(\.workspace, workspace)
        .focusedSceneValue(\.newHostAction) { router.presentSheet(.hostEditor(.new)) }
        .focusedSceneValue(\.openBrowser, openBrowser)
        .focusedSceneValue(\.toggleAssistant, toggleAssistant)
        .focusedSceneValue(\.editHostAction, selectedHost.map { host in { router.presentSheet(.hostEditor(.edit(host))) } })
        .hotReloadable()
    }

    @ViewBuilder
    private func sheetContent(for route: AppRouter.SheetRoute) -> some View {
        switch route {
        case .hostEditor(let item):
            HostEditor(host: item.host)
        case .monitor(let request):
            ServerMonitorView(target: request.target)
                #if os(iOS)
                .presentationDetents([.medium, .large])
                #endif
                #if os(macOS)
                .frame(minWidth: 520, minHeight: 560)
                #endif
        case .shareHost(let host):
            NavigationStack { SendShareView(preselected: [host.id]).closeButton() }
                #if os(macOS)
                .frame(width: 460, height: 560)
                #endif
        case .importShare(let url):
            NavigationStack { ImportShareView(url: url).closeButton() }
                #if os(macOS)
                .frame(width: 460, height: 480)
                #endif
        #if os(iOS)
        case .settings:
            NavigationStack { SettingsView() }
                .environment(\.serverActions, sheetActions())
        case .servers:
            NavigationStack { ServersView().closeButton() }
                .environment(\.serverActions, sheetActions())
        #endif
        }
    }

    #if os(iOS)
    @ViewBuilder
    private func fullScreenContent(for route: AppRouter.FullScreenRoute) -> some View {
        switch route {
        case .agents:
            AgentHubView(onAddHost: {
                router.presentSheet(.hostEditor(.new))
            }, onOpenTerminal: { conversation in
                router.dismissAll { openTerminal(for: conversation) }
            }, onClose: {
                router.dismissAll()
            })
        case .assistant:
            AssistantView(assistant: assistant)
        case .tailRemote(let target):
            TailRemoteView(hostName: target.hostName, config: target.config) {
                router.dismissAll()
            }
        }
    }
    #endif

    private func toggleAssistant() {
        #if os(macOS)
        showingAssistant.toggle()
        #else
        if isPhone {
            router.dismissAll { phoneTab = .assistant }
        } else if case .assistant = router.activeFullScreen {
            router.dismissAll()
        } else {
            router.presentFullScreen(.assistant)
        }
        #endif
    }

    /// Another app opened a file in Conch ("用其他应用打开" in WeChat, share sheets, Files,
    /// Finder): keep it in the shared folder and go straight to the assistant's main chat
    /// page with the file attached.
    private func receiveFile(_ url: URL) {
        assistant.receive(url)
        #if os(iOS)
        if isPhone {
            router.dismissAll { phoneTab = .assistant }
        } else {
            router.presentFullScreen(.assistant)
        }
        #else
        showingAssistant = true
        #endif
    }

    #if os(iOS)
    /// A tap on a home-screen widget (WidgetLink): a computer's terminal, or AI 编程.
    private func openWidgetLink(_ url: URL) {
        let id = url.pathComponents.dropFirst().first.flatMap(UUID.init(uuidString:))
        router.dismissAll {
            switch url.host() {
            case "host":
                if let host = hosts.first(where: { $0.id == id }) { connect(host) }
            case "linux":
                openLinux()
            case "agents":
                let focus: AgentHubSelection? = url.lastPathComponent == "new" ? .new : id.map { .conversation($0) }
                if isPhone {
                    phoneTab = .computers
                    switch focus {
                    case .new:
                        computersRoute = .newConversation(nil)
                    case .conversation(let cid):
                        AgentHub.shared.selectedID = cid
                        computersRoute = .conversation(cid)
                    case nil:
                        break
                    }
                } else {
                    AgentHub.shared.focusOnOpen = focus
                    router.presentFullScreen(.agents)
                }
            default:
                break
            }
        }
    }
    #endif

    @ViewBuilder
    private var sidebar: some View {
        #if os(iOS)
        if isPhone {
            HomeView(
                hosts: recentHosts(limit: nil),
                onNewHost: { router.presentSheet(.hostEditor(.new)) },
                onEdit: { router.presentSheet(.hostEditor(.edit($0))) },
                onShare: { router.presentSheet(.shareHost($0)) },
                onShowServers: { router.presentSheet(.servers) },
                onAsk: { phoneTab = .assistant }
            )
            .navigationTitle("Conch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { router.presentSheet(.settings) } label: {
                        Label { Text("设置") } icon: { ConchGlyph.menu(size: 22) }
                    }
                }
                ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { router.presentSheet(.hostEditor(.new)) } label: { Label("新建服务器", systemImage: "plus") }
                }
            }
        } else {
            serverSidebar
        }
        #else
        serverSidebar
        #endif
    }

    /// The server list as a sidebar (Mac, iPad).
    private var serverSidebar: some View {
        HostSidebar(
            hosts: filteredHosts,
            workspace: workspace,
            selection: $selection,
            onConnect: connect,
            onEdit: { router.presentSheet(.hostEditor(.edit($0))) },
            onDelete: delete,
            onOpenAgents: openAgents,
            onShare: { router.presentSheet(.shareHost($0)) },
            onOpenNewTab: { host in
                workspace.openNewTab(host)
                compactColumn = .detail
            },
            onOpenLinux: openLinux
        )
        .searchable(text: $search, placement: .sidebar, prompt: String(localized: "搜索服务器"))
        .navigationTitle("服务器")
        #if os(macOS)
        .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { router.presentSheet(.hostEditor(.new)) } label: { Label("新建服务器", systemImage: "plus") }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { openAgents(nil) } label: {
                    Label("AI 编程", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                .help("远程 Claude Code / Codex（⌘⇧A）")
            }
            #if os(iOS)
            ToolbarItem(placement: .primaryAction) {
                Button(action: openBrowser) { Label("浏览器", systemImage: "globe") }
            }
            ToolbarItem(placement: .bottomBar) {
                AssistantLauncher { router.presentFullScreen(.assistant) }
            }
            ToolbarItem(placement: .topBarLeading) {
                Button { router.presentSheet(.settings) } label: {
                    Label { Text("设置") } icon: { ConchGlyph.menu(size: 22) }
                }
            }
            #endif
        }
    }

    private var isPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    private var actions: ServerActions {
        ServerActions(
            workspace: workspace,
            connect: connect,
            openNewTab: { host in
                workspace.openNewTab(host)
                compactColumn = .detail
                #if os(iOS)
                if isPhone {
                    computersRoute = .workspace
                    phoneTab = .computers
                }
                #endif
            },
            openAgents: openAgents,
            openBrowser: openBrowser,
            openLinux: openLinux,
            showTab: { tab in
                workspace.selectedTabID = tab.id
                compactColumn = .detail
                #if os(iOS)
                if isPhone {
                    computersRoute = .workspace
                    phoneTab = .computers
                }
                #endif
            }
        )
    }

    #if os(iOS)
    /// The actions for lists shown in a sheet: close the sheet on the way out.
    private func sheetActions() -> ServerActions {
        var result = actions
        let base = actions
        result.connect = { host in router.dismissAll { base.connect(host) } }
        result.openNewTab = { host in router.dismissAll { base.openNewTab(host) } }
        result.openBrowser = { router.dismissAll { base.openBrowser() } }
        result.openLinux = { router.dismissAll { base.openLinux() } }
        result.showTab = { tab in router.dismissAll { base.showTab(tab) } }
        result.openAgents = { host in
            if let host { UserDefaults.standard.set(host.id.uuidString, forKey: "agent.lastHost") }
            if isPhone {
                router.dismissAll {
                    phoneTab = .computers
                    computersRoute = host.map { .newConversation($0.id) }
                }
            } else {
                router.presentFullScreen(.agents)
            }
        }
        return result
    }
    #endif

    private var filteredHosts: [Host] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return hosts }
        return hosts.filter {
            $0.displayName.localizedCaseInsensitiveContains(query)
                || $0.hostname.localizedCaseInsensitiveContains(query)
                || $0.group.localizedCaseInsensitiveContains(query)
        }
    }

    private var selectedHost: Host? {
        hosts.first { $0.id == selection }
    }

    private var recentHosts: [Host] { recentHosts(limit: 6) }

    private func recentHosts(limit: Int?) -> [Host] {
        let sorted = hosts.sorted { ($0.lastConnectedAt ?? $0.createdAt) > ($1.lastConnectedAt ?? $1.createdAt) }
        return limit.map { Array(sorted.prefix($0)) } ?? sorted
    }

    private func connect(_ host: Host) {
        workspace.open(host)
        compactColumn = .detail
        #if os(iOS)
        if isPhone {
            computersRoute = .workspace
            phoneTab = .computers
        }
        #endif
    }

    private func openTerminal(for conversation: AgentConversation) {
        if let host = hosts.first(where: { $0.id == conversation.target.hostID }) {
            connect(host)
        }
    }

    private func openBrowser() {
        workspace.openBrowser()
        compactColumn = .detail
        #if os(iOS)
        if isPhone {
            computersRoute = .workspace
            phoneTab = .computers
        }
        #endif
    }

    private func openLinux() {
        workspace.openLinux()
        compactColumn = .detail
        #if os(iOS)
        if isPhone {
            computersRoute = .workspace
            phoneTab = .computers
        }
        #endif
    }

    /// A tapped web link: on iOS a browser card over whatever is showing, on the Mac a new tab.
    private func openLink(_ url: URL) {
        #if os(iOS)
        LinkBrowserSheet.present(url)
        #else
        workspace.openBrowser(url)
        #endif
    }

    #if DEBUG
    /// Screenshot demo: made-up computers and conversations, then the requested screen.
    private func openDemo() {
        let focus = DemoMode.seed(in: modelContext)
        #if os(iOS)
        switch DemoMode.screen {
        case .home:
            break
        case .settings:
            router.presentSheet(.settings)
        case .agents, .chat, .approval, .question, .plan, .codex:
            if isPhone {
                phoneTab = .computers
                if let focus {
                    AgentHub.shared.selectedID = focus.id
                    computersRoute = .conversation(focus.id)
                }
            } else {
                AgentHub.shared.focusOnOpen = focus.map { .conversation($0.id) }
                router.presentFullScreen(.agents)
            }
        }
        #else
        if let focus { AgentHub.shared.focusOnOpen = .conversation(focus.id) }
        if DemoMode.screen != .home && DemoMode.screen != .settings { openWindow(id: AgentHubView.windowID) }
        #endif
    }
    #endif

    /// Opens the remote AI coding area, optionally preselecting a computer.
    private func openAgents(_ host: Host?) {
        if let host { UserDefaults.standard.set(host.id.uuidString, forKey: "agent.lastHost") }
        #if os(iOS)
        if isPhone {
            phoneTab = .computers
            if let host {
                computersRoute = .newConversation(host.id)
            } else if let active = AgentHub.shared.selectedID {
                computersRoute = .conversation(active)
            }
        } else {
            router.presentFullScreen(.agents)
        }
        #else
        openWindow(id: AgentHubView.windowID)
        #endif
    }

    /// 从通知回到某个 agent 对话：换到电脑中心并把那个对话推到前面。
    private func openAgentConversation(_ id: UUID) {
        AgentHub.shared.selectedID = id
        AgentHub.shared.focusOnOpen = .conversation(id)
        #if os(iOS)
        router.dismissAll {
            if isPhone {
                phoneTab = .computers
                computersRoute = .conversation(id)
            } else {
                router.presentFullScreen(.agents)
            }
        }
        #else
        openWindow(id: AgentHubView.windowID)
        #endif
    }

    private func delete(_ host: Host) {
        Host.delete(host, in: modelContext)
    }
}

enum HostEditorItem: Identifiable {
    case new
    case edit(Host)

    var id: String {
        switch self {
        case .new: "new"
        case .edit(let host): host.id.uuidString
        }
    }

    var host: Host? {
        if case .edit(let host) = self { return host }
        return nil
    }
}

/// A roomy "ask the assistant" pill for the iPhone's bottom bar.
struct AssistantLauncher: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("问问 Conch 助手…", systemImage: "sparkles")
                .frame(maxWidth: .infinity)
        }
    }
}
