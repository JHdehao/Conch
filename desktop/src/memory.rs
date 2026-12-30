//! 轻量跨代理共享记忆与编队预设持久化（零额外 UI 卡片、落盘 `~/.config/conch-rune/`）：
//! 1. **项目决策账本（Decision Ledger）**：按项目目录归档时间版本化共识，让 Claude / Codex / Agy / Freehand
//!    共享同一份项目决策历史，新开总控、Worker 或讨论室时静默注入上下文；
//! 2. **可复用编队预设（Team Presets）**：保存常用多代理讨论编队、主机分配与人设，在下拉菜单中一键切换。

use std::collections::HashMap;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::model::{AgentKind, now_unix_secs};
use crate::room::{RoomMemberDraft, RoomScheduleMode};

fn config_dir() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
    PathBuf::from(home).join(".config").join("conch-rune")
}

fn ledger_path() -> PathBuf {
    config_dir().join("ledger.json")
}

fn presets_path() -> PathBuf {
    config_dir().join("presets.json")
}

pub fn normalize_project_key(cwd: &str) -> String {
    let home = std::env::var("HOME").unwrap_or_default();
    let trimmed = cwd.trim().trim_end_matches('/');
    if trimmed.is_empty() || trimmed == "~" {
        return "~".into();
    }
    // 先将 Worktree 子目录归并回源项目目录，再折叠 `$HOME` 为 `~`，
    // 避免 `$HOME/proj/.worktrees/foo` 提前返回导致隔离 Worker 无法共享项目账本。
    let base = if let Some(idx) = trimmed.find("/.worktrees/") {
        trimmed[..idx].trim_end_matches('/')
    } else {
        trimmed
    };
    if base.is_empty() || base == "~" {
        return "~".into();
    }
    if !home.is_empty() {
        if base == home {
            return "~".into();
        }
        if let Some(rest) = base.strip_prefix(&format!("{home}/")) {
            return format!("~/{rest}");
        }
    }
    base.to_string()
}

