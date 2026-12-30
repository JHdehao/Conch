//! 富媒体预览：图片、音视频、3D 模型、PDF/Office 文档与文本文件的加载与状态管理。
//!
//! - 图片：rune 原生 `ImageCache`（PNG/JPEG/WebP/GIF/BMP/ICO/SVG），支持缩放与拖动平移。
//! - 音视频：rune 原生 `Player`（Linux 下经 GStreamer playbin 解码，视频走 dmabuf 零拷贝）。
//! - 3D：`trend-3d` + `trend`（零传递依赖的纯 Rust 软件光栅），解析 GLB/glTF/OBJ/STL/PLY 并 PBR 渲染。
//! - PDF/Office：`pdftoppm` / `libreoffice --headless` 转页面 PNG 后交给 rune 图片管线展示。
//! - 文本/代码：直接读取并以等宽可选中文本展示。
use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use rune::{Pixels, Player, PlayerState};
use trend::PixelAspect;
use trend_3d::{ModelFormat, ModelLimits, OrbitCamera, RenderMode, RenderStyle, Renderer, UpAxis};

use crate::State;

static NEXT_TOKEN: AtomicU64 = AtomicU64::new(1);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PreviewKind {
    Image,
    Audio,
    Video,
    Model3D,
    Pdf,
    Office,
    Text,
    Html,
    Unsupported,
}

impl PreviewKind {
    pub fn label(self) -> &'static str {
        match self {
            PreviewKind::Image => "图片",
            PreviewKind::Audio => "音频",
            PreviewKind::Video => "视频",
            PreviewKind::Model3D => "3D 模型",
            PreviewKind::Pdf => "PDF 文档",
            PreviewKind::Office => "Office 文档",
            PreviewKind::Text => "文本",
            PreviewKind::Html => "网页",
            PreviewKind::Unsupported => "文件",
        }
    }
    pub fn glyph(self) -> &'static str {
        match self {
            PreviewKind::Image => "图",
            PreviewKind::Audio => "♪",
            PreviewKind::Video => "▶",
            PreviewKind::Model3D => "◇",
            PreviewKind::Pdf => "PDF",
            PreviewKind::Office => "文",
            PreviewKind::Text => "T",
            PreviewKind::Html => "H",
            PreviewKind::Unsupported => "?",
        }
    }
}

