//! Conch-Rune 顶层视图（借鉴 Orca ADE 多会话并行编排布局）：
//! - 侧边栏：Fleet 舰队总览 + 在线主机置顶（离线默认折叠）+ 并行会话列表（支持一键固定到右分屏 ◫）
//! - 顶栏：一键切换 `Fleet 舰队` / `单栏` / `双栏 Split`
//! - 主工作区：Fleet 并行网格 / 单栏沉浸 / 双栏并排实时监控

use rune::tok::motion;
use rune::{
    Color, Cursor, Cx, Drag, El, Key, KeyEvent, Phase, PopupEntry, PopupItem, PopupMenu, PopupMenuRequest, ScrollSpec,
    Tx, col, el, row, text, text_input,
};

use crate::model::{AgentKind, ConvStatus, HistorySession, format_token_count};
use crate::pane::{PaneNode, SplitAxis};
use crate::theme::{FontSizePreset, FontStylePreset, Palette, radius, ty};
use crate::ui::{
    badge, chat, compose_icon, ghost_btn, glow_dot, hub, room as room_ui, screenshot, search_icon, tab_chip,
};
use crate::{RightDrawer, State, WorkspaceArrangeMode, WorkspaceLayout};

#[derive(Clone)]
enum SidebarEntrySource {
    Live(String),
    History { host_name: String, sess: HistorySession },
}

#[derive(Clone)]
struct SidebarSessionEntry {
    key: String,
    title: String,
    host_id: String,
    host_name: String,
    kind: AgentKind,
    cwd: String,
    session_id: Option<String>,
    time_label: String,
    sort_mtime: i64,
    is_active: bool,
    is_waiting: bool,
    is_error: bool,
    is_selected: bool,
    source: SidebarEntrySource,
}

fn short_rel_time(mtime: i64) -> String {
    if mtime <= 0 {
        return String::new();
    }
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let diff = (now - mtime).max(0);
    if diff < 60 {
        "刚刚".into()
    } else if diff < 3600 {
        format!("{}m", diff / 60)
    } else if diff < 86400 {
        format!("{}h", diff / 3600)
    } else {
        format!("{}d", diff / 86400)
    }
}

fn render_sidebar_session_row(state: &State, entry: &SidebarSessionEntry, wide: bool, c: &Palette) -> El {
    let key = entry.key.clone();
    let is_pinned = state.pinned_keys.contains(&key);
    let is_unread = state.unread_keys.contains(&key);
    let is_archived = state.archived_keys.contains(&key);
    let is_renaming = state.renaming_key.as_deref() == Some(key.as_str());

    if is_renaming {
        return row()
            .key(format!("sb-ren-{key}"))
            .w_full()
            .h(34.0)
            .px(8.0)
            .gap(6.0)
            .center_y()
            .radius(radius::ROW)
            .fill(c.selected_wash)
            .border(1.0, c.accent.alpha(0.6))
            .child(
                text_input(&state.rename_edit, ty::label())
                    .key(format!("sb-ren-inp-{key}"))
                    .single_line()
                    .color(c.ink)
                    .caret(c.accent, c.accent_wash)
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .on_edit(|st: &mut State| &mut st.rename_edit)
                    .on_submit(|st: &mut State, _tx| {
                        st.commit_rename();
                    }),
            )
            .child(
                ghost_btn(format!("sb-ren-ok-{key}"), "✓", c).on_press(|st: &mut State| {
                    st.commit_rename();
                }),
            );
    }

    let menu_btn_key = format!("sb-menu-{key}");
    let menu_anchor = menu_btn_key.clone();
    let e_open = entry.clone();
    let e_menu = entry.clone();

    let menu_btn = el()
        .key(menu_btn_key)
        .size(22.0, 22.0)
        .center()
        .radius(radius::DOT)
        .hover(c.btn_hover)
        .cursor(Cursor::Pointer)
        .help("更多操作")
        .on_press(move |_st: &mut State, tx: &mut Tx| {
            let copy_sub = {
                let mut m = PopupMenu::new()
                    .item(PopupItem::new("copy_title", "复制标题"))
                    .item(PopupItem::new("copy_cwd", "复制工作目录路径"));
                if e_menu.session_id.is_some() {
                    m = m.item(PopupItem::new("copy_sid", "复制 Session ID"));
                }
                m
            };
            let fork_sub = PopupMenu::new()
                .item(PopupItem::new("fork_cwd", "在同目录新建会话"))
                .item(PopupItem::new("fork_wt", "新建隔离 Worktree 会话"));
            let split_sub = PopupMenu::new()
                .item(PopupItem::new("split_right", "向右拆分"))
                .item(PopupItem::new("split_down", "向下拆分"))
                .item(PopupItem::new("split_replace", "替换当前窗格"));

            let menu = PopupMenu::new()
                .item(PopupItem::new("rename", "重命名"))
                .item(PopupItem::new("pin", if is_pinned { "取消置顶" } else { "置顶" }))
                .item(PopupItem::new("unread", if is_unread { "标记为已读" } else { "标记为未读" }))
                .separator()
                .submenu("复制", copy_sub)
                .submenu("派生会话", fork_sub)
                .submenu("分屏", split_sub)
                .separator()
                .item(PopupItem::new("archive", if is_archived { "取消归档" } else { "归档" }))
                .item(PopupItem::new("delete", "删除").destructive(true));

            let e_pick = e_menu.clone();
            tx.popup_menu(menu, menu_anchor.clone(), move |st: &mut State, picked, tx| {
                let Some(id) = picked else { return };
                match id {
                    "rename" => st.start_rename(e_pick.key.clone(), &e_pick.title),
                    "pin" => st.toggle_pin(&e_pick.key),
                    "unread" => st.toggle_unread(&e_pick.key),
                    "copy_title" => tx.copy(e_pick.title.clone()),
                    "copy_cwd" => tx.copy(e_pick.cwd.clone()),
                    "copy_sid" => {
                        if let Some(sid) = e_pick.session_id.clone() {
                            tx.copy(sid);
                        }
                    }
                    "fork_cwd" => st.fork_session_in_focused(&e_pick.host_id, e_pick.kind, &e_pick.cwd, false),
                    "fork_wt" => st.fork_session_in_focused(&e_pick.host_id, e_pick.kind, &e_pick.cwd, true),
                    "split_right" => match &e_pick.source {
                        SidebarEntrySource::Live(cid) => {
                            st.open_conversation_with_mode(cid.clone(), Some(SplitAxis::Horizontal))
                        }
                        SidebarEntrySource::History { host_name, sess } => {
                            st.open_history_with_mode(host_name, sess, Some(SplitAxis::Horizontal))
                        }
                    },
                    "split_down" => match &e_pick.source {
                        SidebarEntrySource::Live(cid) => {
                            st.open_conversation_with_mode(cid.clone(), Some(SplitAxis::Vertical))
                        }
                        SidebarEntrySource::History { host_name, sess } => {
                            st.open_history_with_mode(host_name, sess, Some(SplitAxis::Vertical))
                        }
                    },
                    "split_replace" => match &e_pick.source {
                        SidebarEntrySource::Live(cid) => st.open_conversation_with_mode(cid.clone(), None),
                        SidebarEntrySource::History { host_name, sess } => {
                            st.open_history_with_mode(host_name, sess, None)
                        }
                    },
                    "archive" => st.toggle_archive(&e_pick.key),
                    "delete" => match &e_pick.source {
                        SidebarEntrySource::Live(cid) => st.close_conversation(cid),
                        SidebarEntrySource::History { .. } => {
                            st.hidden_history_keys.insert(e_pick.key.clone());
                            st.pinned_keys.remove(&e_pick.key);
                            st.archived_keys.remove(&e_pick.key);
                            st.save_ui_prefs();
                        }
                    },
                    _ => {}
                }
            });
        })
        .child(text("⋮").font(ty::label_medium()).color(c.ink_faint));

    let lead_indicator = if entry.is_waiting {
        glow_dot(6.0, c.needs_you, true, c)
    } else if entry.is_active {
        glow_dot(6.0, c.ok, true, c)
    } else if entry.is_error {
        glow_dot(5.5, c.err, false, c)
    } else if is_unread {
        glow_dot(5.5, c.needs_you, false, c)
    } else if is_pinned {
        text("★").font(ty::micro()).color(c.ink_faint)
    } else {
        let glyph = match entry.kind {
            AgentKind::Claude => "✳",
            AgentKind::Codex => "◎",
            AgentKind::Agy => "✦",
            AgentKind::Freehand => "◈",
            AgentKind::Dsh => "▸",
        };
        text(glyph).font(ty::micro()).color(c.ink_faint.alpha(0.75))
    };

    let mut top_line = row()
        .w_full()
        .gap(7.0)
        .center_y()
        .child(el().w(12.0).center().child(lead_indicator))
        .child(
            text(entry.title.as_str())
                .font(if entry.is_selected || is_unread || entry.is_waiting {
                    ty::label_medium()
                } else {
                    ty::label()
                })
                .color(if entry.is_selected || is_unread || entry.is_waiting {
                    c.ink
                } else {
                    c.ink_muted
                })
                .truncate()
                .grow(1.0)
                .shrink()
                .min_w(0.0),
        );
    if entry.is_waiting {
        top_line = top_line.child(
            row()
                .gap(4.0)
                .center_y()
                .child(el().size(5.0, 5.0).radius(radius::DOT).fill(c.needs_you))
                .child(text("待回答").font(ty::micro()).color(c.needs_you)),
        );
    } else if is_unread {
        top_line = top_line.child(
            row()
                .gap(4.0)
                .center_y()
                .child(el().size(5.0, 5.0).radius(radius::DOT).fill(c.needs_you))
                .child(text("未读").font(ty::micro()).color(c.needs_you)),
        );
    } else if entry.is_active {
        top_line = top_line.child(text("运行").font(ty::micro()).color(c.ok));
    } else if !entry.time_label.is_empty() {
        top_line = top_line.child(text(entry.time_label.as_str()).font(ty::micro()).color(c.ink_faint));
    }

    let main_click = if wide {
        let meta_line = row()
            .w_full()
            .pl(10.0)
            .gap(5.0)
            .center_y()
            .child(badge(&entry.host_name, c.ink_muted, c.well))
            .child(badge(entry.kind.short_badge(), c.accent, c.accent_wash))
            .child(
                text(entry.cwd.as_str())
                    .font(ty::mono_small())
                    .color(c.ink_faint)
                    .truncate()
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0),
            );
        col()
            .grow(1.0)
            .shrink()
            .min_w(0.0)
            .gap(3.0)
            .cursor(Cursor::Pointer)
            .help(format!(
                "{} · {}\n目录：{}",
                entry.kind.display_name(),
                entry.host_name,
                entry.cwd
            ))
            .on_press(move |st: &mut State| match &e_open.source {
                SidebarEntrySource::Live(cid) => st.open_conversation_with_mode(cid.clone(), None),
                SidebarEntrySource::History { host_name, sess } => st.open_history_with_mode(host_name, sess, None),
            })
            .child(top_line)
            .child(meta_line)
    } else {
        top_line
            .grow(1.0)
            .shrink()
            .min_w(0.0)
            .h_full()
            .cursor(Cursor::Pointer)
            .help(format!(
                "{} · {}\n目录：{}",
                entry.kind.display_name(),
                entry.host_name,
                entry.cwd
            ))
            .on_press(move |st: &mut State| match &e_open.source {
                SidebarEntrySource::Live(cid) => st.open_conversation_with_mode(cid.clone(), None),
                SidebarEntrySource::History { host_name, sess } => st.open_history_with_mode(host_name, sess, None),
            })
    };

    let mut row_el = row()
        .key(format!("sb-row-{key}"))
        .w_full()
        .pl(6.0)
        .pr(5.0)
        .gap(4.0)
        .center_y()
        .radius(radius::ROW)
        .fill(if entry.is_selected { c.selected_wash } else { Color::TRANSPARENT })
        .hover(if entry.is_selected { c.selected_wash } else { c.hover })
        .child(main_click)
        .child(menu_btn);
    let row_h = (35.0 * crate::theme::font_scale().max(1.0)).round();
    row_el = if wide { row_el.py(6.0) } else { row_el.h(row_h) };
    if entry.is_selected {
        row_el = row_el.border(0.75, c.edge);
    }
    row_el
}

