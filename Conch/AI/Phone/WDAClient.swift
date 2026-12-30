import Foundation
#if os(iOS) && canImport(ConchWDA)
import ConchWDA
#endif

// MARK: - WebDriverAgent client

/// Minimal client for WebDriverAgent's HTTP API, reusing one session.
@MainActor
final class WebDriverAgent {
    private let base = URL(string: "http://127.0.0.1:8100")!
    private var sessionID: String?
    /// Cached detection of ConchRunner (`runner == "ConchRunner"`). Cleared on disconnect.
    var isConchRunner: Bool?

    func detectConchRunner() async -> Bool {
        if let cached = isConchRunner { return cached }
        let status = try? await get("/status") as? [String: Any]
        let detected = (status?["runner"] as? String) == "ConchRunner"
        isConchRunner = detected
        return detected
    }

    func get(_ path: String) async throws -> Any? {
        try await request("GET", path, nil, timeout: 20)
    }

    @discardableResult
    func post(_ path: String, _ body: [String: Any] = [:]) async throws -> Any? {
        try await request("POST", path, body, timeout: 20)
    }

    /// A request under the session, recreating the session once if WebDriverAgent forgot it.
    @discardableResult
    func session(_ method: String, _ path: String, _ body: [String: Any]? = nil, timeout: TimeInterval = 20) async throws -> Any? {
        for attempt in 0..<2 {
            let id = try await ensureSession()
            do {
                return try await request(method, "/session/\(id)\(path)", method == "GET" ? nil : body ?? [:], timeout: timeout)
            } catch let error as Failure where error.code == "invalid session id" && attempt == 0 {
                sessionID = nil
            }
        }
        throw PhoneToolbox.ToolError("WebDriverAgent 会话失效")
    }

    private func ensureSession() async throws -> String {
        if let sessionID { return sessionID }
        let capabilities: [String: Any] = ["capabilities": ["alwaysMatch": [
            "shouldWaitForQuiescence": false, "shouldTerminateApp": false, "waitForIdleTimeout": 0, "maxTypingFrequency": 30,
        ]]]
        let (value, top) = try await send("POST", "/session", capabilities, timeout: 30)
        guard let id = top["sessionId"] as? String ?? (value as? [String: Any])?["sessionId"] as? String else {
            throw PhoneToolbox.ToolError("WebDriverAgent 没有返回会话")
        }
        sessionID = id
        _ = try? await request("POST", "/session/\(id)/appium/settings", ["settings": ["waitForIdleTimeout": 0, "animationCoolOffTimeout": 0]], timeout: 10)
        return id
    }

    private func request(_ method: String, _ path: String, _ body: [String: Any]?, timeout: TimeInterval) async throws -> Any? {
        try await send(method, path, body, timeout: timeout).value
    }

    struct Failure: LocalizedError {
        let code: String
        let message: String
        var errorDescription: String? { "WebDriverAgent：\(code)：\(message.prefix(300))" }
    }

    private func send(_ method: String, _ path: String, _ body: [String: Any]?, timeout: TimeInterval) async throws -> (value: Any?, top: [String: Any]) {
        guard let url = URL(string: base.absoluteString + path) else { throw PhoneToolbox.ToolError("地址无效：\(path)") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where [.cannotConnectToHost, .networkConnectionLost, .timedOut, .notConnectedToInternet].contains(error.code) {
            sessionID = nil
            isConchRunner = nil
            throw PhoneToolbox.ToolError("连不上这台手机上的 WebDriverAgent（127.0.0.1:8100）：\(error.localizedDescription)。它可能没在运行（手机重启过、被系统回收，或按过音量键 + 侧边键），可以用 phone_start_wda 重新拉起。")
        }
        let top = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any] ?? [:]
        let value = top["value"]
        if let error = (value as? [String: Any])?["error"] as? String {
            throw Failure(code: error, message: (value as? [String: Any])?["message"] as? String ?? "")
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure(code: "HTTP \(http.statusCode)", message: String(decoding: data.prefix(300), as: UTF8.self))
        }
        return (value, top)
    }
}


// MARK: - Starting WebDriverAgent on the phone

