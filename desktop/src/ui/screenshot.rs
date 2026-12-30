//! 微信风格原生 GPU 截图选框与红框/红笔标注编辑器：
//! - 支持 8 方向手柄拖拽调整选框大小、选框内平移、选框外重拉选框
//! - 支持矩形红框标注（□）与自由画笔红圈标注（✎），可选红/黄/绿/青与线宽
//! - 支持撤销（Ctrl+Z）、重置选区、Enter 确认导出无损 PNG 并同步剪贴板与输入框附件

use rune::shape::{LineCap, Shape};
use rune::{Color, Cursor, Drag, El, Phase, Pixels, SurfaceFit, Tx, canvas, col, el, row, text};

use crate::model::Attachment;
use crate::theme::{Palette, radius, ty};
use crate::{AttachTarget, State, runtime};

/// 防止小窗口下 `lo > hi` 触发 `f32::clamp` panic。
#[inline]
fn safe_clamp(v: f32, lo: f32, hi: f32) -> f32 {
    if lo <= hi {
        v.clamp(lo, hi)
    } else {
        lo.clamp(0.0, 1.0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AnnotTool {
    Crop,
    Rect,
    Pen,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CropDragKind {
    None,
    NewBox,
    Move,
    ResizeN,
    ResizeS,
    ResizeW,
    ResizeE,
    ResizeNW,
    ResizeNE,
    ResizeSW,
    ResizeSE,
}

#[derive(Debug, Clone)]
pub enum Annotation {
    Rect {
        /// 归一化图像坐标 `[x0, y0, x1, y1]`（0.0..=1.0）
        rect: [f32; 4],
        color: [u8; 4],
        stroke_px: f32,
    },
    Pen {
        points: Vec<[f32; 2]>,
        color: [u8; 4],
        stroke_px: f32,
    },
}

pub struct ScreenshotEditorState {
    pub target: AttachTarget,
    /// 若是从输入框小图右键「重新标注」进入，完成后覆盖原附件而非重复追加
    pub replace_att_id: Option<String>,
    pub img_w: u32,
    pub img_h: u32,
    pub rgba: Vec<u8>,
    pub pixels: Pixels,
    /// 当前裁剪选框，归一化 `[x0, y0, x1, y1]`（满足 `0 <= x0 < x1 <= 1`）
    pub crop: [f32; 4],
    pub tool: AnnotTool,
    /// 默认经典微信大红 `#FF3B30`
    pub color: [u8; 4],
    pub stroke_px: f32,
    pub annotations: Vec<Annotation>,
    pub active_annot: Option<Annotation>,
    drag_kind: CropDragKind,
    drag_origin_crop: [f32; 4],
    drag_start_uv: [f32; 2],
}

impl ScreenshotEditorState {
    /// 全屏 `slurp` 自由拉框截完图后进入编辑：默认覆盖整张选区、默认激活 `□ 红框` 方便直接圈注，
    /// 随时可点 `⬚ 调选框` 二次拖动 8 方向手柄微调裁剪大小。
    pub fn new_cropped(
        target: AttachTarget,
        replace_att_id: Option<String>,
        img_w: u32,
        img_h: u32,
        rgba: Vec<u8>,
        pixels: Pixels,
    ) -> Self {
        Self {
            target,
            replace_att_id,
            img_w,
            img_h,
            rgba,
            pixels,
            crop: [0.0, 0.0, 1.0, 1.0],
            tool: AnnotTool::Rect,
            color: [255, 59, 48, 255],
            stroke_px: 3.5,
            annotations: Vec::new(),
            active_annot: None,
            drag_kind: CropDragKind::None,
            drag_origin_crop: [0.0, 0.0, 1.0, 1.0],
            drag_start_uv: [0.0, 0.0],
        }
    }

    pub fn undo(&mut self) {
        self.annotations.pop();
    }

    pub fn reset_all(&mut self) {
        self.crop = [0.0, 0.0, 1.0, 1.0];
        self.annotations.clear();
        self.active_annot = None;
    }

    pub fn crop_pixel_rect(&self) -> (u32, u32, u32, u32) {
        let x0 = (self.crop[0].clamp(0.0, 1.0) * self.img_w as f32).floor() as u32;
        let y0 = (self.crop[1].clamp(0.0, 1.0) * self.img_h as f32).floor() as u32;
        let x1 = (self.crop[2].clamp(0.0, 1.0) * self.img_w as f32).ceil() as u32;
        let y1 = (self.crop[3].clamp(0.0, 1.0) * self.img_h as f32).ceil() as u32;
        let x0 = x0.min(self.img_w.saturating_sub(1));
        let y0 = y0.min(self.img_h.saturating_sub(1));
        let x1 = x1.max(x0 + 1).min(self.img_w);
        let y1 = y1.max(y0 + 1).min(self.img_h);
        (x0, y0, x1 - x0, y1 - y0)
    }

    fn hit_crop_drag(&self, u: f32, v: f32, hit_u: f32, hit_v: f32) -> CropDragKind {
        let [x0, y0, x1, y1] = self.crop;
        let near_l = (u - x0).abs() <= hit_u;
        let near_r = (u - x1).abs() <= hit_u;
        let near_t = (v - y0).abs() <= hit_v;
        let near_b = (v - y1).abs() <= hit_v;
        let in_x = u >= x0 - hit_u && u <= x1 + hit_u;
        let in_y = v >= y0 - hit_v && v <= y1 + hit_v;

        if near_l && near_t {
            CropDragKind::ResizeNW
        } else if near_r && near_t {
            CropDragKind::ResizeNE
        } else if near_l && near_b {
            CropDragKind::ResizeSW
        } else if near_r && near_b {
            CropDragKind::ResizeSE
        } else if near_t && in_x {
            CropDragKind::ResizeN
        } else if near_b && in_x {
            CropDragKind::ResizeS
        } else if near_l && in_y {
            CropDragKind::ResizeW
        } else if near_r && in_y {
            CropDragKind::ResizeE
        } else if u > x0 && u < x1 && v > y0 && v < y1 {
            CropDragKind::Move
        } else {
            CropDragKind::NewBox
        }
    }

    pub fn handle_drag(&mut self, drag: &Drag, disp_w: f32, disp_h: f32) {
        if disp_w <= 1.0 || disp_h <= 1.0 {
            return;
        }
        let u = (drag.x / disp_w).clamp(0.0, 1.0);
        let v = (drag.y / disp_h).clamp(0.0, 1.0);
        let min_u = (16.0 / disp_w).min(0.2);
        let min_v = (16.0 / disp_h).min(0.2);

        match self.tool {
            AnnotTool::Crop => match drag.phase {
                Phase::Down => {
                    let hit_u = 12.0 / disp_w;
                    let hit_v = 12.0 / disp_h;
                    self.drag_kind = self.hit_crop_drag(u, v, hit_u, hit_v);
                    self.drag_origin_crop = self.crop;
                    self.drag_start_uv = [u, v];
                }
                Phase::Move | Phase::Up => {
                    let du = u - self.drag_start_uv[0];
                    let dv = v - self.drag_start_uv[1];
                    let [ox0, oy0, ox1, oy1] = self.drag_origin_crop;
                    match self.drag_kind {
                        CropDragKind::NewBox => {
                            let x0 = self.drag_start_uv[0].min(u);
                            let y0 = self.drag_start_uv[1].min(v);
                            let x1 = self.drag_start_uv[0].max(u);
                            let y1 = self.drag_start_uv[1].max(v);
                            if (x1 - x0) >= min_u && (y1 - y0) >= min_v {
                                self.crop = [x0, y0, x1, y1];
                            }
                        }
                        CropDragKind::Move => {
                            let bw = ox1 - ox0;
                            let bh = oy1 - oy0;
                            let nx0 = (ox0 + du).clamp(0.0, (1.0 - bw).max(0.0));
                            let ny0 = (oy0 + dv).clamp(0.0, (1.0 - bh).max(0.0));
                            self.crop = [nx0, ny0, nx0 + bw, ny0 + bh];
                        }
                        CropDragKind::ResizeN => {
                            self.crop[1] = safe_clamp(oy0 + dv, 0.0, oy1 - min_v);
                        }
                        CropDragKind::ResizeS => {
                            self.crop[3] = safe_clamp(oy1 + dv, oy0 + min_v, 1.0);
                        }
                        CropDragKind::ResizeW => {
                            self.crop[0] = safe_clamp(ox0 + du, 0.0, ox1 - min_u);
                        }
                        CropDragKind::ResizeE => {
                            self.crop[2] = safe_clamp(ox1 + du, ox0 + min_u, 1.0);
                        }
                        CropDragKind::ResizeNW => {
                            self.crop[0] = safe_clamp(ox0 + du, 0.0, ox1 - min_u);
                            self.crop[1] = safe_clamp(oy0 + dv, 0.0, oy1 - min_v);
                        }
                        CropDragKind::ResizeNE => {
                            self.crop[2] = safe_clamp(ox1 + du, ox0 + min_u, 1.0);
                            self.crop[1] = safe_clamp(oy0 + dv, 0.0, oy1 - min_v);
                        }
                        CropDragKind::ResizeSW => {
                            self.crop[0] = safe_clamp(ox0 + du, 0.0, ox1 - min_u);
                            self.crop[3] = safe_clamp(oy1 + dv, oy0 + min_v, 1.0);
                        }
                        CropDragKind::ResizeSE => {
                            self.crop[2] = safe_clamp(ox1 + du, ox0 + min_u, 1.0);
                            self.crop[3] = safe_clamp(oy1 + dv, oy0 + min_v, 1.0);
                        }
                        CropDragKind::None => {}
                    }
                    if matches!(drag.phase, Phase::Up) {
                        self.drag_kind = CropDragKind::None;
                    }
                }
            },
            AnnotTool::Rect => match drag.phase {
                Phase::Down => {
                    self.drag_start_uv = [u, v];
                    self.active_annot = Some(Annotation::Rect {
                        rect: [u, v, u, v],
                        color: self.color,
                        stroke_px: self.stroke_px,
                    });
                }
                Phase::Move => {
                    let [su, sv] = self.drag_start_uv;
                    self.active_annot = Some(Annotation::Rect {
                        rect: [su.min(u), sv.min(v), su.max(u), sv.max(v)],
                        color: self.color,
                        stroke_px: self.stroke_px,
                    });
                }
                Phase::Up => {
                    if let Some(a) = self.active_annot.take() {
                        if let Annotation::Rect { rect, .. } = &a {
                            if (rect[2] - rect[0]) * disp_w >= 4.0 || (rect[3] - rect[1]) * disp_h >= 4.0 {
                                self.annotations.push(a);
                            }
                        }
                    }
                }
            },
            AnnotTool::Pen => match drag.phase {
                Phase::Down => {
                    self.active_annot = Some(Annotation::Pen {
                        points: vec![[u, v]],
                        color: self.color,
                        stroke_px: self.stroke_px,
                    });
                }
                Phase::Move => {
                    if let Some(Annotation::Pen { points, .. }) = self.active_annot.as_mut() {
                        let need_push = points
                            .last()
                            .map(|last| {
                                let dx = (u - last[0]) * disp_w;
                                let dy = (v - last[1]) * disp_h;
                                dx * dx + dy * dy >= 4.0
                            })
                            .unwrap_or(true);
                        if need_push {
                            points.push([u, v]);
                        }
                    }
                }
                Phase::Up => {
                    if let Some(mut a) = self.active_annot.take() {
                        if let Annotation::Pen { points, .. } = &mut a {
                            points.push([u, v]);
                            if points.len() >= 2 {
                                self.annotations.push(a);
                            }
                        }
                    }
                }
            },
        }
    }

    /// 将所有红框/红笔标注按原图分辨率光栅化合成、按选框裁剪并导出无损 PNG 文件与缩略图 `Attachment`。
    pub fn export_attachment(&self) -> Result<(Attachment, Vec<u8>), String> {
        let (cx, cy, cw, ch) = self.crop_pixel_rect();
        let mut out = vec![0u8; (cw as usize) * (ch as usize) * 4];
        for row_i in 0..ch {
            let src_off = (((cy + row_i) * self.img_w + cx) * 4) as usize;
            let dst_off = ((row_i * cw) * 4) as usize;
            let len = (cw as usize) * 4;
            out[dst_off..dst_off + len].copy_from_slice(&self.rgba[src_off..src_off + len]);
        }

        // 将标注按真实图像坐标光栅化到裁剪后的像素缓冲
        let scale_factor = (self.img_w as f32 / 960.0).clamp(1.0, 2.5);
        for annot in &self.annotations {
            match annot {
                Annotation::Rect { rect, color, stroke_px } => {
                    let x0 = rect[0] * self.img_w as f32 - cx as f32;
                    let y0 = rect[1] * self.img_h as f32 - cy as f32;
                    let x1 = rect[2] * self.img_w as f32 - cx as f32;
                    let y1 = rect[3] * self.img_h as f32 - cy as f32;
                    let r = (*stroke_px * scale_factor * 0.5).max(1.5);
                    draw_segment(&mut out, cw, ch, [x0, y0], [x1, y0], r, *color);
                    draw_segment(&mut out, cw, ch, [x1, y0], [x1, y1], r, *color);
                    draw_segment(&mut out, cw, ch, [x1, y1], [x0, y1], r, *color);
                    draw_segment(&mut out, cw, ch, [x0, y1], [x0, y0], r, *color);
                }
                Annotation::Pen { points, color, stroke_px } => {
                    let r = (*stroke_px * scale_factor * 0.5).max(1.5);
                    for seg in points.windows(2) {
                        let p0 = [
                            seg[0][0] * self.img_w as f32 - cx as f32,
                            seg[0][1] * self.img_h as f32 - cy as f32,
                        ];
                        let p1 = [
                            seg[1][0] * self.img_w as f32 - cx as f32,
                            seg[1][1] * self.img_h as f32 - cy as f32,
                        ];
                        draw_segment(&mut out, cw, ch, p0, p1, r, *color);
                    }
                }
            }
        }

        let thumb = runtime::build_thumb_from_rgba(cw, ch, &out, 96);
        let cropped_pixels = Pixels::from_rgba(cw, ch, out);
        let png_bytes = cropped_pixels.to_png().map_err(|e| format!("PNG 编码失败：{e:?}"))?;

        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let file_name = format!("shot-{ts}.png");
        let path = runtime::attachments_dir().join(&file_name);
        std::fs::write(&path, &png_bytes).map_err(|e| format!("写入截图失败：{e}"))?;

        let att = Attachment {
            id: format!("shot-{ts}"),
            path: path.to_string_lossy().to_string(),
            name: file_name,
            size_bytes: png_bytes.len() as u64,
            is_image: true,
            dimensions: Some((cw, ch)),
            thumb: Some(thumb),
        };
        Ok((att, png_bytes))
    }
}

/// 抗锯齿胶囊线段光栅化（用于红框边框与自由红笔圈画）。
fn draw_segment(buf: &mut [u8], w: u32, h: u32, a: [f32; 2], b: [f32; 2], radius: f32, color: [u8; 4]) {
    let min_x = (a[0].min(b[0]) - radius - 1.5).floor().max(0.0) as i32;
    let max_x = (a[0].max(b[0]) + radius + 1.5).ceil().min(w.saturating_sub(1) as f32) as i32;
    let min_y = (a[1].min(b[1]) - radius - 1.5).floor().max(0.0) as i32;
    let max_y = (a[1].max(b[1]) + radius + 1.5).ceil().min(h.saturating_sub(1) as f32) as i32;
    if min_x > max_x || min_y > max_y {
        return;
    }
    let abx = b[0] - a[0];
    let aby = b[1] - a[1];
    let ab_len2 = abx * abx + aby * aby;
    for y in min_y..=max_y {
        let py = y as f32 + 0.5;
        for x in min_x..=max_x {
            let px = x as f32 + 0.5;
            let t = if ab_len2 <= 1e-4 {
                0.0
            } else {
                (((px - a[0]) * abx + (py - a[1]) * aby) / ab_len2).clamp(0.0, 1.0)
            };
            let cx = a[0] + abx * t;
            let cy = a[1] + aby * t;
            let dist = ((px - cx).powi(2) + (py - cy).powi(2)).sqrt();
            let cov = (radius + 0.65 - dist).clamp(0.0, 1.0);
            if cov <= 0.0 {
                continue;
            }
            let idx = ((y as u32 * w + x as u32) * 4) as usize;
            let sa = (color[3] as f32 / 255.0) * cov;
            let inv = 1.0 - sa;
            buf[idx] = (color[0] as f32 * sa + buf[idx] as f32 * inv).round().clamp(0.0, 255.0) as u8;
            buf[idx + 1] = (color[1] as f32 * sa + buf[idx + 1] as f32 * inv).round().clamp(0.0, 255.0) as u8;
            buf[idx + 2] = (color[2] as f32 * sa + buf[idx + 2] as f32 * inv).round().clamp(0.0, 255.0) as u8;
            buf[idx + 3] = 255;
        }
    }
}

fn rgba_to_color(c: [u8; 4]) -> Color {
    Color::srgba_u8(c[0], c[1], c[2], c[3])
}

fn build_overlay_shape(ed: &ScreenshotEditorState, w: f32, h: f32, accent: Color) -> Shape {
    let mut s = Shape::new().view_box(w, h);
    let [u0, v0, u1, v1] = ed.crop;
    let x0 = u0 * w;
    let y0 = v0 * h;
    let x1 = u1 * w;
    let y1 = v1 * h;
    let dim = Color::srgba_u8(0, 0, 0, 140);

    // 选框外暗幕（四块拼接，选框内 100% 透亮）
    if y0 > 0.0 {
        s = s.rect([0.0, 0.0, w, y0], dim);
    }
    if y1 < h {
        s = s.rect([0.0, y1, w, h - y1], dim);
    }
    if x0 > 0.0 {
        s = s.rect([0.0, y0, x0, (y1 - y0).max(0.0)], dim);
    }
    if x1 < w {
        s = s.rect([x1, y0, w - x1, (y1 - y0).max(0.0)], dim);
    }

    // 绘制所有已提交与正在绘制的红框/红笔标注
    let all_annots = ed.annotations.iter().chain(ed.active_annot.iter());
    for annot in all_annots {
        match annot {
            Annotation::Rect { rect, color, stroke_px } => {
                let col = rgba_to_color(*color);
                let rx0 = rect[0] * w;
                let ry0 = rect[1] * h;
                let rx1 = rect[2] * w;
                let ry1 = rect[3] * h;
                let pts = vec![[rx0, ry0], [rx1, ry0], [rx1, ry1], [rx0, ry1], [rx0, ry0]];
                s = s.stroke(pts, *stroke_px, col);
            }
            Annotation::Pen { points, color, stroke_px } => {
                if points.len() >= 2 {
                    let col = rgba_to_color(*color);
                    let pts: Vec<[f32; 2]> = points.iter().map(|p| [p[0] * w, p[1] * h]).collect();
                    s = s.stroke(pts, *stroke_px, col);
                }
            }
        }
    }

    // 选框边框 + 8 个可视化缩放手柄（四角 + 四边中点）
    let border_pts = vec![[x0, y0], [x1, y0], [x1, y1], [x0, y1], [x0, y0]];
    s = s.stroke(border_pts, 1.6, accent);
    let mx = (x0 + x1) * 0.5;
    let my = (y0 + y1) * 0.5;
    let handles = [
        [x0, y0],
        [mx, y0],
        [x1, y0],
        [x1, my],
        [x1, y1],
        [mx, y1],
        [x0, y1],
        [x0, my],
    ];
    let hs = 7.0;
    for [hx, hy] in handles {
        s = s.rounded_rect([hx - hs * 0.5, hy - hs * 0.5, hs, hs], 2.0, Color::srgba_u8(255, 255, 255, 245));
        s = s.rounded_rect(
            [hx - (hs - 2.4) * 0.5, hy - (hs - 2.4) * 0.5, hs - 2.4, hs - 2.4],
            1.2,
            accent,
        );
    }

    let _ = LineCap::Round;
    s
}

/// 渲染微信风格全窗截图编辑浮层。
pub fn render_screenshot_editor(ed: &ScreenshotEditorState, win_size: (f32, f32), c: &Palette) -> El {
    let (win_w, win_h) = (win_size.0.max(520.0), win_size.1.max(380.0));
    let avail_w = (win_w - 64.0).max(320.0);
    let avail_h = (win_h - 138.0).max(200.0);
    let scale = (avail_w / ed.img_w.max(1) as f32)
        .min(avail_h / ed.img_h.max(1) as f32)
        .min(1.0);
    let disp_w = (ed.img_w as f32 * scale).round().max(120.0);
    let disp_h = (ed.img_h as f32 * scale).round().max(80.0);

    let (_, _, cw, ch) = ed.crop_pixel_rect();
    let size_badge_x = (ed.crop[0] * disp_w).clamp(4.0, (disp_w - 110.0).max(4.0));
    let size_badge_y = (ed.crop[1] * disp_h - 26.0).max(6.0);

    let overlay_shape = build_overlay_shape(ed, disp_w, disp_h, c.accent);
    let cursor = match ed.tool {
        AnnotTool::Crop => Cursor::Crosshair,
        AnnotTool::Rect | AnnotTool::Pen => Cursor::Crosshair,
    };

    let stage = el()
        .key("ss-stage")
        .size(disp_w, disp_h)
        .radius(radius::CONTROL)
        .clip_soft(0.0)
        .border(1.0, c.edge)
        .box_shadow(c.composer_shadow())
        .cursor(cursor)
        .on_drag(move |st: &mut State, drag: &mut Drag, tx: &mut Tx| {
            if let Some(editor) = st.screenshot_editor.as_mut() {
                editor.handle_drag(drag, disp_w, disp_h);
                tx.instant();
            }
        })
        .child(
            el().absolute(0.0, 0.0)
                .size(disp_w, disp_h)
                .pixels_fit(&ed.pixels, SurfaceFit::Fill),
        )
        .child(
            canvas(overlay_shape)
                .absolute(0.0, 0.0)
                .size(disp_w, disp_h),
        )
        .child(
            el().absolute(size_badge_x, size_badge_y)
                .px(7.0)
                .py(2.0)
                .radius(radius::BADGE)
                .fill(Color::srgba_u8(18, 20, 26, 218))
                .border(0.75, c.edge)
                .child(text(format!("{cw} × {ch}")).font(ty::mono_small()).color(c.ink)),
        );

    let tool_btn = |key: &str, label: &str, tool: AnnotTool, tip: &str| -> El {
        let active = ed.tool == tool;
        el().key(key)
            .h(30.0)
            .px(11.0)
            .center()
            .radius(radius::CONTROL)
            .fill(if active { c.accent_wash } else { Color::TRANSPARENT })
            .border(
                if active { 1.0 } else { 0.0 },
                if active { c.accent.alpha(0.55) } else { Color::TRANSPARENT },
            )
            .hover(if active { c.accent_wash } else { c.hover })
            .cursor(Cursor::Pointer)
            .help(tip)
            .on_press(move |st: &mut State| {
                if let Some(editor) = st.screenshot_editor.as_mut() {
                    editor.tool = tool;
                }
            })
            .child(
                text(label)
                    .font(if active { ty::label_medium() } else { ty::label() })
                    .color(if active { c.accent } else { c.ink_muted }),
            )
    };

    let palette_colors: [(&str, [u8; 4]); 4] = [
        ("红", [255, 59, 48, 255]),
        ("黄", [255, 204, 0, 255]),
        ("绿", [52, 199, 89, 255]),
        ("青", [56, 208, 232, 255]),
    ];
    let mut color_dots = row().gap(6.0).center_y();
    for (ci, (cname, rgba_col)) in palette_colors.into_iter().enumerate() {
        let sel = ed.color == rgba_col;
        color_dots = color_dots.child(
            el().key(format!("ss-col-{ci}"))
                .size(20.0, 20.0)
                .center()
                .radius(radius::DOT)
                .border(if sel { 1.5 } else { 0.0 }, c.ink)
                .cursor(Cursor::Pointer)
                .help(format!("标注颜色：{cname}"))
                .on_press(move |st: &mut State| {
                    if let Some(editor) = st.screenshot_editor.as_mut() {
                        editor.color = rgba_col;
                    }
                })
                .child(el().size(12.0, 12.0).radius(radius::DOT).fill(rgba_to_color(rgba_col))),
        );
    }

    let toolbar = c.apply_glass(
        row()
            .key("ss-toolbar")
            .px(10.0)
            .py(6.0)
            .gap(6.0)
            .center_y()
            .radius(radius::MODAL)
            .fill(c.panel)
            .border(1.0, if c.frosted { c.rim } else { c.edge })
            .box_shadow(c.composer_shadow())
            .child(tool_btn("ss-tool-crop", "⬚ 调选框", AnnotTool::Crop, "拖拽边角调整大小、内部平移或外部重选"))
            .child(tool_btn("ss-tool-rect", "□ 红框", AnnotTool::Rect, "拖动绘制红色方框标出要改的位置"))
            .child(tool_btn("ss-tool-pen", "✎ 画笔", AnnotTool::Pen, "自由圈画标出要改的位置"))
            .child(el().w(1.0).h(18.0).mx(2.0).fill(c.hairline))
            .child(color_dots)
            .child(el().w(1.0).h(18.0).mx(2.0).fill(c.hairline))
            .child(
                el().key("ss-undo")
                    .h(30.0)
                    .px(9.0)
                    .center()
                    .radius(radius::CONTROL)
                    .hover(if ed.annotations.is_empty() { Color::TRANSPARENT } else { c.hover })
                    .cursor(if ed.annotations.is_empty() { Cursor::Default } else { Cursor::Pointer })
                    .help("撤销上一笔标注 (Ctrl+Z)")
                    .on_press(|st: &mut State| {
                        if let Some(editor) = st.screenshot_editor.as_mut() {
                            editor.undo();
                        }
                    })
                    .child(
                        text("↩ 撤销")
                            .font(ty::label())
                            .color(if ed.annotations.is_empty() { c.ink_faint.alpha(0.45) } else { c.ink_muted }),
                    ),
            )
            .child(
                el().key("ss-reset")
                    .h(30.0)
                    .px(9.0)
                    .center()
                    .radius(radius::CONTROL)
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .help("重置选框为整屏并清空标注")
                    .on_press(|st: &mut State| {
                        if let Some(editor) = st.screenshot_editor.as_mut() {
                            editor.reset_all();
                        }
                    })
                    .child(text("重置").font(ty::label()).color(c.ink_muted)),
            )
            .child(el().w(1.0).h(18.0).mx(2.0).fill(c.hairline))
            .child(
                el().key("ss-cancel")
                    .h(30.0)
                    .px(11.0)
                    .center()
                    .radius(radius::CONTROL)
                    .hover(c.hover)
                    .cursor(Cursor::Pointer)
                    .help("取消截图 (Esc)")
                    .on_press(|st: &mut State| {
                        st.screenshot_editor = None;
                    })
                    .child(text("取消").font(ty::label()).color(c.ink_muted)),
            )
            .child(
                el().key("ss-confirm")
                    .h(30.0)
                    .px(13.0)
                    .center()
                    .radius(radius::CONTROL)
                    .fill(c.ok)
                    .hover(c.ok.alpha(0.86))
                    .cursor(Cursor::Pointer)
                    .help("导出标注截图并附加到输入框 (Enter)")
                    .on_press(|st: &mut State| {
                        st.commit_screenshot_editor();
                    })
                    .child(text("✓ 完成").font(ty::label_medium()).color(c.ground)),
            ),
        22.0,
    );

    col()
        .key("screenshot-editor-overlay")
        .absolute(0.0, 0.0)
        .w_full()
        .h_full()
        .fill(Color::srgba_u8(10, 13, 18, 226))
        .center()
        .gap(12.0)
        .child(
            text("直接拖动绘制红框 / 切换「✎ 画笔」自由圈画 / 切换「⬚ 调选框」二次裁剪 · Enter 完成 / Esc 取消")
                .font(ty::label())
                .color(c.ink_muted),
        )
        .child(stage)
        .child(toolbar)
}