/// Linux / 窗口内自绘浮层菜单卡片（对齐截图磨砂玻璃风格，支持一级菜单 + 右侧悬浮二级子菜单 + 防溢出定位）。
fn render_popup_overlay(state: &State, req: &PopupMenuRequest, win_size: (f32, f32), c: &Palette) -> El {
    let entries = req.menu().entries();
    let menu_w = 232.0_f32;
    let est_h: f32 = entries
        .iter()
        .map(|e| match e {
            PopupEntry::Separator => 9.0,
            _ => 32.0,
        })
        .sum::<f32>()
        + 12.0;

    let (raw_x, raw_y) = if let Some([ax, ay, _aw, ah]) = req.anchor_rect() {
        (ax, ay + ah + 4.0)
    } else {
        let p = req.point();
        (p.x, p.y)
    };
    let (win_w, win_h) = (win_size.0.max(400.0), win_size.1.max(300.0));
    let left = if raw_x + menu_w + 12.0 > win_w {
        (win_w - menu_w - 12.0).max(8.0)
    } else {
        raw_x.max(8.0)
    };
    let top = if raw_y + est_h + 12.0 > win_h {
        (win_h - est_h - 12.0).max(8.0)
    } else {
        raw_y.max(8.0)
    };

    let mut list = col().w_full().gap(2.0);
    let mut active_sub: Option<(f32, &PopupMenu)> = None;
    let mut cur_y = top + 6.0;

    for (idx, entry) in entries.iter().enumerate() {
        match entry {
            PopupEntry::Separator => {
                list = list.child(el().w_full().h(1.0).my(3.0).fill(c.hairline));
                cur_y += 9.0;
            }
            PopupEntry::Item(item) => {
                let item_id = item.id().to_string();
                let destructive = item.is_destructive();
                let enabled = item.is_enabled();
                let checked = item.is_checked();
                list = list.child(
                    row()
                        .key(format!("pm-it-{idx}-{item_id}"))
                        .w_full()
                        .h(30.0)
                        .px(10.0)
                        .gap(8.0)
                        .center_y()
                        .radius(radius::CONTROL)
                        .hover(if enabled { c.hover } else { Color::TRANSPARENT })
                        .cursor(if enabled { Cursor::Pointer } else { Cursor::Default })
                        .on_hover(|st: &mut State| {
                            if st.open_submenu_idx.is_some() {
                                st.open_submenu_idx = None;
                            }
                        })
                        .on_press(move |st: &mut State, tx: &mut Tx| {
                            if !enabled {
                                return;
                            }
                            st.open_popup = None;
                            st.open_submenu_idx = None;
                            tx.resolve_popup_menu(Some(item_id.as_str()));
                        })
                        .child(
                            text(item.title())
                                .font(if checked { ty::label_medium() } else { ty::label() })
                                .color(if !enabled {
                                    c.ink_faint
                                } else if destructive {
                                    c.err
                                } else if checked {
                                    c.accent
                                } else {
                                    c.ink
                                })
                                .truncate()
                                .grow(1.0),
                        )
                        .child(if checked {
                            text("✓").font(ty::micro()).color(c.accent)
                        } else {
                            el()
                        }),
                );
                cur_y += 32.0;
            }
            PopupEntry::Submenu { title, menu, enabled } => {
                let is_open = state.open_submenu_idx == Some(idx);
                if is_open {
                    active_sub = Some((cur_y - 6.0, menu));
                }
                let en = *enabled;
                list = list.child(
                    row()
                        .key(format!("pm-sub-{idx}"))
                        .w_full()
                        .h(30.0)
                        .px(10.0)
                        .gap(8.0)
                        .center_y()
                        .radius(radius::CONTROL)
                        .fill(if is_open { c.selected_wash } else { Color::TRANSPARENT })
                        .hover(if en { c.hover } else { Color::TRANSPARENT })
                        .cursor(if en { Cursor::Pointer } else { Cursor::Default })
                        .on_hover(move |st: &mut State| {
                            if en && st.open_submenu_idx != Some(idx) {
                                st.open_submenu_idx = Some(idx);
                            }
                        })
                        .on_press(move |st: &mut State| {
                            if !en {
                                return;
                            }
                            st.open_submenu_idx = Some(idx);
                        })
                        .child(
                            text(title.as_str())
                                .font(ty::label())
                                .color(if en { c.ink } else { c.ink_faint })
                                .grow(1.0),
                        )
                        .child(text(">").font(ty::mono_small()).color(c.ink_faint)),
                );
                cur_y += 32.0;
            }
            _ => {}
        }
    }

    let main_card = c.apply_glass(
        col()
            .key("popup-menu-card")
            .absolute(left, top)
            .w(menu_w)
            .padding(6.0)
            .radius(radius::MODAL)
            .fill(c.panel)
            .border(1.0, if c.frosted { c.rim } else { c.edge })
            .box_shadow(c.composer_shadow())
            .child(list),
        22.0,
    );

    let sub_card = if let Some((sy, sub_menu)) = active_sub {
        let sub_w = 200.0_f32;
        let sub_h: f32 = sub_menu.entries().len() as f32 * 32.0 + 12.0;
        let sub_left = if left + menu_w + 2.0 + sub_w + 12.0 <= win_w {
            left + menu_w + 2.0
        } else {
            (left - sub_w - 2.0).max(8.0)
        };
        let sub_top = if sy + sub_h + 12.0 > win_h {
            (win_h - sub_h - 12.0).max(8.0)
        } else {
            sy.max(8.0)
        };
        let mut sub_list = col().w_full().gap(2.0);
        for (si, se) in sub_menu.entries().iter().enumerate() {
            if let PopupEntry::Item(item) = se {
                let item_id = item.id().to_string();
                let destructive = item.is_destructive();
                sub_list = sub_list.child(
                    row()
                        .key(format!("pm-sub-it-{si}-{item_id}"))
                        .w_full()
                        .h(30.0)
                        .px(10.0)
                        .center_y()
                        .radius(radius::CONTROL)
                        .hover(c.hover)
                        .cursor(Cursor::Pointer)
                        .on_press(move |st: &mut State, tx: &mut Tx| {
                            st.open_popup = None;
                            st.open_submenu_idx = None;
                            tx.resolve_popup_menu(Some(item_id.as_str()));
                        })
                        .child(
                            text(item.title())
                                .font(ty::label())
                                .color(if destructive { c.err } else { c.ink })
                                .truncate()
                                .grow(1.0),
                        ),
                );
            }
        }
        c.apply_glass(
            col()
                .key("popup-submenu-card")
                .absolute(sub_left, sub_top)
                .w(sub_w)
                .padding(6.0)
                .radius(radius::MODAL)
                .fill(c.panel)
                .border(1.0, if c.frosted { c.rim } else { c.edge })
                .box_shadow(c.composer_shadow())
                .child(sub_list),
            22.0,
        )
    } else {
        el()
    };

    // 全屏透明点击拦截层（点外部自动收起菜单）+ 主菜单卡片 + 二级子菜单卡片
    el().key("popup-overlay-root")
        .absolute(0.0, 0.0)
        .w_full()
        .h_full()
        .child(
            el().key("popup-backdrop")
                .absolute(0.0, 0.0)
                .w_full()
                .h_full()
                .on_press(|st: &mut State, tx: &mut Tx| {
                    st.open_popup = None;
                    st.open_submenu_idx = None;
                    tx.resolve_popup_menu(None);
                }),
        )
        .child(main_card)
        .child(sub_card)
}

fn find_leaf_in_node<'a>(node: &'a PaneNode, target_id: usize) -> Option<(usize, &'a Option<String>, &'a rune::TextEdit)> {
    match node {
        PaneNode::Leaf { id, conv_id, input } if *id == target_id => Some((*id, conv_id, input)),
        PaneNode::Leaf { .. } => None,
        PaneNode::Split { first, second, .. } => {
            find_leaf_in_node(first, target_id).or_else(|| find_leaf_in_node(second, target_id))
        }
    }
}

