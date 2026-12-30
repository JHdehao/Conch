//! 工作区画布渲染（递归平铺分屏树 + 自由浮动玻璃窗口画布）。

use rune::{Cursor, Drag, El, Phase, Tx, col, el, row, text};

use crate::pane::{PaneNode, SplitAxis};
use crate::theme::{Palette, radius, ty};
use crate::ui::chat;
use crate::State;

fn find_leaf_in_node<'a>(node: &'a PaneNode, target_id: usize) -> Option<(usize, &'a Option<String>, &'a rune::TextEdit)> {
    match node {
        PaneNode::Leaf { id, conv_id, input } if *id == target_id => Some((*id, conv_id, input)),
        PaneNode::Leaf { .. } => None,
        PaneNode::Split { first, second, .. } => {
            find_leaf_in_node(first, target_id).or_else(|| find_leaf_in_node(second, target_id))
        }
    }
}

pub(super) fn render_pane_tree(
    state: &State,
    node: &PaneNode,
    is_single_pane: bool,
    avail_w: f32,
    avail_h: f32,
    c: &Palette,
) -> El {
    // 若用户点击了某窗格「⤢ 最大化」，临时独占渲染该叶子窗格，不破坏底层分屏树
    if let Some(max_id) = state.maximized_pane_id {
        if let Some((lid, conv_id, input)) = find_leaf_in_node(node, max_id) {
            let conv = conv_id
                .as_deref()
                .and_then(|cid| state.conversations.iter().find(|x| x.id == cid));
            return match conv {
                Some(cv) => chat::chat_pane(state, lid, cv, input, false, true, c),
                None => chat::new_session_pane(state, lid, input, false, true, c),
            };
        }
    }

    match node {
        PaneNode::Leaf { id, conv_id, input } => {
            let is_focused = state.focused_pane_id == *id;
            let conv = conv_id
                .as_deref()
                .and_then(|cid| state.conversations.iter().find(|x| x.id == cid));
            match conv {
                Some(cv) => chat::chat_pane(state, *id, cv, input, is_single_pane, is_focused, c),
                None => chat::new_session_pane(state, *id, input, is_single_pane, is_focused, c),
            }
        }
        PaneNode::Split { id, axis, ratio, first, second } => {
            let split_id = *id;
            let r = ratio.clamp(0.15, 0.85);
            let (fw, fh, sw, sh) = match axis {
                SplitAxis::Horizontal => (avail_w * r, avail_h, avail_w * (1.0 - r), avail_h),
                SplitAxis::Vertical => (avail_w, avail_h * r, avail_w, avail_h * (1.0 - r)),
            };
            let first_el = el()
                .grow(r)
                .shrink()
                .min_w(0.0)
                .min_h(0.0)
                .w_full()
                .h_full()
                .child(render_pane_tree(state, first, false, fw, fh, c));
            let second_el = el()
                .grow(1.0 - r)
                .shrink()
                .min_w(0.0)
                .min_h(0.0)
                .w_full()
                .h_full()
                .child(render_pane_tree(state, second, false, sw, sh, c));
            match axis {
                SplitAxis::Horizontal => {
                    let span_w = avail_w.max(240.0);
                    let handle = el()
                        .key(format!("pane-drag-h-{split_id}"))
                        .w(5.0)
                        .h_full()
                        .center()
                        .cursor(Cursor::ResizeColumn)
                        .hover(c.accent.alpha(0.32))
                        .help("左右拖拽调整窗格比例（双击还原 50/50）")
                        .on_drag(move |st: &mut State, drag: &mut Drag, tx: &mut Tx| {
                            match drag.phase {
                                Phase::Down => drag.data = st.root_pane.split_ratio(split_id).unwrap_or(0.5),
                                Phase::Move | Phase::Up => {
                                    let next = (drag.data + drag.dx / span_w).clamp(0.15, 0.85);
                                    st.set_split_ratio(split_id, next);
                                }
                            }
                            tx.instant();
                        })
                        .on_double_press(move |st: &mut State| {
                            st.set_split_ratio(split_id, 0.5);
                        })
                        .child(el().w(1.0).h_full().fill(c.hairline));
                    row()
                        .key(format!("pane-split-h-{id}"))
                        .w_full()
                        .h_full()
                        .min_w(0.0)
                        .min_h(0.0)
                        .child(first_el)
                        .child(handle)
                        .child(second_el)
                }
                SplitAxis::Vertical => {
                    let span_h = avail_h.max(200.0);
                    let handle = el()
                        .key(format!("pane-drag-v-{split_id}"))
                        .w_full()
                        .h(5.0)
                        .center()
                        .cursor(Cursor::ResizeRow)
                        .hover(c.accent.alpha(0.32))
                        .help("上下拖拽调整窗格比例（双击还原 50/50）")
                        .on_drag(move |st: &mut State, drag: &mut Drag, tx: &mut Tx| {
                            match drag.phase {
                                Phase::Down => drag.data = st.root_pane.split_ratio(split_id).unwrap_or(0.5),
                                Phase::Move | Phase::Up => {
                                    let next = (drag.data + drag.dy / span_h).clamp(0.15, 0.85);
                                    st.set_split_ratio(split_id, next);
                                }
                            }
                            tx.instant();
                        })
                        .on_double_press(move |st: &mut State| {
                            st.set_split_ratio(split_id, 0.5);
                        })
                        .child(el().w_full().h(1.0).fill(c.hairline));
                    col()
                        .key(format!("pane-split-v-{id}"))
                        .w_full()
                        .h_full()
                        .min_w(0.0)
                        .min_h(0.0)
                        .child(first_el)
                        .child(handle)
                        .child(second_el)
                }
            }
        }
    }
}

