import SwiftUI

/// 一份工作树与主线的差异，交给弹层显示。
struct WorktreeDiff: Identifiable {
    let entry: WorktreeEntry
    let base: String
    let text: String
    var id: String { entry.path }
}

/// 工作树改动：接上一批的逐行批注；那个工作区有开着的会话就能直接发回去。
private struct WorktreeDiffSheet: View {
    let diff: WorktreeDiff
    let conversationFor: (String) -> AgentConversation?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                if diff.text.isEmpty {
                    Text("和 \(diff.base) 还没有差异。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                } else {
                    AgentDiffReview(diff: diff.text, conversation: conversationFor(diff.entry.path))
                        .padding()
                }
            }
            .navigationTitle(diff.entry.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    Text(diff.base.isEmpty ? diff.entry.name : "\(diff.entry.name) · \(diff.base)…HEAD")
                        .font(.headline)
                        .lineLimit(1)
                }
            }
        }
    }
}

/// The worktrees a repository already has, so a workspace made for one task can be
/// found again (and cleaned up) without typing its path.
struct AgentWorktreePanel: View {
    let connection: AgentConnection
    let base: String
    let onOpen: (String) -> Void

    @State private var entries: [WorktreeEntry] = []
    @State private var isRepo = true
    @State private var loading = false
    @State private var error: String?
    @State private var pendingDelete: WorktreeEntry?
    /// 正在读差异的工作树路径；以及要看的那份差异。
    @State private var loadingDiff: String?
    @State private var shownDiff: WorktreeDiff?
    /// 要合并回主线的那一条；合并结果的一句话。
    @State private var pendingMerge: WorktreeEntry?
    @State private var merging: String?
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("工作树")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if loading && entries.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在读取工作树…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if !isRepo {
                Text("这个目录不是 git 仓库。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if entries.isEmpty {
                Text("还没有其他工作树。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(entries) { entry in row(entry) }
            }
            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .task(id: base) { await load() }
        .sheet(item: $shownDiff) { diff in
            WorktreeDiffSheet(diff: diff) { path in
                AgentHub.shared.conversations.first { $0.cwd == path }
            }
        }
        .confirmationDialog("删除工作树？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let entry = pendingDelete {
                    pendingDelete = nil
                    Task { await remove(entry) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(pendingDelete?.path ?? "")
        }
        .confirmationDialog("合并回主线？", isPresented: Binding(
            get: { pendingMerge != nil },
            set: { if !$0 { pendingMerge = nil } }
        ), titleVisibility: .visible, presenting: pendingMerge) { entry in
            Button("合并") {
                pendingMerge = nil
                Task { await merge(entry, remove: false) }
            }
            Button("合并并删除工作树", role: .destructive) {
                pendingMerge = nil
                Task { await merge(entry, remove: true) }
            }
            Button("取消", role: .cancel) {}
        } message: { entry in
            Text("把「\(entry.name)」的提交合并到主检出；有冲突会原样报给你，不会自动解决。")
        }
    }

    private func row(_ entry: WorktreeEntry) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Button { onOpen(entry.path) } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name)
                        .font(.callout)
                        .lineLimit(1)
                    Text(entry.branch.isEmpty ? entry.path : entry.branch)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if loadingDiff == entry.path || merging == entry.path {
                ProgressView().controlSize(.small)
            } else {
                Menu {
                    Button { Task { await loadDiff(entry) } } label: {
                        Label("看改动", systemImage: "doc.text.magnifyingglass")
                    }
                    Button { pendingMerge = entry } label: {
                        Label("合并回主线", systemImage: "arrow.triangle.merge")
                    }
                    if entry.path.contains("/.worktrees/") {
                        Button(role: .destructive) { pendingDelete = entry } label: {
                            Label("删除工作树", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.button)
                .disabled(loadingDiff != nil || merging != nil)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func load() async {
        guard !base.isEmpty else {
            entries = []
            loading = false
            return
        }
        loading = true
        error = nil
        do {
            let output = try await connection.capture(AgentScripts.worktreeList(cwd: base), timeout: 30)
            guard !Task.isCancelled else { return }
            isRepo = !output.contains("@@NOTGIT")
            entries = isRepo ? WorktreeEntry.parse(output) : []
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            self.error = TerminalSession.describe(error)
        }
        loading = false
    }

    private func merge(_ entry: WorktreeEntry, remove: Bool) async {
        guard merging == nil, loadingDiff == nil else { return }
        merging = entry.path
        notice = nil
        defer { merging = nil }
        do {
            let output = try await connection.capture(
                AgentScripts.worktreeMerge(cwd: base, path: entry.path, remove: remove), timeout: 120, limit: 300_000
            )
            if output.contains("@@NOTGIT") {
                error = String(localized: "这个目录不是 git 仓库。")
                return
            }
            if output.contains("@@NODIR") || output.contains("@@NOREPO") {
                error = String(localized: "这个工作树已经不在了。")
                await load()
                return
            }
            if output.contains("@@CONFLICT") {
                let detail = output.components(separatedBy: "\n")
                    .filter { !$0.isEmpty && !$0.hasPrefix("@@") }
                    .prefix(12)
                    .joined(separator: "\n")
                notice = String(localized: "有冲突，没有合并：") + "\n" + detail
                return
            }
            if output.contains("@@SAME") {
                notice = String(localized: "没有新提交，略过合并。")
            } else {
                notice = output.contains("@@REMOVED")
                    ? String(localized: "已合并，工作树已删除。")
                    : String(localized: "已合并。")
            }
            if remove, output.contains("@@REMOVED") { await load() }
        } catch {
            self.error = TerminalSession.describe(error)
        }
    }

    private func loadDiff(_ entry: WorktreeEntry) async {
        guard loadingDiff == nil, merging == nil else { return }
        loadingDiff = entry.path
        defer { loadingDiff = nil }
        do {
            let output = try await connection.capture(AgentScripts.worktreeDiff(path: entry.path), timeout: 60, limit: 600_000)
            if output.contains("@@NOTGIT") {
                error = String(localized: "这个工作树不是 git 仓库。")
                return
            }
            if output.contains("@@NOBASE") {
                error = String(localized: "找不到主分支（main / master）。")
                return
            }
            var base = ""
            var lines: [String] = []
            for line in output.components(separatedBy: "\n") {
                if line.hasPrefix("@@BASE ") {
                    base = String(line.dropFirst(7))
                } else if line == "@@DONE" || line.hasPrefix("@@EMPTY") {
                    continue
                } else {
                    lines.append(line)
                }
            }
            shownDiff = WorktreeDiff(entry: entry, base: base, text: lines.joined(separator: "\n"))
        } catch {
            self.error = TerminalSession.describe(error)
        }
    }

    private func remove(_ entry: WorktreeEntry) async {
        do {
            let output = try await connection.capture(
                AgentScripts.worktreeRemove(cwd: base, path: entry.path), timeout: 60
            )
            if output.contains("@@REMOVED") {
                entries.removeAll { $0.id == entry.id }
            } else if output.contains("@@REFUSE") {
                error = String(localized: "只能删除 .worktrees/ 下的工作树。")
            } else {
                error = String(localized: "删除失败，工作树里可能还有未提交的改动。")
            }
        } catch {
            self.error = TerminalSession.describe(error)
        }
    }
}

/// One entry of `git worktree list --porcelain`.
struct WorktreeEntry: Identifiable, Hashable {
    let path: String
    let branch: String

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }

    /// The first block is the main checkout (which the project field already points
    /// at); the panel lists the extra worktrees only.
    static func parse(_ output: String) -> [WorktreeEntry] {
        var all: [WorktreeEntry] = []
        var path: String?
        var branch = ""
        func flush() {
            if let path, !path.isEmpty {
                all.append(WorktreeEntry(path: path, branch: branch))
            }
            path = nil
            branch = ""
        }
        for line in output.components(separatedBy: "\n") {
            if line.hasPrefix("worktree ") {
                flush()
                path = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("branch ") {
                branch = String(line.dropFirst("branch ".count))
                    .replacingOccurrences(of: "refs/heads/", with: "")
            } else if line.isEmpty {
                flush()
            }
        }
        flush()
        guard let main = all.first else { return [] }
        return all.filter { $0.path != main.path }
    }
}