fn render_pane_tree(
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
fn render_free_canvas(state: &State, canvas_w: f32, canvas_h: f32, c: &Palette) -> El {
    let mut leaves = Vec::new();
    state.root_pane.collect_leaves(&mut leaves);

    let mut windows: Vec<(usize, String, crate::model::FloatingWindow)> = Vec::new();
    for (idx, (pid, cid_opt)) in leaves.into_iter().enumerate() {
        let Some(cid) = cid_opt else { continue };
        let rect = state.floating_windows.get(&cid).copied().unwrap_or(crate::model::FloatingWindow {
            x: 18.0 + (idx as f32) * 34.0,
            y: 18.0 + (idx as f32) * 28.0,
            w: (canvas_w * 0.46).clamp(360.0, 620.0),
            h: (canvas_h * 0.78).clamp(340.0, 680.0),
            z_order: idx as u64,
        });
        windows.push((pid, cid, rect));
    }
    windows.sort_by_key(|(_, _, fw)| fw.z_order);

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

    for (pane_id, cid, fw) in windows {
        let Some(conv) = state.conversations.iter().find(|x| x.id == cid) else { continue };
        let Some((_, _, input_ref)) = find_leaf_in_node(&state.root_pane, pane_id) else { continue };
        let is_focused = state.focused_pane_id == pane_id;
        let cid_front = cid.clone();
        let cid_move = cid.clone();
        let cid_resize = cid.clone();
        let init_x = fw.x;
        let init_y = fw.y;
        let init_w = fw.w;
        let init_h = fw.h;
        let max_x = (canvas_w - 140.0).max(60.0);
        let max_y = (canvas_h - 100.0).max(60.0);

        // 顶部独立自由拖拽条（拖动整个窗口坐标，零干扰内部消息划词）
        let drag_bar = row()
            .key(format!("fw-drag-{cid}"))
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
                        st.bring_floating_to_front(&cid_move);
                        if !st.floating_windows.contains_key(&cid_move) {
                            st.floating_windows.insert(
                                cid_move.clone(),
                                crate::model::FloatingWindow {
                                    x: init_x,
                                    y: init_y,
                                    w: init_w,
                                    h: init_h,
                                    z_order: st.next_z_order,
                                },
                            );
                        }
                        if let Some(cur) = st.floating_windows.get(&cid_move) {
                            // 将 (x, y) 编码进 drag.data 不够存两维，改用步进增量或从基准计算：
                            // 这里以 init_x/init_y 为捕获起点配合 drag.dx/drag.dy 精确平移！
                            drag.data = cur.x;
                        }
                    }
                    Phase::Move | Phase::Up => {
                        if let Some(cur) = st.floating_windows.get_mut(&cid_move) {
                            cur.x = (init_x + drag.dx).clamp(0.0, max_x);
                            cur.y = (init_y + drag.dy).clamp(0.0, max_y);
                        }
                    }
                }
                tx.instant();
            })
            .child(text("⋮⋮").font(ty::micro()).color(if is_focused { c.accent } else { c.ink_faint }))
            .child(
                text(format!("{} · {}", conv.display_title(), conv.host_name))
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
            .key(format!("fw-resize-{cid}"))
            .absolute((fw.w - 16.0).max(0.0), (fw.h - 16.0).max(0.0))
            .size(16.0, 16.0)
            .center()
            .cursor(Cursor::ResizeNwse)
            .help("按住右下角自由调整窗口大小")
            .on_drag(move |st: &mut State, drag: &mut Drag, tx: &mut Tx| {
                match drag.phase {
                    Phase::Down => {
                        st.focused_pane_id = pane_id;
                        st.bring_floating_to_front(&cid_resize);
                        if !st.floating_windows.contains_key(&cid_resize) {
                            st.floating_windows.insert(
                                cid_resize.clone(),
                                crate::model::FloatingWindow {
                                    x: init_x,
                                    y: init_y,
                                    w: init_w,
                                    h: init_h,
                                    z_order: st.next_z_order,
                                },
                            );
                        }
                    }
                    Phase::Move | Phase::Up => {
                        if let Some(cur) = st.floating_windows.get_mut(&cid_resize) {
                            cur.w = (init_w + drag.dx).clamp(300.0, (canvas_w - cur.x).max(320.0));
                            cur.h = (init_h + drag.dy).clamp(240.0, (canvas_h - cur.y).max(260.0));
                        }
                    }
                }
                tx.instant();
            })
            .child(text("◢").font(ty::micro()).color(c.ink_faint.alpha(0.65)));

        let win_box = c.apply_glass(
            el().key(format!("fw-win-{cid}"))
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
                    st.bring_floating_to_front(&cid_front);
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
                                .child(chat::chat_pane(state, pane_id, conv, input_ref, false, is_focused, c)),
                        ),
                )
                .child(resize_grip),
            16.0,
        );

        stage = stage.child(win_box);
    }

    stage
}

pub fn on_key_preview(st: &mut State, ev: &KeyEvent, tx: &mut Tx) -> bool {
    if st.preview.is_some() {
        return crate::preview::handle_key(st, &ev.key, tx);
    }
    if st.screenshot_editor.is_some() {
        if ev.key == Key::Escape {
            st.screenshot_editor = None;
            return true;
        }
        if ev.key == Key::Enter {
            st.commit_screenshot_editor();
            return true;
        }
        if ev.is_command('z') {
            if let Some(ed) = st.screenshot_editor.as_mut() {
                ed.undo();
            }
            return true;
        }
        return false;
    }
    if ev.is_command('b') {
        st.sidebar_open = !st.sidebar_open;
        st.save_ui_prefs();
        return true;
    }
    if ev.is_command('k') {
        st.sidebar_open = true;
        st.sidebar_search_open = true;
        tx.focus("sidebar-search-inp", false);
        return true;
    }
    if ev.is_command('n') {
        st.open_new_session_in_focused();
        return true;
    }
    if ev.is_command('=') || ev.is_command('+') {
        st.step_font_size(1);
        return true;
    }
    if ev.is_command('-') {
        st.step_font_size(-1);
        return true;
    }
    if ev.is_command('0') {
        st.set_font_size(FontSizePreset::Comfortable);
        return true;
    }
    if ev.key == Key::BrowserBack
        || (ev.mods.alt && !ev.mods.ctrl && !ev.mods.cmd && !ev.mods.shift && ev.key == Key::Left)
    {
        st.go_back();
        return true;
    }
    if ev.key == Key::BrowserForward
        || (ev.mods.alt && !ev.mods.ctrl && !ev.mods.cmd && !ev.mods.shift && ev.key == Key::Right)
    {
        st.go_forward();
        return true;
    }
    if ev.key == Key::Escape {
        if st.sidebar_search_open {
            st.sidebar_search_open = false;
            st.sidebar_search = rune::TextEdit::new("");
            return true;
        }
        if st.context_popover_conv_id.is_some() {
            st.context_popover_conv_id = None;
            return true;
        }
        if st.open_popup.is_some() {
            st.open_popup = None;
            st.open_submenu_idx = None;
            tx.resolve_popup_menu(None);
            return true;
        }
        if st.renaming_key.is_some() {
            st.renaming_key = None;
            return true;
        }
        if st.drawer != RightDrawer::None {
            st.drawer = RightDrawer::None;
            return true;
        }
        if st.layout == WorkspaceLayout::Fleet && !st.fleet_selected_convs.is_empty() {
            st.clear_fleet_selection();
            return true;
        }
        if st.maximized_pane_id.is_some() {
            st.maximized_pane_id = None;
            return true;
        }
    }
    false
}

