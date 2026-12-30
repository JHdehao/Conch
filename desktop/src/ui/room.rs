//! 多代理同框自由讨论室 UI（原生 GPU 渲染）：
//! - 新建讨论室向导（支持自由配置跨主机代理成员、角色人设、只读取证锁、调度模式与最大轮次）
//! - 讨论进行中界面：
//!   - 顶部参会成员实时状态胶囊（思考中 / 发言中 / PASS / 累计 Token / 所在主机）
//!   - 单一统一时间线：各代理专属标识色 + 只读查代码活动折叠条 + Markdown 正文 + 会议纪要专卡
//!   - 底部悬浮输入框：点击成员 `@点名` 快捷插入、随时插话打断、`暂停/继续`、`整理纪要`、一键 `⚔ 转交指挥官执行`！

use rune::{Cursor, El, PopupItem, PopupMenu, ScrollSpec, Tx, col, el, row, text};

use crate::model::{format_token_count, humanize_tool_step, summarize_activity_natural};
use crate::room::{DiscussionRoom, ParticipantStatus, RoomMessage, RoomStatus};
use crate::theme::{Palette, radius, ty};
use crate::ui::markdown::render_markdown;
use crate::ui::{badge, composer_input, danger_btn, ghost_btn, glow_dot, line_input, primary_btn, section_head, send_pill_btn};
use crate::State;

pub fn room_view(state: &State, c: &Palette) -> El {
    let active_room = state
        .active_room_id
        .as_deref()
        .and_then(|rid| state.rooms.iter().find(|r| r.id == rid));

    match active_room {
        Some(room) => render_active_room(state, room, c),
        None => render_room_setup(state, c),
    }
}

