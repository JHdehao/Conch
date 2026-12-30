//! 共享极简精密 UI 原语。

pub mod chat;
pub mod hub;
pub mod markdown;
pub mod openui;
pub mod preview;
pub mod room;
pub mod screenshot;

use std::rc::Rc;

use rune::shape::Shape;
use rune::{
    Color, Cursor, El, PopupItem, PopupMenu, SurfaceFit, TextEdit, Tx, auto_grow, canvas, col, edit_access, el, row,
    text, text_input,
};

use crate::model::{Attachment, format_bytes};
use crate::theme::{Palette, radius, ty};
use crate::{AttachTarget, State};

pub fn glow_dot(size: f32, color: Color, lit: bool, c: &Palette) -> El {
    el().size(size, size)
        .radius(radius::DOT)
        .fill(color)
        .box_shadow(if lit { c.glow(color, 7.0) } else { rune::Shadow::default() })
}

pub fn badge(label: &str, fg: Color, bg: Color) -> El {
    el().px(7.0)
        .py(2.0)
        .radius(radius::BADGE)
        .fill(bg)
        .child(text(label).font(ty::micro()).color(fg))
}

pub fn ghost_btn(key: impl Into<String>, label: &str, c: &Palette) -> El {
    el().key(key.into())
        .h(28.0)
        .px(9.0)
        .center()
        .radius(radius::CONTROL)
        .hover(c.hover)
        .press(c.selected_wash)
        .cursor(Cursor::Pointer)
        .child(text(label).font(ty::label_medium()).color(c.ink_muted))
}

#[allow(dead_code)]
pub fn btn(key: impl Into<String>, label: &str, c: &Palette) -> El {
    let mut b = el()
        .key(key.into())
        .h(30.0)
        .px(12.0)
        .center()
        .radius(radius::CONTROL)
        .fill(c.well)
        .hover(c.hover)
        .press(c.selected_wash)
        .cursor(Cursor::Pointer)
        .child(text(label).font(ty::label_medium()).color(c.ink));
    if c.frosted {
        b = b.border(0.75, c.rim);
    }
    b
}

pub fn primary_btn(key: impl Into<String>, label: &str, c: &Palette) -> El {
    el().key(key.into())
        .h(30.0)
        .px(13.0)
        .center()
        .radius(radius::CONTROL)
        .fill(c.primary_fill)
        .hover(c.primary_hover)
        .press(c.primary_fill)
        .cursor(Cursor::Pointer)
        .child(text(label).font(ty::label_medium()).color(c.primary_ink))
}

pub fn danger_btn(key: impl Into<String>, label: &str, c: &Palette) -> El {
    el().key(key.into())
        .h(30.0)
        .px(12.0)
        .center()
        .radius(radius::CONTROL)
        .fill(c.err_wash)
        .hover(c.err.alpha(0.24))
        .press(c.err_wash)
        .cursor(Cursor::Pointer)
        .child(text(label).font(ty::label_medium()).color(c.err))
}

pub fn tab_chip(key: impl Into<String>, label: &str, active: bool, c: &Palette) -> El {
    let mut chip = el()
        .key(key.into())
        .h(27.0)
        .px(10.0)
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
    if active {
        chip = chip.border(0.75, c.edge);
    }
    chip
}

pub fn line_input(
    key: impl Into<String>,
    edit: &TextEdit,
    placeholder: &str,
    mono: bool,
    c: &Palette,
    accessor: fn(&mut State) -> &mut TextEdit,
) -> El {
    let key_s = key.into();
    let key_mid = key_s.clone();
    let mut inp = text_input(edit, if mono { ty::mono_small() } else { ty::body() })
        .key(key_s)
        .single_line()
        .placeholder(placeholder, c.ink_faint)
        .label(placeholder)
        .color(c.ink)
        .caret(c.accent, c.accent_wash)
        .h(30.0)
        .px(10.0)
        .py(5.0)
        .radius(radius::CONTROL)
        .clip_soft(0.0)
        .fill(c.well.alpha(if c.frosted { 0.55 } else { 0.72 }))
        .focus_ring(1.25, 0.0, c.accent.alpha(0.55))
        .on_edit(accessor)
        .on_middle_press(move |_st: &mut State, tx: &mut Tx| {
            let k = key_mid.clone();
            tx.read_primary_selection(move |st: &mut State, primary, tx| {
                let txt = primary
                    .filter(|s| !s.is_empty())
                    .or_else(|| (!st.last_selection.is_empty()).then(|| st.last_selection.clone()));
                if let Some(t) = txt {
                    accessor(st).insert(&t);
                    tx.focus(k, false);
                } else {
                    tx.read_clipboard(move |st: &mut State, content, tx| {
                        let t = content.text();
                        if !t.is_empty() {
                            accessor(st).insert(t);
                            tx.focus(k, false);
                        }
                    });
                }
            });
        });
    if c.frosted {
        inp = inp.border(0.75, c.rim);
    }
    inp
}

