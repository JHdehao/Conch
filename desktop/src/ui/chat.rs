//! 极简流式对话视图（支持单窗格居中限宽 + 无限递归分屏 + 竖三点功能菜单）+ 右侧 Diff/Worktree 抽屉。

use rune::{Color, Cursor, El, PopupItem, PopupMenu, ScrollSpec, TextEdit, Tx, col, el, row, text};

use crate::model::{
    AgentKind, ChatItem, ConvStatus, Conversation, PermissionPolicy, PlanStep, StepStatus,
    extract_plan_steps_from_group, format_duration_cn, format_token_count, humanize_tool_step,
    latest_tool_status_line, now_unix_secs, summarize_activity_natural,
};
use crate::pane::SplitAxis;
use crate::theme::{Palette, radius, ty};
use crate::ui::markdown::render_markdown;
use crate::ui::{
    attachment_strip, badge, composer_input, composer_media_tools, context_ring_btn, danger_btn, ghost_btn, glow_dot,
    line_input, send_pill_btn, tab_chip,
};
use crate::{AttachTarget, RightDrawer, State, WorkspaceLayout, runtime};

const SINGLE_PANE_MAX_W: f32 = 820.0;

/// 会话右上角 `⋮` 功能菜单按钮（供单窗格融合顶栏与多窗格独立标题栏共享）。
pub fn conversation_menu_btn(pane_id: usize, conv: &Conversation, is_single_pane: bool, c: &Palette) -> El {
    let active = conv.status.is_active();
    let menu_btn_key = format!("chat-menu-{pane_id}-{}", conv.id);
    let menu_anchor = menu_btn_key.clone();
    let cid_menu = conv.id.clone();
    let hid_menu = conv.host_id.clone();
    let cwd_menu = conv.cwd.clone();
    let sid_menu = conv.session_id.clone();
    let pid_menu = conv.remote_pid;
    let rdir_menu = conv.run_dir.clone();
    let can_close_pane = !is_single_pane;
    let is_worker = conv.is_worker();
    let has_wt_branch = !conv.worktree_branch.is_empty();
    let orch_id_menu = conv.orch_id().map(ToOwned::to_owned);

    ghost_btn(menu_btn_key, "⋮", c)
        .help("会话与分屏菜单")
        .on_press(move |st: &mut State, tx: &mut Tx| {
            let is_max = st.maximized_pane_id == Some(pane_id);
            let mut menu = PopupMenu::new()
                .item(PopupItem::new("split_right", "向右拆分"))
                .item(PopupItem::new("split_down", "向下拆分"))
                .item(PopupItem::new("replace_new", "替换为新会话"));
            if can_close_pane {
                menu = menu
                    .item(PopupItem::new("toggle_max", if is_max { "还原分屏视图" } else { "最大化此窗格" }))
                    .item(PopupItem::new("swap_focus", "与焦点窗格互换位置"))
                    .item(PopupItem::new("close_pane", "关闭此窗格"));
            }
            if is_worker || has_wt_branch || orch_id_menu.is_some() {
                menu = menu.separator();
                if let Some(_) = &orch_id_menu {
                    menu = menu.item(PopupItem::new("bridge_layout", "切回总控主从舰桥排布"));
                }
                if is_worker {
                    menu = menu.item(PopupItem::new("report_cmd", "立即汇报战报给总控"));
                }
                if has_wt_branch {
                    menu = menu.item(PopupItem::new("merge_wt", "合并 Worktree 分支回主仓"));
                }
            }
            let clear_confirm = PopupMenu::new()
                .item(PopupItem::new("ledger_clear", "确认清空本项目全部共识").destructive(true));
            let ledger_sub = PopupMenu::new()
                .item(PopupItem::new("ledger_record", "将本轮结论记入项目共识"))
                .item(PopupItem::new("ledger_copy", "复制当前项目全部共识"))
                .separator()
                .submenu("清空本项目共识…", clear_confirm);
            menu = menu
                .separator()
                .submenu("项目共识", ledger_sub)
                .item(PopupItem::new("git_diff", "查看 Diff & Worktrees"))
                .item(PopupItem::new("expand_all", "展开全部思考与工具"))
                .item(PopupItem::new("collapse_all", "折叠全部思考与工具"))
                .separator()
                .item(PopupItem::new("open_terminal", "在终端打开工作目录"))
                .item(PopupItem::new("copy_cwd", "复制工作目录路径"));
            if sid_menu.is_some() {
                menu = menu
                    .item(PopupItem::new("copy_sid", "复制 Session ID"))
                    .item(PopupItem::new("reload_history", "重新加载历史记录"));
            }
            menu = menu.separator();
            if active {
                menu = menu.item(
                    PopupItem::new("stop_run", "停止当前运行")
                        .destructive(true),
                );
            }
            menu = menu.item(PopupItem::new("close_conv", "关闭此会话").destructive(true));

            let cid_p = cid_menu.clone();
            let hid_p = hid_menu.clone();
            let cwd_p = cwd_menu.clone();
            let sid_p = sid_menu.clone();
            let rdir_p = rdir_menu.clone();
            let oid_p = orch_id_menu.clone();
            tx.popup_menu(menu, menu_anchor.clone(), move |st: &mut State, picked, tx| {
                let Some(id) = picked else { return };
                match id {
                    "split_right" => st.split_pane(pane_id, SplitAxis::Horizontal),
                    "split_down" => st.split_pane(pane_id, SplitAxis::Vertical),
                    "replace_new" => st.replace_pane_with_new(pane_id),
                    "toggle_max" => st.toggle_maximize_pane(pane_id),
                    "swap_focus" => st.swap_pane_with_focused(pane_id),
                    "close_pane" => st.close_pane(pane_id),
                    "bridge_layout" => {
                        if let Some(oid) = oid_p.as_deref() {
                            st.open_commander_bridge_layout(oid);
                        }
                    }
                    "report_cmd" => st.manual_report_worker_to_commander(&cid_p),
                    "merge_wt" => st.trigger_merge_worker_branch(&cid_p),
                    "ledger_record" => st.record_conversation_to_ledger(&cid_p),
                    "ledger_copy" => {
                        let txt = st.ledger.export_text(&cwd_p);
                        tx.copy(txt);
                    }
                    "ledger_clear" => st.clear_project_ledger(&cwd_p),
                    "git_diff" => {
                        st.git_conv_id = Some(cid_p.clone());
                        st.drawer = RightDrawer::Git;
                        if let Some(handle) = st.handle.clone() {
                            runtime::load_git_context(handle, cid_p.clone(), hid_p.clone(), cwd_p.clone());
                        }
                    }
                    "expand_all" => st.expand_all_activities(&cid_p),
                    "collapse_all" => st.collapse_all_activities(&cid_p),
                    "open_terminal" => st.open_terminal_at(&hid_p, &cwd_p),
                    "copy_cwd" => tx.copy(cwd_p.clone()),
                    "copy_sid" => {
                        if let Some(s) = sid_p.clone() {
                            tx.copy(s);
                        }
                    }
                    "reload_history" => st.reload_conversation_history(&cid_p),
                    "stop_run" => {
                        if let Some(handle) = st.handle.clone() {
                            runtime::stop_conversation(
                                handle,
                                cid_p.clone(),
                                hid_p.clone(),
                                pid_menu,
                                rdir_p.clone(),
                            );
                        }
                    }
                    "close_conv" => st.close_conversation(&cid_p),
                    _ => {}
                }
            });
        })
}

