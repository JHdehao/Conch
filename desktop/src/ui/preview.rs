//! 全屏富媒体预览浮层（图片 / 音视频 / 3D 模型 / PDF 与 Office 文档 / 文本）及聊天内媒体卡片。
use rune::{
    Color, Cursor, Drag, El, Phase, PlayerState, ScrollSpec, SurfaceFit, Tx, WheelEvent, col, el, row, text,
};
use crate::preview::{
    DocView, ImageView, MediaView, ModelView, PreviewBody, PreviewKind, PreviewState, change_page, file_display_name,
    open_as, open_external, toggle_media, toggle_mute, zoom_image,
};
use crate::theme::{Palette, radius, ty};
use crate::ui::badge;
use crate::State;

pub fn render_overlay(state: &State, win_size: (f32, f32), c: &Palette) -> El {
    let Some(pv) = state.preview.as_ref() else { return el() };
    let (win_w, win_h) = (win_size.0.max(420.0), win_size.1.max(320.0));
    let body_w = (win_w - 28.0).max(320.0);
    let body_h = (win_h - 28.0 - 46.0 - 8.0).max(200.0);
    let path_ext = pv.path.clone();
    let header = row()
        .key(format!("pv-head-{}", pv.token))
        .w_full()
        .h(46.0)
        .gap(8.0)
        .center_y()
        .child(badge(pv.kind.label(), c.accent, c.accent_wash))
        .child(
            text(pv.name.clone())
                .font(ty::body_medium())
                .color(c.ink)
                .truncate()
                .grow(1.0)
                .shrink()
                .min_w(0.0),
        )
        .child(
            header_btn(format!("pv-ext-{}", pv.token), "用系统程序打开", c)
                .on_press(move |_st: &mut State| open_external(&path_ext)),
        )
        .child(
            header_btn(format!("pv-close-{}", pv.token), "关闭 Esc", c)
                .on_press(|st: &mut State| {
                    st.preview = None;
                }),
        );
    let body = render_body(pv, body_w, body_h, c);
    col()
        .key(format!("pv-overlay-{}", pv.token))
        .absolute(0.0, 0.0)
        .w_full()
        .h_full()
        .fill(Color::srgba_u8(8, 10, 14, 238))
        .on_press(|st: &mut State| {
            st.preview = None;
        })
        .on_wheel(|_st: &mut State, _ev: WheelEvent, _tx: &mut Tx| true)
        .child(
            col()
                .w_full()
                .h_full()
                .px(14.0)
                .py(12.0)
                .gap(8.0)
                .child(header)
                .child(body),
        )
}

fn render_body(pv: &PreviewState, body_w: f32, body_h: f32, c: &Palette) -> El {
    match &pv.body {
        PreviewBody::Loading => centered_message("正在加载…", c.ink_muted, c),
        PreviewBody::Failed(err) => centered_message(&format!("无法预览：{err}"), c.err, c),
        PreviewBody::Image(iv) => render_image(iv, body_w, body_h, c),
        PreviewBody::Media(mv) => render_media(pv, mv, body_w, body_h, c),
        PreviewBody::Model(m) => render_model(m, body_w, body_h, c),
        PreviewBody::Document(doc) => render_doc(doc, body_w, body_h, c),
        PreviewBody::Text(t) => render_text(t, c),
        PreviewBody::Html => centered_message("网页文件：点击右上角「用系统程序打开」在浏览器中查看", c.ink_muted, c),
        PreviewBody::Unsupported => {
            centered_message("暂不支持内嵌预览此类型文件，可点击右上角用系统程序打开", c.ink_muted, c)
        }
    }
}

fn header_btn(key: String, label: &str, c: &Palette) -> El {
    el().key(key)
        .h(30.0)
        .px(11.0)
        .center()
        .radius(radius::CONTROL)
        .fill(c.well.alpha(0.6))
        .border(0.75, c.edge)
        .hover(c.hover)
        .cursor(Cursor::Pointer)
        .child(text(label).font(ty::label()).color(c.ink_muted))
}

fn ctrl_btn(key: String, label: &str, c: &Palette) -> El {
    el().key(key)
        .h(30.0)
        .px(12.0)
        .center()
        .radius(radius::CONTROL)
        .fill(c.well.alpha(0.7))
        .border(0.75, c.edge)
        .hover(c.hover)
        .cursor(Cursor::Pointer)
        .child(text(label).font(ty::label()).color(c.ink))
}