/// Starts WebDriverAgent through the phone's own RemotePairing service (Rust, ConchWDA).
/// The session lives in Conch: WebDriverAgent stops when it ends or Conch is suspended.
@MainActor
enum WDALauncher {
    private static let folder = URL.applicationSupportDirectory.appending(path: "WebDriverAgent", directoryHint: .isDirectory)
    static var pairingURL: URL { folder.appending(path: "rppairing.plist") }
    private static var ddiFolder: URL { folder.appending(path: "DDI", directoryHint: .isDirectory) }
    private static let ddiFiles = ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"]

    static var isRunning: Bool { phase().code == 1 || phase().code == 2 }
    static var hasPairing: Bool { FileManager.default.fileExists(atPath: pairingURL.path) }
    /// When starting on demand last failed, and why: not retried on its own for a while,
    /// so a phone without WebDriverAgent doesn't keep launching in vain.
    private static var failedAt: Date?
    private static var failure = ""
    private static let retryAfter: TimeInterval = 600
    /// A session Conch started ends after this long without phone tools: the system's
    /// "Automation Running" banner stays up as long as it runs.
    private static let idleLimit: TimeInterval = 180   // 3 分钟，和 omarchy / oci 的 wda-keeper 一致（2026-10-12）
    private static var idleWatch: Task<Void, Never>?

    static func startOnDemand() async throws {
        guard hasPairing else {
            throw PhoneToolbox.ToolError("WebDriverAgent 没在运行，这台手机也还没设置手机操控（没有远程配对文件），所以不会自动启动。要用的话按 phone_start_wda 的说明设置一次。")
        }
        if let failedAt, Date.now.timeIntervalSince(failedAt) < retryAfter {
            throw PhoneToolbox.ToolError("WebDriverAgent 没在运行；\(max(1, Int(Date.now.timeIntervalSince(failedAt) / 60))) 分钟内自动启动失败过（\(failure)），先不自动重试。排除问题后可以用 phone_start_wda 手动启动。")
        }
        do {
            let message = try await start(.object([:]))
            guard await ready() else { throw PhoneToolbox.ToolError(message) }
        } catch {
            failedAt = .now
            failure = String(error.localizedDescription.prefix(200))
            throw PhoneToolbox.ToolError("WebDriverAgent 没在运行，自动启动失败：\(error.localizedDescription)")
        }
    }