/// 原子写盘（同目录临时文件 + 0600 权限 + rename），避免崩溃或并发读导致 JSON 截断。
fn atomic_write_json(path: &std::path::Path, content: &str) {
    let Some(dir) = path.parent() else { return };
    if std::fs::create_dir_all(dir).is_err() {
        return;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    }
    static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    let seq = SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let tmp = dir.join(format!(
        ".{}.tmp-{}-{}",
        path.file_name().and_then(|s| s.to_str()).unwrap_or("data"),
        std::process::id(),
        seq
    ));
    if std::fs::write(&tmp, content).is_ok() {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600));
        }
        if std::fs::rename(&tmp, path).is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DecisionEntry {
    pub version: u64,
    pub ts: u64,
    pub source: String,
    pub summary: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct DecisionLedger {
    /// key = 归一化后的项目目录（如 `~/data/projects/conch-rune`）
    pub projects: HashMap<String, Vec<DecisionEntry>>,
}

impl DecisionLedger {
    pub fn load() -> Self {
        let Ok(raw) = std::fs::read_to_string(ledger_path()) else {
            return Self::default();
        };
        serde_json::from_str(&raw).unwrap_or_default()
    }

    pub fn save(&self) {
        if let Ok(json) = serde_json::to_string_pretty(self) {
            atomic_write_json(&ledger_path(), &json);
        }
    }

    pub fn record(&mut self, cwd: &str, source: impl Into<String>, summary: impl Into<String>) {
        let clean: String = summary.into().trim().chars().take(280).collect();
        if clean.is_empty() {
            return;
        }
        let key = normalize_project_key(cwd);
        let list = self.projects.entry(key).or_default();
        // 避免完全相同的内容重复记入
        if list.last().is_some_and(|e| e.summary == clean) {
            return;
        }
        let next_ver = list.last().map(|e| e.version + 1).unwrap_or(1);
        list.push(DecisionEntry {
            version: next_ver,
            ts: now_unix_secs(),
            source: source.into(),
            summary: clean,
        });
        if list.len() > 24 {
            let drain = list.len() - 24;
            list.drain(0..drain);
        }
        self.save();
    }

    pub fn entries_for(&self, cwd: &str) -> &[DecisionEntry] {
        let key = normalize_project_key(cwd);
        self.projects.get(&key).map(Vec::as_slice).unwrap_or(&[])
    }

    pub fn clear_for(&mut self, cwd: &str) {
        let key = normalize_project_key(cwd);
        self.projects.remove(&key);
        self.save();
    }

    /// 生成可静默注入新会话/总控/讨论室的精炼项目共识块（最近 5 条，<= 700 字，防止上下文膨胀）。
    pub fn format_context_block(&self, cwd: &str) -> Option<String> {
        let entries = self.entries_for(cwd);
        if entries.is_empty() {
            return None;
        }
        let mut lines = Vec::new();
        let mut total_chars = 0usize;
        for e in entries.iter().rev().take(5).collect::<Vec<_>>().into_iter().rev() {
            let line = format!("- [v{} · {}] {}", e.version, e.source, e.summary);
            total_chars += line.chars().count();
            if total_chars > 720 && !lines.is_empty() {
                break;
            }
            lines.push(line);
        }
        if lines.is_empty() {
            None
        } else {
            Some(format!(
                "[项目共享共识（跨代理版本化记忆，以最新版本为准）]\n{}",
                lines.join("\n")
            ))
        }
    }

    /// 导出可读文本（供菜单「复制项目共识」）。
    pub fn export_text(&self, cwd: &str) -> String {
        let key = normalize_project_key(cwd);
        let entries = self.entries_for(cwd);
        if entries.is_empty() {
            return format!("项目 `{key}` 暂无共享共识记录。");
        }
        let mut out = vec![format!("# 项目共识账本：{key}")];
        for e in entries {
            out.push(format!("- v{} ({})：{}", e.version, e.source, e.summary));
        }
        out.join("\n")
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SavedPresetMember {
    pub enabled: bool,
    pub alias: String,
    pub host_id: String,
    pub kind: AgentKind,
    pub persona: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TeamPreset {
    pub name: String,
    pub mode: String,
    pub read_only_guard: bool,
    pub max_turns: usize,
    pub members: Vec<SavedPresetMember>,
    #[serde(default)]
    pub builtin: bool,
}

impl TeamPreset {
    pub fn schedule_mode(&self) -> RoomScheduleMode {
        match self.mode.as_str() {
            "mention" => RoomScheduleMode::MentionOnly,
            "round_robin" => RoomScheduleMode::RoundRobin,
            _ => RoomScheduleMode::FreePass,
        }
    }

    pub fn to_member_drafts(&self) -> Vec<RoomMemberDraft> {
        self.members
            .iter()
            .map(|m| RoomMemberDraft {
                enabled: m.enabled,
                alias: m.alias.clone(),
                host_id: m.host_id.clone(),
                kind: m.kind,
                persona: m.persona.clone(),
            })
            .collect()
    }
}

pub fn builtin_team_presets() -> Vec<TeamPreset> {
    let default_members = |en: [bool; 4]| -> Vec<SavedPresetMember> {
        vec![
            SavedPresetMember {
                enabled: en[0],
                alias: "Agy·架构师".into(),
                host_id: "local".into(),
                kind: AgentKind::Agy,
                persona: "关注整体结构、边界清晰度与长期可维护性，抓核心取舍。".into(),
            },
            SavedPresetMember {
                enabled: en[1],
                alias: "Claude·实战派".into(),
                host_id: "local".into(),
                kind: AgentKind::Claude,
                persona: "关注落地可行性、代码实证与边界条件，直给可执行方案。".into(),
            },
            SavedPresetMember {
                enabled: en[2],
                alias: "Codex·红队审计".into(),
                host_id: "local".into(),
                kind: AgentKind::Codex,
                persona: "专注找漏洞、并发竞态、性能隐患与反例，不和稀泥。".into(),
            },
            SavedPresetMember {
                enabled: en[3],
                alias: "Freehand·极简派".into(),
                host_id: "local".into(),
                kind: AgentKind::Freehand,
                persona: "用最少代码和最简单方案解决问题，反对一切过度设计。".into(),
            },
        ]
    };
    vec![
        TeamPreset {
            name: "架构评审 · 3 代理".into(),
            mode: "free_pass".into(),
            read_only_guard: true,
            max_turns: 14,
            members: default_members([true, true, true, false]),
            builtin: true,
        },
        TeamPreset {
            name: "快速双人 · 2 代理".into(),
            mode: "free_pass".into(),
            read_only_guard: true,
            max_turns: 8,
            members: default_members([true, true, false, false]),
            builtin: true,
        },
        TeamPreset {
            name: "红队审计 · 3 代理".into(),
            mode: "round_robin".into(),
            read_only_guard: true,
            max_turns: 12,
            members: default_members([false, true, true, true]),
            builtin: true,
        },
        TeamPreset {
            name: "全员圆桌 · 4 代理".into(),
            mode: "free_pass".into(),
            read_only_guard: true,
            max_turns: 18,
            members: default_members([true, true, true, true]),
            builtin: true,
        },
    ]
}

pub fn load_custom_presets() -> Vec<TeamPreset> {
    let Ok(raw) = std::fs::read_to_string(presets_path()) else {
        return Vec::new();
    };
    serde_json::from_str::<Vec<TeamPreset>>(&raw).unwrap_or_default()
}

pub fn save_custom_presets(list: &[TeamPreset]) {
    let custom: Vec<&TeamPreset> = list.iter().filter(|p| !p.builtin).collect();
    if let Ok(json) = serde_json::to_string_pretty(&custom) {
        atomic_write_json(&presets_path(), &json);
    }
}

/// 从讨论室会议纪要中提取可勾选的行动项清单（优先读「建议的下一步」章节，无则提取末段列表项）。
pub fn extract_proposed_actions(summary_md: &str) -> Vec<String> {
    let mut in_next_section = false;
    let mut actions = Vec::new();
    for raw in summary_md.lines() {
        let ln = raw.trim();
        if ln.starts_with("## ") || ln.starts_with("### ") {
            in_next_section = ln.contains("下一步") || ln.contains("行动") || ln.contains("拆分") || ln.to_ascii_lowercase().contains("next");
            continue;
        }
        if !in_next_section {
            continue;
        }
        if let Some(item) = strip_md_list_prefix(ln) {
            if item.chars().count() >= 4 {
                actions.push(item);
            }
        }
    }
    if !actions.is_empty() {
        return actions.into_iter().take(8).collect();
    }
    // 兜底：若纪要没有标准标题，提取任意编号/破折号条目
    for raw in summary_md.lines() {
        if let Some(item) = strip_md_list_prefix(raw.trim()) {
            if item.chars().count() >= 6 {
                actions.push(item);
            }
        }
    }
    actions.into_iter().take(6).collect()
}

fn strip_md_list_prefix(s: &str) -> Option<String> {
    let s = s.trim();
    if let Some(rest) = s
        .strip_prefix("- [ ] ")
        .or_else(|| s.strip_prefix("- [x] "))
        .or_else(|| s.strip_prefix("- "))
        .or_else(|| s.strip_prefix("* "))
        .or_else(|| s.strip_prefix("• "))
    {
        return Some(rest.trim().to_string());
    }
    let bytes = s.as_bytes();
    let mut i = 0;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
    }
    if i > 0 && i < bytes.len() && matches!(bytes[i], b'.' | b')') {
        let rest = s[i + 1..].trim();
        if !rest.is_empty() {
            return Some(rest.to_string());
        }
    }
    None
}

/// 从纪要中提炼一句话共识（用于自动写入项目决策账本）。
pub fn extract_one_line_conclusion(summary_md: &str, fallback_topic: &str) -> String {
    let mut in_conclusion = false;
    for raw in summary_md.lines() {
        let ln = raw.trim();
        if ln.starts_with("## ") || ln.starts_with("### ") {
            in_conclusion = ln.contains("结论") || ln.contains("共识");
            continue;
        }
        if in_conclusion && !ln.is_empty() {
            let clean = ln.trim_start_matches(['-', '*', '•', '>', ' ']).trim();
            if !clean.is_empty() {
                return clean.chars().take(240).collect();
            }
        }
    }
    format!("已讨论议题「{fallback_topic}」并形成纪要")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn worktree_path_normalizes_back_to_source_repo() {
        let k1 = normalize_project_key("/tmp/demo/.worktrees/claude-12345");
        let k2 = normalize_project_key("/tmp/demo/");
        assert_eq!(k1, k2);
    }

    #[test]
    fn worktree_under_home_strips_worktrees_before_tilde_collapse() {
        if let Ok(home) = std::env::var("HOME") {
            let wt = format!("{home}/proj/.worktrees/codex-99");
            let base = format!("{home}/proj");
            assert_eq!(normalize_project_key(&wt), normalize_project_key(&base));
            assert!(!normalize_project_key(&wt).contains(".worktrees"));
        }
    }

    #[test]
    fn proposed_actions_and_conclusion_extract_cleanly() {
        let md = r#"## 结论（一句话）
采用本机 Unix Socket 控制面 + 增量 --resume 调度。

## 建议的下一步执行拆分
1. 补充模型切换下拉菜单
2. 接入三级权限策略透传
- [ ] 更新交接文档
"#;
        let acts = extract_proposed_actions(md);
        assert_eq!(acts.len(), 3);
        assert_eq!(acts[0], "补充模型切换下拉菜单");
        assert_eq!(acts[2], "更新交接文档");
        let concl = extract_one_line_conclusion(md, "测试");
        assert!(concl.contains("Unix Socket"));
    }
}