fn centered_message(msg: &str, color: Color, _c: &Palette) -> El {
    el().key("pv-msg")
        .w_full()
        .grow(1.0)
        .shrink()
        .min_h(0.0)
        .center()
        .child(text(msg.to_string()).font(ty::body_medium()).color(color))
}

fn render_image(iv: &ImageView, body_w: f32, body_h: f32, c: &Palette) -> El {
    if let Some(err) = iv.image.error() {
        return centered_message(&format!("图片无法解码：{err}"), c.err, c);
    }
    if !iv.image.is_ready() {
        // 即使尚未解码完成，也把 `pixels()` 挂进元素树以订阅 Rune 的 `live::Source`，
        // 与 `preview::poll` 双保险确保解码完成后立即触发重绘，绝不卡死在加载提示。
        return el()
            .key("pv-img-loading")
            .w_full()
            .grow(1.0)
            .shrink()
            .min_h(0.0)
            .center()
            .child(el().absolute(0.0, 0.0).size(1.0, 1.0).pixels_fit(iv.image.pixels(), SurfaceFit::Fit))
            .child(text("正在解码图片…").font(ty::body_medium()).color(c.ink_muted));
    }
    let dims = iv
        .image
        .intrinsic_size()
        .map(|s| (s[0], s[1]))
        .or_else(|| iv.image.size().map(|s| (s[0] as f32, s[1] as f32)))
        .unwrap_or((1.0, 1.0));
    let (iw, ih) = (dims.0.max(1.0), dims.1.max(1.0));
    let vp_h = (body_h - 22.0).max(120.0);
    let base = (body_w / iw).min(vp_h / ih).min(6.0).max(0.001);
    let disp_w = (iw * base * iv.zoom).max(16.0);
    let disp_h = (ih * base * iv.zoom).max(16.0);
    let x = (body_w - disp_w) * 0.5 + iv.pan[0];
    let y = (vp_h - disp_h) * 0.5 + iv.pan[1];
    let hint = format!(
        "{}×{} · {:.0}% · 滚轮缩放 / 拖动平移 / 0 重置",
        iw.round() as u32,
        ih.round() as u32,
        iv.zoom * 100.0
    );
    let vp = el()
        .key("pv-img-vp")
        .w_full()
        .grow(1.0)
        .shrink()
        .min_w(0.0)
        .min_h(0.0)
        .radius(radius::CONTROL)
        .fill(Color::srgba_u8(3, 5, 8, 210))
        .clip_soft(0.0)
        .cursor(Cursor::Grab)
        .on_wheel(|st: &mut State, ev: WheelEvent, tx: &mut Tx| {
            if ev.dy.abs() < 0.001 {
                return false;
            }
            zoom_image(st, (-ev.dy * 0.0015).exp());
            tx.instant();
            true
        })
        .on_drag(|st: &mut State, d: &mut Drag, tx: &mut Tx| {
            if matches!(&d.phase, Phase::Up) {
                // 未发生拖动的单击（点在图片或周围空白都一样）即关闭预览
                if d.dx.abs() < 3.0 && d.dy.abs() < 3.0 {
                    st.preview = None;
                    tx.instant();
                }
                return;
            }
            let Some(pv) = st.preview.as_mut() else { return };
            let PreviewBody::Image(iv) = &mut pv.body else { return };
            match d.phase {
                Phase::Down => {
                    d.data_rect = [iv.pan[0], iv.pan[1], 0.0, 0.0];
                }
                Phase::Move => {
                    iv.pan = [d.data_rect[0] + d.dx, d.data_rect[1] + d.dy];
                    tx.instant();
                }
                Phase::Up => {}
            }
        })
        .child(
            el().absolute(x, y)
                .size(disp_w, disp_h)
                .pixels_fit(iv.image.pixels(), SurfaceFit::Fill),
        );
    col()
        .w_full()
        .grow(1.0)
        .shrink()
        .min_h(0.0)
        .gap(6.0)
        .child(vp)
        .child(text(hint).font(ty::micro()).color(c.ink_faint))
}