pub fn kind_for_path(path: &str) -> PreviewKind {
    let lower = path.to_ascii_lowercase();
    let ext = lower.rsplit_once('.').map(|(_, e)| e).unwrap_or("");
    match ext {
        "png" | "jpg" | "jpeg" | "webp" | "gif" | "bmp" | "ico" | "svg" | "svgz" => PreviewKind::Image,
        "mp3" | "wav" | "flac" | "ogg" | "oga" | "opus" | "m4a" | "aac" | "aiff" | "aif" | "wma" | "caf" => {
            PreviewKind::Audio
        }
        "mp4" | "m4v" | "mov" | "mkv" | "webm" | "avi" | "ogv" | "flv" | "mpg" | "mpeg" | "3gp" => {
            PreviewKind::Video
        }
        "glb" | "gltf" | "obj" | "stl" | "ply" | "sculta" | "forma" => PreviewKind::Model3D,
        "pdf" => PreviewKind::Pdf,
        "doc" | "docx" | "xls" | "xlsx" | "ppt" | "pptx" | "odt" | "ods" | "odp" | "rtf" | "pages" | "numbers"
        | "key" => PreviewKind::Office,
        "html" | "htm" => PreviewKind::Html,
        "txt" | "md" | "markdown" | "json" | "jsonl" | "csv" | "tsv" | "log" | "yaml" | "yml" | "toml" | "xml"
        | "rs" | "py" | "js" | "ts" | "tsx" | "jsx" | "c" | "h" | "cpp" | "hpp" | "java" | "go" | "sh" | "bash"
        | "zsh" | "sql" | "conf" | "ini" | "css" | "lock" | "gitignore" => PreviewKind::Text,
        _ => PreviewKind::Unsupported,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Segment {
    Text(String),
    Media { path: String, kind: PreviewKind, label: String },
    /// OpenUI Lang 生成式界面块（```openui 围栏内容）
    OpenUi(String),
}

/// 把助手回复拆成普通文本与媒体/文档片段：
/// - `[[conch-image:...]]` / `video` / `audio` / `3d` / `sculta` / `forma` / `html` / `file`
/// - Markdown 本地图片 `![alt](/abs/path.png)`
/// - 指向本地媒体或文档的 Markdown 链接 `[label](/abs/path.pdf)`
pub fn split_segments(text: &str) -> Vec<Segment> {
    let mut segs: Vec<Segment> = Vec::new();
    let mut buf = String::new();
    let mut in_fence = false;
    // ```openui ... ``` 生成式界面块收集状态
    let mut in_openui = false;
    let mut openui_buf = String::new();
    for line in text.split_inclusive('\n') {
        let trimmed = line.trim_start();
        if in_openui {
            let is_close = trimmed.starts_with("```") || trimmed.starts_with("~~~");
            if is_close {
                push_text(&mut buf, &mut segs);
                segs.push(Segment::OpenUi(openui_buf.trim().to_string()));
                openui_buf.clear();
                in_openui = false;
            } else {
                openui_buf.push_str(line);
            }
            continue;
        }
        if !in_fence && is_openui_fence(trimmed) {
            in_openui = true;
            openui_buf.clear();
            continue;
        }
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            in_fence = !in_fence;
            buf.push_str(line);
            continue;
        }
        if in_fence {
            buf.push_str(line);
            continue;
        }
        scan_line(line, &mut buf, &mut segs);
    }
    if in_openui {
        // 流式输出尚未闭合：按普通代码块原文显示，等闭合后再渲染成界面
        buf.push_str("```openui\n");
        buf.push_str(&openui_buf);
    }
    if segs.is_empty() {
        return vec![Segment::Text(text.to_string())];
    }
    push_text(&mut buf, &mut segs);
    if segs.is_empty() {
        vec![Segment::Text(text.to_string())]
    } else {
        segs
    }
}
/// 是否是 OpenUI 代码围栏开头（```openui 或 ~~~openui，允许前后空白）
fn is_openui_fence(trimmed: &str) -> bool {
    let rest = trimmed
        .strip_prefix("```")
        .or_else(|| trimmed.strip_prefix("~~~"));
    match rest {
        Some(r) => {
            let tag = r.trim();
            tag.eq_ignore_ascii_case("openui") || tag.eq_ignore_ascii_case("openui-lang")
        }
        None => false,
    }
}

fn push_text(buf: &mut String, segs: &mut Vec<Segment>) {
    if buf.is_empty() {
        return;
    }
    let t = std::mem::take(buf);
    if !t.trim().is_empty() {
        segs.push(Segment::Text(t));
    }
}

fn scan_line(line: &str, buf: &mut String, segs: &mut Vec<Segment>) {
    let bytes = line.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        // 行内代码 `...` / ``...`` 原样保留，里面的标记或示例语法不解析成卡片（与手机 Conch AgentMedia 一致）。
        if bytes[i] == b'`' {
            if let Some(len) = backtick_span_len(&line[i..]) {
                buf.push_str(&line[i..i + len]);
                i += len;
                continue;
            }
        }
        if line[i..].starts_with("[[conch-") {
            if let Some((consumed, seg)) = parse_marker(&line[i..]) {
                push_text(buf, segs);
                segs.push(seg);
                i += consumed;
                continue;
            }
        }
        if line[i..].starts_with("![") {
            if let Some((consumed, seg)) = parse_md_image(&line[i..]) {
                push_text(buf, segs);
                segs.push(seg);
                i += consumed;
                continue;
            }
            // 不是本地图片语法：原样保留，且跳过 `[`，避免被下面的本地链接解析器二次识别。
            buf.push_str("![");
            i += 2;
            continue;
        }
        if bytes[i] == b'[' {
            if let Some((consumed, seg)) = parse_local_link(&line[i..]) {
                push_text(buf, segs);
                segs.push(seg);
                i += consumed;
                continue;
            }
        }
        if let Some(ch) = line[i..].chars().next() {
            buf.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
}

/// 若 `s` 以一段行内代码（n 个反引号开头）起始，返回包含开闭反引号的整段字节长度。
fn backtick_span_len(s: &str) -> Option<usize> {
    let bytes = s.as_bytes();
    let mut n = 0usize;
    while n < bytes.len() && bytes[n] == b'`' {
        n += 1;
    }
    if n == 0 {
        return None;
    }
    let mut i = n;
    while i < bytes.len() {
        if bytes[i] == b'`' {
            let start = i;
            while i < bytes.len() && bytes[i] == b'`' {
                i += 1;
            }
            if i - start == n {
                return Some(i);
            }
        } else {
            i += 1;
        }
    }
    None
}

fn parse_marker(s: &str) -> Option<(usize, Segment)> {
    let rest = s.strip_prefix("[[conch-")?;
    let close = rest.find("]]")?;
    let inner = &rest[..close];
    let (tag, raw_path) = inner.split_once(':')?;
    let path = normalize_path(raw_path);
    if path.is_empty() {
        return None;
    }
    let kind = match tag {
        "image" => PreviewKind::Image,
        "video" => PreviewKind::Video,
        "audio" => PreviewKind::Audio,
        "3d" | "sculta" | "forma" => PreviewKind::Model3D,
        "html" => PreviewKind::Html,
        "file" | "document" | "doc" => kind_for_path(&path),
        _ => return None,
    };
    let prefix_len = s.len() - rest.len();
    let consumed = prefix_len + close + 2;
    let label = file_display_name(&path);
    Some((consumed, Segment::Media { path, kind, label }))
}

fn parse_md_image(s: &str) -> Option<(usize, Segment)> {
    let rest = s.strip_prefix("![")?;
    let label_end = rest.find("](")?;
    let label = &rest[..label_end];
    let after = &rest[label_end + 2..];
    let close = after.find(')')?;
    let raw = after[..close].trim();
    let raw_path = raw.split_whitespace().next().unwrap_or("");
    if !is_local_path(raw_path) {
        return None;
    }
    let path = normalize_path(raw_path);
    if path.is_empty() {
        return None;
    }
    let kind = kind_for_path(&path);
    if kind != PreviewKind::Image {
        return None;
    }
    let prefix_len = s.len() - rest.len();
    let consumed = prefix_len + label_end + 2 + close + 1;
    let label = if label.trim().is_empty() {
        file_display_name(&path)
    } else {
        label.trim().to_string()
    };
    Some((consumed, Segment::Media { path, kind, label }))
}

fn parse_local_link(s: &str) -> Option<(usize, Segment)> {
    let rest = s.strip_prefix('[')?;
    if rest.starts_with('[') {
        return None;
    }
    let label_end = rest.find("](")?;
    let label = &rest[..label_end];
    let after = &rest[label_end + 2..];
    let close = after.find(')')?;
    let raw = after[..close].trim();
    let raw_path = raw.split_whitespace().next().unwrap_or("");
    if !is_local_path(raw_path) {
        return None;
    }
    let path = normalize_path(raw_path);
    if path.is_empty() {
        return None;
    }
    let kind = kind_for_path(&path);
    if matches!(kind, PreviewKind::Text | PreviewKind::Unsupported) {
        return None;
    }
    let consumed = 1 + label_end + 2 + close + 1;
    let label = if label.trim().is_empty() {
        file_display_name(&path)
    } else {
        label.trim().to_string()
    };
    Some((consumed, Segment::Media { path, kind, label }))
}

fn is_local_path(raw: &str) -> bool {
    raw.starts_with('/') || raw.starts_with("file://") || raw.starts_with("~/")
}

pub fn normalize_path(raw: &str) -> String {
    let mut s = raw.trim();
    s = s.trim_matches(|c| matches!(c, '"' | '\'' | '<' | '>' | '“' | '”' | '‘' | '’'));
    let mut out = if let Some(rest) = s.strip_prefix("file://") {
        rest.to_string()
    } else {
        s.to_string()
    };
    if out.contains('%') {
        out = percent_decode(&out);
    }
    if let Some(rest) = out.strip_prefix("~/")
        && let Ok(home) = std::env::var("HOME")
    {
        out = format!("{home}/{rest}");
    }
    out
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3])
            && let Ok(v) = u8::from_str_radix(hex, 16)
        {
            out.push(v);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub fn file_display_name(path: &str) -> String {
    Path::new(path)
        .file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_else(|| path.to_string())
}

/// 从用户消息文本（`compose_prompt_with_paths` 生成）里拆出附件行与正文。
pub fn parse_user_attachments(text: &str) -> (Vec<(bool, String)>, String) {
    let mut atts = Vec::new();
    let mut body = Vec::new();
    for line in text.lines() {
        let t = line.trim();
        if let Some(inner) = t.strip_prefix("[附件图片: ").and_then(|r| r.strip_suffix(']')) {
            let p = normalize_path(inner);
            if !p.is_empty() {
                atts.push((true, p));
                continue;
            }
        }
        if let Some(inner) = t.strip_prefix("[附件文件: ").and_then(|r| r.strip_suffix(']')) {
            let p = normalize_path(inner);
            if !p.is_empty() {
                atts.push((false, p));
                continue;
            }
        }
        body.push(line);
    }
    let body = body.join("\n").trim().to_string();
    (atts, body)
}

pub fn scaled_image_limits() -> rune::ImageLimits {
    rune::ImageLimits::new()
        .with_max_source_side(32_768)
        .with_max_source_pixels(256_000_000)
}

pub struct ImageView {
    pub image: rune::Image,
    pub zoom: f32,
    pub pan: [f32; 2],
    pub last_ready: bool,
    pub last_err: bool,
}

pub struct MediaView {
    pub player: Player,
    pub is_audio: bool,
    pub scrub_target: Option<f64>,
    pub last_time: f64,
    pub last_seeking: bool,
    pub last_playing: bool,
}

pub struct ModelView {
    pub mesh: trend_3d::Mesh,
    pub camera: OrbitCamera,
    pub renderer: Renderer,
    pub style: RenderStyle,
    pub pixels: Option<Pixels>,
    pub render_ms: f32,
    pub vertices: usize,
    pub triangles: usize,
    pub up: UpAxis,
}

impl ModelView {
    pub const WIDTH: u32 = 960;
    pub const HEIGHT: u32 = 600;

    pub fn render_now(&mut self) {
        let (w, h) = (Self::WIDTH, Self::HEIGHT);
        let mut buf = vec![0u8; (w as usize) * (h as usize) * 4];
        let start = Instant::now();
        if let Ok(target) = trend::PixelViewMut::new(&mut buf, w, h, (w as usize) * 4) {
            self.renderer.render(
                &self.mesh,
                &self.camera,
                &self.style,
                target,
                PixelAspect { width: 1, height: 1 },
            );
        }
        self.render_ms = start.elapsed().as_secs_f32() * 1000.0;
        self.pixels = Some(Pixels::from_rgba(w, h, buf));
    }

    pub fn reset_camera(&mut self) {
        if let Some(cam) = OrbitCamera::framing_mesh(&self.mesh, self.up) {
            self.camera = cam;
        }
        self.render_now();
    }

    pub fn cycle_mode(&mut self) {
        self.style.mode = match self.style.mode {
            RenderMode::Shaded => RenderMode::ShadedEdges,
            RenderMode::ShadedEdges => RenderMode::Wireframe,
            _ => RenderMode::Shaded,
        };
        self.render_now();
    }

    pub fn mode_label(&self) -> &'static str {
        match self.style.mode {
            RenderMode::Shaded => "着色",
            RenderMode::ShadedEdges => "着色+边线",
            RenderMode::Wireframe => "线框",
            _ => "着色",
        }
    }
}

pub struct DocView {
    pub pages: Vec<String>,
    pub page: usize,
    pub page_image: Option<rune::Image>,
    pub status: String,
    pub last_ready: bool,
    pub last_err: bool,
}

pub enum PreviewBody {
    Loading,
    Failed(String),
    Image(ImageView),
    Media(MediaView),
    Model(Box<ModelView>),
    Document(DocView),
    Text(String),
    Html,
    Unsupported,
}

pub struct PreviewState {
    pub token: u64,
    pub path: String,
    pub name: String,
    pub kind: PreviewKind,
    pub body: PreviewBody,
}

pub fn open(st: &mut State, raw_path: &str) {
    open_as(st, raw_path, None);
}

pub fn open_as(st: &mut State, raw_path: &str, forced: Option<PreviewKind>) {
    let path = normalize_path(raw_path);
    if path.is_empty() {
        return;
    }
    let kind = forced.unwrap_or_else(|| kind_for_path(&path));
    let name = file_display_name(&path);
    let token = NEXT_TOKEN.fetch_add(1, Ordering::Relaxed);
    let handle = st.handle.clone();
    let body = match kind {
        PreviewKind::Image => match st.image_cache.clone() {
            Some(cache) => {
                let lower = path.to_ascii_lowercase();
                let image = if lower.ends_with(".gif") {
                    // 完整解码 GIF 以播放动画（file_scaled 只取首帧）。
                    cache.file(&path, 2048.0, 1.5)
                } else if lower.ends_with(".svg") || lower.ends_with(".svgz") {
                    cache.file_scaled_with_limits(&path, 2048.0, 1.0, scaled_image_limits())
                } else {
                    // 全屏放大预览保留最高 4096px 锐度（小图不放大），并允许超长截图/全景图降采样解码。
                    cache.file_scaled_with_limits(&path, 4096.0, 1.0, scaled_image_limits())
                };
                let last_ready = image.is_ready();
                let last_err = image.error().is_some();
                PreviewBody::Image(ImageView { image, zoom: 1.0, pan: [0.0, 0.0], last_ready, last_err })
            }
            None => PreviewBody::Failed("图片缓存尚未就绪".into()),
        },
        PreviewKind::Audio | PreviewKind::Video => {
            let source: rune::MediaSource = path.clone().into();
            let is_audio = kind == PreviewKind::Audio;
            let player = if is_audio {
                Player::audio(source)
            } else {
                let p = Player::new(source);
                p.play();
                p
            };
            if let Some(w) = st.waker.clone() {
                player.set_waker(w);
            }
            if is_audio {
                player.set_volume(0.85);
            }
            PreviewBody::Media(MediaView {
                player,
                is_audio,
                scrub_target: None,
                last_time: -1.0,
                last_seeking: false,
                last_playing: false,
            })
        }
        PreviewKind::Model3D => PreviewBody::Loading,
        PreviewKind::Pdf | PreviewKind::Office => PreviewBody::Document(DocView {
            pages: Vec::new(),
            page: 0,
            page_image: None,
            status: "正在转换文档页面…".into(),
            last_ready: false,
            last_err: false,
        }),
        PreviewKind::Text => PreviewBody::Loading,
        PreviewKind::Html => PreviewBody::Html,
        PreviewKind::Unsupported => PreviewBody::Unsupported,
    };
    st.preview = Some(PreviewState { token, path: path.clone(), name, kind, body });
    let Some(handle) = handle else { return };
    match kind {
        PreviewKind::Model3D => spawn_model(handle, token, path, st.image_cache.clone()),
        PreviewKind::Pdf | PreviewKind::Office => spawn_document(handle, token, path, kind),
        PreviewKind::Text => spawn_text(handle, token, path),
        _ => {}
    }
}

pub fn open_external(path: &str) {
    let _ = std::process::Command::new("xdg-open").arg(path).spawn();
}

fn spawn_model(
    handle: crate::StateHandle,
    token: u64,
    path: String,
    cache: Option<Arc<rune::ImageCache>>,
) {
    crate::runtime::runtime().spawn(async move {
        let res = tokio::task::spawn_blocking(move || load_model_sync(&path, cache))
            .await
            .unwrap_or_else(|e| Err(format!("3D 加载线程异常：{e}")));
        handle.update(move |st, tx| {
            if let Some(pv) = st.preview.as_mut().filter(|p| p.token == token) {
                pv.body = match res {
                    Ok(model) => PreviewBody::Model(Box::new(model)),
                    Err(e) => PreviewBody::Failed(e),
                };
                tx.instant();
            }
        });
    });
}

fn load_model_sync(path: &str, cache: Option<Arc<rune::ImageCache>>) -> Result<ModelView, String> {
    let p = Path::new(path);
    let ext = p.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    if ext == "sculta" || ext == "forma" {
        return Err("暂不支持 .sculta 模型；可先用 Sculta / Blender 导出 GLB 或 OBJ".into());
    }
    let format = ModelFormat::from_extension(&ext)
        .or_else(|| {
            let mut head = [0u8; 512];
            let mut f = std::fs::File::open(p).ok()?;
            use std::io::Read;
            let n = f.read(&mut head).ok()?;
            ModelFormat::sniff(&head[..n])
        })
        .ok_or_else(|| "无法识别 3D 模型格式（支持 GLB / glTF / OBJ / STL / PLY）".to_string())?;
    let bytes = std::fs::read(p).map_err(|e| format!("读取模型失败：{e}"))?;
    // 先 canonicalize 模型文件本身再取 parent，避免相对路径 `model.glb` 的 parent 为空串绕过 starts_with 校验。
    let canon_model = p.canonicalize().map_err(|e| format!("解析模型路径失败：{e}"))?;
    let root = canon_model
        .parent()
        .ok_or_else(|| "无法解析模型所在目录".to_string())?
        .to_path_buf();
    let read = |name: &str| -> Option<Vec<u8>> {
        let rel = Path::new(name);
        if rel.is_absolute() {
            return None;
        }
        let candidate = root.join(rel);
        let canon = candidate.canonicalize().ok()?;
        if !canon.starts_with(&root) {
            return None;
        }
        std::fs::read(canon).ok()
    };
    let decoder_cache = cache.unwrap_or_else(|| Arc::new(rune::ImageCache::new(Arc::new(|| {}))));
    let images = |raw: &[u8]| -> Option<trend_3d::Texture> {
        let img = decoder_cache.load(raw.to_vec());
        img.wait().ok()?;
        let (w, h, rgba) = img.pixels().to_rgba()?;
        trend_3d::Texture::new(w, h, rgba)
    };
    let mesh = trend_3d::load_from_bytes_with(&bytes, format, &read, &images, ModelLimits::default())
        .map_err(|e| format!("解析模型失败：{e}"))?;
    let stats = mesh.stats();
    if stats.triangles == 0 {
        return Err("模型里没有可渲染的三角形".into());
    }
    let up = if format == ModelFormat::Stl { UpAxis::Z } else { UpAxis::Y };
    let camera = OrbitCamera::framing_mesh(&mesh, up).ok_or_else(|| "模型边界为空".to_string())?;
    let threads = std::thread::available_parallelism().map(|n| n.get().min(4)).unwrap_or(2);
    let renderer = Renderer::with_threads(threads);
    let mut mv = ModelView {
        mesh,
        camera,
        renderer,
        style: RenderStyle::default(),
        pixels: None,
        render_ms: 0.0,
        vertices: stats.vertices,
        triangles: stats.triangles,
        up,
    };
    mv.render_now();
    Ok(mv)
}

fn spawn_document(handle: crate::StateHandle, token: u64, path: String, kind: PreviewKind) {
    crate::runtime::runtime().spawn(async move {
        let res = tokio::task::spawn_blocking(move || prepare_document_pages(&path, kind))
            .await
            .unwrap_or_else(|e| Err(format!("文档转换线程异常：{e}")));
        handle.update(move |st, tx| {
            let cache = st.image_cache.clone();
            if let Some(pv) = st.preview.as_mut().filter(|p| p.token == token) {
                match res {
                    Ok(pages) => {
                        let page_image = pages
                            .first()
                            .and_then(|p| cache.as_ref().map(|c| c.file_scaled(p, 1600.0, 1.0)));
                        let last_ready = page_image.as_ref().is_some_and(|i| i.is_ready());
                        let last_err = page_image.as_ref().is_some_and(|i| i.error().is_some());
                        pv.body = PreviewBody::Document(DocView {
                            pages,
                            page: 0,
                            page_image,
                            status: String::new(),
                            last_ready,
                            last_err,
                        });
                    }
                    Err(e) => pv.body = PreviewBody::Failed(e),
                }
                tx.instant();
            }
        });
    });
}

fn cache_root() -> PathBuf {
    if let Ok(home) = std::env::var("HOME") {
        let p = PathBuf::from(home).join("data/sata/cache/conch-rune/preview");
        if std::fs::create_dir_all(&p).is_ok() {
            return p;
        }
    }
    let p = std::env::temp_dir().join("conch-rune-preview");
    let _ = std::fs::create_dir_all(&p);
    p
}

fn collect_page_names(dir: &Path) -> Vec<String> {
    let Ok(rd) = std::fs::read_dir(dir) else { return Vec::new() };
    let mut items: Vec<(u32, String)> = Vec::new();
    for entry in rd.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()).is_some_and(|e| e.eq_ignore_ascii_case("png")) {
            items.push((page_number(&path), entry.file_name().to_string_lossy().into_owned()));
        }
    }
    items.sort_by_key(|(n, name)| (*n, name.clone()));
    items.into_iter().map(|(_, n)| n).collect()
}