/// 极简讨论室起手页（零表单、零成员大卡片：唯一居中输入框 + 一行可点选代理药丸，输入议题 Enter 即开聊）。
fn render_room_setup(state: &State, c: &Palette) -> El {
    let draft = &state.room_draft;
    let enabled_cnt = draft.members.iter().filter(|m| m.enabled).count();
    let can_start = enabled_cnt >= 2 && !draft.topic.text.trim().is_empty();

    let host_choices: Vec<(String, String, bool)> = {
        let (on, off) = state.sorted_hosts();
        on.into_iter()
            .chain(off)
            .map(|h| (h.id.clone(), h.display_name.clone(), h.online))
            .collect()
    };
    let multi_host_available = host_choices.iter().filter(|(_, _, on)| *on).count() > 1;

    // 一行紧凑参会代理药丸（单击切换选中，只亮主题色边框光晕；多主机时点右侧 @host 切换运行主机）
    let mut member_pills = row().gap(6.0).center_y();
    for (idx, m) in draft.members.iter().enumerate() {
        let h_display = state
            .hosts
            .iter()
            .find(|h| h.id == m.host_id)
            .map(|h| h.display_name.clone())
            .unwrap_or_else(|| m.host_id.clone());
        let h_choices_c = host_choices.clone();
        let host_btn_key = format!("room-m-host-{idx}");
        let host_anchor = host_btn_key.clone();

        let mut pill = row()
            .key(format!("room-member-{idx}"))
            .h(28.0)
            .pl(9.0)
            .pr(if m.enabled && multi_host_available { 4.0 } else { 9.0 })
            .gap(5.0)
            .center_y()
            .radius(radius::CONTROL)
            .fill(c.well.alpha(if c.frosted { 0.42 } else { 0.35 }))
            .hover(c.hover)
            .border(
                if m.enabled { 1.25 } else { 0.75 },
                if m.enabled { c.accent.alpha(0.85) } else { c.hairline },
            )
            .child(
                row()
                    .key(format!("room-m-tog-{idx}"))
                    .gap(5.0)
                    .center_y()
                    .cursor(Cursor::Pointer)
                    .help(format!("{} · {}", m.alias, m.persona))
                    .on_press(move |st: &mut State| {
                        if let Some(slot) = st.room_draft.members.get_mut(idx) {
                            slot.enabled = !slot.enabled;
                        }
                    })
                    .child(
                        text(m.kind.display_name())
                            .font(if m.enabled { ty::label_medium() } else { ty::label() })
                            .color(if m.enabled { c.ink } else { c.ink_faint }),
                    ),
            );

        if m.enabled && multi_host_available {
            pill = pill.child(
                row()
                    .key(host_btn_key)
                    .h(20.0)
                    .px(5.0)
                    .gap(2.0)
                    .center_y()
                    .radius(4.0)
                    .hover(c.btn_hover)
                    .cursor(Cursor::Pointer)
                    .help("切换该代理运行主机")
                    .on_press(move |st: &mut State, tx: &mut Tx| {
                        let cur_h = st
                            .room_draft
                            .members
                            .get(idx)
                            .map(|x| x.host_id.clone())
                            .unwrap_or_else(|| "local".into());
                        let mut menu = PopupMenu::new();
                        for (hid, hname, online) in &h_choices_c {
                            let lbl = if *online { hname.clone() } else { format!("{hname} ({})", crate::i18n::tr("离线", "offline")) };
                            menu = menu.item(PopupItem::new(hid.clone(), lbl).checked(cur_h == *hid));
                        }
                        tx.popup_menu(menu, host_anchor.clone(), move |st: &mut State, picked, _tx| {
                            if let (Some(hid), Some(slot)) = (picked, st.room_draft.members.get_mut(idx)) {
                                slot.host_id = hid.to_string();
                            }
                        });
                    })
                    .child(text(format!("@{h_display}")).font(ty::micro()).color(c.ink_faint)),
            );
        }

        if m.enabled {
            pill = pill.box_shadow(c.glow(c.accent, 7.0));
        }
        member_pills = member_pills.child(pill);
    }

    let preset_names: Vec<String> = state.team_presets.iter().map(|p| p.name.clone()).collect();
    let active_preset = state.active_preset_name.clone();
    let preset_picker = row()
        .key("room-preset-picker")
        .h(26.0)
        .px(8.0)
        .gap(4.0)
        .center_y()
        .radius(radius::CONTROL)
        .hover(c.hover)
        .cursor(Cursor::Pointer)
        .help("切换或保存编队预设")
        .on_press(move |_st: &mut State, tx: &mut Tx| {
            let mut menu = PopupMenu::new();
            for name in &preset_names {
                menu = menu.item(PopupItem::new(name.clone(), name.clone()).checked(*name == active_preset));
            }
            menu = menu
                .separator()
                .item(PopupItem::new("__save_preset__", "+ 保存当前编队为预设"));
            tx.popup_menu(menu, "room-preset-picker", |st: &mut State, picked, _tx| {
                let Some(id) = picked else { return };
                if id == "__save_preset__" {
                    st.save_current_room_preset();
                } else {
                    st.apply_team_preset(id);
                }
            });
        })
        .child(text(state.active_preset_name.as_str()).font(ty::label()).color(c.ink_muted))
        .child(text("∨").font(ty::micro()).color(c.ink_faint));

    let cur_mode = draft.mode;
    let cur_ro = draft.read_only_guard;
    let cur_turns = draft.max_turns;
    let opts_picker = row()
        .key("room-opts-picker")
        .h(26.0)
        .px(8.0)
        .gap(4.0)
        .center_y()
        .radius(radius::CONTROL)
        .hover(c.hover)
        .cursor(Cursor::Pointer)
        .help("调度模式与讨论约束")
        .on_press(move |_st: &mut State, tx: &mut Tx| {
            let menu = PopupMenu::new()
                .item(PopupItem::new("mode_free", "自由讨论 · PASS 散会").checked(cur_mode == crate::room::RoomScheduleMode::FreePass))
                .item(PopupItem::new("mode_mention", "@点名响应").checked(cur_mode == crate::room::RoomScheduleMode::MentionOnly))
                .item(PopupItem::new("mode_rr", "结构化轮辩").checked(cur_mode == crate::room::RoomScheduleMode::RoundRobin))
                .separator()
                .item(PopupItem::new("toggle_ro", "Read-Only 只读取证").checked(cur_ro))
                .item(PopupItem::new("turns_cycle", format!("轮次上限：{cur_turns} 条（点击切换）")));
            tx.popup_menu(menu, "room-opts-picker", |st: &mut State, picked, _tx| {
                match picked {
                    Some("mode_free") => st.room_draft.mode = crate::room::RoomScheduleMode::FreePass,
                    Some("mode_mention") => st.room_draft.mode = crate::room::RoomScheduleMode::MentionOnly,
                    Some("mode_rr") => st.room_draft.mode = crate::room::RoomScheduleMode::RoundRobin,
                    Some("toggle_ro") => st.room_draft.read_only_guard = !st.room_draft.read_only_guard,
                    Some("turns_cycle") => {
                        st.room_draft.max_turns = match st.room_draft.max_turns {
                            0..=8 => 12,
                            9..=12 => 16,
                            13..=16 => 24,
                            _ => 8,
                        };
                    }
                    _ => {}
                }
            });
        })
        .child(text(cur_mode.label()).font(ty::label()).color(c.ink_faint))
        .child(text("∨").font(ty::micro()).color(c.ink_faint));

    let composer_card = c.apply_glass(
        col()
            .key("room-setup-card")
            .w_full()
            .max_w(820.0)
            .radius(radius::COMPOSER)
            .fill(c.panel)
            .border(1.0, if c.frosted { c.rim } else { c.edge })
            .box_shadow(c.composer_shadow())
            .focus_ring_for("room-draft-topic", 1.5, 0.0, c.accent.alpha(0.65))
            .focus_ring_radius(radius::COMPOSER)
            .child(
                row()
                    .w_full()
                    .px(12.0)
                    .py(8.0)
                    .gap(6.0)
                    .center_y()
                    .border_sides([0.0, 0.0, 1.0, 0.0], c.hairline)
                    .child(preset_picker)
                    .child(el().w(1.0).h(14.0).fill(c.hairline))
                    .child(opts_picker)
                    .child(el().w(1.0).h(14.0).fill(c.hairline))
                    .child(
                        line_input(
                            "room-draft-cwd",
                            &draft.cwd,
                            "工作目录",
                            true,
                            c,
                            |s| &mut s.room_draft.cwd,
                        )
                        .grow(1.0)
                        .shrink()
                        .min_w(0.0),
                    ),
            )
            .child(
                el().w_full().px(14.0).pt(12.0).pb(6.0).child(composer_input(
                    "room-draft-topic",
                    &draft.topic,
                    crate::i18n::tr("输入讨论议题，Enter 开始多代理同框讨论…", "Enter topic and press Enter to start discussion…"),
                    2,
                    5,
                    c,
                    |s| &mut s.room_draft.topic,
                    |st| {
                        st.launch_discussion_room();
                    },
                )),
            )
            .child(
                row()
                    .w_full()
                    .px(10.0)
                    .pt(4.0)
                    .pb(9.0)
                    .gap(8.0)
                    .center_y()
                    .child(member_pills)
                    .child(el().grow(1.0).min_w(0.0))
                    .child(
                        send_pill_btn(
                            "room-launch-btn",
                            &format!("{} ({enabled_cnt})", crate::i18n::tr("↑ 开始", "↑ Start")),
                            can_start,
                            c,
                        )
                        .on_press(|st: &mut State| {
                            st.launch_discussion_room();
                        }),
                    ),
            ),
        18.0,
    );

    let history_rooms = if state.rooms.is_empty() {
        el()
    } else {
        let mut list = col().w_full().max_w(820.0);
        for r in &state.rooms {
            let rid = r.id.clone();
            let active = r.status.is_active();
            list = list.child(
                row()
                    .key(format!("room-hist-{}", r.id))
                    .w_full()
                    .h(40.0)
                    .px(10.0)
                    .gap(10.0)
                    .center_y()
                    .border_sides([0.0, 0.0, 1.0, 0.0], c.hairline)
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .on_press(move |st: &mut State| {
                        st.open_room_view(Some(rid.clone()));
                    })
                    .child(glow_dot(6.0, if active { c.accent } else { c.ok }, active, c))
                    .child(text(r.topic.as_str()).font(ty::label_medium()).color(c.ink).truncate().grow(1.0).shrink().min_w(0.0))
                    .child(
                        text(format!("{} {} · {} {} · {}", r.participants.len(), crate::i18n::tr("代理", "agents"), r.public_msg_count(), crate::i18n::tr("条", "msgs"), r.status.label()))
                            .font(ty::micro())
                            .color(c.ink_faint),
                    ),
            );
        }
        col()
            .w_full()
            .items_center()
            .pt(18.0)
            .child(el().w_full().max_w(820.0).child(section_head("RECENT ROOMS", format!("{} {}", state.rooms.len(), crate::i18n::tr("场", "rooms")), c)))
            .child(list)
    };

    col()
        .key("room-setup-page")
        .w_full()
        .h_full()
        .min_h(0.0)
        .px(24.0)
        .pt(36.0)
        .pb(20.0)
        .items_center()
        .scroll(ScrollSpec { stick_bottom: false })
        .child(composer_card)
        .child(history_rooms)
}