fn fmt_time(sec: f64) -> String {
    let s = sec.max(0.0);
    let m = (s / 60.0).floor() as u64;
    let r = (s % 60.0).floor() as u64;
    if m >= 60 {
        format!("{}:{:02}:{:02}", m / 60, m % 60, r)
    } else {
        format!("{m:02}:{r:02}")
    }
}

fn state_hint(mv: &MediaView) -> (String, Color) {
    match mv.player.state() {
        PlayerState::Loading => ("正在加载媒体…".to_string(), Color::srgba_u8(150, 160, 175, 255)),
        PlayerState::Failed(e) => (format!("播放失败：{e}"), Color::srgba_u8(240, 110, 110, 255)),
        PlayerState::Ended => ("播放结束 · 空格重播".to_string(), Color::srgba_u8(150, 160, 175, 255)),
        PlayerState::Playing => (
            "播放中 · 空格暂停 · ←/→ 快退/快进 5 秒 · M 静音".to_string(),
            Color::srgba_u8(150, 160, 175, 255),
        ),
        PlayerState::Ready => (
            "已暂停 · 空格播放 · ←/→ 快退/快进 5 秒 · M 静音".to_string(),
            Color::srgba_u8(150, 160, 175, 255),
        ),
        _ => (String::new(), Color::srgba_u8(150, 160, 175, 255)),
    }
}

fn render_media(pv: &PreviewState, mv: &MediaView, body_w: f32, body_h: f32, _c: &Palette, ) -> El {
    let mut root = col()
        .w_full()
        .grow(1.0)
        .shrink()
        .min_h(0.0)
        .center()
        .gap(12.0);
    if !mv.is_audio {
        let (nw, nh) = mv.player.natural_size().unwrap_or((16, 9));
        let max_w = (body_w - 24.0).max(200.0);
        let max_h = (body_h - 130.0).max(160.0);
        let s = (max_w / nw.max(1) as f32).min(max_h / nh.max(1) as f32).max(0.01);
        let vw = (nw as f32 * s).round().max(120.0);
        let vh = (nh as f32 * s).round().max(80.0);
        root = root.child(
            el().key("pv-video")
                .size(vw, vh)
                .radius(radius::CONTROL)
                .clip_soft(0.0)
                .fill(Color::BLACK)
                .border(0.75, _c.edge)
                .cursor(Cursor::Pointer)
                .help("点击播放 / 暂停")
                .on_press(|st: &mut State| toggle_media(st))
                .video(&mv.player, SurfaceFit::Fill),
        );
    } else {
        root = root.child(
            col()
                .gap(6.0)
                .center()
                .child(
                    el().size(84.0, 84.0)
                        .radius(radius::MODAL)
                        .fill(_c.accent_wash)
                        .border(1.0, _c.edge)
                        .center()
                        .child(text("♪").font(ty::heading()).color(_c.accent)),
                )
                .child(text(pv.name.clone()).font(ty::body_medium()).color(_c.ink)),
        );
    }
    let dur = mv.player.duration().filter(|d| *d > 0.0).unwrap_or(0.0);
    let shown = mv.scrub_target.unwrap_or_else(|| mv.player.time()).clamp(0.0, dur.max(0.0));
    let playing = mv.player.is_playing();
    let play_label = if playing { "⏸ 暂停" } else { "▶ 播放" };
    let mute_label = if mv.player.muted() { "🔇 静音" } else { "🔊 有声" };
    let bar_w = (body_w - 340.0).clamp(120.0, 640.0);
    root = root.child(
        row()
            .gap(8.0)
            .center_y()
            .child(ctrl_btn("pv-play".into(), play_label, _c).on_press(|st: &mut State| toggle_media(st)))
            .child(
                text(format!("{} / {}", fmt_time(shown), fmt_time(dur)))
                    .font(ty::micro())
                    .color(_c.ink_muted),
            )
            .child(scrub_bar(pv.token, mv, bar_w, _c))
            .child(ctrl_btn("pv-mute".into(), mute_label, _c).on_press(|st: &mut State| toggle_mute(st))),
    );
    let (hint, color) = state_hint(mv);
    if !hint.is_empty() {
        root = root.child(text(hint).font(ty::micro()).color(color));
    }
    root
}

