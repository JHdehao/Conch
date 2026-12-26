import Foundation

extension AgentConversation {
    // MARK: Slash commands

    /// Runs commands Conch handles itself or translates for Codex. Returns false
    /// for everything that should go to the agent as-is (Claude runs its own).
    func handleCommand(_ input: String) -> Bool {
        let parts = input.dropFirst().split(separator: " ", maxSplits: 1)
        guard let first = parts.first else { return false }
        let name = String(first)
        let arguments = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch name {
        case "new", "clear":
            items.removeLast() // the "/new" bubble itself
            AgentHub.shared.startNew(like: self)
            return true
        case "resume":
            items.removeLast()
            showingResume = true
            return true
        case "status":
            let modeText = kind == .freehand ? String(localized: "按电脑目录信任") : mode.label
            let defaultModel = kind.driver.defaultModel(hub: AgentHub.shared, hostID: target.hostID)
            var lines = [
                "\(kind.label) · \(target.title)",
                String(localized: "目录：\(cwd)"),
                String(localized: "会话：\(sessionID ?? "（还没开始）")"),
                String(localized: "模型：\(modelOverride ?? model ?? defaultModel ?? "默认")"),
                String(localized: "权限模式：\(modeText)"),
            ]
            if let effortOverride { lines.append(String(localized: "思考强度：\(AgentModels.effortLabel(effortOverride))")) }
            if !allowedTools.isEmpty { lines.append(String(localized: "已允许：\(allowedTools.joined(separator: "、"))")) }
            notice(lines.joined(separator: "\n"))
            return true
        case "diff":
            showDiff()
            return true
        case "pr":
            showPullRequest()
            return true
        case "model", "effort":
            items.removeLast() // the command bubble; the picker or the notice says what happened
            if arguments.isEmpty {
                showingModelPicker = true
            } else if name == "model" {
                chooseModel(arguments)
            } else if AgentModels.efforts(for: kind).contains(arguments.lowercased()) {
                chooseEffort(arguments.lowercased())
            } else {
                notice(String(localized: "思考强度可以是：\(AgentModels.efforts(for: kind).joined(separator: "、"))"))
            }
            return true
        default:
            break
        }

        guard kind == .codex else { return false }
        switch name {
        case "review":
            start(arguments, action: .review)
        case "init":
            start(AgentCommands.codexInitPrompt)
        case "compact":
            guard sessionID != nil else {
                notice(String(localized: "还没有对话内容可以压缩。"))
                return true
            }
            start("", action: .compact)
        default:
            if let command = commands.first(where: { $0.name == name }), case .codexPrompt(let path) = command.action {
                expandPrompt(at: path, arguments: arguments)
            } else {
                notice(String(localized: "Codex 没有 /\(name) 这个命令。输入 / 查看可用的命令。"))
            }
        }
        return true
    }

    func notice(_ text: String) {
        items.append(AgentItem(id: UUID().uuidString, kind: .notice(text, isError: false)))
    }

    func showDiff() {
        let id = UUID().uuidString
        var tool = AgentTool(name: "diff", symbol: "plus.forwardslash.minus", title: String(localized: "未提交的改动"), subject: cwd)
        items.append(AgentItem(id: id, kind: .tool(tool)))
        Task {
            do {
                let output = try await connection.capture(AgentScripts.gitDiff(cwd: cwd), timeout: 30)
                if output.contains("@@NOTGIT") {
                    tool.output = String(localized: "这个目录不是 git 仓库。")
                    tool.state = .failed
                } else {
                    let stat = output.components(separatedBy: "@@DIFF").first?.replacingOccurrences(of: "@@STAT", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let diff = output.components(separatedBy: "@@DIFF").dropFirst().joined().trimmingCharacters(in: .whitespacesAndNewlines)
                    tool.subject = stat.isEmpty ? String(localized: "没有改动") : String(localized: "\(stat.split(separator: "\n").count) 个文件有改动")
                    tool.body = diff.isEmpty ? nil : diff.clipped(to: 20000)
                    tool.isDiff = true
                    tool.output = stat.isEmpty ? nil : stat
                    tool.state = .done
                }
            } catch {
                tool.output = TerminalSession.describe(error)
                tool.state = .failed
            }
            if let index = items.firstIndex(where: { $0.id == id }) { items[index].kind = .tool(tool) }
        }
    }

    func showPullRequest() {
        let id = UUID().uuidString
        var tool = AgentTool(name: "pr", symbol: "arrow.triangle.pull", title: String(localized: "拉取请求"), subject: "")
        items.append(AgentItem(id: id, kind: .tool(tool)))
        Task {
            do {
                let output = try await connection.capture(AgentScripts.pullRequest(cwd: cwd), timeout: 30)
                if output.contains("@@NOTGIT") {
                    tool.output = String(localized: "这个目录不是 git 仓库。")
                    tool.state = .failed
                } else if output.contains("@@NOGH") {
                    tool.output = String(localized: "这台电脑上没有安装 gh（GitHub CLI）。")
                    tool.state = .failed
                } else if output.contains("@@NOAUTH") {
                    tool.output = String(localized: "gh 还没登录，先在电脑上跑 gh auth login。")
                    tool.state = .failed
                } else if output.contains("@@NOPR") {
                    tool.output = String(localized: "这个分支还没有拉取请求。")
                    tool.state = .done
                } else if let summary = PullRequestSummary(json: output) {
                    tool.subject = "#\(summary.number) · \(summary.title)"
                    tool.body = summary.body
                    tool.state = summary.failing.isEmpty ? .done : .failed
                    if !summary.failing.isEmpty {
                        items.append(AgentItem(id: UUID().uuidString,
                                               kind: .action(String(localized: "把失败的检查交给 agent"),
                                                             prompt: summary.agentPrompt)))
                    }
                } else {
                    tool.output = String(localized: "没能读懂 gh 的输出。")
                    tool.state = .failed
                }
            } catch {
                tool.output = TerminalSession.describe(error)
                tool.state = .failed
            }
            if let index = items.firstIndex(where: { $0.id == id }) { items[index].kind = .tool(tool) }
        }
    }

    func expandPrompt(at path: String, arguments: String) {
        isRunning = true
        Task {
            do {
                let template = try await connection.capture(AgentScripts.readFile(path), timeout: 20)
                isRunning = false
                start(AgentCommands.expandCodexPrompt(template, arguments: arguments))
            } catch {
                isRunning = false
                items.append(AgentItem(id: UUID().uuidString, kind: .notice(String(localized: "读取提示词失败：\(TerminalSession.describe(error))"), isError: true)))
            }
        }
    }
}
