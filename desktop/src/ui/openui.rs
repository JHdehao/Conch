//! OpenUI Lang → Rune 原生元素树。
//!
//! 与 `~/.claude/skills/openui-report/SKILL.md` 里的组件清单保持同步：
//! Col / Row / Card / Divider / Spacer / Title / Text / Caption / Label / Badge /
//! Markdown / Quote / Code / List / ListItem / Table / Chart / SegmentedControl / Math。
//! 未实现的组件降级成一行 `[Name]` 提示，不影响其余内容。

use std::collections::HashMap;
use rune::{Color, Cursor, El, Shape, TextStyle, canvas_with, col, el, row, text};

use crate::openui::{Node, Val};
use crate::theme::{Palette, radius, ty};
use crate::ui::markdown::{render_markdown, render_table, rich_line};
use crate::State;

struct Ctx<'a> {
    /// 消息级 key 前缀（交互状态 key = `base::$binding`）
    base: &'a str,
    c: &'a Palette,
}

/// 渲染一段 OpenUI Lang。解析失败或模型写废时退回 Markdown 原文显示。
pub fn render_openui(lang: &str, key_prefix: &str, ui_state: &HashMap<String, String>, c: &Palette) -> El {
    let program = match crate::openui::parse(lang) {
        Ok(p) => p,
        Err(_) => return render_markdown(lang, key_prefix, c),
    };
    let prefix = format!("{key_prefix}::");
    let mut overrides = HashMap::new();
    for (k, v) in ui_state {
        if let Some(name) = k.strip_prefix(&prefix) {
            // 兼容旧键名带 `$` 前缀的写法；绑定名本身不含 `$`。
            let name = name.strip_prefix('$').unwrap_or(name);
            overrides.insert(name.to_string(), v.clone());
        }
    }
    let Some(root) = crate::openui::eval_root(&program, &overrides) else {
        return render_markdown(lang, key_prefix, c);
    };
    let ctx = Ctx { base: key_prefix, c };
    el().key(format!("{key_prefix}-openui"))
        .w_full()
        .child(render_node(&root, &format!("{key_prefix}-n"), &ctx, 0))
}

fn render_node(n: &Node, kp: &str, ctx: &Ctx, depth: usize) -> El {
    if depth > 40 {
        return el();
    }
    match n.name.as_str() {
        "Col" => render_col(n, kp, ctx, depth),
        "Row" => render_row(n, kp, ctx, depth),
        "Card" => render_card(n, kp, ctx, depth),
        "Divider" => el().key(kp).w_full().h(1.0).my(4.0).fill(ctx.c.hairline),
        "Spacer" => el().key(kp).grow(1.0),
        "Title" => render_title(n, kp, ctx),
        "Text" => render_text(n, kp, ctx),
        "Caption" => {
            let s = n.str_arg(0, "text").unwrap_or_default();
            let colr = arg_color(n, 1, "color", ctx.c, ctx.c.ink_faint);
            el().key(kp).w_full().child(rich_line(&s, ty::micro(), colr, ctx.c))
        }
        "Label" => {
            let s = n.str_arg(0, "text").unwrap_or_default();
            el().key(kp).w_full().child(rich_line(&s, ty::label_medium(), ctx.c.ink_muted, ctx.c))
        }
        "Badge" => render_badge(n, kp, ctx),
        "Markdown" => {
            let s = n.str_arg(0, "text").unwrap_or_default();
            el().key(kp).w_full().child(render_markdown(&s, kp, ctx.c))
        }
        "Quote" => render_quote(n, kp, ctx),
        "Code" => render_code(n, kp, ctx),
        "List" => render_list(n, kp, ctx, depth),
        "ListItem" => render_list_item(n, kp, ctx, None, depth),
        "Table" => render_table_node(n, kp, ctx),
        "Chart" => render_chart(n, kp, ctx),
        "SegmentedControl" => render_segmented(n, kp, ctx),
        "Math" => {
            let tex = n.str_arg(0, "tex").unwrap_or_default();
            el().key(kp).child(text(tex).font(ty::mono_small()).color(ctx.c.ink_muted))
        }
        _ => render_unknown(n, kp, ctx, depth),
    }
}

// ─────────────────────────── 布局类 ───────────────────────────

