import Foundation

/// Static capabilities and UI metadata declared by an agent driver.
struct AgentCapabilities: Sendable {
    /// Whether the running CLI keeps stdin open for mid-turn messages (stream-json / JSON-RPC).
    var acceptsMidTurnInput: Bool
    var supportsModelPicker: Bool
    var supportedModes: [AgentMode]
    var defaultMode: AgentMode
    var supportedEfforts: [String]
    var usageFileIDs: [String]
    var customModelFooter: String
}

/// Encapsulates all agent-specific behavior (CLI invocation, scripts, stream/history parsing,
/// model catalog, and slash commands) so adding or refining an agent touches a single Driver file.
protocol AgentDriver: Sendable {
    var kind: AgentKind { get }
    var capabilities: AgentCapabilities { get }

    /// Full quoted shell command executed inside the detached supervisor script.
    func buildCommand(_ run: AgentScripts.Run) -> String
    /// Shell snippet starting `command` in the background with appropriate stdin/stdout/stderr wiring.
    func launchCommandLine(command: String) -> String
    /// Optional shell snippet run at the top of `run.sh` before `cd` (e.g. `AGY_DIR` detection).
    func supervisorPrelude() -> String
    /// Optional shell snippet run after `wait $pid` and before writing `$d/exit` (e.g. Freehand `conch_meta`).
    func postRunHookScript() -> String

    func makeParser() -> any AgentLineParser

    func sessionListScript(limit: Int) -> String
    func sessionDetailsScript(paths: [String]) -> String
    func historyScript(_ session: AgentSessionSummary) -> String
    func parseHistory(_ lines: [Substring]) -> (items: [AgentItem], context: AgentContextUsage?)

    @MainActor func modelOptions(hub: AgentHub, hostID: UUID) -> [AgentModelOption]
    @MainActor func defaultModel(hub: AgentHub, hostID: UUID) -> String?
    @MainActor func defaultEffort(hub: AgentHub, hostID: UUID) -> String?
    @MainActor func loadModels(for conversation: AgentConversation, hub: AgentHub) async

    @MainActor func slashCommands(hub: AgentHub, hostID: UUID) -> [AgentSlashCommand]
    @MainActor func loadSlashCommands(for conversation: AgentConversation, hub: AgentHub) async
}

extension AgentDriver {
    static var mtimeSnippet: String {
        #"m=$(date -r "$f" +%s 2>/dev/null || stat -c %Y "$f" 2>/dev/null)"#
    }

    static var stripImagesSnippet: String {
        #"LC_ALL=C sed -E 's|"[A-Za-z0-9+/=]{250}[A-Za-z0-9+/=]*"|""|g'"#
    }

    func launchCommandLine(command: String) -> String {
        #"\#(command) </dev/null >>"$d/out" 2>"$d/err" &"#
    }

    func supervisorPrelude() -> String { "" }
    func postRunHookScript() -> String { "" }

    func sessionListScript(limit: Int) -> String { "true" }
    func sessionDetailsScript(paths: [String]) -> String { "true" }
    func historyScript(_ session: AgentSessionSummary) -> String { "true" }
    func parseHistory(_ lines: [Substring]) -> (items: [AgentItem], context: AgentContextUsage?) { ([], nil) }

    @MainActor func modelOptions(hub: AgentHub, hostID: UUID) -> [AgentModelOption] { [] }
    @MainActor func defaultModel(hub: AgentHub, hostID: UUID) -> String? { nil }
    @MainActor func defaultEffort(hub: AgentHub, hostID: UUID) -> String? { nil }
    @MainActor func loadModels(for conversation: AgentConversation, hub: AgentHub) async {}

    @MainActor func slashCommands(hub: AgentHub, hostID: UUID) -> [AgentSlashCommand] { [] }
    @MainActor func loadSlashCommands(for conversation: AgentConversation, hub: AgentHub) async {}
}

/// Central registry mapping `AgentKind` to its concrete `AgentDriver` implementation.
enum AgentDriverRegistry {
    private static let claude = ClaudeDriver()
    private static let codex = CodexDriver()
    private static let agy = AgyDriver()
    private static let freehand = FreehandDriver()
    private static let pi = SimpleCLIDriver(kind: .pi)
    private static let dsh = SimpleCLIDriver(kind: .dsh)

    static func driver(for kind: AgentKind) -> any AgentDriver {
        switch kind {
        case .claude: claude
        case .codex: codex
        case .agy: agy
        case .freehand: freehand
        case .pi: pi
        case .dsh: dsh
        }
    }
}

extension AgentKind {
    var driver: any AgentDriver { AgentDriverRegistry.driver(for: self) }
}
