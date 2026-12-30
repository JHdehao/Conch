//! 顶层浮层组件（原生右键/下拉上下文菜单 + 上下文窗口与额度池详情弹窗）。

use rune::{
    Color, Cursor, El, PopupEntry, PopupMenu, PopupMenuRequest, ScrollSpec, Tx, col, el, row, text,
};

use crate::model::{AgentKind, format_token_count};
use crate::theme::{Palette, radius, ty};
use crate::ui::{badge, ghost_btn};
use crate::State;

pub(super) fn render_popup_overlay(state: &State, req: &PopupMenuRequest, win_size: (f32, f32), c: &Palette) -> El {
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


pub(super) fn render_context_popover(state: &State, conv_id: &str, win_size: (f32, f32), c: &Palette) -> El {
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
