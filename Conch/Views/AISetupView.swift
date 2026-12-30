import SwiftUI

/// Saved AI services (profiles): provider, key, address and model each. Also shown
/// inline in the chat until one is filled in.
struct AISetupView: View {
    var onDone: () -> Void = {}
    @AppStorage(WebLookup.key) private var fastLookup = true
    @State private var profiles: [AIProfile] = []
    /// The profile being edited: the one in use, or a new one not saved yet.
    @State private var draft = AIProfile()
    @State private var apiKey = ""
    @State private var hasSavedKey = false
    @State private var testResult: String?
    @State private var saveError: String?
    @State private var testing = false
    @State private var confirmingDelete = false
    /// The saved service the user already agreed to send data to, if any.
    @State private var consented: AIConfiguration?

    private var isSaved: Bool { profiles.contains { $0.id == draft.id } }
    private var provider: AIProvider { draft.provider }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("连接 AI 服务")
                    .font(.title3.weight(.semibold))
                Text("助手需要一个大模型 API。Key 只保存在本机钥匙串里。你和助手的对话、以及你让它读取的终端内容，会发送给所选的 AI 服务。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if !profiles.isEmpty {
                field(String(localized: "配置")) {
                    HStack {
                        Picker(selection: selection) {
                            ForEach(profiles) { Text(verbatim: $0.displayName).tag($0.id) }
                            if !isSaved { Text("新配置（未保存）").tag(draft.id) }
                        } label: {
                            Text("配置")
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        Spacer()
                        Button(action: newProfile) {
                            Label("新建配置", systemImage: "plus")
                        }
                        .buttonStyle(.borderless)
                        .disabled(!isSaved)
                    }
                }
                Text("可以保存多套服务（比如云端 Claude 和自己电脑上的本地模型），在这里或聊天里输入 /model 随时切换，各自的 Key 和模型互不影响。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            field(String(localized: "名称")) {
                TextField(namePlaceholder, text: $draft.name)
            }

            Picker("服务商", selection: providerSelection) {
                ForEach(AIProvider.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            field("API Key") {
                SecureField(hasSavedKey ? String(localized: "已保存（留空则不修改）") : (provider == .anthropic ? "sk-ant-…" : "sk-…"), text: $apiKey)
            }
            field(String(localized: "接口地址")) {
                TextField(provider.defaultBaseURL, text: $draft.baseURL)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
            }
            field(String(localized: "模型")) {
                TextField(provider == .anthropic ? provider.defaultModel : String(localized: "例如 deepseek-v4.1-flash、qwen-max、gpt-5"), text: $draft.model)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.asciiCapable)
                    #endif
            }
            if provider == .openAICompatible {
                field(String(localized: "接口类型")) {
                    Picker("接口类型", selection: $draft.wireAPI) {
                        ForEach(WireAPI.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                Text("支持 OpenAI 的 Responses 和 Chat Completions 两种接口（需要支持工具调用），比如 OpenAI、OpenCode Go、DeepSeek、通义千问、Kimi、本地 Ollama。接口地址填到 /v1 为止。“自动”会按服务和模型选择：\(endpointHint)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("快速联网", isOn: $fastLookup)
                    .onChange(of: fastLookup) { refreshConsent() }
                Text(fastLookup
                     ? String(localized: "助手查资料时直接联网搜索和读网页，几秒就有结果。搜索词和网址会发给 \(WebLookup.services)。")
                     : String(localized: "关闭后，助手用内置浏览器查资料，慢一些，但搜索词和网址不经过第三方。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if fastLookup { WebLookupKeysView() }
            }

            MCPServersEntry()

            if let consented {
                HStack(alignment: .firstTextBaseline) {
                    Label(fastLookup ? String(localized: "已同意向 \(consented.serviceHost) 发送对话数据（含快速联网）") : String(localized: "已同意向 \(consented.serviceHost) 发送对话数据"), systemImage: "checkmark.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("撤回同意") {
                        AIConsent.revoke(consented)
                        self.consented = nil
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }

            HStack {
                if let saveError {
                    Text(saveError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                } else if let testResult {
                    Text(testResult)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                Spacer()
                if isSaved {
                    Button("删除", role: .destructive) { confirmingDelete = true }
                        .buttonStyle(.borderless)
                        .confirmationDialog("删除配置“\(draft.displayName)”？", isPresented: $confirmingDelete, titleVisibility: .visible) {
                            Button("删除", role: .destructive, action: deleteProfile)
                        } message: {
                            Text("这套服务的地址、模型和 API Key 都会从本机删除。")
                        }
                }
                Button {
                    if save() { Task { await test() } }
                } label: {
                    if testing { ProgressView().controlSize(.small) } else { Text("保存并测试") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(testing || (!hasSavedKey && apiKey.isEmpty) || (provider == .openAICompatible && draft.model.isEmpty))
            }
            .padding(.bottom, 32)
        }
        .textFieldStyle(.roundedBorder)
        .padding(16)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("收起键盘") {
                    #if os(iOS)
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    #endif
                }
            }
        }
        .onAppear {
            profiles = AIProfiles.all
            draft = AIProfiles.active ?? AIProfile()
            loadKey()
        }
        // Edits to a saved profile apply at once, as single settings used to; a new one waits for "save".
        .onChange(of: draft) {
            guard isSaved, profiles.first(where: { $0.id == draft.id }) != draft else { return }
            AIProfiles.save(draft)
            profiles = AIProfiles.all
        }
    }

    /// Picking a saved profile switches to it.
    private var selection: Binding<UUID> {
        Binding {
            draft.id
        } set: { id in
            guard let profile = profiles.first(where: { $0.id == id }) else { return }
            draft = profile
            AIProfiles.activeID = id
            loadKey()
        }
    }

    /// Another provider starts from its own defaults rather than the last one's address and model.
    private var providerSelection: Binding<AIProvider> {
        Binding {
            draft.provider
        } set: { provider in
            guard provider != draft.provider else { return }
            draft.provider = provider
            draft.baseURL = ""
            draft.model = ""
            draft.wireAPI = .auto
        }
    }

    private var namePlaceholder: String {
        var unnamed = draft
        unnamed.name = ""
        return unnamed.displayName
    }

    private func newProfile() {
        draft = AIProfile()
        loadKey()
    }

    private func deleteProfile() {
        AIProfiles.delete(draft.id)
        profiles = AIProfiles.all
        draft = AIProfiles.active ?? AIProfile()
        loadKey()
    }

    /// What "auto" will pick for the current address and model.
    private var endpointHint: String {
        let config = AIConfiguration(provider: provider, baseURL: draft.effectiveBaseURL, model: draft.model, apiKey: "", wireAPI: draft.wireAPI)
        let name = switch config.endpoint {
        case .anthropicMessages: "Anthropic Messages"
        case .chatCompletions: "Chat Completions"
        case .responses: "Responses"
        }
        return String(localized: "当前会用 \(name)") + (config.isOpenCode ? String(localized: "（OpenCode Go，自动附带会话标识）。") : "。")
    }

    private func field(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            content()
        }
    }

    private func loadKey() {
        apiKey = ""
        hasSavedKey = Keychain.data(for: draft.keyAccount) != nil
        testResult = nil
        saveError = nil
        refreshConsent()
    }

    /// 只刷新同意状态，不清空用户正在编辑的 Key 与测试结果。
    private func refreshConsent() {
        consented = AIConfiguration(profile: draft).flatMap { AIConsent.isGranted($0) ? $0 : nil }
    }

    /// Saves the profile (with its key, if one was typed) and switches to it.
    private func save() -> Bool {
        saveError = nil
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            do {
                try Keychain.set(trimmed, for: draft.keyAccount)
            } catch {
                saveError = "保存 API Key 失败：\(error.localizedDescription)"
                testResult = nil
                return false
            }
            apiKey = ""
            hasSavedKey = true
        }
        AIProfiles.save(draft)
        AIProfiles.activeID = draft.id
        profiles = AIProfiles.all
        return true
    }

    private func test() async {
        guard let config = AIConfiguration(profile: draft) else {
            testResult = String(localized: "请填写 API Key 和模型。")
            return
        }
        testing = true
        defer { testing = false }
        let backend = makeBackend(config)
        backend.appendUser(String(localized: "回复“OK”两个字母即可。"))
        do {
            _ = try await backend.send(system: String(localized: "你是连通性测试。"), tools: [])
            testResult = String(localized: "✅ 连接成功（\(config.model)）")
            try? await Task.sleep(for: .seconds(0.8))
            onDone()
        } catch {
            testResult = "❌ \(error.localizedDescription)"
        }
    }
}
