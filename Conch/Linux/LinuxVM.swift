import Foundation
import os
#if os(iOS) && canImport(KernariumLoader)
import KernariumLoader
import Metal
import UIKit
#endif

private let log = Logger(subsystem: "com.tj.conch", category: "linux")

/// Conch's built-in Linux: a real arm64 Linux 6.18.60 kernel (User-Mode Linux via
/// Kernarium) running Debian 13 (`debian-13-conch.erofs`) beneath a persistent sparse
/// `overlay.ext4` disk in `Library/Linux/`.
///
/// The serial console (`ttyS0`) drives Conch's native terminal tabs, the Metal
/// display view drives graphical output (`LinuxDisplaySheet`), and the assistant
/// executes out-of-band commands over Virtio vsock port 7070 (`conch-guestd`) so
/// it never disturbs the interactive shell.
@MainActor
@Observable
final class LinuxVM {
    static let shared = LinuxVM()

    enum Phase: Equatable {
        case notInstalled
        case installing
        case stopped
        case booting
        case running
        case failed(String)
    }

    private(set) var phase: Phase

    /// Console traffic; usable from any thread.
    nonisolated static let console = ConsoleRelay()
    nonisolated static let guestSharedPath = "/shared"
    nonisolated static let guestPort: UInt32 = 7070
    /// 外置分发的默认基础镜像地址：包里不带 rootfs，首次启动从这里下载。
    nonisolated static let defaultRootfsURL = URL(
        string: "https://jhai.cc.cd/WeZVnP3eqVx5Ja1D0ZpVLDl--AC3iie-/debian-13-conch.erofs")
    nonisolated static let sshPort: UInt16 = 2222
    nonisolated static let guestSSHPort: UInt32 = 22
    nonisolated static let defaultOverlayGiB = 8

