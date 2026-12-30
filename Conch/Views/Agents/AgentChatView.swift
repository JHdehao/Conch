import SwiftUI
#if os(iOS)
import UIKit
#endif

struct AgentChatView: View {
    @ObserveHotReload var hotReload  // 热重载：换入新代码后重算 body（HotReload.swift）
    @Bindable var conversation: AgentConversation
    var onOpenTerminal: ((AgentConversation) -> Void)? = nil
    @FocusState private var inputFocused: Bool
    /// 会话内查找：顶部一条搜索栏，匹配的行依次跳过去。
    @State private var searching = false
    @State private var searchText = ""
    @State private var current = 0
    @State private var jump: ChatJump?
    @FocusState private var searchFocused: Bool
    @State private var pickingDirectory = false
    @State private var showingAntigravityRemote = false
    /// 尾部非懒加载窗口：用真实 VStack 精确测量高度，彻底消灭 LazyVStack 重开会话首条发送时的估算高度跳空；
    /// 默认 14 行（已覆盖 2–4 屏）控制 500k 长会话首帧排版开销，顶部按需展开更早记录。
    @State private var visibleTailCount = 14
    /// 仅在搜索命中深历史（距末尾 > 60 行）时临时聚焦命中行附近窗口，避免查找把整段 500k 历史全部塞进非懒加载 VStack。
    @State private var focusedWindowStart: Int?