/// 上下文窗口 + 实时性能 + 账户配额磨砂弹窗卡片（1:1 借鉴手机 Conch `ContextRing.swift` 信息层级）。
fn render_context_popover(state: &State, conv_id: &str, win_size: (f32, f32), c: &Palette) -> El {
    let Some(conv) = state.conversations.iter().find(|x| x.id == conv_id) else {
        return el();
    };
    let live = conv.live_telemetry.as_ref();
    let eff_fallback = conv.effective_usage();

    let (used_tok, max_tok, is_exact) = if let Some(t) = live.filter(|x| x.has_session_telemetry && x.used_tokens > 0) {
        (t.used_tokens, t.max_tokens.max(1), true)
    } else {
        (
            eff_fallback.total_context_tokens(),
            eff_fallback.effective_window(conv.kind).max(1),
            eff_fallback.exact,
        )
    };
    let ratio = (used_tok as f64 / max_tok as f64).clamp(0.0, 1.0) as f32;
    let used_pct = (ratio * 100.0).round() as u32;
    let rem_pct = 100u32.saturating_sub(used_pct);
    let remaining = max_tok.saturating_sub(used_tok);
    let is_critical = ratio >= 0.85;

    let segments = live
        .filter(|t| !t.segments.is_empty())
        .map(|t| t.segments.clone())
        .unwrap_or_else(|| crate::model::AgentUsageSnapshot::fallback_segments(used_tok, max_tok));

    let seg_color = |kind: &str| -> Color {
        if is_critical {
            match kind {
                "system" => c.warn,
                "messages" => c.err,
                _ => c.warn.alpha(0.75),
            }
        } else {
            match kind {
                "system" => Color::srgba_u8(139, 130, 246, 255),
                "messages" => c.accent,
                _ => c.warn,
            }
        }
    };

    let display_tps = live.and_then(|t| t.latest_tps.or(t.tps));
    let avg_tps = live.and_then(|t| t.tps);
    let ttft = live.and_then(|t| t.ttft_seconds);
    let cache_hit = live.and_then(|t| t.cache_hit_rate).or_else(|| {
        let tot = eff_fallback.input_tokens.saturating_add(eff_fallback.cache_read_tokens);
        (tot > 0 && eff_fallback.cache_read_tokens > 0)
            .then(|| eff_fallback.cache_read_tokens as f64 / tot as f64)
    });
    let total_in = live
        .filter(|t| t.input_tokens > 0)
        .map(|t| t.input_tokens)
        .unwrap_or(eff_fallback.input_tokens.saturating_add(eff_fallback.cache_read_tokens));
    let total_cache = live
        .filter(|t| t.cached_tokens > 0)
        .map(|t| t.cached_tokens)
        .unwrap_or(eff_fallback.cache_read_tokens);
    let total_out = live
        .filter(|t| t.output_tokens > 0)
        .map(|t| t.output_tokens)
        .unwrap_or(eff_fallback.output_tokens);
    let turn_cnt = live.map(|t| t.turn_count).unwrap_or(0);
    let model_name = live
        .map(|t| t.model.as_str())
        .filter(|s| !s.is_empty())
        .or_else(|| (!eff_fallback.model_name.is_empty()).then_some(eff_fallback.model_name.as_str()))
        .unwrap_or("");

    let card_w = 328.0_f32;
    let max_card_h = (win_size.1 - 120.0).clamp(240.0, 560.0);
    let (win_w, win_h) = (win_size.0.max(460.0), win_size.1.max(360.0));
    let sidebar_off = if state.sidebar_open {
        state.sidebar_width.clamp(210.0, 500.0)
    } else {
        0.0
    };
    let main_w = (win_w - sidebar_off).max(320.0);
    let composer_right = if state.root_pane.leaf_count() == 1 && main_w > 856.0 {
        sidebar_off + (main_w + 820.0) * 0.5
    } else {
        win_w - 22.0
    };
    let left = (composer_right - card_w - 8.0).clamp(12.0, (win_w - card_w - 12.0).max(12.0));

    // 1. 头部：上下文窗口 + 特性标签 + 刷新按钮
    let header_tag = if conv.kind == AgentKind::Agy {
        "512K 自动压缩".to_string()
    } else if let Some(tier) = live.map(|t| t.tier_label.as_str()).filter(|s| !s.is_empty()) {
        tier.to_string()
    } else {
        conv.kind.display_name().to_string()
    };
    let cid_refresh = conv.id.clone();
    let header_row = row()
        .w_full()
        .center_y()
        .gap(6.0)
        .child(text("上下文窗口").font(ty::body_medium()).color(c.ink))
        .child(badge(&header_tag, c.accent, c.accent_wash))
        .child(if !is_exact && used_tok > 0 {
            badge("估算", c.ink_faint, c.well)
        } else {
            el()
        })
        .child(el().grow(1.0))
        .child(
            ghost_btn(
                "ctx-refresh-btn",
                if conv.loading_telemetry { "…" } else { "↻" },
                c,
            )
            .help("强制刷新实时上下文遥测与账户额度")
            .on_press(move |st: &mut State| {
                st.refresh_conversation_usage(&cid_refresh, true);
            }),
        );

    // 2. 概览 + 三色分段进度条
    let bar_inner_w = card_w - 28.0;
    let mut seg_bar = row()
        .w_full()
        .h(6.0)
        .gap(1.5)
        .radius(radius::PILL)
        .fill(c.well)
        .clip_soft(0.0);
    if !segments.is_empty() {
        for s in &segments {
            let sw = (bar_inner_w * s.window_fraction.clamp(0.0, 1.0)).max(if s.tokens > 0 { 2.0 } else { 0.0 });
            if sw > 0.0 {
                seg_bar = seg_bar.child(el().w(sw).h_full().fill(seg_color(&s.kind)));
            }
        }
    } else if used_tok > 0 {
        let sw = (bar_inner_w * ratio).max(4.0);
        seg_bar = seg_bar.child(el().w(sw).h_full().fill(if is_critical { c.warn } else { c.accent }));
    }

    let overview_col = col()
        .w_full()
        .gap(5.0)
        .child(
            row()
                .w_full()
                .center_y()
                .justify_between()
                .child(
                    text(if used_tok > 0 {
                        format!("{used_pct}% 已用 · {rem_pct}% 剩余")
                    } else {
                        "尚未开始对话".into()
                    })
                    .font(ty::body_medium())
                    .color(if is_critical { c.warn } else if used_tok > 0 { c.ink } else { c.ink_muted }),
                )
                .child(
                    text(if used_tok == 0 { "新会话".into() } else { format!("剩余 {}", format_token_count(remaining)) })
                        .font(ty::micro())
                        .color(c.ink_faint),
                ),
        )
        .child(
            text(format!("{} / {} tok", format_token_count(used_tok), format_token_count(max_tok)))
                .font(ty::mono_small())
                .color(c.ink_faint),
        )
        .child(seg_bar);

    // 3. 三段组成明细小卡（系统与规则 / 对话消息 / 工具输出）
    let breakdown_el = if !segments.is_empty() {
        let mut bk = col()
            .w_full()
            .px(10.0)
            .py(8.0)
            .gap(5.0)
            .radius(radius::ROW)
            .fill(c.well.alpha(0.38));
        for seg in &segments {
            let pct_s = format!("{:.1}%", seg.window_fraction * 100.0);
            bk = bk.child(
                row()
                    .w_full()
                    .gap(7.0)
                    .center_y()
                    .child(el().size(7.0, 7.0).radius(radius::DOT).fill(seg_color(&seg.kind)))
                    .child(text(seg.label.as_str()).font(ty::label()).color(c.ink_muted).grow(1.0))
                    .child(text(format_token_count(seg.tokens)).font(ty::mono_small()).color(c.ink))
                    .child(
                        el().w(42.0)
                            .child(text(pct_s).font(ty::micro()).color(c.ink_faint)),
                    ),
            );
        }
        bk
    } else {
        el()
    };

    // 4. 双联性能瓷砖（输出速率 TPS/TTFT | 缓存命中率）+ 当前模型
    let perf_el = if display_tps.is_some() || cache_hit.is_some() || !model_name.is_empty() {
        let mut pcol = col().w_full().gap(7.0);
        if display_tps.is_some() || cache_hit.is_some() {
            let tps_val = display_tps.map(|v| format!("{v:.1} tok/s")).unwrap_or_else(|| "—".into());
            let mut tps_sub = Vec::new();
            if let Some(a) = avg_tps {
                tps_sub.push(format!("均 {a:.1}"));
            }
            if let Some(t) = ttft {
                tps_sub.push(format!("TTFT {t:.1}s"));
            }
            let hit_val = cache_hit.map(|h| format!("{:.1}%", h * 100.0)).unwrap_or_else(|| "—".into());
            let hit_col = match cache_hit {
                Some(h) if h >= 0.70 => c.ok,
                Some(h) if h >= 0.30 => c.accent,
                _ => c.ink_muted,
            };
            let cache_sub = if total_cache > 0 {
                format!("命中 {}", format_token_count(total_cache))
            } else {
                String::new()
            };

            let tile = |title: &str, val: String, val_col: Color, sub: String| -> El {
                let mut t = col()
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .px(9.0)
                    .py(7.0)
                    .gap(2.0)
                    .radius(radius::ROW)
                    .fill(c.well.alpha(0.38))
                    .child(text(title).font(ty::micro()).color(c.ink_faint))
                    .child(text(val).font(ty::mono_medium()).color(val_col).truncate());
                if !sub.is_empty() {
                    t = t.child(text(sub).font(ty::micro()).color(c.ink_faint).truncate());
                }
                t
            };

            pcol = pcol.child(
                row()
                    .w_full()
                    .gap(8.0)
                    .child(tile("输出速率", tps_val, c.ink, tps_sub.join(" · ")))
                    .child(tile("缓存命中", hit_val, hit_col, cache_sub)),
            );
        }
        if !model_name.is_empty() {
            pcol = pcol.child(
                row()
                    .w_full()
                    .center_y()
                    .justify_between()
                    .child(text("当前模型").font(ty::label()).color(c.ink_faint))
                    .child(text(model_name).font(ty::label_medium()).color(c.ink).truncate()),
            );
        }
        pcol
    } else {
        el()
    };

    // 5. 本会话累计（输入 / 缓存 / 输出）
    let totals_el = if total_in > 0 || total_out > 0 {
        let stat_box = |lbl: &str, val: String| -> El {
            col()
                .grow(1.0)
                .px(8.0)
                .py(5.0)
                .gap(2.0)
                .radius(radius::CONTROL)
                .fill(c.well.alpha(0.38))
                .child(text(lbl).font(ty::micro()).color(c.ink_faint))
                .child(text(val).font(ty::mono_small()).color(c.ink))
        };
        col()
            .w_full()
            .gap(6.0)
            .child(el().w_full().h(1.0).fill(c.hairline))
            .child(
                row()
                    .w_full()
                    .center_y()
                    .justify_between()
                    .child(text("本会话累计").font(ty::label()).color(c.ink_muted))
                    .child(text(if turn_cnt > 0 { format!("{turn_cnt} 轮") } else { String::new() }).font(ty::micro()).color(c.ink_faint)),
            )
            .child(
                row()
                    .w_full()
                    .gap(6.0)
                    .child(stat_box("输入", format_token_count(total_in)))
                    .child(stat_box("缓存", format_token_count(total_cache)))
                    .child(stat_box("输出", format_token_count(total_out))),
            )
    } else {
        el()
    };

    // 6. 实时账户额度池（5h 窗口 / 周额度 / 分组切换 / 预付余额 / 今日 Token）
    let quota_el = if let Some(snap) = live {
        let has_any = !snap.groups.is_empty()
            || snap.balance.is_some()
            || snap.today_total_tokens > 0
            || !snap.usage_status_text.is_empty()
            || !snap.auth_help_text.is_empty();
        if has_any {
            let mut qcol = col()
                .w_full()
                .gap(8.0)
                .child(el().w_full().h(1.0).fill(c.hairline));

            if !snap.usage_status_text.is_empty() || !snap.auth_help_text.is_empty() {
                let mut notice = col()
                    .w_full()
                    .padding(8.0)
                    .gap(2.0)
                    .radius(radius::CONTROL)
                    .fill(c.warn_wash);
                if !snap.usage_status_text.is_empty() {
                    notice = notice.child(text(snap.usage_status_text.as_str()).font(ty::label_medium()).color(c.warn).wrap());
                }
                if !snap.auth_help_text.is_empty() {
                    notice = notice.child(text(snap.auth_help_text.as_str()).font(ty::micro()).color(c.ink_muted).wrap());
                }
                qcol = qcol.child(notice);
            }

            if let Some(bal) = &snap.balance {
                let sym = if bal.currency.eq_ignore_ascii_case("USD") { "$" } else { &bal.currency };
                let br = if bal.funded > 0.0 {
                    (bal.remaining / bal.funded).clamp(0.0, 1.0) as f32
                } else {
                    0.0
                };
                qcol = qcol.child(
                    col()
                        .w_full()
                        .gap(4.0)
                        .child(
                            row()
                                .w_full()
                                .justify_between()
                                .child(text("预付余额").font(ty::label()).color(c.ink_muted))
                                .child(text(format!("{sym}{:.2}", bal.remaining)).font(ty::mono_medium()).color(c.ink)),
                        )
                        .child(if bal.funded > 0.0 {
                            el().w_full()
                                .h(4.5)
                                .radius(radius::PILL)
                                .fill(c.well)
                                .clip_soft(0.0)
                                .child(
                                    el().w((bar_inner_w * br).max(3.0))
                                        .h_full()
                                        .fill(if br <= 0.1 { c.warn } else { c.accent }),
                                )
                        } else {
                            el()
                        }),
                );
            }

            // 选中要展示的额度组（默认按当前模型自动匹配 Gemini 或 Claude）
            let active_group = conv
                .selected_quota_group
                .as_deref()
                .and_then(|gid| snap.groups.iter().find(|g| g.id == gid))
                .or_else(|| {
                    let ml = model_name.to_ascii_lowercase();
                    if ml.contains("claude") || ml.contains("sonnet") || ml.contains("opus") || ml.contains("gpt") {
                        snap.groups.iter().find(|g| g.id == "3p" || g.short_name.to_ascii_lowercase().contains("claude"))
                    } else {
                        snap.groups.iter().find(|g| g.id == "gemini" || g.short_name.to_ascii_lowercase().contains("gemini"))
                    }
                })
                .or_else(|| snap.groups.first());

            if let Some(grp) = active_group {
                let min_rem = grp.windows.iter().map(|w| w.remaining).fold(1.0_f32, f32::min);
                let (pace_txt, pace_fg, pace_bg) = if min_rem <= 0.15 {
                    ("额度偏低", c.err, c.err_wash)
                } else if min_rem <= 0.35 {
                    ("余量偏紧", c.warn, c.warn_wash)
                } else {
                    ("充裕", c.ok, c.ok_wash)
                };

                let mut grp_head = row()
                    .w_full()
                    .gap(6.0)
                    .center_y()
                    .child(text(grp.display_name.as_str()).font(ty::label_medium()).color(c.ink))
                    .child(badge(pace_txt, pace_fg, pace_bg))
                    .child(el().grow(1.0));

                if snap.groups.len() > 1 {
                    let mut switcher = row()
                        .gap(2.0)
                        .padding(2.0)
                        .radius(radius::PILL)
                        .fill(c.well.alpha(0.55));
                    for g in &snap.groups {
                        let sel = g.id == grp.id;
                        let cid_g = conv.id.clone();
                        let gid = g.id.clone();
                        switcher = switcher.child(
                            el().key(format!("ctx-grp-{}", g.id))
                                .px(7.0)
                                .py(2.0)
                                .radius(radius::PILL)
                                .fill(if sel { c.accent_wash } else { Color::TRANSPARENT })
                                .cursor(Cursor::Pointer)
                                .on_press(move |st: &mut State| {
                                    st.select_quota_group(&cid_g, gid.clone());
                                })
                                .child(
                                    text(g.short_name.as_str())
                                        .font(ty::micro())
                                        .color(if sel { c.accent } else { c.ink_faint }),
                                ),
                        );
                    }
                    grp_head = grp_head.child(switcher);
                }
                qcol = qcol.child(grp_head);

                for w in &grp.windows {
                    let rem_p = (w.remaining * 100.0).round() as u32;
                    let wcol = if w.remaining <= 0.15 {
                        c.err
                    } else if w.remaining <= 0.35 {
                        c.warn
                    } else {
                        c.accent
                    };
                    let right_txt = if w.reset_countdown.is_empty() {
                        format!("{rem_p}%")
                    } else {
                        format!("{rem_p}% · {}", w.reset_countdown)
                    };
                    let meter_w = 132.0_f32;
                    qcol = qcol.child(
                        row()
                            .w_full()
                            .gap(8.0)
                            .center_y()
                            .child(
                                el().w(52.0)
                                    .child(text(w.title.as_str()).font(ty::label()).color(c.ink_muted).truncate()),
                            )
                            .child(
                                el().w(meter_w)
                                    .h(5.0)
                                    .radius(radius::PILL)
                                    .fill(c.well)
                                    .clip_soft(0.0)
                                    .child(
                                        el().w((meter_w * w.remaining.clamp(0.0, 1.0)).max(if rem_p > 0 { 3.0 } else { 0.0 }))
                                            .h_full()
                                            .radius(radius::PILL)
                                            .fill(wcol),
                                    ),
                            )
                            .child(el().grow(1.0))
                            .child(
                                text(right_txt)
                                    .font(ty::mono_small())
                                    .color(if w.remaining <= 0.15 { c.err } else { c.ink }),
                            ),
                    );
                }
            }

            if snap.today_total_tokens > 0 {
                qcol = qcol.child(
                    row()
                        .w_full()
                        .justify_between()
                        .child(text(format!("今日 {}", format_token_count(snap.today_total_tokens))).font(ty::micro()).color(c.ink_faint))
                        .child(text(if conv.loading_telemetry { "更新中…" } else { "刚刚同步" }).font(ty::micro()).color(c.ink_faint)),
                );
            }
            qcol
        } else {
            el()
        }
    } else if conv.loading_telemetry {
        col()
            .w_full()
            .gap(6.0)
            .child(el().w_full().h(1.0).fill(c.hairline))
            .child(text("正在读取实时上下文与账户额度…").font(ty::label()).color(c.ink_faint))
    } else {
        el()
    };

    // 贴底自动定位（不超过窗口上下安全边界，内容多时可内部滚动）
    let approx_h = (max_card_h).min(460.0);
    let top = (win_h - approx_h - 84.0).max(50.0);

    let card = c.apply_glass(
        col()
            .key("ctx-popover-card")
            .absolute(left, top)
            .w(card_w)
            .max_h(max_card_h)
            .padding(14.0)
            .gap(10.0)
            .radius(radius::MODAL)
            .fill(c.panel)
            .border(1.0, if c.frosted { c.rim } else { c.edge })
            .box_shadow(c.composer_shadow())
            .scroll(ScrollSpec { stick_bottom: false })
            .child(header_row)
            .child(overview_col)
            .child(breakdown_el)
            .child(perf_el)
            .child(totals_el)
            .child(quota_el),
        22.0,
    );

    el().key("ctx-popover-root")
        .absolute(0.0, 0.0)
        .w_full()
        .h_full()
        .child(
            el().key("ctx-popover-backdrop")
                .absolute(0.0, 0.0)
                .w_full()
                .h_full()
                .on_press(|st: &mut State| {
                    st.context_popover_conv_id = None;
                }),
        )
        .child(card)
}

