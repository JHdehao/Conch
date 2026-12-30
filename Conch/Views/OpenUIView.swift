import SwiftUI
import Foundation

// OpenUI Lang → SwiftUI 原生视图（与 conch-rune `src/ui/openui.rs` 对齐）。
//
// 组件清单以 `~/.claude/skills/openui-report/SKILL.md` 为准：
// Col / Row / Card / Divider / Spacer / Title / Text / Caption / Label / Badge /
// Markdown / Quote / Code / List / ListItem / Table / Chart / SegmentedControl / Math。
// 未实现的组件降级成一行 `[Name]` 提示，不影响其余内容。

/// 渲染一段 OpenUI Lang。解析失败或模型写废时退回 Markdown 原文显示。
struct OpenUIBlock: View {
    let lang: String
    var highlight: String? = nil
    /// 交互绑定覆盖值（绑定名 → 当前值），每条消息各自持有。
    @State private var overrides: [String: String] = [:]

    var body: some View {
        if let program = parseOpenUI(lang), let root = evalOpenUIRoot(program, overrides: overrides) {
            OpenUINodeView(node: root, overrides: $overrides, highlight: highlight, depth: 0)
        } else {
            MarkdownText(text: lang, highlight: highlight)
        }
    }
}

private enum OpenUITheme {
    static let muted = Color.secondary
    static let faint = Color.secondary.opacity(0.65)
    static let hairline = Color.primary.opacity(0.10)
    static let well = Color.primary.opacity(0.055)
    static let selected = Color.primary.opacity(0.12)
    static let chart: [Color] = [.accentColor, .green, .orange, .blue, .red, .purple, .teal, .pink]

    static func color(_ name: String?, default def: Color = .primary) -> Color {
        guard let name, !name.isEmpty else { return def }
        switch name {
        case "muted", "subtle", "neutral": return .secondary
        case "faint": return faint
        case "info": return .blue
        case "success": return .green
        case "warning": return .orange
        case "danger", "error": return .red
        case "purple", "pink", "accent", "primary": return .accentColor
        default: return .primary
        }
    }

    static func badge(_ name: String?) -> (fg: Color, bg: Color) {
        switch name ?? "" {
        case "info": return (.blue, .blue.opacity(0.15))
        case "success": return (.green, .green.opacity(0.15))
        case "warning": return (.orange, .orange.opacity(0.15))
        case "danger", "error": return (.red, .red.opacity(0.15))
        case "purple", "pink": return (.accentColor, .accentColor.opacity(0.15))
        default: return (.secondary, Color.primary.opacity(0.07))
        }
    }
}

private func openUIHAlign(_ a: String) -> HorizontalAlignment {
    switch a {
    case "center": return .center
    case "end": return .trailing
    default: return .leading
    }
}

private func openUIFrameAlign(_ a: String) -> Alignment {
    switch a {
    case "center": return .center
    case "end": return .trailing
    default: return .leading
    }
}

/// 行内 Markdown 文本（加粗 / 行内代码等），占满可用宽度、自然换行。
private func openUIInline(_ s: String, size: CGFloat, weight: Font.Weight = .regular, color: Color, highlight: String? = nil) -> some View {
    Text(MarkdownText.attributed(s, highlight: highlight))
        .font(.system(size: size, weight: weight))
        .foregroundStyle(color)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
}

private func openUIFlattenText(_ v: OpenUIValue) -> String {
    switch v.resolve() {
    case .node(let n):
        if n.name == "Math" { return n.strArg(0, "tex") ?? "" }
        if n.name == "Icon" { return "" }
        return n.strArg(0, "text") ?? n.strArg(0, "label") ?? "[\(n.name)]"
    case .arr(let items):
        return items.map(openUIFlattenText).joined()
    case let other:
        return other.display()
    }
}

private func openUICellText(_ v: OpenUIValue) -> String {
    switch v.resolve() {
    case .node(let n):
        return n.strArg(0, "text") ?? n.strArg(0, "label") ?? "[\(n.name)]"
    case let other:
        return other.display()
    }
}

