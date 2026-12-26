import SwiftUI

/// Jump to any open conversation or past session by typing a few letters: the
/// phone-sized answer to scrolling three lists on a small screen.
struct AgentQuickOpen: View {
    let hosts: [Host]
    let onConversation: (UUID) -> Void
    let onSession: (AgentSessionSummary, Host) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// 聊天记录（消息内容）的远端检索结果与进度。
    @State private var hits: [SessionHit] = []
    @State private var searchingRemote = false
    @State private var searched = ""
    private let hub = AgentHub.shared

    private var trimmed: String { query.trimmingCharacters(in: .whitespaces) }

    private var openMatches: [AgentConversation] {
        let all = hub.conversations
        guard !trimmed.isEmpty else { return Array(all.prefix(8)) }
        return all.filter { conversation in
            matches(conversation.title) || matches(conversation.cwd)
                || matches(conversation.projectName) || matches(conversation.target.title)
        }
    }

    private var recentMatches: [(session: AgentSessionSummary, host: Host)] {
        let all = hub.recentSessions(limit: 200).compactMap { entry -> (session: AgentSessionSummary, host: Host)? in
            guard let host = hosts.first(where: { $0.id == entry.hostID }) else { return nil }
            return (entry.session, host)
        }
        guard !trimmed.isEmpty else { return Array(all.prefix(15)) }
        return all.filter { entry in
            matches(entry.session.title) || matches(entry.session.cwd)
                || matches((entry.session.cwd as NSString).lastPathComponent)
                || matches(entry.host.displayName)
        }
    }

    /// 打开着的对话里，内容命中的（标题已经列出来的就不重复）。
    private var contentMatches: [ConversationHit] {
        guard trimmed.count >= 2 else { return [] }
        let titled = Set(openMatches.map(\.id))
        return hub.conversations.compactMap { conversation in
            guard !titled.contains(conversation.id),
                  let snippet = conversation.items.reversed().lazy.compactMap({ $0.searchSnippet(trimmed) }).first else { return nil }
            return ConversationHit(conversation: conversation, snippet: snippet)
        }
    }

    private func matches(_ text: String) -> Bool {
        !trimmed.isEmpty && text.localizedCaseInsensitiveContains(trimmed)
    }

    var body: some View {
        NavigationStack {
            List {
                if !openMatches.isEmpty {
                    Section("打开的对话") {
                        ForEach(openMatches) { conversation in
                            Button {
                                onConversation(conversation.id)
                                dismiss()
                            } label: {
                                row(
                                    symbol: conversation.kind.symbol,
                                    title: conversation.title,
                                    subtitle: "\(conversation.target.title) · \(conversation.projectName)"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .conchCard()
                }
                if !recentMatches.isEmpty {
                    Section("最近") {
                        ForEach(recentMatches, id: \.session.id) { entry in
                            Button {
                                onSession(entry.session, entry.host)
                                dismiss()
                            } label: {
                                row(
                                    symbol: entry.session.kind.symbol,
                                    title: entry.session.title,
                                    subtitle: "\(entry.host.displayName) · \((entry.session.cwd as NSString).lastPathComponent)"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .conchCard()
                }
                if !contentMatches.isEmpty {
                    Section("对话内容") {
                        ForEach(contentMatches) { hit in
                            Button {
                                onConversation(hit.conversation.id)
                                dismiss()
                            } label: {
                                row(
                                    symbol: hit.conversation.kind.symbol,
                                    title: hit.conversation.title,
                                    subtitle: hit.snippet,
                                    note: "\(hit.conversation.target.title) · \(hit.conversation.projectName)"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .conchCard()
                }
                if searchingRemote || !hits.isEmpty {
                    Section("聊天记录") {
                        ForEach(hits) { hit in
                            Button {
                                onSession(hit.session, hit.host)
                                dismiss()
                            } label: {
                                row(
                                    symbol: hit.session.kind.symbol,
                                    title: hit.session.title,
                                    subtitle: hit.snippet,
                                    note: "\(hit.host.displayName) · \((hit.session.cwd as NSString).lastPathComponent)"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        if searchingRemote {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在聊天记录里查找…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .conchCard()
                }
                if openMatches.isEmpty, recentMatches.isEmpty, contentMatches.isEmpty, hits.isEmpty, !searchingRemote {
                    ContentUnavailableView(
                        trimmed.count >= 2 ? "没有匹配的会话或内容" : "没有匹配的会话",
                        systemImage: "magnifyingglass"
                    )
                }
            }
            .searchable(text: $query, placement: .automatic, prompt: "搜索对话、项目、聊天记录")
            .navigationTitle("快速打开")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task(id: trimmed) {
                hits = []
                searched = ""
                searchingRemote = false
                guard trimmed.count >= 2 else { return }
                // 打字期间别每敲一个字就连一次电脑。
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                await searchRemote(trimmed)
            }
        }
    }

    private func row(symbol: String, title: String, subtitle: String, note: String? = nil) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 26)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1)
                Text(SearchHighlight.apply(trimmed, to: subtitle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(note == nil ? 1 : 2)
                    .truncationMode(.middle)
                if let note {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    // MARK: 内容检索

    private struct ConversationHit: Identifiable {
        let conversation: AgentConversation
        let snippet: String
        var id: UUID { conversation.id }
    }

    private struct SessionHit: Identifiable {
        let session: AgentSessionSummary
        let host: Host
        let snippet: String
        var id: String { session.path + "\u{0}" + snippet }
    }

    /// 在缓存的最近会话里远端找内容：每个电脑一批、每台最多 20 份记录，顺序跑，别同时敲一堆连接。
    @MainActor
    private func searchRemote(_ query: String) async {
        let recent = hub.recentSessions(limit: 200)
        guard !recent.isEmpty else { return }
        searchingRemote = true
        defer { searchingRemote = false }
        var grouped: [UUID: [AgentSessionSummary]] = [:]
        for entry in recent { grouped[entry.hostID, default: []].append(entry.session) }
        var found: [SessionHit] = []
        for (hostID, sessions) in grouped {
            guard !Task.isCancelled, let host = hosts.first(where: { $0.id == hostID }) else { continue }
            let batch = Array(sessions.prefix(20))
            let byPath = Dictionary(batch.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            let connection = hub.connection(for: ConnectionTarget(host: host))
            guard let output = try? await connection.capture(AgentScripts.sessionSearch(query: query, paths: batch.map(\.path)), timeout: 30, limit: 300_000) else { continue }
            for line in output.components(separatedBy: "\n") {
                guard line.hasPrefix("@@HIT\t") else { continue }
                let fields = line.components(separatedBy: "\t")
                guard fields.count >= 3,
                      let path = Self.decodeJSONString(fields[1]),
                      let snippet = Self.decodeJSONString(fields[2]),
                      let session = byPath[path] else { continue }
                found.append(SessionHit(session: session, host: host, snippet: snippet))
            }
        }
        guard !Task.isCancelled, query == trimmed else { return }
        // 同一句提醒会在日志里出现很多次：片段相同就只留一条。
        var seen = Set<String>()
        hits = found.filter { seen.insert($0.snippet).inserted }.prefix(40).map { $0 }
        searched = query
    }

    private static func decodeJSONString(_ raw: String) -> String? {
        try? JSONDecoder().decode(String.self, from: Data(raw.utf8))
    }
}