fn scrub_bar(token: u64, mv: &MediaView, width: f32, c: &Palette) -> El {
    let duration = mv.player.duration().filter(|d| *d > 0.0).unwrap_or(0.0);
    let shown = mv.scrub_target.unwrap_or_else(|| mv.player.time()).clamp(0.0, duration.max(0.0));
    let progress = if duration > 0.0 {
        (shown / duration).clamp(0.0, 1.0) as f32
    } else {
        0.0
    };
    let knob = 12.0_f32;
    let track_h = 4.0_f32;
    let h = 20.0_f32;
    let travel = (width - knob).max(1.0);
    el().key(format!("pv-scrub-{token}"))
        .size(width, h)
        .cursor(Cursor::Pointer)
        .on_drag(move |st: &mut State, d: &mut Drag, tx: &mut Tx| {
            let Some(pv) = st.preview.as_mut() else { return };
            let PreviewBody::Media(mv) = &mut pv.body else { return };
            let Some(dur) = mv.player.duration().filter(|d| *d > 0.0) else { return };
            let target = ((d.x / width).clamp(0.0, 1.0) as f64) * dur;
            match d.phase {
                Phase::Down => {
                    mv.scrub_target = Some(target);
                    mv.player.seek_fast(target);
                    tx.instant();
                }
                Phase::Move => {
                    mv.scrub_target = Some(target);
                    mv.player.seek_fast(target);
                    tx.instant();
                }
                Phase::Up => {
                    mv.scrub_target = None;
                    if !d.cancelled() {
                        mv.player.seek(target);
                    }
                    tx.instant();
                }
            }
        })
        .child(
            el().absolute(0.0, (h - track_h) * 0.5)
                .size(width, track_h)
                .radius(track_h * 0.5)
                .fill(c.well.alpha(0.9)),
        )
        .child(
            el().absolute(0.0, (h - track_h) * 0.5)
                .size((progress * width).max(0.0), track_h)
                .radius(track_h * 0.5)
                .fill(c.accent),
        )
        .child(
            el().absolute(progress * travel, (h - knob) * 0.5)
                .size(knob, knob)
                .radius(knob * 0.5)
                .fill(c.accent),
        )
}

fn render_model(m: &ModelView, body_w: f32, body_h: f32, c: &Palette) -> El {
    let avail_w = (body_w - 8.0).max(120.0);
    let avail_h = (body_h - 50.0).max(120.0);
    let aspect = ModelView::WIDTH as f32 / ModelView::HEIGHT as f32;
    let w = (avail_h * aspect).min(avail_w);
    let h = w / aspect;
    let mut stage = el().key("pv-3d")
        .size(w, h)
        .radius(radius::CONTROL)
        .clip_soft(0.0)
        .border(1.0, c.edge)
        .fill(Color::srgba_u8(18, 20, 26, 255))
        .cursor(Cursor::Grab)
        .on_drag(|st: &mut State, d: &mut Drag, tx: &mut Tx| {
            let Some(pv) = st.preview.as_mut() else { return };
            let PreviewBody::Model(m) = &mut pv.body else { return };
            match d.phase {
                Phase::Down => {
                    d.data_rect = [m.camera.yaw, m.camera.pitch, 0.0, 0.0];
                }
                Phase::Move => {
                    let yaw = d.data_rect[0] + d.dx * 0.01;
                    let pitch = (d.data_rect[1] + d.dy * 0.01).clamp(-1.55, 1.55);
                    if (m.camera.yaw - yaw).abs() > 1e-4 || (m.camera.pitch - pitch).abs() > 1e-4 {
                        m.camera.yaw = yaw;
                        m.camera.pitch = pitch;
                        m.render_now();
                        tx.instant();
                    }
                }
                Phase::Up => {}
            }
        })
        .on_wheel(|st: &mut State, ev: WheelEvent, tx: &mut Tx| {
            if ev.dy.abs() < 0.001 {
                return false;
            }
            let Some(pv) = st.preview.as_mut() else { return false };
            let PreviewBody::Model(m) = &mut pv.body else { return false };
            m.camera.zoom((ev.dy * 0.0015).exp());
            m.render_now();
            tx.instant();
            true
        });
    if let Some(px) = &m.pixels {
        stage = stage.child(el().absolute(0.0, 0.0).size(w, h).pixels_fit(px, SurfaceFit::Fit));
    } else {
        stage = stage.child(
            el().absolute(0.0, 0.0).size(w, h).center().child(text("正在渲染 3D…").font(ty::label()).color(c.ink_muted)),
        );
    }
    let stats = format!(
        "{} 顶点 · {} 三角形 · 渲染 {:.0} ms · 拖动旋转 / 滚轮缩放 / R 重置",
        m.vertices, m.triangles, m.render_ms
    );
    let mode_label = format!("模式：{}", m.mode_label());
    let toolbar = row()
        .gap(8.0)
        .center_y()
        .child(ctrl_btn("pv-3d-mode".into(), &mode_label, c).on_press(|st: &mut State| {
            if let Some(pv) = st.preview.as_mut()
                && let PreviewBody::Model(m) = &mut pv.body
            {
                m.cycle_mode();
            }
        }))
        .child(ctrl_btn("pv-3d-reset".into(), "重置视角", c).on_press(|st: &mut State| {
            if let Some(pv) = st.preview.as_mut()
                && let PreviewBody::Model(m) = &mut pv.body
            {
                m.reset_camera();
            }
        }))
        .child(text(stats).font(ty::micro()).color(c.ink_faint));
    col()
        .w_full()
        .grow(1.0)
        .shrink()
        .min_h(0.0)
        .gap(6.0)
        .child(toolbar)
        .child(el().w_full().grow(1.0).shrink().min_h(0.0).center().child(stage))
}

