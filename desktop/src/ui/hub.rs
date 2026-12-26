//! Orca 风格多会话并行舰队总览（Fleet Hub）：
//! - 并行 Fan-out 编排启动条（多选代理 + 自动 Worktree 分支隔离）
//! - 活跃并行会话舰队网格（2 列实时进度 + 一键右分屏 ◫）
//! - 跨设备 `~/.conch/runs/` 接力列表
//! - 在线主机置顶 + 离线主机默认折叠

use rune::{Cursor, El, PopupItem, PopupMenu, ScrollSpec, Tx, col, el, row, text};

use crate::model::{AgentKind, ConvStatus, PermissionPolicy};
use crate::pane::PaneNode;
use crate::theme::{Palette, radius, ty};
use crate::ui::{
    attachment_strip, badge, composer_input, composer_media_tools, ghost_btn, glow_dot, line_input,
    section_head, send_pill_btn, tab_chip,
};
use crate::{AttachTarget, HubLaunchMode, State, runtime};

pub fn hub_view(state: &State, c: &Palette) -> El {
    let filter_host = state.selected_host.as_deref();
    let selected_cnt = state.launch_agents.len();
    let is_commander_mode = state.launch_mode == HubLaunchMode::Commander;

    // 1. Orca 风格多模式编排启动条（常规并行 Fan-out | 总控指挥官 | 一键开讨论室）
    let mut agent_chips = row().gap(4.0).center_y();
    for kind in AgentKind::ALL {
        let active = if is_commander_mode {
            state.launch_commander_agent == kind
        } else {
            state.launch_agents.contains(&kind)
        };
        let host_has = state
            .hosts
            .iter()
            .find(|h| h.id == state.launch_host)
            .map(|h| h.has_agent(kind))
            .unwrap_or(true);
        agent_chips = agent_chips.child(
            tab_chip(
                format!("pick-ag-{}", kind.cli_name()),
                kind.display_name(),
                active,
                c,
            )
            .help(if is_commander_mode {
                format!("选择 {} 担任总控指挥官（自动调度其他代理隔离执行并汇总审核）", kind.display_name())
            } else if host_has {
                format!("点击多选/取消 {}（选多个将并发 Fan-out 派发）", kind.display_name())
            } else {
                format!("目标主机暂未检测到 {}", kind.cli_name())
            })
            .on_press(move |st: &mut State| {
                if st.launch_mode == HubLaunchMode::Commander {
                    st.launch_commander_agent = kind;
                } else {
                    st.toggle_launch_agent(kind);
                }
            }),
        );
    }

    let wt_toggle = if is_commander_mode {
        badge("自动隔离 Worktree + 证据验收", c.ok, c.ok_wash)
    } else {
        tab_chip(
            "toggle-wt",
            if state.launch_worktree { "⎇ Worktree" } else { "⎇ 直接目录" },
            state.launch_worktree,
            c,
        )
        .help("多 Agent 并行时自动为每个会话创建独立 .worktrees/<slug> 分支，避免文件冲突")
        .on_press(|st: &mut State| {
            st.launch_worktree = !st.launch_worktree;
        })
    };

    let has_prompt = !state.launch_prompt.text.trim().is_empty() || !state.hub_attachments.is_empty();
    let launch_btn_label = if is_commander_mode {
        format!("↑ 启动总控 ({})", state.launch_commander_agent.short_badge())
    } else if selected_cnt > 1 {
        format!("↑ 并行派发 ({selected_cnt})")
    } else {
        "↑ 启动".to_string()
    };

    let launch_placeholder = if is_commander_mode {
        "输入总目标，总控将自动拆单、开隔离窗口并审核战报…"
    } else if selected_cnt > 1 {
        "输入并行任务，将同时派发至选中代理…"
    } else {
        "输入指令…"
    };

    let cur_perm = state.launch_permission;
    let hub_perm_picker = row()
        .key("hub-perm-picker")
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
            tx.popup_menu(menu, "hub-perm-picker", |st: &mut State, picked, _tx| {
                if let Some(id) = picked {
                    st.launch_permission = match id {
                        "ask" => PermissionPolicy::Ask,
                        "ro" => PermissionPolicy::ReadOnly,
                        _ => PermissionPolicy::Auto,
                    };
                }
            });
        })
        .child(
            text(cur_perm.label())
                .font(ty::label())
                .color(if cur_perm == PermissionPolicy::ReadOnly { c.accent } else { c.ink_faint }),
        )
        .child(text("∨").font(ty::micro()).color(c.ink_faint));

    let launch_host_display = state
        .hosts
        .iter()
        .find(|h| h.id == state.launch_host)
        .map(|h| h.display_name.clone())
        .unwrap_or_else(|| state.launch_host.clone());
    let host_choices: Vec<(String, String, bool)> = {
        let (on, off) = state.sorted_hosts();
        on.into_iter()
            .chain(off)
            .map(|h| (h.id.clone(), h.display_name.clone(), h.online))
            .collect()
    };
    let host_picker = row()
        .key("hub-host-picker")
        .h(26.0)
        .px(9.0)
        .gap(6.0)
        .center_y()
        .radius(radius::CONTROL)
        .fill(c.well.alpha(0.65))
        .border(0.75, c.edge)
        .hover(c.hover)
        .cursor(Cursor::Pointer)
        .help("点击切换目标主机（自动带入该主机上一个工作目录）")
        .on_press(move |st: &mut State, tx: &mut Tx| {
            let mut menu = PopupMenu::new();
            for (hid, hname, online) in &host_choices {
                let label = if *online {
                    hname.clone()
                } else {
                    format!("{hname} (离线)")
                };
                menu = menu.item(PopupItem::new(hid.clone(), label).checked(st.launch_host == *hid));
            }
            tx.popup_menu(menu, "hub-host-picker", |st: &mut State, picked, _tx| {
                if let Some(hid) = picked {
                    st.launch_host = hid.to_string();
                    let next_cwd = st.default_cwd_for_host(hid);
                    st.launch_cwd = rune::TextEdit::new(&next_cwd);
                }
            });
        })
        .child(glow_dot(5.5, c.ok, true, c))
        .child(text(launch_host_display).font(ty::label_medium()).color(c.ink))
        .child(text("∨").font(ty::mono_small()).color(c.ink_faint));

    let composer_card = c.apply_glass(
        col()
            .key("hub-composer-card")
            .w_full()
            .radius(radius::COMPOSER)
            .fill(c.panel)
            .border(1.0, if c.frosted { c.rim } else { c.edge })
            .box_shadow(c.composer_shadow())
            .focus_ring_for("launch-prompt", 1.0, 0.0, c.ink_faint.alpha(0.55))
            .focus_ring_radius(radius::COMPOSER)
            .child(
                // 顶栏：模式切换（常规并行 | 总控指挥官 | 讨论室）+ 目标主机 + 仓库目录
                row()
                    .w_full()
                    .px(12.0)
                    .py(8.0)
                    .gap(6.0)
                    .center_y()
                    .border_sides([0.0, 0.0, 1.0, 0.0], c.hairline)
                    .child(
                        tab_chip("hub-mode-par", "⊞ 并行", !is_commander_mode, c).on_press(|st: &mut State| {
                            st.launch_mode = HubLaunchMode::Parallel;
                        }),
                    )
                    .child(
                        tab_chip("hub-mode-cmd", "总控指挥官", is_commander_mode, c)
                            .help("一个总窗口发号施令，跨机派发隔离 Worker 全量展示并审核战报（省 Token）")
                            .on_press(|st: &mut State| {
                                st.launch_mode = HubLaunchMode::Commander;
                            }),
                    )
                    .child(
                        ghost_btn("hub-open-room", "讨论室", c)
                            .help("让多个代理在同一个聊天框里自由讨论与查代码举证")
                            .on_press(|st: &mut State| {
                                let cwd = st.launch_cwd.text.trim().to_string();
                                if !cwd.is_empty() && cwd != "~" {
                                    st.room_draft.cwd = rune::TextEdit::new(&cwd);
                                }
                                st.open_room_view(None);
                            }),
                    )
                    .child(el().w(1.0).h(14.0).mx(2.0).fill(c.hairline))
                    .child(host_picker)
                    .child(
                        line_input("launch-cwd", &state.launch_cwd, "工作目录（如 ~/projects/my-app）", true, c, |s| {
                            &mut s.launch_cwd
                        })
                        .w(280.0),
                    )
                    .child(el().grow(1.0).min_w(0.0))
                    .child(
                        ghost_btn("hub-probe-all", "↻", c)
                            .help("刷新全部主机与代理探针")
                            .on_press(|st: &mut State| {
                                st.probe_all_hosts();
                            }),
                    ),
            )
            .child(attachment_strip("hub", AttachTarget::Hub, &state.hub_attachments, c))
            .child(
                // 中区：多行自增长任务输入区
                el().w_full().px(14.0).pt(11.0).pb(6.0).child(composer_input(
                    "launch-prompt",
                    &state.launch_prompt,
                    launch_placeholder,
                    2,
                    5,
                    c,
                    |s| &mut s.launch_prompt,
                    |st| st.launch_from_hub(),
                )),
            )
            .child(
                // 底栏：文件/微信风格截图 + 多选代理药丸 + Worktree 开关 + 现代派发按钮
                row()
                    .w_full()
                    .px(10.0)
                    .pt(4.0)
                    .pb(9.0)
                    .gap(6.0)
                    .center_y()
                    .child(composer_media_tools(
                        "hub",
                        AttachTarget::Hub,
                        state.screenshot_hide_window,
                        c,
                    ))
                    .child(el().w(1.0).h(14.0).fill(c.hairline))
                    .child(agent_chips)
                    .child(wt_toggle)
                    .child(hub_perm_picker)
                    .child(el().grow(1.0).min_w(0.0))
                    .child(
                        send_pill_btn("launch-go", &launch_btn_label, has_prompt, c).on_press(|st: &mut State| {
                            st.launch_from_hub();
                        }),
                    ),
            ),
        18.0,
    );

    let launcher = col()
        .key("hub-launcher")
        .w_full()
        .px(24.0)
        .pt(18.0)
        .pb(10.0)
        .child(composer_card);

    // 2. Fleet 舰队并行会话网格（点击卡片选中高亮、再次点击放弃，多选后一键自动排布并行窗格）
    let visible_convs: Vec<_> = state
        .conversations
        .iter()
        .filter(|cv| filter_host.is_none_or(|fh| cv.host_id == fh))
        .collect();

    let fleet_section = if visible_convs.is_empty() {
        el()
    } else {
        let visible_ids: Vec<String> = visible_convs.iter().map(|cv| cv.id.clone()).collect();
        let selected_valid_ids: Vec<String> = state
            .fleet_selected_convs
            .iter()
            .filter(|id| state.conversations.iter().any(|c| c.id == **id))
            .cloned()
            .collect();
        let sel_count = selected_valid_ids.len();

        let action_bar = if sel_count > 0 {
            let layout_preview = PaneNode::auto_grid_label(sel_count);
            let all_ids_c = visible_ids.clone();
            let all_selected = visible_ids.iter().all(|id| selected_valid_ids.contains(id));
            row()
                .key("fleet-selection-bar")
                .w_full()
                .px(12.0)
                .py(8.0)
                .gap(8.0)
                .center_y()
                .radius(radius::ROW)
                .fill(c.panel)
                .border(1.0, c.accent.alpha(0.55))
                .box_shadow(c.glow(c.accent, 8.0))
                .child(glow_dot(6.0, c.accent, true, c))
                .child(
                    text(format!("已选 {sel_count} 个会话"))
                        .font(ty::label_medium())
                        .color(c.ink),
                )
                .child(badge(&layout_preview, c.accent, c.panel.alpha(0.85)))
                .child(el().grow(1.0).min_w(0.0))
                .child(if !all_selected && visible_ids.len() > 1 {
                    ghost_btn("fleet-select-all", &format!("全选 ({})", visible_ids.len()), c).on_press(
                        move |st: &mut State| {
                            st.fleet_selected_convs = all_ids_c.clone();
                        },
                    )
                } else {
                    el()
                })
                .child(
                    ghost_btn("fleet-clear-sel", "取消选择", c)
                        .help("放弃全部已选卡片 (Esc)")
                        .on_press(|st: &mut State| {
                            st.clear_fleet_selection();
                        }),
                )
                .child(
                    send_pill_btn(
                        "fleet-open-parallel",
                        &if sel_count == 1 {
                            "打开会话".to_string()
                        } else {
                            format!("⊞ 并行打开 ({sel_count} 窗格)")
                        },
                        true,
                        c,
                    )
                    .help("按选中顺序自动排布并行窗格并进入工作区")
                    .on_press(|st: &mut State| {
                        st.open_fleet_selection_as_panes();
                    }),
                )
        } else {
            let all_ids_open = visible_ids.clone();
            row()
                .key("fleet-selection-hint")
                .w_full()
                .px(12.0)
                .py(6.0)
                .gap(8.0)
                .center_y()
                .radius(radius::ROW)
                .fill(c.well.alpha(0.32))
                .border(0.75, c.hairline)
                .child(
                    text("点击卡片选中高亮（再次点击放弃），多选后自动排布并行窗格")
                        .font(ty::label())
                        .color(c.ink_faint)
                        .truncate()
                        .grow(1.0)
                        .shrink()
                        .min_w(0.0),
                )
                .child(if visible_ids.len() >= 2 {
                    ghost_btn(
                        "fleet-open-all-parallel",
                        &format!("⊞ 全部并行 ({})", visible_ids.len()),
                        c,
                    )
                    .help("直接将当前全部舰队会话自动排布为并行窗格")
                    .on_press(move |st: &mut State| {
                        st.fleet_selected_convs = all_ids_open.clone();
                        st.open_fleet_selection_as_panes();
                    })
                } else {
                    el()
                })
        };

        let mut grid = col().w_full().px(24.0).pb(8.0).gap(10.0).child(action_bar);
        for chunk in visible_convs.chunks(2) {
            let mut r = row().w_full().gap(10.0);
            for conv in chunk {
                let cid_toggle = conv.id.clone();
                let cid_dbl = conv.id.clone();
                let active = conv.status.is_active();
                let sel_order = state.fleet_selection_order(&conv.id);
                let is_selected = sel_order.is_some();

                let st_color = match conv.status {
                    ConvStatus::Running | ConvStatus::Starting => c.accent,
                    ConvStatus::WaitingDecision => c.warn,
                    ConvStatus::Error => c.err,
                    ConvStatus::Done => c.ok,
                    ConvStatus::Idle => c.ink_faint,
                };

                let select_badge = if let Some(ord) = sel_order {
                    el().size(18.0, 18.0)
                        .center()
                        .radius(radius::DOT)
                        .fill(c.panel)
                        .border(1.25, c.accent.alpha(0.85))
                        .box_shadow(c.glow(c.accent, 6.0))
                        .child(text(format!("{ord}")).font(ty::micro()).color(c.accent))
                } else {
                    el()
                };

                let mut card = col()
                    .key(format!("fleet-card-{}", conv.id))
                    .grow(1.0)
                    .shrink()
                    .min_w(0.0)
                    .px(13.0)
                    .py(11.0)
                    .gap(6.0)
                    .radius(radius::ROW)
                    .fill(c.well.alpha(if c.frosted { 0.50 } else { 0.42 }))
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .help(if is_selected {
                        "已选中（再次点击取消 · 双击打开）"
                    } else {
                        "单击选中加入并行排布 · 双击打开"
                    })
                    .border(
                        if is_selected { 1.25 } else { 0.75 },
                        if is_selected {
                            c.accent.alpha(0.88)
                        } else if conv.status == ConvStatus::WaitingDecision {
                            c.warn.alpha(0.6)
                        } else {
                            c.hairline
                        },
                    )
                    .on_press(move |st: &mut State| {
                        st.toggle_fleet_selection(cid_toggle.clone());
                    })
                    .on_double_press(move |st: &mut State| {
                        st.open_conversation(cid_dbl.clone(), false);
                    })
                    .child(
                        row()
                            .w_full()
                            .gap(7.0)
                            .center_y()
                            .child(glow_dot(6.5, st_color, active, c))
                            .child(
                                text(conv.display_title())
                                    .font(ty::body_medium())
                                    .color(c.ink)
                                    .truncate()
                                    .grow(1.0)
                                    .shrink()
                                    .min_w(0.0),
                            )
                            .child(badge(&conv.host_name, c.ink_muted, c.ground))
                            .child(badge(conv.kind.short_badge(), c.ink_muted, c.well))
                            .child(select_badge),
                    )
                    .child(
                        row()
                            .w_full()
                            .gap(8.0)
                            .center_y()
                            .child(
                                text(conv.latest_summary())
                                    .font(ty::label())
                                    .color(if is_selected { c.ink } else { c.ink_muted })
                                    .truncate()
                                    .grow(1.0)
                                    .shrink()
                                    .min_w(0.0),
                            )
                            .child(if !conv.worktree_branch.is_empty() {
                                text(format!("⎇ {}", conv.worktree_branch))
                                    .font(ty::mono_small())
                                    .color(c.accent)
                            } else {
                                text(conv.status.label()).font(ty::micro()).color(st_color)
                            }),
                    );
                if is_selected {
                    card = card.box_shadow(c.glow(c.accent, 11.0));
                }
                r = r.child(card);
            }
            if chunk.len() == 1 {
                r = r.child(el().grow(1.0).shrink().min_w(0.0));
            }
            grid = grid.child(r);
        }

        let running_n = visible_convs.iter().filter(|x| x.status.is_active()).count();
        col()
            .w_full()
            .child(section_head(
                "AGENT FLEET · 并行会话舰队",
                format!("{running_n} 运行中 · {} 总计", visible_convs.len()),
                c,
            ))
            .child(grid)
    };

    // 3. 跨设备 `~/.conch/runs/` 活跃接力区
    let mut active_runs_all = Vec::new();
    for h in &state.hosts {
        if let Some(fh) = filter_host {
            if h.id != fh {
                continue;
            }
        }
        for r in &h.active_runs {
            active_runs_all.push((h.display_name.clone(), r.clone()));
        }
    }

    let runs_block = if active_runs_all.is_empty() {
        el()
    } else {
        let mut runs_section = col().w_full().px(14.0).gap(2.0);
        for (hname, run) in &active_runs_all {
            // 已经附着在本地会话里的 run 不再重复列出，避免同一会话在总览里出现多个「接力」入口
            if state
                .conversations
                .iter()
                .any(|c| c.host_id == run.host_id && c.run_dir.as_deref() == Some(run.run_dir.as_str()))
            {
                continue;
            }
            let run_clone = run.clone();
            let hname_clone = hname.clone();
            let is_wait = run.waiting_approval;
            runs_section = runs_section.child(
                row()
                    .key(format!("run-{}-{}", run.host_id, run.run_id))
                    .w_full()
                    .h(48.0)
                    .px(12.0)
                    .gap(12.0)
                    .center_y()
                    .radius(radius::ROW)
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .on_press(move |st: &mut State| {
                        st.attach_to_active_run(&hname_clone, &run_clone);
                    })
                    .child(glow_dot(7.0, if is_wait { c.warn } else { c.ok }, true, c))
                    .child(
                        col()
                            .grow(1.0)
                            .shrink()
                            .min_w(0.0)
                            .gap(2.0)
                            .child(
                                row()
                                    .gap(7.0)
                                    .center_y()
                                    .child(text(run.display_title()).font(ty::body_medium()).color(c.ink).truncate())
                                    .child(badge(hname, c.ink_muted, c.well))
                                    .child(badge(run.kind.short_badge(), c.accent, c.accent_wash))
                                    .child(if is_wait { badge("等你回答", c.warn, c.warn_wash) } else { el() }),
                            )
                            .child(text(run.cwd.as_str()).font(ty::mono_small()).color(c.ink_faint).truncate()),
                    )
                    .child(badge("接入接力 →", c.accent, c.accent_wash)),
            );
        }
        col()
            .w_full()
            .child(section_head("REMOTE ACTIVE RUNS · 手机/远端可接力", format!("{} 个", active_runs_all.len()), c))
            .child(runs_section)
    };

    // 4. 在线主机紧凑单行列表（仅展示真实可用的代理，消除灰色无效按钮噪音）
    let (online_hosts, offline_hosts) = state.sorted_hosts();
    let render_host_row = |h: &crate::model::HostInfo| -> El {
        let hid = h.id.clone();
        let hid_probe = h.id.clone();
        let avail = h.available_agents();
        let mut agent_row = row().gap(5.0).center_y();
        for kind in &avail {
            let k = *kind;
            let hid_click = hid.clone();
            agent_row = agent_row.child(
                el().key(format!("h-{}-ag-{}", h.id, k.cli_name()))
                    .h(24.0)
                    .px(8.0)
                    .center()
                    .radius(radius::CONTROL)
                    .fill(c.well.alpha(0.6))
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .help(format!("在 {} 打开 {} 会话（{}）", h.display_name, k.display_name(), state.default_cwd_for_host(&h.id)))
                    .on_press(move |st: &mut State, tx: &mut Tx| {
                        st.quick_new_session_for_host_agent(&hid_click, k, tx);
                    })
                    .child(text(k.display_name()).font(ty::label()).color(c.ink_muted)),
            );
        }

        row()
            .key(format!("host-sec-{}", h.id))
            .w_full()
            .h(44.0)
            .gap(8.0)
            .center_y()
            .border_sides([0.0, 0.0, 1.0, 0.0], c.hairline)
            .child(glow_dot(6.0, if h.online { c.ok } else { c.ink_faint }, h.online, c))
            .child(text(h.display_name.as_str()).font(ty::body_medium()).color(c.ink))
            .child(text(h.ssh_hostname.as_str()).font(ty::mono_small()).color(c.ink_faint))
            .child(el().grow(1.0).min_w(0.0))
            .child(if h.probing {
                text("探测中…").font(ty::mono_small()).color(c.accent)
            } else if !avail.is_empty() {
                agent_row
            } else if !h.last_error.is_empty() {
                el().max_w(360.0)
                    .shrink()
                    .min_w(0.0)
                    .clip_soft(0.0)
                    .child(
                        text(h.last_error.as_str())
                            .font(ty::mono_small())
                            .color(c.ink_faint)
                            .truncate(),
                    )
            } else {
                text("暂无代理").font(ty::micro()).color(c.ink_faint)
            })
            .child(
                ghost_btn(format!("probe-{}", h.id), "↻", c)
                    .help("重新探测此主机")
                    .on_press(move |st: &mut State| {
                        if let Some(handle) = st.handle.clone() {
                            runtime::probe_host(handle, hid_probe.clone());
                        }
                    }),
            )
    };

    let mut hosts_col = col().w_full().px(24.0).pb(24.0);
    for h in &online_hosts {
        if filter_host.is_none_or(|fh| h.id == fh) {
            hosts_col = hosts_col.child(render_host_row(h));
        }
    }

    let visible_offline: Vec<_> = offline_hosts
        .into_iter()
        .filter(|h| filter_host.is_none_or(|fh| h.id == fh))
        .collect();
    if !visible_offline.is_empty() {
        let toggle_row = row()
            .key("hub-offline-toggle")
            .w_full()
            .py(12.0)
            .gap(8.0)
            .center_y()
            .cursor(Cursor::Pointer)
            .hover(c.hover)
            .on_press(|st: &mut State| {
                st.show_offline_hosts = !st.show_offline_hosts;
            })
            .child(
                text(if state.show_offline_hosts {
                    format!("▾ 离线 / 超时主机（{} 台）", visible_offline.len())
                } else {
                    format!("▸ 离线 / 超时主机（{} 台已折叠，点击展开）", visible_offline.len())
                })
                .font(ty::label())
                .color(c.ink_faint),
            );
        hosts_col = hosts_col.child(toggle_row);
        if state.show_offline_hosts {
            for h in visible_offline {
                hosts_col = hosts_col.child(render_host_row(h));
            }
        }
    }

    // 活跃总控/讨论室合并为一行极简快捷入口（不再单独铺两层卡片区块）
    let quick_strip = if state.orchestrations.is_empty() && state.rooms.is_empty() {
        el()
    } else {
        let mut strip = row().w_full().px(24.0).pb(8.0).gap(6.0).center_y();
        for o in state.orchestrations.iter().take(3) {
            let oid = o.id.clone();
            strip = strip.child(
                row()
                    .key(format!("hub-qk-orch-{}", o.id))
                    .h(28.0)
                    .px(10.0)
                    .gap(6.0)
                    .center_y()
                    .radius(radius::CONTROL)
                    .fill(c.well.alpha(0.45))
                    .border(0.75, c.hairline)
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .on_press(move |st: &mut State| {
                        st.open_commander_bridge_layout(&oid);
                    })
                    .child(glow_dot(5.5, c.warn, true, c))
                    .child(text(o.title.as_str()).font(ty::label()).color(c.ink).truncate())
                    .child(text(format!("{}W", o.worker_conv_ids.len())).font(ty::micro()).color(c.ink_faint)),
            );
        }
        for r in state.rooms.iter().take(3) {
            let rid = r.id.clone();
            let active = r.status.is_active();
            strip = strip.child(
                row()
                    .key(format!("hub-qk-room-{}", r.id))
                    .h(28.0)
                    .px(10.0)
                    .gap(6.0)
                    .center_y()
                    .radius(radius::CONTROL)
                    .fill(c.well.alpha(0.45))
                    .border(0.75, c.hairline)
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .on_press(move |st: &mut State| {
                        st.open_room_view(Some(rid.clone()));
                    })
                    .child(glow_dot(5.5, if active { c.accent } else { c.ok }, active, c))
                    .child(text(r.topic.as_str()).font(ty::label()).color(c.ink).truncate())
                    .child(text(format!("{}条", r.public_msg_count())).font(ty::micro()).color(c.ink_faint)),
            );
        }
        strip
    };

    let inner_col = col()
        .w_full()
        .max_w(960.0)
        .child(launcher)
        .child(quick_strip)
        .child(fleet_section)
        .child(runs_block)
        .child(section_head(
            "在线主机与代理",
            format!("{} 台在线 / {} 台配置", online_hosts.len(), state.hosts.len()),
            c,
        ))
        .child(hosts_col);

    col()
        .key("hub-page")
        .w_full()
        .h_full()
        .min_h(0.0)
        .items_center()
        .scroll(ScrollSpec { stick_bottom: false })
        .child(inner_col)
}