/// 精致线性侧边栏折叠框框图标（展开时左侧微亮填充，收起时纯线框，像素级对齐顶部导航栏）。
fn sidebar_toggle_icon(open: bool, c: &Palette) -> El {
    let stroke = if open { c.ink_muted } else { c.ink_faint };
    row()
        .size(15.0, 12.0)
        .radius(2.5)
        .border(1.25, stroke)
        .clip_soft(0.0)
        .child(
            el().w(4.5)
                .h_full()
                .fill(if open { stroke.alpha(0.32) } else { Color::TRANSPARENT })
                .border_sides([0.0, 1.15, 0.0, 0.0], stroke),
        )
        .child(el().grow(1.0).h_full())
}

fn nav_arrow_btn(key: &str, glyph: &str, enabled: bool, tooltip: &str, c: &Palette) -> El {
    let mut b = el()
        .key(key)
        .size(26.0, 26.0)
        .center()
        .radius(radius::CONTROL)
        .help(tooltip)
        .child(
            text(glyph)
                .font(ty::heading())
                .color(if enabled { c.ink_muted } else { c.ink_faint.alpha(0.52) }),
        );
    if enabled {
        b = b.hover(c.hover).press(c.selected_wash).cursor(Cursor::Pointer);
    } else {
        b = b.cursor(Cursor::Default);
    }
    b
}

