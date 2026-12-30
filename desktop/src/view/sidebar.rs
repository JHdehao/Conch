//! 左侧导航栏（舰队/讨论室切换、主机筛选、分组会话列表与拖拽宽度调整）。

use rune::{
    Color, Cursor, Drag, El, Phase, PopupItem, PopupMenu, ScrollSpec, Tx, col, el, row, text, text_input,
};

use crate::model::{AgentKind, ConvStatus, HistorySession};
use crate::pane::SplitAxis;
use crate::theme::{Palette, radius, ty};
use crate::ui::{badge, compose_icon, ghost_btn, glow_dot, search_icon};
use crate::{State, WorkspaceLayout};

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
        crate::i18n::tr("刚刚", "now").into()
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
        .help(crate::i18n::tr("更多操作", "More actions"))
        .on_press(move |_st: &mut State, tx: &mut Tx| {
            let copy_sub = {
                let mut m = PopupMenu::new()
                    .item(PopupItem::new("copy_title", crate::i18n::tr("复制标题", "Copy title")))
                    .item(PopupItem::new("copy_cwd", crate::i18n::tr("复制工作目录路径", "Copy working dir")));
                if e_menu.session_id.is_some() {
                    m = m.item(PopupItem::new("copy_sid", crate::i18n::tr("复制 Session ID", "Copy Session ID")));
                }
                m
            };
            let fork_sub = PopupMenu::new()
                .item(PopupItem::new("fork_cwd", crate::i18n::tr("在同目录新建会话", "New session here")))
                .item(PopupItem::new("fork_wt", crate::i18n::tr("新建隔离 Worktree 会话", "New worktree session")));
            let split_sub = PopupMenu::new()
                .item(PopupItem::new("split_right", crate::i18n::tr("向右拆分", "Split right")))
                .item(PopupItem::new("split_down", crate::i18n::tr("向下拆分", "Split down")))
                .item(PopupItem::new("split_replace", crate::i18n::tr("替换当前窗格", "Replace pane")));

            let menu = PopupMenu::new()
                .item(PopupItem::new("rename", crate::i18n::tr("重命名", "Rename")))
                .item(PopupItem::new("pin", if is_pinned { crate::i18n::tr("取消置顶", "Unpin") } else { crate::i18n::tr("置顶", "Pin") }))
                .item(PopupItem::new("unread", if is_unread { crate::i18n::tr("标记为已读", "Mark read") } else { crate::i18n::tr("标记为未读", "Mark unread") }))
                .separator()
                .submenu(crate::i18n::tr("复制", "Copy"), copy_sub)
                .submenu(crate::i18n::tr("派生会话", "Fork"), fork_sub)
                .submenu(crate::i18n::tr("分屏", "Split"), split_sub)
                .separator()
                .item(PopupItem::new("archive", if is_archived { crate::i18n::tr("取消归档", "Unarchive") } else { crate::i18n::tr("归档", "Archive") }))
                .item(PopupItem::new("delete", crate::i18n::tr("删除", "Delete")).destructive(true));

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
                .child(text(crate::i18n::tr("待回答", "Needs input")).font(ty::micro()).color(c.needs_you)),
        );
    } else if is_unread {
        top_line = top_line.child(
            row()
                .gap(4.0)
                .center_y()
                .child(el().size(5.0, 5.0).radius(radius::DOT).fill(c.needs_you))
                .child(text(crate::i18n::tr("未读", "Unread")).font(ty::micro()).color(c.needs_you)),
        );
    } else if entry.is_active {
        top_line = top_line.child(text(crate::i18n::tr("运行", "Live")).font(ty::micro()).color(c.ok));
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

/// 精致线性侧边栏折叠框框图标（展开时左侧微亮填充，收起时纯线框，像素级对齐顶部导航栏）。
pub(super) fn sidebar_toggle_icon(open: bool, c: &Palette) -> El {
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

pub(super) fn render_sidebar(state: &State, waiting_count: usize, c: &Palette) -> (El, El, f32) {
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
                crate::i18n::tr("舰队", "Fleet"),
                if waiting_count > 0 {
                    format!("!{waiting_count}")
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
                crate::i18n::tr("讨论室", "Rooms"),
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
                    .placeholder(crate::i18n::tr("搜索会话 / 主机 / 目录…", "Search sessions / hosts / path…"), c.ink_faint)
                    .label(crate::i18n::tr("搜索会话", "Search sessions"))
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
                    .help(crate::i18n::tr("关闭搜索 (Esc)", "Close search (Esc)"))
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
            text(crate::i18n::tr("全部", "All"))
                .font(if all_hosts_sel { ty::label_medium() } else { ty::label() })
                .color(if all_hosts_sel { c.ink } else { c.ink_muted }),
        );
    if all_hosts_sel {
        all_pill = all_pill.border(0.75, c.edge);
    }
    pill_items.push((est_pill_w(crate::i18n::tr("全部", "All"), false), all_pill));

    let max_inline_hosts = if state.show_hosts_in_sidebar { online_hosts.len() } else { 5 };
    for h in online_hosts.iter().take(max_inline_hosts) {
        let hid = h.id.clone();
        let active = state.selected_host.as_deref() == Some(h.id.as_str());
        let has_wait = state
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
            .help(format!("{}: {} ({})", crate::i18n::tr("筛选主机", "Filter host"), h.display_name, h.ssh_hostname))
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
            crate::i18n::tr("收起", "Less").to_string()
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
                .help(crate::i18n::tr("展开或收起更多主机", "Toggle more hosts"))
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
                .child(text(crate::i18n::tr("主机", "Hosts")).font(ty::micro()).color(c.ink_faint))
                .child(
                    text(format!("{} {}", online_hosts.len(), crate::i18n::tr("在线", "online")))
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
            time_label: if conv.status.is_active() { crate::i18n::tr("运行", "Live").into() } else { crate::i18n::tr("打开", "Open").into() },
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
                    .child(text(crate::i18n::tr("等你处理", "NEEDS ATTENTION")).font(ty::micro()).color(c.needs_you)),
            )
            .children(needs_you_entries.iter().map(|e| render_sidebar_session_row(state, e, sb_wide, c)));
    }
    if !working_entries.is_empty() {
        sessions_col = sessions_col
            .child(el().px(6.0).pt(10.0).pb(3.0).child(text(crate::i18n::tr("运行中", "RUNNING")).font(ty::micro()).color(c.ink_faint)))
            .children(working_entries.iter().map(|e| render_sidebar_session_row(state, e, sb_wide, c)));
    }
    if !pinned_entries.is_empty() {
        sessions_col = sessions_col
            .child(el().px(6.0).pt(10.0).pb(3.0).child(text(crate::i18n::tr("置顶", "PINNED")).font(ty::micro()).color(c.ink_faint)))
            .children(pinned_entries.iter().map(|e| render_sidebar_session_row(state, e, sb_wide, c)));
    }
    if !idle_entries.is_empty() {
        sessions_col = sessions_col
            .child(el().px(6.0).pt(10.0).pb(3.0).child(text(crate::i18n::tr("最近会话", "RECENT")).font(ty::micro()).color(c.ink_faint)))
            .children(idle_entries.iter().take(idle_shown).map(|e| render_sidebar_session_row(state, e, sb_wide, c)));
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
                    .child(text(format!("{} {idle_remaining}", crate::i18n::tr("再显示", "Show more"))).font(ty::label()).color(c.ink_faint)),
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
                .child(text(crate::i18n::tr("未找到匹配的会话", "No matching sessions")).font(ty::label()).color(c.ink_faint)),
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
                    text(format!("{} ({})", crate::i18n::tr("已归档", "Archived"), archived_entries.len()))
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
                .children(archived_entries.iter().map(|e| render_sidebar_session_row(state, e, sb_wide, c)));
        }
    }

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
                .help(crate::i18n::tr("收起侧边栏 (Ctrl+B)", "Hide sidebar (Ctrl+B)"))
                .on_press(|st: &mut State| {
                    st.sidebar_open = !st.sidebar_open;
                    st.save_ui_prefs();
                })
                .child(sidebar_toggle_icon(state.sidebar_open, c)),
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


    (sidebar_shell, sidebar_resizer, sb_w)
}
