import SwiftUI

/// A unified diff you can mark up: tap lines, write one note, and the note plus the
/// lines goes back to the agent as a message. The phone-sized answer to reviewing
/// an agent's change without a desktop diff viewer.
struct AgentDiffReview: View {
    let diff: String
    /// 没有打开的会话（比如只在工作树面板里看改动）时只能看，不能把批注发回去。
    let conversation: AgentConversation?

    @State private var selected: Set<Int> = []
    @State private var note = ""
    @State private var composing = false
    @State private var sent = false

    private var lines: [DiffReviewLine] { DiffReviewLine.parse(diff) }
    private var shown: [DiffReviewLine] { Array(lines.prefix(DiffReviewLine.renderLimit)) }
    private var selectedLines: [DiffReviewLine] { lines.filter { selected.contains($0.id) } }
    private var canSend: Bool {
        conversation != nil && !selectedLines.isEmpty && !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if lines.isEmpty {
                CodeBlock(text: diff, isDiff: true)
            } else {
                list
                footer
            }
        }
        .sheet(isPresented: $composing) { compose }
    }

    private var list: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(shown) { line in row(line) }
                if lines.count > shown.count {
                    Text("只显示前 \(shown.count) 行")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(6)
                }
            }
        }
        .frame(height: 300)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func row(_ line: DiffReviewLine) -> some View {
        let selectable = conversation != nil && (line.kind == .add || line.kind == .remove || line.kind == .context)
        let isSelected = selected.contains(line.id)
        return Button {
            guard selectable else { return }
            sent = false
            if isSelected { selected.remove(line.id) } else { selected.insert(line.id) }
        } label: {
            HStack(spacing: 0) {
                Group {
                    if selectable {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 9))
                            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 16)
                Text(line.oldNo.map(String.init) ?? "")
                    .frame(width: 24, alignment: .trailing)
                    .foregroundStyle(.tertiary)
                Text(line.newNo.map(String.init) ?? "")
                    .frame(width: 24, alignment: .trailing)
                    .foregroundStyle(.tertiary)
                Text(line.text.isEmpty ? " " : line.text)
                    .foregroundStyle(color(for: line))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            .font(.system(.caption2, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(background(for: line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!selectable)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if conversation == nil {
                Text("这个工作区没有打开的会话，先看；要批注就在会话里打开。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("拷贝") {
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(diff, forType: .string)
                    #else
                    UIPasteboard.general.string = diff
                    #endif
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            } else if selected.isEmpty {
                Text("点一行选中，写下批注发回给 agent")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("让 agent 审这些改动") { askToReview() }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            } else {
                Text("已选 \(selected.count) 行")
                    .font(.caption2)
                    .monospacedDigit()
                Button("写批注…") { composing = true }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                Button("清空") { selected.removeAll(); sent = false }
                    .buttonStyle(.plain)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if sent {
                Label("已发送", systemImage: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.tint)
            }
        }
        .padding(.horizontal, 2)
    }

    private var compose: some View {
        NavigationStack {
            Form {
                Section("选中的行") {
                    ForEach(selectedLines) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(location(for: line))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Text(line.text.trimmingCharacters(in: .whitespaces))
                                .font(.caption.monospaced())
                                .foregroundStyle(color(for: line))
                                .lineLimit(2)
                        }
                    }
                }
                Section("批注") {
                    TextField("想让 agent 怎么改？", text: $note, axis: .vertical)
                        .lineLimit(2...6)
                }
            }
            .navigationTitle("批注")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { composing = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送") { send() }
                        .disabled(!canSend)
                }
            }
        }
    }

    /// One tap for the common case: let the agent read the diff and fix it.
    private func askToReview() {
        guard let conversation else { return }
        conversation.send(String(localized: "请审阅当前工作区未提交的改动（git diff），指出问题、可以简化的地方，然后直接修改并跑验证。"))
        sent = true
    }

    private func send() {
        guard canSend, let conversation else { return }
        var message: [String] = [String(localized: "我看了这些改动，请按批注处理：")]
        for line in selectedLines {
            let marker: String
            switch line.kind {
            case .add: marker = String(localized: "新增")
            case .remove: marker = String(localized: "删除的行")
            default: marker = String(localized: "上下文")
            }
            let text = line.text.trimmingCharacters(in: .whitespaces)
            message.append("- `\(location(for: line))`（\(marker)）：`\(text)`")
        }
        message.append("")
        message.append(String(localized: "批注：") + note.trimmingCharacters(in: .whitespacesAndNewlines))
        conversation.send(message.joined(separator: "\n"))
        note = ""
        selected.removeAll()
        sent = true
        composing = false
    }

    /// `file:line`, or just the file when the body carried no line numbers (an edit's
    /// `-old / +new` block). The line's text travels along, so the agent can still find it.
    private func location(for line: DiffReviewLine) -> String {
        if let number = line.newNo ?? line.oldNo, !line.file.isEmpty { return "\(line.file):\(number)" }
        return line.file.isEmpty ? String(localized: "改动") : line.file
    }

    private func color(for line: DiffReviewLine) -> Color {
        switch line.kind {
        case .add: .green
        case .remove: .red
        case .file, .hunk: .secondary
        default: .primary
        }
    }

    private func background(for line: DiffReviewLine) -> Color {
        if selected.contains(line.id) { return Color.accentColor.opacity(0.14) }
        switch line.kind {
        case .add: return Color.green.opacity(0.08)
        case .remove: return Color.red.opacity(0.08)
        case .file, .hunk: return Color.primary.opacity(0.03)
        default: return .clear
        }
    }
}

/// One line of a unified diff, with the numbers the agent needs to find it again.
struct DiffReviewLine: Identifiable, Equatable {
    enum Kind: Equatable { case file, hunk, context, add, remove, meta }

    /// Long diffs are capped in the view; the cap is a row count, not a byte count.
    static let renderLimit = 800

    let id: Int
    let kind: Kind
    let file: String
    let oldNo: Int?
    let newNo: Int?
    let text: String

    /// `path/to/file:42`, the form the agent's own tools use.
    var location: String {
        if let number = newNo ?? oldNo { return "\(file):\(number)" }
        return file
    }

    static func parse(_ diff: String) -> [DiffReviewLine] {
        var raws = diff.components(separatedBy: "\n")
        if raws.last == "" { raws.removeLast() }
        var result: [DiffReviewLine] = []
        var file = ""
        var oldNo = 0
        var newNo = 0
        var index = 0
        // An edit tool's body is `-old / +new` with no hunk header: its lines have no
        // numbers the agent could use, so none are shown or sent.
        var sawHunk = false
        for raw in raws {
            var kind: Kind = .context
            var rowOld: Int?
            var rowNew: Int?
            var text = raw
            if raw.hasPrefix("diff --git ") {
                kind = .file
                sawHunk = false
                if let range = raw.range(of: " b/") { file = String(raw[range.upperBound...]) }
            } else if raw.hasPrefix("@@") {
                kind = .hunk
                sawHunk = true
                if let old = number(after: "-", in: raw) { oldNo = old }
                if let new = number(after: "+", in: raw) { newNo = new }
            } else if (!sawHunk && (raw.hasPrefix("+++") || raw.hasPrefix("---")))
                        || raw.hasPrefix("index ")
                        || raw.hasPrefix("new file") || raw.hasPrefix("deleted file")
                        || raw.hasPrefix("old mode") || raw.hasPrefix("new mode")
                        || raw.hasPrefix("similarity index") || raw.hasPrefix("rename ")
                        || raw.hasPrefix("Binary files") || raw.hasPrefix("\\ No newline") {
                kind = .meta
            } else if raw.hasPrefix("+") {
                kind = .add
                rowNew = sawHunk ? newNo : nil
                newNo += 1
                text = String(raw.dropFirst())
            } else if raw.hasPrefix("-") {
                kind = .remove
                rowOld = sawHunk ? oldNo : nil
                oldNo += 1
                text = String(raw.dropFirst())
            } else if raw.hasPrefix(" ") || raw.isEmpty {
                kind = .context
                rowOld = sawHunk ? oldNo : nil
                rowNew = sawHunk ? newNo : nil
                oldNo += 1
                newNo += 1
                text = raw.isEmpty ? "" : String(raw.dropFirst())
            } else {
                kind = .meta
            }
            result.append(DiffReviewLine(id: index, kind: kind, file: file, oldNo: rowOld, newNo: rowNew, text: text))
            index += 1
        }
        return result
    }

    /// The start line in `@@ -12,7 +12,8 @@`, by its sign.
    private static func number(after sign: Character, in header: String) -> Int? {
        for token in header.split(separator: " ") where token.hasPrefix(String(sign)) {
            let digits = token.dropFirst().split(separator: ",").first.map(String.init) ?? ""
            if let value = Int(digits) { return value }
        }
        return nil
    }
}