pub fn new_pane_menu_btn(pane_id: usize, is_single_pane: bool, c: &Palette) -> El {
    let menu_btn_key = format!("new-pane-menu-{pane_id}");
    let menu_anchor = menu_btn_key.clone();
    let can_close = !is_single_pane;
    ghost_btn(menu_btn_key, "⋮", c)
        .help("窗格分屏菜单")
        .on_press(move |_st: &mut State, tx: &mut Tx| {
            let mut menu = PopupMenu::new()
                .item(PopupItem::new("split_right", "向右拆分"))
                .item(PopupItem::new("split_down", "向下拆分"));
            if can_close {
                menu = menu
                    .separator()
                    .item(PopupItem::new("close_pane", "关闭此窗格").destructive(true));
            }
            tx.popup_menu(menu, menu_anchor.clone(), move |st: &mut State, picked, _tx| match picked {
                Some("split_right") => st.split_pane(pane_id, SplitAxis::Horizontal),
                Some("split_down") => st.split_pane(pane_id, SplitAxis::Vertical),
                Some("close_pane") => st.close_pane(pane_id),
                _ => {}
            });
        })
}

/// Agy-GUI 风格步骤卡片（圆角深色描边卡片：运行中逐项动效高亮，每项完成后自动变绿勾）。
fn render_steps_card(key: String, steps: &[PlanStep], c: &Palette) -> El {
    let mut card = col()
        .key(key)
        .w_full()
        .mt(6.0)
        .mb(4.0)
        .px(14.0)
        .py(11.0)
        .gap(9.0)
        .radius(radius::MODAL)
        .fill(c.panel.alpha(if c.frosted { 0.62 } else { 0.78 }))
        .border(1.0, c.edge);

    for (si, step) in steps.iter().enumerate() {
        let icon = match step.status {
            StepStatus::Done => el()
                .size(16.0, 16.0)
                .center()
                .radius(radius::DOT)
                .border(1.25, c.ok.alpha(0.88))
                .child(text("✓").font(ty::micro()).color(c.ok)),
            StepStatus::InProgress => el()
                .size(16.0, 16.0)
                .center()
                .radius(radius::DOT)
                .fill(c.accent_wash)
                .border(1.3, c.accent)
                .box_shadow(c.glow(c.accent, 6.0))
                .child(glow_dot(5.5, c.accent, true, c)),
            StepStatus::Failed => el()
                .size(16.0, 16.0)
                .center()
                .radius(radius::DOT)
                .border(1.25, c.err.alpha(0.88))
                .child(text("✕").font(ty::micro()).color(c.err)),
            StepStatus::Skipped => el()
                .size(16.0, 16.0)
                .center()
                .radius(radius::DOT)
                .border(1.1, c.ink_faint.alpha(0.5))
                .child(text("–").font(ty::micro()).color(c.ink_faint)),
            StepStatus::Pending => el()
                .size(16.0, 16.0)
                .radius(radius::DOT)
                .border(1.1, c.ink_faint.alpha(0.42)),
        };

        let title_col = match step.status {
            StepStatus::InProgress => c.ink,
            StepStatus::Failed => c.err,
            StepStatus::Done => c.ink_muted,
            StepStatus::Pending | StepStatus::Skipped => c.ink_faint,
        };

        let mut step_row = row()
            .key(format!("step-row-{si}"))
            .w_full()
            .gap(10.0)
            .center_y()
            .child(icon)
            .child(
                text(step.title.as_str())
                    .font(if step.status == StepStatus::InProgress { ty::body_medium() } else { ty::label() })
                    .color(title_col)
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .wrap(),
            );
        if step.status == StepStatus::InProgress {
            step_row = step_row.child(badge("进行中", c.accent, c.accent_wash));
        }

        card = card.child(step_row);
    }
    card
}

