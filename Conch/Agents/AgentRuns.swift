import Foundation

/// A turn another device started and is still running on the computer
/// (AgentScripts.listRuns). This device can join it: read the log from the start
/// and write into the same input pipe.
struct ActiveRun: Identifiable, Hashable, Sendable {
    let runDir: String
    let kind: AgentKind
    let cwd: String
    let title: String
    let sessionID: String?
    let modified: Date
    let size: Int

    var id: String { runID }

    /// 归一化目录名（剥离 `~/` 与绝对家目录路径差异），用于同机与跨设备精确去重。
    var runID: String { Self.normalizedRunID(runDir) }

    static func normalizedRunID(_ path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let last = (trimmed as NSString).lastPathComponent
        return last.isEmpty ? trimmed : last
    }

    var projectName: String {
        let trimmed = cwd.count > 1 && cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
        if trimmed == "~" || trimmed.isEmpty { return String(localized: "主目录") }
        let parts = trimmed.split(separator: "/")
        if parts.count == 2, parts[0] == "home" || parts[0] == "Users" {
            return String(localized: "主目录")
        }
        let name = (trimmed as NSString).lastPathComponent
        return name.isEmpty ? String(localized: "主目录") : name
    }

    var displayTitle: String {
        title.isEmpty ? projectName : title
    }

    /// One JSON object per line, as AgentScripts.listRuns prints them.
    static func parse(_ output: String) -> [ActiveRun] {
        var runs: [ActiveRun] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let dir = object["runDir"] as? String, !dir.isEmpty,
                  let kind = (object["kind"] as? String).flatMap(AgentKind.init(rawValue:)) else { continue }
            let rawTitle = (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawSession = (object["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            runs.append(ActiveRun(runDir: dir,
                                  kind: kind,
                                  cwd: object["cwd"] as? String ?? "",
                                  title: rawTitle,
                                  sessionID: rawSession.isEmpty ? nil : rawSession,
                                  modified: Date(timeIntervalSince1970: (object["mtime"] as? NSNumber)?.doubleValue ?? 0),
                                  size: (object["size"] as? NSNumber)?.intValue ?? 0))
        }
        return runs.sorted { $0.modified > $1.modified }
    }
}

extension AgentConnection {
    /// The runs still going on the computer, newest first.
    func activeRuns(timeout: TimeInterval = 20) async throws -> [ActiveRun] {
        ActiveRun.parse(try await capture(AgentScripts.listRuns(), timeout: timeout))
    }
}