private struct OpenUIValueView: View {
    let value: OpenUIValue
    @Binding var overrides: [String: String]
    var highlight: String? = nil
    var depth: Int = 0

    var body: some View {
        switch value {
        case .node(let child):
            OpenUINodeView(node: child, overrides: $overrides, highlight: highlight, depth: depth)
        case .null:
            EmptyView()
        default:
            openUIInline(value.display(), size: 15, color: .primary, highlight: highlight)
        }
    }
}

struct OpenUINodeView: View {
    let node: OpenUINode
    @Binding var overrides: [String: String]
    var highlight: String? = nil
    var depth: Int = 0

    var body: some View {
        if depth > 40 {
            EmptyView()
        } else {
            content
        }
    }

    @ViewBuilder private var content: some View {
        switch node.name {
        case "Col":
            let gap = CGFloat(node.numArg(1, "gap") ?? 8)
            let align = node.strArg(2, "align") ?? "stretch"
            let children = node.arrArg(0, "children")
            VStack(alignment: openUIHAlign(align), spacing: gap) {
                ForEach(Array(children.enumerated()), id: \.offset) { _, v in
                    OpenUIValueView(value: v, overrides: $overrides, highlight: highlight, depth: depth + 1)
                        .frame(maxWidth: .infinity, alignment: openUIFrameAlign(align))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case "Row":
            let gap = CGFloat(node.numArg(1, "gap") ?? 8)
            let align = node.strArg(2, "align") ?? "center"
            let justify = node.strArg(3, "justify") ?? "start"
            let wrap = node.boolArg(4, "wrap") ?? false
            let children = node.arrArg(0, "children")
            if wrap {
                FlowLayout(spacing: gap) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, v in
                        OpenUIValueView(value: v, overrides: $overrides, highlight: highlight, depth: depth + 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let vAlign: VerticalAlignment = align == "start" ? .top : (align == "end" ? .bottom : .center)
                HStack(alignment: vAlign, spacing: gap) {
                    if justify == "center" || justify == "end" { Spacer(minLength: 0) }
                    ForEach(Array(children.enumerated()), id: \.offset) { idx, v in
                        OpenUIValueView(value: v, overrides: $overrides, highlight: highlight, depth: depth + 1)
                        if justify == "between" && idx < children.count - 1 { Spacer(minLength: 0) }
                    }
                    // end 只加前导 Spacer（推到右边）；center 才需要两侧同时撑开。
                    if justify == "center" { Spacer(minLength: 0) }
                }
                .frame(
                    maxWidth: .infinity,
                    alignment: justify == "center" ? .center : (justify == "end" ? .trailing : .leading)
                )
            }

        case "Card":
            let variant = node.strArg(1, "variant") ?? "outline"
            let gap = CGFloat(node.numArg(2, "gap") ?? 8)
            let pad = CGFloat(node.numArg(3, "padding") ?? 14)
            let children = node.arrArg(0, "children")
            VStack(alignment: .leading, spacing: gap) {
                ForEach(Array(children.enumerated()), id: \.offset) { _, v in
                    OpenUIValueView(value: v, overrides: $overrides, highlight: highlight, depth: depth + 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(pad)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(variant == "soft" ? Color.primary.opacity(0.055) : Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(OpenUITheme.hairline, lineWidth: 0.8)
            )

        case "Divider":
            Rectangle()
                .fill(OpenUITheme.hairline)
                .frame(height: 1)
                .padding(.vertical, 4)

        case "Spacer":
            Spacer(minLength: 0)

        case "Title":
            let s = node.strArg(0, "text") ?? ""
            let sizes: [String: CGFloat] = ["sm": 15, "md": 16.5, "lg": 18, "xl": 20, "2xl": 23, "3xl": 27]
            let sizeKey = node.strArg(1, "size") ?? "xl"
            Text(s)
                .font(.system(size: sizes[sizeKey] ?? 20, weight: sizeKey == "3xl" ? .bold : .semibold))
                .foregroundStyle(OpenUITheme.color(node.strArg(2, "color")))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 2)

        case "Text":
            let raw = node.arg(0, "text").map(openUIFlattenText) ?? ""
            let style = openUITextStyle(size: node.strArg(1, "size"), weight: node.strArg(3, "weight"))
            openUIInline(
                raw,
                size: style.0,
                weight: style.1,
                color: OpenUITheme.color(node.strArg(2, "color")),
                highlight: highlight
            )

        case "Caption":
            let s = node.strArg(0, "text") ?? ""
            openUIInline(
                s,
                size: 12,
                color: OpenUITheme.color(node.strArg(1, "color"), default: OpenUITheme.faint),
                highlight: highlight
            )

        case "Label":
            let s = node.strArg(0, "text") ?? ""
            openUIInline(s, size: 13, weight: .medium, color: OpenUITheme.muted, highlight: highlight)

        case "Badge":
            let s = node.strArg(0, "text") ?? ""
            let tint = OpenUITheme.badge(node.strArg(1, "color"))
            Text(s)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint.fg)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(tint.bg, in: RoundedRectangle(cornerRadius: 5, style: .continuous))

        case "Markdown":
            let s = node.strArg(0, "text") ?? ""
            MarkdownText(text: s, style: .callout, highlight: highlight)
                .frame(maxWidth: .infinity, alignment: .leading)

        case "Quote":
            let s = node.strArg(0, "text") ?? ""
            let cite = node.strArg(1, "cite") ?? ""
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.primary.opacity(0.22))
                    .frame(width: 2)
                VStack(alignment: .leading, spacing: 3) {
                    openUIInline(s, size: 15, color: OpenUITheme.muted, highlight: highlight)
                    if !cite.isEmpty {
                        Text("— \(cite)")
                            .font(.system(size: 12))
                            .foregroundStyle(OpenUITheme.faint)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case "Code":
            let code = node.strArg(0, "code") ?? ""
            let language = node.strArg(1, "language") ?? ""
            CodeBlock(text: code, caption: language.isEmpty ? nil : language, highlight: highlight)

        case "List":
            let marker = node.strArg(1, "marker") ?? "bullet"
            let items = node.arrArg(0, "items")
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    let prefix: String? = marker == "number" ? "\(index + 1)." : (marker == "none" ? nil : "•")
                    if case .node(let li) = item.resolve(), li.name == "ListItem" {
                        listItem(li, prefix: prefix)
                    } else {
                        HStack(alignment: .top, spacing: 8) {
                            if let prefix {
                                Text(prefix)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(OpenUITheme.faint)
                                    .frame(minWidth: 16, alignment: .leading)
                            }
                            openUIInline(openUIFlattenText(item), size: 15, color: .primary, highlight: highlight)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case "ListItem":
            listItem(node, prefix: nil)

        case "Table":
            let headers = node.arrArg(0, "columns").map(openUICellText)
            let rows: [[String]] = node.arrArg(1, "rows").map { r in
                if case .arr(let cells) = r.resolve() { return cells.map(openUICellText) }
                return [r.display()]
            }
            if headers.isEmpty && rows.isEmpty {
                EmptyView()
            } else {
                TableBlock(rows: headers.isEmpty ? rows : [headers] + rows, highlight: highlight)
            }

        case "Chart":
            if let chart = chartModel() {
                chart
            } else {
                Text("（空图表）")
                    .font(.system(size: 12))
                    .foregroundStyle(OpenUITheme.faint)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

        case "SegmentedControl":
            segmentedControl()

        case "Math":
            Text(node.strArg(0, "tex") ?? "")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(OpenUITheme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)

        default:
            let children = node.arrArg(0, "children")
            VStack(alignment: .leading, spacing: 4) {
                Text("[\(node.name)]")
                    .font(.system(size: 12))
                    .foregroundStyle(OpenUITheme.faint)
                ForEach(Array(children.enumerated()), id: \.offset) { _, v in
                    OpenUIValueView(value: v, overrides: $overrides, highlight: highlight, depth: depth + 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func openUITextStyle(size: String?, weight: String?) -> (CGFloat, Font.Weight) {
        let s: CGFloat
        switch size ?? "" {
        case "xs": s = 12
        case "sm": s = 13.5
        case "lg": s = 16.5
        default: s = 15
        }
        var w: Font.Weight = .regular
        switch weight ?? "" {
        case "medium": w = .medium
        case "semibold": w = .semibold
        default: break
        }
        return (s, w)
    }

    @ViewBuilder
    private func listItem(_ li: OpenUINode, prefix: String?) -> some View {
        let title = li.strArg(0, "title") ?? ""
        let desc = li.strArg(1, "description") ?? ""
        let marker = li.strArg(2, "marker") ?? prefix
        let kids = li.arrArg(3, "children")
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let marker {
                    Text(marker)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(OpenUITheme.faint)
                        .frame(minWidth: 16, alignment: .leading)
                }
                openUIInline(title, size: 15, weight: .medium, color: .primary, highlight: highlight)
            }
            if !desc.trimmingCharacters(in: .whitespaces).isEmpty {
                openUIInline(desc, size: 13, color: OpenUITheme.muted, highlight: highlight)
                    .padding(.leading, 24)
            }
            ForEach(Array(kids.enumerated()), id: \.offset) { _, v in
                OpenUIValueView(value: v, overrides: $overrides, highlight: highlight, depth: depth + 1)
                    .padding(.leading, 24)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct SegmentInfo {
        var bindName: String?
        var current: String
        var options: [(value: String, label: String)]
        var block: Bool
    }

    private func segmentInfo() -> SegmentInfo {
        let block = node.boolArg(2, "block") ?? false
        let options: [(value: String, label: String)] = node.arrArg(1, "options").map { ov in
            if case .obj(let fields) = ov.resolve() {
                let val = fields.first(where: { $0.0 == "value" })?.1.display() ?? ""
                let label = fields.first(where: { $0.0 == "label" })?.1.display() ?? val
                return (val, label)
            }
            let s = ov.display()
            return (s, s)
        }
        var bindName: String? = nil
        var cur = ""
        if let v = node.arg(0, "value") {
            if case .binding(let name, let value) = v {
                bindName = name
                cur = value.resolve().display()
            } else {
                cur = v.display()
            }
        }
        return SegmentInfo(bindName: bindName, current: cur, options: options, block: block)
    }

    @ViewBuilder
    private func segmentedControl() -> some View {
        let info = segmentInfo()
        HStack(spacing: 3) {
            ForEach(Array(info.options.enumerated()), id: \.offset) { _, opt in
                let active = opt.value == info.current
                Button {
                    if let bindName = info.bindName { overrides[bindName] = opt.value }
                } label: {
                    Text(opt.label)
                        .font(.system(size: 13, weight: active ? .medium : .regular))
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 11)
                        .frame(maxWidth: info.block ? .infinity : nil, minHeight: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(active ? OpenUITheme.selected : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .frame(maxWidth: info.block ? .infinity : nil, alignment: .leading)
        .background(OpenUITheme.well, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(OpenUITheme.hairline, lineWidth: 0.75)
        )
    }

    private func chartModel() -> OpenUIChartView? {
        let type = (node.strArg(0, "type") ?? "bar").lowercased()
        let rows: [[(String, OpenUIValue)]] = node.arrArg(1, "data").compactMap { r in
            if case .obj(let fields) = r.resolve(), !fields.isEmpty { return fields }
            return nil
        }
        guard !rows.isEmpty else { return nil }
        let xKey: String
        if let x = node.strArg(2, "x"), !x.isEmpty {
            xKey = x
        } else if let k = rows[0].first(where: { $0.1.resolve().asNum() == nil })?.0 {
            xKey = k
        } else {
            xKey = rows[0][0].0
        }
        var series = node.arrArg(3, "series").map { $0.display() }.filter { !$0.isEmpty }
        if series.isEmpty {
            for (k, _) in rows[0] where k != xKey {
                let hasNumber = rows.contains { r in
                    r.contains { $0.0 == k && $0.1.resolve().asNum() != nil }
                }
                if hasNumber { series.append(k) }
            }
        }
        if series.isEmpty { series.append(xKey) }
        let cats: [String] = rows.map { r in
            r.first(where: { $0.0 == xKey })?.1.display() ?? ""
        }
        let values: [[Double]] = series.map { s in
            rows.map { r in r.first(where: { $0.0 == s })?.1.resolve().asNum() ?? 0 }
        }
        let height = CGFloat(min(max(node.numArg(6, "height") ?? 160, 90), 420))
        return OpenUIChartView(type: type, categories: cats, seriesNames: series, values: values, height: height)
    }
}

// ─────────────────────────── 图表 ───────────────────────────

private struct OpenUIChartView: View {
    let type: String
    let categories: [String]
    let seriesNames: [String]
    let values: [[Double]]
    let height: CGFloat

    private var isPie: Bool { type == "pie" || type == "donut" }
    private var colors: [Color] { OpenUITheme.chart }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Canvas { context, size in
                openUIDrawChart(type: type, categories: categories, values: values, in: &context, size: size)
            }
            .frame(height: height)
            .frame(maxWidth: .infinity)

            if isPie {
                FlowLayout(spacing: 12) {
                    ForEach(categories.indices, id: \.self) { i in
                        HStack(spacing: 5) {
                            Circle().fill(colors[i % colors.count]).frame(width: 8, height: 8)
                            Text("\(categories[i]) \(String(format: "%.0f", values.first.flatMap { i < $0.count ? $0[i] : nil } ?? 0))")
                                .font(.system(size: 12))
                                .foregroundStyle(OpenUITheme.muted)
                        }
                    }
                }
            } else {
                if seriesNames.count > 1 {
                    FlowLayout(spacing: 12) {
                        ForEach(seriesNames.indices, id: \.self) { i in
                            HStack(spacing: 5) {
                                Circle().fill(colors[i % colors.count]).frame(width: 8, height: 8)
                                Text(seriesNames[i])
                                    .font(.system(size: 12))
                                    .foregroundStyle(OpenUITheme.muted)
                            }
                        }
                    }
                }
                if !categories.isEmpty && categories.count <= 16 {
                    HStack(spacing: 4) {
                        ForEach(categories.indices, id: \.self) { i in
                            Text(categories[i])
                                .font(.system(size: 12))
                                .foregroundStyle(OpenUITheme.faint)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private func openUIDrawChart(type: String, categories: [String], values: [[Double]], in ctx: inout GraphicsContext, size: CGSize) {
    let w = max(size.width, 24)
    let h = max(size.height, 24)
    let colors = OpenUITheme.chart

    switch type {
    case "pie", "donut":
        let vals = values.first ?? []
        let total = vals.reduce(0.0) { $0 + max($1, 0) }
        guard total > 0 else { return }
        let cx = w / 2
        let cy = h / 2
        let r = max(min(w, h) / 2 - 4, 4)
        let inner: CGFloat = type == "donut" ? r * 0.58 : 0
        var start: CGFloat = -.pi / 2
        for (i, v) in vals.enumerated() {
            let sweep = CGFloat(max(v, 0) / total) * 2 * .pi
            if sweep <= 1e-6 { continue }
            let steps = max(Int(ceil(sweep / (2 * .pi) * 96)), 2)
            var pts: [CGPoint] = []
            if inner > 0 {
                for s in 0...steps {
                    let a = start + sweep * CGFloat(s) / CGFloat(steps)
                    pts.append(CGPoint(x: cx + r * cos(a), y: cy + r * sin(a)))
                }
                for s in stride(from: steps, through: 0, by: -1) {
                    let a = start + sweep * CGFloat(s) / CGFloat(steps)
                    pts.append(CGPoint(x: cx + inner * cos(a), y: cy + inner * sin(a)))
                }
            } else {
                pts.append(CGPoint(x: cx, y: cy))
                for s in 0...steps {
                    let a = start + sweep * CGFloat(s) / CGFloat(steps)
                    pts.append(CGPoint(x: cx + r * cos(a), y: cy + r * sin(a)))
                }
            }
            var path = Path()
            path.addLines(pts)
            path.closeSubpath()
            ctx.fill(path, with: .color(colors[i % colors.count]))
            start += sweep
        }

    case "line", "area":
        let padL: CGFloat = 8
        let padR: CGFloat = 8
        let padT: CGFloat = 10
        let padB: CGFloat = 8
        let plotW = max(w - padL - padR, 1)
        let plotH = max(h - padT - padB, 1)
        let maxV = max(values.flatMap { $0 }.reduce(0.0) { max($0, $1) }, 1e-9)
        for (si, vals) in values.enumerated() {
            let color = colors[si % colors.count]
            let pts: [CGPoint] = vals.enumerated().map { i, v in
                let x = vals.count <= 1
                    ? padL + plotW * 0.5
                    : padL + CGFloat(i) / CGFloat(vals.count - 1) * plotW
                let y = padT + (1 - CGFloat(v / maxV)) * plotH
                return CGPoint(x: x, y: y)
            }
            if type == "area", let first = pts.first, let last = pts.last {
                var p = Path()
                p.move(to: first)
                for pt in pts.dropFirst() { p.addLine(to: pt) }
                p.addLine(to: CGPoint(x: last.x, y: padT + plotH))
                p.addLine(to: CGPoint(x: first.x, y: padT + plotH))
                p.closeSubpath()
                ctx.fill(p, with: .color(color.opacity(0.16)))
            }
            if pts.count >= 2 {
                var p = Path()
                p.move(to: pts[0])
                for pt in pts.dropFirst() { p.addLine(to: pt) }
                ctx.stroke(
                    p,
                    with: .color(color),
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)
                )
            } else if pts.count == 1 {
                let pt = pts[0]
                ctx.fill(
                    Path(ellipseIn: CGRect(x: pt.x - 3, y: pt.y - 3, width: 6, height: 6)),
                    with: .color(color)
                )
            }
        }

    default:
        // bar（未知类型也按柱状兜底）
        let padL: CGFloat = 8
        let padR: CGFloat = 8
        let padT: CGFloat = 10
        let padB: CGFloat = 6
        let plotW = max(w - padL - padR, 1)
        let plotH = max(h - padT - padB, 1)
        let maxV = max(values.flatMap { $0 }.reduce(0.0) { max($0, $1) }, 1e-9)
        let nCat = max(categories.count, 1)
        let nSeries = max(values.count, 1)
        let groupW = plotW / CGFloat(nCat)
        let innerW = max(groupW * 0.72, 2)
        let barW = max(innerW / CGFloat(nSeries), 1)
        let base = padT + plotH
        for ci in categories.indices {
            let groupX = padL + CGFloat(ci) * groupW + (groupW - innerW) * 0.5
            for si in values.indices {
                let v = ci < values[si].count ? values[si][ci] : 0
                let frac = CGFloat(max(v, 0) / maxV)
                let bh = max(frac * plotH, v > 0 ? 1.5 : 0)
                if bh <= 0 { continue }
                let bx = groupX + CGFloat(si) * barW
                let bw = max(barW - 1.5, 0.8)
                let rect = CGRect(x: bx, y: base - bh, width: bw, height: bh)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(colors[si % colors.count]))
            }
        }
    }
}
