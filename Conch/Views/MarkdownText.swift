import SwiftUI

struct CodeBlock: View {
    let text: String
    var isDiff = false
    var caption: String?
    /// A shell command shown above `text` as `$ command`, with `text` as its (dimmer) output.
    var command: String?
    /// 会话内查找的输入：命中的字涂底色。
    var highlight: String? = nil

    private var needsInnerScroll: Bool {
        let lineCount = text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 } + (command != nil ? 2 : 0)
        return lineCount > 14 || text.count > 900
    }

    private var codeBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let command {
                Text(SearchHighlight.apply(highlight, to: "$ " + command))
                    .fontWeight(.medium)
                    .padding(.bottom, text.isEmpty ? 0 : 6)
                if !text.isEmpty {
                    Text(SearchHighlight.apply(highlight, to: text)).foregroundStyle(.secondary)
                }
            } else if isDiff {
                ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                    Text(SearchHighlight.apply(highlight, to: line.isEmpty ? " " : line))
                        .foregroundStyle(line.hasPrefix("+") ? Color.green : line.hasPrefix("-") ? Color.red : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(line.hasPrefix("+") ? Color.green.opacity(0.08) : line.hasPrefix("-") ? Color.red.opacity(0.08) : .clear)
                }
            } else {
                Text(SearchHighlight.apply(highlight, to: text))
            }
        }
        .font(.system(.caption, design: .monospaced))
        .textSelection(.enabled)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let caption {
                Text(caption).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            // Only wrap long blocks in an inner ScrollView (with fixed height); short blocks
            // stay plain VStacks so nested ScrollView + fixedSize never confuses the outer LazyVStack.
            if needsInnerScroll {
                ScrollView(.vertical) { codeBody }
                    .frame(height: 240)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                codeBody
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }
}

/// Paragraphs with inline Markdown, plus fenced code blocks.
struct MarkdownText: View {
    let text: String
    var style: Font.TextStyle = .body
    /// 会话内查找的输入：命中的字涂底色。
    var highlight: String? = nil

    private enum Block: Hashable {
        case prose(String)
        case code(String)
        case openui(String)
        case html(String)
        case table([[String]])
        case rule
    }

    /// 块级 HTML 起始标签：整段以这些开头就交给 WebView 渲染。
    private static let htmlBlockTags = [
        "!doctype", "html", "head", "body", "div", "section", "article", "main",
        "header", "footer", "nav", "aside", "table", "thead", "tbody", "ul", "ol", "li",
        "p", "h1", "h2", "h3", "h4", "h5", "h6", "pre", "blockquote", "svg", "canvas",
        "style", "form", "figure", "details", "iframe", "video", "audio", "picture",
    ]

    private static func isHTMLBlockStart(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("<"), trimmed.count > 3 else { return false }
        let lower = trimmed.lowercased()
        guard !lower.hasPrefix("</"), !lower.hasPrefix("<!-") else { return false }
        for tag in htmlBlockTags {
            guard lower.hasPrefix("<" + tag) else { continue }
            let rest = lower.dropFirst(tag.count + 1)
            if rest.isEmpty || rest.first.map({ " >/".contains($0) }) == true { return true }
        }
        return false
    }

    private final class BlocksBox: NSObject {
        let blocks: [Block]
        init(_ blocks: [Block]) { self.blocks = blocks }
    }

    private final class AttributedBox: NSObject {
        let attributed: AttributedString
        init(_ attributed: AttributedString) { self.attributed = attributed }
    }

    /// Bounded LRU caches so SwiftUI body re-evaluations on long conversations don't
    /// re-split lines or re-run Foundation's Markdown parser on unchanged messages.
    nonisolated(unsafe) private static let blocksCache: NSCache<NSString, BlocksBox> = {
        let cache = NSCache<NSString, BlocksBox>()
        cache.countLimit = 256
        return cache
    }()

    nonisolated(unsafe) private static let attributedCache: NSCache<NSString, AttributedBox> = {
        let cache = NSCache<NSString, AttributedBox>()
        cache.countLimit = 512
        return cache
    }()

