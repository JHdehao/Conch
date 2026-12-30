import QuickLook
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct AssistantView: View {
    @ObserveHotReload var hotReload  // 热重载：换入新代码后重算 body（HotReload.swift）
    @Bindable var assistant: Assistant
    var embedded = false
    @Query(sort: \Host.name) private var hosts: [Host]
    @State private var attachError: String?
    @State private var showingSetup = false
    /// Bumped after saving settings; configuration lives outside SwiftUI's view of state.
    @State private var configVersion = 0
    @State private var showingHistory = false
    @State private var showingModelPicker = false
    @State private var showingMemory = false
    @State private var visibleTailCount = 16
    @AppStorage(AssistantPermissionMode.key) private var permissionMode = AssistantPermissionMode.ask
    @FocusState private var inputFocused: Bool
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    #endif

    private let suggestions = [
        String(localized: "建一个带 4 个螺栓孔的不锈钢法兰盘 3D 模型"),
        String(localized: "帮我添加一台服务器"),
        String(localized: "看看共享文件夹里收到了哪些文件，按类型整理一下"),
        String(localized: "让 Claude Code 看看我项目里最近的改动"),
        String(localized: "查一下 Tailscale 最新版本更新了什么"),
        String(localized: "明早 8 点提醒我检查服务器备份"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            transcript
            if let request = assistant.consentRequest {
                ConsentCard(request: request) { granted in
                    if let returned = assistant.resolveConsent(granted) {
                        assistant.draft = [returned.text, assistant.draft].filter { !$0.isEmpty }.joined(separator: "\n")
                        assistant.draftAttachments = returned.attachments + assistant.draftAttachments.filter { new in
                            !returned.attachments.contains { $0.id == new.id }
                        }
                        inputFocused = true
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let questions = assistant.pendingQuestions {
                QuestionsCard(questions: questions) { answer in
                    if case .answers(let answers) = answer { assistant.answerQuestions(answers) } else { assistant.answerQuestions(nil) }
                }
                .decisionCardStyle()
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let request = assistant.pendingConfirmation {
                ConfirmationCard(request: request) { assistant.resolveConfirmation($0) }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if assistant.isConfigured {
                inputBar
            }
        }
        .id(configVersion)
        .animation(.snappy(duration: 0.25), value: assistant.pendingConfirmation?.id)
        .animation(.snappy(duration: 0.25), value: assistant.pendingQuestions?.map(\.id))
        .animation(.snappy(duration: 0.25), value: assistant.consentRequest)
        .conchCanvas()
        .sheet(isPresented: $showingSetup) {
            NavigationStack {
                ScrollView {
                    AISetupView {
                        showingSetup = false
                        configVersion += 1
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .navigationTitle("AI 服务设置")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") {
                            showingSetup = false
                            configVersion += 1
                        }
                    }
                }
            }
            #if os(macOS)
            .frame(width: 480, height: 600)
            #endif
        }
        .sheet(isPresented: $showingHistory) {
            ChatHistoryView(assistant: assistant) { showingHistory = false }
        }
        .sheet(isPresented: $showingModelPicker) {
            AssistantModelPicker(assistant: assistant)
        }
        .sheet(isPresented: $showingMemory) {
            NavigationStack {
                MemoryView().closeButton()
            }
            #if os(macOS)
            .frame(width: 480, height: 520)
            #endif
        }
        .hotReloadable()
    }

    private var header: some View {
        HStack(spacing: 10) {
            // Left: history drawer trigger (clean, thumb-friendly)
            Button {
                inputFocused = false
                showingHistory = true
            } label: {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(assistant.savedChats.isEmpty ? .tertiary : .primary)
            .disabled(assistant.savedChats.isEmpty)
            .help("历史会话")

            Spacer(minLength: 4)

            // Center: model / gateway switcher pill (protagonist control)
            Button {
                inputFocused = false
                if assistant.isConfigured {
                    showingModelPicker = true
                } else {
                    showingSetup = true
                }
            } label: {
                HStack(spacing: 5) {
                    ConchLogo(size: 18)
                    Text(assistant.isConfigured
                         ? (AIProfiles.active?.displayName ?? String(localized: "Conch"))
                         : String(localized: "连接 AI 服务"))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            // Right: new chat + overflow menu (permission mode, memory, service setup)
            HStack(spacing: 2) {
                if !assistant.items.isEmpty {
                    Button {
                        inputFocused = false
                        assistant.clear()
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 16, weight: .medium))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("新对话")
                }

                Menu {
                    Section("权限模式") {
                        Picker("权限模式", selection: $permissionMode) {
                            ForEach(AssistantPermissionMode.allCases) { mode in
                                Label(mode.label, systemImage: mode.symbol).tag(mode)
                            }
                        }
                    }
                    Section {
                        Button { showingSetup = true } label: {
                            Label("AI 服务设置", systemImage: "slider.horizontal.3")
                        }
                        Button { showingMemory = true } label: {
                            Label("助手记忆", systemImage: "brain")
                        }
                    }
                } label: {
                    Image(systemName: permissionMode == .bypass ? "exclamationmark.shield.fill" : "ellipsis.circle")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(permissionMode == .bypass ? Color.red : Color.primary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("更多选项")

                #if os(iOS)
                if !embedded {
                    Button("完成") { dismiss() }
                        .buttonStyle(.borderless)
                        .padding(.leading, 4)
                }
                #endif
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var transcript: some View {
        AssistantTranscriptView(
            assistant: assistant,
            visibleTailCount: $visibleTailCount,
            emptyState: emptyState
        )
    }

    private var emptyState: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 28)
            VStack(spacing: 10) {
                ConchLogo(size: 56)
                Text("有什么可以帮你？")
                    .font(.title2.weight(.semibold))
                Text(assistant.isConfigured
                     ? String(localized: "文件整理 · 3D 建模 · 服务器运维 · 手机操控")
                     : String(localized: "先连接一个大模型 API，即可开始对话"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)

            if !assistant.isConfigured {
                Button {
                    showingSetup = true
                } label: {
                    Label("连接 AI 服务", systemImage: "sparkles")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: 240)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button {
                            assistant.send(suggestion)
                        } label: {
                            HStack {
                                Text(suggestion)
                                    .font(.callout)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 8)
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 4)
    }

    /// Commands matching what's typed after "/", until the first space.
    private var commandSuggestions: [AgentSlashCommand] {
        guard assistant.draft.hasPrefix("/"), !assistant.draft.contains(" "), !assistant.draft.contains("\n") else { return [] }
        let query = assistant.draft.dropFirst().lowercased()
        let all = AssistantCommands.all
        if query.isEmpty { return all }
        return all.filter { $0.name.hasPrefix(query) } + all.filter { !$0.name.hasPrefix(query) && $0.name.contains(query) }
    }

    /// An @ being typed at the end of the draft, with what follows it.
    private var mention: (start: String.Index, query: String)? {
        guard let at = assistant.draft.lastIndex(of: "@") else { return nil }
        if at != assistant.draft.startIndex, !assistant.draft[assistant.draft.index(before: at)].isWhitespace { return nil }
        let query = assistant.draft[assistant.draft.index(after: at)...]
        guard !query.contains(where: \.isWhitespace) else { return nil }
        return (at, String(query))
    }

    /// Saved servers matching the @ query: name first, then address.
    private var serverSuggestions: [Host] {
        guard let query = mention?.query.lowercased() else { return [] }
        guard !query.isEmpty else { return Array(hosts.prefix(8)) }
        let byName = hosts.filter { $0.displayName.lowercased().hasPrefix(query) }
        let others = hosts.filter { host in
            !byName.contains(host) && [host.displayName, host.hostname, host.group].contains { $0.lowercased().contains(query) }
        }
        return Array((byName + others).prefix(8))
    }

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !serverSuggestions.isEmpty, let mention {
                ServerSuggestions(hosts: serverSuggestions) { host in
                    // Names with spaces wouldn't survive as one @ token; the address always does.
                    let name = host.displayName.contains(where: \.isWhitespace) ? host.hostname : host.displayName
                    assistant.draft.replaceSubrange(mention.start..., with: "@" + name + " ")
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                Divider().padding(.top, 4)
            }
            if !commandSuggestions.isEmpty {
                CommandSuggestions(commands: commandSuggestions) { command in
                    if command.takesArguments {
                        assistant.draft = "/\(command.name) "
                    } else {
                        assistant.draft = ""
                        run(command.name, arguments: "")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                Divider().padding(.top, 4)
            }
            inputRow
        }
    }

    private var canSend: Bool {
        !assistant.draft.trimmingCharacters(in: .whitespaces).isEmpty || !assistant.draftAttachments.isEmpty
    }

    private var inputRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(assistant.queued) { message in
                QueuedMessageRow(message: message, isInterrupting: assistant.isInterrupting,
                                 insertNow: assistant.isWorking ? { assistant.insertNow() } : nil) {
                    // Back into the input box, to edit or drop.
                    guard let taken = assistant.unqueue(message.id) else { return }
                    assistant.draft = [taken.text, assistant.draft].filter { !$0.isEmpty }.joined(separator: "\n")
                    assistant.draftAttachments = taken.attachments + assistant.draftAttachments
                    inputFocused = true
                }
            }
            if !assistant.draftAttachments.isEmpty {
                PendingAttachments(attachments: $assistant.draftAttachments)
                    .padding(.leading, 2)
            }
            if let attachError {
                Label(attachError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .onTapGesture { self.attachError = nil }
            }
            HStack(alignment: .bottom, spacing: 8) {
                AttachButton(attachments: $assistant.draftAttachments, error: $attachError, size: 22)
                    .padding(.bottom, 6)
                TextField("让 Conch 帮你做点什么…，/ 命令，@ 服务器", text: $assistant.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .focused($inputFocused)
                    .onSubmit(submit)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                ContextRing(
                    used: assistant.contextUsage?.used ?? 0,
                    limit: assistant.contextUsage?.limit ?? 0,
                    liveMetrics: assistant.liveMetrics,
                    assistantTelemetry: assistant.currentTelemetry
                )
                    .padding(.bottom, 1)
                DictationButton(text: $assistant.draft, size: 20)
                    .padding(.bottom, 3)
                if assistant.isWorking {
                    Button { assistant.stop() } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 26))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("停止")
                }
                // While it works, sending queues the message for after the current step.
                if !assistant.isWorking || canSend {
                    Button(action: submit) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 26))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(canSend ? Color.accentColor : Color.secondary)
                    .disabled(!canSend)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help(assistant.isWorking ? String(localized: "这一步做完就交给助手") : String(localized: "发送"))
                }
            }
        }
        .padding(12)
        .acceptsAttachmentDrops($assistant.draftAttachments, failure: $attachError)
        .animation(.snappy(duration: 0.2), value: assistant.draftAttachments)
        .animation(.snappy(duration: 0.2), value: assistant.queued)
        .onAppear {
            #if os(macOS)
            inputFocused = true
            #else
            if !embedded { inputFocused = true }
            #endif
        }
        .onChange(of: assistant.unsentQueue) { takeUnsent() }
        .onChange(of: assistant.incomingAttachments, initial: true) { takeIncoming() }
        .onChange(of: assistant.incomingError, initial: true) { takeIncoming() }
    }

    /// Files opened in Conch from another app land in the input box, ready for a question.
    private func takeIncoming() {
        guard !assistant.incomingAttachments.isEmpty || assistant.incomingError != nil else { return }
        assistant.draftAttachments += assistant.incomingAttachments.filter { new in !assistant.draftAttachments.contains { $0.id == new.id } }
        if let error = assistant.incomingError { attachError = error }
        assistant.incomingAttachments = []
        assistant.incomingError = nil
        inputFocused = true
    }

    /// Messages queued while it worked, but stopped before they went in: back to the input box.
    private func takeUnsent() {
        let unsent = assistant.unsentQueue
        guard !unsent.isEmpty else { return }
        assistant.unsentQueue = []
        assistant.draft = (unsent.map(\.text) + [assistant.draft]).filter { !$0.isEmpty }.joined(separator: "\n")
        assistant.draftAttachments = unsent.flatMap(\.attachments) + assistant.draftAttachments
    }

    private func submit() {
        guard canSend else { return }
        let text = assistant.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = assistant.draftAttachments
        assistant.draft = ""
        if files.isEmpty, text.hasPrefix("/") {
            let parts = text.dropFirst().split(separator: " ", maxSplits: 1)
            let name = parts.first.map(String.init)?.lowercased() ?? ""
            if AssistantCommands.all.contains(where: { $0.name == name }) {
                run(name, arguments: parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : "")
                return
            }
        }
        assistant.draftAttachments = []
        attachError = nil
        assistant.send(text, attachments: files)
        // Return submits and would drop focus; stay ready for the next message.
        inputFocused = true
    }

    /// Commands act on the app directly; nothing is sent to the model.
    private func run(_ name: String, arguments: String) {
        switch name {
        case "new", "clear":
            assistant.clear()
        case "history":
            showingHistory = true
        case "model":
            if arguments.isEmpty { showingModelPicker = true } else { assistant.useModel(arguments) }
        case "ask":
            permissionMode = .ask
        case "auto":
            permissionMode = .auto
        case "bypass":
            permissionMode = .bypass
        case "memory":
            showingMemory = true
        case "settings":
            showingSetup = true
        case "copy":
            guard let reply = assistant.lastReply else { return }
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(reply, forType: .string)
            #else
            UIPasteboard.general.string = reply
            #endif
        case "status":
            let config = AIConfiguration.load()
            assistant.note([
                String(localized: "服务：\(config.map { "\($0.name)（\($0.provider.label)）" } ?? String(localized: "未设置"))"),
                String(localized: "模型：\(config?.model ?? "—")"),
                String(localized: "权限模式：\(permissionMode.label)"),
                String(localized: "记忆：\(MemoryStore.shared.entries.count) 条"),
                String(localized: "快速联网：\(WebLookup.isEnabled ? String(localized: "开") : String(localized: "关"))"),
                Self.tailscaleStatus,
            ].joined(separator: "\n"))
        default:
            break
        }
    }
}

private struct ChatHistoryView: View {
    let assistant: Assistant
    let dismiss: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(assistant.savedChats) { chat in
                        Button {
                            assistant.open(chat)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(chat.title).lineLimit(2)
                                    Text(chat.updatedAt, format: .relative(presentation: .named))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if chat.id == assistant.chatID {
                                    Text("当前").font(.caption).foregroundStyle(.tint)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("删除", role: .destructive) { assistant.deleteChat(chat) }
                        }
                    }
                    .onDelete { offsets in
                        offsets.map { assistant.savedChats[$0] }.forEach(assistant.deleteChat)
                    }
                }
                .conchCard()
            }
            .conchGroupedBackground()
            .overlay {
                if assistant.savedChats.isEmpty {
                    ContentUnavailableView("没有历史会话", systemImage: "clock", description: Text("和助手的对话会自动保存在这里。"))
                }
            }
            .navigationTitle("历史会话")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成", action: dismiss) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 440)
        #endif
    }
}

private struct ChatRow: View {
    let item: ChatItem

    var body: some View {
        switch item.kind {
        case .user:
            VStack(alignment: .trailing, spacing: 6) {
                if let attachments = item.attachments, !attachments.isEmpty {
                    AttachmentGallery(attachments: attachments)
                        .padding(.leading, 40)
                }
                if !item.text.isEmpty {
                    HStack {
                        Spacer(minLength: 40)
                        SelectableText(plain: item.text, lineSpacing: 0)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(AgentMedia.segments(item.text).enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .text(let body):
                        MarkdownText(text: body)
                    case .model3D(let model):
                        if let path = model.remotePath {
                            InlineModel3DCard(fileURL: URL(fileURLWithPath: path))
                        }
                    case .image(let image):
                        if let path = image.remotePath {
                            HandedFileRow(url: URL(fileURLWithPath: path))
                        }
                    case .video(let video):
                        if let path = video.remotePath {
                            HandedFileRow(url: URL(fileURLWithPath: path))
                        }
                    case .audio(let audio):
                        if let path = audio.remotePath {
                            HandedFileRow(url: URL(fileURLWithPath: path))
                        }
                    case .html(let htmlFile):
                        if let path = htmlFile.remotePath {
                            InlineHTMLCard(fileURL: URL(fileURLWithPath: path))
                        }
                    case .document(let doc):
                        if let path = doc.remotePath {
                            InlineDocumentCard(fileURL: URL(fileURLWithPath: path))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .activity(let done, let failed):
            HStack(spacing: 6) {
                if !done {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(failed ? Color.orange : Color.green)
                }
                Text(item.text)
                    .lineLimit(2)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.5), in: Capsule())
        case .notice:
            Label(item.text, systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .file:
            if InlineModel3DCard.is3DFile(item.fileURL) {
                InlineModel3DCard(fileURL: item.fileURL)
            } else if InlineHTMLCard.isHTMLFile(item.fileURL) {
                InlineHTMLCard(fileURL: item.fileURL)
            } else if InlineDocumentCard.isDocumentFile(item.fileURL) {
                InlineDocumentCard(fileURL: item.fileURL)
            } else {
                HandedFileRow(url: item.fileURL)
            }
        case .thinking(let done):
            ThinkingRow(item: item, done: done)
        }
    }

}

/// The model's thinking, like Claude Code's and Codex's: the text shows as it streams
/// in, then folds into one line ("Thought for 12 s ›") that opens to all of it.
private struct ThinkingRow: View {
    let item: ChatItem
    let done: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard done else { return }
                withAnimation(.easeOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain")
                        .font(.system(size: 12))
                    Text(title)
                        .modifier(Shimmer(active: !done))
                    if done { Chevron(expanded: expanded) }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !done {
                // The latest lines, kept in view as more arrive; older ones fade out at the top.
                Text(verbatim: String(item.text.suffix(2000)))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, maxHeight: 180, alignment: .bottomLeading)
                    .clipped()
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.15)],
                                         startPoint: .top, endPoint: .bottom))
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Capsule().fill(.quaternary).frame(width: 2) }
            } else if expanded {
                Text(verbatim: item.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Capsule().fill(.quaternary).frame(width: 2) }
            }
        }
    }

    private var title: String {
        if !done { return String(localized: "思考中…") }
        if let seconds = item.seconds { return String(localized: "已思考 \(max(1, Int(seconds.rounded()))) 秒") }
        return String(localized: "思考过程")
    }
}

/// A message sent while the assistant works, waiting for the current step to finish.
private struct QueuedMessageRow: View {
    let message: QueuedMessage
    let isInterrupting: Bool
    /// Abandons the current step so this goes in now; nil when nothing is running.
    let insertNow: (() -> Void)?
    let takeBack: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "clock")
                .foregroundStyle(.tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(message.text.isEmpty ? message.attachments.map(\.name).joined(separator: "、") : message.text)
                    .lineLimit(3)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let insertNow, !isInterrupting {
                Button(action: insertNow) {
                    Label("立即插入", systemImage: "bolt.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .help("打断正在做的这一步，马上把这条消息交给助手")
            }
            Button(action: takeBack) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("撤回到输入框")
        }
        .font(.callout)
        .padding(10)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var status: String {
        if isInterrupting { return String(localized: "正在打断当前这一步…") }
        let base = String(localized: "这一步做完就交给助手")
        return message.attachments.isEmpty || message.text.isEmpty ? base : base + " · " + String(localized: "\(message.attachments.count) 个附件")
    }
}

/// A file the assistant handed over: tap to preview, share to save or send it on.
private struct HandedFileRow: View {
    let url: URL
    @State private var preview: URL?

    private var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    private var size: String {
        guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// "共享文件夹 › 收到的文件" for a file there, so the user knows where to find it in Files.
    private var folder: String? {
        guard SharedFolder.contains(url) else { return nil }
        let parent = (SharedFolder.relativePath(of: url) as NSString).deletingLastPathComponent
        return ([String(localized: "共享文件夹")] + parent.split(separator: "/").map(String.init)).joined(separator: " › ")
    }

    private var symbol: String {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .spreadsheet) || ["csv", "tsv"].contains(url.pathExtension.lowercased()) { return "tablecells" }
        if type.conforms(to: .audiovisualContent) { return "play.rectangle" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .script) { return "chevron.left.forwardslash.chevron.right" }
        return "doc.text"
    }

    var body: some View {
        HStack(spacing: 10) {
            Button { if exists { preview = url } } label: {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.title3)
                        .foregroundStyle(.tint)
                        .frame(width: 32, height: 32)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(exists ? [size, folder].compactMap { $0 }.joined(separator: " · ") : String(localized: "文件已删除"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if exists {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.borderless)
                .help("分享或存储")
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .frame(maxWidth: 360, alignment: .leading)
        .conchQuickLook($preview)
    }
}

private struct ThinkingIndicator: View {
    @State private var phase = false

    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3) { index in
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 6, height: 6)
                    .opacity(phase ? 1 : 0.3)
                    .animation(.easeInOut(duration: 0.6).repeatForever().delay(Double(index) * 0.2), value: phase)
            }
        }
        .onAppear { phase = true }
        .accessibilityLabel("正在思考")
    }
}

private struct ConfirmationCard: View {
    let request: ConfirmationRequest
    let respond: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(request.title, systemImage: request.isDestructive ? "exclamationmark.triangle.fill" : "hand.raised.fill")
                .font(.headline)
                .foregroundStyle(request.isDestructive ? Color.red : Color.primary)
            if !request.detail.isEmpty {
                Text(request.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let code = request.code {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                }
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            HStack {
                Button("拒绝") { respond(false) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(request.isDestructive ? String(localized: "确认执行") : String(localized: "允许")) { respond(true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(request.isDestructive ? .red : .accentColor)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
        }
    }
}

/// Asks before the first message goes to an AI service: what is sent, and to whom.
private struct ConsentCard: View {
    let request: ConsentRequest
    let respond: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("发送给 \(request.service)？", systemImage: "hand.raised.fill")
                .font(.headline)
            Text("Conch 助手会把你的消息发给 \(request.host) 来生成回复。为了完成你交代的事，它还可能读取并发送：")
                .font(.callout)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Self.items, id: \.self) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("·")
                        Text(item)
                    }
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            Text(WebLookup.isEnabled
                 ? String(localized: "Conch 本身不收集这些数据，它们只发给上面提到的服务，按各自的隐私政策处理。可以随时在 AI 服务设置里撤回，或关掉快速联网。")
                 : String(localized: "Conch 本身不收集这些数据，它们只发给这个服务，按它的隐私政策处理。可以随时在 AI 服务设置里撤回。"))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("不同意") { respond(false) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("同意并发送") { respond(true) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        // Wrap every line in full; the chat above gives up the space instead.
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
        }
    }

    private static var items: [String] {
        var items = [
            String(localized: "你附上的照片和文件"),
            String(localized: "终端屏幕上的内容和命令的输出"),
            String(localized: "和你的请求有关的日历、提醒事项、通讯录条目"),
            String(localized: "当前位置、剪贴板、设备状态"),
            String(localized: "助手记住的关于你的事"),
        ]
        if WebLookup.isEnabled {
            items.append(String(localized: "它查资料时的搜索词和要读的网址，会发给 \(WebLookup.services)"))
        }
        return items
    }
}

/// The assistant's own /commands.
enum AssistantCommands {
    static let all: [AgentSlashCommand] = [
        // Used most, so first.
        AgentSlashCommand(name: "model", description: String(localized: "切换服务配置或模型"), action: .local),
        AgentSlashCommand(name: "new", description: String(localized: "开始新对话"), action: .local),
        AgentSlashCommand(name: "clear", description: String(localized: "开始新对话（同 /new）"), action: .local),
        AgentSlashCommand(name: "history", description: String(localized: "打开历史会话"), action: .local),
        AgentSlashCommand(name: "ask", description: String(localized: "权限模式改为询问：每次操作前都问"), action: .local),
        AgentSlashCommand(name: "auto", description: String(localized: "权限模式改为自动：只有危险操作才问"), action: .local),
        AgentSlashCommand(name: "bypass", description: String(localized: "权限模式改为绕过：什么都不问"), action: .local),
        AgentSlashCommand(name: "memory", description: String(localized: "查看和管理助手记住的事"), action: .local),
        AgentSlashCommand(name: "copy", description: String(localized: "拷贝最后一条回复"), action: .local),
        AgentSlashCommand(name: "status", description: String(localized: "查看服务、模型、权限模式"), action: .local),
        AgentSlashCommand(name: "settings", description: String(localized: "打开 AI 服务设置"), action: .local),
    ]
}

/// /model: the models the configured service offers, recent ones, or any name.
private struct AssistantModelPicker: View {
    let assistant: Assistant
    @Environment(\.dismiss) private var dismiss
    @State private var models: [String] = []
    @State private var loading = true
    @State private var failed = false
    @State private var custom = ""
    @State private var query = ""

    private let config = AIConfiguration.load()
    private let profiles = AIProfiles.all
    private let activeProfile = AIProfiles.active
    private var current: String { config?.model ?? "" }
    private var recents: [String] {
        (activeProfile?.recentModels ?? []).filter { $0 != current }
    }
    private var filtered: [String] {
        query.isEmpty ? models : models.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            List {
                if profiles.count > 1, query.isEmpty {
                    Section("服务配置") {
                        ForEach(profiles) { profileRow($0) }
                    }
                    .conchCard()
                }
                if !current.isEmpty {
                    Section("当前") { row(current) }
                    .conchCard()
                }
                if !recents.isEmpty, query.isEmpty {
                    Section("最近用过") {
                        ForEach(recents, id: \.self) { row($0) }
                    }
                    .conchCard()
                }
                Section {
                    if loading {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在读取可用的模型…").foregroundStyle(.secondary)
                        }
                    } else if failed {
                        Text("这个服务没有提供模型列表，可以在下面直接填模型名。").foregroundStyle(.secondary)
                    }
                    ForEach(filtered.filter { $0 != current }, id: \.self) { row($0) }
                } header: {
                    Text(config.map { String(localized: "\($0.name) 的模型") } ?? String(localized: "模型"))
                }
                .conchCard()
                Section("其他模型") {
                    HStack {
                        TextField("模型名称", text: $custom)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .onSubmit { pick(custom) }
                        Button("使用") { pick(custom) }
                            .disabled(custom.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .conchCard()
            }
            .conchGroupedBackground()
            .searchable(text: $query)
            .navigationTitle("选择模型")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .task {
                guard let config else { loading = false; failed = true; return }
                do {
                    models = try await config.listModels().sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                } catch {
                    failed = true
                }
                loading = false
            }
        }
        #if os(macOS)
        .frame(width: 420, height: 540)
        #endif
    }

    private func row(_ name: String) -> some View {
        Button { pick(name) } label: {
            HStack {
                Text(name).font(.body.monospaced())
                Spacer()
                if name == current {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func profileRow(_ profile: AIProfile) -> some View {
        Button {
            if profile.id != activeProfile?.id { assistant.useProfile(profile) }
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: profile.displayName)
                    Text(verbatim: profile.effectiveModel.isEmpty ? profile.provider.label : profile.effectiveModel)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if profile.id == activeProfile?.id {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func pick(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        if name != current { assistant.useModel(name) }
        dismiss()
    }
}

extension AssistantView {
    /// One line for /status.
    @MainActor
    static var tailscaleStatus: String {
        let tailscale = Tailscale.shared
        guard tailscale.isEnabled else { return String(localized: "Tailscale：未开启") }
        return switch tailscale.phase {
        case .running: String(localized: "Tailscale：已连接（\(tailscale.selfAddresses.first ?? "")，\(tailscale.peers.filter(\.online).count)/\(tailscale.peers.count) 台设备在线）")
        case .needsLogin: String(localized: "Tailscale：需要登录")
        case .starting: String(localized: "Tailscale：正在启动")
        case .failed(let message): String(localized: "Tailscale：出错了：\(message)")
        case .off: String(localized: "Tailscale：未运行")
        }
    }
}

/// Saved servers for an @ mention in the assistant's input.
private struct ServerSuggestions: View {
    let hosts: [Host]
    let pick: (Host) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(hosts) { host in
                    Button { pick(host) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "server.rack")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .frame(width: 18)
                            Text(verbatim: host.displayName)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            Text(verbatim: "\(host.username)@\(host.hostname)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 6)
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxHeight: 220)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// 隔离助手聊天流：避免输入框编辑 `assistant.draft` 或附件时触发整条聊天流重绘，
/// 同时保留精确非懒加载 `VStack` + 尾部窗口，确保底部锚定绝不跳空。
private struct AssistantTranscriptView<EmptyState: View>: View {
    let assistant: Assistant
    @Binding var visibleTailCount: Int
    let emptyState: EmptyState

    private struct TranscriptTail: Equatable {
        var count: Int
        var last: ChatItem?
        var working: Bool
    }

    var body: some View {
        let allItems = assistant.items
        let visibleItems = allItems.count <= visibleTailCount ? allItems : Array(allItems.suffix(visibleTailCount))
        let hiddenCount = allItems.count - visibleItems.count
        ChatScrollView(
            tail: TranscriptTail(count: allItems.count, last: allItems.last, working: assistant.isWorking),
            identity: assistant.chatID,
            busy: assistant.isWorking
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if hiddenCount > 0 {
                    Button {
                        visibleTailCount += 24
                    } label: {
                        Label("显示更早的 \(hiddenCount) 条记录", systemImage: "clock.arrow.circlepath")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
                if allItems.isEmpty {
                    emptyState
                }
                ForEach(visibleItems) { item in
                    ChatRow(item: item).id(item.id)
                }
                if assistant.isWorking, !assistant.isStreaming, assistant.pendingConfirmation == nil, assistant.pendingQuestions == nil {
                    ThinkingIndicator().id("thinking")
                }
            }
            .padding(14)
        }
        .onChange(of: assistant.chatID) { visibleTailCount = 16 }
        .scrollDismissesKeyboard(.interactively)
    }
}