fn render_doc(doc: &DocView, body_w: f32, body_h: f32, c: &Palette) -> El {
    if doc.pages.is_empty() {
        return centered_message(&doc.status, c.ink_muted, c);
    }
    let total = doc.pages.len();
    let cur = doc.page.min(total - 1);
    let nav = row()
        .gap(8.0)
        .center_y()
        .child(ctrl_btn("pv-prev".into(), "‹ 上一页", c).on_press(|st: &mut State| change_page(st, -1)))
        .child(text(format!("第 {} / {} 页", cur + 1, total)).font(ty::label()).color(c.ink_muted))
        .child(ctrl_btn("pv-next".into(), "下一页 ›", c).on_press(|st: &mut State| change_page(st, 1)))
        .child(text("←/→ 翻页").font(ty::micro()).color(c.ink_faint));
    let page_el = match &doc.page_image {
        Some(img) => {
            if let Some(err) = img.error() {
                centered_message(&format!("页面解码失败：{err}"), c.err, c)
            } else if img.is_ready() {
                let img_w = (body_w - 16.0).max(120.0);
                let img_h = (body_h - 52.0).max(120.0);
                el().key("pv-page")
                    .w_full()
                    .grow(1.0)
                    .shrink()
                    .min_h(0.0)
                    .center()
                    .child(
                        el().key("pv-page-img")
                            .size(img_w, img_h)
                            .pixels_fit(img.pixels(), SurfaceFit::Fit),
                    )
            } else {
                el().key("pv-page-loading")
                    .w_full()
                    .grow(1.0)
                    .shrink()
                    .min_h(0.0)
                    .center()
                    .child(el().absolute(0.0, 0.0).size(1.0, 1.0).pixels_fit(img.pixels(), SurfaceFit::Fit))
                    .child(text("正在渲染页面…").font(ty::body_medium()).color(c.ink_muted))
            }
        }
        None => centered_message("正在渲染页面…", c.ink_muted, c),
    };
    col()
        .w_full()
        .grow(1.0)
        .shrink()
        .min_h(0.0)
        .gap(6.0)
        .child(nav)
        .child(page_el)
}

fn render_text(t: &str, c: &Palette) -> El {
    el().key("pv-text-vp")
        .w_full()
        .grow(1.0)
        .shrink()
        .min_w(0.0)
        .min_h(0.0)
        .radius(radius::CONTROL)
        .fill(c.well.alpha(0.45))
        .border(0.75, c.hairline)
        .clip_soft(0.0)
        .scroll(ScrollSpec { stick_bottom: false })
        .child(
            el().w_full().px(14.0).py(14.0).child(
                text(t.to_string())
                    .font(ty::mono_small())
                    .color(c.ink)
                    .w_full()
                    .wrap()
                    .selectable(true),
            ),
        )
}

