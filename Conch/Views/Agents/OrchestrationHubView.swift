#if os(iOS)
import SwiftUI

/// 手机端跨主机编排、多代理讨论室与电脑同步中心（托管于主力机 `conch-rune` 控制面，锁屏不断且双端实时同步）。
struct OrchestrationHubView: View {
    let hosts: [Host]
    let onAttachRun: (ActiveRun, Host) -> Void

    enum Tab: String, CaseIterable, Identifiable {
        case orchestration = "总控编排"
        case rooms = "讨论室"
        case sync = "电脑同步"
        var id: String { rawValue }
    }

    @State private var store = ConchCtlStore.shared
    @State private var selectedTab: Tab = .orchestration
    @State private var showingNewOrch = false
    @State private var showingNewRoom = false
    @State private var presetForNewRoom: String?
    @State private var activeRoom: RemoteRoom?

    private var sshHosts: [Host] {
        hosts.filter { $0.connectionProtocol.usesSSH }
    }

    private var currentControlHost: Host? {
        if let id = store.connectedHostID, let h = sshHosts.first(where: { $0.id == id }) {
            return h
        }
        return sshHosts.first
    }

    /// 将桌面端里的 host_id（`local` 或 SSH 别名）映射回手机端 `Host` 对象以便直接接力 attach。
    private func resolvePhoneHost(forRemoteHostID remoteHostID: String) -> Host? {
        if remoteHostID == "local" {
            return currentControlHost
        }
        return sshHosts.first(where: {
            $0.name.caseInsensitiveCompare(remoteHostID) == .orderedSame
                || $0.hostname.caseInsensitiveCompare(remoteHostID) == .orderedSame
        }) ?? currentControlHost
    }

