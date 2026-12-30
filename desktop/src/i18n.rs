//! 桌面端中英双语国际化（`i18n`）。
//! - 默认跟随系统 `LC_ALL` / `LC_MESSAGES` / `LANG` 自动选择（`zh*` -> 中文，其余 -> English）
//! - 支持 `--lang en|zh` 启动参数覆盖，以及顶栏一键切换并持久化到 `ui-prefs.json`
//! - 单元测试默认固定为中文（避免因宿主 locale 变动影响既有中文断言）

use std::sync::atomic::{AtomicU8, Ordering};

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Lang {
    #[default]
    Zh,
    En,
}

impl Lang {
    pub fn from_arg(raw: &str) -> Option<Self> {
        let s = raw.trim().to_ascii_lowercase();
        if s.starts_with("zh") || s == "cn" {
            Some(Lang::Zh)
        } else if s.starts_with("en") {
            Some(Lang::En)
        } else {
            None
        }
    }

    #[allow(dead_code)]
    pub fn code(self) -> &'static str {
        match self {
            Lang::Zh => "zh",
            Lang::En => "en",
        }
    }

    pub fn toggle_label(self) -> &'static str {
        match self {
            Lang::Zh => "EN",
            Lang::En => "中",
        }
    }

    pub fn toggle(self) -> Self {
        match self {
            Lang::Zh => Lang::En,
            Lang::En => Lang::Zh,
        }
    }
}

/// 0 = Zh, 1 = En
static CURRENT_LANG: AtomicU8 = AtomicU8::new(0);

pub fn detect_system_lang() -> Lang {
    for key in ["LC_ALL", "LC_MESSAGES", "LANG"] {
        if let Ok(val) = std::env::var(key) {
            let trimmed = val.trim();
            if !trimmed.is_empty() && trimmed != "C" && trimmed != "POSIX" {
                return if trimmed.to_ascii_lowercase().starts_with("zh") {
                    Lang::Zh
                } else {
                    Lang::En
                };
            }
        }
    }
    Lang::En
}

#[inline]
pub fn set_lang(lang: Lang) {
    CURRENT_LANG.store(if lang == Lang::En { 1 } else { 0 }, Ordering::Relaxed);
}

#[inline]
pub fn lang() -> Lang {
    if CURRENT_LANG.load(Ordering::Relaxed) == 1 {
        Lang::En
    } else {
        Lang::Zh
    }
}

#[inline]
pub fn is_en() -> bool {
    CURRENT_LANG.load(Ordering::Relaxed) == 1
}

pub fn toggle_lang() -> Lang {
    let next = lang().toggle();
    set_lang(next);
    next
}

#[inline]
pub fn tr<'a>(zh: &'a str, en: &'a str) -> &'a str {
    if is_en() { en } else { zh }
}

pub fn parse_lang_arg(args: &[String]) -> Option<Lang> {
    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        if a == "--lang" {
            if let Some(v) = args.get(i + 1) {
                return Lang::from_arg(v);
            }
        } else if let Some(v) = a.strip_prefix("--lang=") {
            return Lang::from_arg(v);
        }
        i += 1;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_lang_and_tr() {
        assert_eq!(parse_lang_arg(&["--lang".into(), "en".into()]), Some(Lang::En));
        assert_eq!(parse_lang_arg(&["--lang=zh_CN".into()]), Some(Lang::Zh));
        assert_eq!(parse_lang_arg(&["--demo".into()]), None);

        let prev = lang();
        set_lang(Lang::En);
        assert_eq!(tr("中文", "English"), "English");
        set_lang(Lang::Zh);
        assert_eq!(tr("中文", "English"), "中文");
        set_lang(prev);
    }
}