/// 聊天流内的媒体/文档卡片：图片显示缩略图，其它类型显示图标与文件名，点击打开全屏预览。
pub fn media_card(
    state: &State,
    key: String,
    path: &str,
    kind: PreviewKind,
    label: Option<&str>,
    c: &Palette,
) -> El {
    let path_owned = path.to_string();
    let display = label
        .map(|s| s.to_string())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| file_display_name(path));
    if kind == PreviewKind::Image {
        let img = state
            .image_cache
            .as_ref()
            .map(|cache| cache.file_scaled_with_limits(path, 260.0, 1.0, crate::preview::scaled_image_limits()));
        // 缩略图最多 260×170，按图片原始宽高比等比收敛（不放大原图）；
        // 解码完成前拿不到尺寸，先用满框占位，就绪后按真实比例重算。
        const MAX_W: f32 = 260.0;
        const MAX_H: f32 = 170.0;
        let (w, h) = img
            .as_ref()
            .and_then(|img| img.intrinsic_size())
            .filter(|s| s[0] > 0.0 && s[1] > 0.0)
            .map(|[iw, ih]| {
                let k = (MAX_W / iw).min(MAX_H / ih).min(1.0);
                ((iw * k).round().max(1.0), (ih * k).round().max(1.0))
            })
            .unwrap_or((MAX_W, MAX_H));
        let mut card = el().key(key)
            .w(w)
            .h(h)
            .radius(radius::CONTROL)
            .clip_soft(0.0)
            .fill(Color::srgba_u8(6, 8, 12, 255))
            .border(0.75, c.edge)
            .hover(c.hover)
            .cursor(Cursor::Pointer)
            .help(format!("点击查看大图：{path}"))
            .on_press(move |st: &mut State| open_as(st, &path_owned, Some(PreviewKind::Image)));
        let placeholder = |label_txt: &str, col_color: Color| {
            el().absolute(0.0, 0.0).size(w, h).center().px(10.0).child(
                text(label_txt.to_string())
                    .font(ty::micro())
                    .color(col_color)
                    .truncate(),
            )
        };
        match img {
            Some(img) => {
                // rune 的 ImageCache 是弱引用缓存：必须始终把 `pixels()` 挂进元素树，
                // 让 El 持有的 Pixels 克隆（内部 keeping 强引用缓存状态）在帧间保活。
                // 若只在 is_ready() 时才挂，未就绪时 Image 句柄会随本帧局部变量 drop，
                // 后台解码完成后无法回写状态，卡片将永远停在「图」占位。
                // 未就绪的 Pixels 不绘制任何内容，先叠一层占位字即可。
                card = card.child(el().absolute(0.0, 0.0).size(w, h).pixels_fit(img.pixels(), SurfaceFit::Fit));
                if img.error().is_some() {
                    card = card.child(placeholder(&format!("无法加载 · {display}"), c.err));
                } else if !img.is_ready() {
                    card = card.child(
                        el().absolute(0.0, 0.0).size(w, h).center().child(
                            text(PreviewKind::Image.glyph()).font(ty::body_medium()).color(c.ink_faint),
                        ),
                    );
                }
            }
            None => {
                card = card.child(
                    el().absolute(0.0, 0.0).size(w, h).center().child(
                        text(PreviewKind::Image.glyph()).font(ty::body_medium()).color(c.ink_faint),
                    ),
                );
            }
        }
        return card;
    }
    let path_hint = path.to_string();
    row().key(key)
        .px(10.0)
        .py(8.0)
        .gap(8.0)
        .center_y()
        .max_w(380.0)
        .radius(radius::CONTROL)
        .fill(c.well.alpha(0.55))
        .border(0.75, c.edge)
        .hover(c.hover)
        .cursor(Cursor::Pointer)
        .help(format!("点击预览：{path}"))
        .on_press(move |st: &mut State| open_as(st, &path_owned, Some(kind)))
        .child(
            el().size(34.0, 34.0)
                .radius(radius::CONTROL)
                .fill(c.accent_wash)
                .center()
                .child(
                    text(kind.glyph())
                        .font(if kind.glyph().len() > 1 { ty::micro() } else { ty::body_medium() })
                        .color(c.accent),
                ),
        )
        .child(
            col()
                .min_w(0.0)
                .shrink()
                .max_w(240.0)
                .gap(1.0)
                .child(text(display).font(ty::label_medium()).color(c.ink).truncate())
                .child(text(path_hint).font(ty::micro()).color(c.ink_faint).truncate()),
        )
        .child(text("预览 ›").font(ty::micro()).color(c.accent))
}