fn render_children(n: &Node, kp: &str, ctx: &Ctx, depth: usize) -> Vec<El> {
    let mut out = Vec::new();
    for (i, v) in n.arr_arg(0, "children").iter().enumerate() {
        out.push(render_val(v, &format!("{kp}-c{i}"), ctx, depth + 1));
    }
    out
}

fn render_val(v: &Val, kp: &str, ctx: &Ctx, depth: usize) -> El {
    match v {
        Val::Node(child) => render_node(child, kp, ctx, depth),
        Val::Str(s) => el().key(kp).child(rich_line(s, ty::body(), ctx.c.ink, ctx.c)),
        Val::Binding { .. } => {
            let s = v.display();
            el().key(kp).child(rich_line(&s, ty::body(), ctx.c.ink, ctx.c))
        }
        Val::Null => el(),
        other => {
            let s = other.display();
            el().key(kp).child(rich_line(&s, ty::body(), ctx.c.ink, ctx.c))
        }
    }
}

fn apply_col_align(mut e: El, align: Option<String>) -> El {
    e = match align.as_deref() {
        Some("center") => e.items_center(),
        Some("end") => e.items_end(),
        Some("start") => e.items_start(),
        Some("stretch") => e.items_stretch(),
        _ => e.items_stretch(),
    };
    e
}

fn render_col(n: &Node, kp: &str, ctx: &Ctx, depth: usize) -> El {
    let gap = n.num_arg(1, "gap").unwrap_or(8.0) as f32;
    let mut e = col().key(kp).w_full().gap(gap);
    e = apply_col_align(e, n.str_arg(2, "align"));
    for (i, child) in render_children(n, kp, ctx, depth).into_iter().enumerate() {
        e = e.child(child.key(format!("{kp}-c{i}")));
    }
    e
}

fn render_row(n: &Node, kp: &str, ctx: &Ctx, depth: usize) -> El {
    let gap = n.num_arg(1, "gap").unwrap_or(8.0) as f32;
    let mut e = row().key(kp).w_full().gap(gap);
    e = match n.str_arg(2, "align").as_deref() {
        Some("start") => e.items_start(),
        Some("center") => e.items_center(),
        Some("end") => e.items_end(),
        Some("stretch") => e.items_stretch(),
        _ => e.items_center(),
    };
    e = match n.str_arg(3, "justify").as_deref() {
        Some("center") => e.justify_center(),
        Some("end") => e.justify_end(),
        Some("between") => e.justify_between(),
        Some("start") => e.justify_start(),
        _ => e.justify_start(),
    };
    if n.bool_arg(4, "wrap").unwrap_or(false) {
        e = e.flex_wrap();
    }
    for (i, child) in render_children(n, kp, ctx, depth).into_iter().enumerate() {
        e = e.child(child.key(format!("{kp}-c{i}")));
    }
    e
}

fn render_card(n: &Node, kp: &str, ctx: &Ctx, depth: usize) -> El {
    let variant = n.str_arg(1, "variant").unwrap_or_else(|| "outline".to_string());
    let gap = n.num_arg(2, "gap").unwrap_or(8.0) as f32;
    let pad = n.num_arg(3, "padding").unwrap_or(14.0) as f32;
    let c = ctx.c;
    let mut e = col().key(kp).w_full().gap(gap).px(pad).py(pad).radius(radius::MODAL);
    if variant == "soft" {
        e = e.fill(c.well).border(0.75, c.hairline);
    } else {
        e = e.fill(c.panel).border(1.0, c.hairline);
    }
    for (i, child) in render_children(n, kp, ctx, depth).into_iter().enumerate() {
        e = e.child(child.key(format!("{kp}-c{i}")));
    }
    e
}

// ─────────────────────────── 文本类 ───────────────────────────

fn scaled_style(size: f32, weight: f32, lh: f32) -> TextStyle {
    let k = crate::theme::font_scale();
    TextStyle::new((size * k * 2.0).round() * 0.5, weight).lh((lh * k).round())
}

fn arg_color(n: &Node, idx: usize, name: &str, c: &Palette, default: Color) -> Color {
    match n.str_arg(idx, name).as_deref() {
        None | Some("") => default,
        Some(name) => pcolor(name, c),
    }
}

