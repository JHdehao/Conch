//! Alma 风格中性石墨灰极简设计系统（三套主题）：
//! 1. SoftDark / Frosted（默认柔暗护眼石墨 + 轻磨砂，防 CJK 细笔画晕光）
//! 2. Dark（深邃黑曜石墨）
//! 3. Light（极简白瓷浅色）

use std::sync::atomic::{AtomicU32, Ordering};

use rune::{BackdropBlur, Color, El, Shadow, TextStyle};

static FONT_SCALE_BITS: AtomicU32 = AtomicU32::new(1.12_f32.to_bits());

pub fn font_scale() -> f32 {
    f32::from_bits(FONT_SCALE_BITS.load(Ordering::Relaxed)).clamp(0.85, 1.45)
}

pub fn set_font_scale(scale: f32) {
    let clamped = if scale.is_finite() { scale.clamp(0.85, 1.45) } else { 1.12 };
    FONT_SCALE_BITS.store(clamped.to_bits(), Ordering::Relaxed);
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
pub enum FontSizePreset {
    Small,
    Normal,
    #[default]
    Comfortable,
    Large,
    XLarge,
}

impl FontSizePreset {
    pub const ALL: [Self; 5] = [Self::Small, Self::Normal, Self::Comfortable, Self::Large, Self::XLarge];

    pub fn id(self) -> &'static str {
        match self {
            Self::Small => "fs_small",
            Self::Normal => "fs_normal",
            Self::Comfortable => "fs_comfortable",
            Self::Large => "fs_large",
            Self::XLarge => "fs_xlarge",
        }
    }

    pub fn from_id(id: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|p| p.id() == id)
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Small => "紧凑 (92%)",
            Self::Normal => "标准 (100%)",
            Self::Comfortable => "舒适 (112%)",
            Self::Large => "大号 (122%)",
            Self::XLarge => "超大 (134%)",
        }
    }

    pub fn scale(self) -> f32 {
        match self {
            Self::Small => 0.92,
            Self::Normal => 1.00,
            Self::Comfortable => 1.12,
            Self::Large => 1.22,
            Self::XLarge => 1.34,
        }
    }

    pub fn step(self, delta: i32) -> Self {
        let idx = Self::ALL.iter().position(|&p| p == self).unwrap_or(2) as i32;
        let next = (idx + delta).clamp(0, (Self::ALL.len() - 1) as i32) as usize;
        Self::ALL[next]
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
pub enum FontStylePreset {
    #[default]
    Modern,
    SourceHan,
    WenKai,
    Editorial,
    Mono,
}

impl FontStylePreset {
    pub const ALL: [Self; 5] = [Self::Modern, Self::SourceHan, Self::WenKai, Self::Editorial, Self::Mono];

    pub fn id(self) -> &'static str {
        match self {
            Self::Modern => "ff_modern",
            Self::SourceHan => "ff_source_han",
            Self::WenKai => "ff_wenkai",
            Self::Editorial => "ff_editorial",
            Self::Mono => "ff_mono",
        }
    }

    pub fn from_id(id: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|p| p.id() == id)
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Modern => "现代无衬线 (Inter + 更纱)",
            Self::SourceHan => "清晰黑体 (思源黑体)",
            Self::WenKai => "人文楷书 (霞鹜文楷)",
            Self::Editorial => "书卷宋体 (Editorial)",
            Self::Mono => "极客等宽 (JetBrains Mono)",
        }
    }

    pub fn families(self) -> (&'static str, &'static str) {
        match self {
            Self::Modern => (
                "Inter, Sarasa UI SC, Noto Sans CJK SC, sans-serif",
                "JetBrains Mono, Sarasa Mono SC, monospace",
            ),
            Self::SourceHan => (
                "Inter, 思源黑体 CN, Noto Sans CJK SC, sans-serif",
                "JetBrains Mono, Sarasa Mono SC, monospace",
            ),
            Self::WenKai => (
                "Inter, 霞鹜文楷, Sarasa UI SC, sans-serif",
                "JetBrains Mono, 霞鹜文楷等宽, Sarasa Mono SC, monospace",
            ),
            Self::Editorial => (
                "Liberation Serif, 思源宋体 CN, Noto Serif CJK SC, serif",
                "JetBrains Mono, Sarasa Mono SC, monospace",
            ),
            Self::Mono => (
                "JetBrains Mono, Sarasa Mono SC, monospace",
                "JetBrains Mono, Sarasa Mono SC, monospace",
            ),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ThemeKind {
    Dark,
    Frosted,
    Light,
}

impl ThemeKind {
    pub fn icon(self) -> &'static str {
        match self {
            ThemeKind::Dark => "☾",
            ThemeKind::Frosted => "◐",
            ThemeKind::Light => "☀",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default, serde::Serialize, serde::Deserialize)]
pub enum ThemeMode {
    #[default]
    Frosted,
    Dark,
    Light,
}

impl ThemeMode {
    pub fn resolve(self, _system_dark: bool) -> ThemeKind {
        match self {
            ThemeMode::Dark => ThemeKind::Dark,
            ThemeMode::Frosted => ThemeKind::Frosted,
            ThemeMode::Light => ThemeKind::Light,
        }
    }

    pub fn next(self) -> Self {
        match self {
            ThemeMode::Frosted => ThemeMode::Dark,
            ThemeMode::Dark => ThemeMode::Light,
            ThemeMode::Light => ThemeMode::Frosted,
        }
    }
}

/// 现代克制圆角刻度：主容器全出血 0px，交互行与控件柔润适度（6~14px）。
#[allow(dead_code)]
pub mod radius {
    pub const BAR: f32 = 1.5;
    pub const BADGE: f32 = 5.0;
    pub const CONTROL: f32 = 7.0;
    pub const ROW: f32 = 8.0;
    pub const MODAL: f32 = 12.0;
    pub const COMPOSER: f32 = 14.0;
    pub const PILL: f32 = 999.0;
    pub const DOT: f32 = 999.0;
}

/// 动态呼吸感排版字阶：随用户所选字号倍率全局等比缩放，数字全面启用 `'tnum' 1` 等宽对齐。
#[allow(dead_code)]
pub mod ty {
    use super::{TextStyle, font_scale};

    const TNUM: &str = "'tnum' 1";

    #[inline]
    fn scaled(size: f32, weight: f32, lh: f32) -> TextStyle {
        let k = font_scale();
        TextStyle::new((size * k * 2.0).round() * 0.5, weight).lh((lh * k).round())
    }

    pub fn brand() -> TextStyle {
        scaled(12.5, 700.0, 18.0).tracking(1.4)
    }
    pub fn page_title() -> TextStyle {
        scaled(16.0, 600.0, 22.0).tracking(-0.2)
    }
    pub fn section() -> TextStyle {
        scaled(11.5, 600.0, 16.0).tracking(0.3)
    }
    pub fn heading() -> TextStyle {
        scaled(15.0, 600.0, 22.0).tracking(-0.15)
    }
    pub fn body() -> TextStyle {
        scaled(13.5, 400.0, 21.0)
    }
    pub fn body_medium() -> TextStyle {
        scaled(13.5, 500.0, 21.0)
    }
    pub fn body_strong() -> TextStyle {
        scaled(13.5, 600.0, 21.0)
    }
    pub fn label() -> TextStyle {
        scaled(12.5, 400.0, 17.5)
    }
    pub fn label_medium() -> TextStyle {
        scaled(12.5, 500.0, 17.5)
    }
    pub fn micro() -> TextStyle {
        scaled(11.0, 500.0, 15.0).tracking(0.15)
    }
    pub fn mono() -> TextStyle {
        scaled(12.5, 400.0, 18.5).mono().features(TNUM)
    }
    pub fn mono_medium() -> TextStyle {
        scaled(12.5, 500.0, 18.5).mono().features(TNUM)
    }
    pub fn mono_small() -> TextStyle {
        scaled(11.5, 400.0, 17.0).mono().features(TNUM)
    }
    pub fn hero_metric() -> TextStyle {
        scaled(28.0, 500.0, 32.0).mono().features(TNUM).tracking(-0.8)
    }
    pub fn metric_sm() -> TextStyle {
        scaled(17.0, 500.0, 22.0).mono().features(TNUM)
    }
}

#[allow(dead_code)]
#[derive(Clone, Copy, Debug)]
pub struct Palette {
    pub dark: bool,
    pub frosted: bool,
    /// 主画布底色
    pub ground: Color,
    /// 侧栏沉降层
    pub substrate: Color,
    /// 卡片、Composer 与浮层表面
    pub panel: Color,
    /// 内嵌柔和控件底
    pub well: Color,
    /// 用户消息柔和气泡底
    pub user_bubble: Color,
    /// 代码块独立底色与发丝边
    pub code_bg: Color,
    pub code_edge: Color,
    /// 极淡结构气缝
    pub hairline: Color,
    /// 悬停/浮层细边
    pub edge: Color,
    /// 磨砂表层高光细边（仅 Frosted 主题可见，其余透明）
    pub rim: Color,
    /// 悬停轻浮面
    pub hover: Color,
    /// 选中态柔和中性高亮底
    pub selected_wash: Color,
    /// 选中高亮微指示条
    pub selected_bar: Color,
    /// 主文字
    pub ink: Color,
    /// 次要文字
    pub ink_muted: Color,
    /// 静谧辅助文字
    pub ink_faint: Color,
    /// 主操作按钮（纯黑白反色，无花哨高饱和蓝底）
    pub primary_fill: Color,
    pub primary_hover: Color,
    pub primary_ink: Color,
    /// 中性轻表面按钮
    pub btn_fill: Color,
    pub btn_hover: Color,
    /// 克制强调色（仅用于运行微标/焦点/链接，绝不大面积铺底）
    pub accent: Color,
    pub accent_wash: Color,
    /// Alma 标志性「等你处理 / Needs you」暖陶琥珀点缀
    pub needs_you: Color,
    pub needs_you_wash: Color,
    /// 语义状态色
    pub ok: Color,
    pub ok_wash: Color,
    pub warn: Color,
    pub warn_wash: Color,
    pub err: Color,
    pub err_wash: Color,
    pub info: Color,
    pub info_wash: Color,
}

impl Palette {
    pub fn of(kind: ThemeKind) -> Self {
        match kind {
            ThemeKind::Dark => Self::obsidian(),
            ThemeKind::Frosted => Self::frosted(),
            ThemeKind::Light => Self::mist(),
        }
    }

    /// Deep Graphite（对齐 Alma Dark：#1A1A1E 画布 + #141417 侧栏 + #232327 卡片，零色偏纯中性暗色）
    pub fn obsidian() -> Self {
        let ink = Color::srgba_u8(237, 237, 241, 255); // #ededf1
        let accent = Color::srgba_u8(168, 178, 198, 255); // 克制冷银灰蓝
        let needs_you = Color::srgba_u8(216, 146, 102, 255); // Alma 暖陶土琥珀
        let ok = Color::srgba_u8(94, 194, 134, 255);
        let warn = Color::srgba_u8(224, 162, 92, 255);
        let err = Color::srgba_u8(238, 126, 118, 255);
        let info = Color::srgba_u8(142, 166, 214, 255);
        Self {
            dark: true,
            frosted: false,
            ground: Color::srgba_u8(26, 26, 30, 255),        // #1a1a1e
            substrate: Color::srgba_u8(20, 20, 23, 255),     // #141417
            panel: Color::srgba_u8(35, 35, 39, 255),         // #232327
            well: Color::srgba_u8(43, 43, 49, 255),          // #2b2b31
            user_bubble: Color::srgba_u8(39, 39, 44, 255),   // #27272c
            code_bg: Color::srgba_u8(29, 29, 33, 255),       // #1d1d21
            code_edge: Color::srgba_u8(46, 46, 52, 255),     // #2e2e34
            hairline: ink.alpha(0.065),
            edge: Color::srgba_u8(52, 52, 59, 255),          // #34343b
            rim: Color::TRANSPARENT,
            hover: ink.alpha(0.05),
            selected_wash: Color::srgba_u8(44, 44, 50, 255), // #2c2c32
            selected_bar: Color::srgba_u8(206, 208, 214, 255),
            ink,
            ink_muted: Color::srgba_u8(178, 178, 188, 255),  // #b2b2bc
            ink_faint: Color::srgba_u8(126, 126, 136, 255),  // #7e7e88
            primary_fill: Color::srgba_u8(232, 232, 236, 255),
            primary_hover: Color::srgba_u8(248, 248, 250, 255),
            primary_ink: Color::srgba_u8(22, 22, 26, 255),
            btn_fill: ink.alpha(0.065),
            btn_hover: ink.alpha(0.11),
            accent,
            accent_wash: Color::srgba_u8(52, 54, 62, 255),
            needs_you,
            needs_you_wash: needs_you.alpha(0.14),
            ok,
            ok_wash: ok.alpha(0.12),
            warn,
            warn_wash: warn.alpha(0.13),
            err,
            err_wash: err.alpha(0.14),
            info,
            info_wash: info.alpha(0.13),
        }
    }

    /// Soft Graphite（默认，对齐 Alma SoftDark：#202024 护眼柔暗石墨 + 轻磨砂浮层，专为长时间中英文阅读防晕光）
    pub fn frosted() -> Self {
        let ink = Color::srgba_u8(230, 230, 235, 255); // #e6e6eb (12.3:1 护眼对比度)
        let accent = Color::srgba_u8(174, 184, 202, 255);
        let needs_you = Color::srgba_u8(220, 150, 106, 255);
        let ok = Color::srgba_u8(98, 198, 138, 255);
        let warn = Color::srgba_u8(228, 168, 98, 255);
        let err = Color::srgba_u8(240, 130, 122, 255);
        let info = Color::srgba_u8(148, 172, 218, 255);
        Self {
            dark: true,
            frosted: true,
            ground: Color::srgba_u8(32, 32, 36, 255),        // #202024
            substrate: Color::srgba_u8(25, 25, 29, 255),     // #19191d
            panel: Color::srgba_u8(41, 41, 46, 242),         // #29292e (微透磨砂)
            well: Color::srgba_u8(50, 50, 56, 210),          // #323238
            user_bubble: Color::srgba_u8(45, 45, 51, 255),   // #2d2d33
            code_bg: Color::srgba_u8(36, 36, 41, 255),       // #242429
            code_edge: Color::srgba_u8(54, 54, 61, 255),     // #36363d
            hairline: ink.alpha(0.072),
            edge: Color::srgba_u8(58, 58, 66, 255),          // #3a3a42
            rim: ink.alpha(0.10),
            hover: ink.alpha(0.055),
            selected_wash: Color::srgba_u8(52, 52, 59, 255), // #34343b
            selected_bar: Color::srgba_u8(210, 212, 218, 255),
            ink,
            ink_muted: Color::srgba_u8(184, 184, 194, 255),  // #b8b8c2
            ink_faint: Color::srgba_u8(142, 142, 152, 255),  // #8e8e98
            primary_fill: Color::srgba_u8(236, 236, 240, 255),
            primary_hover: Color::srgba_u8(250, 250, 252, 255),
            primary_ink: Color::srgba_u8(24, 24, 28, 255),
            btn_fill: ink.alpha(0.07),
            btn_hover: ink.alpha(0.12),
            accent,
            accent_wash: Color::srgba_u8(56, 58, 66, 255),
            needs_you,
            needs_you_wash: needs_you.alpha(0.15),
            ok,
            ok_wash: ok.alpha(0.13),
            warn,
            warn_wash: warn.alpha(0.14),
            err,
            err_wash: err.alpha(0.15),
            info,
            info_wash: info.alpha(0.14),
        }
    }

    /// Porcelain Light（对齐 Alma Light：纯白阅读画布 + #F5F5F7 侧栏 + #E3E3E8 极细发丝边，零色偏）
    pub fn mist() -> Self {
        let ink = Color::srgba_u8(28, 28, 33, 255); // #1c1c21
        let accent = Color::srgba_u8(69, 71, 78, 255); // #45474e 柔和石墨
        let needs_you = Color::srgba_u8(198, 114, 62, 255);
        let ok = Color::srgba_u8(36, 148, 86, 255);
        let warn = Color::srgba_u8(188, 118, 34, 255);
        let err = Color::srgba_u8(214, 69, 69, 255);
        let info = Color::srgba_u8(64, 108, 178, 255);
        Self {
            dark: false,
            frosted: false,
            ground: Color::srgba_u8(255, 255, 255, 255),     // #ffffff
            substrate: Color::srgba_u8(245, 245, 247, 255),  // #f5f5f7
            panel: Color::srgba_u8(255, 255, 255, 255),      // #ffffff
            well: Color::srgba_u8(241, 241, 244, 255),       // #f1f1f4
            user_bubble: Color::srgba_u8(243, 243, 246, 255),// #f3f3f6
            code_bg: Color::srgba_u8(248, 248, 250, 255),    // #f8f8fa
            code_edge: Color::srgba_u8(232, 232, 237, 255),  // #e8e8ed
            hairline: Color::srgba_u8(232, 232, 237, 255),
            edge: Color::srgba_u8(224, 224, 230, 255),       // #e0e0e6
            rim: Color::TRANSPARENT,
            hover: ink.alpha(0.042),
            selected_wash: Color::srgba_u8(235, 235, 240, 255), // #ebebf0
            selected_bar: Color::srgba_u8(69, 71, 78, 255),
            ink,
            ink_muted: Color::srgba_u8(82, 82, 92, 255),     // #52525c
            ink_faint: Color::srgba_u8(133, 133, 142, 255),  // #85858e
            primary_fill: Color::srgba_u8(34, 34, 40, 255),
            primary_hover: Color::srgba_u8(52, 52, 60, 255),
            primary_ink: Color::srgba_u8(255, 255, 255, 255),
            btn_fill: ink.alpha(0.048),
            btn_hover: ink.alpha(0.088),
            accent,
            accent_wash: Color::srgba_u8(233, 233, 238, 255),
            needs_you,
            needs_you_wash: needs_you.alpha(0.11),
            ok,
            ok_wash: ok.alpha(0.10),
            warn,
            warn_wash: warn.alpha(0.11),
            err,
            err_wash: err.alpha(0.10),
            info,
            info_wash: info.alpha(0.10),
        }
    }

    /// 磨砂主题下给浮层/抽屉附加 Rune 原生 GPU 光学磨砂模糊
    pub fn apply_glass(&self, e: El, sigma: f32) -> El {
        if self.frosted {
            e.backdrop_blur(BackdropBlur::new(sigma).saturate(1.08).contrast(1.02))
        } else {
            e
        }
    }

    /// 克制微光晕（仅用于状态小点）
    pub fn glow(&self, color: Color, blur: f32) -> Shadow {
        Shadow {
            blur: blur * 0.7,
            spread: 0.25,
            color: color.alpha(if self.dark { 0.36 } else { 0.22 }),
            ..Shadow::default()
        }
    }

    /// Alma 风格轻盈悬浮阴影（极克制，以 1px 发丝边为主、阴影仅托底）
    pub fn composer_shadow(&self) -> Shadow {
        Shadow {
            y: if self.dark { 4.0 } else { 2.0 },
            blur: if self.dark { 16.0 } else { 12.0 },
            spread: 0.0,
            color: if self.dark {
                Color::BLACK.alpha(0.26)
            } else {
                self.ink.alpha(0.055)
            },
            ..Shadow::default()
        }
    }

    #[allow(dead_code)]
    pub fn status(&self, status: &str) -> (&'static str, Color, Color) {
        match status {
            "up" => ("正常", self.ok, self.ok_wash),
            "down" => ("故障", self.err, self.err_wash),
            "degraded" => ("降级", self.warn, self.warn_wash),
            "maintenance" => ("维护", self.info, self.info_wash),
            "paused" => ("暂停", self.ink_faint, self.well),
            _ => ("待检", self.ink_faint, self.well),
        }
    }
}
