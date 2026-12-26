import Foundation

/// Driver for single-turn headless CLIs (`pi`, `dsh`) without mid-turn stdin pipes or model catalogs.
struct SimpleCLIDriver: AgentDriver {
    let kind: AgentKind

    var capabilities: AgentCapabilities {
        AgentCapabilities(
            acceptsMidTurnInput: false,
            supportsModelPicker: false,
            supportedModes: [.claudeAuto, .claudeBypass],
            defaultMode: .claudeAuto,
            supportedEfforts: [],
            usageFileIDs: [kind == .dsh ? "deepseek" : kind.rawValue],
            customModelFooter: "填该工具支持的模型名称。"
        )
    }

    func buildCommand(_ run: AgentScripts.Run) -> String {
        let prompt = run.sessionID == nil || run.sessionID?.isEmpty == true
            ? AgentScripts.clientPreamble(run.prompt)
            : run.prompt
        let arguments: [String]
        if kind == .pi {
            var args = ["pi"]
            if let id = run.sessionID { args += ["--session-id", id] }
            if run.mode == .claudeBypass { args.append("--approve") }
            args += ["--mode", "json", "--print", prompt]
            arguments = args
        } else {
            arguments = ["dsh", "--profile", "headless", prompt]
        }
        return arguments.map(ShellQuoting.quote).joined(separator: " ")
    }

    func makeParser() -> any AgentLineParser {
        kind == .pi ? PiStreamParser() : DshTextParser()
    }
}