/// 讨论室进行中/回看主界面（单聊天框多代理自由讨论 + 顶部成员状态条 + 底部插话与转交指挥官）。
fn render_active_room(_state: &State, room: &DiscussionRoom, c: &Palette) -> El {
    let rid = room.id.clone();

    // 1. 顶部议题与参会成员实时状态条
    let mut members_bar = row().w_full().gap(6.0).center_y();
    for p in &room.participants {
        let is_busy = matches!(p.status, ParticipantStatus::Thinking | ParticipantStatus::Speaking);
        let dot_color = match p.status {
            ParticipantStatus::Thinking | ParticipantStatus::Speaking => c.accent,
            ParticipantStatus::Passed => c.ok,
            ParticipantStatus::Error => c.err,
            ParticipantStatus::Idle => c.ink_faint,
        };
        let rid_m = rid.clone();
        let short_name = p.alias.split('·').next().unwrap_or(&p.alias).to_string();
        members_bar = members_bar.child(
            row()
                .key(format!("room-chip-{}", p.id))
                .h(26.0)
                .px(9.0)
                .gap(5.0)
                .center_y()
                .radius(radius::PILL)
                .fill(c.well.alpha(0.55))
                .border(if is_busy { 1.0 } else { 0.75 }, if is_busy { c.accent.alpha(0.75) } else { c.hairline })
                .hover(c.hover)
                .cursor(Cursor::Pointer)
                .help(format!(
                    "{} ({} @ {}) · {} · 累计 {} tok（点击向输入框插入 @点名）",
                    p.alias,
                    p.kind.display_name(),
                    p.host_name,
                    p.status.label(),
                    format_token_count(p.tokens_used)
                ))
                .on_press(move |st: &mut State, tx: &mut Tx| {
                    if let Some(r) = st.rooms.iter_mut().find(|x| x.id == rid_m) {
                        r.input.insert(&format!("@{short_name} "));
                    }
                    tx.focus(format!("room-input-{rid_m}"), false);
                })
                .child(glow_dot(5.5, dot_color, is_busy, c))
                .child(text(p.alias.as_str()).font(ty::label_medium()).color(c.ink))
                .child(text(format!("@{}", p.host_name)).font(ty::micro()).color(c.ink_faint))
                .child(text(p.status.label()).font(ty::micro()).color(dot_color)),
        );
    }

    let rid_pause = rid.clone();
    let rid_sum = rid.clone();
    let rid_handoff = rid.clone();
    let rid_mode = rid.clone();

    let header = col()
        .w_full()
        .px(18.0)
        .py(10.0)
        .gap(8.0)
        .border_sides([0.0, 0.0, 1.0, 0.0], c.hairline)
        .fill(c.panel.alpha(if c.frosted { 0.55 } else { 0.85 }))
        .child(
            row()
                .w_full()
                .gap(8.0)
                .center_y()
                .child(glow_dot(
                    7.0,
                    if room.status.is_active() { c.accent } else { c.ok },
                    room.status.is_active(),
                    c,
                ))
                .child(
                    text(room.topic.as_str())
                        .font(ty::heading())
                        .color(c.ink)
                        .truncate()
                        .grow(1.0)
                        .shrink()
                        .min_w(0.0),
                )
                .child(badge(
                    &format!("{} · {}/{}", room.status.label(), room.agent_turns_used, room.max_turns),
                    if room.status.is_active() { c.accent } else { c.ink_muted },
                    if room.status.is_active() { c.accent_wash } else { c.well },
                ))
                .child(
                    ghost_btn("room-mode-switch", room.mode.label(), c)
                        .help("切换调度模式")
                        .on_press(move |st: &mut State| {
                            if let Some(r) = st.rooms.iter_mut().find(|x| x.id == rid_mode) {
                                r.mode = r.mode.next();
                            }
                        }),
                )
                .child(
                    ghost_btn(
                        "room-pause-btn",
                        if room.status == RoomStatus::Running { crate::i18n::tr("暂停", "Pause") } else { crate::i18n::tr("继续", "Resume") },
                        c,
                    )
                    .on_press(move |st: &mut State| {
                        st.toggle_room_pause(&rid_pause);
                    }),
                )
                .child(if room.status != RoomStatus::Summarizing {
                    ghost_btn("room-sum-btn", crate::i18n::tr("散会纪要", "Summarize"), c)
                        .help("立即停止讨论并由中立书记员整理结构化纪要")
                        .on_press(move |st: &mut State| {
                            st.finish_and_summarize_room(&rid_sum);
                        })
                } else {
                    el()
                })
                .child(if room.status != RoomStatus::Summarizing {
                    primary_btn("room-handoff-cmd", crate::i18n::tr("转交指挥官", "Hand off"), c)
                        .help("一键将本场讨论共识与纪要交给总控指挥官拆单编码")
                        .on_press(move |st: &mut State| {
                            st.handoff_room_to_commander(&rid_handoff);
                        })
                } else {
                    badge(crate::i18n::tr("总结中…", "Summarizing…"), c.needs_you, c.needs_you_wash)
                })
                .child(
                    ghost_btn("room-new-btn", crate::i18n::tr("+ 新讨论", "+ New"), c).on_press(|st: &mut State| {
                        st.open_room_view(None);
                    }),
                ),
        )
        .child(members_bar);

    // 2. 统一消息时间流
    let mut feed = col().w_full().max_w(880.0).gap(12.0).py(16.0);
    for (idx, msg) in room.messages.iter().enumerate() {
        feed = feed.child(render_room_message(&rid, idx, msg, room, c));
    }
    if !room.end_reason.is_empty() && room.status == RoomStatus::Finished && room.proposed_actions.is_empty() {
        let rid_h2 = rid.clone();
        feed = feed.child(
            row()
                .w_full()
                .px(14.0)
                .py(10.0)
                .gap(10.0)
                .center_y()
                .radius(radius::ROW)
                .fill(c.well.alpha(0.45))
                .border(1.0, c.hairline)
                .child(text(format!("{}: {}", crate::i18n::tr("讨论已收尾", "Closed"), room.end_reason)).font(ty::label()).color(c.ink_muted).grow(1.0))
                .child(
                    primary_btn("room-end-handoff", crate::i18n::tr("转交总控指挥官落地执行", "Hand off to Commander"), c).on_press(move |st: &mut State| {
                        st.handoff_room_to_commander(&rid_h2);
                    }),
                ),
        );
    }

    let scroll_feed = col()
        .key(format!("room-feed-{}", room.id))
        .w_full()
        .grow(1.0)
        .shrink()
        .min_h(0.0)
        .px(20.0)
        .items_center()
        .scroll(ScrollSpec { stick_bottom: true })
        .child(feed);

    // 3. 底部悬浮插话输入框
    let has_text = !room.input.text.trim().is_empty();
    let rid_send = rid.clone();
    let rid_sub = rid.clone();
    let rid_ed = rid.clone();
    let rid_stop = rid.clone();

    let composer = col()
        .w_full()
        .px(20.0)
        .pb(14.0)
        .pt(6.0)
        .items_center()
        .child(
            c.apply_glass(
                col()
                    .w_full()
                    .max_w(880.0)
                    .radius(radius::COMPOSER)
                    .fill(c.panel)
                    .border(1.0, if c.frosted { c.rim } else { c.edge })
                    .box_shadow(c.composer_shadow())
                    .child(
                        el().w_full().px(14.0).pt(10.0).pb(4.0).child(
                            rune::text_input(&room.input, ty::body())
                                .key(format!("room-input-{rid}"))
                                .placeholder(crate::i18n::tr("插话引导方向，或点击上方成员 @点名 提问…", "Steer the room or click a member to @mention…"), c.ink_faint)
                                .color(c.ink)
                                .caret(c.accent, c.accent_wash)
                                .w_full()
                                .on_edit(move |st: &mut State| {
                                    if let Some(r) = st.rooms.iter_mut().find(|x| x.id == rid_ed) {
                                        &mut r.input
                                    } else {
                                        &mut st.pane_input_fallback
                                    }
                                })
                                .on_submit(move |st: &mut State, _tx| {
                                    st.send_room_user_message(&rid_sub);
                                }),
                        ),
                    )
                    .child(
                        row()
                            .w_full()
                            .px(12.0)
                            .pb(8.0)
                            .pt(4.0)
                            .gap(8.0)
                            .center_y()
                            .child(
                                text(if room.read_only_guard {
                                    crate::i18n::tr("只读取证保护已开启 · 增量 --resume 省 Token", "Read-only guard on · incremental --resume")
                                } else {
                                    crate::i18n::tr("增量 --resume 调度", "Incremental --resume")
                                })
                                .font(ty::micro())
                                .color(c.ink_faint)
                                .grow(1.0),
                            )
                            .child(if room.status == RoomStatus::Running {
                                danger_btn("room-stop-inline", crate::i18n::tr("停止", "Stop"), c).on_press(move |st: &mut State| {
                                    st.toggle_room_pause(&rid_stop);
                                })
                            } else {
                                el()
                            })
                            .child(
                                send_pill_btn("room-send-btn", crate::i18n::tr("↑ 插话", "↑ Send"), has_text, c).on_press(move |st: &mut State| {
                                    st.send_room_user_message(&rid_send);
                                }),
                            ),
                    ),
                18.0,
            ),
        );

    col()
        .key(format!("room-active-{}", room.id))
        .w_full()
        .h_full()
        .min_h(0.0)
        .child(header)
        .child(scroll_feed)
        .child(composer)
}

