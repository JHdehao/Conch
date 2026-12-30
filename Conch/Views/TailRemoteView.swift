import Foundation
import SwiftUI
import WebKit

/// 弹出全屏 TailRemote 时的目标包装。
struct TailRemoteTarget: Identifiable, Hashable {
    let id = UUID()
    let hostName: String
    let config: TailRemoteConfig
}

/// 单台主机的远程桌面配置（TailRemote + 可选 VNC 备用；独立持久化在 UserDefaults，不修改 Host.swift）。
struct TailRemoteConfig: Codable, Equatable, Hashable {
    /// 局域网直连地址（如 `http://192.168.1.10:7442`），在家优先走这条，延迟最低。
    var lanURL: String = ""
    /// Tailscale HTTPS 地址（如 `https://host.tail1234.ts.net:7443`），外网走系统 Tailscale VPN。
    var tailscaleURL: String = ""
    /// `--direct` 模式的访问 Token（自动拼到 `?token=`，留空则不附带）。
    var token: String = ""
    /// 备用 VNC 端口（如 `5900`），填了即可直接从 SSH 主机长按菜单打开 VNC，无需单独建 VNC 卡片。
    var vncPort: Int? = nil
    /// 备用 VNC 地址（留空默认复用该主机地址）。
    var vncHost: String? = nil

    var hasTailRemote: Bool {
        !lanURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !tailscaleURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasVNC: Bool {
        if let p = vncPort, (1...65535).contains(p) { return true }
        return false
    }

    var isConfigured: Bool {
        hasTailRemote || hasVNC
    }

    func normalizedURL(_ raw: String, includeToken: Bool = true) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard var comps = URLComponents(string: withScheme) else { return nil }
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if includeToken, !cleanToken.isEmpty {
            var items = comps.queryItems ?? []
            if !items.contains(where: { $0.name == "token" }) {
                items.append(URLQueryItem(name: "token", value: cleanToken))
                comps.queryItems = items
            }
        }
        return comps.url
    }

    var resolvedLANURL: URL? { normalizedURL(lanURL) }
    var resolvedTailscaleURL: URL? { normalizedURL(tailscaleURL) }
}

/// 按主机 ID 持久化 TailRemote 配置，支持从 SSH 一键探测远端 tailremote 端口、Token 与 Tailscale Serve HTTPS。
@MainActor
@Observable
final class TailRemoteStore {
    static let shared = TailRemoteStore()
    private static let storageKey = "tailremote.configs.v1"

    private(set) var configs: [UUID: TailRemoteConfig] = [:]

    private init() {
        load()
    }

    private static func tokenAccount(_ hostID: UUID) -> String {
        "tail-remote-token-\(hostID.uuidString)"
    }

    func config(for hostID: UUID) -> TailRemoteConfig? {
        guard let cfg = configs[hostID], cfg.isConfigured else { return nil }
        return cfg
    }

