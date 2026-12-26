import Foundation

/// What a tool step did, in a few Chinese words for a folded activity row.
/// The point is variety: a build says 编译, a diff says 查看改动, a file read
/// says 看 X — not 运行 every command with a prefix.
enum AgentActivityPhrase {
    static func make(symbol: String, title: String, subject: String) -> String {
        let subject = subject
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let file = (subject as NSString).lastPathComponent

        switch symbol {
        case "terminal":
            return command(subject)
        case "doc.text":
            return "看 " + clip(file.isEmpty ? title : file)
        case "pencil", "doc.badge.plus":
            return "改 " + clip(file.isEmpty ? title : file)
        case "magnifyingglass":
            return "搜 " + clip(subject.isEmpty ? title : subject)
        case "folder":
            return "翻 " + clip(file.isEmpty ? title : file)
        case "globe":
            return "查 " + clip(host(of: subject))
        case "person.2":
            return "派 " + clip(subject.isEmpty ? title : subject)
        default:
            return clip(title)
        }
    }

    // MARK: - Commands

    private static func command(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return "执行命令" }
        let head = text.split(separator: " ").first.map(String.init) ?? text
        let base = (head as NSString).lastPathComponent
        let rest = String(text.dropFirst(head.count)).trimmingCharacters(in: .whitespaces)
        let args = rest.split(separator: " ").map(String.init)

        switch base {
        case "cd":
            return "切到 " + clip(args.first ?? "目录")
        case "git":
            return git(args)
        case "swift":
            if rest.hasPrefix("build") { return "编译" }
            if rest.hasPrefix("test") { return "跑测试" }
            if rest.hasPrefix("run") { return "跑起来" }
            return "swift " + clip(rest)
        case "make", "cmake", "ninja", "xcodebuild":
            return "编译"
        case "cargo":
            if rest.hasPrefix("test") { return "跑测试" }
            if rest.hasPrefix("build") || rest.hasPrefix("check") { return "编译" }
            return "cargo " + clip(rest)
        case "npm", "pnpm", "yarn", "bun":
            if rest.contains("test") { return "跑测试" }
            if rest.contains("build") { return "编译" }
            return "跑 " + clip(rest)
        case "pytest", "jest", "vitest", "go", "mvn", "gradle":
            if rest.contains("test") || base == "pytest" { return "跑测试" }
            return clip(base + " " + rest)
        case "ls", "find", "fd", "tree", "du", "df":
            return "查看文件"
        case "grep", "rg", "ag", "ack":
            return "搜 " + clip(pattern(args))
        case "cat", "head", "tail", "bat", "less", "sed":
            return "看 " + clip(file(of: args))
        case "curl", "wget":
            return "下载"
        case "scp", "rsync", "sftp":
            return "传文件"
        case "ssh":
            return "连服务器"
        case "mkdir", "cp", "mv", "rm", "chmod", "chown", "ln":
            return "整理文件"
        case "systemctl", "service", "launchctl":
            return "看服务"
        case "docker", "podman":
            return "容器 " + clip(args.first ?? "")
        case "kubectl":
            return "集群 " + clip(args.first ?? "")
        case "kill", "pkill", "killall":
            return "停进程"
        case "python", "python3", "node", "ruby", "bash", "sh", "zsh":
            return "跑脚本"
        case "echo", "printf", "test", "[":
            return "检查环境"
        case "ps", "top", "htop", "free", "uptime", "uname":
            return "看系统状态"
        default:
            return "执行 " + clip(base)
        }
    }

    private static func git(_ args: [String]) -> String {
        switch args.first {
        case "status", "diff", "show": return "查看改动"
        case "log": return "看提交历史"
        case "add": return "暂存改动"
        case "commit": return "提交"
        case "push": return "推送"
        case "pull", "fetch": return "拉取更新"
        case "checkout", "switch": return "切分支"
        case "branch": return "看分支"
        case "stash": return "暂存"
        case "clone": return "克隆仓库"
        case "remote": return "看远程"
        default: return "git " + clip(args.joined(separator: " "))
        }
    }

    // MARK: - Helpers

    /// The search term, skipping flags and their values.
    private static func pattern(_ args: [String]) -> String {
        for (index, arg) in args.enumerated() where !arg.hasPrefix("-") {
            // -e/-g/-t take the next token; skip it.
            if index > 0, ["-e", "-g", "-t", "-m", "-A", "-B", "-C"].contains(args[index - 1]) { continue }
            return arg
        }
        return ""
    }

    /// The first argument that looks like a path, not a flag or a count.
    private static func file(of args: [String]) -> String {
        for arg in args where !arg.hasPrefix("-") && Int(arg) == nil {
            return (arg as NSString).lastPathComponent
        }
        return ""
    }

    private static func host(of text: String) -> String {
        guard let url = URL(string: text.contains("://") ? text : "https://" + text),
              let host = url.host else { return text }
        return host
    }

    private static func clip(_ text: String, _ limit: Int = 20) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}