fn page_number(path: &Path) -> u32 {
    let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("");
    stem.rsplit(|c: char| !c.is_ascii_digit())
        .next()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0)
}

fn prepare_document_pages(path: &str, kind: PreviewKind) -> Result<Vec<String>, String> {
    let meta = std::fs::metadata(path).map_err(|e| format!("读取文件信息失败：{e}"))?;
    if meta.is_dir() {
        return Err("这是一个目录".into());
    }
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let mut hasher = DefaultHasher::new();
    path.hash(&mut hasher);
    kind.label().hash(&mut hasher);
    meta.len().hash(&mut hasher);
    mtime.hash(&mut hasher);
    let key = format!("{:016x}", hasher.finish());
    let root = cache_root();
    let dir = root.join(&key);
    let existing = collect_page_names(&dir);
    if !existing.is_empty() {
        return Ok(existing.into_iter().map(|n| dir.join(n).to_string_lossy().into_owned()).collect());
    }
    let uniq = NEXT_TOKEN.fetch_add(1, Ordering::Relaxed);
    let tmp = root.join(format!("{key}.tmp-{}-{uniq}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    std::fs::create_dir_all(&tmp).map_err(|e| format!("创建预览缓存目录失败：{e}"))?;
    let result = (|| -> Result<Vec<String>, String> {
        let pdf_path: PathBuf = match kind {
            PreviewKind::Pdf => PathBuf::from(path),
            _ => convert_office_to_pdf(path, &tmp)?,
        };
        let prefix = tmp.join("page");
        let out = std::process::Command::new("pdftoppm")
            .args(["-png", "-r", "110", "-scale-to", "1600"])
            .arg(&pdf_path)
            .arg(&prefix)
            .output()
            .map_err(|e| format!("启动 pdftoppm 失败：{e}"))?;
        if !out.status.success() {
            return Err(format!("PDF 渲染失败：{}", stderr_hint(&out)));
        }
        let names = collect_page_names(&tmp);
        if names.is_empty() {
            return Err(format!("PDF 渲染后没有得到任何页面：{}", stderr_hint(&out)));
        }
        std::fs::create_dir_all(&dir).map_err(|e| format!("创建页面缓存目录失败：{e}"))?;
        let mut moved = Vec::new();
        for n in &names {
            let dst = dir.join(n);
            if std::fs::rename(tmp.join(n), &dst).is_err() {
                let _ = std::fs::copy(tmp.join(n), &dst);
            }
            moved.push(dst.to_string_lossy().into_owned());
        }
        Ok(moved)
    })();
    let _ = std::fs::remove_dir_all(&tmp);
    result
}

fn convert_office_to_pdf(path: &str, tmp: &Path) -> Result<PathBuf, String> {
    let profile = tmp.join(".lo-profile");
    let outdir = tmp.join("lo-out");
    std::fs::create_dir_all(&outdir).map_err(|e| format!("创建转换目录失败：{e}"))?;
    let profile_url = format!("file://{}", profile.to_string_lossy());
    let out = std::process::Command::new("libreoffice")
        .arg(format!("-env:UserInstallation={profile_url}"))
        .args(["--headless", "--norestore", "--convert-to", "pdf", "--outdir"])
        .arg(&outdir)
        .arg(path)
        .env("SAL_USE_VCLPLUGIN", "svp")
        .output()
        .map_err(|e| format!("启动 LibreOffice 失败：{e}"))?;
    let pdf = std::fs::read_dir(&outdir).ok().and_then(|rd| {
        rd.flatten()
            .map(|e| e.path())
            .find(|p| p.extension().and_then(|e| e.to_str()).is_some_and(|e| e.eq_ignore_ascii_case("pdf")))
    });
    let _ = std::fs::remove_dir_all(&profile);
    if !out.status.success() {
        return Err(format!("LibreOffice 转换失败：{}", stderr_hint(&out)));
    }
    pdf.ok_or_else(|| format!("LibreOffice 未生成 PDF：{}", stderr_hint(&out)))
}

fn stderr_hint(out: &std::process::Output) -> String {
    let err = String::from_utf8_lossy(&out.stderr);
    let txt = String::from_utf8_lossy(&out.stdout);
    let combined = format!("{} {}", err.trim(), txt.trim()).trim().to_string();
    if combined.is_empty() {
        format!("退出码 {:?}", out.status.code())
    } else {
        combined.chars().take(300).collect()
    }
}

fn spawn_text(handle: crate::StateHandle, token: u64, path: String) {
    crate::runtime::runtime().spawn(async move {
        let res = tokio::task::spawn_blocking(move || read_text_file(&path))
            .await
            .unwrap_or_else(|e| Err(format!("读取线程异常：{e}")));
        handle.update(move |st, tx| {
            if let Some(pv) = st.preview.as_mut().filter(|p| p.token == token) {
                pv.body = match res {
                    Ok(t) => PreviewBody::Text(t),
                    Err(e) => PreviewBody::Failed(e),
                };
                tx.instant();
            }
        });
    });
}

fn read_text_file(path: &str) -> Result<String, String> {
    let meta = std::fs::metadata(path).map_err(|e| format!("读取文件失败：{e}"))?;
    if meta.is_dir() {
        return Err("这是一个目录".into());
    }
    const LIMIT: u64 = 4 * 1024 * 1024;
    let truncated = meta.len() > LIMIT;
    let bytes = if truncated {
        use std::io::Read;
        let mut f = std::fs::File::open(path).map_err(|e| format!("打开文件失败：{e}"))?;
        let mut buf = vec![0u8; LIMIT as usize];
        let n = f.read(&mut buf).map_err(|e| format!("读取文件失败：{e}"))?;
        buf.truncate(n);
        buf
    } else {
        std::fs::read(path).map_err(|e| format!("读取文件失败：{e}"))?
    };
    if bytes.contains(&0) {
        return Err("这是二进制文件，无法按文本预览".into());
    }
    let mut text = String::from_utf8_lossy(&bytes).into_owned();
    if truncated {
        text.push_str("\n\n…（文件过大，仅显示前 4 MB）");
    }
    Ok(text)
}

pub fn poll(st: &mut State, tx: &mut rune::Tx) -> bool {
    let Some(pv) = st.preview.as_mut() else { return false };
    match &mut pv.body {
        PreviewBody::Image(iv) => {
            let ready = iv.image.is_ready();
            let has_err = iv.image.error().is_some();
            let changed = ready != iv.last_ready || has_err != iv.last_err;
            iv.last_ready = ready;
            iv.last_err = has_err;
            if changed {
                tx.instant();
            }
            changed
        }
        PreviewBody::Document(doc) => {
            let (ready, has_err) = match &doc.page_image {
                Some(img) => (img.is_ready(), img.error().is_some()),
                None => (false, false),
            };
            let changed = ready != doc.last_ready || has_err != doc.last_err;
            doc.last_ready = ready;
            doc.last_err = has_err;
            if changed {
                tx.instant();
            }
            changed
        }
        PreviewBody::Media(m) => {
            let playing = m.player.is_playing();
            let seeking = m.player.is_seeking();
            if playing || seeking {
                tx.wake_after(Duration::from_millis(33));
            }
            let time = m.player.time();
            let changed = (time - m.last_time).abs() > 0.002 || seeking != m.last_seeking || playing != m.last_playing;
            m.last_time = time;
            m.last_seeking = seeking;
            m.last_playing = playing;
            changed
        }
        _ => false,
    }
}

pub fn handle_key(st: &mut State, key: &rune::Key, tx: &mut rune::Tx) -> bool {
    if st.preview.is_none() {
        return false;
    }
    if matches!(key, rune::Key::Escape) {
        st.preview = None;
        return true;
    }
    let is_doc = st.preview.as_ref().is_some_and(|p| matches!(p.body, PreviewBody::Document(_)));
    match key {
        rune::Key::Text(t) if t == " " => toggle_media(st),
        rune::Key::Text(t) if t == "m" || t == "M" => toggle_mute(st),
        rune::Key::Left => {
            if is_doc {
                change_page(st, -1);
            } else {
                seek_media(st, -5.0);
            }
        }
        rune::Key::Right => {
            if is_doc {
                change_page(st, 1);
            } else {
                seek_media(st, 5.0);
            }
        }
        rune::Key::Up if is_doc => change_page(st, -1),
        rune::Key::Down if is_doc => change_page(st, 1),
        rune::Key::Text(t) if t == "+" || t == "=" => zoom_image(st, 1.25),
        rune::Key::Text(t) if t == "-" || t == "_" => zoom_image(st, 0.8),
        rune::Key::Text(t) if t == "0" => {
            if let Some(pv) = st.preview.as_mut()
                && let PreviewBody::Image(iv) = &mut pv.body
            {
                iv.zoom = 1.0;
                iv.pan = [0.0, 0.0];
            }
        }
        rune::Key::Text(t) if t == "r" || t == "R" => {
            if let Some(pv) = st.preview.as_mut()
                && let PreviewBody::Model(m) = &mut pv.body
            {
                m.reset_camera();
            }
        }
        _ => {}
    }
    tx.instant();
    true
}

pub fn toggle_media(st: &mut State) {
    let Some(pv) = st.preview.as_mut() else { return };
    let PreviewBody::Media(m) = &mut pv.body else { return };
    if m.player.is_playing() {
        m.player.pause();
    } else {
        if matches!(m.player.state(), PlayerState::Ended) {
            m.player.seek(0.0);
        }
        m.player.play();
    }
}

pub fn toggle_mute(st: &mut State) {
    let Some(pv) = st.preview.as_mut() else { return };
    let PreviewBody::Media(m) = &mut pv.body else { return };
    m.player.set_muted(!m.player.muted());
}

fn seek_media(st: &mut State, delta: f64) {
    let Some(pv) = st.preview.as_mut() else { return };
    let PreviewBody::Media(m) = &mut pv.body else { return };
    let dur = m.player.duration().filter(|d| *d > 0.0).unwrap_or(f64::INFINITY);
    let target = (m.player.time() + delta).clamp(0.0, dur);
    m.player.seek(target);
}

pub fn change_page(st: &mut State, delta: i32) {
    let cache = st.image_cache.clone();
    let Some(pv) = st.preview.as_mut() else { return };
    let PreviewBody::Document(doc) = &mut pv.body else { return };
    if doc.pages.is_empty() {
        return;
    }
    let last = doc.pages.len() as i32 - 1;
    let next = (doc.page as i32 + delta).clamp(0, last) as usize;
    if next == doc.page {
        return;
    }
    doc.page = next;
    doc.page_image = cache.map(|c| c.file_scaled(&doc.pages[next], 1600.0, 1.0));
    doc.last_ready = doc.page_image.as_ref().is_some_and(|i| i.is_ready());
    doc.last_err = doc.page_image.as_ref().is_some_and(|i| i.error().is_some());
}

pub fn zoom_image(st: &mut State, factor: f32) {
    let Some(pv) = st.preview.as_mut() else { return };
    let PreviewBody::Image(iv) = &mut pv.body else { return };
    iv.zoom = (iv.zoom * factor).clamp(0.1, 20.0);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_common_file_types() {
        assert_eq!(kind_for_path("/a/b.png"), PreviewKind::Image);
        assert_eq!(kind_for_path("/a/b.SVG"), PreviewKind::Image);
        assert_eq!(kind_for_path("/a/b.mp3"), PreviewKind::Audio);
        assert_eq!(kind_for_path("/a/b.mp4"), PreviewKind::Video);
        assert_eq!(kind_for_path("/a/b.glb"), PreviewKind::Model3D);
        assert_eq!(kind_for_path("/a/b.pdf"), PreviewKind::Pdf);
        assert_eq!(kind_for_path("/a/b.docx"), PreviewKind::Office);
        assert_eq!(kind_for_path("/a/b.rs"), PreviewKind::Text);
        assert_eq!(kind_for_path("/a/b.bin"), PreviewKind::Unsupported);
    }

    #[test]
    fn splits_markers_images_and_local_links() {
        let text = "看图\n[[conch-image:/tmp/x.png]]\n![alt](/tmp/y.jpg)\n[报告](/tmp/r.pdf)\n[md](/tmp/a.md) [web](https://example.com/a.png)\n```\n[[conch-image:/tmp/code.png]]\n```";
        let segs = split_segments(text);
        let media: Vec<(&str, PreviewKind)> = segs
            .iter()
            .filter_map(|s| match s {
                Segment::Media { path, kind, .. } => Some((path.as_str(), *kind)),
                _ => None,
            })
            .collect();
        assert_eq!(
            media,
            vec![
                ("/tmp/x.png", PreviewKind::Image),
                ("/tmp/y.jpg", PreviewKind::Image),
                ("/tmp/r.pdf", PreviewKind::Pdf),
            ]
        );
    }

    #[test]
    fn ignores_markers_inside_inline_code() {
        let text = "标记：`[[conch-image:...]]`、`[[conch-file:...]]`、`![alt](/abs/path.png)`、`[label](/abs/path.pdf)`。";
        let segs = split_segments(text);
        assert_eq!(segs, vec![Segment::Text(text.to_string())]);
        let segs2 = split_segments("行内 `code` 后接 [[conch-image:/tmp/real.png]] 与 ``[[conch-3d:/tmp/fake.glb]]``");
        let media: Vec<&str> = segs2
            .iter()
            .filter_map(|s| match s {
                Segment::Media { path, .. } => Some(path.as_str()),
                _ => None,
            })
            .collect();
        assert_eq!(media, vec!["/tmp/real.png"]);
    }

    #[test]
    fn parses_user_attachment_header() {
        let (atts, body) =
            parse_user_attachments("[附件图片: /tmp/a.png]\n[附件文件: /tmp/b.pdf]\n\n帮我看看");
        assert_eq!(atts, vec![(true, "/tmp/a.png".to_string()), (false, "/tmp/b.pdf".to_string())]);
        assert_eq!(body, "帮我看看");
    }

    #[test]
    fn opens_local_svg_image_preview() {
        let path = std::env::temp_dir().join("conch-preview-test.svg");
        std::fs::write(
            &path,
            r##"<svg xmlns="http://www.w3.org/2000/svg" width="32" height="16"><rect width="32" height="16" fill="#3b82f6"/></svg>"##,
        )
        .unwrap();
        let mut st = crate::State::new(None);
        st.image_cache = Some(Arc::new(rune::ImageCache::new(Arc::new(|| {}))));
        open(&mut st, path.to_str().unwrap());
        let pv = st.preview.as_ref().expect("preview opened");
        assert_eq!(pv.kind, PreviewKind::Image);
        let PreviewBody::Image(iv) = &pv.body else { panic!("expected image body") };
        iv.image.wait().expect("svg decoded");
        assert!(iv.image.is_ready());
        st.preview = None;
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn normalizes_file_urls() {
        assert_eq!(normalize_path("file:///tmp/a%20b.png"), "/tmp/a b.png");
        assert_eq!(normalize_path(" \"/tmp/x.png\" "), "/tmp/x.png");
    }

    #[test]
    fn headless_click_thumbnail_opens_and_wakes_on_decode() {
        let path = std::env::temp_dir().join(format!("conch-thumb-click-{}.png", std::process::id()));
        let (w, h) = (640u32, 360u32);
        let mut rgba = vec![0u8; (w as usize) * (h as usize) * 4];
        for px in rgba.chunks_exact_mut(4) {
            px.copy_from_slice(&[56, 130, 246, 255]);
        }
        let png = rune::Pixels::from_rgba(w, h, rgba).to_png().expect("encode png");
        std::fs::write(&path, png).expect("write png");
        let path_str = path.to_string_lossy().into_owned();

        let mut spec = rune::AppSpec::new(
            "conch-thumb-test",
            (1280.0, 800.0),
            || unreachable!(),
            crate::view::view,
        );
        spec.setup = Some(crate::app_setup);
        spec.poll = Some(crate::app_poll);

        let mut rt = rune::App::new(spec)
            .init(move || {
                let mut st = crate::State::new(None);
                let conv = crate::model::Conversation {
                    id: "c-thumb".into(),
                    host_id: "local".into(),
                    host_name: "本机".into(),
                    kind: crate::model::AgentKind::Claude,
                    cwd: "/tmp".into(),
                    title: "缩略图测试".into(),
                    worktree_branch: String::new(),
                    role: crate::model::ConvRole::Standalone,
                    model_override: None,
                    permission: crate::model::PermissionPolicy::Auto,
                    session_id: None,
                    history_path: None,
                    run_dir: None,
                    remote_pid: None,
                    input_holder_pid: None,
                    status: crate::model::ConvStatus::Idle,
                    loading_history: false,
                    items: vec![crate::model::ChatItem::User {
                        text: format!("[附件图片: {path_str}]\n\n看下这张图"),
                    }],
                    expanded_groups: Default::default(),
                    expanded_items: Default::default(),
                    step_card_overrides: Default::default(),
                    usage: Default::default(),
                    live_telemetry: None,
                    loading_telemetry: false,
                    selected_quota_group: None,
                    turn_started_at: None,
                    last_turn_secs: None,
                    attachments: Vec::new(),
                    draft: String::new(),
                    diff_text: String::new(),
                    worktrees: Vec::new(),
                    last_error: String::new(),
                    pending_followups: Vec::new(),
                    history_epoch: 0,
                    live_write_seq: 0,
                    user_stopped_at: None,
                };
                st.conversations.push(conv);
                st.open_conversation_with_mode("c-thumb".into(), None);
                st
            })
            .headless_runtime((1280.0, 800.0), rune::Env::new(true, 1.0));
        rt.frame(0.0);

        // 找到聊天流内的缩略图卡片并真实点击
        let thumb_el = rt
            .elements()
            .into_iter()
            .find(|e| e.key.as_deref().is_some_and(|k| k.starts_with("att-") && k.ends_with("-0-0")))
            .expect("thumbnail card should render in chat stream");
        assert!(thumb_el.rect[2] >= 20.0 && thumb_el.rect[3] >= 20.0, "thumb rect collapsed: {:?}", thumb_el.rect);

        let cx = thumb_el.rect[0] + thumb_el.rect[2] * 0.5;
        let cy = thumb_el.rect[1] + thumb_el.rect[3] * 0.5;
        rt.pointer_down(cx, cy);
        rt.pointer_up(cx, cy);
        rt.frame(1.0 / 60.0);

        let pv = rt.state.preview.as_ref().expect("clicking thumbnail must open preview overlay");
        assert_eq!(pv.kind, PreviewKind::Image);
        let PreviewBody::Image(iv) = &pv.body else { panic!("expected PreviewBody::Image") };
        let img = iv.image.clone();
        img.wait().expect("full-res preview image decoded");
        assert!(img.is_ready());

        // 模拟 waker 唤醒后的下一帧：由 runtime 自身驱动 app_poll，必须检测到解码完成并重绘出 `pv-img-vp`
        rt.frame(2.0 / 60.0);
        let vp_el = rt
            .elements()
            .into_iter()
            .find(|e| e.key.as_deref() == Some("pv-img-vp"))
            .expect("decoded fullscreen image viewport pv-img-vp should render");

        // 稳态后再 poll 一次必须返回 false，避免空转刷帧
        let mut tx = rune::Tx::default();
        assert!(!poll(&mut rt.state, &mut tx), "second poll without state change must be idle");

        // 拖动平移不关闭预览
        let vx = vp_el.rect[0] + vp_el.rect[2] * 0.5;
        let vy = vp_el.rect[1] + vp_el.rect[3] * 0.5;
        rt.pointer_down(vx, vy);
        rt.pointer_move(vx + 40.0, vy + 25.0);
        rt.pointer_up(vx + 40.0, vy + 25.0);
        rt.frame(3.0 / 60.0);
        assert!(rt.state.preview.is_some(), "dragging image should pan, not close preview");

        // 单击大图关闭预览
        rt.pointer_down(vx, vy);
        rt.pointer_up(vx, vy);
        rt.frame(4.0 / 60.0);
        assert!(rt.state.preview.is_none(), "clicking preview image without drag should close preview");

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn poll_reports_error_transition_for_missing_image() {
        let mut st = crate::State::new(None);
        st.image_cache = Some(Arc::new(rune::ImageCache::new(Arc::new(|| {}))));
        open(&mut st, "/tmp/conch-definitely-does-not-exist-preview.png");
        let PreviewBody::Image(iv) = &st.preview.as_ref().unwrap().body else {
            panic!("expected image preview");
        };
        let img = iv.image.clone();
        let was_err = iv.last_err;
        assert!(img.wait().is_err());
        let mut tx = rune::Tx::default();
        let woke = poll(&mut st, &mut tx);
        if !was_err {
            assert!(woke, "poll must wake redraw when image decode fails");
        }
        assert!(!poll(&mut st, &mut tx));
    }
}