pub fn chat_pane(
    state: &State,
    pane_id: usize,
    conv: &Conversation,
    input: &TextEdit,
    is_single_pane: bool,
    is_focused: bool,
    c: &Palette,
) -> El {
    let pane_tag = format!("p{pane_id}");
    let cid = conv.id.clone();
    let active = conv.status.is_active();
    let can_mid_turn = active && conv.kind.accepts_mid_turn_input() && conv.run_dir.is_some() && conv.remote_pid.is_some();

    let st_color = match conv.status {
        ConvStatus::Running | ConvStatus::Starting => c.accent,
        ConvStatus::WaitingDecision => c.warn,
        ConvStatus::Error => c.err,
        ConvStatus::Done => c.ok,
        ConvStatus::Idle => c.ink_faint,
    };

    // 单窗格时会话标题已融合进最顶条，不再重复渲染第二条标题栏；多窗格分屏时保留各自紧凑标题栏
    let role_badge = match &conv.role {
        crate::model::ConvRole::Commander { .. } => badge("总控", c.warn, c.warn_wash),
        crate::model::ConvRole::Worker { role, last_verify_ok, .. } => {
            let lbl = if role.is_empty() { "↳ Worker".to_string() } else { format!("↳ {role}") };
            match last_verify_ok {
                Some(true) => badge(&format!("{lbl} ✓"), c.ok, c.ok_wash),
                Some(false) => badge(&format!("{lbl} ✗"), c.err, c.err_wash),
                None => badge(&lbl, c.info, c.info_wash),
            }
        }
        crate::model::ConvRole::Standalone => el(),
    };
    let is_max = state.maximized_pane_id == Some(pane_id);

    let header = if is_single_pane {
        el()
    } else {
        row()
            .key(format!("chat-header-{pane_tag}-{}", conv.id))
            .w_full()
            .h(38.0)
            .px(12.0)
            .gap(6.0)
            .center_y()
            .border_sides(
                [if is_focused { 2.0 } else { 0.0 }, 0.0, 1.0, 0.0],
                if is_focused { c.accent } else { c.hairline },
            )
            .on_press(move |st: &mut State| {
                st.focused_pane_id = pane_id;
            })
            .child(glow_dot(6.5, st_color, active, c))
            .child(role_badge)
            .child(
                text(conv.display_title())
                    .font(ty::label_medium())
                    .color(c.ink)
                    .truncate()
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0),
            )
            .child(badge(&conv.host_name, c.ink_muted, c.well))
            .child(badge(conv.kind.short_badge(), c.accent, c.accent_wash))
            .child(if !conv.worktree_branch.is_empty() {
                badge(&format!("⎇ {}", conv.worktree_branch), c.ok, c.ok_wash)
            } else {
                el()
            })
            .child(
                ghost_btn(
                    format!("pane-max-{pane_tag}-{}", conv.id),
                    if is_max { "⤡" } else { "⤢" },
                    c,
                )
                .help(if is_max { "还原多窗格分屏" } else { "临时最大化此窗格" })
                .on_press(move |st: &mut State| {
                    st.toggle_maximize_pane(pane_id);
                }),
            )
            .child(conversation_menu_btn(pane_id, conv, false, c))
    };

    let mut stream = col()
        .w_full()
        .px(if is_single_pane { 24.0 } else { 18.0 })
        .py(16.0)
        .gap(12.0)
        .selection_group(true)
        .on_selection_change(|st: &mut State, change, tx| {
            if let Some(sel) = change.selection() {
                st.handle_selection_change(sel.text(), tx);
            }
        });
    if is_single_pane {
        stream = stream.max_w(SINGLE_PANE_MAX_W);
    }

    if conv.loading_history {
        stream = stream.child(
            row()
                .key(format!("hist-loading-{pane_tag}-{}", conv.id))
                .w_full()
                .px(12.0)
                .py(10.0)
                .gap(8.0)
                .center_y()
                .radius(radius::ROW)
                .fill(c.well.alpha(0.35))
                .child(glow_dot(6.0, c.accent, true, c))
                .child(text("正在从主机加载历史会话记录…").font(ty::label()).color(c.ink_muted)),
        );
    }

    let render_single_activity = |idx: usize, item: &ChatItem, nested: bool| -> El {
        match item {
            ChatItem::Thinking { text: t } => {
                let expanded = conv.is_item_expanded(idx);
                let is_streaming = active && idx + 1 == conv.items.len();
                let char_cnt = t.chars().count();
                let summary_line = if is_streaming {
                    t.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").trim()
                } else {
                    t.lines().find(|l| !l.trim().is_empty()).unwrap_or("").trim()
                };
                let preview: String = summary_line.chars().take(64).collect();
                let label = if is_streaming {
                    if preview.is_empty() {
                        format!("思考中… ({char_cnt} 字)")
                    } else {
                        format!("{} · {preview}", crate::i18n::tr("思考中", "Thinking"))
                    }
                } else if !expanded && !preview.is_empty() {
                    format!("{} · {preview} ({char_cnt})", crate::i18n::tr("思考过程", "Thought"))
                } else {
                    format!("{} · {char_cnt}", crate::i18n::tr("思考过程", "Thought"))
                };
                let cid_toggle = conv.id.clone();

                let header_row = row()
                    .w_full()
                    .py(3.0)
                    .px(if nested { 2.0 } else { 0.0 })
                    .gap(6.0)
                    .center_y()
                    .cursor(Cursor::Pointer)
                    .on_press(move |st: &mut State| {
                        st.toggle_chat_item(&cid_toggle, idx);
                    })
                    .child(if is_streaming {
                        glow_dot(5.0, c.accent, true, c)
                    } else {
                        el()
                    })
                    .child(
                        text(label)
                            .font(ty::label())
                            .color(if is_streaming { c.ink_muted } else { c.ink_faint })
                            .truncate()
                            .shrink()
                            .min_w(0.0),
                    )
                    .child(text(if expanded { "∨" } else { ">" }).font(ty::mono_small()).color(c.ink_faint));

                let mut box_el = col().key(format!("msg-{pane_tag}-th-{idx}")).w_full().child(header_row);
                if expanded {
                    box_el = box_el.child(
                        col()
                            .w_full()
                            .pl(12.0)
                            .py(5.0)
                            .max_h(260.0)
                            .border_sides([0.0, 0.0, 0.0, 1.5], c.hairline)
                            .scroll(ScrollSpec { stick_bottom: is_streaming })
                            .child(
                                text(t.trim())
                                    .font(ty::label())
                                    .color(c.ink_muted)
                                    .w_full()
                                    .wrap()
                                    .selectable(true),
                            ),
                    );
                }
                box_el
            }
            ChatItem::Tool { name, input, result, is_error, .. } => {
                let expanded = conv.is_item_expanded(idx);
                let running = result.is_none();
                let mut brief = humanize_tool_step(name, input);
                if *is_error {
                    brief.push_str(crate::i18n::tr(" · 失败", " · failed"));
                } else if running {
                    brief.push_str(crate::i18n::tr(" · 运行中…", " · running…"));
                }
                let cid_toggle = conv.id.clone();

                let head_row = row()
                    .w_full()
                    .py(3.0)
                    .px(if nested { 2.0 } else { 0.0 })
                    .gap(6.0)
                    .center_y()
                    .cursor(Cursor::Pointer)
                    .on_press(move |st: &mut State| {
                        st.toggle_chat_item(&cid_toggle, idx);
                    })
                    .child(if running {
                        glow_dot(5.0, c.accent, true, c)
                    } else {
                        el()
                    })
                    .child(
                        text(brief)
                            .font(ty::label())
                            .color(if *is_error {
                                c.err
                            } else if running {
                                c.ink_muted
                            } else {
                                c.ink_faint
                            })
                            .truncate()
                            .shrink()
                            .min_w(0.0),
                    )
                    .child(text(if expanded { "∨" } else { ">" }).font(ty::mono_small()).color(c.ink_faint));

                let mut tc = col().key(format!("msg-{pane_tag}-t-{idx}")).w_full().child(head_row);
                if expanded {
                    let mut detail = col()
                        .w_full()
                        .pl(12.0)
                        .py(6.0)
                        .gap(6.0)
                        .border_sides([0.0, 0.0, 0.0, 1.5], if *is_error { c.err.alpha(0.45) } else { c.hairline });

                    if !input.trim().is_empty() {
                        detail = detail.child(
                            col()
                                .w_full()
                                .gap(3.0)
                                .child(text("INPUT").font(ty::micro()).color(c.ink_faint))
                                .child(
                                    col()
                                        .w_full()
                                        .max_h(160.0)
                                        .px(8.0)
                                        .py(6.0)
                                        .radius(radius::CONTROL)
                                        .fill(c.well.alpha(0.38))
                                        .scroll(ScrollSpec { stick_bottom: false })
                                        .child(
                                            text(input.trim())
                                                .font(ty::mono_small())
                                                .color(c.ink_muted)
                                                .w_full()
                                                .wrap()
                                                .selectable(true),
                                        ),
                                ),
                        );
                    }

                    if let Some(res) = result {
                        let out_text = if res.trim().is_empty() { crate::i18n::tr("(无输出)", "(no output)") } else { res.trim() };
                        detail = detail.child(
                            col()
                                .w_full()
                                .gap(3.0)
                                .child(
                                    text(if *is_error { "ERROR" } else { "OUTPUT" })
                                        .font(ty::micro())
                                        .color(if *is_error { c.err } else { c.ink_faint }),
                                )
                                .child(
                                    col()
                                        .w_full()
                                        .max_h(260.0)
                                        .px(8.0)
                                        .py(6.0)
                                        .radius(radius::CONTROL)
                                        .fill(c.well.alpha(0.38))
                                        .scroll(ScrollSpec { stick_bottom: false })
                                        .child(
                                            text(out_text)
                                                .font(ty::mono_small())
                                                .color(if *is_error { c.err } else { c.ink_muted })
                                                .w_full()
                                                .wrap()
                                                .selectable(true),
                                        ),
                                ),
                        );
                    } else {
                        detail = detail.child(text(crate::i18n::tr("工具执行中，等待返回结果…", "Running tool…")).font(ty::mono_small()).color(c.ink_faint));
                    }

                    tc = tc.child(detail);
                }
                tc
            }
            _ => el(),
        }
    };

    let mut idx = 0usize;
    while idx < conv.items.len() {
        // 连续的 Thinking + Tool 统一折叠为极简文字行 + 箭头（无卡片）
        if matches!(conv.items[idx], ChatItem::Thinking { .. } | ChatItem::Tool { .. }) {
            let group_start = idx;
            while idx < conv.items.len()
                && matches!(conv.items[idx], ChatItem::Thinking { .. } | ChatItem::Tool { .. })
            {
                idx += 1;
            }
            let group_end = idx;
            let count = group_end - group_start;

            let group_slice = &conv.items[group_start..group_end];
            let plan_steps = extract_plan_steps_from_group(group_slice);
            if count == 1 && plan_steps.is_none() {
                stream = stream.child(render_single_activity(group_start, &conv.items[group_start], false));
            } else {
                let group_expanded = conv.is_group_expanded(group_start);
                let is_latest_group = group_end == conv.items.len()
                    || conv.items[group_end..]
                        .iter()
                        .all(|it| matches!(it, ChatItem::Assistant { .. } | ChatItem::Notice { .. }));

                let mut err_cnt = 0usize;
                let mut running_cnt = 0usize;

                for (gi, it) in group_slice.iter().enumerate() {
                    match it {
                        ChatItem::Thinking { .. } => {
                            if active && group_start + gi + 1 == conv.items.len() {
                                running_cnt += 1;
                            }
                        }
                        ChatItem::Tool { result, is_error, .. } => {
                            if *is_error {
                                err_cnt += 1;
                            }
                            if result.is_none() {
                                running_cnt += 1;
                            }
                        }
                        _ => {}
                    }
                }

                let is_running = running_cnt > 0 || (active && is_latest_group);
                // 仅在存在真实目标规划时展示步骤卡片：运行时自动展开，全部完成且回合结束后自动折叠
                let plan_has_unfinished = plan_steps
                    .as_ref()
                    .map(|s| s.iter().any(|x| matches!(x.status, StepStatus::InProgress | StepStatus::Pending)))
                    .unwrap_or(false);
                let default_step_open = is_running || plan_has_unfinished;
                let step_card_expanded = conv.is_step_card_expanded(group_start, default_step_open);

                let natural_summary = summarize_activity_natural(group_slice, is_running);
                let summary_label = if is_running {
                    if let Some(st_at) = conv.turn_started_at.filter(|_| is_latest_group) {
                        let elapsed = now_unix_secs().saturating_sub(st_at).max(1);
                        format!("{natural_summary} · {}", format_duration_cn(elapsed))
                    } else {
                        natural_summary
                    }
                } else if is_latest_group && conv.last_turn_secs.is_some() {
                    format!("已运行 {} · {natural_summary}", format_duration_cn(conv.last_turn_secs.unwrap()))
                } else {
                    natural_summary
                };

                let cid_grp = conv.id.clone();
                let summary_trigger = row()
                    .py(3.0)
                    .gap(6.0)
                    .center_y()
                    .shrink()
                    .min_w(0.0)
                    .cursor(Cursor::Pointer)
                    .help(if group_expanded { "收起详细思考与工具过程" } else { "展开详细思考与工具过程" })
                    .on_press(move |st: &mut State| {
                        st.toggle_chat_group(&cid_grp, group_start);
                    })
                    .child(if is_running {
                        glow_dot(5.0, c.accent, true, c)
                    } else {
                        el()
                    })
                    .child(
                        text(summary_label)
                            .font(ty::label())
                            .color(if err_cnt > 0 {
                                c.err
                            } else if is_running {
                                c.ink_muted
                            } else {
                                c.ink_faint
                            })
                            .truncate()
                            .shrink()
                            .min_w(0.0),
                    )
                    .child(
                        text(if group_expanded { "∨" } else { ">" })
                            .font(ty::mono_small())
                            .color(c.ink_faint),
                    );

                // 只有存在目标规划（update_steps / TodoWrite / update_plan）时才显示步骤胶囊与卡片
                let step_pill = if let Some(steps) = &plan_steps {
                    let total = steps.len();
                    let done_cnt = steps.iter().filter(|s| s.status == StepStatus::Done).count();
                    let all_done = done_cnt == total && total > 0;
                    let has_fail = steps.iter().any(|s| s.status == StepStatus::Failed);
                    let cid_step = conv.id.clone();
                    let ring_color = if has_fail {
                        c.err
                    } else if all_done {
                        c.ok
                    } else {
                        c.accent
                    };
                    row()
                        .key(format!("step-pill-{pane_tag}-{group_start}"))
                        .h(24.0)
                        .px(9.0)
                        .gap(6.0)
                        .center_y()
                        .radius(radius::CONTROL)
                        .fill(if step_card_expanded {
                            c.selected_wash
                        } else {
                            c.well.alpha(0.32)
                        })
                        .border(
                            1.0,
                            if step_card_expanded {
                                c.accent.alpha(0.45)
                            } else {
                                c.edge
                            },
                        )
                        .hover(c.hover)
                        .cursor(Cursor::Pointer)
                        .help(if step_card_expanded { "收起任务规划卡片" } else { "展开任务规划卡片" })
                        .on_press(move |st: &mut State| {
                            st.toggle_step_card(&cid_step, group_start, step_card_expanded);
                        })
                        .child(if !all_done && is_running {
                            glow_dot(6.0, c.accent, true, c)
                        } else {
                            el().size(11.0, 11.0)
                                .radius(radius::DOT)
                                .border(1.3, ring_color)
                        })
                        .child(
                            text(format!("{done_cnt} / {total} 步"))
                                .font(ty::mono_small())
                                .color(if step_card_expanded { c.ink } else { c.ink_muted }),
                        )
                } else {
                    el()
                };

                let grp_head = row()
                    .w_full()
                    .gap(10.0)
                    .center_y()
                    .child(summary_trigger)
                    .child(step_pill);

                let mut grp_box = col().key(format!("msg-{pane_tag}-grp-{group_start}")).w_full().child(grp_head);
                if step_card_expanded {
                    if let Some(steps) = &plan_steps {
                        grp_box = grp_box.child(render_steps_card(
                            format!("step-card-{pane_tag}-{group_start}"),
                            steps,
                            c,
                        ));
                        // 对齐 Agy-GUI：步骤卡片下方呈现最新一条工具动态条，点击可直接展开全部工具过程
                        if !group_expanded {
                            if let Some((status_line, tool_running, tool_err)) = latest_tool_status_line(group_slice) {
                                let cid_latest = conv.id.clone();
                                grp_box = grp_box.child(
                                    row()
                                        .key(format!("step-latest-{pane_tag}-{group_start}"))
                                        .w_full()
                                        .mt(2.0)
                                        .px(12.0)
                                        .py(7.0)
                                        .gap(7.0)
                                        .center_y()
                                        .radius(radius::ROW)
                                        .fill(c.panel.alpha(0.45))
                                        .border(0.75, c.hairline)
                                        .hover(c.hover)
                                        .cursor(Cursor::Pointer)
                                        .on_press(move |st: &mut State| {
                                            st.toggle_chat_group(&cid_latest, group_start);
                                        })
                                        .child(if tool_running {
                                            glow_dot(5.0, c.accent, true, c)
                                        } else {
                                            el()
                                        })
                                        .child(
                                            text(status_line)
                                                .font(ty::label())
                                                .color(if tool_err { c.err } else { c.ink_faint })
                                                .truncate()
                                                .shrink()
                                                .min_w(0.0),
                                        )
                                        .child(text(">").font(ty::mono_small()).color(c.ink_faint)),
                                );
                            }
                        }
                    }
                }
                if group_expanded {
                    let mut inner = col()
                        .w_full()
                        .mt(4.0)
                        .pl(12.0)
                        .py(4.0)
                        .gap(2.0)
                        .border_sides([0.0, 0.0, 0.0, 1.5], c.hairline);
                    for i in group_start..group_end {
                        inner = inner.child(render_single_activity(i, &conv.items[i], true));
                    }
                    grp_box = grp_box.child(inner);
                }

                stream = stream.child(grp_box);
            }
            continue;
        }

        match &conv.items[idx] {
            ChatItem::User { text: t } => {
                let (atts, body) = crate::preview::parse_user_attachments(t);
                let mut col_box = col().max_w_frac(0.82).shrink().min_w(0.0).gap(6.0);
                if !atts.is_empty() {
                    let mut cards = row().w_full().flex_wrap().gap(6.0).justify_end();
                    for (ai, (is_img, path)) in atts.iter().enumerate() {
                        let kind = if *is_img {
                            crate::preview::PreviewKind::Image
                        } else {
                            crate::preview::kind_for_path(path)
                        };
                        cards = cards.child(crate::ui::preview::media_card(
                            state,
                            format!("att-{pane_tag}-{idx}-{ai}"),
                            path,
                            kind,
                            None,
                            c,
                        ));
                    }
                    col_box = col_box.child(cards);
                }
                if !body.trim().is_empty() {
                    col_box = col_box.child(
                        col()
                            .px(15.0)
                            .py(9.0)
                            .radius(radius::COMPOSER)
                            .fill(c.user_bubble)
                            .border(0.75, c.hairline)
                            .child(
                                text(body)
                                    .font(ty::body())
                                    .color(c.ink)
                                    .w_full()
                                    .shrink()
                                    .min_w(0.0)
                                    .wrap()
                                    .selectable(true),
                            ),
                    );
                }
                stream = stream.child(
                    row()
                        .key(format!("msg-{pane_tag}-u-{idx}"))
                        .w_full()
                        .justify_end()
                        .child(col_box),
                );
            }
            ChatItem::Assistant { text: t } => {
                let segs = crate::preview::split_segments(t);
                let rendered = if segs.len() == 1 {
                    match &segs[0] {
                        crate::preview::Segment::Text(txt) => {
                            render_markdown(txt, &format!("md-{pane_tag}-{idx}"), c)
                        }
                        crate::preview::Segment::Media { path, kind, label } => {
                            crate::ui::preview::media_card(
                                state,
                                format!("media-{pane_tag}-{idx}-0"),
                                path,
                                *kind,
                                Some(label.as_str()),
                                c,
                            )
                        }
                        crate::preview::Segment::OpenUi(lang) => crate::ui::openui::render_openui(
                            lang,
                            &format!("openui-{}-{idx}", conv.id),
                            &state.openui_state,
                            c,
                        ),
                    }
                } else {
                    let mut box_el = col().w_full().gap(6.0);
                    for (si, seg) in segs.iter().enumerate() {
                        match seg {
                            crate::preview::Segment::Text(txt) => {
                                if !txt.trim().is_empty() {
                                    box_el = box_el.child(render_markdown(
                                        txt,
                                        &format!("md-{pane_tag}-{idx}-{si}"),
                                        c,
                                    ));
                                }
                            }
                            crate::preview::Segment::Media { path, kind, label } => {
                                box_el = box_el.child(crate::ui::preview::media_card(
                                    state,
                                    format!("media-{pane_tag}-{idx}-{si}"),
                                    path,
                                    *kind,
                                    Some(label.as_str()),
                                    c,
                                ));
                            }
                            crate::preview::Segment::OpenUi(lang) => {
                                box_el = box_el.child(crate::ui::openui::render_openui(
                                    lang,
                                    &format!("openui-{}-{idx}-{si}", conv.id),
                                    &state.openui_state,
                                    c,
                                ));
                            }
                        }
                    }
                    box_el
                };
                stream = stream.child(
                    el().key(format!("msg-{pane_tag}-a-{idx}"))
                        .w_full()
                        .child(rendered),
                );
            }
            ChatItem::Decision { id: dec_id, title, detail, options, resolved, chosen_label, .. } => {
                let mut card = col()
                    .key(format!("msg-{pane_tag}-d-{idx}"))
                    .w_full()
                    .px(15.0)
                    .py(13.0)
                    .gap(8.0)
                    .radius(radius::MODAL)
                    .fill(c.panel)
                    .border(
                        1.0,
                        if *resolved { c.edge } else { c.needs_you.alpha(0.45) },
                    )
                    .child(
                        row()
                            .w_full()
                            .gap(8.0)
                            .center_y()
                            .child(
                                text(title.as_str())
                                    .font(ty::body_medium())
                                    .color(c.ink)
                                    .grow(1.0)
                                    .shrink()
                                    .min_w(0.0)
                                    .wrap(),
                            )
                            .child(if *resolved {
                                let done_lbl = match chosen_label {
                                    Some(lbl) if !lbl.is_empty() => format!("✓ {lbl}"),
                                    _ => crate::i18n::tr("已处理", "Resolved").to_string(),
                                };
                                badge(&done_lbl, c.ink_faint, c.well)
                            } else {
                                row()
                                    .px(8.0)
                                    .py(2.0)
                                    .gap(5.0)
                                    .center_y()
                                    .radius(radius::PILL)
                                    .fill(c.needs_you_wash)
                                    .child(glow_dot(5.0, c.needs_you, true, c))
                                    .child(text(crate::i18n::tr("等你回答", "Needs input")).font(ty::micro()).color(c.needs_you))
                            }),
                    );

                if !detail.trim().is_empty() {
                    card = card.child(
                        el().w_full()
                            .px(11.0)
                            .py(8.0)
                            .radius(radius::CONTROL)
                            .fill(c.code_bg)
                            .border(0.75, c.code_edge)
                            .child(
                                text(detail.as_str())
                                    .font(ty::mono_small())
                                    .color(c.ink_muted)
                                    .w_full()
                                    .wrap()
                                    .selectable(true),
                            ),
                    );
                }

                if !*resolved && !options.is_empty() {
                    let mut opt_list = col().w_full().gap(4.0).pt(2.0);
                    for (oi, opt) in options.iter().enumerate() {
                        let cid_ans = conv.id.clone();
                        let did_ans = dec_id.clone();
                        let opt_ans = opt.clone();
                        let is_deny = opt.kind == crate::model::DecisionOptionKind::Deny;
                        opt_list = opt_list.child(
                            row()
                                .key(format!("msg-{pane_tag}-d-{idx}-opt-{oi}"))
                                .w_full()
                                .px(10.0)
                                .py(7.0)
                                .gap(10.0)
                                .center_y()
                                .radius(radius::CONTROL)
                                .fill(if oi == 0 { c.selected_wash } else { Color::TRANSPARENT })
                                .hover(c.hover)
                                .press(c.selected_wash)
                                .cursor(Cursor::Pointer)
                                .on_press(move |st: &mut State| {
                                    st.answer_decision(&cid_ans, &did_ans, opt_ans.clone());
                                })
                                .child(
                                    text(format!("{}", oi + 1))
                                        .font(ty::mono_small())
                                        .color(c.ink_faint),
                                )
                                .child(
                                    text(opt.label.as_str())
                                        .font(if oi == 0 { ty::label_medium() } else { ty::label() })
                                        .color(if is_deny { c.ink_muted } else { c.ink })
                                        .grow(1.0)
                                        .shrink()
                                        .min_w(0.0)
                                        .wrap(),
                                ),
                        );
                    }
                    card = card.child(opt_list);
                }

                stream = stream.child(card);
            }
            ChatItem::Notice { text: t } => {
                stream = stream.child(
                    el().key(format!("msg-{pane_tag}-n-{idx}"))
                        .w_full()
                        .py(2.0)
                        .child(text(t.as_str()).font(ty::mono_small()).color(c.ink_faint).w_full().wrap().selectable(true)),
                );
            }
            ChatItem::Thinking { .. } | ChatItem::Tool { .. } => {}
        }
        idx += 1;
    }

    let cid_seen_click = conv.id.clone();
    let cid_seen_hover = conv.id.clone();
    let stream_viewport = col()
        .key(format!("chat-stream-{pane_tag}-{}", conv.id))
        .w_full()
        .grow(1.0)
        .shrink()
        .min_h(0.0)
        .items_center()
        .scroll(ScrollSpec { stick_bottom: true })
        .on_press(move |st: &mut State| {
            st.focused_pane_id = pane_id;
            st.unread_keys.remove(&format!("conv:{cid_seen_click}"));
        })
        .child(stream);

    let placeholder = if can_mid_turn {
        crate::i18n::tr("运行中可直接插话…", "Type to steer mid-turn…")
    } else if active {
        crate::i18n::tr("运行中…", "Running…")
    } else {
        crate::i18n::tr("输入指令…", "Send a message…")
    };

    let input_key = format!("chat-input-{pane_id}");
    let input_key_hover = input_key.clone();
    let input_key_mid = input_key.clone();
    let can_send = !input.text.trim().is_empty() || !conv.attachments.is_empty();
    let input_el = composer_input(
        input_key.clone(),
        input,
        placeholder,
        2,
        6,
        c,
        move |s: &mut State| s.pane_input_mut(pane_id),
        move |st| st.send_pane_message(pane_id),
    );

    let (ctx_total, ctx_window) = if let Some(t) = conv.live_telemetry.as_ref().filter(|x| x.has_session_telemetry && x.used_tokens > 0) {
        (t.used_tokens, t.max_tokens.max(1))
    } else {
        let eff_usage = conv.effective_usage();
        (eff_usage.total_context_tokens(), eff_usage.effective_window(conv.kind).max(1))
    };
    let ctx_ratio = (ctx_total as f64 / ctx_window as f64).clamp(0.0, 1.0) as f32;
    let ctx_pct = (ctx_ratio * 100.0).min(100.0);
    let ctx_popover_open = state.context_popover_conv_id.as_deref() == Some(conv.id.as_str());
    let cid_ctx = conv.id.clone();
    let ctx_tip = format!(
        "上下文窗口：{:.1}%（{} / {}）· 点击查看详情与实时额度",
        ctx_pct,
        format_token_count(ctx_total),
        format_token_count(ctx_window),
    );
    let attach_target = AttachTarget::Conversation(conv.id.clone());

    let model_btn_key = format!("chat-model-{pane_tag}-{}", conv.id);
    let model_anchor = model_btn_key.clone();
    let cid_model = conv.id.clone();
    let kind_model = conv.kind;
    let cur_model_id = conv
        .model_override
        .clone()
        .unwrap_or_else(|| AgentKind::DEFAULT_MODEL_ID.to_string());
    let live_detected_model = conv
        .live_telemetry
        .as_ref()
        .map(|t| t.model.as_str())
        .filter(|s| !s.is_empty())
        .or_else(|| (!conv.usage.model_name.is_empty()).then_some(conv.usage.model_name.as_str()))
        .unwrap_or("");
    let model_btn_label = if conv.model_override.is_some() {
        conv.kind.model_display_label(&cur_model_id)
    } else if !live_detected_model.is_empty() {
        conv.kind.model_display_label(live_detected_model)
    } else {
        "Model".into()
    };
    let model_picker = row()
        .key(model_btn_key)
        .h(26.0)
        .px(8.0)
        .gap(4.0)
        .center_y()
        .radius(radius::CONTROL)
        .hover(c.hover)
        .press(c.selected_wash)
        .cursor(Cursor::Pointer)
        .help("切换模型（下一回合生效）")
        .on_press(move |_st: &mut State, tx: &mut Tx| {
            let mut menu = PopupMenu::new();
            for (mid, label) in kind_model.model_choices() {
                menu = menu.item(PopupItem::new(*mid, *label).checked(cur_model_id == *mid));
            }
            let cid_p = cid_model.clone();
            tx.popup_menu(menu, model_anchor.clone(), move |st: &mut State, picked, _tx| {
                if let Some(mid) = picked {
                    st.set_conversation_model(&cid_p, mid);
                }
            });
        })
        .child(text(model_btn_label.as_str()).font(ty::label()).color(c.ink_muted).truncate())
        .child(text("∨").font(ty::micro()).color(c.ink_faint));

    let perm_btn_key = format!("chat-perm-{pane_tag}-{}", conv.id);
    let perm_anchor = perm_btn_key.clone();
    let cid_perm = conv.id.clone();
    let cur_perm = conv.permission;
    let perm_picker = row()
        .key(perm_btn_key)
        .h(26.0)
        .px(8.0)
        .gap(4.0)
        .center_y()
        .radius(radius::CONTROL)
        .hover(c.hover)
        .press(c.selected_wash)
        .cursor(Cursor::Pointer)
        .help(cur_perm.description())
        .on_press(move |_st: &mut State, tx: &mut Tx| {
            let mut menu = PopupMenu::new();
            for p in PermissionPolicy::ALL {
                let id = match p {
                    PermissionPolicy::Auto => "auto",
                    PermissionPolicy::Ask => "ask",
                    PermissionPolicy::ReadOnly => "ro",
                };
                menu = menu.item(PopupItem::new(id, p.label()).checked(cur_perm == p));
            }
            let cid_p = cid_perm.clone();
            tx.popup_menu(menu, perm_anchor.clone(), move |st: &mut State, picked, _tx| {
                if let Some(id) = picked {
                    let next = match id {
                        "ask" => PermissionPolicy::Ask,
                        "ro" => PermissionPolicy::ReadOnly,
                        _ => PermissionPolicy::Auto,
                    };
                    st.set_conversation_permission(&cid_p, next);
                }
            });
        })
        .child(
            text(cur_perm.label())
                .font(ty::label())
                .color(if cur_perm == PermissionPolicy::ReadOnly { c.accent } else { c.ink_faint }),
        )
        .child(text("∨").font(ty::micro()).color(c.ink_faint));

    let cid_stop_bar = cid.clone();
    let cid_ctx_bar = conv.id.clone();
    let cwd_copy_bar = conv.cwd.clone();
    let short_cwd = {
        let home = std::env::var("HOME").unwrap_or_default();
        if !home.is_empty() && conv.cwd.starts_with(&home) {
            format!("~{}", &conv.cwd[home.len()..])
        } else {
            conv.cwd.clone()
        }
    };
    let footer_meta_model = model_btn_label.clone();
    let footer_card = c.apply_glass(
        col()
            .key(format!("chat-composer-{pane_tag}-{}", conv.id))
            .w_full()
            .radius(radius::COMPOSER)
            .fill(c.panel)
            .border(1.0, if c.frosted { c.rim } else { c.edge })
            .box_shadow(c.composer_shadow())
            .focus_ring_for(input_key, 1.0, 0.0, c.ink_faint.alpha(0.55))
            .focus_ring_radius(radius::COMPOSER)
            .on_middle_press(move |_st: &mut State, tx: &mut Tx| {
                let k = input_key_mid.clone();
                tx.read_primary_selection(move |st: &mut State, primary, tx| {
                    let txt = primary
                        .filter(|s| !s.is_empty())
                        .or_else(|| (!st.last_selection.is_empty()).then(|| st.last_selection.clone()));
                    if let Some(t) = txt {
                        st.pane_input_mut(pane_id).insert(&t);
                        tx.focus(k, false);
                    } else {
                        tx.read_clipboard(move |st: &mut State, content, tx| {
                            let t = content.text();
                            if !t.is_empty() {
                                st.pane_input_mut(pane_id).insert(t);
                                tx.focus(k, false);
                            }
                        });
                    }
                });
            })
            .child(attachment_strip(
                &format!("chat-{pane_tag}"),
                attach_target.clone(),
                &conv.attachments,
                c,
            ))
            .child(el().w_full().px(14.0).pt(11.0).pb(6.0).child(input_el))
            .child(
                row()
                    .w_full()
                    .px(10.0)
                    .pt(3.0)
                    .pb(9.0)
                    .gap(5.0)
                    .center_y()
                    .child(composer_media_tools(
                        &format!("chat-{pane_tag}"),
                        attach_target,
                        state.screenshot_hide_window,
                        c,
                    ))
                    .child(el().w(1.0).h(14.0).fill(c.hairline))
                    .child(model_picker)
                    .child(perm_picker)
                    .child(el().grow(1.0).min_w(0.0))
                    .child(
                        context_ring_btn(
                            format!("ctx-ring-{pane_tag}-{}", conv.id),
                            ctx_ratio,
                            ctx_popover_open,
                            ctx_tip,
                            c,
                        )
                        .on_press(move |st: &mut State| {
                            st.toggle_context_popover(cid_ctx.clone());
                        }),
                    )
                    .child(if active {
                        let hid = conv.host_id.clone();
                        let pid = conv.remote_pid;
                        let rdir = conv.run_dir.clone();
                        danger_btn(
                            format!("chat-stop-bar-{pane_tag}-{}", conv.id),
                            crate::i18n::tr("■ 停止", "■ Stop"),
                            c,
                        )
                        .radius(radius::PILL)
                        .on_press(move |st: &mut State| {
                            if let Some(handle) = st.handle.clone() {
                                runtime::stop_conversation(handle, cid_stop_bar.clone(), hid.clone(), pid, rdir.clone());
                            }
                        })
                    } else {
                        el()
                    })
                    .child(
                        send_pill_btn(
                            format!("chat-send-{pane_tag}"),
                            if can_mid_turn { crate::i18n::tr("插话 ↑", "Steer ↑") } else { "↑" },
                            can_send,
                            c,
                        )
                        .help(if can_mid_turn { "运行中实时插话 (Enter)" } else { "发送消息 (Enter)" })
                        .on_press(move |st: &mut State| {
                            st.send_pane_message(pane_id);
                        }),
                    ),
            ),
        18.0,
    );

    // Alma 风格超轻底部元信息条（代理/模型 · 目录 · Worktree 分支 · Context 占用）
    let mut meta_bar = row()
        .key(format!("chat-meta-bar-{pane_tag}-{}", conv.id))
        .w_full()
        .px(6.0)
        .pt(6.0)
        .gap(12.0)
        .center_y()
        .child(
            row()
                .gap(5.0)
                .center_y()
                .child(el().size(5.0, 5.0).radius(radius::DOT).fill(st_color))
                .child(
                    text(format!("{} · {}", conv.kind.short_badge(), footer_meta_model))
                        .font(ty::micro())
                        .color(c.ink_faint),
                ),
        )
        .child(
            el().key(format!("chat-meta-cwd-{pane_tag}-{}", conv.id))
                .cursor(Cursor::Pointer)
                .help("点击复制当前工作目录")
                .on_press(move |_st: &mut State, tx: &mut Tx| {
                    tx.copy(cwd_copy_bar.clone());
                })
                .shrink()
                .min_w(0.0)
                .child(
                    text(short_cwd)
                        .font(ty::mono_small())
                        .color(c.ink_faint)
                        .truncate(),
                ),
        );
    if !conv.worktree_branch.is_empty() {
        meta_bar = meta_bar.child(
            text(format!("⎇ {}", conv.worktree_branch))
                .font(ty::mono_small())
                .color(c.ink_faint)
                .truncate(),
        );
    }
    meta_bar = meta_bar.child(el().grow(1.0).min_w(0.0)).child(
        el().key(format!("chat-meta-ctx-{pane_tag}-{}", conv.id))
            .cursor(Cursor::Pointer)
            .help("点击查看上下文窗口详情与账户额度")
            .on_press(move |st: &mut State| {
                st.toggle_context_popover(cid_ctx_bar.clone());
            })
            .child(
                text(if ctx_total > 0 {
                    format!("{} context", format_token_count(ctx_total))
                } else {
                    "0 context".into()
                })
                .font(ty::mono_small())
                .color(if ctx_ratio >= 0.85 { c.needs_you } else { c.ink_faint }),
            ),
    );

    let mut footer_stack = col().w_full().child(footer_card).child(meta_bar);
    if is_single_pane {
        footer_stack = footer_stack.max_w(SINGLE_PANE_MAX_W);
    }

    let footer = row()
        .key(format!("chat-footer-{pane_tag}-{}", conv.id))
        .w_full()
        .justify_center()
        .px(18.0)
        .pt(4.0)
        .pb(10.0)
        .child(footer_stack);

    col()
        .key(format!("chat-pane-{pane_tag}-{}", conv.id))
        .w_full()
        .h_full()
        .grow(1.0)
        .shrink()
        .min_w(0.0)
        .min_h(0.0)
        .on_pointer_move_local(move |st: &mut State, ev, tx| {
            if ev.pressing
                || st.open_popup.is_some()
                || st.renaming_key.is_some()
                || st.screenshot_editor.is_some()
                || st.preview.is_some()
                || st.context_popover_conv_id.is_some()
            {
                return;
            }
            if tx.focused().is_some_and(|k| k.starts_with("np-cwd-")) {
                return;
            }
            if st.focused_pane_id != pane_id || tx.focused() != Some(input_key_hover.as_str()) {
                st.focused_pane_id = pane_id;
                st.unread_keys.remove(&format!("conv:{cid_seen_hover}"));
                tx.focus(input_key_hover.clone(), false);
                tx.instant();
            }
        })
        .child(header)
        .child(stream_viewport)
        .child(footer)
}