fn pcolor(name: &str, c: &Palette) -> Color {
    match name {
        "muted" | "subtle" | "neutral" => c.ink_muted,
        "faint" => c.ink_faint,
        "info" => c.info,
        "success" => c.ok,
        "warning" => c.warn,
        "danger" | "error" => c.err,
        "purple" | "pink" | "accent" | "primary" => c.accent,
        _ => c.ink,
    }
}

fn render_title(n: &Node, kp: &str, ctx: &Ctx) -> El {
    let s = n.str_arg(0, "text").unwrap_or_default();
    let (size, weight, lh) = match n.str_arg(1, "size").as_deref() {
        Some("sm") => (13.5, 600.0, 19.0),
        Some("md") => (15.0, 600.0, 22.0),
        Some("lg") => (17.0, 600.0, 24.0),
        Some("xl") => (19.0, 600.0, 27.0),
        Some("2xl") => (22.0, 600.0, 30.0),
        Some("3xl") => (26.0, 700.0, 34.0),
        _ => (19.0, 600.0, 27.0),
    };
    let colr = arg_color(n, 2, "color", ctx.c, ctx.c.ink);
    let style = scaled_style(size, weight, lh);
    el().key(kp).w_full().pt(2.0).child(
        text(s).font(style).color(colr).w_full().wrap().selectable(true),
    )
}

/// 把 Text 的第一个参数（字符串 / 节点数组）拍平成纯文本。
fn flatten_text(v: &Val) -> String {
    match v.resolve() {
        Val::Node(n) => match n.name.as_str() {
            "Math" => n.str_arg(0, "tex").unwrap_or_default(),
            "Icon" => String::new(),
            _ => n.str_arg(0, "text").or_else(|| n.str_arg(0, "label")).unwrap_or_else(|| format!("[{}]", n.name)),
        },
        Val::Arr(items) => items.iter().map(flatten_text).collect(),
        other => other.display(),
    }
}

fn render_text(n: &Node, kp: &str, ctx: &Ctx) -> El {
    let raw = n.pos(0).map(flatten_text).unwrap_or_default();
    let (size, mut weight, lh) = match n.str_arg(1, "size").as_deref() {
        Some("xs") => (11.5, 400.0, 17.5),
        Some("sm") => (12.5, 400.0, 19.0),
        Some("lg") => (15.0, 400.0, 23.0),
        _ => (13.5, 400.0, 21.0),
    };
    match n.str_arg(3, "weight").as_deref() {
        Some("medium") => weight = 500.0,
        Some("semibold") => weight = 600.0,
        _ => {}
    }
    let colr = arg_color(n, 2, "color", ctx.c, ctx.c.ink);
    let style = scaled_style(size, weight, lh);
    el().key(kp).w_full().child(rich_line(&raw, style, colr, ctx.c))
}

fn render_badge(n: &Node, kp: &str, ctx: &Ctx) -> El {
    let s = n.str_arg(0, "text").unwrap_or_default();
    let c = ctx.c;
    let (fg, bg) = match n.str_arg(1, "color").as_deref() {
        Some("info") => (c.info, c.info_wash),
        Some("success") => (c.ok, c.ok_wash),
        Some("warning") => (c.warn, c.warn_wash),
        Some("danger") => (c.err, c.err_wash),
        Some("purple") | Some("pink") => (c.accent, c.accent_wash),
        _ => (c.ink_muted, c.well),
    };
    el().key(kp).h(21.0).px(8.0).center().radius(radius::BADGE).fill(bg).child(
        text(s).font(ty::micro()).color(fg).truncate(),
    )
}

fn render_quote(n: &Node, kp: &str, ctx: &Ctx) -> El {
    let s = n.str_arg(0, "text").unwrap_or_default();
    let cite = n.str_arg(1, "cite");
    let c = ctx.c;
    let mut inner = col().gap(3.0).child(rich_line(&s, ty::body(), c.ink_muted, c));
    if let Some(cite) = cite.filter(|x| !x.is_empty()) {
        inner = inner.child(text(format!("— {cite}")).font(ty::micro()).color(c.ink_faint));
    }
    el().key(kp).w_full().pl(12.0).py(3.0).border_sides([0.0, 0.0, 0.0, 2.0], c.edge).child(inner)
}

