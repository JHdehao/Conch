import Foundation

enum AIProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case anthropic
    case openAICompatible

    var id: String { rawValue }

    var label: String {
        switch self {
        case .anthropic: "Claude（Anthropic）"
        case .openAICompatible: String(localized: "OpenAI 兼容接口")
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .anthropic: "https://api.anthropic.com"
        case .openAICompatible: "https://api.openai.com/v1"
        }
    }

    var defaultModel: String {
        switch self {
        case .anthropic: "claude-opus-5"
        case .openAICompatible: ""
        }
    }

    var keyAccount: String { "ai-api-key-\(rawValue)" }
}

/// The single configuration of versions before profiles; read once to migrate it, and
/// still written on export so older versions can import.
enum AIKey {
    static let provider = "ai.provider"
    static let baseURL = "ai.baseURL"
    static let model = "ai.model"
    static let wireAPI = "ai.wireAPI"
}

/// One saved AI service: provider, address, model and its own key. Several can be
/// kept and switched between without retyping anything.
struct AIProfile: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name = ""
    var provider = AIProvider.anthropic {
        didSet { unsupportedProviderRaw = nil }
    }
    /// Empty: the provider's default.
    var baseURL = ""
    var model = ""
    var wireAPI = WireAPI.auto {
        didSet { unsupportedWireAPIRaw = nil }
    }
    /// Models used with this profile lately, newest first (for /model).
    var recentModels: [String] = []
    /// 来自新版本的未知 provider / wireAPI 原始值；非空时该配置视为不可用，绝不回退到 Anthropic 发出请求。
    private var unsupportedProviderRaw: String?
    private var unsupportedWireAPIRaw: String?

    var isUnsupported: Bool { unsupportedProviderRaw != nil || unsupportedWireAPIRaw != nil }

    init(provider: AIProvider = .anthropic) {
        self.provider = provider
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, provider, baseURL, model, wireAPI, recentModels
    }

    /// Missing fields take their defaults, so profiles saved or shared by another version still load.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        if let raw = try container.decodeIfPresent(String.self, forKey: .provider) {
            if let value = AIProvider(rawValue: raw) {
                provider = value
            } else {
                provider = .anthropic
                unsupportedProviderRaw = raw
            }
        } else {
            provider = .anthropic
        }
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        model = try container.decodeIfPresent(String.self, forKey: .model) ?? ""
        if let raw = try container.decodeIfPresent(String.self, forKey: .wireAPI) {
            if let value = WireAPI(rawValue: raw) {
                wireAPI = value
            } else {
                wireAPI = .auto
                unsupportedWireAPIRaw = raw
            }
        } else {
            wireAPI = .auto
        }
        recentModels = try container.decodeIfPresent([String].self, forKey: .recentModels) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(unsupportedProviderRaw ?? provider.rawValue, forKey: .provider)
        try container.encode(baseURL, forKey: .baseURL)
        try container.encode(model, forKey: .model)
        try container.encode(unsupportedWireAPIRaw ?? wireAPI.rawValue, forKey: .wireAPI)
        try container.encode(recentModels, forKey: .recentModels)
    }

    var keyAccount: String { "ai-profile-key-\(id.uuidString)" }

    var effectiveBaseURL: String { baseURL.isEmpty ? provider.defaultBaseURL : baseURL }
    var effectiveModel: String { model.isEmpty ? provider.defaultModel : model }

    /// The name, or one made from the provider and address when none was given.
    var displayName: String {
        if !name.isEmpty { return name }
        if provider == .anthropic, baseURL.isEmpty || effectiveBaseURL.contains("anthropic.com") { return "Claude" }
        return URL(string: effectiveBaseURL)?.host ?? provider.label
    }
}

/// The saved profiles (UserDefaults, keys in the Keychain) and which one is in use.
enum AIProfiles {
    static let listKey = "ai.profiles"
    static let activeKey = "ai.activeProfile"

    static var all: [AIProfile] {
        get {
            let defaults = UserDefaults.standard
            if let data = defaults.data(forKey: listKey) {
                return (try? JSONDecoder().decode([AIProfile].self, from: data)) ?? []
            }
            // First launch with profiles: the old single configuration becomes the first ones.
            let migrated = migrateLegacy()
            store(migrated)
            if let first = migrated.first { activeID = first.id }
            return migrated
        }
        set { store(newValue) }
    }