    #if os(iOS) && canImport(KernariumLoader)
    @ObservationIgnored lazy var displayView: LinuxMetalView = {
        let view = LinuxMetalView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 720),
            device: MTLCreateSystemDefaultDevice()
        )
        view.drawableSize = CGSize(width: 780, height: 1440)
        return view
    }()
    #endif

    @ObservationIgnored private var runtimeLoaded = false
    @ObservationIgnored private var guestThreadRunning = false
    @ObservationIgnored private var startTask: Task<Void, Error>?
    @ObservationIgnored private var startTaskID = UUID()
    @ObservationIgnored private var stopRequested = false
    /// 基础镜像下载进度（0…1），未在下载时为 nil。
    private(set) var downloadProgress: Double?
    #if os(iOS) && canImport(KernariumLoader)
    @ObservationIgnored private var sshForwarder: LinuxSSHForwarder?
    #endif
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastHostManifest: [String: FileStamp] = [:]
    @ObservationIgnored private var lastGuestManifest: [String: FileStamp] = [:]
    @ObservationIgnored private let syncLock = NSLock()

    /// Guest CPU & RAM chosen for the current/next boot.
    private(set) var memoryMB: Int
    private(set) var vCPUCount: Int

    private enum DefaultsKey {
        static let vCPUCount = "linux.vCPUCount"
        static let memoryMB = "linux.memoryMB"
        static let overlayGiB = "linux.overlayGiB"
        static let bundledStamp = "linux.bundledRootfsStamp"
    }

    private init() {
        #if os(iOS) && canImport(KernariumLoader)
        let maxVCPU = Self.maximumVCPUCount()
        let savedVCPU = UserDefaults.standard.object(forKey: DefaultsKey.vCPUCount) as? Int
        let cpus = min(max(savedVCPU ?? min(2, maxVCPU), 1), maxVCPU)
        vCPUCount = cpus

        let savedRAM = UserDefaults.standard.object(forKey: DefaultsKey.memoryMB) as? Int
        let fallbackRAM = Self.defaultMemoryMB(forVCPUs: cpus)
        if let savedRAM, kernarium_runtime_loader_guest_memory_admitted(UInt32(clamping: savedRAM)) != 0 {
            memoryMB = min(savedRAM, Self.maximumMemoryMB(forVCPUs: cpus))
        } else {
            memoryMB = fallbackRAM
        }
        #else
        vCPUCount = 2
        memoryMB = 1536
        #endif

        phase = Self.existingRootfsURL() != nil ? .stopped : .notInstalled
        observeLifecycle()
    }

    // MARK: Capabilities & Settings

    nonisolated static var isSupported: Bool {
        #if os(iOS) && canImport(KernariumLoader)
        true
        #else
        false
        #endif
    }

    nonisolated static var isLowMemoryHost: Bool {
        ProcessInfo.processInfo.physicalMemory <= 4_800_000_000
    }

    nonisolated static func maximumVCPUCount() -> Int {
        #if os(iOS) && canImport(KernariumLoader)
        let physical = UInt32(max(ProcessInfo.processInfo.processorCount, 1))
        return max(Int(kernarium_runtime_loader_application_vcpu_limit(physical)), 1)
        #else
        return 1
        #endif
    }

    nonisolated static func defaultMemoryMB(forVCPUs cpus: Int) -> Int {
        #if os(iOS) && canImport(KernariumLoader)
        let launch = kernarium_runtime_loader_launch_memory_set()
        let def = Int(kernarium_runtime_loader_default_guest_memory_mib(UInt32(max(cpus, 1)), launch))
        let cap = isLowMemoryHost ? min(1024, maximumMemoryMB(forVCPUs: cpus)) : maximumMemoryMB(forVCPUs: cpus)
        return min(max(def, 512), cap)
        #else
        return 1536
        #endif
    }

    nonisolated static func maximumMemoryMB(forVCPUs cpus: Int) -> Int {
        #if os(iOS) && canImport(KernariumLoader)
        let maxSet = kernarium_runtime_loader_maximum_memory_set()
        let raw = max(Int(kernarium_runtime_loader_maximum_guest_memory_mib(UInt32(max(cpus, 1)), maxSet)), 512)
        return isLowMemoryHost ? min(raw, 1024) : raw
        #else
        return 2048
        #endif
    }

    func setVCPUCount(_ count: Int) {
        let clamped = min(max(count, 1), Self.maximumVCPUCount())
        vCPUCount = clamped
        UserDefaults.standard.set(clamped, forKey: DefaultsKey.vCPUCount)
        let ceiling = Self.maximumMemoryMB(forVCPUs: clamped)
        if memoryMB > ceiling {
            setMemoryMB(ceiling)
        }
    }

    func setMemoryMB(_ mb: Int) {
        let maxMB = Self.maximumMemoryMB(forVCPUs: vCPUCount)
        let clamped = min(max(mb, 512), maxMB)
        let stepped = 512 + ((clamped - 512) / 64) * 64
        memoryMB = stepped
        UserDefaults.standard.set(stepped, forKey: DefaultsKey.memoryMB)
    }

    // MARK: Locations

    nonisolated static var baseDirectory: URL {
        URL.libraryDirectory.appending(path: "Linux", directoryHint: .isDirectory)
    }

    nonisolated static var erofsRootfsURL: URL { baseDirectory.appending(path: "rootfs.erofs") }
    nonisolated static var ext4RootfsURL: URL { baseDirectory.appending(path: "rootfs.ext4") }
    nonisolated static var overlayURL: URL { baseDirectory.appending(path: "overlay.ext4") }

    nonisolated static func existingRootfsURL() -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: erofsRootfsURL.path) { return erofsRootfsURL }
        if fm.fileExists(atPath: ext4RootfsURL.path) { return ext4RootfsURL }
        return nil
    }

    var isRunning: Bool { phase == .running }

    var hasBundledRootfs: Bool {
        Bundle.main.url(forResource: "linux-rootfs", withExtension: "erofs") != nil
    }

    nonisolated static func diskUsage() -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: baseDirectory,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }

    // MARK: Lifecycle

    private func observeLifecycle() {
        #if os(iOS) && canImport(KernariumLoader)
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.guestThreadRunning else { return }
                    DispatchQueue.global(qos: .userInitiated).async {
                        _ = kernarium_runtime_loader_sync(nil)
                    }
                }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.guestThreadRunning else { return }
                    _ = kernarium_runtime_loader_set_gpu_hold(2)
                    _ = kernarium_runtime_loader_set_background_throttle(1)
                    DispatchQueue.global(qos: .userInitiated).async {
                        _ = kernarium_runtime_loader_sync(nil)
                    }
                }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.guestThreadRunning else { return }
                    _ = kernarium_runtime_loader_set_background_throttle(0)
                    _ = kernarium_runtime_loader_set_gpu_hold(0)
                    Task { [weak self] in
                        _ = try? await self?.run(Self.clockLine(), timeout: 5)
                    }
                }
            },
            center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.guestThreadRunning else { return }
                    _ = kernarium_runtime_loader_sync(nil)
                }
            },
        ]
        #endif
    }

    func start() async throws {
        #if os(iOS) && canImport(KernariumLoader)
        if phase == .running { return }
        let task: Task<Void, Error>
        if let startTask, !startTask.isCancelled {
            task = startTask
        } else {
            let id = UUID()
            startTaskID = id
            let newTask = Task { [weak self] in
                defer {
                    if let self, self.startTaskID == id { self.startTask = nil }
                }
                try await self?.boot()
            }
            startTask = newTask
            task = newTask
        }
        try await Self.wait(for: task)
        #else
        throw LinuxError(String(localized: "仅 iOS 设备支持内置 Linux"))
        #endif
    }

    nonisolated private static func wait(for task: Task<Void, Error>) async throws {
        let gate = ResumeGate()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
                Task { gate.resume(await task.result) }
            }
        } onCancel: {
            gate.resume(.failure(CancellationError()))
        }
    }

    #if os(iOS) && canImport(KernariumLoader)
    private func boot() async throws {
        do {
            stopRequested = false
            try Task.checkCancellation()
            try ensureBaseDirectory()

            if Self.existingRootfsURL() == nil || shouldRefreshBundledRootfs() {
                phase = .installing
                try await Task.detached { try Self.installBundledRootfs() }.value
                try Task.checkCancellation()
            }
            if Self.existingRootfsURL() == nil, let url = Self.defaultRootfsURL {
                try await downloadRootfs(from: url, abortBoot: false)
                try Task.checkCancellation()
            }
            guard let rootfsURL = Self.existingRootfsURL() else {
                throw LinuxError(String(localized: "缺少 Linux 系统镜像（请在设置 › Linux 中导入 .erofs 镜像）"))
            }
            let overlayURL = try await Task.detached { try Self.ensureOverlayDisk() }.value
            try Task.checkCancellation()

            if !runtimeLoaded {
                guard kernarium_runtime_loader_select(UInt32(KERNARIUM_RUNTIME_GUEST_LINUX)) == 0 else {
                    throw LinuxError(String(localized: "加载 Linux 运行时框架失败（KRuntime_6_18_4K.framework）"))
                }
                runtimeLoaded = true
            }

            if guestThreadRunning {
                // Previous shutdown is still draining.
                for _ in 0..<50 where guestThreadRunning {
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard !guestThreadRunning else {
                    throw LinuxError(String(localized: "Linux 正在关闭中，请稍候再试"))
                }
            }

            try Task.checkCancellation()
            phase = .booting
            Self.console.attach()
            kernarium_runtime_loader_set_console_output_handler { data in
                Self.console.received(data)
            }

            let view = displayView
            let drawable = view.drawableSize
            let width = UInt32(min(max(Int(drawable.width), 360), 4095))
            let height = UInt32(min(max(Int(drawable.height), 600), 4095))
            let dpi: UInt32 = Self.isLowMemoryHost ? 320 : UInt32(max(view.window?.screen.scale ?? view.traitCollection.displayScale, 2) * 160)

            let cpus = UInt32(vCPUCount)
            var ram = UInt32(min(memoryMB, Self.maximumMemoryMB(forVCPUs: vCPUCount)))
            if kernarium_runtime_loader_guest_memory_admitted(ram) == 0 {
                ram = UInt32(Self.defaultMemoryMB(forVCPUs: vCPUCount))
            }
            let budget = kernarium_runtime_loader_launch_memory_set()
            let rootfsPath = rootfsURL.path
            let overlayPath = overlayURL.path

            guestThreadRunning = true
            let worker = Thread { [weak self] in
                var bootReq = kernarium_runtime_boot()
                bootReq.struct_size = UInt32(MemoryLayout<kernarium_runtime_boot>.size)
                bootReq.width = width
                bootReq.height = height
                bootReq.dots_per_inch = dpi
                bootReq.guest_memory_mib = ram
                bootReq.guest_processor_count = cpus
                bootReq.auto_resize_guest = 1
                bootReq.gpu_budget_application_mib = budget.application_mib
                bootReq.gpu_budget_engine_mib = budget.engine_mib
                bootReq.gpu_budget_headroom_mib = budget.headroom_mib

                let result: Int32 = rootfsPath.withCString { rPath in
                    overlayPath.withCString { oPath in
                        bootReq.rootfs_path = rPath
                        bootReq.overlay_path = oPath
                        return kernarium_runtime_loader_run(view, &bootReq)
                    }
                }
                Task { @MainActor [weak self] in
                    self?.handleGuestExit(result: result)
                }
            }
            worker.name = "kernarium-linux"
            worker.start()

            try await waitUntilReady()
            try Task.checkCancellation()
            phase = .running
            DispatchQueue.global(qos: .utility).async {
                _ = kernarium_runtime_loader_set_page_cache_trimming(1)
            }

            // Initial sync of time, tailnet /etc/hosts, shared folder, and SSH daemon.
            let tailnetHosts = LinuxTailnet.hostsLines(for: Tailscale.shared.isRunning ? Tailscale.shared.peers : [])
            let setupScript = Self.postBootSetupScript(tailnetHosts: tailnetHosts)
            _ = try? await exchange(setupScript, timeout: 10)
            let forwarder = LinuxSSHForwarder()
            sshForwarder?.stop()
            sshForwarder = forwarder
            forwarder.start()
            await syncSharedToGuest()
            if case .running = phase {
                // Resize console in case a terminal opened while booting.
                Self.console.applyCurrentSize()
            }
        } catch {
            let cancelled = error is CancellationError || Task.isCancelled
            if guestThreadRunning {
                stopRequested = true
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = kernarium_runtime_loader_sync(nil)
                    kernarium_runtime_loader_request_stop()
                }
                for _ in 0..<80 where guestThreadRunning {
                    await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value
                }
            }
            sshForwarder?.stop()
            sshForwarder = nil
            if !cancelled {
                phase = .failed(error.localizedDescription)
            } else if guestThreadRunning {
                phase = .failed(String(localized: "Linux 停止超时"))
            } else {
                phase = Self.existingRootfsURL() != nil ? .stopped : .notInstalled
            }
            throw error
        }
    }

    private func handleGuestExit(result: Int32) {
        guestThreadRunning = false
        sshForwarder?.stop()
        sshForwarder = nil
        Self.console.detach()
        Self.console.machineStopped()
        if stopRequested || result == 0 {
            phase = Self.existingRootfsURL() != nil ? .stopped : .notInstalled
        } else {
            phase = .failed(String(localized: "Linux 异常退出（\(Int(result))）"))
        }
    }

    private func waitUntilReady() async throws {
        let deadline = Date.now.addingTimeInterval(120)
        while Date.now < deadline {
            try Task.checkCancellation()
            guard guestThreadRunning else {
                throw LinuxError(String(localized: "Linux 启动过程中退出了"))
            }
            if let result = try? await exchange("true\n", timeout: 3, connectTimeoutMs: 500),
               result.exitCode == 0 {
                return
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw LinuxError(String(localized: "Linux 两分钟内没有启动完成"))
    }
    #endif

    func stop() {
        #if os(iOS) && canImport(KernariumLoader)
        stopRequested = true
        if let task = startTask {
            task.cancel()
            startTask = nil
        }
        sshForwarder?.stop()
        sshForwarder = nil
        guard guestThreadRunning else {
            if Self.existingRootfsURL() != nil { phase = .stopped }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = kernarium_runtime_loader_sync(nil)
            kernarium_runtime_loader_request_stop()
        }
        #endif
    }

    func reset() async {
        #if os(iOS) && canImport(KernariumLoader)
        stop()
        for _ in 0..<80 where guestThreadRunning {
            await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value
        }
        guard !guestThreadRunning else {
            phase = .failed(String(localized: "Linux 尚未停止，无法重置"))
            return
        }
        try? FileManager.default.removeItem(at: Self.overlayURL)
        syncLock.withLock {
            lastHostManifest.removeAll()
            lastGuestManifest.removeAll()
        }
        _ = try? Self.ensureOverlayDisk()
        phase = Self.existingRootfsURL() != nil ? .stopped : .notInstalled
        #endif
    }

    func importRootfs(from url: URL) async throws {
        try await importRootfs(from: url, abortBoot: true)
    }

    private func importRootfs(from url: URL, abortBoot: Bool) async throws {
        #if os(iOS) && canImport(KernariumLoader)
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension.lowercased()
        guard ext == "erofs" || ext == "ext4" else {
            throw LinuxError(String(localized: "请选择 .erofs 或 .ext4 格式的 arm64 Linux 镜像"))
        }
        if abortBoot {
            stop()
        } else {
            sshForwarder?.stop()
            sshForwarder = nil
        }
        for _ in 0..<80 where guestThreadRunning {
            await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value
        }
        guard !guestThreadRunning else {
            throw LinuxError(String(localized: "Linux 未能停止，已中止替换镜像"))
        }
        try ensureBaseDirectory()
        let dest = ext == "ext4" ? Self.ext4RootfsURL : Self.erofsRootfsURL
        let fm = FileManager.default
        let staging = dest.deletingLastPathComponent().appending(path: "\(dest.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        try await Task.detached {
            try fm.copyItem(at: url, to: staging)
            if ext == "ext4" {
                try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: staging.path)
            }
        }.value
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: dest)
        }
        try? fm.removeItem(at: ext == "ext4" ? Self.erofsRootfsURL : Self.ext4RootfsURL)
        UserDefaults.standard.set("custom", forKey: DefaultsKey.bundledStamp)
        phase = .stopped
        #endif
    }

    /// 删掉当前基础镜像并从分发地址重新下载：验证下载路径，或换回官方镜像。
    /// overlay 磁盘保留（它与镜像版本无关时可直接复用；不兼容时 init 会重建）。
    func redownloadRootfs() async throws {
        #if os(iOS) && canImport(KernariumLoader)
        stop()
        for _ in 0..<80 where guestThreadRunning {
            await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value
        }
        guard !guestThreadRunning else {
            throw LinuxError(String(localized: "Linux 未能停止，已中止重新下载镜像"))
        }
        let fm = FileManager.default
        try? fm.removeItem(at: Self.erofsRootfsURL)
        try? fm.removeItem(at: Self.ext4RootfsURL)
        UserDefaults.standard.removeObject(forKey: DefaultsKey.bundledStamp)
        phase = Self.existingRootfsURL() != nil ? .stopped : .notInstalled
        guard let url = Self.defaultRootfsURL else {
            throw LinuxError(String(localized: "没有配置基础镜像分发地址"))
        }
        try await downloadRootfs(from: url, abortBoot: false)
        #endif
    }

    /// 从网址下载基础镜像（外置分发时包内不带 rootfs）。下载完走与本地导入相同的路径，
    /// 因此同样会停掉正在运行的 guest 并把自定义镜像标记下来。
    func downloadRootfs(from url: URL) async throws {
        try await downloadRootfs(from: url, abortBoot: true)
    }

    private func downloadRootfs(from url: URL, abortBoot: Bool) async throws {
        #if os(iOS) && canImport(KernariumLoader)
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appending(path: "linux-rootfs-download.erofs")
        try? fm.removeItem(at: staging)
        phase = .installing
        downloadProgress = 0
        do {
            let downloader = RootfsDownloader { [weak self] value in
                Task { @MainActor in self?.downloadProgress = value }
            }
            let temporary = try await downloader.download(url)
            try fm.moveItem(at: temporary, to: staging)
        } catch {
            downloadProgress = nil
            phase = .stopped
            throw error
        }
        downloadProgress = nil
        do {
            try await importRootfs(from: staging, abortBoot: abortBoot)
        } catch {
            phase = .stopped
            throw error
        }
        try? fm.removeItem(at: staging)
        #endif
    }

    // MARK: Storage Setup

    private func ensureBaseDirectory() throws {
        let fm = FileManager.default
        var dir = Self.baseDirectory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
    }

    private func shouldRefreshBundledRootfs() -> Bool {
        guard let bundled = Bundle.main.url(forResource: "linux-rootfs", withExtension: "erofs"),
              let stamp = Self.bundleImageStamp(bundled) else { return false }
        let recorded = UserDefaults.standard.string(forKey: DefaultsKey.bundledStamp)
        if recorded == "custom" { return false }
        return recorded != stamp
    }

    nonisolated private static func bundleImageStamp(_ url: URL) -> String? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = attrs?[.size] as? NSNumber
        let commit = Bundle.main.infoDictionary?["ConchCommit"] as? String ?? ""
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return "\(build)-\(commit)-\(size?.int64Value ?? 0)"
    }

    nonisolated private static func installBundledRootfs() throws {
        guard let bundled = Bundle.main.url(forResource: "linux-rootfs", withExtension: "erofs") else {
            return
        }
        let fm = FileManager.default
        try fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let staging = baseDirectory.appending(path: "rootfs.erofs.tmp")
        try? fm.removeItem(at: staging)
        try fm.copyItem(at: bundled, to: staging)
        try? fm.removeItem(at: erofsRootfsURL)
        try? fm.removeItem(at: ext4RootfsURL)
        try fm.moveItem(at: staging, to: erofsRootfsURL)
        if let stamp = bundleImageStamp(bundled) {
            UserDefaults.standard.set(stamp, forKey: DefaultsKey.bundledStamp)
        }
        // Clean up DeepSeek's legacy 269MB GPT image if present in Documents.
        let legacyDoc = SharedFolder.url.appending(path: "debian-13-minimal.img")
        if fm.fileExists(atPath: legacyDoc.path) {
            try? fm.removeItem(at: legacyDoc)
        }
    }

    nonisolated private static func ensureOverlayDisk() throws -> URL {
        let fm = FileManager.default
        let url = overlayURL
        if fm.fileExists(atPath: url.path) { return url }
        try fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let gib = max(UserDefaults.standard.object(forKey: DefaultsKey.overlayGiB) as? Int ?? defaultOverlayGiB, 1)
        let bytes = UInt64(gib) * 1024 * 1024 * 1024
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw LinuxError(String(localized: "无法创建 Linux 存储磁盘"))
        }
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: bytes)
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
        return url
    }

    // MARK: Commands & Shared Folder Sync

    struct CommandResult: Sendable {
        var output: String
        var exitCode: Int?
        var timedOut: Bool
        var processGroup: Int?
        var stopped = false
    }

    func run(
        _ command: String,
        directory: String? = nil,
        timeout: TimeInterval = 120,
        syncShared: Bool = true
    ) async throws -> CommandResult {
        try await start()
        if syncShared {
            await syncSharedToGuest()
        }
        var script = Self.clockLine()
        let hosts = LinuxTailnet.hostsLines(for: Tailscale.shared.isRunning ? Tailscale.shared.peers : [])
        script += Self.hostsUpdateLines(hosts)
        if let directory, !directory.isEmpty {
            script += "cd \(shellQuote(directory)) || exit 1\n"
        }
        script += command + "\n"
        let result = try await exchange(script, timeout: timeout)
        if syncShared {
            await syncSharedFromGuest()
        }
        return result
    }

    private func exchange(
        _ script: String,
        timeout: TimeInterval,
        connectTimeoutMs: UInt32 = 3000
    ) async throws -> CommandResult {
        #if os(iOS) && canImport(KernariumLoader)
        let stop = StopFlag()
        let result = try await withTaskCancellationHandler {
            try await Task.detached {
                try VsockJobChannel.run(
                    port: Self.guestPort,
                    script: Data(script.utf8),
                    timeout: timeout,
                    connectTimeoutMs: connectTimeoutMs,
                    stop: stop
                )
            }.value
        } onCancel: {
            stop.set()
        }
        if (result.stopped || result.timedOut), let group = result.processGroup {
            Task.detached {
                let kill = "kill -TERM -\(group) 2>/dev/null; sleep 2; kill -KILL -\(group) 2>/dev/null; true\n"
                _ = try? VsockJobChannel.run(
                    port: Self.guestPort,
                    script: Data(kill.utf8),
                    timeout: 10,
                    connectTimeoutMs: 1000,
                    stop: StopFlag()
                )
            }
        }
        if result.stopped { throw CancellationError() }
        return result
        #else
        throw LinuxError(String(localized: "仅 iOS 支持内置 Linux"))
        #endif
    }

    nonisolated private static func clockLine() -> String {
        let now = Int(Date.now.timeIntervalSince1970)
        return "n=$(date +%s); [ $((n - \(now))) -gt 2 -o $((\(now) - n)) -gt 2 ] && date -s @\(now) >/dev/null 2>&1\n"
    }

    nonisolated private static func hostsUpdateLines(_ tailnetHosts: String) -> String {
        var text = "127.0.0.1\tlocalhost conch\n::1\tlocalhost ip6-localhost ip6-loopback\n"
        if !tailnetHosts.isEmpty {
            text += "# Tailscale (Conch)\n\(tailnetHosts)\n"
        }
        let encoded = Data(text.utf8).base64EncodedString()
        return "printf '%s' '\(encoded)' | base64 -d > /etc/hosts 2>/dev/null || true\n"
    }

    nonisolated private static func postBootSetupScript(tailnetHosts: String) -> String {
        let tz = TimeZone.current.identifier
        return clockLine()
            + hostsUpdateLines(tailnetHosts)
            + "if [ -e /usr/share/zoneinfo/\(shellQuote(tz)) ]; then ln -snf /usr/share/zoneinfo/\(shellQuote(tz)) /etc/localtime; fi\n"
            + "mkdir -p /shared && ln -sfn /shared /root/shared\n"
            + "mkdir -p /run/sshd && (pgrep -x sshd >/dev/null || /usr/sbin/sshd 2>/dev/null || true)\n"
    }

    // MARK: Bidirectional /shared Sync

    private struct FileStamp: Equatable {
        var size: Int64
        var mtime: Int64
    }

    func syncSharedToGuest() async {
        guard guestThreadRunning else { return }
        let root = SharedFolder.url.standardizedFileURL
        let current = Self.scanHostFolder(root: root)
        let previous = syncLock.withLock { lastHostManifest }

        var scriptLines = ["mkdir -p /shared"]
        var uploads: [(rel: String, stamp: FileStamp, tag: Int)] = []
        var removals: [(rel: String, tag: Int)] = []
        var nextTag = 0

        for (rel, stamp) in current where previous[rel] != stamp {
            let fileURL = root.appending(path: rel)
            guard stamp.size <= 32 * 1024 * 1024,
                  let data = try? Data(contentsOf: fileURL) else { continue }
            let guestPath = "\(Self.guestSharedPath)/\(rel)"
            let parent = (guestPath as NSString).deletingLastPathComponent
            let b64 = data.base64EncodedString()
            nextTag += 1
            let tag = nextTag
            uploads.append((rel, stamp, tag))
            scriptLines.append("mkdir -p \(shellQuote(parent))")
            scriptLines.append("if printf '%s' '\(b64)' | base64 -d > \(shellQuote(guestPath)) && touch -d @\(stamp.mtime) \(shellQuote(guestPath)); then echo @@SYNCOK \(tag); else echo @@SYNCFAIL \(tag); fi")
        }

        for oldRel in previous.keys where current[oldRel] == nil {
            let guestPath = "\(Self.guestSharedPath)/\(oldRel)"
            nextTag += 1
            let tag = nextTag
            removals.append((oldRel, tag))
            scriptLines.append("if rm -f -- \(shellQuote(guestPath)); then echo @@SYNCOK \(tag); else echo @@SYNCFAIL \(tag); fi")
        }

        guard scriptLines.count > 1 else { return }
        guard let res = try? await exchange(scriptLines.joined(separator: "\n") + "\n", timeout: 30) else { return }
        let succeeded: Set<Int> = Set(res.output.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("@@SYNCOK ") else { return nil }
            return Int(line.dropFirst("@@SYNCOK ".count).trimmingCharacters(in: .whitespaces))
        })
        guard !succeeded.isEmpty else { return }
        syncLock.withLock {
            for item in uploads where succeeded.contains(item.tag) {
                lastHostManifest[item.rel] = item.stamp
                lastGuestManifest[item.rel] = item.stamp
            }
            for item in removals where succeeded.contains(item.tag) {
                lastHostManifest.removeValue(forKey: item.rel)
                lastGuestManifest.removeValue(forKey: item.rel)
            }
        }
    }

    func syncSharedFromGuest() async {
        guard guestThreadRunning else { return }
        let listScript = "find /shared -maxdepth 6 -type f ! -path '*/.*' -exec stat -c '%n\t%s\t%Y' {} + 2>/dev/null || true\n"
        guard let listResult = try? await exchange(listScript, timeout: 15),
              listResult.exitCode == 0 else { return }

        var guestFiles: [String: FileStamp] = [:]
        let prefix = Self.guestSharedPath + "/"
        for rawLine in listResult.output.split(separator: "\n") {
            let parts = rawLine.split(separator: "\t", maxSplits: 2)
            guard parts.count == 3,
                  parts[0].hasPrefix(prefix),
                  let size = Int64(parts[1]),
                  let mtime = Int64(parts[2]) else { continue }
            let rel = String(parts[0].dropFirst(prefix.count))
            guard !rel.isEmpty, !rel.split(separator: "/").contains("..") else { continue }
            guestFiles[rel] = FileStamp(size: size, mtime: mtime)
        }

        let (prevGuest, prevHost) = syncLock.withLock { (lastGuestManifest, lastHostManifest) }
        let root = SharedFolder.url.standardizedFileURL
        let fm = FileManager.default

        var updatedGuest = prevGuest
        var updatedHost = prevHost
        for (rel, stamp) in guestFiles where prevGuest[rel] != stamp {
            guard stamp.size <= 32 * 1024 * 1024 else { continue }
            let guestPath = prefix + rel
            guard let fetch = try? await exchange("base64 -w0 \(shellQuote(guestPath))\n", timeout: 30),
                  fetch.exitCode == 0,
                  let data = Data(base64Encoded: fetch.output.trimmingCharacters(in: .whitespacesAndNewlines), options: .ignoreUnknownCharacters)
            else { continue }

            let localURL = root.appending(path: rel)
            try? fm.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try data.write(to: localURL, options: .atomic)
                try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(stamp.mtime))], ofItemAtPath: localURL.path)
                updatedHost[rel] = stamp
                updatedGuest[rel] = stamp
            } catch {
                log.error("syncSharedFromGuest write failed for \(rel): \(error.localizedDescription)")
            }
        }

        for removed in prevGuest.keys where guestFiles[removed] == nil {
            let localURL = root.appending(path: removed)
            if let localStamp = Self.stamp(of: localURL), localStamp == prevHost[removed] {
                try? fm.removeItem(at: localURL)
                updatedHost.removeValue(forKey: removed)
            }
            updatedGuest.removeValue(forKey: removed)
        }

        syncLock.withLock {
            lastGuestManifest = updatedGuest
            lastHostManifest = updatedHost
        }
    }

    nonisolated private static func scanHostFolder(root: URL) -> [String: FileStamp] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }

        var result: [String: FileStamp] = [:]
        let basePath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            let resolved = url.standardizedFileURL.path
            guard resolved.hasPrefix(basePath) else { continue }
            let rel = String(resolved.dropFirst(basePath.count))
            let size = Int64(values?.fileSize ?? 0)
            let mtime = Int64(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)
            result[rel] = FileStamp(size: size, mtime: mtime)
        }
        return result
    }

    nonisolated private static func stamp(of url: URL) -> FileStamp? {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        guard values?.isRegularFile == true else { return nil }
        return FileStamp(
            size: Int64(values?.fileSize ?? 0),
            mtime: Int64(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        )
    }
}