    var body: some View {
        VStack(spacing: 0) {
            if searching { searchBar }
            transcript
            if !conversation.deniedTools.isEmpty, !conversation.isRunning {
                DeniedCard(conversation: conversation)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let decision = conversation.decisions.first {
                AgentDecisionCard(conversation: conversation, decision: decision)
                    .id(decision.id)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .frame(maxWidth: 820)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let conflict = conversation.conflictMessage {
                conflictBanner(conflict)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .frame(maxWidth: 820)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if conversation.externalWriterBusy, !conversation.isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("电脑端正在此会话运行，已实时同步")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if conversation.kind == .agy {
                        Button("官方远程") {
                            showingAntigravityRemote = true
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                .frame(maxWidth: 820)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            AgentComposer(
                conversation: conversation,
                draft: $conversation.draft,
                attachments: $conversation.draftAttachments,
                focused: $inputFocused
            )
        }
        .animation(.snappy(duration: 0.25), value: conversation.deniedTools)
        .animation(.snappy(duration: 0.25), value: conversation.decisions.map(\.id))
        .animation(.snappy(duration: 0.25), value: conversation.conflictMessage)
        .animation(.snappy(duration: 0.25), value: conversation.externalWriterBusy)
        .conchCanvas()
        .agentConnectionPrompts(conversation.connection)
        .sheet(isPresented: Binding(get: { conversation.showingResume }, set: { conversation.showingResume = $0 })) {
            ResumePicker(conversation: conversation)
        }
        .sheet(isPresented: Binding(get: { conversation.showingModelPicker }, set: { conversation.showingModelPicker = $0 })) {
            ModelPicker(conversation: conversation)
        }
        .sheet(isPresented: $pickingDirectory) {
            FolderBrowser(connection: conversation.connection, start: conversation.cwd.isEmpty ? "~" : conversation.cwd) { path in
                pickingDirectory = false
                AgentHub.shared.startNew(like: conversation, cwd: path)
            }
        }
        .navigationTitle(conversation.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .background(TabBarInsetGuard())
        .toolbar {
            // 点击标题切换同主机同代理的历史会话，或在此开新对话；职责与右侧动作菜单彻底分离。
            ToolbarItem(placement: .principal) {
                Menu {
                    sessionSwitcherMenu
                } label: {
                    VStack(spacing: 1) {
                        HStack(spacing: 3) {
                            Text(conversation.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        Text("\(conversation.kind.label) · \(conversation.target.title) · \(conversation.projectName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: 215)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            // 右侧只放一个按钮：纯放当前对话的动作，保持标题居中且不挤。
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    chatActionsMenu
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
            }
        }
        #else
        .navigationSubtitle("\(conversation.kind.label) · \(conversation.target.title)")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    sessionSwitcherMenu
                } label: {
                    Label("历史会话", systemImage: "clock.arrow.circlepath")
                }
                .help("切换同主机同代理的历史会话")
            }
            if let onOpenTerminal {
                ToolbarItem(placement: .primaryAction) {
                    Button { onOpenTerminal(conversation) } label: {
                        Label("打开终端", systemImage: "terminal")
                    }
                    .help("在终端中打开这台电脑")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { searching ? closeSearch() : openSearch() } label: {
                        Label("在对话中查找", systemImage: "magnifyingglass")
                    }
                    .keyboardShortcut("f", modifiers: .command)
                    Divider()
                    Button { conversation.send("/diff") } label: {
                        Label("查看改动", systemImage: "doc.text.magnifyingglass")
                    }
                    .disabled(conversation.isRunning)
                    Button { conversation.send("/pr") } label: {
                        Label("查看 PR", systemImage: "arrow.triangle.pull")
                    }
                    .disabled(conversation.isRunning)
                    if conversation.kind == .agy {
                        Divider()
                        Button { showingAntigravityRemote = true } label: {
                            Label("Antigravity 远程控制", systemImage: "antenna.radiowaves.left.and.right")
                        }
                    }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
            }
        }
        #endif
        .sheet(isPresented: $showingAntigravityRemote) {
            AntigravityRemoteSheet()
        }
        .task(id: conversation.id) {
            visibleTailCount = 14
            focusedWindowStart = nil
            try? await AgentHub.shared.refreshSessions(connection: conversation.connection, kind: conversation.kind)
            if let sid = conversation.sessionID, !sid.isEmpty,
               let latest = AgentHub.shared.cachedSessions(hostID: conversation.target.hostID, kind: conversation.kind).first(where: { $0.id == sid }) {
                conversation.refreshHistoryIfStale(latest)
            }
        }
        .task(id: "\(conversation.id.uuidString)-\(conversation.isRunning)") {
            guard !conversation.isRunning else { return }
            await conversation.watchExternalSyncLoop()
        }
        .hotReloadable()
    }

    @ViewBuilder
    private func conflictBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.subheadline)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("已关电脑端，强制接管") {
                    conversation.forceTakeoverAndSend()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)

                Button("同步最新") {
                    conversation.syncHistory()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if conversation.kind == .agy {
                    Button("官方远程") {
                        showingAntigravityRemote = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer(minLength: 0)

                Button {
                    conversation.dismissConflict()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.orange.opacity(0.35), lineWidth: 1))
    }

    private var transcript: some View {
        AgentTranscriptView(
            conversation: conversation,
            highlight: highlight,
            jump: jump,
            visibleTailCount: $visibleTailCount,
            focusedWindowStart: $focusedWindowStart,
            onPickSuggestion: { suggestion in
                conversation.draft = suggestion
                inputFocused = true
            }
        )
        // 给聊天列表挂上自己的下拉刷新：截断从父页面（电脑页/启动器）继承的刷新环境，
        // 下拉时直接从电脑拉取最新完整历史记录，不再假转圈。
        .refreshable {
            await conversation.syncHistoryNow()
        }
    }

    // MARK: 顶栏菜单：标题切同主机同代理历史，⋯ 只放当前会话动作

    private var sameAgentSessions: [AgentSessionSummary] {
        AgentHub.shared.cachedSessions(hostID: conversation.target.hostID, kind: conversation.kind)
            .sorted { $0.modified > $1.modified }
            .prefix(20)
            .map { $0 }
    }

    @ViewBuilder
    private var sessionSwitcherMenu: some View {
        Button {
            AgentHub.shared.startNew(like: conversation)
        } label: {
            Label("在当前目录新建对话", systemImage: "plus.bubble")
            Text(conversation.projectName)
        }
        Button {
            pickingDirectory = true
        } label: {
            Label("选择目录新建…", systemImage: "folder.badge.plus")
        }
        Divider()
        let list = sameAgentSessions
        Section("\(conversation.target.title) · \(conversation.kind.label)") {
            if list.isEmpty {
                Button("暂无历史会话") {}
                    .disabled(true)
            } else {
                ForEach(list) { session in
                    let isCurrent = session.id == conversation.sessionID
                    Button {
                        if !isCurrent { switchTo(session) }
                    } label: {
                        if isCurrent {
                            Label(session.title, systemImage: "checkmark")
                        } else {
                            Text(session.title)
                        }
                        Text(Self.sessionSubtitle(session))
                    }
                    .disabled(isCurrent)
                }
            }
            Button {
                Task {
                    try? await AgentHub.shared.refreshSessions(connection: conversation.connection, kind: conversation.kind)
                }
            } label: {
                Label("刷新历史会话", systemImage: "arrow.clockwise")
            }
        }
    }

    @ViewBuilder
    private var chatActionsMenu: some View {
        if let onOpenTerminal {
            Button { onOpenTerminal(conversation) } label: {
                Label("打开终端", systemImage: "terminal")
            }
        }
        Button { searching ? closeSearch() : openSearch() } label: {
            Label("在对话中查找", systemImage: "magnifyingglass")
        }
        if conversation.sessionID != nil {
            Button { conversation.syncHistory() } label: {
                Label("同步最新记录", systemImage: "arrow.clockwise")
            }
            .disabled(conversation.isRunning)
        }
        Divider()
        Button { conversation.send("/diff") } label: {
            Label("查看改动", systemImage: "doc.text.magnifyingglass")
        }
        .disabled(conversation.isRunning)
        Button { conversation.send("/pr") } label: {
            Label("查看 PR", systemImage: "arrow.triangle.pull")
        }
        .disabled(conversation.isRunning)
        if conversation.kind == .agy {
            Divider()
            Button { showingAntigravityRemote = true } label: {
                Label("Antigravity 远程控制", systemImage: "antenna.radiowaves.left.and.right")
            }
        }
    }

    /// 恢复同主机同代理的另一条历史会话：hub.resume 会把 selectedID 挪过去，工作台随之切换。
    private func switchTo(_ session: AgentSessionSummary) {
        AgentHub.shared.resume(session, from: conversation)
    }

    private static func sessionSubtitle(_ session: AgentSessionSummary) -> String {
        let project: String
        if session.cwd == "~" || session.cwd.isEmpty {
            project = String(localized: "主目录")
        } else {
            let parts = session.cwd.split(separator: "/")
            if parts.count == 2, parts[0] == "home" || parts[0] == "Users" {
                project = String(localized: "主目录")
            } else {
                let name = (session.cwd as NSString).lastPathComponent
                project = name.isEmpty ? String(localized: "主目录") : name
            }
        }
        let rel = session.modified.formatted(.relative(presentation: .named))
        return "\(project) · \(rel)"
    }

    // MARK: 会话内查找

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.footnote)
                .foregroundStyle(.secondary)
            TextField("在对话中查找", text: $searchText)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .submitLabel(.search)
                .onSubmit { step(1) }
                #if os(iOS)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                #endif
            if !searchText.isEmpty {
                Text(matches.isEmpty ? String(localized: "无匹配") : "\(min(current + 1, matches.count))/\(matches.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button { step(-1) } label: { Image(systemName: "chevron.up") }
                    .disabled(matches.isEmpty)
                Button { step(1) } label: { Image(systemName: "chevron.down") }
                    .disabled(matches.isEmpty)
            }
            Button("完成") { closeSearch() }
                .font(.footnote)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .onChange(of: searchText) {
            current = 0
            jumpToCurrentMatch()
        }
    }

    /// 正在查找时把输入交给各行涂色；没在查找就是 nil，渲染照旧。
    private var highlight: String? {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return searching && !query.isEmpty ? query : nil
    }

    /// 当前输入匹配的行及其在全量行数组中的下标，按聊天展示顺序。
    private var matchEntries: [(index: Int, row: TranscriptRow)] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return TranscriptRow.rows(conversation.items).enumerated().compactMap { idx, row in
            row.matches(query) ? (idx, row) : nil
        }
    }

    private var matches: [TranscriptRow] {
        matchEntries.map(\.row)
    }

    /// 跳到下一处 / 上一处匹配（循环），按需扩展或平移可见窗口，不一次渲染全量历史。
    private func step(_ delta: Int) {
        let found = matchEntries
        guard !found.isEmpty else { return }
        current = ((current + delta) % found.count + found.count) % found.count
        revealAndJump(found[current], totalRows: TranscriptRow.rows(conversation.items).count)
    }

    private func jumpToCurrentMatch() {
        let found = matchEntries
        guard let first = found.first else {
            focusedWindowStart = nil
            return
        }
        revealAndJump(first, totalRows: TranscriptRow.rows(conversation.items).count)
    }

    private func revealAndJump(_ entry: (index: Int, row: TranscriptRow), totalRows: Int) {
        let fromEnd = totalRows - entry.index
        if fromEnd <= visibleTailCount {
            focusedWindowStart = nil
        } else if fromEnd <= 60 {
            focusedWindowStart = nil
            visibleTailCount = max(visibleTailCount, fromEnd + 4)
        } else {
            focusedWindowStart = max(0, entry.index - 8)
        }
        jump = ChatJump(id: entry.row.id, token: (jump?.token ?? 0) + 1)
    }

    private func openSearch() {
        searching = true
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            searchFocused = true
        }
    }

    private func closeSearch() {
        searching = false
        searchFocused = false
        searchText = ""
        current = 0
        focusedWindowStart = nil
        jump = nil
    }
}

/// 隔离代理聊天流：只订阅 `conversation.items` 与运行态，编辑输入框草稿或附件时不触发聊天流重绘；
/// 保留精确非懒加载 `VStack` + 尾部窗口，确保底部锚定绝不跳空。
private struct AgentTranscriptView: View {
    let conversation: AgentConversation
    let highlight: String?
    let jump: ChatJump?
    @Binding var visibleTailCount: Int
    @Binding var focusedWindowStart: Int?
    let onPickSuggestion: (String) -> Void

    private struct Tail: Equatable {
        var count: Int
        var last: AgentItem?
        var running: Bool
    }

    /// 行结构缓存：流式文本更新只改最后一条的内容，不必每 65ms 全量重建整段历史行数组。
    @State private var rowPlan = TranscriptRowPlan()

    var body: some View {
        let items = conversation.items
        rowPlan.sync(items: items, conversationID: conversation.id)
        let totalRows = rowPlan.count
        let window: (slice: [TranscriptRow], hiddenBefore: Int, hiddenAfter: Int) = {
            let bounds: (range: Range<Int>, hiddenBefore: Int, hiddenAfter: Int)
            if let start = focusedWindowStart, start < totalRows {
                let clampedStart = max(0, min(start, totalRows - 1))
                let end = min(totalRows, clampedStart + 28)
                bounds = (clampedStart..<end, clampedStart, totalRows - end)
            } else if totalRows <= visibleTailCount {
                bounds = (0..<totalRows, 0, 0)
            } else {
                let start = totalRows - visibleTailCount
                bounds = (start..<totalRows, start, 0)
            }
            return (rowPlan.rows(in: bounds.range, items: items), bounds.hiddenBefore, bounds.hiddenAfter)
        }()
        let lastRowID = rowPlan.lastID

        return ChatScrollView(
            tail: Tail(count: conversation.items.count, last: conversation.items.last, running: conversation.isRunning),
            identity: [ObjectIdentifier(conversation).hashValue, conversation.isLoadingHistory ? 1 : 0],
            busy: conversation.isRunning,
            focus: jump
        ) {
            VStack(alignment: .leading, spacing: 14) {
                if window.hiddenBefore > 0 {
                    Button {
                        if let start = focusedWindowStart {
                            focusedWindowStart = max(0, start - 20)
                        } else {
                            visibleTailCount += 20
                        }
                    } label: {
                        Label("显示更早的 \(window.hiddenBefore) 条记录", systemImage: "clock.arrow.circlepath")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
                if conversation.isLoadingHistory {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取历史记录…").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                } else if conversation.items.isEmpty {
                    AgentEmptyState(conversation: conversation, pick: onPickSuggestion)
                }
                ForEach(window.slice) { row in
                    Group {
                        switch row {
                        case .item(let item):
                            AgentRow(item: item, conversation: conversation, highlight: highlight)
                        case .activity(_, let steps):
                            ActivityRow(steps: steps, isLive: conversation.isRunning && row.id == lastRowID, conversation: conversation, highlight: highlight) { attachment in
                                try await conversation.connection.download(attachment)
                            }
                        }
                    }
                    .id(row.id)
                }
                if window.hiddenAfter > 0 {
                    Button {
                        focusedWindowStart = nil
                    } label: {
                        Label("回到最新消息（下方还有 \(window.hiddenAfter) 条）", systemImage: "arrow.down.to.line")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
                if conversation.isRunning, window.hiddenAfter == 0 {
                    WorkingIndicator(kind: conversation.kind, status: conversation.preparing, tps: conversation.liveMetrics?.tps).id("working")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }
}

// MARK: - Rows

private struct AgentRow: View {
    let item: AgentItem
    let conversation: AgentConversation
    /// 会话内查找的输入：命中的字涂底色。
    var highlight: String? = nil

    var body: some View {
        switch item.kind {
        case .user(let text):
            HStack {
                Spacer(minLength: 48)
                SelectableText(plain: text, lineSpacing: 0, highlight: highlight)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        case .attachments(let attachments):
            AttachmentGallery(attachments: attachments) { attachment in
                try await conversation.connection.download(attachment)
            }
            .padding(.leading, 48)
        case .text(let text):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(AgentMedia.segments(text).enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .text(let body):
                        MarkdownText(text: body, highlight: highlight)
                    case .video(let video):
                        AttachmentGallery(attachments: [video], alignsRight: false) { attachment in
                            try await conversation.connection.download(attachment)
                        }
                    case .audio(let audio):
                        InlineAudioCard(attachment: audio) { attachment in
                            try await conversation.connection.download(attachment)
                        }
                    case .image(let image):
                        AttachmentGallery(attachments: [image], alignsRight: false) { attachment in
                            try await conversation.connection.download(attachment)
                        }
                    case .model3D(let model):
                        InlineModel3DCard(attachment: model) { attachment in
                            try await conversation.connection.download(attachment)
                        }
                    case .html(let htmlFile):
                        InlineHTMLCard(attachment: htmlFile) { attachment in
                            try await conversation.connection.download(attachment)
                        }
                    case .document(let doc):
                        InlineDocumentCard(attachment: doc) { attachment in
                            try await conversation.connection.download(attachment)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .thinking:
            StepRow(item: item, highlight: highlight)
        case .tool(let tool):
            if tool.isChecklist {
                ChecklistRow(tool: tool, highlight: highlight)
            } else {
                // A /diff result: what was asked for, so it opens ready to read.
                StepRow(item: item, expanded: tool.name == "diff" || tool.name == "pr", conversation: conversation, highlight: highlight) { attachment in
                    try await conversation.connection.download(attachment)
                }
            }
        case .action(let title, let prompt):
            Button { conversation.send(prompt) } label: {
                Label {
                    Text(SearchHighlight.apply(highlight, to: title))
                } icon: {
                    Image(systemName: "arrow.up.message")
                }
                .font(.callout)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .frame(maxWidth: .infinity, alignment: .leading)
        case .notice(let text, let isError):
            if isError {
                ErrorCard(message: text, canRetry: conversation.lastFailedPrompt != nil && !conversation.isRunning
                          && conversation.items.last?.id == item.id) {
                    conversation.retry()
                }
            } else {
                Label {
                    Text(SearchHighlight.apply(highlight, to: text))
                } icon: {
                    Image(systemName: "info.circle")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Activity

/// The transcript as shown: messages as they are, and each run of tool calls and
/// thinking between two messages folded into one activity row, the way Claude's
/// own apps do it.
private enum TranscriptRow: Identifiable {
    case item(AgentItem)
    case activity(id: String, steps: [AgentItem])

    var id: String {
        switch self {
        case .item(let item): item.id
        case .activity(let id, _): "activity-" + id
        }
    }

    /// 会话内查找：整行的文字是否包含输入（不区分大小写）。
    func matches(_ query: String) -> Bool {
        switch self {
        case .item(let item): Self.itemMatches(item, query)
        case .activity(_, let steps): steps.contains { Self.itemMatches($0, query) }
        }
    }

    static func itemMatches(_ item: AgentItem, _ query: String) -> Bool {
        switch item.kind {
        case .user(let text), .text(let text), .thinking(let text), .notice(let text, _), .action(let text, _):
            return text.localizedCaseInsensitiveContains(query)
        case .tool(let tool):
            return tool.title.localizedCaseInsensitiveContains(query) || tool.subject.localizedCaseInsensitiveContains(query)
        case .attachments:
            return false
        }
    }

    static func groupsAsActivity(_ item: AgentItem) -> Bool {
        switch item.kind {
        case .thinking:
            return true
        case .tool(let tool) where !tool.isChecklist && tool.name != "diff" && tool.name != "pr":
            return true
        default:
            return false
        }
    }

    static func rows(_ items: [AgentItem]) -> [TranscriptRow] {
        var rows: [TranscriptRow] = []
        var steps: [AgentItem] = []
        func flush() {
            // Keyed by the first step, so the row (and whether it's open) survives new steps arriving.
            if let first = steps.first { rows.append(.activity(id: first.id, steps: steps)) }
            steps = []
        }
        for item in items {
            if Self.groupsAsActivity(item) {
                steps.append(item)
            } else {
                flush()
                rows.append(.item(item))
            }
        }
        flush()
        return rows
    }
}

/// 只缓存行的分组边界；每次 body 只按当前可见窗口从最新 items 组装少量 `TranscriptRow`。
private final class TranscriptRowPlan: @unchecked Sendable {
    struct Slot {
        let id: String
        let range: Range<Int>
        let isActivity: Bool
    }

    private struct Signature: Equatable {
        let conversationID: UUID
        let count: Int
        let firstID: String?
        let lastID: String?
        let firstIsActivity: Bool
        let lastIsActivity: Bool
    }

    private var signature: Signature?
    private var slots: [Slot] = []

    var count: Int { slots.count }
    var lastID: String? { slots.last?.id }

    func sync(items: [AgentItem], conversationID: UUID) {
        let first = items.first
        let last = items.last
        let next = Signature(
            conversationID: conversationID,
            count: items.count,
            firstID: first?.id,
            lastID: last?.id,
            firstIsActivity: first.map { TranscriptRow.groupsAsActivity($0) } ?? false,
            lastIsActivity: last.map { TranscriptRow.groupsAsActivity($0) } ?? false
        )
        guard next != signature else { return }
        signature = next
        var built: [Slot] = []
        built.reserveCapacity(items.count)
        var index = 0
        while index < items.count {
            if TranscriptRow.groupsAsActivity(items[index]) {
                let start = index
                index += 1
                while index < items.count, TranscriptRow.groupsAsActivity(items[index]) {
                    index += 1
                }
                built.append(Slot(id: items[start].id, range: start..<index, isActivity: true))
            } else {
                built.append(Slot(id: items[index].id, range: index..<(index + 1), isActivity: false))
                index += 1
            }
        }
        slots = built
    }

    func rows(in range: Range<Int>, items: [AgentItem]) -> [TranscriptRow] {
        slots[range].map { slot in
            if slot.isActivity {
                return .activity(id: slot.id, steps: Array(items[slot.range]))
            }
            return .item(items[slot.range.lowerBound])
        }
    }
}

private extension AgentTool {
    /// A todo list: the agent's plan, shown as a checklist rather than folded away.
    var isChecklist: Bool { name == "TodoWrite" || name == "todo" }

    enum Category { case command, read, edit, search, web, task, other }

    /// By symbol: the parsers pick it per kind of tool, whatever the tool's name is in
    /// this agent or version (Codex history says exec_command, the live stream shell).
    var category: Category {
        switch symbol {
        case "terminal": .command
        case "doc.text": .read
        case "pencil", "doc.badge.plus": .edit
        case "magnifyingglass", "folder": .search
        case "globe": .web
        case "person.2": .task
        default: .other
        }
    }

    /// The work this tool did, short enough to sit in a folded row: "编译", "查看改动",
    /// "看 Parser.swift". Semantic verbs, so a run of commands doesn't all read 运行.
    var activityPhrase: String {
        AgentActivityPhrase.make(symbol: symbol, title: title, subject: subject)
    }

    /// What expanding a step shows; nil when there's nothing beyond the one-line summary.
    /// `command` is set for shell commands, shown like a terminal: `$ command`, then its output.
    var detail: (text: String, isDiff: Bool, command: String?)? {
        let output = output?.trimmingCharacters(in: .newlines) ?? ""
        if category == .command, !subject.isEmpty {
            return (output, false, subject)
        }
        var parts: [String] = []
        if let body, !body.isEmpty { parts.append(body) }
        if !output.isEmpty { parts.append(output) }
        if parts.isEmpty { return subject.count > 60 ? (subject, false, nil) : nil }
        return (parts.joined(separator: "\n\n"), isDiff && parts.count == 1, nil)
    }
}

/// One folded run of steps. Collapsed it's a single quiet line, "运行了 3 条命令、读取了 2 个文件 ›",
/// or, while it's working, the step in progress with a shimmer.
private struct ActivityRow: View {
    let steps: [AgentItem]
    /// The conversation is still producing this row.
    let isLive: Bool
    /// Steps can carry diffs, which need somewhere to send annotations.
    var conversation: AgentConversation? = nil
    /// 会话内查找的输入：命中的字涂底色；命中藏在折叠里时先展开。
    var highlight: String? = nil
    var fetch: ((Attachment) async throws -> URL)? = nil
    @State private var expanded = false

    /// 这一组里有命中：查找时要能看到，所以展开。
    private var matched: Bool {
        guard let highlight, !highlight.isEmpty else { return false }
        return steps.contains { TranscriptRow.itemMatches($0, highlight) }
    }

    var body: some View {
        if steps.count == 1, let step = steps.first {
            StepRow(item: step, isLive: isLive, conversation: conversation, highlight: highlight, fetch: fetch)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Button { withAnimation(.snappy(duration: 0.22)) { expanded.toggle() } } label: { header }
                    .buttonStyle(.plain)
                if expanded || matched {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(steps) { StepRow(item: $0, isLive: isLive && $0.id == steps.last?.id, nested: true, conversation: conversation, highlight: highlight, fetch: fetch) }
                    }
                    .padding(.leading, 13)
                    .overlay(alignment: .leading) {
                        Capsule().fill(.quaternary).frame(width: 1.5).padding(.vertical, 6).padding(.leading, 4)
                    }
                    .padding(.top, 4)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                } else {
                    if !images.isEmpty {
                        // 折叠也要露图：不然图片藏在活动行 + 工具行两层折叠后面。
                        ToolImages(images: images)
                            .frame(maxWidth: 232, alignment: .leading)
                            .padding(.leading, 13)
                            .padding(.top, 2)
                    }
                    if !remoteImages.isEmpty {
                        AttachmentGallery(attachments: remoteImages, alignsRight: false, fetch: fetch)
                            .padding(.leading, 13)
                            .padding(.top, 4)
                    }
                }
            }
        }
    }

    private var images: [Data] {
        steps.flatMap { item -> [Data] in
            if case .tool(let tool) = item.kind { return tool.images }
            return []
        }
    }

    private var remoteImages: [Attachment] {
        var seen = Set<String>()
        var out: [Attachment] = []
        for item in steps {
            guard case .tool(let tool) = item.kind else { continue }
            for att in tool.remoteImages {
                let key = att.remotePath ?? att.id.uuidString
                if seen.insert(key).inserted { out.append(att) }
            }
        }
        return out
    }

    private var header: some View {
        HStack(spacing: 6) {
            if let current = currentStep {
                StepLabel(item: current, shimmering: true, highlight: highlight)
            } else {
                Text(SearchHighlight.apply(highlight, to: summary))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if failures > 0 {
                    Text(verbatim: "·").font(.subheadline).foregroundStyle(.tertiary)
                    Text("\(failures) 个出错")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
            }
            Chevron(expanded: expanded || matched)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    /// The step being worked on right now, if this row is live.
    private var currentStep: AgentItem? {
        guard isLive else { return nil }
        return steps.last { if case .tool(let tool) = $0.kind { tool.state == .running } else { false } } ?? steps.last
    }

    private var failures: Int {
        steps.count { if case .tool(let tool) = $0.kind { tool.state == .failed } else { false } }
    }

    /// What the row says when folded: the actual work ("运行 swift build、读 Parser.swift"),
    /// not a tally ("3 commands, 2 files"). Repeats collapse; more than fits ends in an ellipsis.
    private var summary: String {
        var phrases: [String] = []
        var seen = Set<String>()
        var thought = false
        for step in steps {
            switch step.kind {
            case .tool(let tool):
                let phrase = tool.activityPhrase
                guard !phrase.isEmpty, seen.insert(phrase).inserted else { continue }
                phrases.append(phrase)
            case .thinking:
                thought = true
            default:
                break
            }
        }
        if phrases.isEmpty { return thought ? String(localized: "思考过程") : "" }
        // Fill one line by width, not by a fixed count: "编译、查看改动、看 main.swift"
        // fits more than three long file names would.
        var chosen: [String] = []
        var used = 0
        for phrase in phrases {
            let cost = phrase.count + (chosen.isEmpty ? 0 : 1)
            if !chosen.isEmpty, used + cost > 28 { break }
            chosen.append(phrase)
            used += cost
        }
        let list = chosen.joined(separator: String(localized: "、", comment: "Joins the parts of a tool-activity summary"))
        return chosen.count < phrases.count ? list + "…" : list
    }
}

/// One step: icon, what it did and on what, and (tapped) the command and its output.
private struct StepRow: View {
    let item: AgentItem
    var isLive = false
    /// Inside an expanded activity row, which already set the tone.
    var nested = false
    /// Set when the row can send something back (diff annotations).
    var conversation: AgentConversation? = nil
    /// 会话内查找的输入：命中的字涂底色。
    var highlight: String? = nil
    var fetch: ((Attachment) async throws -> URL)? = nil
    @State private var expanded: Bool
    /// 命中的步骤自己展开，不用再点一下。
    private var opened: Bool { expanded || matched }

    private var matched: Bool {
        guard let highlight, !highlight.isEmpty else { return false }
        return TranscriptRow.itemMatches(item, highlight)
    }

    init(item: AgentItem, isLive: Bool = false, nested: Bool = false, expanded: Bool = false, conversation: AgentConversation? = nil, highlight: String? = nil, fetch: ((Attachment) async throws -> URL)? = nil) {
        self.item = item
        self.isLive = isLive
        self.nested = nested
        self.conversation = conversation
        self.highlight = highlight
        self.fetch = fetch
        _expanded = State(initialValue: expanded)
    }

    private var detail: (text: String, isDiff: Bool, command: String?)? {
        switch item.kind {
        case .tool(let tool): tool.detail
        case .thinking(let text): (text, false, nil)
        default: nil
        }
    }

    private var images: [Data] {
        if case .tool(let tool) = item.kind { tool.images } else { [] }
    }

    private var remoteImages: [Attachment] {
        if case .tool(let tool) = item.kind { tool.remoteImages } else { [] }
    }

    private var expandable: Bool { detail != nil || !images.isEmpty || !remoteImages.isEmpty }

    private var isWorking: Bool {
        switch item.kind {
        case .tool(let tool): tool.state == .running
        case .thinking: isLive
        default: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard expandable else { return }
                withAnimation(.snappy(duration: 0.22)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    StepLabel(item: item, shimmering: isWorking, highlight: highlight)
                    if expandable { Chevron(expanded: opened) }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // 图片不随卡片折叠：Read 打开图片时直接出现在对话流里，点缩略图看全尺寸。
            if !images.isEmpty {
                ToolImages(images: images)
                    .padding(.leading, 20)
            }
            if !remoteImages.isEmpty {
                AttachmentGallery(attachments: remoteImages, alignsRight: false, fetch: fetch)
                    .padding(.leading, 20)
            }
            if opened, let detail {
                Group {
                    if case .thinking = item.kind {
                        Text(SearchHighlight.apply(highlight, to: detail.text))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if case .tool(let tool) = item.kind, tool.isDiff,
                              let body = tool.body, !body.isEmpty, let conversation {
                        // A diff is for reviewing, not just reading: tap lines, send notes back.
                        AgentDiffReview(diff: body, conversation: conversation)
                    } else {
                        CodeBlock(text: detail.text, isDiff: detail.isDiff, command: detail.command, highlight: highlight)
                    }
                }
                .padding(.leading, 20)
                .transition(.opacity)
            }
        }
        .padding(.vertical, nested ? 4 : 2)
    }
}

/// "⌘ 运行命令 git status" in one quiet line; shimmers while the step is running.
private struct StepLabel: View {
    let item: AgentItem
    var shimmering = false
    var highlight: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            icon
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 14)
            TitleFirstLayout {
                Text(SearchHighlight.apply(highlight, to: title))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .modifier(Shimmer(active: shimmering))
                Text(SearchHighlight.apply(highlight, to: subject))
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch item.kind {
        case .tool(let tool) where tool.state == .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .tool(let tool):
            Image(systemName: tool.symbol)
        default:
            Image(systemName: "brain")
        }
    }

    private var title: String {
        switch item.kind {
        case .tool(let tool): tool.title
        default: shimmering ? String(localized: "正在思考") : String(localized: "思考过程")
        }
    }

    private var subject: String {
        guard case .tool(let tool) = item.kind else { return "" }
        // Claude describes each command ("Run the tests"); that says more than the
        // command line, which is one tap away.
        if tool.category == .command, tool.title != String(localized: "运行命令") { return "" }
        return tool.subject.replacingOccurrences(of: "\n", with: " ")
    }
}

/// Title, then subject in whatever room is left: the title keeps its full width, and
/// the subject only shows if it gets enough to be worth reading (not "pyt…ift").
private struct TitleFirstLayout: Layout {
    var spacing: CGFloat = 6
    var minimumSubject: CGFloat = 90

    private func widths(_ proposal: ProposedViewSize, _ subviews: Subviews) -> (title: CGFloat, subject: CGFloat) {
        let available = proposal.width ?? .infinity
        let title = min(subviews[0].sizeThatFits(.unspecified).width, available)
        guard subviews.count > 1 else { return (title, 0) }
        let ideal = subviews[1].sizeThatFits(.unspecified).width
        let room = available - title - spacing
        guard ideal > 0, room >= min(ideal, minimumSubject) else { return (title, 0) }
        return (title, min(ideal, room))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (title, subject) = widths(proposal, subviews)
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: nil, height: nil)).height }
        return CGSize(width: title + (subject > 0 ? spacing + subject : 0), height: heights.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (title, subject) = widths(proposal, subviews)
        // Line the two up on their text baselines; the fonts differ.
        let titleSize = ProposedViewSize(width: title, height: nil)
        let baseline = subviews[0].dimensions(in: titleSize)[VerticalAlignment.firstTextBaseline]
        let top = bounds.minY + (bounds.height - subviews[0].sizeThatFits(titleSize).height) / 2
        subviews[0].place(at: CGPoint(x: bounds.minX, y: top), proposal: titleSize)
        guard subviews.count > 1 else { return }
        let subjectSize = ProposedViewSize(width: subject, height: nil)
        let subjectBaseline = subviews[1].dimensions(in: subjectSize)[VerticalAlignment.firstTextBaseline]
        if subject > 0 {
            subviews[1].place(at: CGPoint(x: bounds.minX + title + spacing, y: top + baseline - subjectBaseline), proposal: subjectSize)
        } else {
            subviews[1].place(at: CGPoint(x: bounds.minX - 10_000, y: top), proposal: .zero)
        }
    }
}

struct Chevron: View {
    let expanded: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.tertiary)
            .rotationEffect(.degrees(expanded ? 90 : 0))
    }
}

/// A band of light sweeping across text that's still in progress.
struct Shimmer: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active {
            content.overlay {
                TimelineView(.animation) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                    GeometryReader { geometry in
                        LinearGradient(colors: [.clear, .primary.opacity(0.85), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: geometry.size.width * 0.45)
                            .offset(x: (phase * 1.9 - 0.45) * geometry.size.width)
                    }
                    .mask(content)
                }
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

/// The agent's todo list, kept open: it's the plan.
private struct ChecklistRow: View {
    let tool: AgentTool
    var highlight: String? = nil

    private var entries: [(mark: Character, text: String)] {
        (tool.body ?? "").split(separator: "\n").compactMap { line in
            guard let mark = line.first else { return nil }
            return (mark, line.dropFirst().trimmingCharacters(in: .whitespaces))
        }
    }

    var body: some View {
        let entries = entries
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checklist").font(.system(size: 11, weight: .medium)).frame(width: 14)
                Text("待办")
                Text(verbatim: "\(entries.count { $0.mark == "☑" })/\(entries.count)").monospacedDigit()
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: entry.mark == "☑" ? "checkmark.circle.fill" : entry.mark == "◐" ? "circle.dotted.circle" : "circle")
                            .font(.system(size: 12))
                            .foregroundStyle(entry.mark == "☑" ? AnyShapeStyle(.tint) : entry.mark == "◐" ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                        Text(SearchHighlight.apply(highlight, to: entry.text))
                            .font(.callout)
                            .strikethrough(entry.mark == "☑", color: .secondary)
                            .foregroundStyle(entry.mark == "☑" ? .secondary : .primary)
                            .fontWeight(entry.mark == "◐" ? .medium : .regular)
                    }
                }
            }
            .padding(.leading, 20)
        }
    }
}

private struct ErrorCard: View {
    let message: String
    let canRetry: Bool
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("出错了", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
            MarkdownText(text: message, style: .callout)
            if canRetry {
                Button("重试", action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct DeniedCard: View {
    let conversation: AgentConversation

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("\(conversation.kind.label) 想使用 \(conversation.deniedTools.joined(separator: "、"))，但当前模式不允许。",
                  systemImage: "hand.raised.fill")
                .font(.callout)
            HStack {
                Button("允许并继续") { conversation.allowDeniedAndContinue() }
                    .buttonStyle(.borderedProminent)
                Spacer()
                if conversation.mode == .claudeDefault {
                    Button("切换到自动模式") {
                        conversation.mode = .claudeAuto
                        conversation.allowDeniedAndContinue()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
        }
    }
}

private struct WorkingIndicator: View {
    let kind: AgentKind
    /// Shown instead of "working" while the turn is still getting ready (uploading).
    var status: String?
    var tps: Double?
    @State private var start = Date()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 8) {
                Image(systemName: kind.symbol)
                    .foregroundStyle(.tint)
                    .symbolEffect(.pulse, options: .repeating)
                let elapsed = Int(context.date.timeIntervalSince(start))
                let rate = tps.flatMap { $0 >= 1 ? String(format: " · %.0f tok/s", $0) : nil } ?? ""
                Text(status ?? String(localized: "\(kind.label) 正在工作… \(elapsed)s\(rate)"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .onAppear { start = .now }
    }
}

private struct AgentEmptyState: View {
    let conversation: AgentConversation
    let pick: (String) -> Void

    private var suggestions: [String] {
        [String(localized: "这个项目是做什么的？给我一个概览"), String(localized: "看看最近的 git 改动，帮我写个提交说明"), String(localized: "跑一下测试，修掉失败的用例"), String(localized: "找找代码里可能的 bug")]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: conversation.kind.symbol)
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(.tint)
            Text("在 \(conversation.projectName) 里，想让 \(conversation.kind.label) 做什么？")
                .font(.title3.weight(.semibold))
            Text(verbatim: "\(conversation.target.title) · \(conversation.cwd)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(suggestions, id: \.self) { suggestion in
                    Button { pick(suggestion) } label: {
                        Text(suggestion)
                            .font(.callout)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.accentColor.opacity(0.1), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 30)
    }
}

// MARK: - Composer

extension View {
    /// Shows the host-key and password prompts an agent connection may raise.
    func agentConnectionPrompts(_ connection: AgentConnection?) -> some View {
        modifier(AgentConnectionPrompts(connection: connection))
    }
}

private struct AgentConnectionPrompts: ViewModifier {
    let connection: AgentConnection?

    func body(content: Content) -> some View {
        content.overlay {
            if let connection, let prompt = connection.hostKeyPrompt {
                ZStack {
                    Color.black.opacity(0.2).ignoresSafeArea()
                    HostKeyCard(prompt: prompt)
                }
            } else if let connection, connection.needsPassword {
                ZStack {
                    Color.black.opacity(0.2).ignoresSafeArea()
                    AgentPasswordCard(connection: connection)
                }
            }
        }
    }
}

private struct AgentPasswordCard: View {
    let connection: AgentConnection
    @State private var password = ""
    @State private var remember = true
    @FocusState private var focused: Bool

    var body: some View {
        OverlayCard {
            Image(systemName: "lock.fill")
                .font(.system(size: 26))
                .foregroundStyle(.tint)
            VStack(spacing: 4) {
                Text("输入密码").font(.headline)
                Text(verbatim: "\(connection.target.username)@\(connection.target.hostname)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            SecureField("密码", text: $password)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(submit)
            Toggle("存入钥匙串", isOn: $remember)
                .font(.callout)
            HStack {
                Button("取消", role: .cancel) { connection.providePassword(nil, save: false) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("连接", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(password.isEmpty)
            }
        }
        .onAppear { focused = true }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        connection.providePassword(password, save: remember)
    }
}

// MARK: - Model picker

#if os(iOS)
/// 中和 iOS TabView + NavigationStack + `.toolbar(.hidden, for: .tabBar)` 在返回再进、
/// 键盘收起或弹窗关闭后残留的幽灵底栏安全区（49–100pt 底部跳空），绝不干扰键盘安全区。
private struct TabBarInsetGuard: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> GuardController { GuardController() }
    func updateUIViewController(_ uiViewController: GuardController, context: Context) {
        uiViewController.reconcile()
    }

    final class GuardController: UIViewController {
        private var keyboardVisible = false
        private var observers: [NSObjectProtocol] = []

        override func viewDidLoad() {
            super.viewDidLoad()
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.keyboardVisible = true
                    self?.resetInset()
                }
            })
            observers.append(nc.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.keyboardVisible = false
                    DispatchQueue.main.async { self?.reconcile() }
                }
            })
        }

        deinit {
            for token in observers { NotificationCenter.default.removeObserver(token) }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            reconcile()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            reconcile()
        }

        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            reconcile()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            resetInset()
        }

        private func pushedHostController() -> UIViewController? {
            var cursor: UIViewController? = self
            while let parent = cursor?.parent {
                if parent is UINavigationController { return cursor }
                cursor = parent
            }
            return nil
        }

        private func resetInset() {
            guard let hostVC = pushedHostController() else { return }
            if abs(hostVC.additionalSafeAreaInsets.bottom) > 0.5 {
                hostVC.additionalSafeAreaInsets.bottom = 0
            }
        }

        func reconcile() {
            guard !keyboardVisible,
                  let hostVC = pushedHostController(),
                  hostVC.tabBarController != nil,
                  let window = hostVC.view.window else { return }
            let windowBottom = window.safeAreaInsets.bottom
            let rawBottom = hostVC.view.safeAreaInsets.bottom - hostVC.additionalSafeAreaInsets.bottom
            let excess = rawBottom - windowBottom
            // 仅抵消幽灵底栏高度（49–120pt），绝不触碰键盘或非预期超大 inset。
            let target: CGFloat = (excess > 1 && excess < 140) ? -excess : 0
            if abs(hostVC.additionalSafeAreaInsets.bottom - target) > 0.5 {
                hostVC.additionalSafeAreaInsets.bottom = target
            }
        }
    }
}
#endif