fn render_code(n: &Node, kp: &str, ctx: &Ctx) -> El {
    let code = n.str_arg(0, "code").unwrap_or_default();
    let lang = n.str_arg(1, "language").unwrap_or_default();
    let c = ctx.c;
    let mut box_el = col().key(kp).w_full().my(4.0).radius(radius::ROW).fill(c.code_bg).border(1.0, c.code_edge);
    if !lang.is_empty() {
        box_el = box_el.child(
            row()
                .w_full()
                .h(28.0)
                .px(12.0)
                .center_y()
                .border_sides([0.0, 0.0, 1.0, 0.0], c.code_edge)
                .child(text(lang.to_ascii_lowercase()).font(ty::mono_small()).color(c.ink_faint)),
        );
    }
    box_el.child(
        el().w_full()
            .px(12.0)
            .py(10.0)
            .child(text(code).font(ty::mono_small()).color(c.ink).w_full().wrap().selectable(true)),
    )
}

// ─────────────────────────── 列表 / 表格 ───────────────────────────

fn render_list(n: &Node, kp: &str, ctx: &Ctx, depth: usize) -> El {
    let marker = n.str_arg(1, "marker").unwrap_or_else(|| "bullet".to_string());
    let mut col_el = col().key(kp).w_full().gap(6.0);
    for (i, item) in n.arr_arg(0, "items").iter().enumerate() {
        let prefix = match marker.as_str() {
            "number" => Some(format!("{}.", i + 1)),
            "none" => None,
            _ => Some("•".to_string()),
        };
        let child = match item {
            Val::Node(li) if li.name == "ListItem" => {
                render_list_item(li, &format!("{kp}-i{i}"), ctx, prefix, depth + 1)
            }
            other => {
                let txt = other.display();
                render_line_with_prefix(prefix.as_deref(), &txt, &format!("{kp}-i{i}"), ctx)
            }
        };
        col_el = col_el.child(child);
    }
    col_el
}

fn render_line_with_prefix(prefix: Option<&str>, txt: &str, kp: &str, ctx: &Ctx) -> El {
    let mut r = row().key(kp).w_full().gap(8.0).items_start();
    if let Some(p) = prefix {
        r = r.child(
            text(p.to_string())
                .font(ty::body_medium())
                .color(ctx.c.ink_faint)
                .min_w(16.0),
        );
    }
    r.child(
        el().grow(1.0)
            .shrink()
            .min_w(0.0)
            .child(rich_line(txt, ty::body(), ctx.c.ink, ctx.c)),
    )
}

fn render_list_item(
    n: &Node,
    kp: &str,
    ctx: &Ctx,
    prefix: Option<String>,
    depth: usize,
) -> El {
    let title = n.str_arg(0, "title").unwrap_or_default();
    let desc = n.str_arg(1, "description").unwrap_or_default();
    let marker = n.str_arg(2, "marker").or(prefix);
    let mut col_el = col().key(kp).w_full().gap(3.0);
    let mut head = row().w_full().gap(8.0).items_start();
    if let Some(m) = marker {
        head = head.child(
            text(m).font(ty::body_medium()).color(ctx.c.ink_faint).min_w(16.0),
        );
    }
    head = head.child(
        el().grow(1.0)
            .shrink()
            .min_w(0.0)
            .child(rich_line(&title, ty::body_medium(), ctx.c.ink, ctx.c)),
    );
    col_el = col_el.child(head);
    if !desc.trim().is_empty() {
        let pad = if n.arg(2, "marker").is_some() { 24.0 } else { 24.0 };
        col_el = col_el.child(
            el().pl(pad)
                .w_full()
                .child(rich_line(&desc, ty::label(), ctx.c.ink_muted, ctx.c)),
        );
    }
    // ListItem 嵌套子节点（可选）
    let kids = n.arr_arg(3, "children");
    for (i, v) in kids.iter().enumerate() {
        col_el = col_el.child(render_val(v, &format!("{kp}-k{i}"), ctx, depth + 1));
    }
    col_el
}

fn cell_text(v: &Val) -> String {
    match v.resolve() {
        Val::Node(n) => n
            .str_arg(0, "text")
            .or_else(|| n.str_arg(0, "label"))
            .unwrap_or_else(|| format!("[{}]", n.name)),
        other => other.display(),
    }
}