struct LinuxError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Moves serial console (`ttyS0`) bytes between Kernarium's callback and any attached
/// Conch terminals, keeping a scrollback backlog so re-opening the tab shows recent output.
final class ConsoleRelay: @unchecked Sendable {
    private struct Listener {
        var output: @Sendable (Data) -> Void
        var onStop: @Sendable () -> Void
    }

    private let lock = NSLock()
    private let inputQueue = DispatchQueue(label: "com.tj.conch.linux.console-input")
    private var attached = false
    private var backlog = Data()
    private var listeners: [UUID: Listener] = [:]
    private var size = TerminalSize(cols: 80, rows: 25)
    private var resizeWorkItem: DispatchWorkItem?

    func attach() {
        lock.withLock {
            attached = true
            backlog.removeAll()
        }
    }

    func detach() {
        lock.withLock {
            attached = false
        }
    }

    func received(_ data: Data) {
        guard !data.isEmpty else { return }
        let targets: [Listener] = lock.withLock {
            backlog.append(data)
            if backlog.count > 64 * 1024 {
                backlog.removeFirst(backlog.count - 48 * 1024)
            }
            return Array(listeners.values)
        }
        targets.forEach { $0.output(data) }
    }

    func machineStopped() {
        let targets: [Listener] = lock.withLock {
            attached = false
            return Array(listeners.values)
        }
        targets.forEach { $0.onStop() }
    }