    func set(_ config: TailRemoteConfig?, for hostID: UUID) {
        let account = Self.tokenAccount(hostID)
        if let config, config.isConfigured {
            configs[hostID] = config
            if config.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Keychain.delete(account)
            } else {
                try? Keychain.set(config.token, for: account)
            }
        } else {
            configs.removeValue(forKey: hostID)
            Keychain.delete(account)
        }
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([String: TailRemoteConfig].self, from: data) else { return }
        var map: [UUID: TailRemoteConfig] = [:]
        var migrated = false
        var migrationFailed = false
        for (key, var config) in decoded where config.isConfigured {
            guard let id = UUID(uuidString: key) else { continue }
            let account = Self.tokenAccount(id)
            let legacyToken = config.token
            if let saved = Keychain.string(for: account), !saved.isEmpty {
                if !legacyToken.isEmpty { migrated = true }
                config.token = saved
            } else if !legacyToken.isEmpty {
                do {
                    try Keychain.set(legacyToken, for: account)
                    migrated = true
                } catch {
                    migrationFailed = true
                }
            }
            map[id] = config
        }
        configs = map
        // Rewrite storage without the legacy plaintext token once migration succeeded.
        if migrated && !migrationFailed { save() }
    }

    private func save() {
        let raw = Dictionary(uniqueKeysWithValues: configs.map { entry in
            var safe = entry.value
            safe.token = ""
            return (entry.key.uuidString, safe)
        })
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    /// 经 SSH 自动探测远端主机的 tailremote 进程端口、token、局域网 IP 及 Tailscale Serve HTTPS 地址。
    func detectViaSSH(for host: Host) async throws -> TailRemoteConfig {
        let script = #"""
        python3 - <<'PY'
        import json, re, subprocess
        port = 7442
        token = ""
        is_direct = False
        try:
            ps = subprocess.check_output(["ps", "-eo", "args"], text=True, stderr=subprocess.DEVNULL)
            for line in ps.splitlines():
                if "tailremote" in line and " up" in line:
                    if "--direct" in line:
                        is_direct = True
                    m_tok = re.search(r"--token(?:=|\s+)(\S+)", line)
                    if m_tok:
                        token = m_tok.group(1)
                    m_port = re.search(r"--port(?:=|\s+)(\d+)", line)
                    if m_port:
                        port = int(m_port.group(1))
                    break
        except Exception:
            pass
        lan_url = ""
        if is_direct:
            try:
                ips = subprocess.check_output(["hostname", "-I"], text=True, stderr=subprocess.DEVNULL).split()
                for ip in ips:
                    if ":" in ip or ip.startswith("127.") or ip.startswith("100.") or ip.startswith("172.17."):
                        continue
                    lan_url = f"http://{ip}:{port}"
                    break
            except Exception:
                pass
        ts_url = ""
        try:
            st = subprocess.check_output(["tailscale", "serve", "status"], text=True, stderr=subprocess.DEVNULL)
            cur = ""
            for line in st.splitlines():
                m_u = re.match(r"^(https://\S+)", line.strip())
                if m_u:
                    cur = m_u.group(1).rstrip("/")
                elif cur and f":{port}" in line and "proxy" in line:
                    ts_url = cur
                    break
        except Exception:
            pass
        print(json.dumps({"lanURL": lan_url, "tailscaleURL": ts_url, "token": token}))
        PY
        """#
        let output = try await AgentHub.shared.connection(for: host).capture(script, timeout: 12)
        guard let line = output.split(whereSeparator: \.isNewline).last,
              let data = String(line).data(using: .utf8),
              let cfg = try? JSONDecoder().decode(TailRemoteConfig.self, from: data) else {
            throw NSError(domain: "TailRemote", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "未检测到运行中的 tailremote 服务")])
        }
        return cfg
    }

    /// 优先探测局域网直连（0.7s 超时），不通自动回退到 Tailscale HTTPS。
    static func pickBestURL(for config: TailRemoteConfig) async -> (url: URL, routeLabel: String)? {
        let lan = config.resolvedLANURL
        let ts = config.resolvedTailscaleURL
        if let lan, let ts {
            if await isReachable(lan, timeout: 0.7) {
                return (lan, String(localized: "局域网直连"))
            }
            return (ts, "Tailscale")
        }
        if let lan { return (lan, String(localized: "局域网直连")) }
        if let ts { return (ts, "Tailscale") }
        return nil
    }

    private static func isReachable(_ url: URL, timeout: TimeInterval) async -> Bool {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        let conf = URLSessionConfiguration.ephemeral
        conf.timeoutIntervalForRequest = timeout
        conf.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: conf)
        defer { session.invalidateAndCancel() }
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse) != nil
        } catch {
            return false
        }
    }
}

/// 面向 WebRTC 低延迟远程桌面优化的全屏 WKWebView 容器。
#if os(iOS)
private struct TailRemoteWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#else
private struct TailRemoteWebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#endif

/// TailRemote 全屏远程桌面视图：自动择路（LAN 优先 / Tailscale 回退），
/// 开启硬件 WebRTC 内联播放与无回弹手势，仅在角落保留半透明极简控制胶囊。
struct TailRemoteView: View {
    let hostName: String
    let config: TailRemoteConfig
    let onClose: () -> Void

    @State private var webView: WKWebView = TailRemoteView.makeWebView()
    @State private var activeURL: URL?
    @State private var routeLabel = ""
    @State private var isProbing = true
    @State private var errorText: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TailRemoteWebView(webView: webView)
                .ignoresSafeArea(.all)

            if isProbing {
                VStack(spacing: 10) {
                    ProgressView()
                        .tint(.white)
                    Text("正在连接 \(hostName)…")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let errorText {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(.orange)
                    Text(errorText)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 10) {
                        Button("重试") { Task { await connect() } }
                            .buttonStyle(.borderedProminent)
                        Button("关闭", action: onClose)
                            .buttonStyle(.bordered)
                    }
                }
                .padding(20)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(24)
            }
        }
        .overlay(alignment: .topLeading) {
            floatingControls
                .padding(.top, 6)
                .padding(.leading, 10)
        }
        .task {
            await connect()
        }
        .onDisappear {
            webView.loadHTMLString("", baseURL: nil)
        }
        #if os(iOS)
        .statusBarHidden(true)
        #endif
    }

    private var floatingControls: some View {
        HStack(spacing: 2) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 34, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")

            Button {
                webView.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 34, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("刷新")

            if config.resolvedLANURL != nil, config.resolvedTailscaleURL != nil {
                Button {
                    toggleRoute()
                } label: {
                    Text(routeLabel.isEmpty ? "切换" : routeLabel)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .frame(height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换线路")
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.22), radius: 8, y: 3)
        .opacity(0.75)
    }

    private func connect() async {
        isProbing = true
        errorText = nil
        guard let picked = await TailRemoteStore.pickBestURL(for: config) else {
            isProbing = false
            errorText = String(localized: "未配置有效的 TailRemote 地址")
            return
        }
        activeURL = picked.url
        routeLabel = picked.routeLabel
        webView.load(URLRequest(url: picked.url))
        isProbing = false
    }

    private func toggleRoute() {
        guard let lan = config.resolvedLANURL, let ts = config.resolvedTailscaleURL else { return }
        if activeURL == lan {
            activeURL = ts
            routeLabel = "Tailscale"
            webView.load(URLRequest(url: ts))
        } else {
            activeURL = lan
            routeLabel = String(localized: "局域网直连")
            webView.load(URLRequest(url: lan))
        }
    }

    private static func makeWebView() -> WKWebView {
        let conf = WKWebViewConfiguration()
        conf.websiteDataStore = .default()
        #if os(iOS)
        conf.allowsInlineMediaPlayback = true
        conf.mediaTypesRequiringUserActionForPlayback = []
        #endif
        let wv = WKWebView(frame: .zero, configuration: conf)
        wv.allowsBackForwardNavigationGestures = false
        return wv
    }
}

/// 主机远程桌面配置弹窗：统一管理 TailRemote（支持 SSH 自动探测）与备用 VNC。
struct TailRemoteConfigSheet: View {
    @ObserveHotReload var hotReload
    let host: Host
    @Environment(\.dismiss) private var dismiss
    @State private var lanURL = ""
    @State private var tailscaleURL = ""
    @State private var token = ""
    @State private var vncPortText = ""
    @State private var vncHost = ""
    @State private var detecting = false
    @State private var detectMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if host.connectionProtocol.usesSSH {
                    Section {
                        Button {
                            Task { await autoDetect() }
                        } label: {
                            HStack(spacing: 8) {
                                if detecting {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "wand.and.stars")
                                }
                                Text(detecting ? "正在通过 SSH 探测…" : "从电脑自动探测")
                            }
                        }
                        .disabled(detecting)

                        if let detectMessage {
                            Text(detectMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("自动读取电脑上正在运行的 tailremote 端口、Token 与 Tailscale Serve HTTPS 地址。")
                    }
                    .conchCard()
                }

                Section("TailRemote（推荐）") {
                    TextField("Tailscale 地址（如 https://host.ts.net:7443）", text: $tailscaleURL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    TextField("局域网地址（--direct 模式可选）", text: $lanURL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    TextField("访问 Token（--direct 模式可选）", text: $token)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                }
                .conchCard()

                if host.connectionProtocol.usesSSH {
                    Section {
                        TextField("VNC 端口（如 5900，留空关闭）", text: $vncPortText)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                        TextField("VNC 地址（留空默认 \(host.hostname)）", text: $vncHost)
                            #if os(iOS)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                    } header: {
                        Text("VNC 备用桌面")
                    } footer: {
                        Text("配置后直接从主机卡片长按菜单打开 VNC，无需单独建一张 VNC 卡片。")
                    }
                    .conchCard()
                }

                if TailRemoteStore.shared.config(for: host.id) != nil {
                    Section {
                        Button("清除远程桌面配置", role: .destructive) {
                            TailRemoteStore.shared.set(nil, for: host.id)
                            dismiss()
                        }
                    }
                    .conchCard()
                }
            }
            .conchGroupedBackground()
            .navigationTitle("远程桌面")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let parsedPort = Int(vncPortText.trimmingCharacters(in: .whitespacesAndNewlines))
                        let validPort = parsedPort.flatMap { (1...65535).contains($0) ? $0 : nil }
                        let trimmedVNCHost = vncHost.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cfg = TailRemoteConfig(
                            lanURL: lanURL,
                            tailscaleURL: tailscaleURL,
                            token: token,
                            vncPort: validPort,
                            vncHost: trimmedVNCHost.isEmpty ? nil : trimmedVNCHost
                        )
                        TailRemoteStore.shared.set(cfg, for: host.id)
                        dismiss()
                    }
                }
            }
            .onAppear {
                if let existing = TailRemoteStore.shared.config(for: host.id) {
                    lanURL = existing.lanURL
                    tailscaleURL = existing.tailscaleURL
                    token = existing.token
                    if let p = existing.vncPort { vncPortText = "\(p)" }
                    vncHost = existing.vncHost ?? ""
                }
            }
        }
        .hotReloadable()
    }

    private func autoDetect() async {
        detecting = true
        detectMessage = nil
        defer { detecting = false }
        do {
            let detected = try await TailRemoteStore.shared.detectViaSSH(for: host)
            if !detected.lanURL.isEmpty { lanURL = detected.lanURL }
            if !detected.tailscaleURL.isEmpty { tailscaleURL = detected.tailscaleURL }
            if !detected.token.isEmpty { token = detected.token }
            if detected.isConfigured {
                detectMessage = String(localized: "探测成功，点击右上角「保存」生效。")
            } else {
                detectMessage = String(localized: "未发现运行中的 tailremote，请手动填写地址。")
            }
        } catch {
            detectMessage = error.localizedDescription
        }
    }
}