fn render_table_node(n: &Node, kp: &str, ctx: &Ctx) -> El {
    let headers: Vec<String> = n.arr_arg(0, "columns").iter().map(cell_text).collect();
    let rows: Vec<Vec<String>> = n
        .arr_arg(1, "rows")
        .iter()
        .map(|r| match r.resolve() {
            Val::Arr(cells) => cells.iter().map(cell_text).collect(),
            other => vec![other.display()],
        })
        .collect();
    if headers.is_empty() && rows.is_empty() {
        return el().key(kp);
    }
    render_table(&headers, &rows, kp, ctx.c)
}

// ─────────────────────────── 图表 ───────────────────────────

fn chart_palette(c: &Palette) -> Vec<Color> {
    vec![
        c.accent,
        c.ok,
        c.warn,
        c.info,
        c.err,
        c.needs_you,
        c.accent.alpha(0.55),
        c.ok.alpha(0.55),
    ]
}

fn render_chart(n: &Node, kp: &str, ctx: &Ctx) -> El {
    let ctype = n.str_arg(0, "type").unwrap_or_else(|| "bar".to_string()).to_ascii_lowercase();
    let rows: Vec<Vec<(String, Val)>> = n
        .arr_arg(1, "data")
        .iter()
        .map(|r| match r.resolve() {
            Val::Obj(fields) => fields,
            _ => Vec::new(),
        })
        .filter(|r| !r.is_empty())
        .collect();
    if rows.is_empty() {
        return el().key(kp).child(text("（空图表）").font(ty::micro()).color(ctx.c.ink_faint));
    }
    let x_key = n.str_arg(2, "x").unwrap_or_else(|| {
        rows[0]
            .iter()
            .find(|(_, v)| v.resolve().as_num().is_none())
            .map(|(k, _)| k.clone())
            .unwrap_or_else(|| rows[0][0].0.clone())
    });
    let mut series: Vec<String> = n
        .arr_arg(3, "series")
        .iter()
        .map(|v| v.display())
        .filter(|s| !s.is_empty())
        .collect();
    if series.is_empty() {
        for (k, _) in &rows[0] {
            if *k != x_key && rows.iter().any(|r| r.iter().any(|(rk, rv)| rk == k && rv.resolve().as_num().is_some())) {
                series.push(k.clone());
            }
        }
    }
    if series.is_empty() {
        series.push(x_key.clone());
    }
    let cats: Vec<String> = rows
        .iter()
        .map(|r| r.iter().find(|(k, _)| *k == x_key).map(|(_, v)| v.display()).unwrap_or_default())
        .collect();
    let values: Vec<Vec<f64>> = series
        .iter()
        .map(|s| {
            rows.iter()
                .map(|r| {
                    r.iter()
                        .find(|(k, _)| k == s)
                        .and_then(|(_, v)| v.resolve().as_num())
                        .unwrap_or(0.0)
                })
                .collect()
        })
        .collect();
    let height = n
        .num_arg(6, "height")
        .map(|h| h as f32)
        .unwrap_or(160.0)
        .clamp(90.0, 420.0);
    let colors = chart_palette(ctx.c);
    let is_pie = ctype == "pie" || ctype == "donut";

    let ctype_s = ctype.clone();
    let cats_s = cats.clone();
    let vals_s = values.clone();
    let colors_s = colors.clone();
    let mut out = col().key(kp).w_full().gap(6.0);
    out = out.child(
        canvas_with(move |[w, h], _scale| build_chart_shape(&ctype_s, &cats_s, &vals_s, &colors_s, w, h))
            .w_full()
            .h(height),
    );

    if is_pie {
        // 图例：类别 + 数值
        let mut legend = row().w_full().flex_wrap().gap(12.0);
        for (i, cat) in cats.iter().enumerate() {
            let color = colors[i % colors.len()];
            let val = values.first().and_then(|v| v.get(i)).copied().unwrap_or(0.0);
            legend = legend.child(
                row()
                    .gap(5.0)
                    .items_center()
                    .child(el().size(8.0, 8.0).radius(radius::DOT).fill(color))
                    .child(
                        text(format!("{cat} {:.0}", val))
                            .font(ty::micro())
                            .color(ctx.c.ink_muted),
                    ),
            );
        }
        out = out.child(legend);
    } else {
        // 图例：系列（多于一个时显示）
        if series.len() > 1 {
            let mut legend = row().w_full().flex_wrap().gap(12.0);
            for (i, name) in series.iter().enumerate() {
                legend = legend.child(
                    row()
                        .gap(5.0)
                        .items_center()
                        .child(el().size(8.0, 8.0).radius(radius::DOT).fill(colors[i % colors.len()]))
                        .child(text(name.clone()).font(ty::micro()).color(ctx.c.ink_muted)),
                );
            }
            out = out.child(legend);
        }
        // X 轴标签
        if !cats.is_empty() && cats.len() <= 16 {
            let mut labels = row().w_full().gap(4.0);
            for cat in &cats {
                labels = labels.child(
                    el().grow(1.0)
                        .shrink()
                        .min_w(0.0)
                        .justify_center()
                        .child(text(cat.clone()).font(ty::micro()).color(ctx.c.ink_faint).truncate()),
                );
            }
            out = out.child(labels);
        }
    }
    out
}

