import SwiftUI

/// Make one git worktree per task, so several agents can work at once without
/// fighting over the same checkout. The launcher switches to the new directory
/// when the worktree is ready.
struct AgentWorktreeSheet: View {
    let connection: AgentConnection
    let base: String
    let onCreate: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var busy = false
    @State private var error: String?

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var slug: String { AgentScripts.worktreeSlug(trimmedName) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("任务名", text: $name)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    if !trimmedName.isEmpty {
                        Text("分支与目录：\(slug)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("工作树")
                } footer: {
                    Text("会在仓库的 .worktrees/ 下建一个独立工作树，分支同名。每个工作树是一个独立目录，多个 agent 可以同时改不同的任务，互不影响。")
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("新开 worktree")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button("创建") { create() }
                            .disabled(trimmedName.isEmpty)
                    }
                }
            }
        }
    }

    private func create() {
        guard !busy, !trimmedName.isEmpty else { return }
        busy = true
        error = nil
        let target = base.isEmpty ? "~" : base
        let requested = name
        Task {
            do {
                let output = try await connection.capture(
                    AgentScripts.worktreeCreate(cwd: target, name: requested), timeout: 60
                )
                if output.contains("@@NOTGIT") {
                    error = String(localized: "这个目录不是 git 仓库。")
                } else if let existing = value("@@EXISTS", in: output) {
                    error = String(localized: "这个名字的工作树已经存在：") + existing
                } else if let path = value("@@PATH", in: output) {
                    onCreate(path)
                    dismiss()
                } else {
                    error = String(localized: "创建失败，检查分支是否被其他工作树占用。")
                }
            } catch {
                self.error = TerminalSession.describe(error)
            }
            busy = false
        }
    }

    /// The value after `prefix ` on its line (`@@PATH /repo/.worktrees/fix-login`).
    private func value(_ prefix: String, in output: String) -> String? {
        output.components(separatedBy: "\n")
            .first { $0.hasPrefix(prefix + " ") }
            .map { String($0.dropFirst(prefix.count + 1)).trimmingCharacters(in: .whitespaces) }
    }
}
