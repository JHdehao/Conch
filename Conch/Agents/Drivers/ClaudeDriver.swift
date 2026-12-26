import Foundation

struct ClaudeDriver: AgentDriver {
    let kind: AgentKind = .claude

    let capabilities = AgentCapabilities(
        acceptsMidTurnInput: true,
        supportsModelPicker: true,
        supportedModes: [.claudeDefault, .claudeAuto, .claudeAcceptEdits, .claudePlan, .claudeBypass],
        defaultMode: .claudeAuto,
        supportedEfforts: ["low", "medium", "high", "xhigh", "max"],
        usageFileIDs: ["claude"],
        customModelFooter: "也可以填完整的模型名，比如接入其他服务时用的名称。"
    )

    func buildCommand(_ run: AgentScripts.Run) -> String {
        let permission = switch run.mode {
        case .claudeAuto: "auto"
        case .claudeAcceptEdits: "acceptEdits"
        case .claudePlan: "plan"
        case .claudeBypass: "bypassPermissions"
        default: "default"
        }
        var arguments = [
            "claude", "-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
            "--permission-mode", permission, "--permission-prompt-tool", "stdio",
        ]
        if let id = run.sessionID { arguments += ["--resume", id] }
        if let model = run.model, !model.isEmpty { arguments += ["--model", model] }
        if let effort = run.effort, !effort.isEmpty { arguments += ["--effort", effort] }
        if let folder = run.uploadFolder { arguments += ["--add-dir=" + folder] }
        if !run.allowedTools.isEmpty { arguments += ["--allowedTools"] + run.allowedTools }
        if run.promptSuggestions { arguments.append("--prompt-suggestions") }
        arguments += ["--append-system-prompt", AgentScripts.phoneClientPrompt]
        arguments += ["--input-format", "stream-json", "--replay-user-messages"]
        return arguments.map(ShellQuoting.quote).joined(separator: " ")
    }

    func launchCommandLine(command: String) -> String {
        """
        sink=""
        if sed -u -n p </dev/null >/dev/null 2>&1; then sink="sed -u"; elif sed -l -n p </dev/null >/dev/null 2>&1; then sink="sed -l"; fi
        if [ -n "$sink" ] && mkfifo -m 600 "$d/o"; then
          printf %s \(Data(AgentScripts.claudeFilter.utf8).base64EncodedString()) | base64 -d > "$d/filter.sed"
          $sink -E -f "$d/filter.sed" <"$d/o" >>"$d/out" &
          filter=$!
          \(command) <"$d/in" >"$d/o" 2>&1 &
        else
          \(command) <"$d/in" >>"$d/out" 2>&1 &
        fi
        """
    }

    func makeParser() -> any AgentLineParser {
        ClaudeStreamParser()
    }

    func sessionListScript(limit: Int) -> String {
        """
        ls -t "$HOME"/.claude/projects/*/*.jsonl 2>/dev/null | head -n \(limit) | while IFS= read -r f; do
          \(Self.mtimeSnippet)
          printf '%s\\t%s\\n' "$m" "$f"
        done
        """
    }

    func sessionDetailsScript(paths: [String]) -> String {
        let quoted = paths.map(ShellQuoting.quote).joined(separator: " ")
        return """
        for f in \(quoted); do
          [ -f "$f" ] || continue
          \(Self.mtimeSnippet)
          printf '@@S\\t%s\\t%s\\n' "$m" "$f"
          printf 'C\\t%s\\n' "$(grep -m 1 -o '"cwd":"[^"]*"' "$f")"
          printf 'T\\t%s\\n' "$(grep -o '"customTitle":"[^"]*"' "$f" | tail -n 1)"
          printf 'L\\t%s\\n' "$(grep -o '"lastPrompt":"[^"]\\{0,200\\}' "$f" | tail -n 1)"
          printf 'U\\t%s\\n' "$(grep -m 1 '"type":"user"' "$f" | grep -o -e '"content":"[^"]\\{0,200\\}' -e '"text":"[^"]\\{0,200\\}' | head -n 1)"
        done
        """
    }

    func historyScript(_ session: AgentSessionSummary) -> String {
        let file = ShellQuoting.quote(session.path)
        return #"LC_ALL=C grep -e '"type":"user"' -e '"type":"assistant"' \#(file) | tail -n 500 | "#
            + Self.stripImagesSnippet
            + #" | if command -v gzip >/dev/null 2>&1; then gzip -c; else cat; fi"#
    }

    func parseHistory(_ lines: [Substring]) -> (items: [AgentItem], context: AgentContextUsage?) {
        var parser = ClaudeStreamParser(includeUserText: true)
        var items: [AgentItem] = []
        for line in lines {
            for update in parser.consume(String(line)) {
                AgentItem.apply(update, to: &items)
            }
        }
        return (items, nil)
    }

    @MainActor func modelOptions(hub: AgentHub, hostID: UUID) -> [AgentModelOption] {
        AgentModels.claude
    }

    @MainActor func slashCommands(hub: AgentHub, hostID: UUID) -> [AgentSlashCommand] {
        let defaults = UserDefaults.standard
        guard let names = defaults.stringArray(forKey: "agent.claudeCommands.\(hostID.uuidString)") else {
            return AgentCommands.claudeFallback
        }
        return AgentCommands.claude(names: names, skills: defaults.stringArray(forKey: "agent.claudeSkills.\(hostID.uuidString)") ?? [])
    }

    @MainActor func loadSlashCommands(for conversation: AgentConversation, hub: AgentHub) async {
        guard let output = try? await conversation.connection.capture(AgentScripts.claudeCommands(cwd: conversation.cwd), timeout: 40) else { return }
        var parser = ClaudeStreamParser()
        for line in output.split(separator: "\n") {
            for case .commands(let names, let skills) in parser.consume(String(line)) {
                hub.rememberClaudeCommands(names: names, skills: skills, hostID: conversation.target.hostID)
            }
        }
    }
}