fn build_chart_shape(ctype: &str, cats: &[String], values: &[Vec<f64>], colors: &[Color], w: f32, h: f32) -> Shape {
    let w = w.max(24.0);
    let h = h.max(24.0);
    let mut shape = Shape::new().view_box(w, h);
    let n_cat = cats.len().max(1);
    let n_series = values.len().max(1);
    match ctype {
        "pie" | "donut" => {
            let vals = values.first().cloned().unwrap_or_default();
            let total: f64 = vals.iter().map(|v| v.max(0.0)).sum();
            let cx = w * 0.5;
            let cy = h * 0.5;
            let r = (w.min(h) * 0.5 - 4.0).max(4.0);
            let inner = if ctype == "donut" { r * 0.58 } else { 0.0 };
            if total <= 0.0 {
                return shape;
            }
            let mut start = -std::f32::consts::FRAC_PI_2 as f64;
            for (i, v) in vals.iter().enumerate() {
                let frac = v.max(0.0) / total;
                let sweep = frac * std::f64::consts::TAU;
                if sweep <= 1e-6 {
                    continue;
                }
                let steps = ((sweep / std::f64::consts::TAU * 96.0).ceil() as usize).max(2);
                let mut outer = Vec::with_capacity(steps + 1);
                let mut inner_pts = Vec::with_capacity(steps + 1);
                for s in 0..=steps {
                    let a = start + sweep * (s as f64 / steps as f64);
                    outer.push([(cx + r * a.cos() as f32), (cy + r * a.sin() as f32)]);
                    if inner > 0.0 {
                        inner_pts.push([cx + inner * a.cos() as f32, cy + inner * a.sin() as f32]);
                    }
                }
                let mut poly = outer;
                if inner > 0.0 {
                    inner_pts.reverse();
                    poly.extend(inner_pts);
                } else {
                    poly.insert(0, [cx, cy]);
                }
                shape = shape.fill(poly, colors[i % colors.len()]);
                start += sweep;
            }
        }
        "line" | "area" => {
            let pad_l = 8.0;
            let pad_r = 8.0;
            let pad_t = 10.0;
            let pad_b = 8.0;
            let plot_w = (w - pad_l - pad_r).max(1.0);
            let plot_h = (h - pad_t - pad_b).max(1.0);
            let max_v = values
                .iter()
                .flat_map(|s| s.iter())
                .cloned()
                .fold(0.0_f64, |a, b| if b > a { b } else { a })
                .max(1e-9);
            for (si, vals) in values.iter().enumerate() {
                let color = colors[si % colors.len()];
                let pts: Vec<[f32; 2]> = vals
                    .iter()
                    .enumerate()
                    .map(|(i, v)| {
                        let x = if vals.len() <= 1 {
                            pad_l + plot_w * 0.5
                        } else {
                            pad_l + (i as f32 / (vals.len() - 1) as f32) * plot_w
                        };
                        let y = pad_t + (1.0 - (*v / max_v) as f32) * plot_h;
                        [x, y]
                    })
                    .collect();
                if ctype == "area" && !pts.is_empty() {
                    let mut poly = pts.clone();
                    let base = pad_t + plot_h;
                    poly.push([pts[pts.len() - 1][0], base]);
                    poly.push([pts[0][0], base]);
                    shape = shape.fill(poly, color.alpha(0.16));
                }
                if pts.len() >= 2 {
                    shape = shape.stroke(pts, 2.2, color);
                } else if pts.len() == 1 {
                    shape = shape.fill(circle_pts(pts[0][0], pts[0][1], 3.0), color);
                }
            }
        }
        _ => {
            // bar（scatter 等未知类型也按柱状兜底）
            let pad_l = 8.0;
            let pad_r = 8.0;
            let pad_t = 10.0;
            let pad_b = 6.0;
            let plot_w = (w - pad_l - pad_r).max(1.0);
            let plot_h = (h - pad_t - pad_b).max(1.0);
            let max_v = values
                .iter()
                .flat_map(|s| s.iter())
                .cloned()
                .fold(0.0_f64, |a, b| if b > a { b } else { a })
                .max(1e-9);
            let group_w = plot_w / n_cat as f32;
            let inner_w = (group_w * 0.72).max(2.0);
            let bar_w = (inner_w / n_series as f32).max(1.0);
            let base = pad_t + plot_h;
            for ci in 0..n_cat {
                let group_x = pad_l + ci as f32 * group_w + (group_w - inner_w) * 0.5;
                for si in 0..n_series {
                    let v = values.get(si).and_then(|s| s.get(ci)).copied().unwrap_or(0.0);
                    let frac = (v.max(0.0) / max_v) as f32;
                    let bh = (frac * plot_h).max(if v > 0.0 { 1.5 } else { 0.0 });
                    if bh <= 0.0 {
                        continue;
                    }
                    let bx = group_x + si as f32 * bar_w;
                    let bw = (bar_w - 1.5).max(0.8);
                    shape = shape.rounded_rect([bx, base - bh, bw, bh], 2.0, colors[si % colors.len()]);
                }
            }
        }
    }
    shape
}

