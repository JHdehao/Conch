import Foundation

/// The `/commands` each agent offers, and the ones Conch handles itself.
enum AgentCommands {
    /// Handled by Conch for both agents.
    static let local: [AgentSlashCommand] = [
        AgentSlashCommand(name: "resume", description: String(localized: "继续这个项目里之前的对话"), action: .local),
        AgentSlashCommand(name: "new", description: String(localized: "在同一个项目里开始新对话"), action: .local),
        AgentSlashCommand(name: "clear", description: String(localized: "开始新对话（同 /new）"), action: .local),
        AgentSlashCommand(name: "diff", description: String(localized: "查看项目里还没提交的改动"), action: .local),
        AgentSlashCommand(name: "pr", description: String(localized: "查看当前分支的拉取请求与检查状态"), action: .local),
        AgentSlashCommand(name: "status", description: String(localized: "查看当前对话的会话、模型、权限模式"), action: .local),
    ]

    /// Open Conch's picker; `/model 名称` and `/effort 级别` still work typed out.
    static let modelCommands: [AgentSlashCommand] = [
        AgentSlashCommand(name: "model", description: String(localized: "选择模型"), action: .local),
        AgentSlashCommand(name: "effort", description: String(localized: "选择思考强度"), action: .local),
    ]

    /// Chinese descriptions for Claude Code's common commands; anything else it
    /// reports (skills, custom commands) is listed with a generic label.
    private static let claudeDescriptions: [String: String] = [
        "compact": String(localized: "压缩对话上下文，腾出空间继续聊"),
        "context": String(localized: "查看上下文用了多少"),
        "usage": String(localized: "查看本次会话的花费和用量"),
        "cost": String(localized: "查看本次会话的花费和用量"),
        "model": String(localized: "选择模型"),
        "init": String(localized: "分析项目并生成 CLAUDE.md"),
        "review": String(localized: "审查代码改动"),
        "code-review": String(localized: "审查当前的代码改动"),
        "security-review": String(localized: "对当前改动做安全审查"),
        "simplify": String(localized: "检查改动里能简化、复用的地方并修改"),
        "debug": String(localized: "帮你排查一个问题"),
        "verify": String(localized: "验证改动是否真的生效"),
        "effort": String(localized: "选择思考强度"),
        "recap": String(localized: "总结这次对话"),
        "insights": String(localized: "分析使用情况"),
        "goal": String(localized: "设定一个持续追踪的目标"),
        "agents": String(localized: "查看可用的子代理"),
        "list-agents": String(localized: "列出正在运行的子代理"),
        "mcp": String(localized: "查看 MCP 服务器"),
        "rename": String(localized: "重命名这个会话"),
        "output-style": String(localized: "切换回复风格"),
        "batch": String(localized: "批量执行一组任务"),
        "loop": String(localized: "按间隔重复执行一个任务"),
        "schedule": String(localized: "创建定时任务"),
        "ultrareview": String(localized: "云端多代理深度审查（收费）"),
        "run": String(localized: "运行项目看改动效果"),
        "advisor": String(localized: "请更强的模型给建议"),
        "fast": String(localized: "切换快速模式"),
    ]

    /// Commands that only make sense in Claude Code's interactive terminal UI.
    private static let claudeHidden: Set<String> = ["config", "heapdump", "color", "focus", "doctor", "reload-plugins",
                                                    "exit", "quit", "vim", "terminal-setup", "theme", "login", "logout"]

    /// Most-used first; the rest keep Claude Code's own order.
    private static let claudePriority = ["compact", "context", "usage", "model", "init", "review", "code-review",
                                         "security-review", "simplify", "debug", "verify", "recap", "effort", "cost"]