pub fn view(state: &State, cx: &mut Cx<State>) -> El {
    let kind = state.theme_mode.resolve(cx.system_dark());
    let c = Palette::of(kind);
    let [top, right, bottom, left] = cx.safe_area();

    let total_active_runs: usize = state.hosts.iter().map(|h| h.active_runs.len()).sum();
    let waiting_count: usize = state
        .conversations
        .iter()
        .filter(|x| x.status == ConvStatus::WaitingDecision)
        .count()
        + state
            .hosts
            .iter()
            .flat_map(|h| h.active_runs.iter())
            .filter(|r| r.waiting_approval)
            .count();

    // ================================================================ 左侧导航栏（对齐 Alma Herdr 侧栏格局）
    let fleet_active = state.layout == WorkspaceLayout::Fleet;
    let room_active = state.layout == WorkspaceLayout::Room;
    let running_rooms = state.rooms.iter().filter(|r| r.status.is_active()).count();

    // 1. 分段胶囊切换（舰队 | 讨论室）—— 复刻 Alma [ Alma | Herdr ]
    let seg_btn = |key: &str, label: &str, count_txt: String, count_col: Color, active: bool| -> El {
        let mut b = row()
            .key(key)
            .grow(1.0)
            .shrink()
            .min_w(0.0)
            .h(26.0)
            .px(8.0)
            .gap(5.0)
            .center()
            .radius(radius::CONTROL)
            .fill(if active { c.panel } else { Color::TRANSPARENT })
            .hover(if active { c.panel } else { c.hover })
            .cursor(Cursor::Pointer)
            .child(
                text(label)
                    .font(if active { ty::label_medium() } else { ty::label() })
                    .color(if active { c.ink } else { c.ink_muted })
                    .truncate(),
            );
        if !count_txt.is_empty() {
            b = b.child(text(count_txt).font(ty::micro()).color(count_col));
        }
        if active {
            b = b.border(0.75, c.edge);
        }
        b
    };

    let mode_segmented = row()
        .key("sb-mode-segmented")
        .w_full()
        .padding(3.0)
        .gap(3.0)
        .radius(radius::ROW)
        .fill(c.well.alpha(0.42))
        .border(0.75, c.hairline)
        .child(
            seg_btn(
                "nav-all-hub",
                "舰队",
                if waiting_count > 0 {
                    format!("!{waiting_count}")
                } else if total_active_runs > 0 {
                    format!("{total_active_runs}")
                } else {
                    String::new()
                },
                if waiting_count > 0 { c.needs_you } else { c.ink_faint },
                fleet_active,
            )
            .on_press(|st: &mut State| {
                st.navigate_to_fleet(false);
            }),
        )
        .child(
            seg_btn(
                "nav-room-hub",
                "讨论室",
                if running_rooms > 0 {
                    format!("{running_rooms}")
                } else if !state.rooms.is_empty() {
                    format!("{}", state.rooms.len())
                } else {
                    String::new()
                },
                if running_rooms > 0 { c.ok } else { c.ink_faint },
                room_active,
            )
            .on_press(|st: &mut State| {
                let first = st.active_room_id.clone().or_else(|| st.rooms.first().map(|r| r.id.clone()));
                st.open_room_view(first);
            }),
        );

    // 2. 侧栏实时搜索栏（Ctrl+K 或点放大镜展开）
    let search_query = state.sidebar_search.text.trim().to_ascii_lowercase();
    let search_bar = if state.sidebar_search_open || !search_query.is_empty() {
        row()
            .key("sb-search-wrap")
            .w_full()
            .h(30.0)
            .px(8.0)
            .mt(4.0)
            .gap(6.0)
            .center_y()
            .radius(radius::CONTROL)
            .fill(c.panel)
            .border(0.75, c.edge)
            .child(search_icon(c.ink_faint))
            .child(
                text_input(&state.sidebar_search, ty::label())
                    .key("sidebar-search-inp")
                    .single_line()
                    .placeholder("搜索会话 / 主机 / 目录…", c.ink_faint)
                    .label("搜索会话")
                    .color(c.ink)
                    .caret(c.ink, c.selected_wash)
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .on_edit(|st: &mut State| &mut st.sidebar_search),
            )
            .child(
                el().key("sb-search-clear")
                    .size(18.0, 18.0)
                    .center()
                    .radius(radius::DOT)
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .help("关闭搜索 (Esc)")
                    .on_press(|st: &mut State| {
                        st.sidebar_search_open = false;
                        st.sidebar_search = rune::TextEdit::new("");
                    })
                    .child(text("×").font(ty::label()).color(c.ink_faint)),
            )
    } else {
        el()
    };

    // 3. 主机快速过滤胶囊栏（复刻 Alma Workspaces: All · alma · herdr · website；按侧栏实宽与字号倍率精确折行）
    let fscale = crate::theme::font_scale();
    let pill_h = (24.0 * fscale.max(1.0)).round();
    let sb_w_cur = state.sidebar_width.clamp(210.0, 500.0);
    let pills_max_w = (sb_w_cur - 22.0).max(160.0);
    let (online_hosts, offline_hosts) = state.sorted_hosts();
    let all_hosts_sel = state.selected_host.is_none();

    let est_pill_w = |label: &str, has_dot: bool| -> f32 {
        let mut w = 16.0_f32 + if has_dot { 10.0 } else { 0.0 };
        for ch in label.chars() {
            w += (if ch.is_ascii() { 7.6 } else { 13.4 }) * fscale;
        }
        w.min(pills_max_w)
    };

    let mut pill_items: Vec<(f32, El)> = Vec::new();
    let mut all_pill = el()
        .key("sb-host-all")
        .h(pill_h)
        .px(8.0)
        .center()
        .radius(radius::CONTROL)
        .fill(if all_hosts_sel { c.panel } else { Color::TRANSPARENT })
        .hover(if all_hosts_sel { c.panel } else { c.hover })
        .cursor(Cursor::Pointer)
        .on_press(|st: &mut State| {
            st.selected_host = None;
        })
        .child(
            text("全部")
                .font(if all_hosts_sel { ty::label_medium() } else { ty::label() })
                .color(if all_hosts_sel { c.ink } else { c.ink_muted }),
        );
    if all_hosts_sel {
        all_pill = all_pill.border(0.75, c.edge);
    }
    pill_items.push((est_pill_w("全部", false), all_pill));

    let max_inline_hosts = if state.show_hosts_in_sidebar { online_hosts.len() } else { 5 };
    for h in online_hosts.iter().take(max_inline_hosts) {
        let hid = h.id.clone();
        let active = state.selected_host.as_deref() == Some(h.id.as_str());
        let has_wait = h.active_runs.iter().any(|r| r.waiting_approval)
            || state
                .conversations
                .iter()
                .any(|cv| cv.host_id == h.id && cv.status == ConvStatus::WaitingDecision);
        let dot_col = if has_wait { c.needs_you } else { c.ok };
        let dot_el = el()
            .size(4.0, 4.0)
            .radius(radius::DOT)
            .fill(dot_col)
            .box_shadow(c.glow(dot_col, 3.0));
        let mut pill = row()
            .key(format!("nav-host-{}", h.id))
            .h(pill_h)
            .px(7.0)
            .gap(5.0)
            .center_y()
            .radius(radius::CONTROL)
            .fill(if active { c.panel } else { Color::TRANSPARENT })
            .hover(if active { c.panel } else { c.hover })
            .cursor(Cursor::Pointer)
            .help(format!("筛选主机：{} ({})", h.display_name, h.ssh_hostname))
            .on_press(move |st: &mut State| {
                st.toggle_selected_host(hid.clone());
            })
            .child(dot_el)
            .child(
                text(h.display_name.as_str())
                    .font(if active { ty::label_medium() } else { ty::label() })
                    .color(if active { c.ink } else { c.ink_muted }),
            );
        if active {
            pill = pill.border(0.75, c.edge);
        }
        pill_items.push((est_pill_w(&h.display_name, true), pill));
    }

    let hidden_host_cnt = online_hosts.len().saturating_sub(max_inline_hosts) + offline_hosts.len();
    if state.show_hosts_in_sidebar {
        for h in &offline_hosts {
            let hid = h.id.clone();
            let active = state.selected_host.as_deref() == Some(h.id.as_str());
            let mut pill = row()
                .key(format!("nav-host-off-{}", h.id))
                .h(24.0)
                .px(7.0)
                .gap(5.0)
                .center_y()
                .radius(radius::CONTROL)
                .fill(if active { c.panel } else { Color::TRANSPARENT })
                .hover(c.hover)
                .cursor(Cursor::Pointer)
                .on_press(move |st: &mut State| {
                    st.toggle_selected_host(hid.clone());
                })
                .child(el().size(4.5, 4.5).radius(radius::DOT).fill(c.ink_faint.alpha(0.35)))
                .child(text(h.display_name.as_str()).font(ty::label()).color(c.ink_faint));
            if active {
                pill = pill.border(0.75, c.edge);
            }
            pill_items.push((est_pill_w(&h.display_name, true), pill));
        }
    }
    if hidden_host_cnt > 0 || state.show_hosts_in_sidebar {
        let fold_lbl = if state.show_hosts_in_sidebar {
            "收起".to_string()
        } else {
            format!("+{hidden_host_cnt}")
        };
        let fold_w = est_pill_w(&fold_lbl, false);
        pill_items.push((
            fold_w,
            el().key("nav-hosts-fold")
                .h(24.0)
                .px(6.0)
                .center()
                .radius(radius::CONTROL)
                .hover(c.hover)
                .cursor(Cursor::Pointer)
                .help("展开或收起更多主机")
                .on_press(|st: &mut State| {
                    st.show_hosts_in_sidebar = !st.show_hosts_in_sidebar;
                })
                .child(text(fold_lbl).font(ty::micro()).color(c.ink_faint)),
        ));
    }

    let mut host_pills = col().w_full().gap(4.0);
    let mut cur_row = row().w_full().gap(4.0).center_y();
    let mut cur_w = 0.0_f32;
    let mut has_in_row = false;
    for (pw, pill_el) in pill_items {
        let gap_w = if has_in_row { 4.0 } else { 0.0 };
        if has_in_row && cur_w + gap_w + pw > pills_max_w {
            host_pills = host_pills.child(cur_row);
            cur_row = row().w_full().gap(4.0).center_y();
            cur_w = 0.0;
            has_in_row = false;
        }
        cur_row = cur_row.child(pill_el);
        cur_w += (if has_in_row { 4.0 } else { 0.0 }) + pw;
        has_in_row = true;
    }
    if has_in_row {
        host_pills = host_pills.child(cur_row);
    }

    let hosts_strip = col()
        .key("sb-hosts-strip")
        .w_full()
        .pt(8.0)
        .pb(2.0)
        .gap(5.0)
        .child(
            row()
                .w_full()
                .px(4.0)
                .justify_between()
                .center_y()
                .child(text("主机").font(ty::micro()).color(c.ink_faint))
                .child(
                    text(format!("{} 在线", online_hosts.len()))
                        .font(ty::micro())
                        .color(c.ink_faint.alpha(0.75)),
                ),
        )
        .child(host_pills);

    // 统一合并去重：内存会话 + 各主机历史会话 -> 置顶 / 运行中 / 空闲 / 已归档
    let focused_conv_id = if state.layout == WorkspaceLayout::Workspace {
        state.root_pane.conv_of_pane(state.focused_pane_id)
    } else {
        None
    };

    let mut entries: Vec<SidebarSessionEntry> = Vec::new();
    let mut seen_sessions: std::collections::HashSet<(String, AgentKind, String)> = std::collections::HashSet::new();

    for (idx, conv) in state.conversations.iter().enumerate() {
        if let Some(sh) = state.selected_host.as_deref() {
            if conv.host_id != sh {
                continue;
            }
        }
        if let Some(sid) = conv.session_id.as_ref() {
            seen_sessions.insert((conv.host_id.clone(), conv.kind, sid.clone()));
        }
        let key = format!("conv:{}", conv.id);
        let title = state
            .custom_titles
            .get(&key)
            .cloned()
            .unwrap_or_else(|| conv.display_title());
        let is_selected = focused_conv_id == Some(conv.id.as_str())
            || (state.layout == WorkspaceLayout::Workspace
                && state.root_pane.find_pane_with_conv(&conv.id).is_some());
        entries.push(SidebarSessionEntry {
            key,
            title,
            host_id: conv.host_id.clone(),
            host_name: conv.host_name.clone(),
            kind: conv.kind,
            cwd: conv.cwd.clone(),
            session_id: conv.session_id.clone(),
            time_label: if conv.status.is_active() { "运行".into() } else { "打开".into() },
            sort_mtime: i64::MAX - idx as i64,
            is_active: conv.status.is_active(),
            is_waiting: conv.status == ConvStatus::WaitingDecision,
            is_error: conv.status == ConvStatus::Error,
            is_selected,
            source: SidebarEntrySource::Live(conv.id.clone()),
        });
    }

    for h in &state.hosts {
        if let Some(sh) = state.selected_host.as_deref() {
            if h.id != sh {
                continue;
            }
        }
        for s in &h.history_sessions {
            if seen_sessions.contains(&(s.host_id.clone(), s.kind, s.session_id.clone())) {
                continue;
            }
            let key = format!("hist:{}:{}:{}", s.host_id, s.kind.cli_name(), s.session_id);
            if state.hidden_history_keys.contains(&key) {
                continue;
            }
            let title = state
                .custom_titles
                .get(&key)
                .cloned()
                .unwrap_or_else(|| s.display_title());
            entries.push(SidebarSessionEntry {
                key,
                title,
                host_id: s.host_id.clone(),
                host_name: h.display_name.clone(),
                kind: s.kind,
                cwd: s.cwd.clone(),
                session_id: Some(s.session_id.clone()),
                time_label: short_rel_time(s.mtime),
                sort_mtime: s.mtime,
                is_active: false,
                is_waiting: false,
                is_error: false,
                is_selected: false,
                source: SidebarEntrySource::History {
                    host_name: h.display_name.clone(),
                    sess: s.clone(),
                },
            });
        }
    }

    let mut pinned_entries = Vec::new();
    let mut needs_you_entries = Vec::new();
    let mut working_entries = Vec::new();
    let mut idle_entries = Vec::new();
    let mut archived_entries = Vec::new();

    for e in entries {
        if !search_query.is_empty() {
            let hit = e.title.to_ascii_lowercase().contains(&search_query)
                || e.host_name.to_ascii_lowercase().contains(&search_query)
                || e.cwd.to_ascii_lowercase().contains(&search_query)
                || e.kind.display_name().to_ascii_lowercase().contains(&search_query);
            if !hit {
                continue;
            }
        }
        if state.archived_keys.contains(&e.key) {
            archived_entries.push(e);
        } else if e.is_waiting || state.unread_keys.contains(&e.key) {
            needs_you_entries.push(e);
        } else if state.pinned_keys.contains(&e.key) {
            pinned_entries.push(e);
        } else if e.is_active {
            working_entries.push(e);
        } else {
            idle_entries.push(e);
        }
    }
    needs_you_entries.sort_by(|a, b| b.is_waiting.cmp(&a.is_waiting).then(b.sort_mtime.cmp(&a.sort_mtime)));
    idle_entries.sort_by(|a, b| b.sort_mtime.cmp(&a.sort_mtime));
    archived_entries.sort_by(|a, b| b.sort_mtime.cmp(&a.sort_mtime));

    let idle_total = idle_entries.len();
    let idle_shown = if !search_query.is_empty() {
        idle_total
    } else {
        idle_total.min(state.sidebar_idle_limit)
    };
    let idle_remaining = idle_total.saturating_sub(idle_shown);

    let sb_w = state.sidebar_width.clamp(210.0, 500.0);
    let sb_wide = sb_w >= 330.0;

    let mut sessions_col = col().w_full().gap(2.0);
    if !needs_you_entries.is_empty() {
        sessions_col = sessions_col
            .child(
                el().px(6.0)
                    .pt(10.0)
                    .pb(3.0)
                    .child(text("等你处理").font(ty::micro()).color(c.needs_you)),
            )
            .children(needs_you_entries.iter().map(|e| render_sidebar_session_row(state, e, sb_wide, &c)));
    }
    if !working_entries.is_empty() {
        sessions_col = sessions_col
            .child(el().px(6.0).pt(10.0).pb(3.0).child(text("运行中").font(ty::micro()).color(c.ink_faint)))
            .children(working_entries.iter().map(|e| render_sidebar_session_row(state, e, sb_wide, &c)));
    }
    if !pinned_entries.is_empty() {
        sessions_col = sessions_col
            .child(el().px(6.0).pt(10.0).pb(3.0).child(text("置顶").font(ty::micro()).color(c.ink_faint)))
            .children(pinned_entries.iter().map(|e| render_sidebar_session_row(state, e, sb_wide, &c)));
    }
    if !idle_entries.is_empty() {
        sessions_col = sessions_col
            .child(el().px(6.0).pt(10.0).pb(3.0).child(text("最近会话").font(ty::micro()).color(c.ink_faint)))
            .children(idle_entries.iter().take(idle_shown).map(|e| render_sidebar_session_row(state, e, sb_wide, &c)));
        if idle_remaining > 0 {
            sessions_col = sessions_col.child(
                row()
                    .key("sb-show-more")
                    .w_full()
                    .h(30.0)
                    .px(8.0)
                    .center_y()
                    .radius(radius::CONTROL)
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .on_press(|st: &mut State| {
                        st.sidebar_idle_limit += 15;
                    })
                    .child(text(format!("再显示 {idle_remaining} 项")).font(ty::label()).color(c.ink_faint)),
            );
        }
    } else if !search_query.is_empty()
        && needs_you_entries.is_empty()
        && working_entries.is_empty()
        && pinned_entries.is_empty()
    {
        sessions_col = sessions_col.child(
            el().px(8.0)
                .py(14.0)
                .child(text("未找到匹配的会话").font(ty::label()).color(c.ink_faint)),
        );
    }
    if !archived_entries.is_empty() {
        sessions_col = sessions_col.child(
            row()
                .key("sb-archived-toggle")
                .w_full()
                .h(28.0)
                .px(8.0)
                .mt(6.0)
                .center_y()
                .radius(radius::CONTROL)
                .hover(c.hover)
                .cursor(Cursor::Pointer)
                .on_press(|st: &mut State| {
                    st.show_archived_in_sidebar = !st.show_archived_in_sidebar;
                })
                .child(
                    text(format!("已归档 ({})", archived_entries.len()))
                        .font(ty::micro())
                        .color(c.ink_faint)
                        .grow(1.0),
                )
                .child(
                    text(if state.show_archived_in_sidebar { "∨" } else { ">" })
                        .font(ty::mono_small())
                        .color(c.ink_faint),
                ),
        );
        if state.show_archived_in_sidebar {
            sessions_col = sessions_col
                .children(archived_entries.iter().map(|e| render_sidebar_session_row(state, e, sb_wide, &c)));
        }
    }

    let can_back = state.can_go_back();
    let can_forward = state.can_go_forward();

    let build_history_arrows = |prefix: &str| -> El {
        row()
            .gap(2.0)
            .center_y()
            .child(
                nav_arrow_btn(
                    &format!("{prefix}-nav-back"),
                    "‹",
                    can_back,
                    if can_back { "返回上一界面 (Alt+←)" } else { "暂无上一界面" },
                    &c,
                )
                .on_press(|st: &mut State| {
                    st.go_back();
                }),
            )
            .child(
                nav_arrow_btn(
                    &format!("{prefix}-nav-forward"),
                    "›",
                    can_forward,
                    if can_forward { "前进到下一界面 (Alt+→)" } else { "暂无下一界面" },
                    &c,
                )
                .on_press(|st: &mut State| {
                    st.go_forward();
                }),
            )
    };

    // 左侧边栏顶部工具条（Alma 风格：低调品牌 + 侧栏折叠 / 搜索 / 新建三枚线性图标）
    let sidebar_top_bar = row()
        .key("sidebar-top-bar")
        .w_full()
        .h(42.0)
        .px(12.0)
        .gap(4.0)
        .center_y()
        .child(
            row()
                .gap(7.0)
                .center_y()
                .child(el().size(7.0, 7.0).radius(radius::DOT).fill(c.ink_muted))
                .child(text("CONCH").font(ty::brand()).color(c.ink)),
        )
        .child(el().grow(1.0).min_w(0.0))
        .child(
            el().key("sb-toggle-sidebar")
                .size(26.0, 26.0)
                .center()
                .radius(radius::CONTROL)
                .hover(c.hover)
                .press(c.selected_wash)
                .cursor(Cursor::Pointer)
                .help("收起侧边栏 (Ctrl+B)")
                .on_press(|st: &mut State| {
                    st.sidebar_open = !st.sidebar_open;
                    st.save_ui_prefs();
                })
                .child(sidebar_toggle_icon(state.sidebar_open, &c)),
        )
        .child(
            el().key("sb-search-btn")
                .size(26.0, 26.0)
                .center()
                .radius(radius::CONTROL)
                .fill(if state.sidebar_search_open { c.selected_wash } else { Color::TRANSPARENT })
                .hover(c.hover)
                .press(c.selected_wash)
                .cursor(Cursor::Pointer)
                .help("搜索会话 (Ctrl+K)")
                .on_press(|st: &mut State, tx: &mut Tx| {
                    st.sidebar_search_open = !st.sidebar_search_open;
                    if st.sidebar_search_open {
                        tx.focus("sidebar-search-inp", false);
                    } else {
                        st.sidebar_search = rune::TextEdit::new("");
                    }
                })
                .child(search_icon(if state.sidebar_search_open { c.ink } else { c.ink_muted })),
        )
        .child(
            el().key("nav-new-session")
                .size(26.0, 26.0)
                .center()
                .radius(radius::CONTROL)
                .hover(c.hover)
                .press(c.selected_wash)
                .cursor(Cursor::Pointer)
                .help("新建会话 (Ctrl+N)")
                .on_press(|st: &mut State| {
                    st.open_new_session_in_focused();
                })
                .child(compose_icon(c.ink_muted)),
        );

    let sidebar_inner = col()
        .key("sidebar")
        .w(sb_w)
        .h_full()
        .fill(c.substrate)
        .child(sidebar_top_bar)
        .child(
            col()
                .w_full()
                .grow(1.0)
                .shrink()
                .min_h(0.0)
                .px(10.0)
                .pt(2.0)
                .pb(10.0)
                .gap(2.0)
                .scroll(ScrollSpec { stick_bottom: false })
                .child(mode_segmented)
                .child(search_bar)
                .child(hosts_strip)
                .child(sessions_col),
        );

    let sidebar_resizer = if state.sidebar_open {
        el().key("sidebar-resizer")
            .w(3.0)
            .h_full()
            .center()
            .cursor(Cursor::ResizeColumn)
            .hover(c.edge)
            .help("左右拖拽调整侧边栏宽度（拉宽显示主机/代理/目录详情；双击还原）")
            .on_drag(|st: &mut State, drag: &mut Drag, tx: &mut Tx| {
                match drag.phase {
                    Phase::Down => drag.data = st.sidebar_width,
                    Phase::Move => {
                        st.sidebar_width = (drag.data + drag.dx).clamp(210.0, 500.0);
                    }
                    Phase::Up => {
                        st.sidebar_width = (drag.data + drag.dx).clamp(210.0, 500.0);
                        st.save_ui_prefs();
                    }
                }
                tx.instant();
            })
            .on_double_press(|st: &mut State| {
                st.sidebar_width = 264.0;
                st.save_ui_prefs();
            })
            .child(el().w(1.0).h_full().fill(c.hairline))
    } else {
        el()
    };

    let sidebar_shell = el()
        .key("sidebar-shell")
        .w(if state.sidebar_open { sb_w } else { 0.0 })
        .h_full()
        .clip_soft(0.0)
        .child(if state.sidebar_open { sidebar_inner } else { el() });

    // ================================================================ 主工作区（Fleet / 自由排布 Workspace / 多代理 Room）
    let win_size = cx.window_size();
    let sb_actual_w = if state.sidebar_open { sb_w } else { 0.0 };
    let drawer_w_est = if state.drawer == RightDrawer::Git { 420.0 } else { 0.0 };
    let main_avail_w = (win_size.0 - sb_actual_w - drawer_w_est - left - right).max(360.0);
    let main_avail_h = (win_size.1 - 44.0 - top - bottom).max(260.0);

    let pane_count = state.root_pane.leaf_count();
    let active_conv = state
        .active_conv_id()
        .and_then(|id| state.conversations.iter().find(|x| x.id == id));
    let git_conv = state
        .git_conv_id
        .as_deref()
        .and_then(|id| state.conversations.iter().find(|x| x.id == id))
        .or(active_conv);

    let main_content = match state.layout {
        WorkspaceLayout::Fleet => hub::hub_view(state, &c),
        WorkspaceLayout::Room => room_ui::room_view(state, &c),
        WorkspaceLayout::Workspace => match state.arrange_mode {
            WorkspaceArrangeMode::Tiled => {
                render_pane_tree(state, &state.root_pane, pane_count == 1, main_avail_w, main_avail_h, &c)
            }
            WorkspaceArrangeMode::FreeCanvas => render_free_canvas(state, main_avail_w, main_avail_h, &c),
        },
    };

    let (drawer_open, drawer_el) = match (state.drawer, git_conv) {
        (RightDrawer::Git, Some(conv)) => (true, chat::git_drawer(conv, &c)),
        _ => (false, el()),
    };

    let right_drawer = el()
        .key("right-drawer")
        .w(if drawer_open { 420.0 } else { 0.0 })
        .h_full()
        .clip_soft(0.0)
        .motion(motion::SNAPPY)
        .child(drawer_el);

    let mut layout_switcher = row()
        .gap(4.0)
        .center_y()
        .child(
            tab_chip("mode-fleet", "舰队总览", state.layout == WorkspaceLayout::Fleet, &c).on_press(|st: &mut State| {
                st.set_layout(WorkspaceLayout::Fleet);
            }),
        )
        .child(
            tab_chip(
                "mode-workspace",
                if pane_count > 1 {
                    format!("工作区 ({pane_count})")
                } else {
                    "工作区".into()
                }
                .as_str(),
                state.layout == WorkspaceLayout::Workspace,
                &c,
            )
            .on_press(|st: &mut State| {
                st.set_layout(WorkspaceLayout::Workspace);
            }),
        )
        .child(
            tab_chip(
                "mode-room",
                if !state.rooms.is_empty() {
                    format!("讨论室 ({})", state.rooms.len())
                } else {
                    "讨论室".into()
                }
                .as_str(),
                state.layout == WorkspaceLayout::Room,
                &c,
            )
            .on_press(|st: &mut State| {
                let first = st.active_room_id.clone().or_else(|| st.rooms.first().map(|r| r.id.clone()));
                st.open_room_view(first);
            }),
        );

    if state.layout == WorkspaceLayout::Workspace {
        let fp = state.focused_pane_id;
        let is_free = state.arrange_mode == WorkspaceArrangeMode::FreeCanvas;
        let cw_cap = main_avail_w;
        let ch_cap = main_avail_h;
        layout_switcher = layout_switcher
            .child(el().w(1.0).h(16.0).mx(2.0).fill(c.hairline))
            .child(
                tab_chip(
                    "toggle-arrange-mode",
                    if is_free { "◰ 自由画布" } else { "⊞ 平铺分屏" },
                    is_free,
                    &c,
                )
                .help("在「平铺拖拽调比例分屏」与「自由浮动窗口画布」间一键切换")
                .on_press(move |st: &mut State| {
                    st.arrange_mode = match st.arrange_mode {
                        WorkspaceArrangeMode::Tiled => {
                            st.ensure_floating_layout_for_visible(cw_cap, ch_cap);
                            WorkspaceArrangeMode::FreeCanvas
                        }
                        WorkspaceArrangeMode::FreeCanvas => WorkspaceArrangeMode::Tiled,
                    };
                }),
            );

        if is_free {
            layout_switcher = layout_switcher.child(
                ghost_btn("canvas-tidy", "⊞ 整理排布", &c)
                    .help("自动将全部悬浮窗口整理为指挥台/整齐网格排布")
                    .on_press(move |st: &mut State| {
                        st.arrange_floating_grid(cw_cap, ch_cap);
                    }),
            );
        } else {
            layout_switcher = layout_switcher
                .child(
                    ghost_btn("top-split-right", "◫ 向右", &c)
                        .help("将当前焦点窗格向右拆分")
                        .on_press(move |st: &mut State| {
                            st.split_pane(fp, SplitAxis::Horizontal);
                        }),
                )
                .child(
                    ghost_btn("top-split-down", "⬓ 向下", &c)
                        .help("将当前焦点窗格向下拆分")
                        .on_press(move |st: &mut State| {
                            st.split_pane(fp, SplitAxis::Vertical);
                        }),
                );
            if state.maximized_pane_id.is_some() {
                layout_switcher = layout_switcher.child(
                    tab_chip("top-restore-max", "⤡ 还原分屏", true, &c).on_press(|st: &mut State| {
                        st.maximized_pane_id = None;
                    }),
                );
            }
        }
    }

    // 右侧主工作区唯一最顶条：单窗格会话时直接融合会话标题、主机面包屑、徽标与 ⋮ 菜单，绝不出现重复两条标题栏！
    let single_pane_conv = if state.layout == WorkspaceLayout::Workspace
        && state.arrange_mode == WorkspaceArrangeMode::Tiled
        && pane_count == 1
    {
        state
            .root_pane
            .conv_of_pane(state.focused_pane_id)
            .and_then(|cid| state.conversations.iter().find(|x| x.id == cid))
    } else {
        None
    };

    let mut top_bar = row()
        .key("main-top-bar")
        .w_full()
        .h(42.0)
        .px(14.0)
        .gap(8.0)
        .center_y()
        .border_sides([0.0, 0.0, 1.0, 0.0], c.hairline.alpha(0.65));

    if !state.sidebar_open {
        top_bar = top_bar
            .child(
                row()
                    .gap(6.0)
                    .center_y()
                    .child(el().size(6.5, 6.5).radius(radius::DOT).fill(c.ink_muted))
                    .child(text("CONCH").font(ty::brand()).color(c.ink))
                    .child(
                        el().key("top-toggle-sidebar")
                            .size(26.0, 26.0)
                            .center()
                            .radius(radius::CONTROL)
                            .hover(c.hover)
                            .press(c.selected_wash)
                            .cursor(Cursor::Pointer)
                            .help("展开侧边栏 (Ctrl+B)")
                            .on_press(|st: &mut State| {
                                st.sidebar_open = !st.sidebar_open;
                                st.save_ui_prefs();
                            })
                            .child(sidebar_toggle_icon(state.sidebar_open, &c)),
                    ),
            )
            .child(el().w(1.0).h(14.0).mx(2.0).fill(c.hairline));
    }

    top_bar = top_bar.child(build_history_arrows("top"));

    match state.layout {
        WorkspaceLayout::Fleet => {
            top_bar = top_bar.child(
                text(if let Some(sh) = &state.selected_host {
                    format!("主机 / {sh}")
                } else {
                    "多机并行编排工作台".into()
                })
                .font(ty::label_medium())
                .color(c.ink_muted)
                .truncate()
                .shrink()
                .min_w(0.0),
            );
        }
        WorkspaceLayout::Room => {
            let r_title = state
                .active_room_id
                .as_deref()
                .and_then(|rid| state.rooms.iter().find(|r| r.id == rid))
                .map(|r| format!("讨论室 / {}", r.topic))
                .unwrap_or_else(|| "多代理同框自由讨论室".into());
            top_bar = top_bar.child(
                text(r_title)
                    .font(ty::label_medium())
                    .color(c.ink_muted)
                    .truncate()
                    .shrink()
                    .min_w(0.0),
            );
        }
        WorkspaceLayout::Workspace if state.arrange_mode == WorkspaceArrangeMode::FreeCanvas => {
            top_bar = top_bar.child(
                text(format!("自由画布 · {pane_count} 窗口"))
                    .font(ty::label_medium())
                    .color(c.ink_muted),
            );
        }
        WorkspaceLayout::Workspace if pane_count == 1 => {
            if let Some(conv) = single_pane_conv {
                let st_color = match conv.status {
                    ConvStatus::Running | ConvStatus::Starting => c.ok,
                    ConvStatus::WaitingDecision => c.needs_you,
                    ConvStatus::Error => c.err,
                    ConvStatus::Done => c.ink_faint,
                    ConvStatus::Idle => c.ink_faint,
                };
                top_bar = top_bar
                    .child(text(conv.host_name.as_str()).font(ty::label()).color(c.ink_faint))
                    .child(text("/").font(ty::label()).color(c.ink_faint.alpha(0.6)))
                    .child(if conv.status.is_active() || conv.status == ConvStatus::WaitingDecision {
                        glow_dot(5.5, st_color, true, &c)
                    } else {
                        el()
                    })
                    .child(
                        text(conv.display_title())
                            .font(ty::body_medium())
                            .color(c.ink)
                            .truncate()
                            .shrink()
                            .min_w(0.0),
                    );
                if conv.is_commander() {
                    top_bar = top_bar.child(badge("总控", c.needs_you, c.needs_you_wash));
                } else if let Some(role) = conv.worker_role_label() {
                    top_bar = top_bar.child(badge(&format!("↳ {role}"), c.ink_muted, c.well));
                }
                if conv.is_attached {
                    top_bar = top_bar.child(badge("接力中", c.ok, c.ok_wash));
                }
            } else {
                top_bar = top_bar
                    .child(text(state.launch_host.as_str()).font(ty::label()).color(c.ink_faint))
                    .child(text("/").font(ty::label()).color(c.ink_faint.alpha(0.6)))
                    .child(text("新会话").font(ty::body_medium()).color(c.ink));
            }
        }
        WorkspaceLayout::Workspace => {
            top_bar = top_bar.child(
                text(format!("分屏工作区 · {pane_count} 窗格"))
                    .font(ty::label_medium())
                    .color(c.ink_muted),
            );
        }
    }

    top_bar = top_bar.child(el().grow(1.0).min_w(0.0));

    if state.layout == WorkspaceLayout::Workspace
        && state.arrange_mode == WorkspaceArrangeMode::Tiled
        && pane_count == 1
    {
        let single_menu = if let Some(conv) = single_pane_conv {
            chat::conversation_menu_btn(state.focused_pane_id, conv, true, &c)
        } else {
            chat::new_pane_menu_btn(state.focused_pane_id, true, &c)
        };
        top_bar = top_bar
            .child(single_menu)
            .child(el().w(1.0).h(14.0).mx(2.0).fill(c.hairline));
    }

    let cur_font_size = state.font_size;
    let cur_font_style = state.font_style;
    top_bar = top_bar
        .child(layout_switcher)
        .child(el().w(1.0).h(14.0).mx(2.0).fill(c.hairline))
        .child(
            ghost_btn("sb-refresh", "↻", &c)
                .help("刷新主机与历史会话")
                .on_press(|st: &mut State| {
                    st.probe_all_hosts();
                }),
        )
        .child(
            ghost_btn("font-settings-btn", "Aa", &c)
                .help(format!(
                    "字体大小与风格：{} · {}（快捷键 Ctrl+= / Ctrl+- / Ctrl+0）",
                    cur_font_size.label(),
                    cur_font_style.label()
                ))
                .on_press(move |_st: &mut State, tx: &mut Tx| {
                    let mut size_sub = PopupMenu::new();
                    for p in FontSizePreset::ALL {
                        size_sub = size_sub.item(PopupItem::new(p.id(), p.label()).checked(cur_font_size == p));
                    }
                    let mut style_sub = PopupMenu::new();
                    for f in FontStylePreset::ALL {
                        style_sub = style_sub.item(PopupItem::new(f.id(), f.label()).checked(cur_font_style == f));
                    }
                    let menu = PopupMenu::new()
                        .submenu(format!("字号大小 · {}", cur_font_size.label()), size_sub)
                        .submenu(format!("字体风格 · {}", cur_font_style.label()), style_sub)
                        .separator()
                        .item(PopupItem::new("fs_inc", "放大字号 (Ctrl+=)"))
                        .item(PopupItem::new("fs_dec", "缩小字号 (Ctrl+-)"))
                        .item(PopupItem::new("fs_reset", "恢复默认 (Ctrl+0)"));
                    tx.popup_menu(menu, "font-settings-btn", |st: &mut State, picked, tx| {
                        let Some(id) = picked else { return };
                        if let Some(p) = FontSizePreset::from_id(id) {
                            st.set_font_size(p);
                        } else if let Some(f) = FontStylePreset::from_id(id) {
                            st.set_font_style(f, tx);
                        } else {
                            match id {
                                "fs_inc" => st.step_font_size(1),
                                "fs_dec" => st.step_font_size(-1),
                                "fs_reset" => st.set_font_size(FontSizePreset::Comfortable),
                                _ => {}
                            }
                        }
                    });
                }),
        )
        .child(
            ghost_btn("theme-toggle", kind.icon(), &c)
                .help("切换主题：◐ 柔暗石墨 → ☾ 深暗石墨 → ☀ 白瓷浅色")
                .on_press(|st: &mut State| {
                    st.theme_mode = st.theme_mode.next();
                    st.save_ui_prefs();
                }),
        );

    let main_shell = col()
        .w_full()
        .h_full()
        .grow(1.0)
        .shrink()
        .min_w(0.0)
        .min_h(0.0)
        .child(top_bar)
        .child(
            row()
                .w_full()
                .grow(1.0)
                .shrink()
                .min_h(0.0)
                .child(el().grow(1.0).shrink().min_w(0.0).min_h(0.0).child(main_content))
                .child(right_drawer),
        );

    let context_layer = match state.context_popover_conv_id.as_deref() {
        Some(cid) => render_context_popover(state, cid, win_size, &c),
        None => el(),
    };
    let screenshot_layer = match &state.screenshot_editor {
        Some(ed) => screenshot::render_screenshot_editor(ed, win_size, &c),
        None => el(),
    };
    let preview_layer = match &state.preview {
        Some(_) => crate::ui::preview::render_overlay(state, win_size, &c),
        None => el(),
    };
    let popup_layer = match &state.open_popup {
        Some(req) => render_popup_overlay(state, req, win_size, &c),
        None => el(),
    };

    el().key("root")
        .w_full()
        .h_full()
        .fill(c.ground)
        .on_key_preview(on_key_preview)
        .child(
            row()
                .w_full()
                .h_full()
                .pt(top)
                .pr(right)
                .pb(bottom)
                .pl(left)
                .child(sidebar_shell)
                .child(sidebar_resizer)
                .child(main_shell),
        )
        .child(context_layer)
        .child(screenshot_layer)
        .child(preview_layer)
        .child(popup_layer)
}