fn circle_pts(cx: f32, cy: f32, r: f32) -> Vec<[f32; 2]> {
    (0..=16)
        .map(|i| {
            let a = i as f32 / 16.0 * std::f32::consts::TAU;
            [cx + r * a.cos(), cy + r * a.sin()]
        })
        .collect()
}

// ─────────────────────────── 交互 ───────────────────────────

fn render_segmented(n: &Node, kp: &str, ctx: &Ctx) -> El {
    let c = ctx.c;
    let (bind_name, cur) = match n.arg(0, "value") {
        Some(Val::Binding { name, value }) => (Some(name.clone()), value.resolve().display()),
        other => (None, other.map(|v| v.display()).unwrap_or_default()),
    };
    let block = n.bool_arg(2, "block").unwrap_or(false);
    let options: Vec<(String, String)> = n
        .arr_arg(1, "options")
        .iter()
        .map(|ov| match ov.resolve() {
            Val::Obj(fields) => {
                let val = fields
                    .iter()
                    .find(|(k, _)| k == "value")
                    .map(|(_, v)| v.display())
                    .unwrap_or_default();
                let label = fields
                    .iter()
                    .find(|(k, _)| k == "label")
                    .map(|(_, v)| v.display())
                    .unwrap_or_else(|| val.clone());
                (val, label)
            }
            other => {
                let s = other.display();
                (s.clone(), s)
            }
        })
        .collect();
    let mut wrap = row().key(kp).gap(3.0).px(3.0).py(3.0).radius(radius::CONTROL).fill(c.well).border(0.75, c.hairline);
    if block {
        wrap = wrap.w_full();
    }
    for (i, (val, label)) in options.into_iter().enumerate() {
        let active = val == cur;
        let mut btn = el()
            .key(format!("{kp}-o{i}"))
            .h(27.0)
            .px(11.0)
            .center()
            .radius(radius::CONTROL)
            .fill(if active { c.selected_wash } else { Color::TRANSPARENT })
            .hover(if active { c.selected_wash } else { c.hover })
            .cursor(Cursor::Pointer)
            .child(
                text(label)
                    .font(if active { ty::label_medium() } else { ty::label() })
                    .color(if active { c.ink } else { c.ink_muted }),
            );
        if block {
            btn = btn.grow(1.0).justify_center();
        }
        if let Some(name) = bind_name.clone() {
            // 绑定名不含 `$`，与 render_openui 读取 overrides 的键保持一致。
            let state_key = format!("{}::{}", ctx.base, name);
            let value = val.clone();
            btn = btn.on_press(move |st: &mut State| {
                st.openui_state.insert(state_key.clone(), value.clone());
            });
        }
        wrap = wrap.child(btn);
    }
    wrap
}