    private static func watchIdle() {
        #if os(iOS) && canImport(ConchWDA)
        idleWatch?.cancel()
        idleWatch = Task { @MainActor in
            while !Task.isCancelled, isRunning {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    break
                }
                if Date.now.timeIntervalSince(PhoneToolbox.lastUse) > idleLimit {
                    conch_wda_stop()
                    WDABridge.stop()
                    return
                }
            }
            if !Task.isCancelled { WDABridge.stop() }   // ended some other way
        }
        #endif
    }
    static var lastMessage: String? {
        let (code, message) = phase()
        return code == 0 || message.isEmpty ? nil : message
    }

    private static func phase() -> (code: Int32, message: String) {
        #if os(iOS) && canImport(ConchWDA)
        var buffer = [CChar](repeating: 0, count: 1024)
        let code = conch_wda_status(&buffer, buffer.count)
        return (code, String(cString: buffer))
        #else
        return (0, "")
        #endif
    }

    static func start(_ input: JSONValue) async throws -> String {
        #if os(iOS) && canImport(ConchWDA)
        let defaults = UserDefaults.standard
        if let path = input["pairing_file"]?.string {
            let source = try SharedFolder.resolve(path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: pairingURL)
            try FileManager.default.copyItem(at: source, to: pairingURL)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: pairingURL.path)
        }
        guard FileManager.default.fileExists(atPath: pairingURL.path) else {
            throw PhoneToolbox.ToolError("还没有远程配对文件。它要在电脑上用 USB 生成一次（idevice 的 remotepairing_lockdown pair），传到共享文件夹后把路径填进 pairing_file。")
        }
        if let source = input["ddi"]?.string { try await importDDI(source) }
        let ddi = ddiFiles.allSatisfy { FileManager.default.fileExists(atPath: ddiFolder.appending(path: $0).path) } ? ddiFolder.path : ""
        if let name = input["pairing_name"]?.string { defaults.set(name, forKey: "wda.pairingName") }
        if let bundle = input["bundle_id"]?.string { defaults.set(bundle, forKey: "wda.bundleID") }
        let name = defaults.string(forKey: "wda.pairingName") ?? "conch-omarchy"
        let bundle = defaults.string(forKey: "wda.bundleID") ?? ""
        if await ready() { return "WebDriverAgent 已经在运行。" }
        let addresses = input["address"]?.string.map { [$0] } ?? candidateAddresses()
        guard conch_wda_start(addresses.joined(separator: ","), pairingURL.path, name, bundle, ddi) == 0 else {
            return "已经在启动中，稍等再用 phone_status 查看。"
        }
        // Mounting the disk image (upload + Apple's signing) adds up to a minute.
        for _ in 0..<90 {
            try await Task.sleep(for: .seconds(1))
            let (code, message) = phase()
            if code == 3 {
                let hint = message.contains("10.8.0.1") ? "\n10.8.0.1 不通：确认小火箭开着，Conch 回环节点（WireGuard，10.8.0.0/24 → 127.0.0.1:51821）和对应规则生效。手机连自己的 Wi-Fi / Tailscale 地址会被系统当成本机连接拒绝，必须经这个回环。" : ""
                let ddiHint = message.contains("磁盘镜像") && ddi.isEmpty ? "\n还没导入开发者磁盘镜像：用 ddi 参数导入一次（Xcode 个性化镜像的三个文件），以后重启后 Conch 会自己挂载。" : ""
                throw PhoneToolbox.ToolError("启动失败：\(message)\(hint)\(ddiHint)")
            }
            if code == 2, await ready() {
                failedAt = nil
                WDABridge.start(pairing: pairingURL)
                watchIdle()
                return "WebDriverAgent 已启动（\(message)），可以用 phone_ 工具操作了。它跟着 Conch 的连接走，3 分钟不用会自动关掉，下次操作时再自动启动。"
            }
        }
        return "90 秒内还没就绪（\(phase().message)），稍后用 phone_status 再看。"
        #else
        throw PhoneToolbox.ToolError("只能在 iPhone 上用")
        #endif
    }

    /// Copies Xcode's personalized developer disk image from an https prefix or a shared
    /// folder directory; all three files are fetched before any replaces the cached copy.
    private static func importDDI(_ source: String) async throws {
        var fetched: [(String, URL)] = []
        for name in ddiFiles {
            let lowered = source.lowercased()
            if lowered.hasPrefix("http://") {
                throw PhoneToolbox.ToolError("ddi 地址必须是 https 网址，不接受明文 http：\(source)")
            }
            if lowered.hasPrefix("https://") {
                let raw = source.hasSuffix("/") ? source + name : source + "/" + name
                guard let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host() != nil else {
                    throw PhoneToolbox.ToolError("ddi 地址无效：\(source)")
                }
                let (file, response) = try await URLSession.shared.download(from: url)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else { throw PhoneToolbox.ToolError("下载 \(name) 失败（HTTP \(status)）") }
                fetched.append((name, file))
            } else {
                let file = try SharedFolder.resolve(source).appending(path: name)
                guard FileManager.default.fileExists(atPath: file.path) else { throw PhoneToolbox.ToolError("\(source) 里没有 \(name)") }
                fetched.append((name, file))
            }
        }
        try FileManager.default.createDirectory(at: ddiFolder, withIntermediateDirectories: true)
        for (name, file) in fetched {
            let target = ddiFolder.appending(path: name)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.copyItem(at: file, to: target)
        }
    }

    static func ready() async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8100/status")!, timeoutInterval: 2)
        request.httpMethod = "GET"
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return false }
        return String(decoding: data, as: UTF8.self).contains("\"ready\" : true") || String(decoding: data, as: UTF8.self).contains("\"ready\":true")
    }

    /// Where the phone's own RemotePairing service might answer. Only loopback VPN
    /// addresses work: 10.8.0.1 (looped back by Conch's own em_proxy), else 10.7.0.1
    /// while SideStore's is up. The phone's own addresses are delivered locally and refused.
    private static func candidateAddresses() -> [String] {
        var tailscale: [String] = [], wifi: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return ["10.8.0.1", "10.7.0.1"] }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = pointer.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host), name = String(cString: pointer.pointee.ifa_name)
            let octets = ip.split(separator: ".").compactMap { Int($0) }
            if octets.count == 4, octets[0] == 100, (64...127).contains(octets[1]) { tailscale.append(ip) }
            else if name == "en0" { wifi.append(ip) }
        }
        return ["10.8.0.1", "10.7.0.1"] + tailscale + wifi
    }
}
