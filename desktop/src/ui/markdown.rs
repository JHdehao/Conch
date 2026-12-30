//! 极简原生 Markdown 渲染器（专为 AG-UI 助手回复设计）：
//! 支持标题、段落、无序/有序列表、引用块、代码块、分隔线、Markdown 表格，
//! 以及行内 **加粗**、*斜体*、`行内代码`、~~删除线~~、[链接](url)。

use rune::{Cursor, El, Span, TextStyle, Tx, col, el, row, text};

use crate::theme::{Palette, radius, ty};
use crate::State;

const MAX_INLINE_DEPTH: u8 = 8;

/// 解析单行/段落中的 Markdown 行内语法，返回纯显示文本与字节偏移 `Span` 列表。
pub fn parse_inline(src: &str, c: &Palette) -> (String, Vec<Span>) {
    parse_inline_depth(src, c, 0)
}

fn parse_inline_depth(src: &str, c: &Palette, depth: u8) -> (String, Vec<Span>) {
    let mut out = String::with_capacity(src.len());
    let mut spans = Vec::new();
    let bytes = src.as_bytes();
    let mut i = 0usize;

    while i < bytes.len() {
        // 1. 行内代码 `...`
        if bytes[i] == b'`' {
            if let Some(rel) = src[i + 1..].find('`') {
                let code = &src[i + 1..i + 1 + rel];
                if !code.is_empty() {
                    let start = out.len();
                    out.push_str(code);
                    let end = out.len();
                    let mut sp = Span::new(start, end).mono().color(c.ink);
                    sp.bg = Some(c.well.alpha(0.75));
                    sp.bg_pad = 3.0;
                    spans.push(sp);
                    i += rel + 2;
                    continue;
                }
            }
        }

        if depth < MAX_INLINE_DEPTH {
            // 2. 加粗 **...** 或 __...__
            if i + 2 <= bytes.len() && (&bytes[i..i + 2] == b"**" || &bytes[i..i + 2] == b"__") {
                let delim = &src[i..i + 2];
                if let Some(rel) = src[i + 2..].find(delim) {
                    let inner = &src[i + 2..i + 2 + rel];
                    if !inner.is_empty() && !inner.starts_with(' ') {
                        let start = out.len();
                        let (plain, mut sub_spans) = parse_inline_depth(inner, c, depth + 1);
                        out.push_str(&plain);
                        let end = out.len();
                        spans.push(Span::new(start, end).bold().color(c.ink));
                        for sp in &mut sub_spans {
                            sp.start += start as u32;
                            sp.end += start as u32;
                        }
                        spans.extend(sub_spans);
                        i += rel + 4;
                        continue;
                    }
                }
            }

            // 3. 删除线 ~~...~~
            if i + 2 <= bytes.len() && &bytes[i..i + 2] == b"~~" {
                if let Some(rel) = src[i + 2..].find("~~") {
                    let inner = &src[i + 2..i + 2 + rel];
                    if !inner.is_empty() {
                        let start = out.len();
                        let (plain, mut sub_spans) = parse_inline_depth(inner, c, depth + 1);
                        out.push_str(&plain);
                        let end = out.len();
                        spans.push(Span::new(start, end).color(c.ink_faint));
                        for sp in &mut sub_spans {
                            sp.start += start as u32;
                            sp.end += start as u32;
                        }
                        spans.extend(sub_spans);
                        i += rel + 4;
                        continue;
                    }
                }
            }

            // 4. 链接 [label](url)
            if bytes[i] == b'[' {
                if let Some(close_br) = src[i + 1..].find("](") {
                    let label_end = i + 1 + close_br;
                    let url_start = label_end + 2;
                    if let Some(close_pa) = src[url_start..].find(')') {
                        let label = &src[i + 1..label_end];
                        if !label.is_empty() {
                            let start = out.len();
                            let (plain, mut sub_spans) = parse_inline_depth(label, c, depth + 1);
                            out.push_str(&plain);
                            let end = out.len();
                            let mut sp = Span::new(start, end).color(c.accent);
                            sp.underline = Some(c.accent.alpha(0.65));
                            spans.push(sp);
                            for sub in &mut sub_spans {
                                sub.start += start as u32;
                                sub.end += start as u32;
                            }
                            spans.extend(sub_spans);
                            i = url_start + close_pa + 1;
                            continue;
                        }
                    }
                }
            }

            // 5. 斜体 *...*（避免把单独的 `* ` 当斜体，也避免误伤下划线变量名）
            if bytes[i] == b'*' && (i + 1 >= bytes.len() || bytes[i + 1] != b'*') {
                if let Some(rel) = src[i + 1..].find('*') {
                    let inner = &src[i + 1..i + 1 + rel];
                    if !inner.is_empty() && !inner.starts_with(' ') && !inner.ends_with(' ') {
                        let start = out.len();
                        let (plain, mut sub_spans) = parse_inline_depth(inner, c, depth + 1);
                        out.push_str(&plain);
                        let end = out.len();
                        spans.push(Span::new(start, end).italic().color(c.ink));
                        for sp in &mut sub_spans {
                            sp.start += start as u32;
                            sp.end += start as u32;
                        }
                        spans.extend(sub_spans);
                        i += rel + 2;
                        continue;
                    }
                }
            }
        }

        // 普通 UTF-8 字符
        if let Some(ch) = src[i..].chars().next() {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }

    (out, spans)
}

pub(crate) fn rich_line(src: &str, font: TextStyle, color: rune::Color, c: &Palette) -> El {
    let (plain, spans) = parse_inline(src, c);
    let t = text(plain).font(font).color(color).w_full().wrap().selectable(true);
    if spans.is_empty() { t } else { t.spans(spans) }
}

fn is_table_sep_line(line: &str) -> bool {
    let trimmed = line.trim();
    if !trimmed.contains('|') || !trimmed.contains('-') {
        return false;
    }
    trimmed
        .trim_matches('|')
        .split('|')
        .all(|cell| {
            let s = cell.trim();
            !s.is_empty() && s.chars().all(|ch| ch == '-' || ch == ':' || ch == ' ') && s.contains('-')
        })
}

fn split_table_row(line: &str) -> Vec<String> {
    let mut t = line.trim();
    if let Some(rest) = t.strip_prefix('|') {
        t = rest;
    }
    if let Some(rest) = t.strip_suffix('|') {
        t = rest;
    }
    t.split('|').map(|s| s.trim().to_string()).collect()
}

fn is_ordered_item(line: &str) -> Option<(&str, &str)> {
    let trimmed = line.trim_start();
    let dot_pos = trimmed.find(". ")?;
    if dot_pos == 0 || dot_pos > 4 {
        return None;
    }
    let num = &trimmed[..dot_pos];
    if num.bytes().all(|b| b.is_ascii_digit()) {
        Some((num, trimmed[dot_pos + 2..].trim_start()))
    } else {
        None
    }
}

pub(crate) fn render_table(headers: &[String], rows: &[Vec<String>], key_prefix: &str, c: &Palette) -> El {
    let col_count = headers
        .len()
        .max(rows.iter().map(|r| r.len()).max().unwrap_or(0))
        .max(1);

    let mut table = col()
        .key(format!("{key_prefix}-tbl"))
        .w_full()
        .my(6.0)
        .radius(radius::ROW)
        .fill(c.code_bg.alpha(0.55))
        .border(1.0, c.code_edge);

    // 表头（Alma 极简风：加粗主字色 + 极细底线）
    let mut hdr_row = row()
        .w_full()
        .px(12.0)
        .py(8.0)
        .gap(10.0)
        .border_sides([0.0, 0.0, 1.0, 0.0], c.code_edge);
    for ci in 0..col_count {
        let cell_txt = headers.get(ci).map(|s| s.as_str()).unwrap_or("");
        hdr_row = hdr_row.child(
            el().grow(1.0)
                .shrink()
                .min_w(0.0)
                .child(rich_line(cell_txt, ty::label_medium(), c.ink, c)),
        );
    }
    table = table.child(hdr_row);

    // 数据行
    for (ri, r) in rows.iter().enumerate() {
        let is_last = ri + 1 == rows.len();
        let mut r_el = row()
            .key(format!("{key_prefix}-r{ri}"))
            .w_full()
            .px(12.0)
            .py(7.0)
            .gap(10.0);
        if !is_last {
            r_el = r_el.border_sides([0.0, 0.0, 1.0, 0.0], c.hairline);
        }
        for ci in 0..col_count {
            let cell_txt = r.get(ci).map(|s| s.as_str()).unwrap_or("");
            r_el = r_el.child(
                el().grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .child(rich_line(cell_txt, ty::label(), c.ink_muted, c)),
            );
        }
        table = table.child(r_el);
    }

    table
}

/// 将完整 Markdown 文本渲染为结构化 Rune 元素树。
pub fn render_markdown(body: &str, key_prefix: &str, c: &Palette) -> El {
    let body = body.trim();
    if body.is_empty() {
        return text("…").font(ty::body()).color(c.ink_faint).w_full();
    }

    let lines: Vec<&str> = body.lines().collect();
    let mut root = col().w_full().gap(5.0).selection_group(true);
    let mut idx = 0usize;
    let mut block_seq = 0usize;

    while idx < lines.len() {
        let raw = lines[idx];
        let trimmed = raw.trim();

        // 空行跳过
        if trimmed.is_empty() {
            idx += 1;
            continue;
        }

        // 1. 围栏代码块 ```
        if let Some(lang_raw) = trimmed.strip_prefix("```") {
            let lang = lang_raw.trim();
            idx += 1;
            let mut code_lines = Vec::new();
            while idx < lines.len() && !lines[idx].trim_start().starts_with("```") {
                code_lines.push(lines[idx]);
                idx += 1;
            }
            if idx < lines.len() {
                idx += 1;
            }
            let code_str = code_lines.join("\n");
            let code_copy = code_str.clone();
            let lang_label = if lang.is_empty() { "code".to_string() } else { lang.to_ascii_lowercase() };
            let code_header = row()
                .w_full()
                .h(30.0)
                .px(12.0)
                .center_y()
                .justify_between()
                .border_sides([0.0, 0.0, 1.0, 0.0], c.code_edge)
                .child(text(lang_label).font(ty::mono_small()).color(c.ink_faint))
                .child(
                    el().key(format!("{key_prefix}-copy-{block_seq}"))
                        .h(22.0)
                        .px(7.0)
                        .center()
                        .radius(radius::BADGE)
                        .hover(c.hover)
                        .cursor(Cursor::Pointer)
                        .help("复制代码")
                        .on_press(move |_st: &mut State, tx: &mut Tx| {
                            tx.copy(code_copy.clone());
                        })
                        .child(text("复制").font(ty::micro()).color(c.ink_faint)),
                );
            let code_box = col()
                .key(format!("{key_prefix}-code-{block_seq}"))
                .w_full()
                .my(4.0)
                .radius(radius::ROW)
                .fill(c.code_bg)
                .border(1.0, c.code_edge)
                .clip_soft(0.0)
                .child(code_header)
                .child(
                    el().w_full()
                        .px(12.0)
                        .py(10.0)
                        .child(text(code_str).font(ty::mono_small()).color(c.ink).w_full().wrap().selectable(true)),
                );
            root = root.child(code_box);
            block_seq += 1;
            continue;
        }

        // 2. 分隔线 --- / *** / ___
        if trimmed.len() >= 3
            && (trimmed.chars().all(|ch| ch == '-' || ch == ' ')
                || trimmed.chars().all(|ch| ch == '*' || ch == ' ')
                || trimmed.chars().all(|ch| ch == '_' || ch == ' '))
            && trimmed.chars().filter(|ch| !ch.is_whitespace()).count() >= 3
        {
            root = root.child(el().w_full().h(1.0).my(4.0).fill(c.hairline));
            idx += 1;
            block_seq += 1;
            continue;
        }

        // 3. Markdown 表格（当前行含 `|` 且下一行是分隔行 `|---|---|`）
        if trimmed.contains('|') && idx + 1 < lines.len() && is_table_sep_line(lines[idx + 1]) {
            let headers = split_table_row(trimmed);
            idx += 2;
            let mut rows = Vec::new();
            while idx < lines.len() {
                let r_trim = lines[idx].trim();
                if r_trim.is_empty() || !r_trim.contains('|') {
                    break;
                }
                rows.push(split_table_row(r_trim));
                idx += 1;
            }
            root = root.child(render_table(&headers, &rows, &format!("{key_prefix}-{block_seq}"), c));
            block_seq += 1;
            continue;
        }

        // 4. 标题 # / ## / ### / ####
        if let Some(rest) = trimmed.strip_prefix('#') {
            let hashes = 1 + rest.bytes().take_while(|&b| b == b'#').count();
            let after = &rest[hashes - 1..];
            if hashes <= 4 && after.starts_with(' ') {
                let title_txt = after.trim();
                let font = if hashes <= 2 { ty::heading() } else { ty::body_medium() };
                root = root.child(
                    el().key(format!("{key_prefix}-h-{block_seq}"))
                        .w_full()
                        .pt(if block_seq == 0 { 0.0 } else { 4.0 })
                        .child(rich_line(title_txt, font, c.ink, c)),
                );
                idx += 1;
                block_seq += 1;
                continue;
            }
        }

        // 5. 引用块 > ...
        if trimmed.starts_with("> ") || trimmed == ">" {
            let mut q_lines = Vec::new();
            while idx < lines.len() {
                let qt = lines[idx].trim();
                if let Some(rest) = qt.strip_prefix("> ") {
                    q_lines.push(rest);
                    idx += 1;
                } else if qt == ">" {
                    q_lines.push("");
                    idx += 1;
                } else {
                    break;
                }
            }
            root = root.child(
                el().key(format!("{key_prefix}-q-{block_seq}"))
                    .w_full()
                    .pl(12.0)
                    .py(3.0)
                    .border_sides([0.0, 0.0, 0.0, 2.0], c.edge)
                    .child(rich_line(&q_lines.join("\n"), ty::body(), c.ink_muted, c)),
            );
            block_seq += 1;
            continue;
        }

        // 6. 无序列表 - / * / +
        if trimmed.starts_with("- ") || trimmed.starts_with("* ") || trimmed.starts_with("+ ") {
            let item_txt = trimmed[2..].trim_start();
            root = root.child(
                row()
                    .key(format!("{key_prefix}-ul-{block_seq}"))
                    .w_full()
                    .gap(8.0)
                    .pl(3.0)
                    .child(text("•").font(ty::body_medium()).color(c.ink_faint))
                    .child(el().grow(1.0).shrink().min_w(0.0).child(rich_line(item_txt, ty::body(), c.ink, c))),
            );
            idx += 1;
            block_seq += 1;
            continue;
        }

        // 7. 有序列表 1. ...
        if let Some((num, item_txt)) = is_ordered_item(trimmed) {
            root = root.child(
                row()
                    .key(format!("{key_prefix}-ol-{block_seq}"))
                    .w_full()
                    .gap(7.0)
                    .pl(3.0)
                    .child(text(format!("{num}.")).font(ty::mono_small()).color(c.ink_faint))
                    .child(el().grow(1.0).shrink().min_w(0.0).child(rich_line(item_txt, ty::body(), c.ink, c))),
            );
            idx += 1;
            block_seq += 1;
            continue;
        }

        // 8. 普通段落（合并紧邻的普通行）
        let mut p_lines = vec![trimmed];
        idx += 1;
        while idx < lines.len() {
            let nt = lines[idx].trim();
            if nt.is_empty()
                || nt.starts_with("```")
                || nt.starts_with('#')
                || nt.starts_with("- ")
                || nt.starts_with("* ")
                || nt.starts_with("+ ")
                || nt.starts_with("> ")
                || is_ordered_item(nt).is_some()
                || (nt.contains('|') && idx + 1 < lines.len() && is_table_sep_line(lines[idx + 1]))
            {
                break;
            }
            p_lines.push(nt);
            idx += 1;
        }
        root = root.child(
            el().key(format!("{key_prefix}-p-{block_seq}"))
                .w_full()
                .child(rich_line(&p_lines.join("\n"), ty::body(), c.ink, c)),
        );
        block_seq += 1;
    }

    root
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::theme::ThemeKind;

    #[test]
    fn inline_markdown_strips_stars_and_builds_spans() {
        let c = Palette::of(ThemeKind::Frosted);
        let (plain, spans) = parse_inline("**监控项**: 正常 `http://127.0.0.1` *ok*", &c);
        assert_eq!(plain, "监控项: 正常 http://127.0.0.1 ok");
        assert!(!plain.contains('*'));
        assert!(!plain.contains('`'));
        assert_eq!(spans.len(), 3);
        assert_eq!(spans[0].weight, Some(600.0));
        assert!(spans[1].mono);
        assert!(spans[2].italic);
    }

    #[test]
    fn table_and_blocks_render_without_panic() {
        let c = Palette::of(ThemeKind::Frosted);
        let md = "### 监控汇总\n\n| 服务 | 状态 | 延迟 |\n| --- | --- | --- |\n| **健康检查** | 正常 | `1ms` |\n| 离线端口 | 故障 | `0ms` |\n\n- **事件**：1 个未确认\n";
        let _el = render_markdown(md, "test", &c);
        assert!(is_table_sep_line("| --- | :---: | ---: |"));
        assert_eq!(split_table_row("| A | B | C |"), vec!["A", "B", "C"]);
    }

    #[test]
    fn nested_inline_in_link_strike_and_italic() {
        let c = Palette::of(ThemeKind::Frosted);
        let (plain, spans) = parse_inline("[查看 `main.rs`](https://example.com) ~~旧 `api`~~ *含 `code`*", &c);
        assert_eq!(plain, "查看 main.rs 旧 api 含 code");
        assert!(!plain.contains('`'));
        assert!(spans.iter().any(|s| s.mono));
        assert!(spans.iter().any(|s| s.underline.is_some()));
        assert!(spans.iter().any(|s| s.italic));
    }
}