fn render_unknown(n: &Node, kp: &str, ctx: &Ctx, depth: usize) -> El {
    let mut col_el = col().key(kp).w_full().gap(4.0).child(
        text(format!("[{}]", n.name))
            .font(ty::micro())
            .color(ctx.c.ink_faint),
    );
    for (i, v) in n.arr_arg(0, "children").iter().enumerate() {
        col_el = col_el.child(render_val(v, &format!("{kp}-u{i}"), ctx, depth + 1));
    }
    col_el
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::theme::ThemeKind;

    #[test]
    fn renders_sample_report_without_panic() {
        let c = Palette::of(ThemeKind::Dark);
        let lang = r#"
root = Col([head, badges, table, chart, seg, text], 10)
head = Title("测试报告", "xl")
badges = Row([Badge("延迟", "info"), Badge("正常", "success")], 6)
table = Table(["指标", "值"], [["P50", 12], ["P99", 88]])
chart = Chart("bar", [{name: "A", v: 3}, {name: "B", v: 5}], "name", ["v"])
seg = SegmentedControl($mode, ["概览", "明细"])
text = Text($mode == "概览" ? "当前是概览" : "当前是明细", "sm", "muted")
$mode = "概览"
"#;
        let st = HashMap::new();
        let _el = render_openui(lang, "openui-test-0", &st, &c);
        // 交互切换后也能正常渲染
        let mut st2 = HashMap::new();
        st2.insert("openui-test-0::mode".to_string(), "明细".to_string());
        let _el2 = render_openui(lang, "openui-test-0", &st2, &c);
    }

    #[test]
    fn all_chart_types_render() {
        let c = Palette::of(ThemeKind::Light);
        for ty_name in ["bar", "line", "area", "pie", "donut"] {
            let lang = format!(
                "root = Chart(\"{ty_name}\", [{{x: \"A\", v: 3}}, {{x: \"B\", v: 5}}], \"x\", [\"v\"])"
            );
            let _el = render_openui(&lang, "k", &HashMap::new(), &c);
        }
    }

    #[test]
    fn invalid_lang_falls_back_to_markdown() {
        let c = Palette::of(ThemeKind::Dark);
        let _el = render_openui("root = Col([", "k", &HashMap::new(), &c);
    }

    fn headless_view(s: &crate::State, _cx: &mut rune::Cx<crate::State>) -> El {
        let c = Palette::of(ThemeKind::Dark);
        let lang = r#"root = Col([SegmentedControl($tab, ["A", "B"]), Text($tab == "A" ? "是A" : "是B")])"#;
        let stream = col().w_full()
            .px(24.0).py(16.0).gap(12.0)
            .selection_group(true)
            .child(el().key("m").w_full().child(render_openui(lang, "t-0", &s.openui_state, &c)));
        col().w_full()
            .size(600.0, 400.0)
            .grow(1.0).shrink().min_h(0.0).items_center()
            .scroll(rune::ScrollSpec { stick_bottom: true })
            .child(stream)
    }

    #[test]
    fn headless_click_segment_updates_state() {
        let mut rt = rune::Runtime::new(
            crate::State::new(None),
            headless_view,
            (600.0, 400.0),
            rune::Env::new(true, 1.0),
        );
        rt.frame(0.0);
        let rect = rt
            .elements()
            .into_iter()
            .find(|e| e.key.as_deref() == Some("t-0-n-c0-o1"))
            .expect("segmented option element")
            .rect;
        rt.pointer_down(rect[0] + 4.0, rect[1] + 4.0);
        rt.pointer_up(rect[0] + 4.0, rect[1] + 4.0);
        rt.frame(1.0 / 60.0);
        assert_eq!(
            rt.state.openui_state.get("t-0::tab").map(String::as_str),
            Some("B")
        );
        // 点击后的重渲染必须真正用上覆盖值（不只是写入 state）。
        let c = Palette::of(ThemeKind::Dark);
        let lang = r#"root = Col([SegmentedControl($tab, ["A", "B"]), Text($tab == "A" ? "是A" : "是B")])"#;
        let a11y = rt.accessibility_json().to_string();
        assert!(a11y.contains("是B"), "点击后界面未更新：{a11y}");
        let _ = render_openui(lang, "t-0", &rt.state.openui_state, &c);
    }
}