    func addListener(output: @escaping @Sendable (Data) -> Void, onStop: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        let buffered: Data = lock.withLock {
            listeners[id] = Listener(output: output, onStop: onStop)
            return backlog
        }
        if !buffered.isEmpty { output(buffered) }
        return id
    }

    func removeListener(_ id: UUID) {
        lock.withLock { _ = listeners.removeValue(forKey: id) }
    }

    func send(_ data: Data) {
        #if os(iOS) && canImport(KernariumLoader)
        guard !data.isEmpty else { return }
        let isAttached = lock.withLock { attached }
        guard isAttached else { return }
        inputQueue.async {
            data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                _ = kernarium_runtime_loader_send_console_input(base, buffer.count)
            }
        }
        #endif
    }

    func resize(_ newSize: TerminalSize) {
        let normalized = TerminalSize(cols: max(newSize.cols, 20), rows: max(newSize.rows, 5))
        let changed = lock.withLock {
            if size == normalized { return false }
            size = normalized
            return true
        }
        if changed {
            applyCurrentSize()
        }
    }

    func applyCurrentSize() {
        #if os(iOS) && canImport(KernariumLoader)
        let current = lock.withLock { (attached, size) }
        guard current.0 else { return }
        let targetSize = current.1
        resizeWorkItem?.cancel()
        let item = DispatchWorkItem {
            let cmd = "stty -F /dev/ttyS0 rows \(targetSize.rows) cols \(targetSize.cols) >/dev/null 2>&1; pkill -WINCH -t ttyS0 >/dev/null 2>&1 || true\n"
            _ = try? VsockJobChannel.run(
                port: LinuxVM.guestPort,
                script: Data(cmd.utf8),
                timeout: 3,
                connectTimeoutMs: 500,
                stop: StopFlag()
            )
        }
        resizeWorkItem = item
        inputQueue.asyncAfter(deadline: .now() + .milliseconds(80), execute: item)
        #endif
    }
}