fn render_room_message(room_id: &str, idx: usize, msg: &RoomMessage, room: &DiscussionRoom, c: &Palette) -> El {
    if msg.is_system {
        return row()
            .w_full()
            .justify_center()
            .child(
                el().px(12.0)
                    .py(5.0)
                    .radius(radius::PILL)
                    .fill(c.well.alpha(0.5))
                    .child(text(msg.text.as_str()).font(ty::micro()).color(c.ink_faint)),
            );
    }

    if msg.is_user {
        return row()
            .w_full()
            .justify_end()
            .child(
                col()
                    .max_w_frac(0.82)
                    .shrink()
                    .min_w(0.0)
                    .px(14.0)
                    .py(10.0)
                    .radius(radius::MODAL)
                    .fill(c.accent_wash)
                    .border(1.0, c.accent.alpha(0.45))
                    .child(
                        text(msg.text.as_str())
                            .font(ty::body())
                            .color(c.ink)
                            .w_full()
                            .shrink()
                            .min_w(0.0)
                            .wrap(),
                    ),
            );
    }

    if msg.is_summary {
        let mut box_el = col()
            .w_full()
            .padding(16.0)
            .gap(10.0)
            .radius(radius::MODAL)
            .fill(c.panel)
            .border(1.0, c.accent.alpha(0.45))
            .child(
                row()
                    .gap(8.0)
                    .center_y()
                    .child(badge(crate::i18n::tr("会议纪要", "SUMMARY"), c.ink, c.well))
                    .child(text(crate::i18n::tr("已自动同步至本项目共享共识", "Synced to shared project memory")).font(ty::micro()).color(c.ink_faint)),
            )
            .child(render_markdown(&msg.text, &format!("room-sum-{room_id}-{idx}"), c));

        // 零新增卡片：直接内联展示可勾选行动项，用户勾选想做的条目后一键转交指挥官
        if !room.proposed_actions.is_empty() {
            let checked_cnt = room.proposed_actions.iter().filter(|a| a.checked).count();
            let mut checklist = col()
                .w_full()
                .pt(10.0)
                .gap(6.0)
                .border_sides([1.0, 0.0, 0.0, 0.0], c.hairline)
                .child(
                    text(format!("勾选要交给总控执行的行动项（已选 {checked_cnt}/{}）", room.proposed_actions.len()))
                        .font(ty::label_medium())
                        .color(c.ink_muted),
                );
            for (ai, act) in room.proposed_actions.iter().enumerate() {
                let rid_chk = room_id.to_string();
                checklist = checklist.child(
                    row()
                        .key(format!("room-act-chk-{room_id}-{ai}"))
                        .w_full()
                        .px(8.0)
                        .py(5.0)
                        .gap(8.0)
                        .center_y()
                        .radius(radius::CONTROL)
                        .hover(c.hover)
                        .cursor(Cursor::Pointer)
                        .on_press(move |st: &mut State| {
                            st.toggle_room_action(&rid_chk, ai);
                        })
                        .child(
                            el().size(16.0, 16.0)
                                .center()
                                .radius(4.0)
                                .border(1.0, if act.checked { c.accent.alpha(0.85) } else { c.edge })
                                .child(text(if act.checked { "✓" } else { "" }).font(ty::micro()).color(c.accent)),
                        )
                        .child(
                            text(act.text.as_str())
                                .font(ty::label())
                                .color(if act.checked { c.ink } else { c.ink_faint })
                                .w_full()
                                .shrink()
                                .min_w(0.0)
                                .wrap(),
                        ),
                );
            }
            let rid_go = room_id.to_string();
            checklist = checklist.child(
                row()
                    .w_full()
                    .pt(4.0)
                    .justify_end()
                    .child(
                        primary_btn(
                            format!("room-sum-handoff-{room_id}"),
                            &format!("转交指挥官执行（{checked_cnt} 项）"),
                            c,
                        )
                        .on_press(move |st: &mut State| {
                            st.handoff_room_to_commander(&rid_go);
                        }),
                    ),
            );
            box_el = box_el.child(checklist);
        }
        return box_el;
    }

    let rid_tog = room_id.to_string();
    let act_bar = if !msg.activities.is_empty() {
        let nat = summarize_activity_natural(&msg.activities, msg.streaming);
        let mut block = col().w_full().gap(4.0).child(
            row()
                .key(format!("room-act-{room_id}-{idx}"))
                .h(24.0)
                .px(8.0)
                .gap(6.0)
                .center_y()
                .radius(radius::CONTROL)
                .fill(c.well.alpha(0.45))
                .hover(c.hover)
                .cursor(Cursor::Pointer)
                .on_press(move |st: &mut State| {
                    if let Some(r) = st.rooms.iter_mut().find(|x| x.id == rid_tog) {
                        if let Some(m) = r.messages.get_mut(idx) {
                            m.expanded_activities = !m.expanded_activities;
                        }
                    }
                })
                .child(text(if msg.expanded_activities { "▾" } else { "▸" }).font(ty::micro()).color(c.ink_faint))
                .child(text(format!("取证过程 · {nat}")).font(ty::micro()).color(c.ink_muted).truncate()),
        );
        if msg.expanded_activities {
            let mut detail = col()
                .w_full()
                .px(10.0)
                .py(6.0)
                .gap(4.0)
                .radius(radius::CONTROL)
                .fill(c.well.alpha(0.32));
            for it in &msg.activities {
                match it {
                    crate::model::ChatItem::Tool { name, input, result, .. } => {
                        detail = detail.child(
                            text(format!(
                                "• {} {}",
                                humanize_tool_step(name, input),
                                if result.is_some() { "✓" } else { "…" }
                            ))
                            .font(ty::mono_small())
                            .color(c.ink_muted)
                            .w_full()
                            .shrink()
                            .min_w(0.0)
                            .wrap(),
                        );
                    }
                    crate::model::ChatItem::Thinking { text: t } => {
                        detail = detail.child(
                            text(t.chars().take(280).collect::<String>())
                                .font(ty::micro())
                                .color(c.ink_faint)
                                .w_full()
                                .shrink()
                                .min_w(0.0)
                                .wrap(),
                        );
                    }
                    _ => {}
                }
            }
            block = block.child(detail);
        }
        block
    } else {
        el()
    };

    col()
        .w_full()
        .padding(14.0)
        .gap(8.0)
        .radius(radius::MODAL)
        .fill(c.panel.alpha(if c.frosted { 0.70 } else { 0.92 }))
        .border(1.0, if msg.streaming { c.accent.alpha(0.72) } else { c.hairline })
        .child(
            row()
                .w_full()
                .gap(8.0)
                .center_y()
                .child(glow_dot(6.5, if msg.streaming { c.accent } else { c.ink_faint }, msg.streaming, c))
                .child(text(msg.speaker_name.as_str()).font(ty::body_medium()).color(c.ink))
                .child(if let Some(k) = msg.speaker_kind {
                    badge(k.short_badge(), c.ink_muted, c.well)
                } else {
                    el()
                })
                .child(if !msg.host_name.is_empty() {
                    badge(&format!("@{}", msg.host_name), c.ink_faint, c.well)
                } else {
                    el()
                })
                .child(el().grow(1.0))
                .child(if msg.streaming {
                    text(crate::i18n::tr("发言中…", "Speaking…")).font(ty::micro()).color(c.accent)
                } else {
                    el()
                }),
        )
        .child(act_bar)
        .child(render_markdown(&msg.text, &format!("room-msg-{room_id}-{idx}"), c))
}
