import Foundation

struct CodexDriver: AgentDriver {
    let kind: AgentKind = .codex

    let capabilities = AgentCapabilities(
        acceptsMidTurnInput: true,
        supportsModelPicker: true,
        supportedModes: [.codexReadOnly, .codexPlan, .codexWorkspaceWrite, .codexAuto, .codexFullAccess],
        defaultMode: .codexAuto,
        supportedEfforts: ["minimal", "low", "medium", "high", "xhigh"],
        usageFileIDs: ["codex"],
        customModelFooter: "填 ~/.codex/config.toml 里所用服务支持的任意模型名。"
    )

    func buildCommand(_ run: AgentScripts.Run) -> String {
        ["codex", "app-server"].map(ShellQuoting.quote).joined(separator: " ")
    }

    func launchCommandLine(command: String) -> String {
        #"\#(command) <"$d/in" >>"$d/out" 2>"$d/err" &"#
    }

    func makeParser() -> any AgentLineParser {
        ClaudeStreamParser()
    }

    func sessionListScript(limit: Int) -> String {
        """
        ls -t "$HOME"/.codex/sessions/*/*/*/rollout-*.jsonl 2>/dev/null | head -n \(limit) | while IFS= read -r f; do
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
          printf 'C\\t%s\\n' "$(head -n 1 "$f" | grep -o '"cwd":"[^"]*"' | head -n 1)"
          u=$(grep -o '"role":"user","content":\\[{"type":"input_text","text":"[^<"][^"]\\{0,200\\}' "$f" | grep -v -e '"text":"# AGENTS.md instructions' -e 'INSTRUCTIONS>' -e 'You have a way to give a user' | head -n 1 | sed 's/^.*"text":"/"text":"/')
          case "$u" in *'# Files mentioned by the user'*)
            r=$(grep -m 1 -o '## My request:\\\\n[^"]\\{0,200\\}' "$f" | head -n 1)
            [ -n "$r" ] && u="\\"text\\":\\"${r#*:\\\\n}";;
          esac
          printf 'U\\t%s\\n' "$u"
        done
        """
    }

    func historyScript(_ session: AgentSessionSummary) -> String {
        let file = ShellQuoting.quote(session.path)
        return #"LC_ALL=C grep -e '"type":"message"' -e '"type":"function_call' -e '"type":"custom_tool_call' \#(file) | grep -v '"role":"developer"' | tail -n 600 | "#
            + Self.stripImagesSnippet
            + #" | if command -v gzip >/dev/null 2>&1; then gzip -c; else cat; fi"#
    }

    func parseHistory(_ lines: [Substring]) -> (items: [AgentItem], context: AgentContextUsage?) {
        (CodexRollout.history(lines), nil)
    }

    @MainActor func modelOptions(hub: AgentHub, hostID: UUID) -> [AgentModelOption] {
        hub.codexModels[hostID] ?? []
    }

    @MainActor func defaultModel(hub: AgentHub, hostID: UUID) -> String? {
        hub.codexDefaultModel[hostID]
    }

    @MainActor func defaultEffort(hub: AgentHub, hostID: UUID) -> String? {
        hub.codexDefaultEffort[hostID]
    }

    @MainActor func loadModels(for conversation: AgentConversation, hub: AgentHub) async {
        await hub.loadCodexModels(for: conversation)
    }

    @MainActor func slashCommands(hub: AgentHub, hostID: UUID) -> [AgentSlashCommand] {
        AgentCommands.codex(prompts: hub.codexPrompts(for: hostID))
    }

    @MainActor func loadSlashCommands(for conversation: AgentConversation, hub: AgentHub) async {
        await hub.loadCodexPrompts(for: conversation)
    }
}