/// 现代多行自增长输入区（透明无边框，嵌于 Composer 悬浮卡片内部；Enter 提交，Shift+Enter 换行，支持滚轮中键粘贴）。
pub fn composer_input<F>(
    key: impl Into<String>,
    edit: &TextEdit,
    placeholder: &str,
    min_lines: usize,
    max_lines: usize,
    c: &Palette,
    accessor: F,
    on_submit: impl Fn(&mut State) + 'static,
) -> El
where
    F: for<'a> Fn(&'a mut State) -> &'a mut TextEdit + 'static,
{
    let key_s = key.into();
    let key_mid = key_s.clone();
    let acc = Rc::new(accessor);
    let acc_edit = Rc::clone(&acc);
    let acc_mid = Rc::clone(&acc);

    let field = text_input(edit, ty::body())
        .key(key_s)
        .placeholder(placeholder, c.ink_faint)
        .label(placeholder)
        .color(c.ink)
        .caret(c.accent, c.accent_wash)
        .reveal_caret_on_focus(true)
        .w_full()
        .on_edit(edit_access(move |s: &mut State| (acc_edit)(s)))
        .on_middle_press(move |_st: &mut State, tx: &mut Tx| {
            let k = key_mid.clone();
            let a1 = Rc::clone(&acc_mid);
            tx.read_primary_selection(move |st: &mut State, primary, tx| {
                let txt = primary
                    .filter(|s| !s.is_empty())
                    .or_else(|| (!st.last_selection.is_empty()).then(|| st.last_selection.clone()));
                if let Some(t) = txt {
                    (a1)(st).insert(&t);
                    tx.focus(k, false);
                } else {
                    let a2 = Rc::clone(&a1);
                    tx.read_clipboard(move |st: &mut State, content, tx| {
                        let t = content.text();
                        if !t.is_empty() {
                            (a2)(st).insert(t);
                            tx.focus(k, false);
                        }
                    });
                }
            });
        })
        .on_submit(move |st: &mut State, _tx| {
            on_submit(st);
        });
    auto_grow(field, min_lines, max_lines)
}

/// Alma 风格极简圆形/药丸发送按钮：中性纯黑白反色，禁用时低调融入底色，无刺眼荧光阴影。
pub fn send_pill_btn(key: impl Into<String>, label: &str, enabled: bool, c: &Palette) -> El {
    let is_icon_only = label.chars().count() <= 2;
    let mut b = el()
        .key(key.into())
        .h(28.0)
        .center()
        .radius(radius::PILL)
        .cursor(if enabled { Cursor::Pointer } else { Cursor::Default })
        .fill(if enabled { c.primary_fill } else { c.btn_fill })
        .hover(if enabled { c.primary_hover } else { c.btn_fill })
        .press(if enabled { c.primary_fill } else { c.btn_fill })
        .child(
            text(label)
                .font(ty::label_medium())
                .color(if enabled { c.primary_ink } else { c.ink_faint }),
        );
    b = if is_icon_only { b.w(28.0) } else { b.px(12.0) };
    b
}

/// 精致线性搜索放大镜图标（Canvas 绘制，对齐 Alma 顶栏图标语言）。
pub fn search_icon(color: Color) -> El {
    let segs = 18usize;
    let cx = 6.8_f32;
    let cy = 6.8_f32;
    let r = 4.3_f32;
    let ring: Vec<[f32; 2]> = (0..=segs)
        .map(|i| {
            let a = (i as f32 / segs as f32) * std::f32::consts::TAU;
            [cx + r * a.cos(), cy + r * a.sin()]
        })
        .collect();
    let s = Shape::new()
        .view_box(16.0, 16.0)
        .stroke(ring, 1.3, color)
        .stroke(vec![[10.0, 10.0], [13.5, 13.5]], 1.35, color);
    canvas(s).size(14.0, 14.0)
}