    static func claude(names: [String], skills: [String]) -> [AgentSlashCommand] {
        let skillSet = Set(skills)
        let visible = names.filter { !claudeHidden.contains($0) && !$0.hasPrefix("__") && !["clear", "new", "status", "diff", "resume"].contains($0) }
        let ranked = claudePriority.filter(visible.contains)
            + visible.filter { !claudePriority.contains($0) && !skillSet.contains($0) }
            + visible.filter { !claudePriority.contains($0) && skillSet.contains($0) }
        let remote = ranked
            .filter { !["model", "effort"].contains($0) }
            .map { name in
                AgentSlashCommand(name: name, description: claudeDescriptions[name] ?? (skillSet.contains(name) ? String(localized: "技能") : String(localized: "命令")),
                                  takesArguments: skillSet.contains(name))
            }
        // /model is the most used, so it leads.
        return modelCommands + local + remote
    }

    /// Before Claude Code has reported its own list on this computer.
    static let claudeFallback = claude(names: ["compact", "context", "usage", "model", "init", "security-review", "recap"], skills: [])

    static let codexBuiltins: [AgentSlashCommand] = [
        AgentSlashCommand(name: "review", description: String(localized: "让 Codex 审查还没提交的改动；可附说明，如 /review 重点看并发"), takesArguments: true),
        AgentSlashCommand(name: "init", description: String(localized: "分析项目并生成 AGENTS.md")),
        AgentSlashCommand(name: "compact", description: String(localized: "压缩对话上下文，腾出空间继续聊"), action: .local),
    ]

    static func codex(prompts: [(name: String, description: String, path: String)]) -> [AgentSlashCommand] {
        modelCommands + local + codexBuiltins + prompts.map {
            AgentSlashCommand(name: "prompts:\($0.name)", description: $0.description.isEmpty ? String(localized: "自定义提示词") : $0.description,
                              action: .codexPrompt(path: $0.path), takesArguments: true)
        }
    }

    private static let agyDescriptions: [String: String] = [
        "plan": String(localized: "先制定分步方案再动手"),
        "compact": String(localized: "压缩对话上下文，腾出空间继续聊"),
        "goal": String(localized: "持续推进直到目标完全达成"),
        "grill-me": String(localized: "通过交互追问对齐设计方案"),
        "teamwork": String(localized: "拉起多代理团队并行协作"),
        "boost": String(localized: "深度思考与多视角严格验证"),
        "browser": String(localized: "调用内置浏览器处理网页任务"),
        "schedule": String(localized: "创建定时或一次性提醒任务"),
        "learn": String(localized: "沉淀本次经验为长期技能或规则"),
    ]

    private static let agyPriority = ["plan", "compact", "goal", "grill-me", "teamwork", "boost", "browser", "schedule", "learn"]

    static let agyFallback: [AgentSlashCommand] = agy(remote: agyPriority.map { ($0, agyDescriptions[$0] ?? "") })

    static func agy(remote: [(name: String, description: String)]) -> [AgentSlashCommand] {
        let localNames = Set((modelCommands + local).map(\.name))
        let filtered = remote.filter { !localNames.contains($0.name) && !$0.name.hasPrefix("__") }
        let byName = Dictionary(filtered.map { ($0.name, $0.description) }, uniquingKeysWith: { first, _ in first })
        let rankedNames = agyPriority.filter { byName[$0] != nil }
            + filtered.map(\.name).filter { !agyPriority.contains($0) }
        var seen: Set<String> = []
        let remoteCommands: [AgentSlashCommand] = rankedNames.compactMap { name in
            guard seen.insert(name).inserted else { return nil }
            let desc = agyDescriptions[name] ?? byName[name] ?? String(localized: "技能")
            return AgentSlashCommand(name: name, description: desc, action: .send, takesArguments: name != "compact")
        }
        return modelCommands + local + remoteCommands
    }