/// 空白「新会话」窗格（向右/向下拆分或「替换为新会话」后原地展示，可直接输入起新聊或点选最近历史）。
pub fn new_session_pane(
    state: &State,
    pane_id: usize,
    input: &TextEdit,
    is_single_pane: bool,
    is_focused: bool,
    c: &Palette,
) -> El {
    let header = if is_single_pane {
        el()
    } else {
        row()
            .key(format!("new-pane-header-{pane_id}"))
            .w_full()
            .h(38.0)
            .px(14.0)
            .gap(8.0)
            .center_y()
            .border_sides(
                [if is_focused { 2.0 } else { 0.0 }, 0.0, 1.0, 0.0],
                if is_focused { c.accent } else { c.hairline },
            )
            .on_press(move |st: &mut State| {
                st.focused_pane_id = pane_id;
            })
            .child(glow_dot(6.0, c.accent, false, c))
            .child(text(crate::i18n::tr("新会话", "New Session")).font(ty::label_medium()).color(c.ink).grow(1.0))
            .child(badge(&state.launch_host, c.ink_muted, c.well))
            .child(new_pane_menu_btn(pane_id, false, c))
    };

    let mut agent_chips = row().gap(4.0).center_y();
    let active_kind = AgentKind::ALL
        .into_iter()
        .find(|k| state.launch_agents.contains(k))
        .unwrap_or(AgentKind::Claude);
    for kind in AgentKind::ALL {
        agent_chips = agent_chips.child(
            tab_chip(format!("np-{pane_id}-ag-{}", kind.cli_name()), kind.short_badge(), kind == active_kind, c)
                .on_press(move |st: &mut State| {
                    st.focused_pane_id = pane_id;
                    st.launch_agents.clear();
                    st.launch_agents.insert(kind);
                }),
        );
    }

    let input_key = format!("pane-new-input-{pane_id}");
    let input_key_hover = input_key.clone();
    let can_send = !input.text.trim().is_empty() || !state.hub_attachments.is_empty();
    let composer_card = c.apply_glass(
        col()
            .key(format!("pane-new-composer-{pane_id}"))
            .w_full()
            .radius(radius::COMPOSER)
            .fill(c.panel)
            .border(1.0, if c.frosted { c.rim } else { c.edge })
            .box_shadow(c.composer_shadow())
            .focus_ring_for(input_key.clone(), 1.5, 0.0, c.accent.alpha(0.65))
            .focus_ring_radius(radius::COMPOSER)
            .child(
                row()
                    .w_full()
                    .px(12.0)
                    .py(8.0)
                    .gap(8.0)
                    .center_y()
                    .border_sides([0.0, 0.0, 1.0, 0.0], c.hairline)
                    .child(badge(&state.launch_host, c.accent, c.accent_wash))
                    .child(
                        line_input(format!("np-cwd-{pane_id}"), &state.launch_cwd, crate::i18n::tr("工作目录", "Working dir"), true, c, |s| &mut s.launch_cwd)
                            .grow(1.0)
                            .shrink()
                            .min_w(0.0),
                    ),
            )
            .child(attachment_strip(
                &format!("np-{pane_id}"),
                AttachTarget::Hub,
                &state.hub_attachments,
                c,
            ))
            .child(el().w_full().px(14.0).pt(11.0).pb(6.0).child(composer_input(
                input_key,
                input,
                crate::i18n::tr("在此窗格开始新对话…", "Start a conversation in this pane…"),
                2,
                5,
                c,
                move |s: &mut State| s.pane_input_mut(pane_id),
                move |st| st.launch_in_pane(pane_id),
            )))
            .child(
                row()
                    .w_full()
                    .px(10.0)
                    .pt(3.0)
                    .pb(9.0)
                    .gap(6.0)
                    .center_y()
                    .child(composer_media_tools(
                        &format!("np-{pane_id}"),
                        AttachTarget::Hub,
                        state.screenshot_hide_window,
                        c,
                    ))
                    .child(el().w(1.0).h(14.0).fill(c.hairline))
                    .child(agent_chips)
                    .child(el().grow(1.0).min_w(0.0))
                    .child(
                        send_pill_btn(format!("np-go-{pane_id}"), crate::i18n::tr("↑ 启动", "↑ Launch"), can_send, c).on_press(move |st: &mut State| {
                            st.launch_in_pane(pane_id);
                        }),
                    ),
            ),
        18.0,
    );

    let mut recent_hist = Vec::new();
    for h in &state.hosts {
        for s in &h.history_sessions {
            recent_hist.push((h.display_name.clone(), s.clone()));
        }
    }
    recent_hist.sort_by(|a, b| b.1.mtime.cmp(&a.1.mtime));

    let mut hist_col = col().w_full().gap(2.0);
    if !recent_hist.is_empty() {
        hist_col = hist_col.child(
            el().pt(8.0)
                .pb(4.0)
                .child(text(crate::i18n::tr("或在此窗格打开最近历史会话", "Or open a recent session here")).font(ty::micro()).color(c.ink_faint)),
        );
        for (hname, sess) in recent_hist.into_iter().take(6) {
            let h_c = hname.clone();
            let s_c = sess.clone();
            hist_col = hist_col.child(
                row()
                    .key(format!("np-{pane_id}-h-{}-{}", sess.host_id, sess.session_id))
                    .w_full()
                    .h(34.0)
                    .px(10.0)
                    .gap(8.0)
                    .center_y()
                    .radius(radius::CONTROL)
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .on_press(move |st: &mut State| {
                        st.open_history_in_pane(pane_id, &h_c, &s_c);
                    })
                    .child(badge(sess.kind.short_badge(), c.accent, c.accent_wash))
                    .child(text(sess.display_title()).font(ty::label()).color(c.ink_muted).truncate().grow(1.0).shrink().min_w(0.0))
                    .child(text(sess.relative_time()).font(ty::micro()).color(c.ink_faint)),
            );
        }
    }

    let mut body_inner = col()
        .w_full()
        .px(24.0)
        .py(28.0)
        .gap(12.0)
        .child(composer_card)
        .child(hist_col);
    if is_single_pane {
        body_inner = body_inner.max_w(SINGLE_PANE_MAX_W);
    }

    col()
        .key(format!("new-pane-{pane_id}"))
        .w_full()
        .h_full()
        .grow(1.0)
        .shrink()
        .min_w(0.0)
        .min_h(0.0)
        .on_pointer_move_local(move |st: &mut State, ev, tx| {
            if ev.pressing
                || st.open_popup.is_some()
                || st.renaming_key.is_some()
                || st.screenshot_editor.is_some()
                || st.preview.is_some()
                || st.context_popover_conv_id.is_some()
            {
                return;
            }
            if tx.focused().is_some_and(|k| k.starts_with("np-cwd-")) {
                return;
            }
            if st.focused_pane_id != pane_id || tx.focused() != Some(input_key_hover.as_str()) {
                st.focused_pane_id = pane_id;
                tx.focus(input_key_hover.clone(), false);
                tx.instant();
            }
        })
        .child(header)
        .child(
            col()
                .w_full()
                .grow(1.0)
                .shrink()
                .min_h(0.0)
                .items_center()
                .scroll(ScrollSpec { stick_bottom: false })
                .on_press(move |st: &mut State| {
                    st.focused_pane_id = pane_id;
                })
                .child(body_inner),
        )
}