    private static func parseBlocks(_ text: String) -> [Block] {
        let cacheable = text.utf8.count <= 65_536
        let key = cacheable ? (text as NSString) : nil
        if let key, let cached = blocksCache.object(forKey: key) {
            return cached.blocks
        }
        var result: [Block] = []
        var prose: [String] = []
        var code: [String]?
        var codeFence = "```"
        var codeLang: String?
        var table: [[String]] = []
        func flushProse() {
            if !prose.isEmpty { result.append(.prose(prose.joined(separator: "\n"))) }
            prose = []
        }
        func flushTable() {
            if !table.isEmpty { result.append(.table(table)) }
            table = []
        }

        let lines = text.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 裸的块级 HTML：整段收起交给 WebView 渲染。
            // 结束在 </html>，或空行后接普通文本（片段型 HTML 的情况）。
            if code == nil, Self.isHTMLBlockStart(trimmed) {
                flushTable()
                flushProse()
                var collected = [line]
                index += 1
                var closed = line.range(of: "</html", options: .caseInsensitive) != nil
                while index < lines.count, !closed {
                    let next = lines[index]
                    let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.range(of: "</html", options: .caseInsensitive) != nil {
                        collected.append(next)
                        index += 1
                        closed = true
                        break
                    }
                    if nextTrimmed.isEmpty {
                        var ahead = index + 1
                        while ahead < lines.count,
                              lines[ahead].trimmingCharacters(in: .whitespaces).isEmpty {
                            ahead += 1
                        }
                        let following = ahead < lines.count
                            ? lines[ahead].trimmingCharacters(in: .whitespaces) : ""
                        if following.isEmpty || !following.hasPrefix("<") {
                            index = ahead
                            break
                        }
                    }
                    collected.append(next)
                    index += 1
                }
                let html = collected.joined(separator: "\n")
                // 过大的页面不给 WebView，退回代码块，避免一口气吃满内存。
                result.append(html.utf8.count <= 512_000 ? .html(html) : .code(html))
                continue
            }

            if code == nil, trimmed.hasPrefix("|"), trimmed.count > 1 {
                flushProse()
                // Skip the |---|:---:| divider under the header.
                if trimmed.allSatisfy({ "|-: ".contains($0) }) {
                    index += 1
                    continue
                }
                var cells = trimmed.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                if cells.first == "" { cells.removeFirst() }
                if cells.last == "" { cells.removeLast() }
                table.append(cells)
                index += 1
                continue
            }
            flushTable()
            // A line of only ---, *** or ___ is a horizontal rule.
            if code == nil, trimmed.count >= 3, let mark = trimmed.first, "-*_".contains(mark), trimmed.allSatisfy({ $0 == mark }) {
                flushProse()
                result.append(.rule)
                index += 1
                continue
            }
            if code == nil, trimmed.hasPrefix("```") {
                flushProse()
                code = []
                codeFence = "```"
                codeLang = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
            } else if code == nil, trimmed.lowercased().hasPrefix("~~~openui") {
                flushProse()
                code = []
                codeFence = "~~~"
                codeLang = "openui"
            } else if let open = code, trimmed.hasPrefix(codeFence) {
                let body = open.joined(separator: "\n")
                // ```openui 围栏交给 OpenUI 渲染器；未闭合的围栏仍按普通代码块显示。
                if codeLang == "openui" {
                    result.append(.openui(body))
                } else {
                    result.append(.code(body))
                }
                code = nil
                codeFence = "```"
                codeLang = nil
            } else if code != nil {
                code?.append(line)
            } else {
                prose.append(line)
            }
            index += 1
        }
        flushTable()
        if let code { result.append(.code(code.joined(separator: "\n"))) }
        flushProse()
        if let key {
            blocksCache.setObject(BlocksBox(result), forKey: key)
        }
        return result
    }

    private var blocks: [Block] { Self.parseBlocks(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let text):
                    SelectableText(Self.attributed(text), style: style, highlight: highlight)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let code):
                    CodeBlock(text: code, highlight: highlight)
                case .openui(let lang):
                    OpenUIBlock(lang: lang, highlight: highlight)
                case .html(let html):
                    HTMLBlock(html: html)
                case .table(let rows):
                    TableBlock(rows: rows, highlight: highlight)
                case .rule:
                    Divider().padding(.vertical, 2)
                }
            }
        }
    }

    static func attributed(_ text: String, highlight: String? = nil) -> AttributedString {
        let base: AttributedString
        let cacheable = text.utf8.count <= 65_536
        let key = cacheable ? (text as NSString) : nil
        if let key, let cached = attributedCache.object(forKey: key) {
            base = cached.attributed
        } else {
            // Inline-only parsing leaves "## Title" as-is; show headings as bold lines instead.
            let tidy = text.components(separatedBy: "\n").map { line -> String in
                let rest = line.drop { $0 == "#" }
                if rest.count < line.count, rest.hasPrefix(" ") {
                    return "**\(rest.trimmingCharacters(in: .whitespaces))**"
                }
                // "- item" / "* item" bullets, keeping their indentation.
                let indent = line.prefix { $0 == " " }
                let body = line.dropFirst(indent.count)
                if body.hasPrefix("- ") || body.hasPrefix("* ") {
                    return indent + "• " + body.dropFirst(2)
                }
                return line
            }.joined(separator: "\n")
            let parsed = (try? AttributedString(markdown: tidy, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                ?? AttributedString(text)
            if let key {
                attributedCache.setObject(AttributedBox(parsed), forKey: key)
            }
            base = parsed
        }
        return SearchHighlight.apply(highlight, to: base)
    }
}

struct TableBlock: View {
    let rows: [[String]]
    var highlight: String? = nil

    var body: some View {
        let columns = rows.map(\.count).max() ?? 0
        // Laid out to the available width so long cells wrap and rows grow to fit
        // (inside a horizontal scroll view wrapped rows would overlap).
        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    GridRow {
                        ForEach(0..<columns, id: \.self) { column in
                            Text(MarkdownText.attributed(column < row.count ? row[column] : "", highlight: highlight))
                                .font(index == 0 ? .callout.weight(.semibold) : .callout)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if index == 0, rows.count > 1 {
                        Divider().gridCellUnsizedAxes(.horizontal)
                    }
                }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