/// 精致线性新建会话图标（圆角方框 + 右上斜笔，对齐 Alma 侧栏新建图标）。
pub fn compose_icon(color: Color) -> El {
    let s = Shape::new()
        .view_box(16.0, 16.0)
        .stroke(
            vec![
                [9.2, 2.6],
                [3.2, 2.6],
                [2.6, 3.2],
                [2.6, 12.8],
                [3.2, 13.4],
                [12.8, 13.4],
                [13.4, 12.8],
                [13.4, 6.8],
            ],
            1.25,
            color,
        )
        .stroke(vec![[7.2, 8.8], [13.2, 2.8]], 1.35, color);
    canvas(s).size(14.0, 14.0)
}

pub fn section_head(title: &str, right: String, c: &Palette) -> El {
    row()
        .w_full()
        .px(24.0)
        .pt(16.0)
        .pb(6.0)
        .center_y()
        .justify_between()
        .child(text(title).font(ty::section()).color(c.ink_faint))
        .child(text(right).font(ty::mono_small()).color(c.ink_faint))
}

/// 精致线性上下文窗口圆形进度环（Canvas 抗锯齿圆环，12 点钟顺时针增长）。
pub fn context_ring_shape(ratio: f32, size: f32, stroke: f32, track: Color, fill_col: Color) -> Shape {
    let r = (size * 0.5) - stroke * 0.65;
    let cx = size * 0.5;
    let cy = size * 0.5;
    let segs = 40usize;
    let mut ring_pts = Vec::with_capacity(segs + 1);
    for i in 0..=segs {
        let a = -std::f32::consts::FRAC_PI_2 + (i as f32 / segs as f32) * std::f32::consts::TAU;
        ring_pts.push([cx + r * a.cos(), cy + r * a.sin()]);
    }
    let mut shape = Shape::new().view_box(size, size).stroke(ring_pts, stroke, track);

    let clamped = ratio.clamp(0.0, 1.0);
    if clamped > 0.005 {
        let arc_segs = ((segs as f32 * clamped).ceil() as usize).max(2);
        let mut arc_pts = Vec::with_capacity(arc_segs + 1);
        for i in 0..=arc_segs {
            let frac = (i as f32 / arc_segs as f32) * clamped;
            let a = -std::f32::consts::FRAC_PI_2 + frac * std::f32::consts::TAU;
            arc_pts.push([cx + r * a.cos(), cy + r * a.sin()]);
        }
        shape = shape.stroke(arc_pts, stroke, fill_col);
    }
    shape
}

pub fn context_ring_btn(key: impl Into<String>, ratio: f32, active: bool, tooltip: String, c: &Palette) -> El {
    let ring_col = if ratio >= 0.90 {
        c.err
    } else if ratio >= 0.72 {
        c.warn
    } else if active {
        c.accent
    } else {
        c.ink_muted
    };
    let track_col = c.ink_faint.alpha(0.24);
    let shape = context_ring_shape(ratio.max(0.02), 18.0, 2.1, track_col, ring_col);
    el().key(key.into())
        .size(28.0, 28.0)
        .center()
        .radius(radius::CONTROL)
        .fill(if active { c.selected_wash } else { Color::TRANSPARENT })
        .hover(c.hover)
        .press(c.selected_wash)
        .cursor(Cursor::Pointer)
        .help(tooltip)
        .child(canvas(shape).size(18.0, 18.0))
}

/// 精致线性文件夹上传图标（Canvas 绘制，像素级清晰）。
fn folder_icon(color: Color) -> El {
    let s = Shape::new()
        .view_box(16.0, 16.0)
        .stroke(
            vec![
                [2.0, 4.5],
                [2.0, 12.5],
                [14.0, 12.5],
                [14.0, 5.8],
                [8.2, 5.8],
                [6.7, 3.8],
                [2.0, 3.8],
                [2.0, 4.5],
            ],
            1.3,
            color,
        );
    canvas(s).size(15.0, 15.0)
}

/// 微信同款精致线性剪刀图标（Canvas 绘制，双刃交叉 + 双指环）。
fn scissors_icon(color: Color) -> El {
    let mut s = Shape::new()
        .view_box(16.0, 16.0)
        .stroke(vec![[4.2, 11.2], [12.5, 3.0]], 1.3, color)
        .stroke(vec![[11.8, 11.2], [3.5, 3.0]], 1.3, color);
    // 底部两个圆环
    for cx in [4.2_f32, 11.8_f32] {
        let cy = 11.8_f32;
        let r = 2.0_f32;
        let pts: Vec<[f32; 2]> = (0..=14)
            .map(|i| {
                let a = (i as f32 / 14.0) * std::f32::consts::TAU;
                [cx + r * a.cos(), cy + r * a.sin()]
            })
            .collect();
        s = s.stroke(pts, 1.25, color);
    }
    canvas(s).size(15.0, 15.0)
}