pub fn git_drawer(conv: &Conversation, c: &Palette) -> El {
    let cid = conv.id.clone();
    let hid = conv.host_id.clone();
    let cwd = conv.cwd.clone();

    let header = row()
        .w_full()
        .h(48.0)
        .px(18.0)
        .gap(8.0)
        .center_y()
        .border_sides([0.0, 0.0, 1.0, 0.0], c.hairline)
        .child(text("DIFF & WORKTREES").font(ty::micro()).color(c.ink_faint))
        .child(el().grow(1.0))
        .child(
            ghost_btn("git-refresh", "↻", c).on_press(move |st: &mut State| {
                if let Some(handle) = st.handle.clone() {
                    runtime::load_git_context(handle, cid.clone(), hid.clone(), cwd.clone());
                }
            }),
        )
        .child(
            ghost_btn("git-close", "✕", c).on_press(|st: &mut State| {
                st.drawer = RightDrawer::None;
            }),
        );

    let mut body = col()
        .w_full()
        .grow(1.0)
        .shrink()
        .min_h(0.0)
        .px(18.0)
        .py(14.0)
        .gap(14.0)
        .scroll(ScrollSpec { stick_bottom: false });

    if !conv.worktrees.is_empty() {
        let mut wt_col = col()
            .w_full()
            .gap(4.0)
            .child(text(format!("WORKTREES ({})", conv.worktrees.len())).font(ty::micro()).color(c.ink_faint));
        for wt in &conv.worktrees {
            let p_click = wt.path.clone();
            let h_click = conv.host_id.clone();
            let k_click = conv.kind;
            wt_col = wt_col.child(
                row()
                    .w_full()
                    .py(5.0)
                    .px(8.0)
                    .gap(8.0)
                    .center_y()
                    .radius(radius::CONTROL)
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .on_press(move |st: &mut State| {
                        st.launch_host = h_click.clone();
                        st.launch_agents.clear();
                        st.launch_agents.insert(k_click);
                        st.launch_cwd = rune::TextEdit::new(&p_click);
                        st.set_layout(WorkspaceLayout::Fleet);
                        st.drawer = RightDrawer::None;
                    })
                    .child(text(if wt.branch.is_empty() { "(detached)" } else { wt.branch.as_str() }).font(ty::mono_medium()).color(c.accent))
                    .child(text(wt.path.as_str()).font(ty::mono_small()).color(c.ink_faint).truncate().grow(1.0).shrink().min_w(0.0)),
            );
        }
        body = body.child(wt_col);
    }

    let mut diff_lines = col()
        .w_full()
        .gap(2.0)
        .selection_group(true)
        .on_selection_change(|st: &mut State, change, tx| {
            if let Some(sel) = change.selection() {
                st.handle_selection_change(sel.text(), tx);
            }
        })
        .child(text("GIT DIFF").font(ty::micro()).color(c.ink_faint));
    let raw = if conv.diff_text.is_empty() {
        crate::i18n::tr("正在拉取 git diff…", "Loading git diff…")
    } else {
        conv.diff_text.as_str()
    };
    for (i, ln) in raw.lines().take(260).enumerate() {
        let col_fg = if ln.starts_with('+') && !ln.starts_with("+++") {
            c.ok
        } else if ln.starts_with('-') && !ln.starts_with("---") {
            c.err
        } else if ln.starts_with("@@") {
            c.accent
        } else {
            c.ink_muted
        };
        diff_lines = diff_lines.child(
            text(ln)
                .key(format!("diff-ln-{i}"))
                .font(ty::mono_small())
                .color(col_fg)
                .w_full()
                .wrap()
                .selectable(true),
        );
    }
    body = body.child(diff_lines);

    c.apply_glass(
        col()
            .key("git-drawer")
            .w_full()
            .h_full()
            .min_h(0.0)
            .fill(c.panel)
            .child(header)
            .child(body),
        22.0,
    )
}