/// 自由浮动画布模式：每个代理窗格是可自由拖拽位置、右下角缩放大小、点击置顶 z-order 的独立玻璃悬浮窗。
pub(super) fn render_free_canvas(state: &State, canvas_w: f32, canvas_h: f32, c: &Palette) -> El {
    let mut leaves = Vec::new();
    state.root_pane.collect_leaves(&mut leaves);

    let mut windows: Vec<(usize, String, Option<String>, crate::model::FloatingWindow)> = Vec::new();
    for (idx, (pid, cid_opt)) in leaves.into_iter().enumerate() {
        let win_key = cid_opt.clone().unwrap_or_else(|| format!("__new_pane_{pid}"));
        let rect = state.floating_windows.get(&win_key).copied().unwrap_or(crate::model::FloatingWindow {
            x: 18.0 + (idx as f32) * 34.0,
            y: 18.0 + (idx as f32) * 28.0,
            w: (canvas_w * 0.46).clamp(360.0, 620.0),
            h: (canvas_h * 0.78).clamp(340.0, 680.0),
            z_order: idx as u64,
        });
        windows.push((pid, win_key, cid_opt, rect));
    }
    windows.sort_by_key(|(_, _, _, fw)| fw.z_order);

    let mut stage = el()
        .key("free-canvas-stage")
        .w_full()
        .h_full()
        .clip_soft(0.0)
        .fill(c.substrate.alpha(0.35));

    if windows.is_empty() {
        return stage.child(
            col()
                .w_full()
                .h_full()
                .center()
                .gap(8.0)
                .child(text("自由画布暂无打开的会话窗口").font(ty::heading()).color(c.ink_muted))
                .child(text("请先从侧边栏或舰队总览打开会话，或切回平铺分屏").font(ty::label()).color(c.ink_faint)),
        );
    }

    for (pane_id, win_key, cid_opt, fw) in windows {
        let conv_opt = cid_opt
            .as_deref()
            .and_then(|cid| state.conversations.iter().find(|x| x.id == cid));
        if cid_opt.is_some() && conv_opt.is_none() {
            continue;
        }
        let Some((_, _, input_ref)) = find_leaf_in_node(&state.root_pane, pane_id) else { continue };
        let is_focused = state.focused_pane_id == pane_id;
        let title_label = match conv_opt {
            Some(conv) => format!("{} · {}", conv.display_title(), conv.host_name),
            None => "新会话".to_string(),
        };
        let key_front = win_key.clone();
        let key_move = win_key.clone();
        let key_resize = win_key.clone();
        let init_x = fw.x;
        let init_y = fw.y;
        let init_w = fw.w;
        let init_h = fw.h;
        let max_x = (canvas_w - 140.0).max(60.0);
        let max_y = (canvas_h - 100.0).max(60.0);

        // 顶部独立自由拖拽条（拖动整个窗口坐标，零干扰内部消息划词）
        let drag_bar = row()
            .key(format!("fw-drag-{win_key}"))
            .w_full()
            .h(22.0)
            .px(10.0)
            .gap(6.0)
            .center_y()
            .fill(if is_focused { c.accent_wash } else { c.well.alpha(0.65) })
            .border_sides([0.0, 0.0, 1.0, 0.0], c.hairline)
            .cursor(Cursor::Grab)
            .help("按住此处自由拖动窗口位置")
            .on_drag(move |st: &mut State, drag: &mut Drag, tx: &mut Tx| {
                match drag.phase {
                    Phase::Down => {
                        st.focused_pane_id = pane_id;
                        st.bring_floating_to_front(&key_move);
                        if !st.floating_windows.contains_key(&key_move) {
                            st.floating_windows.insert(
                                key_move.clone(),
                                crate::model::FloatingWindow {
                                    x: init_x,
                                    y: init_y,
                                    w: init_w,
                                    h: init_h,
                                    z_order: st.next_z_order,
                                },
                            );
                        }
                        if let Some(cur) = st.floating_windows.get(&key_move) {
                            st.floating_drag_origin = Some((key_move.clone(), cur.x, cur.y, cur.w, cur.h));
                        }
                    }
                    Phase::Move | Phase::Up => {
                        let (ox, oy) = st
                            .floating_drag_origin
                            .as_ref()
                            .filter(|(k, ..)| k == &key_move)
                            .map(|(_, x, y, ..)| (*x, *y))
                            .unwrap_or((init_x, init_y));
                        if let Some(cur) = st.floating_windows.get_mut(&key_move) {
                            cur.x = (ox + drag.dx).clamp(0.0, max_x);
                            cur.y = (oy + drag.dy).clamp(0.0, max_y);
                        }
                        if matches!(drag.phase, Phase::Up) {
                            st.floating_drag_origin = None;
                        }
                    }
                }
                tx.instant();
            })
            .child(text("⋮⋮").font(ty::micro()).color(if is_focused { c.accent } else { c.ink_faint }))
            .child(
                text(title_label)
                    .font(ty::micro())
                    .color(c.ink_muted)
                    .truncate()
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0),
            )
            .child(
                text(format!("{}×{}", fw.w.round() as i32, fw.h.round() as i32))
                    .font(ty::micro())
                    .color(c.ink_faint),
            );

        // 右下角自由缩放手柄
        let resize_grip = el()
            .key(format!("fw-resize-{win_key}"))
            .absolute((fw.w - 16.0).max(0.0), (fw.h - 16.0).max(0.0))
            .size(16.0, 16.0)
            .center()
            .cursor(Cursor::ResizeNwse)
            .help("按住右下角自由调整窗口大小")
            .on_drag(move |st: &mut State, drag: &mut Drag, tx: &mut Tx| {
                match drag.phase {
                    Phase::Down => {
                        st.focused_pane_id = pane_id;
                        st.bring_floating_to_front(&key_resize);
                        if !st.floating_windows.contains_key(&key_resize) {
                            st.floating_windows.insert(
                                key_resize.clone(),
                                crate::model::FloatingWindow {
                                    x: init_x,
                                    y: init_y,
                                    w: init_w,
                                    h: init_h,
                                    z_order: st.next_z_order,
                                },
                            );
                        }
                        if let Some(cur) = st.floating_windows.get(&key_resize) {
                            st.floating_drag_origin = Some((key_resize.clone(), cur.x, cur.y, cur.w, cur.h));
                        }
                    }
                    Phase::Move | Phase::Up => {
                        let (ow, oh) = st
                            .floating_drag_origin
                            .as_ref()
                            .filter(|(k, ..)| k == &key_resize)
                            .map(|(_, _, _, w, h)| (*w, *h))
                            .unwrap_or((init_w, init_h));
                        if let Some(cur) = st.floating_windows.get_mut(&key_resize) {
                            cur.w = (ow + drag.dx).clamp(300.0, (canvas_w - cur.x).max(320.0));
                            cur.h = (oh + drag.dy).clamp(240.0, (canvas_h - cur.y).max(260.0));
                        }
                        if matches!(drag.phase, Phase::Up) {
                            st.floating_drag_origin = None;
                        }
                    }
                }
                tx.instant();
            })
            .child(text("◢").font(ty::micro()).color(c.ink_faint.alpha(0.65)));

        let body_pane = match conv_opt {
            Some(conv) => chat::chat_pane(state, pane_id, conv, input_ref, false, is_focused, c),
            None => chat::new_session_pane(state, pane_id, input_ref, false, is_focused, c),
        };

        let win_box = c.apply_glass(
            el().key(format!("fw-win-{win_key}"))
                .absolute(fw.x, fw.y)
                .size(fw.w, fw.h)
                .radius(radius::MODAL)
                .clip_soft(0.0)
                .fill(c.ground)
                .border(
                    if is_focused { 1.5 } else { 1.0 },
                    if is_focused { c.accent.alpha(0.78) } else { c.edge },
                )
                .box_shadow(c.composer_shadow())
                .on_press(move |st: &mut State| {
                    st.focused_pane_id = pane_id;
                    st.bring_floating_to_front(&key_front);
                })
                .child(
                    col()
                        .w_full()
                        .h_full()
                        .min_h(0.0)
                        .child(drag_bar)
                        .child(
                            el().w_full()
                                .grow(1.0)
                                .shrink()
                                .min_h(0.0)
                                .child(body_pane),
                        ),
                )
                .child(resize_grip),
            16.0,
        );

        stage = stage.child(win_box);
    }

    stage
}