/// 输入框左下角多媒体工具组：文件上传按钮 + 微信风格分裂截图按钮 `[✂ | ∨]`。
pub fn composer_media_tools(
    key_prefix: &str,
    target: AttachTarget,
    hide_on_shot: bool,
    c: &Palette,
) -> El {
    let t_file = target.clone();
    let t_shot = target.clone();
    let t_menu = target;
    let menu_anchor = format!("{key_prefix}-shot-menu");
    let menu_anchor_c = menu_anchor.clone();

    let file_btn = el()
        .key(format!("{key_prefix}-attach-file"))
        .size(28.0, 26.0)
        .center()
        .radius(radius::CONTROL)
        .hover(c.hover)
        .press(c.selected_wash)
        .cursor(Cursor::Pointer)
        .help("上传文件或图片")
        .on_press(move |st: &mut State| {
            st.trigger_file_picker(t_file.clone());
        })
        .child(folder_icon(c.ink_muted));

    let shot_split = row()
        .key(format!("{key_prefix}-shot-group"))
        .h(26.0)
        .center_y()
        .radius(radius::CONTROL)
        .fill(c.well.alpha(0.35))
        .border(0.75, c.hairline)
        .clip_soft(0.0)
        .child(
            el().key(format!("{key_prefix}-shot-main"))
                .size(28.0, 26.0)
                .center()
                .hover(c.hover)
                .press(c.selected_wash)
                .cursor(Cursor::Pointer)
                .help(if hide_on_shot {
                    "截图并红框/红笔标注（当前默认：隐藏窗口截图）"
                } else {
                    "截图并红框/红笔标注（当前默认：直接截图）"
                })
                .on_press(move |st: &mut State| {
                    let hide = st.screenshot_hide_window;
                    st.trigger_screenshot(t_shot.clone(), hide);
                })
                .child(scissors_icon(c.ink_muted)),
        )
        .child(el().w(1.0).h(14.0).fill(c.hairline))
        .child(
            el().key(menu_anchor)
                .size(18.0, 26.0)
                .center()
                .hover(c.hover)
                .press(c.selected_wash)
                .cursor(Cursor::Pointer)
                .help("更多截图选项（直接截图 / 隐藏窗口截图 / 粘贴剪贴板图片）")
                .on_press(move |st: &mut State, tx: &mut Tx| {
                    let default_hide = st.screenshot_hide_window;
                    let menu = PopupMenu::new()
                        .item(PopupItem::new("shot_direct", "直接截图并标注"))
                        .item(PopupItem::new("shot_hide", "隐藏当前窗口截图并标注"))
                        .separator()
                        .item(
                            PopupItem::new("toggle_default_hide", "默认截图时隐藏当前窗口")
                                .checked(default_hide),
                        )
                        .item(PopupItem::new("paste_clip_img", "从剪贴板粘贴图片"));
                    let t_cb = t_menu.clone();
                    tx.popup_menu(menu, menu_anchor_c.clone(), move |st: &mut State, picked, _tx| {
                        match picked {
                            Some("shot_direct") => st.trigger_screenshot(t_cb.clone(), false),
                            Some("shot_hide") => st.trigger_screenshot(t_cb.clone(), true),
                            Some("toggle_default_hide") => st.screenshot_hide_window = !st.screenshot_hide_window,
                            Some("paste_clip_img") => st.trigger_paste_clipboard_image(t_cb.clone()),
                            _ => {}
                        }
                    });
                })
                .child(text("∨").font(ty::micro()).color(c.ink_faint)),
        );

    row().gap(4.0).center_y().child(file_btn).child(shot_split)
}