private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

private final class ResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var done = false

    func install(_ continuation: CheckedContinuation<Void, Error>) {
        lock.withLock {
            if done {
                continuation.resume(throwing: CancellationError())
            } else {
                self.continuation = continuation
            }
        }
    }

    func resume(_ result: Result<Void, Error>) {
        let target: CheckedContinuation<Void, Error>? = lock.withLock {
            guard !done else { return nil }
            done = true
            defer { continuation = nil }
            return continuation
        }
        target?.resume(with: result)
    }
}

#if os(iOS) && canImport(KernariumLoader)
/// Runs one shell script over Kernarium's Virtio-vsock channel (`AF_VSOCK` port 7070).
private enum VsockJobChannel {
    private static let groupLine = "__CONCH_PGID__ "
    private static let trailer = "__CONCH_EXIT__ "

    static func run(
        port: UInt32,
        script: Data,
        timeout: TimeInterval,
        connectTimeoutMs: UInt32,
        stop: StopFlag
    ) throws -> LinuxVM.CommandResult {
        let fd = kernarium_runtime_loader_connect_vsock(port, connectTimeoutMs)
        guard fd >= 0 else {
            let err = -fd
            throw LinuxError(String(localized: "Linux 命令通道未就绪（\(String(cString: strerror(err)))）"))
        }
        defer { Darwin.close(fd) }

        try script.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, base + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw LinuxError(String(cString: strerror(errno)))
                }
                offset += written
            }
        }
        Darwin.shutdown(fd, SHUT_WR)

        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        let deadline = Date.now.addingTimeInterval(timeout)
        var timedOut = false
        var stopped = false

        while true {
            if stop.isSet { stopped = true; break }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { timedOut = true; break }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&poller, 1, Int32(min(remaining, 0.2) * 1000))
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { continue }
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                received.append(chunk, count: count)
                if received.count > 48 << 20 { break }
            } else if count == 0 {
                break
            } else {
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }
        }

        var text = String(decoding: received, as: UTF8.self)
        var processGroup: Int?
        if text.hasPrefix(groupLine), let end = text.firstIndex(of: "\n") {
            processGroup = Int(text[text.index(text.startIndex, offsetBy: groupLine.count)..<end])
            text = String(text[text.index(after: end)...])
        }
        if stopped {
            return LinuxVM.CommandResult(output: text, exitCode: nil, timedOut: false, processGroup: processGroup, stopped: true)
        }
        var exitCode: Int?
        if let range = text.range(of: "\n" + trailer, options: .backwards) ?? (text.hasPrefix(trailer) ? text.range(of: trailer) : nil) {
            let codeText = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            exitCode = Int(codeText)
            text = String(text[..<range.lowerBound])
        }
        if exitCode == nil, !timedOut, text.isEmpty, processGroup == nil {
            throw LinuxError(String(localized: "Linux 还没准备好"))
        }
        return LinuxVM.CommandResult(output: text, exitCode: exitCode, timedOut: timedOut, processGroup: processGroup)
    }
}