    var body: some View {
        List {
            Section {
                Picker("视图", selection: $selectedTab) {
                    ForEach(Tab.allCases) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                .listRowBackground(Color.clear)
            }

            if let err = store.lastError {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("控制面未连接", systemImage: "exclamationmark.triangle")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }

            switch selectedTab {
            case .orchestration:
                orchestrationSections
            case .rooms:
                roomsSections
            case .sync:
                syncSections
            }
        }
        .listSectionSpacing(14)
        .conchGroupedBackground()
        .navigationTitle("编排与讨论")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if !sshHosts.isEmpty {
                        Menu("控制主机：\(store.connectedHostName.isEmpty ? "自动" : store.connectedHostName)") {
                            ForEach(sshHosts) { h in
                                Button {
                                    Task { await store.refresh(hosts: hosts, explicitHost: h) }
                                } label: {
                                    if h.id == store.connectedHostID {
                                        Label(h.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(h.displayName)
                                    }
                                }
                            }
                        }
                        Divider()
                    }
                    Button {
                        showingNewOrch = true
                    } label: {
                        Label("发起总控编排", systemImage: "square.grid.2x2")
                    }
                    Button {
                        presetForNewRoom = nil
                        showingNewRoom = true
                    } label: {
                        Label("发起多代理讨论", systemImage: "bubble.left.and.bubble.right")
                    }
                } label: {
                    Label("新建", systemImage: "plus")
                }
                .disabled(currentControlHost == nil)
            }
        }
        .task {
            await store.refresh(hosts: hosts)
        }
        .refreshable {
            await store.refresh(hosts: hosts)
        }
        .sheet(isPresented: $showingNewOrch) {
            if let host = currentControlHost {
                NewRemoteOrchestrationSheet(
                    controlHost: host,
                    remoteHosts: store.syncInfo?.hosts ?? [],
                    onCreated: {
                        showingNewOrch = false
                        Task { await store.refresh(hosts: hosts, explicitHost: host) }
                    }
                )
            }
        }
        .sheet(isPresented: $showingNewRoom) {
            if let host = currentControlHost {
                NewRemoteRoomSheet(
                    controlHost: host,
                    presets: store.syncInfo?.presets ?? [],
                    initialPreset: presetForNewRoom,
                    defaultCwd: store.syncInfo?.hostLastCwd["local"] ?? "~",
                    onCreated: { roomID in
                        showingNewRoom = false
                        Task {
                            await store.refresh(hosts: hosts, explicitHost: host)
                            if let found = store.rooms.first(where: { $0.id == roomID }) {
                                activeRoom = found
                            }
                        }
                    }
                )
            }
        }
        .navigationDestination(item: $activeRoom) { room in
            if let host = currentControlHost {
                RemoteRoomDetailView(controlHost: host, room: room, onHandoffDone: {
                    selectedTab = .orchestration
                    Task { await store.refresh(hosts: hosts, explicitHost: host) }
                })
            }
        }
    }

    // MARK: - 总控编排

    @ViewBuilder
    private var orchestrationSections: some View {
        if store.orchestrations.isEmpty {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("暂无进行中的总控编排")
                        .font(.subheadline.weight(.medium))
                    Text("从手机发起总控后，主力电脑会自动拆单、建隔离 Worktree、执行验收并推送战报，锁屏不断。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if currentControlHost != nil {
                        Button {
                            showingNewOrch = true
                        } label: {
                            Label("发起总控编排", systemImage: "plus")
                                .font(.subheadline.weight(.medium))
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(.vertical, 6)
            }
        } else {
            ForEach(store.orchestrations) { orch in
                Section {
                    // 总控主行
                    Button {
                        if let runDir = orch.commanderRunDir,
                           let targetHost = resolvePhoneHost(forRemoteHostID: orch.commanderHost)
                        {
                            let run = ConchCtlStore.makeActiveRun(
                                runDir: runDir,
                                kindRaw: orch.commanderAgent,
                                cwd: orch.commanderCwd,
                                title: orch.title,
                                sessionID: orch.commanderSessionID
                            )
                            onAttachRun(run, targetHost)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(orch.commanderWaiting ? Color.orange : (orch.commanderActive ? Color.green : Color.secondary))
                                    .frame(width: 7, height: 7)
                                Text(orch.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Text(orch.commanderStatus)
                                    .font(.caption2)
                                    .foregroundStyle(orch.commanderWaiting ? .orange : .secondary)
                            }
                            Text("总控 · \(orch.commanderAgent) @ \(orch.commanderHostName) · \(orch.commanderCwd)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if !orch.commanderLatest.isEmpty {
                                Text(orch.commanderLatest)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                    .disabled(orch.commanderRunDir == nil)

                    // Worker 子行
                    ForEach(orch.workers) { w in
                        Button {
                            if let runDir = w.runDir,
                               let targetHost = resolvePhoneHost(forRemoteHostID: w.hostID)
                            {
                                let run = ConchCtlStore.makeActiveRun(
                                    runDir: runDir,
                                    kindRaw: w.agent,
                                    cwd: w.cwd,
                                    title: w.title,
                                    sessionID: w.sessionID
                                )
                                onAttachRun(run, targetHost)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(w.waiting ? Color.orange : (w.active ? Color.green : Color.secondary.opacity(0.6)))
                                    .frame(width: 6, height: 6)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(w.role.isEmpty ? w.title : w.role)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if let ok = w.verifyOK {
                                            Text(ok ? "验收 ✓" : "验收 ✗")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(ok ? .green : .red)
                                        }
                                        Spacer()
                                        Text(w.status)
                                            .font(.caption2)
                                            .foregroundStyle(w.waiting ? .orange : .secondary)
                                    }
                                    Text("\(w.agent) @ \(w.hostName)\(w.worktreeBranch.isEmpty ? "" : " · ⎇ \(w.worktreeBranch)")")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if !w.latest.isEmpty {
                                        Text(w.latest)
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .padding(.leading, 8)
                        }
                        .buttonStyle(.plain)
                        .disabled(w.runDir == nil)
                    }
                } header: {
                    Text("\(orch.workers.count) 个隔离 Worker")
                }
            }
        }
    }

    // MARK: - 多代理讨论室

    @ViewBuilder
    private var roomsSections: some View {
        if store.rooms.isEmpty {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("暂无多代理讨论室")
                        .font(.subheadline.weight(.medium))
                    Text("拉上多个代理同框查代码举证、自然散会出纪要，手机可随时 @点名插话并一键转交总控。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if currentControlHost != nil {
                        Button {
                            presetForNewRoom = nil
                            showingNewRoom = true
                        } label: {
                            Label("发起多代理讨论", systemImage: "plus")
                                .font(.subheadline.weight(.medium))
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(.vertical, 6)
            }
        } else {
            Section {
                ForEach(store.rooms) { room in
                    Button {
                        activeRoom = room
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(room.active ? Color.green : Color.secondary.opacity(0.6))
                                    .frame(width: 7, height: 7)
                                Text(room.topic)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                Spacer()
                                Text(room.status)
                                    .font(.caption2)
                                    .foregroundStyle(room.active ? .green : .secondary)
                            }
                            HStack(spacing: 8) {
                                Text("\(room.participants.map(\.alias).joined(separator: " · "))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Text("\(room.msgCount) 条 · \(room.turnsUsed)/\(room.maxTurns) 轮")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("讨论室列表（双端实时同步）")
            }
        }
    }

    // MARK: - 电脑端同步信息（账本 / 预设 / 置顶）

    @ViewBuilder
    private var syncSections: some View {
        if let info = store.syncInfo {
            Section {
                HStack {
                    Text("控制主机")
                    Spacer()
                    Text(store.connectedHostName)
                        .foregroundStyle(.secondary)
                }
                if let at = store.lastSyncedAt {
                    HStack {
                        Text("最近同步")
                        Spacer()
                        Text(at, style: .time)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !info.presets.isEmpty {
                Section("电脑端编队预设") {
                    ForEach(info.presets) { preset in
                        Button {
                            presetForNewRoom = preset.name
                            showingNewRoom = true
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(preset.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(preset.readOnly ? "只读取证" : "读写开放")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text(preset.members.map { "\($0.alias) (\($0.agent))" }.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            let ledgerKeys = info.ledger.keys.sorted()
            if !ledgerKeys.isEmpty {
                Section("跨代理项目共识账本") {
                    ForEach(ledgerKeys, id: \.self) { proj in
                        if let entries = info.ledger[proj], !entries.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(proj)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                ForEach(entries.suffix(3), id: \.version) { entry in
                                    Text("v\(entry.version) · \(entry.summary)")
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }

            if !info.pinnedKeys.isEmpty {
                Section("电脑端置顶会话") {
                    ForEach(info.pinnedKeys.sorted(), id: \.self) { key in
                        let title = info.customTitles[key] ?? key
                        HStack {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(title)
                                .font(.subheadline)
                                .lineLimit(1)
                            Spacer()
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                guard let host = currentControlHost else { return }
                                Task {
                                    try? await store.unpinMeta(host: host, key: key)
                                    await store.refresh(hosts: hosts, explicitHost: host)
                                }
                            } label: {
                                Label("取消置顶", systemImage: "pin.slash")
                            }
                        }
                    }
                }
            }
        } else {
            Section {
                Text(store.isRefreshing ? "正在从主力电脑同步…" : "下拉刷新以同步电脑端预设、项目共识与置顶信息")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 发起总控编排 Sheet

private struct NewRemoteOrchestrationSheet: View {
    let controlHost: Host
    let remoteHosts: [RemoteCtlHost]
    let onCreated: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var targetHost = "local"
    @State private var agent = "agy"
    @State private var cwd = "~"
    @State private var goal = ""
    @State private var submitting = false
    @State private var errorMsg: String?

    private let agents = ["agy", "claude", "codex", "freehand"]

    var body: some View {
        NavigationStack {
            Form {
                Section("总控配置") {
                    Picker("主帅代理", selection: $agent) {
                        ForEach(agents, id: \.self) { a in
                            Text(a).tag(a)
                        }
                    }
                    if !remoteHosts.isEmpty {
                        Picker("运行主机", selection: $targetHost) {
                            ForEach(remoteHosts) { h in
                                Text("\(h.name)\(h.online ? "" : " (离线)")").tag(h.id)
                            }
                        }
                        .onChange(of: targetHost) { _, next in
                            if let found = remoteHosts.first(where: { $0.id == next }), !found.lastCwd.isEmpty {
                                cwd = found.lastCwd
                            }
                        }
                    }
                    TextField("工作目录（如 ~/projects/my-app）", text: $cwd)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                Section("总目标") {
                    TextField("输入要交付的任务目标，总控将自动拆单派发隔离 Worker…", text: $goal, axis: .vertical)
                        .lineLimit(4...8)
                }

                if let errorMsg {
                    Section {
                        Text(errorMsg).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("发起总控编排")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submitting ? "启动中…" : "启动") {
                        submit()
                    }
                    .disabled(submitting || goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let local = remoteHosts.first(where: { $0.id == "local" }), !local.lastCwd.isEmpty {
                    cwd = local.lastCwd
                }
            }
        }
    }

    private func submit() {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        submitting = true
        errorMsg = nil
        Task {
            do {
                _ = try await ConchCtlStore.shared.startOrchestration(
                    host: controlHost,
                    targetHostID: targetHost,
                    agent: agent,
                    cwd: cwd.trimmingCharacters(in: .whitespacesAndNewlines),
                    goal: trimmed
                )
                onCreated()
            } catch {
                errorMsg = error.localizedDescription
                submitting = false
            }
        }
    }
}

// MARK: - 发起多代理讨论 Sheet

private struct NewRemoteRoomSheet: View {
    let controlHost: Host
    let presets: [RemoteTeamPreset]
    let initialPreset: String?
    let defaultCwd: String
    let onCreated: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedPreset = ""
    @State private var cwd = "~"
    @State private var readOnly = true
    @State private var topic = ""
    @State private var submitting = false
    @State private var errorMsg: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("讨论室编队") {
                    if !presets.isEmpty {
                        Picker("编队预设", selection: $selectedPreset) {
                            Text("沿用电脑当前编队").tag("")
                            ForEach(presets) { p in
                                Text(p.name).tag(p.name)
                            }
                        }
                    }
                    TextField("项目目录", text: $cwd)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Toggle("只读取证（讨论期禁止改文件）", isOn: $readOnly)
                }

                Section("讨论议题") {
                    TextField("输入需要多代理共同评审/探讨的问题…", text: $topic, axis: .vertical)
                        .lineLimit(3...8)
                }

                if let errorMsg {
                    Section {
                        Text(errorMsg).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("发起多代理讨论")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submitting ? "开启中…" : "开聊") {
                        submit()
                    }
                    .disabled(submitting || topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                cwd = defaultCwd
                selectedPreset = initialPreset ?? presets.first?.name ?? ""
            }
        }
    }

    private func submit() {
        let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        submitting = true
        errorMsg = nil
        Task {
            do {
                let rid = try await ConchCtlStore.shared.startRoom(
                    host: controlHost,
                    topic: trimmed,
                    cwd: cwd.trimmingCharacters(in: .whitespacesAndNewlines),
                    preset: selectedPreset.isEmpty ? nil : selectedPreset,
                    readOnly: readOnly
                )
                onCreated(rid)
            } catch {
                errorMsg = error.localizedDescription
                submitting = false
            }
        }
    }
}

// MARK: - 多代理讨论室实时详情与插话页

private struct RemoteRoomDetailView: View {
    let controlHost: Host
    let room: RemoteRoom
    let onHandoffDone: () -> Void

    @State private var detail: RemoteRoomDetail?
    @State private var input = ""
    @State private var sending = false
    @State private var errorMsg: String?

    var body: some View {
        VStack(spacing: 0) {
            if let d = detail {
                // 顶部参会成员状态条（轻点快捷 @点名）
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(d.participants) { p in
                            Button {
                                let tag = "@\(p.alias) "
                                if !input.contains(tag) { input += tag }
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(p.status.contains("思考") || p.status.contains("发言") ? Color.green : Color.secondary.opacity(0.5))
                                        .frame(width: 6, height: 6)
                                    Text(p.alias)
                                        .font(.caption.weight(.medium))
                                    Text(p.status)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.secondary.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                Divider()

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(d.messages) { msg in
                                roomMessageRow(msg)
                                    .id(msg.id)
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: d.messages.count) { _, _ in
                        if let last = d.messages.last {
                            withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                }
            } else {
                Spacer()
                ProgressView("加载讨论流…")
                Spacer()
            }

            if let errorMsg {
                Text(errorMsg)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
            }

            Divider()
            HStack(spacing: 8) {
                TextField("插话或 @点名 代理…", text: $input, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                Button {
                    sendMessage()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .disabled(sending || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .navigationTitle(detail?.topic ?? room.topic)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if detail?.active == true {
                        Button {
                            performAction("pause")
                        } label: {
                            Label("暂停讨论", systemImage: "pause.circle")
                        }
                    } else {
                        Button {
                            performAction("resume")
                        } label: {
                            Label("继续讨论", systemImage: "play.circle")
                        }
                    }
                    Button {
                        performAction("summarize")
                    } label: {
                        Label("结束并整理纪要", systemImage: "doc.text")
                    }
                    Divider()
                    Button {
                        performAction("handoff")
                    } label: {
                        Label("转交总控指挥官执行", systemImage: "arrow.triangle.branch")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .task {
            while !Task.isCancelled {
                await reload()
                let sleepSecs: UInt64 = (detail?.active ?? room.active) ? 2_500_000_000 : 6_000_000_000
                try? await Task.sleep(nanoseconds: sleepSecs)
            }
        }
    }

    @ViewBuilder
    private func roomMessageRow(_ msg: RemoteRoomMessage) -> some View {
        if msg.isSystem {
            Text(msg.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 2)
        } else if msg.isUser {
            HStack {
                Spacer(minLength: 48)
                Text(msg.text)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.secondary.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(msg.isSummary ? "会议纪要" : msg.speakerName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(msg.isSummary ? .orange : .primary)
                    if !msg.hostName.isEmpty {
                        Text(msg.hostName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if msg.streaming {
                        ProgressView().controlSize(.mini)
                    }
                }
                Text(msg.text)
                    .font(.subheadline)
                    .textSelection(.enabled)
                    .padding(msg.isSummary ? 10 : 0)
                    .background(msg.isSummary ? Color.orange.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func reload() async {
        do {
            detail = try await ConchCtlStore.shared.fetchRoomDetail(host: controlHost, roomID: room.id)
            errorMsg = nil
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func sendMessage() {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sending = true
        input = ""
        Task {
            do {
                try await ConchCtlStore.shared.sendRoomMessage(host: controlHost, roomID: room.id, message: trimmed)
                await reload()
            } catch {
                errorMsg = error.localizedDescription
            }
            sending = false
        }
    }

    private func performAction(_ op: String) {
        Task {
            do {
                try await ConchCtlStore.shared.roomAction(host: controlHost, roomID: room.id, op: op)
                if op == "handoff" {
                    onHandoffDone()
                } else {
                    await reload()
                }
            } catch {
                errorMsg = error.localizedDescription
            }
        }
    }
}
#endif
