import Foundation

/// Runs commands and inspects state on Conch's built-in Debian 13 (Kernarium) VM
/// over Virtio vsock port 7070 (`conch-guestd`), without disturbing user terminal tabs.
@MainActor
final class LinuxToolbox {
    private let confirm: (ConfirmationRequest) async -> Bool

    init(confirm: @escaping (ConfirmationRequest) async -> Bool) {
        self.confirm = confirm
    }

    static let specs: [ToolSpec] = {
        guard LinuxVM.isSupported else { return [] }
        return [
            ToolSpec(
                name: "linux_run",
                description: """
                    在 Conch 内置的本机 Debian 13 (arm64, Linux 6.18.60) 虚拟机里执行 bash 命令并返回退出码和输出。
                    适合跑 Python / shell 脚本、编译调试、安装 apt 软件包、处理文件。
                    如果 Linux 还没启动，会自动开机。App 的“共享文件夹”会自动双向同步到 Linux 的 /shared（也是 /root/shared）。
                    通过独立的后台 vsock 通道运行，不会打扰用户在 Linux 终端标签页里的操作。
                    """,
                schema: [
                    "type": "object",
                    "properties": [
                        "command": ["type": "string", "description": "要执行的 bash 命令或脚本"],
                        "directory": ["type": "string", "description": "工作目录，默认为当前用户的 home 目录（共享文件夹在 /shared）"],
                        "reason": ["type": "string", "description": "一句话说明为什么要跑这条命令"],
                        "timeout": ["type": "integer", "description": "超时秒数（默认 120，最大 600）"],
                    ],
                    "required": ["command"],
                ]
            ),
        ]
    }()

    static let names: Set<String> = ["linux_run"]

    static func activityLabel(for call: ToolCall) -> String? {
        guard call.name == "linux_run" else { return nil }
        return String(localized: "正在内置 Linux 里执行命令")
    }

    static var stateSummary: String {
        guard LinuxVM.isSupported else { return String(localized: "内置 Linux：当前平台不支持") }
        let vm = LinuxVM.shared
        let state: String = switch vm.phase {
        case .notInstalled: vm.hasBundledRootfs ? String(localized: "未安装（首次使用时自动解压内置 Debian 13）") : String(localized: "未安装系统镜像")
        case .installing: String(localized: "正在解压系统镜像")
        case .stopped: String(localized: "已停止（调用 linux_run 或 connect server=\"linux\" 会自动开机）")
        case .booting: String(localized: "正在启动")
        case .running: String(localized: "运行中（\(vm.vCPUCount) 核 · \(vm.memoryMB) MB）")
        case .failed(let msg): String(localized: "启动失败：\(msg)")
        }
        return String(localized: "内置 Linux（Debian 13 arm64，共享目录 /shared）：\(state)")
    }

    struct ToolError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    func execute(_ name: String, _ input: JSONValue) async throws -> String {
        guard name == "linux_run" else { throw ToolError("未知工具：\(name)") }
        guard let command = input["command"]?.string, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError("command 不能为空")
        }
        let reason = input["reason"]?.string ?? ""
        guard await confirm(ConfirmationRequest(
            title: String(localized: "在内置 Linux 执行命令？"),
            detail: reason,
            code: command,
            isDestructive: CommandRisk.isDangerous(command)
        )) else {
            return String(localized: "用户拒绝执行这条命令")
        }

        let directory = input["directory"]?.string
        let timeout = TimeInterval(min(max(input["timeout"]?.int ?? 120, 5), 600))
        let result = try await LinuxVM.shared.run(command, directory: directory, timeout: timeout)
        let clipped = result.output.trimmingCharacters(in: .newlines).clipped(to: 16_000)

        var header = if let code = result.exitCode {
            String(localized: "退出码 \(code)")
        } else if result.timedOut {
            String(localized: "执行超时（已停止进程组）")
        } else {
            String(localized: "执行中断")
        }
        if clipped.isEmpty {
            header += "\n" + String(localized: "（没有输出）")
            return header
        }
        return "\(header)\n\(clipped)"
    }
}