    static func freehand(remote: [(name: String, description: String)]) -> [AgentSlashCommand] {
        let localNames = Set((modelCommands + local).map(\.name))
        var seen: Set<String> = []
        let remoteCommands: [AgentSlashCommand] = remote.compactMap { item in
            guard !localNames.contains(item.name), seen.insert(item.name).inserted else { return nil }
            let desc = item.description.isEmpty ? String(localized: "技能") : item.description
            return AgentSlashCommand(name: item.name, description: desc, action: .send, takesArguments: true)
        }
        return modelCommands + local + remoteCommands
    }

    /// What `/init` asks Codex to do (its interactive UI has this built in).
    static let codexInitPrompt = """
    Create an AGENTS.md file at the root of this repository that serves as a guide for AI coding agents working here. \
    Explore the repository first, then cover: what the project does, how the code is laid out, the exact commands to \
    build, run, test and lint, coding conventions to follow, and any gotchas. Keep it concise and specific to this repo. \
    If an AGENTS.md already exists, improve it instead of replacing useful content.
    """

    /// Fills a Codex custom prompt's placeholders: $ARGUMENTS, $1…$9, and drops YAML front matter.
    static func expandCodexPrompt(_ template: String, arguments: String) -> String {
        var body = template
        if body.hasPrefix("---"), let end = body.range(of: "\n---", range: body.index(body.startIndex, offsetBy: 3)..<body.endIndex) {
            body = String(body[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let positional = arguments.split(separator: " ").map(String.init)
        body = body.replacingOccurrences(of: "$ARGUMENTS", with: arguments)
        for index in stride(from: 9, through: 1, by: -1) {
            body = body.replacingOccurrences(of: "$\(index)", with: index <= positional.count ? positional[index - 1] : "")
        }
        return body
    }
}

extension AgentScripts {
    /// Starts Claude Code just long enough to read its startup event (the command
    /// list); local commands don't call the API and nothing is saved to history.
    static func claudeCommands(cwd: String) -> String {
        """
        cd \(path(cwd)) 2>/dev/null
        claude -p --output-format stream-json --verbose --no-session-persistence -- /usage </dev/null 2>/dev/null | head -n 1
        """
    }

    static let codexPrompts = """
    for f in "$HOME"/.codex/prompts/*.md; do
      [ -f "$f" ] || continue
      printf '%s\\t%s\\t%s\\n' "$(basename "$f" .md)" "$(grep -m 1 '^description:' "$f" | cut -d: -f2- | sed 's/^ *//')" "$f"
    done
    """

    /// Codex's model list (from its cache of the service's models) and the
    /// model settings in config.toml. Only model lines are read from the config.
    static let codexModels = """
    f="$HOME/.codex/models_cache.json"
    if [ -f "$f" ] && command -v python3 >/dev/null 2>&1; then
    python3 - "$f" <<'PY'
    import json, sys
    try:
        models = json.load(open(sys.argv[1])).get("models", [])
    except Exception:
        sys.exit(0)
    clean = lambda s: (s or "").replace("\\t", " ").replace("\\n", " ")
    for m in models:
        if m.get("visibility") != "list":
            continue
        levels = ",".join(l.get("effort", "") for l in m.get("supported_reasoning_levels") or [])
        print("\\t".join(["@@MODEL", clean(m.get("slug")), clean(m.get("display_name")), clean(m.get("description")), levels]))
    PY
    fi
    grep -E '^[[:space:]]*model(_reasoning_effort)?[[:space:]]*=' "$HOME/.codex/config.toml" 2>/dev/null | head -n 2 | sed 's/^/@@CONFIG	/'
    """

    /// Antigravity's live model list via `agy models` (stdout is clean tab-separated `id\tName`,
    /// spinner goes to stderr) plus any saved CLI default model from settings.json.
    static let agyModels = """
    agy models 2>/dev/null
    if command -v python3 >/dev/null 2>&1; then
      python3 - <<'PY'
    import json, os
    for path in (
        os.path.expanduser("~/.gemini/antigravity/settings.json"),
        os.path.expanduser("~/.gemini/antigravity-cli/settings.json"),
    ):
        if not os.path.isfile(path):
            continue
        try:
            m = json.load(open(path)).get("model", "")
            if m:
                print("@@DEFAULT\\t" + m)
                break
        except Exception:
            pass
    PY
    fi
    """

    static func readFile(_ file: String) -> String {
        "cat \(ShellQuoting.quote(file))"
    }

    static func gitDiff(cwd: String) -> String {
        """
        cd \(path(cwd)) || exit 1
        git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "@@NOTGIT"; exit 0; }
        echo "@@STAT"
        git status --short | head -n 60
        echo "@@DIFF"
        git diff HEAD --no-color 2>/dev/null | head -n 1500
        """
    }

    /// A branch and folder name for a worktree: letters, digits and single dashes.
    /// Works for Chinese task names too, since git refs accept them.
    static func worktreeSlug(_ raw: String) -> String {
        var slug = ""
        var lastWasDash = false
        for character in raw.lowercased() {
            if character.isLetter || character.isNumber {
                slug.append(character)
                lastWasDash = false
            } else if !lastWasDash {
                slug.append("-")
                lastWasDash = true
            }
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.isEmpty { slug = "task" }
        return String(slug.prefix(40))
    }

    /// Creates `main-repo/.worktrees/<slug>` on its own branch and reports where it is.
    /// Works from inside an existing worktree too: the new one hangs off the main
    /// checkout, and `.worktrees/` is excluded so it never shows up as a change.
    /// Outputs `@@NOTGIT`, `@@EXISTS <dir>`, `@@FAIL`, `@@ROOT <dir>`, `@@BRANCH <name>`, `@@PATH <dir>`.
    static func worktreeCreate(cwd: String, name: String) -> String {
        let branch = ShellQuoting.quote(worktreeSlug(name))
        return """
        cd \(path(cwd)) || exit 1
        git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "@@NOTGIT"; exit 0; }
        root=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "@@NOTGIT"; exit 0; }
        common=$(git rev-parse --git-common-dir 2>/dev/null)
        case "$common" in
          /*) main=$(dirname "$common") ;;
          "") main=$root ;;
          *) main=$(cd "$root" && cd "$common/.." && pwd) ;;
        esac
        [ -d "$main" ] || main=$root
        branch=\(branch)
        dir="$main/.worktrees/$branch"
        if [ -e "$dir" ]; then echo "@@EXISTS $dir"; exit 0; fi
        mkdir -p "$main/.worktrees" 2>/dev/null
        if [ -d "$main/.git/info" ]; then
          grep -qxF '.worktrees/' "$main/.git/info/exclude" 2>/dev/null || printf '%s\\n' '.worktrees/' >> "$main/.git/info/exclude" 2>/dev/null
        fi
        if git show-ref --verify --quiet "refs/heads/$branch"; then
          git worktree add "$dir" "$branch" >/dev/null 2>&1
        else
          base=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
          [ "$base" = "HEAD" ] && base=""
          git worktree add -b "$branch" "$dir" ${base:+"$base"} >/dev/null 2>&1
        fi
        [ -d "$dir" ] || { echo "@@FAIL"; exit 0; }
        echo "@@ROOT $main"
        echo "@@BRANCH $branch"
        echo "@@PATH $dir"
        """
    }

    /// The repository's worktrees, as `git worktree list --porcelain` prints them.
    static func worktreeList(cwd: String) -> String {
        """
        cd \(path(cwd)) || exit 1
        git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "@@NOTGIT"; exit 0; }
        git worktree list --porcelain 2>/dev/null
        """
    }

    /// Removes a worktree Conch made, and nothing else: the path must sit under a
    /// `.worktrees/` folder. Outputs `@@NOTGIT`, `@@REFUSE`, `@@REMOVED <dir>`, `@@FAIL`.
    static func worktreeRemove(cwd: String, path target: String) -> String {
        """
        cd \(path(cwd)) || exit 1
        git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "@@NOTGIT"; exit 0; }
        root=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "@@NOTGIT"; exit 0; }
        common=$(git rev-parse --git-common-dir 2>/dev/null)
        case "$common" in
          /*) main=$(dirname "$common") ;;
          "") main=$root ;;
          *) main=$(cd "$root" && cd "$common/.." && pwd -P) ;;
        esac
        [ -d "$main" ] || main=$root
        main=$(cd "$main" && pwd -P) || { echo "@@FAIL"; exit 0; }
        target=\(ShellQuoting.quote(target))
        case "$target" in
          */.worktrees/?*) ;;
          *) echo "@@REFUSE"; exit 0 ;;
        esac
        [ ! -L "$target" ] || { echo "@@REFUSE"; exit 0; }
        parent=$(cd "$(dirname "$target")" 2>/dev/null && pwd -P) || { echo "@@REFUSE"; exit 0; }
        leaf=$(basename "$target")
        case "$leaf" in ""|.|..) echo "@@REFUSE"; exit 0 ;; esac
        [ ! -L "$parent/$leaf" ] || { echo "@@REFUSE"; exit 0; }
        [ "$parent" = "$main/.worktrees" ] || { echo "@@REFUSE"; exit 0; }
        dir="$parent/$leaf"
        if git worktree remove "$dir" >/dev/null 2>&1; then
          echo "@@REMOVED $dir"
        else
          echo "@@FAIL"
        fi
        """
    }

    /// The current branch's pull request and its checks, as JSON for the app to render.
    /// Outputs `@@NOTGIT`, `@@NOGH`, `@@NOPR`, or gh's JSON.
    /// 把工作树的提交合并回主检出（不再问冲突怎么解：冲突就原样回报给用户）。
    /// 合并成功后可顺手删掉工作树。
    static func worktreeMerge(cwd: String, path: String, remove: Bool) -> String {
        var script = """
        cd \(self.path(cwd)) || { echo "@@NODIR"; exit 0; }
        git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "@@NOTGIT"; exit 0; }
        commit=$(git -C \(self.path(path)) rev-parse HEAD 2>/dev/null) || { echo "@@NOREPO"; exit 0; }
        merged=0
        if [ "$commit" = "$(git rev-parse HEAD)" ]; then
          echo "@@SAME"
        else
          out=$(git merge --no-edit "$commit" 2>&1)
          if [ $? -ne 0 ]; then
            echo "@@CONFLICT"
            printf '%s\\n' "$out"
            echo "@@DONE"
            exit 0
          fi
          echo "@@MERGED"
          merged=1
        fi
        """
        if remove {
            script += "\nif [ \"$merged\" = \"1\" ] && git worktree remove --force \(self.path(path)) 2>/dev/null; then echo \"@@REMOVED\"; else echo \"@@KEEP\"; fi\n"
        }
        script += "echo \"@@DONE\"\n"
        return script
    }

    /// 工作树与主线的差异：优先 origin/HEAD，退到 main / master。
    static func worktreeDiff(path: String) -> String {
        """
        cd \(self.path(path)) || { echo "@@NODIR"; exit 0; }
        git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "@@NOTGIT"; exit 0; }
        base=""
        for b in $(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) main master; do
          if git rev-parse --verify --quiet "$b" >/dev/null 2>&1; then base="$b"; break; fi
        done
        [ -z "$base" ] && { echo "@@NOBASE"; exit 0; }
        out=$(git diff "$base...HEAD" 2>/dev/null)
        if [ -z "$out" ]; then echo "@@EMPTY $base"; exit 0; fi
        echo "@@BASE $base"
        printf '%s\n' "$out"
        echo "@@DONE"
        """
    }

    static func pullRequest(cwd: String) -> String {
        """
        cd \(path(cwd)) || exit 1
        git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "@@NOTGIT"; exit 0; }
        command -v gh >/dev/null 2>&1 || { echo "@@NOGH"; exit 0; }
        out=$(gh pr view --json number,title,state,isDraft,url,headRefName,reviewDecision,mergeStateStatus,statusCheckRollup 2>/dev/null)
        if [ -n "$out" ]; then
          printf '%s\n' "$out"
        elif gh auth status >/dev/null 2>&1; then
          echo "@@NOPR"
        else
          echo "@@NOAUTH"
        fi
        """
    }
}

// MARK: - 跨会话全文搜索

extension AgentScripts {
    /// 在过去的会话记录里找内容：只读日志文件，用 python 拆开 JSONL 再找，
    /// 命中返回 `@@HIT	<JSON 路径>	<JSON 片段>`，每份记录最多三条。
    static func sessionSearch(query: String, paths: [String]) -> String {
        let listing = Data(paths.joined(separator: "\n").utf8).base64EncodedString()
        return """
        if ! command -v python3 >/dev/null 2>&1; then echo "@@NOPY"; exit 0; fi
        d=$(mktemp -d 2>/dev/null) || d=/tmp/conch-search-$$
        printf %s \(listing) | base64 -d > "$d/paths"
        python3 - "$d/paths" <<'PY'
        import json, sys
        q = "\(jsonBody(query))"
        ql = q.lower()
        skip = {"uuid", "parentUuid", "sessionId", "cwd", "path", "gitBranch", "version",
                "timestamp", "id", "requestId", "messageId", "tool_use_id", "toolUseID", "model"}
        def walk(v):
            if isinstance(v, str):
                yield v
            elif isinstance(v, list):
                for x in v:
                    yield from walk(x)
            elif isinstance(v, dict):
                for k, x in v.items():
                    if k in skip:
                        continue
                    yield from walk(x)
        for path in open(sys.argv[1], encoding="utf-8", errors="replace"):
            path = path.strip()
            if not path:
                continue
            try:
                f = open(path, encoding="utf-8", errors="replace")
            except OSError:
                continue
            hits = 0
            seen = set()
            for line in f:
                found = None
                try:
                    obj = json.loads(line)
                except Exception:
                    if ql in line.lower():
                        found = line
                else:
                    for s in walk(obj):
                        k = s.lower().find(ql)
                        if k >= 0:
                            start = max(0, k - 60)
                            end = min(len(s), k + len(q) + 160)
                            found = ("…" if start > 0 else "") + s[start:end].replace("\\n", " ") + ("…" if end < len(s) else "")
                            break
                if found is not None:
                    print("@@HIT\\t%s\\t%s" % (json.dumps(path), json.dumps(found, ensure_ascii=False)))
                    hits += 1
                    if hits >= 3:
                        break
            f.close()
        PY
        rm -rf "$d"
        echo "@@DONE"
        """
    }
}

extension AgentItem {
    /// 这条消息里命中查询的片段，前后各截一点；不命中返回 nil。
    func searchSnippet(_ query: String, context: Int = 60) -> String? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        var texts: [String] = []
        switch kind {
        case .user(let text), .text(let text), .thinking(let text), .notice(let text, _), .action(let text, _):
            texts = [text]
        case .tool(let tool):
            texts = [tool.title, tool.subject, tool.body ?? "", tool.output ?? ""]
        case .attachments:
            texts = []
        }
        for text in texts {
            guard let range = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) else { continue }
            let lower = text.distance(from: text.startIndex, to: range.lowerBound)
            let upper = text.distance(from: text.startIndex, to: range.upperBound)
            let start = max(0, lower - context)
            let end = min(text.count, upper + context)
            let from = text.index(text.startIndex, offsetBy: start)
            let to = text.index(text.startIndex, offsetBy: end)
            let body = text[from..<to].replacingOccurrences(of: "\n", with: " ")
            return (start > 0 ? "…" : "") + body + (end < text.count ? "…" : "")
        }
        return nil
    }
}