    private static func store(_ profiles: [AIProfile]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(profiles), forKey: listKey)
    }

    static var activeID: UUID? {
        get { UserDefaults.standard.string(forKey: activeKey).flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: activeKey) }
    }

    /// The profile in use: the chosen one, or the first if that's gone.
    static var active: AIProfile? {
        let profiles = all
        return profiles.first { $0.id == activeID } ?? profiles.first
    }

    /// Adds the profile, or replaces the saved one with the same id.
    static func save(_ profile: AIProfile) {
        var profiles = all
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        all = profiles
    }

    static func delete(_ id: UUID) {
        all.removeAll { $0.id == id }
        Keychain.delete("ai-profile-key-\(id.uuidString)")
        if activeID == id { activeID = all.first?.id }
    }

    /// Profiles for an old-style configuration: the selected provider with its address
    /// and model, plus the other provider if a key was saved for it.
    static func legacyProfiles(provider: String?, baseURL: String?, model: String?, wireAPI: String?,
                               keys: [String: String]) -> [(AIProfile, key: String)] {
        // 旧配置里未知的 provider 不能静默当成 Anthropic（否则自定义地址/密钥会发错服务）。
        let selected: AIProvider?
        if let provider, !provider.isEmpty {
            selected = AIProvider(rawValue: provider)
        } else {
            selected = .anthropic
        }
        let ordered: [AIProvider]
        if let selected {
            ordered = [selected] + AIProvider.allCases.filter { $0 != selected }
        } else {
            ordered = AIProvider.allCases
        }
        return ordered.compactMap { provider in
            guard let key = keys[provider.keyAccount], !key.isEmpty else { return nil }
            var profile = AIProfile(provider: provider)
            if provider == selected {
                profile.baseURL = baseURL ?? ""
                profile.model = model ?? ""
                if let raw = wireAPI, !raw.isEmpty, let parsed = WireAPI(rawValue: raw) {
                    profile.wireAPI = parsed
                }
            }
            return (profile, key)
        }
    }

    private static func migrateLegacy() -> [AIProfile] {
        let defaults = UserDefaults.standard
        var keys: [String: String] = [:]
        for provider in AIProvider.allCases {
            if let key = Keychain.string(for: provider.keyAccount) { keys[provider.keyAccount] = key }
        }
        let legacy = legacyProfiles(provider: defaults.string(forKey: AIKey.provider), baseURL: defaults.string(forKey: AIKey.baseURL),
                                    model: defaults.string(forKey: AIKey.model), wireAPI: defaults.string(forKey: AIKey.wireAPI), keys: keys)
        // The old keys stay where they were, in case this version is rolled back.
        return legacy.enumerated().map { index, entry in
            var profile = entry.0
            if index == 0 { profile.recentModels = defaults.stringArray(forKey: "ai.recentModels") ?? [] }
            try? Keychain.set(entry.key, for: profile.keyAccount)
            return profile
        }
    }
}

/// Which request format an OpenAI-style service speaks. OpenAI's newer models
/// only take the Responses API; most other services still use Chat Completions.
enum WireAPI: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case chatCompletions
    case responses

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: String(localized: "自动")
        case .chatCompletions: "Chat Completions"
        case .responses: "Responses"
        }
    }
}

/// The current AI settings, read from UserDefaults and the Keychain.
struct AIConfiguration: Sendable {
    var provider: AIProvider
    var baseURL: String
    var model: String
    var apiKey: String
    var wireAPI: WireAPI = .auto
    /// The profile's name, for showing which service is in use.
    var name = ""

    /// The profile in use, if it has a key and a model.
    static func load() -> AIConfiguration? {
        AIProfiles.active.flatMap(AIConfiguration.init(profile:))
    }

    init(provider: AIProvider, baseURL: String, model: String, apiKey: String, wireAPI: WireAPI = .auto) {
        self.provider = provider
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
        self.wireAPI = wireAPI
    }

