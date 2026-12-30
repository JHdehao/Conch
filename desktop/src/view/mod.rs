//! Conch-Rune 顶层视图入口（侧边栏 + 顶栏 + 主工作区 + 浮层编排）。

mod canvas;
mod overlays;
mod sidebar;

use rune::tok::motion;
use rune::{
    Cursor, Cx, El, Key, KeyEvent, PopupItem, PopupMenu, Tx, col, el, row, text,
};

use crate::model::ConvStatus;
use crate::pane::SplitAxis;
use crate::theme::{FontSizePreset, FontStylePreset, Palette, radius, ty};
use crate::ui::{
    badge, chat, ghost_btn, glow_dot, hub, room as room_ui, screenshot, tab_chip,
};
use crate::{RightDrawer, State, WorkspaceArrangeMode, WorkspaceLayout};

use canvas::{render_free_canvas, render_pane_tree};
use overlays::{render_context_popover, render_popup_overlay};
use sidebar::{render_sidebar, sidebar_toggle_icon};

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

pub(super) fn build_history_arrows(state: &State, prefix: &str, c: &Palette) -> El {
    let can_back = state.can_go_back();
    let can_forward = state.can_go_forward();
    row()
        .gap(2.0)
        .center_y()
        .child(
            nav_arrow_btn(
                &format!("{prefix}-nav-back"),
                "‹",
                can_back,
                if can_back { crate::i18n::tr("返回上一界面 (Alt+←)", "Back (Alt+←)") } else { crate::i18n::tr("暂无上一界面", "No previous view") },
                c,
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
                if can_forward { crate::i18n::tr("前进到下一界面 (Alt+→)", "Forward (Alt+→)") } else { crate::i18n::tr("暂无下一界面", "No next view") },
                c,
            )
            .on_press(|st: &mut State| {
                st.go_forward();
            }),
        )
}

pub fn view(state: &State, cx: &mut Cx<State>) -> El {
    let kind = state.theme_mode.resolve(cx.system_dark());
    let c = Palette::of(kind);
    let [top, right, bottom, left] = cx.safe_area();

    let waiting_count: usize = state
        .conversations
        .iter()
        .filter(|x| x.status == ConvStatus::WaitingDecision)
        .count();


    let (sidebar_shell, sidebar_resizer, sb_w) = render_sidebar(state, waiting_count, &c);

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
            tab_chip("mode-fleet", crate::i18n::tr("舰队总览", "Fleet"), state.layout == WorkspaceLayout::Fleet, &c).on_press(|st: &mut State| {
                st.set_layout(WorkspaceLayout::Fleet);
            }),
        )
        .child(
            tab_chip(
                "mode-workspace",
                if pane_count > 1 {
                    format!("{} ({pane_count})", crate::i18n::tr("工作区", "Workspace"))
                } else {
                    crate::i18n::tr("工作区", "Workspace").into()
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
                    format!("{} ({})", crate::i18n::tr("讨论室", "Rooms"), state.rooms.len())
                } else {
                    crate::i18n::tr("讨论室", "Rooms").into()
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
                    if is_free { crate::i18n::tr("◰ 自由画布", "◰ Canvas") } else { crate::i18n::tr("⊞ 平铺分屏", "⊞ Tiled") },
                    is_free,
                    &c,
                )
                .help(crate::i18n::tr("在「平铺拖拽调比例分屏」与「自由浮动窗口画布」间一键切换", "Switch between tiled splits and free-floating canvas"))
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
                ghost_btn("canvas-tidy", crate::i18n::tr("⊞ 整理排布", "⊞ Arrange"), &c)
                    .help(crate::i18n::tr("自动将全部悬浮窗口整理为指挥台/整齐网格排布", "Auto-arrange all floating panes"))
                    .on_press(move |st: &mut State| {
                        st.arrange_floating_grid(cw_cap, ch_cap);
                    }),
            );
        } else {
            layout_switcher = layout_switcher
                .child(
                    ghost_btn("top-split-right", crate::i18n::tr("◫ 向右", "◫ Right"), &c)
                        .help(crate::i18n::tr("将当前焦点窗格向右拆分", "Split focused pane right"))
                        .on_press(move |st: &mut State| {
                            st.split_pane(fp, SplitAxis::Horizontal);
                        }),
                )
                .child(
                    ghost_btn("top-split-down", crate::i18n::tr("⬓ 向下", "⬓ Down"), &c)
                        .help(crate::i18n::tr("将当前焦点窗格向下拆分", "Split focused pane down"))
                        .on_press(move |st: &mut State| {
                            st.split_pane(fp, SplitAxis::Vertical);
                        }),
                );
            if state.maximized_pane_id.is_some() {
                layout_switcher = layout_switcher.child(
                    tab_chip("top-restore-max", crate::i18n::tr("⤡ 还原分屏", "⤡ Restore"), true, &c).on_press(|st: &mut State| {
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
                            .help(crate::i18n::tr("展开侧边栏 (Ctrl+B)", "Show sidebar (Ctrl+B)"))
                            .on_press(|st: &mut State| {
                                st.sidebar_open = !st.sidebar_open;
                                st.save_ui_prefs();
                            })
                            .child(sidebar_toggle_icon(state.sidebar_open, &c)),
                    ),
            )
            .child(el().w(1.0).h(14.0).mx(2.0).fill(c.hairline));
    }

    top_bar = top_bar.child(build_history_arrows(state, "top", &c));

    match state.layout {
        WorkspaceLayout::Fleet => {
            top_bar = top_bar.child(
                text(if let Some(sh) = &state.selected_host {
                    format!("{} / {sh}", crate::i18n::tr("主机", "Host"))
                } else {
                    crate::i18n::tr("多机并行编排工作台", "Multi-Host Fleet Console").into()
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
                .map(|r| format!("{} / {}", crate::i18n::tr("讨论室", "Room"), r.topic))
                .unwrap_or_else(|| crate::i18n::tr("多代理同框自由讨论室", "Multi-Agent Discussion Room").into());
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
                text(format!("{} · {pane_count}", crate::i18n::tr("自由画布", "Canvas")))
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
                    top_bar = top_bar.child(badge(crate::i18n::tr("总控", "CMD"), c.needs_you, c.needs_you_wash));
                } else if let Some(role) = conv.worker_role_label() {
                    top_bar = top_bar.child(badge(&format!("↳ {role}"), c.ink_muted, c.well));
                }
            } else {
                top_bar = top_bar
                    .child(text(state.launch_host.as_str()).font(ty::label()).color(c.ink_faint))
                    .child(text("/").font(ty::label()).color(c.ink_faint.alpha(0.6)))
                    .child(text(crate::i18n::tr("新会话", "New Session")).font(ty::body_medium()).color(c.ink));
            }
        }
        WorkspaceLayout::Workspace => {
            top_bar = top_bar.child(
                text(format!("{} · {pane_count}", crate::i18n::tr("分屏工作区", "Workspace")))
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
                .help(crate::i18n::tr("刷新主机与历史会话", "Refresh hosts and history"))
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
            ghost_btn("lang-toggle", crate::i18n::lang().toggle_label(), &c)
                .help(crate::i18n::tr("Switch UI language to English", "切换界面为简体中文"))
                .on_press(|st: &mut State| {
                    crate::i18n::toggle_lang();
                    st.save_ui_prefs();
                }),
        )
        .child(
            ghost_btn("theme-toggle", kind.icon(), &c)
                .help(crate::i18n::tr("切换主题：◐ 柔暗石墨 → ☾ 深暗石墨 → ☀ 白瓷浅色", "Cycle theme: Frosted → Dark Graphite → Light"))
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