/// Composer 输入框顶部待发送附件预览条（图片展示圆角缩略图，右键支持复制/剪切/重新标注/移除）。
pub fn attachment_strip(key_prefix: &str, target: AttachTarget, attachments: &[Attachment], c: &Palette) -> El {
    if attachments.is_empty() {
        return el();
    }
    let mut list = row().w_full().px(12.0).pt(10.0).pb(2.0).gap(8.0).flex_wrap();
    for att in attachments {
        let t_rm = target.clone();
        let t_ctx = target.clone();
        let aid = att.id.clone();
        let aid_ctx = att.id.clone();
        let path_ctx = att.path.clone();
        let path_open = att.path.clone();
        let is_image = att.is_image;
        let card_key = format!("{key_prefix}-att-{}", att.id);
        let card_anchor = card_key.clone();

        let meta_txt = match att.dimensions {
            Some((w, h)) => format!("{w}×{h} · {}", format_bytes(att.size_bytes)),
            None => format_bytes(att.size_bytes),
        };
        let preview = if let Some(px) = &att.thumb {
            el().size(46.0, 46.0)
                .radius(radius::CONTROL)
                .clip_soft(0.0)
                .border(0.75, c.edge)
                .pixels_fit(px, SurfaceFit::Fill)
        } else {
            el().size(36.0, 36.0)
                .radius(radius::CONTROL)
                .fill(c.accent_wash)
                .center()
                .child(text(if att.is_image { "图" } else { "文" }).font(ty::micro()).color(c.accent))
        };
        list = list.child(
            row()
                .key(card_key)
                .pl(5.0)
                .pr(6.0)
                .py(5.0)
                .gap(8.0)
                .center_y()
                .radius(radius::ROW)
                .fill(c.well.alpha(0.55))
                .hover(c.hover)
                .border(0.75, c.edge)
                .cursor(Cursor::Pointer)
                .help(if is_image {
                    "右键：复制图片 / 剪切图片 / 重新标注编辑 / 移除"
                } else {
                    "右键：复制路径 / 剪切 / 移除"
                })
                .on_press(move |st: &mut State| {
                    crate::preview::open(st, &path_open);
                })
                .on_secondary_press(move |_st: &mut State, _pos, tx: &mut Tx| {
                    let menu = if is_image {
                        PopupMenu::new()
                            .item(PopupItem::new("copy_img", "复制图片"))
                            .item(PopupItem::new("cut_img", "剪切图片"))
                            .item(PopupItem::new("edit_img", "重新标注编辑"))
                            .separator()
                            .item(PopupItem::new("copy_path", "复制文件路径"))
                            .item(PopupItem::new("remove", "移除").destructive(true))
                    } else {
                        PopupMenu::new()
                            .item(PopupItem::new("copy_path", "复制文件路径"))
                            .item(PopupItem::new("cut_file", "剪切"))
                            .separator()
                            .item(PopupItem::new("remove", "移除").destructive(true))
                    };
                    let t_cb = t_ctx.clone();
                    let aid_cb = aid_ctx.clone();
                    let path_cb = path_ctx.clone();
                    tx.popup_menu(menu, card_anchor.clone(), move |st: &mut State, picked, tx| {
                        match picked {
                            Some("copy_img") => crate::runtime::copy_image_file_to_clipboard(path_cb.clone()),
                            Some("cut_img") => {
                                crate::runtime::copy_image_file_to_clipboard(path_cb.clone());
                                st.remove_attachment(&t_cb, &aid_cb);
                            }
                            Some("edit_img") => {
                                st.open_attachment_in_editor(t_cb.clone(), aid_cb.clone(), path_cb.clone());
                            }
                            Some("copy_path") => tx.copy(path_cb.clone()),
                            Some("cut_file") => {
                                tx.copy(path_cb.clone());
                                st.remove_attachment(&t_cb, &aid_cb);
                            }
                            Some("remove") => st.remove_attachment(&t_cb, &aid_cb),
                            _ => {}
                        }
                    });
                })
                .child(preview)
                .child(
                    col()
                        .max_w(160.0)
                        .gap(2.0)
                        .child(text(att.name.as_str()).font(ty::label()).color(c.ink).truncate())
                        .child(text(meta_txt).font(ty::micro()).color(c.ink_faint)),
                )
                .child(
                    el().key(format!("{key_prefix}-att-rm-{}", att.id))
                        .size(20.0, 20.0)
                        .center()
                        .radius(radius::DOT)
                        .hover(c.err_wash)
                        .cursor(Cursor::Pointer)
                        .help("移除此附件")
                        .on_press(move |st: &mut State| {
                            st.remove_attachment(&t_rm, &aid);
                        })
                        .child(text("×").font(ty::label_medium()).color(c.ink_faint)),
                ),
        );
    }
    list
}