    init?(profile: AIProfile) {
        guard !profile.isUnsupported else { return nil }
        guard let apiKey = Keychain.string(for: profile.keyAccount), !apiKey.isEmpty, !profile.effectiveModel.isEmpty else { return nil }
        self.init(provider: profile.provider, baseURL: profile.effectiveBaseURL, model: profile.effectiveModel, apiKey: apiKey, wireAPI: profile.wireAPI)
        name = profile.displayName
    }

    private var host: String { URL(string: baseURL)?.host?.lowercased() ?? "" }

    /// Where requests go, e.g. "api.anthropic.com".
    var serviceHost: String { host.isEmpty ? baseURL : host }

    /// OpenCode Go routes each model family to one endpoint and wants a session
    /// header on every request (https://opencode.ai/docs/go/).
    var isOpenCode: Bool { host == "opencode.ai" || host.hasSuffix(".opencode.ai") }

    enum Endpoint: Equatable {
        case anthropicMessages
        case chatCompletions
        case responses
    }

    var endpoint: Endpoint {
        if provider == .anthropic { return .anthropicMessages }
        switch wireAPI {
        case .chatCompletions: return .chatCompletions
        case .responses: return .responses
        case .auto: break
        }
        let model = model.lowercased()
        if isOpenCode {
            if ["gpt-", "grok-", "muse-"].contains(where: model.hasPrefix) { return .responses }
            if ["minimax-", "qwen3"].contains(where: model.hasPrefix) { return .anthropicMessages }
            return .chatCompletions
        }
        if host == "api.openai.com" { return .responses }
        return .chatCompletions
    }

    /// Base URL in the form the Anthropic backend expects (it appends /v1/messages).
    var anthropicBaseURL: String {
        var base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        if provider != .anthropic, base.hasSuffix("/v1") { base = String(base.dropLast(3)) }
        return base
    }
}

extension AIConfiguration {
    /// The service's model ids: GET /v1/models on Anthropic, /models on OpenAI-style APIs.
    func listModels() async throws -> [String] {
        try await modelListing().compactMap { $0["id"]?.string }
    }

    /// Context window sizes the listing reports, by model id. Services name the field
    /// differently (OpenRouter context_length, Anthropic max_input_tokens, vLLM
    /// max_model_len…); many, OpenAI's included, don't report one at all.
    func contextWindows() async throws -> [String: Int] {
        let keys = ["context_length", "context_window", "max_context_length", "max_input_tokens", "max_model_len", "input_token_limit"]
        var windows: [String: Int] = [:]
        for model in try await modelListing() {
            guard let id = model["id"]?.string else { continue }
            let window = keys.lazy.compactMap({ model[$0]?.int }).first
                ?? model["limit"]?["context"]?.int
                ?? model["top_provider"]?["context_length"]?.int
                ?? model["architecture"]?["context_length"]?.int
            guard let window, window > 0 else { continue }
            windows[id] = window
        }
        return windows
    }

    func modelListing() async throws -> [JSONValue] {
        let url: URL?
        var headers = commonHeaders(self, session: UUID().uuidString)
        switch provider {
        case .anthropic:
            url = URL(string: anthropicBaseURL + "/v1/models?limit=100")
            headers["x-api-key"] = apiKey
            headers["anthropic-version"] = "2023-06-01"
        case .openAICompatible:
            url = URL(string: (baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL) + "/models")
            headers["Authorization"] = "Bearer \(apiKey)"
        }
        guard let url else { throw LLMError.badResponse }
        var request = URLRequest(url: url, timeoutInterval: 15)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let json = try? JSONValue.parse(data),
              let list = json["data"]?.array
        else { throw LLMError.badResponse }
        return list
    }
}

/// Builds the backend for the configured service and endpoint.
func makeBackend(_ config: AIConfiguration) -> LLMBackend {
    switch config.endpoint {
    case .anthropicMessages: AnthropicBackend(config: config)
    case .chatCompletions: OpenAICompatibleBackend(config: config)
    case .responses: OpenAIResponsesBackend(config: config)
    }
}

/// Headers every request carries: an app user agent, and OpenCode's per-conversation session id.
func commonHeaders(_ config: AIConfiguration, session: String) -> [String: String] {
    var headers = ["User-Agent": "Conch/\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")"]
    if config.isOpenCode { headers["x-opencode-session"] = session }
    return headers
}