/// Bridges host TCP port 2222 (`0.0.0.0:2222`) into the guest's `conch-guestd` vsock SSH relay (port 22).
private final class LinuxSSHForwarder: @unchecked Sendable {
    private let listenPort: UInt16
    private let guestPort: UInt32
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var stopped = false

    init(listenPort: UInt16 = LinuxVM.sshPort, guestPort: UInt32 = LinuxVM.guestSSHPort) {
        self.listenPort = listenPort
        self.guestPort = guestPort
    }

    func start() {
        let shouldStart = lock.withLock { () -> Bool in
            guard listenFD < 0, !stopped else { return false }
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            var one: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = listenPort.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound != 0 || Darwin.listen(fd, 16) != 0 {
                log.error("SSH forwarder failed to listen on port \(self.listenPort): \(errno)")
                Darwin.close(fd)
                return false
            }
            listenFD = fd
            return true
        }
        guard shouldStart else { return }

        let thread = Thread { [weak self] in
            self?.acceptLoop()
        }
        thread.name = "linux-ssh-forwarder"
        thread.start()
    }

    func stop() {
        lock.withLock {
            stopped = true
            if listenFD >= 0 {
                _ = Darwin.shutdown(listenFD, SHUT_RDWR)
            }
        }
    }

    private func acceptLoop() {
        defer {
            let fd: Int32 = lock.withLock {
                let fd = listenFD
                listenFD = -1
                return fd
            }
            if fd >= 0 { Darwin.close(fd) }
        }
        while true {
            let fd: Int32 = lock.withLock { stopped ? -1 : listenFD }
            if fd < 0 { break }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&poller, 1, 200)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { continue }
            if lock.withLock({ stopped }) { break }
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                if lock.withLock({ stopped }) { break }
                if errno == EINVAL || errno == EBADF { break }
                continue
            }
            let thread = Thread { [weak self] in
                self?.relay(clientFD: client)
            }
            thread.name = "linux-ssh-client"
            thread.start()
        }
    }

    private struct RelayBuffer {
        var data = [UInt8](repeating: 0, count: 65536)
        var off = 0
        var len = 0
        var eof = false
        var shutSent = false
    }

    private func relay(clientFD: Int32) {
        var one: Int32 = 1
        _ = Darwin.setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        let vsockFD = kernarium_runtime_loader_connect_vsock(guestPort, 5000)
        guard vsockFD >= 0 else {
            Darwin.close(clientFD)
            return
        }
        _ = Darwin.setsockopt(vsockFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        defer {
            Darwin.close(vsockFD)
            Darwin.close(clientFD)
        }

        let cFlags = Darwin.fcntl(clientFD, F_GETFL, 0)
        if cFlags >= 0 { _ = Darwin.fcntl(clientFD, F_SETFL, cFlags | O_NONBLOCK) }
        let vFlags = Darwin.fcntl(vsockFD, F_GETFL, 0)
        if vFlags >= 0 { _ = Darwin.fcntl(vsockFD, F_SETFL, vFlags | O_NONBLOCK) }

        var c2v = RelayBuffer()
        var v2c = RelayBuffer()

        while !lock.withLock({ stopped }) {
            if c2v.eof && c2v.off == c2v.len && !c2v.shutSent {
                Darwin.shutdown(vsockFD, SHUT_WR)
                c2v.shutSent = true
            }
            if v2c.eof && v2c.off == v2c.len && !v2c.shutSent {
                Darwin.shutdown(clientFD, SHUT_WR)
                v2c.shutSent = true
            }
            if c2v.shutSent && v2c.shutSent { break }

            let cEvents = Int16((!c2v.eof && c2v.len == 0 ? POLLIN : 0) | (v2c.off < v2c.len ? POLLOUT : 0))
            let vEvents = Int16((!v2c.eof && v2c.len == 0 ? POLLIN : 0) | (c2v.off < c2v.len ? POLLOUT : 0))
            var pfds = [
                pollfd(fd: clientFD, events: cEvents, revents: 0),
                pollfd(fd: vsockFD, events: vEvents, revents: 0),
            ]
            let rc = Darwin.poll(&pfds, 2, 1000)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 { continue }

            let cRev = pfds[0].revents
            let vRev = pfds[1].revents
            if (cRev & Int16(POLLNVAL)) != 0 || (vRev & Int16(POLLNVAL)) != 0 { break }

            if !c2v.eof && c2v.len == 0 && (cRev & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let n = c2v.data.withUnsafeMutableBytes { Darwin.read(clientFD, $0.baseAddress!, $0.count) }
                if n > 0 { c2v.off = 0; c2v.len = n }
                else if n == 0 { c2v.eof = true }
                else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    c2v.eof = true; v2c.eof = true; v2c.len = v2c.off
                }
            }
            if !v2c.eof && v2c.len == 0 && (vRev & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let n = v2c.data.withUnsafeMutableBytes { Darwin.read(vsockFD, $0.baseAddress!, $0.count) }
                if n > 0 { v2c.off = 0; v2c.len = n }
                else if n == 0 { v2c.eof = true }
                else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    v2c.eof = true; c2v.eof = true; c2v.len = c2v.off
                }
            }
            if c2v.off < c2v.len && (vRev & Int16(POLLOUT | POLLERR | POLLHUP)) != 0 {
                let n = c2v.data.withUnsafeBytes { Darwin.write(vsockFD, $0.baseAddress!.advanced(by: c2v.off), c2v.len - c2v.off) }
                if n > 0 {
                    c2v.off += n
                    if c2v.off == c2v.len { c2v.off = 0; c2v.len = 0 }
                } else if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    c2v.off = 0; c2v.len = 0; c2v.eof = true; c2v.shutSent = true
                }
            }
            if v2c.off < v2c.len && (cRev & Int16(POLLOUT | POLLERR | POLLHUP)) != 0 {
                let n = v2c.data.withUnsafeBytes { Darwin.write(clientFD, $0.baseAddress!.advanced(by: v2c.off), v2c.len - v2c.off) }
                if n > 0 {
                    v2c.off += n
                    if v2c.off == v2c.len { v2c.off = 0; v2c.len = 0 }
                } else if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    v2c.off = 0; v2c.len = 0; v2c.eof = true; v2c.shutSent = true
                }
            }
        }
    }
}
#endif

/// Single-quotes a string for sh/bash.
private func shellQuote(_ string: String) -> String {
    "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
}


#if os(iOS) && canImport(KernariumLoader)
/// 带进度的基础镜像下载：URLSession 的 downloadTask 回调里报百分比，
/// 完成时把临时文件移到调用方指定的位置。
final class RootfsDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession?

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func download(_ url: URL) async throws -> URL {
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        self.session = session
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            finish(.failure(LinuxError(String(localized: "下载失败（HTTP \(http.statusCode)）"))))
            return
        }
        let destination = FileManager.default.temporaryDirectory
            .appending(path: "linux-rootfs-download-\(UUID().uuidString).erofs")
        do {
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(destination))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        session?.finishTasksAndInvalidate()
        session = nil
        continuation.resume(with: result)
    }
}
#endif
