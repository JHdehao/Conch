import SwiftUI
import UniformTypeIdentifiers

struct LinuxSettingsView: View {
    @ObserveHotReload var hotReload  // 热重载：换入新代码后重算 body（HotReload.swift）
    @Environment(\.serverActions) private var actions
    @State private var vm = LinuxVM.shared
    @State private var diskBytes: Int64 = 0
    @State private var rootfsKind: String = ""
    @State private var showingDisplay = false
    @State private var showingImporter = false
    @State private var showingDownloader = false
    @State private var confirmingRedownload = false
    @State private var downloadURL = ""
    @State private var confirmingReset = false
    @State private var errorMessage: String?
    /// import / URL 下载 / 重新下载 / 重置互斥，防止并发操作互相覆盖磁盘。
    @State private var isBusy = false

    var body: some View {
        #if os(iOS)
        Form {
            statusSection
                .conchCard()

            computeSection
                .conchCard()

            storageSection
                .conchCard()
        }
        .conchGroupedBackground()
        .formStyle(.grouped)
        .navigationTitle("Linux")
        .task { refreshStats() }
        .onChange(of: vm.phase) { _, _ in refreshStats() }
        .sheet(isPresented: $showingDisplay) {
            LinuxDisplaySheet()
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url):
                Task {
                    guard !isBusy else {
                        errorMessage = "另一个存储操作正在进行，请稍候再试。"
                        return
                    }
                    isBusy = true
                    defer { isBusy = false }
                    do {
                        errorMessage = nil
                        try await vm.importRootfs(from: url)
                        refreshStats()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .alert("下载系统镜像", isPresented: $showingDownloader) {
            TextField("https://…/rootfs.erofs", text: $downloadURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
            Button("下载") {
                let trimmed = downloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = URL(string: trimmed),
                      url.scheme?.lowercased() == "https",
                      let host = url.host, !host.isEmpty else {
                    errorMessage = "下载地址必须是包含合法主机名的 https:// 网址，不支持明文 http://。"
                    return
                }
                UserDefaults.standard.set(trimmed, forKey: "conch.linux.rootfsURL")
                Task {
                    guard !isBusy else {
                        errorMessage = "另一个存储操作正在进行，请稍候再试。"
                        return
                    }
                    isBusy = true
                    defer { isBusy = false }
                    do {
                        errorMessage = nil
                        try await vm.downloadRootfs(from: url)
                        refreshStats()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("镜像会下载到 App 沙盒并替换当前系统盘。")
        }
        .confirmationDialog("重新下载基础镜像？", isPresented: $confirmingRedownload, titleVisibility: .visible) {
            Button("删除并重新下载", role: .destructive) {
                Task {
                    guard !isBusy else {
                        errorMessage = "另一个存储操作正在进行，请稍候再试。"
                        return
                    }
                    isBusy = true
                    defer { isBusy = false }
                    do {
                        errorMessage = nil
                        try await vm.redownloadRootfs()
                        refreshStats()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会删掉当前系统镜像并重新下载约 130 MB；可写 overlay 保留。")
        }
        .confirmationDialog("重置 Linux 系统修改？", isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("清除系统修改", role: .destructive) {
                Task {
                    guard !isBusy else {
                        errorMessage = "另一个存储操作正在进行，请稍候再试。"
                        return
                    }
                    isBusy = true
                    defer { isBusy = false }
                    errorMessage = nil
                    await vm.reset()
                    refreshStats()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会清空所有后装软件与系统配置（overlay 磁盘），但保留系统基础镜像和共享文件夹（/shared）。")
        }
        .alert("Linux 错误", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        #else
        Form {
            Section {
                Label("仅 iOS 设备支持内置 Linux", systemImage: "cpu")
                Text("内置 Linux 基于 Kernarium 在 iPhone 与 iPad 本机运行 Debian 13 (arm64)。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Linux")
        #endif
    }

    #if os(iOS)
    private var statusSection: some View {
        Section {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusTitle)
                    if let detail = statusDetail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if vm.phase == .booting || vm.phase == .installing {
                    ProgressView()
                }
            }

            Button {
                actions.openLinux()
            } label: {
                Label("打开终端", systemImage: "terminal")
            }
            .disabled(vm.phase == .notInstalled && !vm.hasBundledRootfs)

            Button {
                showingDisplay = true
            } label: {
                Label("图形画面", systemImage: "macwindow")
            }
            .disabled(vm.phase == .notInstalled && !vm.hasBundledRootfs)

            if vm.phase == .running || vm.phase == .booting {
                Button(role: .destructive) {
                    vm.stop()
                } label: {
                    Label("停止 Linux", systemImage: "stop.circle")
                }
            } else {
                Button {
                    Task {
                        errorMessage = nil
                        do {
                            try await vm.start()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                } label: {
                    Label("启动 Linux", systemImage: "play.fill")
                }
                .disabled(vm.phase == .installing || (vm.phase == .notInstalled && !vm.hasBundledRootfs))
            }
        } header: {
            Text("状态")
        }
    }

    private var computeSection: some View {
        Section {
            Picker("处理器核心", selection: Binding(
                get: { vm.vCPUCount },
                set: { vm.setVCPUCount($0) }
            )) {
                ForEach(1...LinuxVM.maximumVCPUCount(), id: \.self) { count in
                    Text("\(count) 核").tag(count)
                }
            }

            Picker("内存上限", selection: Binding(
                get: { vm.memoryMB },
                set: { vm.setMemoryMB($0) }
            )) {
                ForEach(memoryOptions, id: \.self) { mb in
                    Text(Self.formatMemory(mb)).tag(mb)
                }
            }
        } header: {
            Text("硬件配置")
        } footer: {
            Text("调整核心数或内存上限将在下次启动时生效。实际可用上限取决于当前设备可用内存。")
        }
    }

    private var storageSection: some View {
        Section {
            LabeledContent("发行版", value: "Debian 13 · arm64")
            LabeledContent("内核", value: "Linux 6.18.60")
            LabeledContent("SSH 端口", value: "2222 (root)")
            if !rootfsKind.isEmpty {
                LabeledContent("系统镜像", value: rootfsKind)
            }
            if let progress = vm.downloadProgress {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("正在下载基础镜像") {
                        Text("\(Int(progress * 100))%").monospacedDigit()
                    }
                    ProgressView(value: progress)
                }
            }
            LabeledContent("磁盘占用") {
                Text(ByteCountFormatter.string(fromByteCount: diskBytes, countStyle: .file))
                    .monospacedDigit()
            }
            Button {
                showingImporter = true
            } label: {
                Label("导入系统镜像 (.erofs / .ext4)…", systemImage: "square.and.arrow.down")
            }
            .disabled(isBusy || vm.phase == .installing)

            Button {
                downloadURL = UserDefaults.standard.string(forKey: "conch.linux.rootfsURL") ?? ""
                showingDownloader = true
            } label: {
                Label("从网址下载系统镜像…", systemImage: "arrow.down.circle")
            }
            .disabled(isBusy || vm.phase == .installing)

            Button {
                confirmingRedownload = true
            } label: {
                Label("重新下载基础镜像…", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(isBusy || vm.phase == .installing)

            Button(role: .destructive) {
                confirmingReset = true
            } label: {
                Label("重置系统修改…", systemImage: "arrow.counterclockwise")
            }
            .disabled(isBusy || vm.phase == .installing)
        } header: {
            Text("系统与存储")
        } footer: {
            Text("只读根文件系统与可写 8 GiB 稀疏 overlay 磁盘存储在本机沙盒中；/shared 目录与 Conch 共享文件夹自动双向同步，Tailscale 已开启时可直接按节点名访问 Tailnet 设备。")
        }
    }

    private var statusColor: Color {
        switch vm.phase {
        case .running: .green
        case .booting, .installing: .orange
        case .failed: .red
        case .stopped, .notInstalled: .secondary.opacity(0.5)
        }
    }

    private var statusTitle: String {
        switch vm.phase {
        case .notInstalled: String(localized: "尚未解压")
        case .installing: String(localized: "正在准备系统镜像…")
        case .stopped: String(localized: "已停止")
        case .booting: String(localized: "正在启动…")
        case .running: String(localized: "运行中")
        case .failed: String(localized: "启动失败")
        }
    }

    private var statusDetail: String? {
        switch vm.phase {
        case .notInstalled:
            vm.hasBundledRootfs
                ? String(localized: "首次打开终端或启动时自动安装内置 Debian 13")
                : String(localized: "未发现内置镜像，可从下方导入 .erofs 或 .ext4")
        case .failed(let message):
            message
        case .running:
            String(localized: "\(vm.vCPUCount) 核 · \(Self.formatMemory(vm.memoryMB))")
        default:
            nil
        }
    }

    private var memoryOptions: [Int] {
        let maxMB = LinuxVM.maximumMemoryMB(forVCPUs: vm.vCPUCount)
        var values = stride(from: 512, through: maxMB, by: 256).map { $0 }
        if !values.contains(maxMB) { values.append(maxMB) }
        if !values.contains(vm.memoryMB) { values.append(vm.memoryMB) }
        return Array(Set(values)).sorted()
    }

    private static func formatMemory(_ mb: Int) -> String {
        if mb % 1024 == 0 {
            return "\(mb / 1024) GB"
        }
        if mb > 1024 {
            let gb = Double(mb) / 1024.0
            return String(format: "%.2g GB", gb)
        }
        return "\(mb) MB"
    }

    private func refreshStats() {
        diskBytes = LinuxVM.diskUsage()
        if let url = LinuxVM.existingRootfsURL() {
            rootfsKind = url.lastPathComponent
        } else if vm.hasBundledRootfs {
            rootfsKind = String(localized: "内置镜像（待安装）")
        } else {
            rootfsKind = String(localized: "未安装")
        }
    }
    #endif
}
