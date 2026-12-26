//! Conch-Rune 核心领域模型：多机主机、5 种代理、活跃 Run 接力与流式对话状态。

use std::collections::HashSet;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AgentKind {
    Claude,
    Codex,
    Agy,
    Freehand,
    Dsh,
}

impl AgentKind {
    pub const ALL: [AgentKind; 5] = [
        AgentKind::Claude,
        AgentKind::Codex,
        AgentKind::Agy,
        AgentKind::Freehand,
        AgentKind::Dsh,
    ];

    pub fn cli_name(self) -> &'static str {
        match self {
            AgentKind::Claude => "claude",
            AgentKind::Codex => "codex",
            AgentKind::Agy => "agy",
            AgentKind::Freehand => "freehand",
            AgentKind::Dsh => "dsh",
        }
    }

    pub fn display_name(self) -> &'static str {
        match self {
            AgentKind::Claude => "Claude Code",
            AgentKind::Codex => "Codex",
            AgentKind::Agy => "Antigravity",
            AgentKind::Freehand => "Freehand",
            AgentKind::Dsh => "Dsh",
        }
    }

    pub fn short_badge(self) -> &'static str {
        match self {
            AgentKind::Claude => "CLAUDE",
            AgentKind::Codex => "CODEX",
            AgentKind::Agy => "AGY",
            AgentKind::Freehand => "FREEHAND",
            AgentKind::Dsh => "DSH",
        }
    }

    /// 是否支持运行中通过 stdin FIFO 实时插话（与 iOS Conch 完全对齐）。
    pub fn accepts_mid_turn_input(self) -> bool {
        matches!(self, AgentKind::Claude | AgentKind::Codex | AgentKind::Agy)
    }

    /// 默认上下文窗口大小（tokens），当上游未明确上报窗口容量时作为分母。
    pub fn default_context_window(self) -> u64 {
        match self {
            AgentKind::Claude => 200_000,
            AgentKind::Codex => 200_000,
            AgentKind::Agy => 512_000,
            AgentKind::Freehand => 200_000,
            AgentKind::Dsh => 128_000,
        }
    }

    pub fn from_str_loose(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "claude" | "claude-code" => Some(AgentKind::Claude),
            "codex" => Some(AgentKind::Codex),
            "agy" | "antigravity" => Some(AgentKind::Agy),
            "freehand" => Some(AgentKind::Freehand),
            "dsh" => Some(AgentKind::Dsh),
            _ => None,
        }
    }

    /// 默认模型占位 ID（非空以满足 Rune `PopupMenu::validate` 非空 ID 约束）。
    pub const DEFAULT_MODEL_ID: &'static str = "__default__";

    /// 该代理可选的模型列表 `(model_id, 简短展示名)`。
    pub fn model_choices(self) -> &'static [(&'static str, &'static str)] {
        match self {
            AgentKind::Agy => &[
                (Self::DEFAULT_MODEL_ID, "Default"),
                ("gemini-4-neon-high", "Gemini Neon · High"),
                ("gemini-4-neon-xhigh", "Gemini Neon · XHigh"),
                ("gemini-4-neon-medium", "Gemini Neon · Medium"),
                ("gemini-4-carbon-high", "Gemini Carbon · High"),
                ("gemini-4-carbon-medium", "Gemini Carbon · Medium"),
                ("gemini-pro-orchestrator-neon", "Orchestrator · Neon"),
                ("claude-opus-5-5-high", "Claude Opus 5.5 · High"),
                ("claude-sonnet-5-5-high", "Claude Sonnet 5.5 · High"),
            ],
            AgentKind::Claude => &[
                (Self::DEFAULT_MODEL_ID, "Default"),
                ("opus", "Claude Opus"),
                ("sonnet", "Claude Sonnet"),
                ("haiku", "Claude Haiku"),
            ],
            AgentKind::Codex => &[
                (Self::DEFAULT_MODEL_ID, "Default"),
                ("gpt-5.4", "GPT-5.4"),
                ("o3", "o3"),
                ("o4-mini", "o4-mini"),
            ],
            AgentKind::Freehand => &[
                (Self::DEFAULT_MODEL_ID, "Default"),
                ("qwen4-35b-a3b-ud-q4_k_xl", "Qwen4 35B"),
            ],
            AgentKind::Dsh => &[(Self::DEFAULT_MODEL_ID, "Default")],
        }
    }

    pub fn model_display_label(self, model_id: &str) -> String {
        let trimmed = model_id.trim();
        if trimmed.is_empty() || trimmed == Self::DEFAULT_MODEL_ID {
            return "Model".into();
        }
        if let Some((_, lbl)) = self.model_choices().iter().find(|(id, _)| *id == trimmed) {
            return (*lbl).to_string();
        }
        trimmed.chars().take(24).collect()
    }
}

/// 三级权限策略（自动映射到各代理原生安全参数）。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum PermissionPolicy {
    #[default]
    Auto,
    Ask,
    ReadOnly,
}

impl PermissionPolicy {
    pub const ALL: [PermissionPolicy; 3] = [
        PermissionPolicy::Auto,
        PermissionPolicy::Ask,
        PermissionPolicy::ReadOnly,
    ];

    pub fn label(self) -> &'static str {
        match self {
            PermissionPolicy::Auto => "Auto",
            PermissionPolicy::Ask => "Ask",
            PermissionPolicy::ReadOnly => "Read-Only",
        }
    }

    pub fn description(self) -> &'static str {
        match self {
            PermissionPolicy::Auto => "Auto：自动执行编辑与命令",
            PermissionPolicy::Ask => "Ask：写文件与命令前征询确认",
            PermissionPolicy::ReadOnly => "Read-Only：只读分析，禁止修改文件",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentProbe {
    pub kind: AgentKind,
    pub available: bool,
    pub version: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostInfo {
    /// 主机唯一标识：`"local"` 或 `~/.ssh/config` 的 alias（如 `"dev-server"`, `"prod-box"`）
    pub id: String,
    pub display_name: String,
    pub is_local: bool,
    pub ssh_hostname: String,
    pub ssh_user: String,
    pub home_dir: String,
    pub online: bool,
    pub probing: bool,
    pub last_error: String,
    pub agents: Vec<AgentProbe>,
    pub active_runs: Vec<ActiveRun>,
    pub history_sessions: Vec<HistorySession>,
}

impl HostInfo {
    pub fn local(hostname: String) -> Self {
        Self {
            id: "local".into(),
            display_name: hostname,
            is_local: true,
            ssh_hostname: "127.0.0.1".into(),
            ssh_user: std::env::var("USER").or_else(|_| std::env::var("USERNAME")).unwrap_or_default(),
            home_dir: crate::runtime::home_dir().to_string_lossy().to_string(),
            online: true,
            probing: false,
            last_error: String::new(),
            agents: Vec::new(),
            active_runs: Vec::new(),
            history_sessions: Vec::new(),
        }
    }

    pub fn has_agent(&self, kind: AgentKind) -> bool {
        self.agents.iter().any(|a| a.kind == kind && a.available)
    }

    pub fn available_agents(&self) -> Vec<AgentKind> {
        self.agents.iter().filter(|a| a.available).map(|a| a.kind).collect()
    }
}

/// 远端或本机 `~/.conch/runs/<id>/` 中正在运行的会话（与 iOS Conch `ActiveRun` 100% 互通）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActiveRun {
    pub host_id: String,
    pub run_dir: String,
    pub run_id: String,
    pub kind: AgentKind,
    pub cwd: String,
    pub title: String,
    pub session_id: String,
    pub mtime: i64,
    pub size: u64,
    pub waiting_approval: bool,
}

impl ActiveRun {
    pub fn display_title(&self) -> String {
        if !self.title.is_empty() {
            return self.title.clone();
        }
        let trimmed = self.cwd.trim_end_matches('/');
        if trimmed.is_empty() || trimmed == "~" {
            return "主目录".into();
        }
        trimmed.rsplit('/').next().unwrap_or(trimmed).to_string()
    }
}

/// 远端或本机各代理磁盘上的历史会话摘要（Claude / Codex / Agy / Freehand）。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HistorySession {
    pub host_id: String,
    pub kind: AgentKind,
    pub session_id: String,
    pub path: String,
    pub cwd: String,
    pub title: String,
    pub mtime: i64,
}

impl HistorySession {
    pub fn display_title(&self) -> String {
        if !self.title.trim().is_empty() {
            return self.title.trim().to_string();
        }
        let trimmed = self.cwd.trim_end_matches('/');
        if trimmed.is_empty() || trimmed == "~" {
            return format!("{} 会话", self.kind.display_name());
        }
        trimmed.rsplit('/').next().unwrap_or(trimmed).to_string()
    }

    pub fn relative_time(&self) -> String {
        if self.mtime <= 0 {
            return String::new();
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        let diff = (now - self.mtime).max(0);
        if diff < 60 {
            "刚刚".into()
        } else if diff < 3600 {
            format!("{}m 前", diff / 60)
        } else if diff < 86400 {
            format!("{}h 前", diff / 3600)
        } else {
            format!("{}d 前", diff / 86400)
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StepStatus {
    Pending,
    InProgress,
    Done,
    Skipped,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlanStep {
    pub title: String,
    pub status: StepStatus,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ContextSegment {
    /// `"system"` | `"messages"` | `"tools"`
    pub kind: String,
    pub label: String,
    pub tokens: u64,
    /// 占完整上下文窗口比例 (0.0..=1.0)
    pub window_fraction: f32,
}

#[derive(Debug, Clone, PartialEq)]
pub struct QuotaWindow {
    pub id: String,
    pub title: String,
    /// 剩余比例 (0.0..=1.0)
    pub remaining: f32,
    pub reset_countdown: String,
    pub is_stale: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct QuotaGroup {
    pub id: String,
    pub short_name: String,
    pub display_name: String,
    pub windows: Vec<QuotaWindow>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct AccountBalance {
    pub remaining: f64,
    pub funded: f64,
    pub spent: f64,
    pub currency: String,
}

/// 完整的实时上下文遥测 + 账户额度快照（对齐手机 Conch `AgentUsageSnapshot`）。
#[derive(Debug, Clone, Default)]
pub struct AgentUsageSnapshot {
    pub provider_name: String,
    pub tier_label: String,
    pub usage_status_text: String,
    pub auth_help_text: String,
    pub used_tokens: u64,
    pub max_tokens: u64,
    pub model: String,
    pub ttft_seconds: Option<f64>,
    pub tps: Option<f64>,
    pub latest_tps: Option<f64>,
    pub cache_hit_rate: Option<f64>,
    pub input_tokens: u64,
    pub cached_tokens: u64,
    pub uncached_tokens: u64,
    pub output_tokens: u64,
    pub turn_count: u64,
    pub segments: Vec<ContextSegment>,
    pub groups: Vec<QuotaGroup>,
    pub balance: Option<AccountBalance>,
    pub today_total_tokens: u64,
    pub updated_at_secs: u64,
    pub has_session_telemetry: bool,
}

impl AgentUsageSnapshot {
    pub fn fallback_segments(used: u64, limit: u64) -> Vec<ContextSegment> {
        if used == 0 || limit == 0 {
            return Vec::new();
        }
        let used_f = used as f64;
        let lim_f = limit as f64;
        let total_frac = (used_f / lim_f).clamp(0.0, 1.0);
        let sys_cap = (14_000.0 / lim_f).clamp(0.02, 0.12);
        let sys_frac = (total_frac * 0.34).min(sys_cap);
        let rest = (total_frac - sys_frac).max(0.0);
        let tool_frac = rest * 0.24;
        let msg_frac = (rest - tool_frac).max(0.0);
        let sys_tok = (sys_frac * lim_f).round() as u64;
        let tool_tok = (tool_frac * lim_f).round() as u64;
        let msg_tok = used.saturating_sub(sys_tok).saturating_sub(tool_tok);
        vec![
            ContextSegment {
                kind: "system".into(),
                label: "系统与规则".into(),
                tokens: sys_tok,
                window_fraction: sys_frac as f32,
            },
            ContextSegment {
                kind: "messages".into(),
                label: "对话消息".into(),
                tokens: msg_tok,
                window_fraction: msg_frac as f32,
            },
            ContextSegment {
                kind: "tools".into(),
                label: "工具输出".into(),
                tokens: tool_tok,
                window_fraction: tool_frac as f32,
            },
        ]
    }
}

/// 单个会话的上下文窗口占用统计（优先采用流式 JSONL 上报的真实 usage，历史/无上报时按消息字数智能估算）。
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ContextUsage {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_creation_tokens: u64,
    pub context_window: u64,
    pub model_name: String,
    pub exact: bool,
}

impl ContextUsage {
    pub fn total_context_tokens(&self) -> u64 {
        self.input_tokens
            .saturating_add(self.cache_read_tokens)
            .saturating_add(self.cache_creation_tokens)
            .saturating_add(self.output_tokens)
    }

    pub fn effective_window(&self, kind: AgentKind) -> u64 {
        if self.context_window > 0 {
            return self.context_window;
        }
        let m = self.model_name.to_ascii_lowercase();
        if m.contains("1m") || m.contains("gemini") || m.contains("neon") || m.contains("carbon") {
            return 1_000_000;
        }
        kind.default_context_window()
    }
}

/// 输入框待发送的本地文件或截图附件（图片自带缩略图 Pixels 用于即时预览）。
#[derive(Clone)]
pub struct Attachment {
    pub id: String,
    pub path: String,
    pub name: String,
    pub size_bytes: u64,
    pub is_image: bool,
    pub dimensions: Option<(u32, u32)>,
    pub thumb: Option<rune::Pixels>,
}

impl std::fmt::Debug for Attachment {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Attachment")
            .field("id", &self.id)
            .field("path", &self.path)
            .field("name", &self.name)
            .field("size_bytes", &self.size_bytes)
            .field("is_image", &self.is_image)
            .finish()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DecisionOptionKind {
    Approve,
    Deny,
    Choice,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DecisionOption {
    pub label: String,
    pub reply: String,
    pub kind: DecisionOptionKind,
}

impl DecisionOption {
    pub fn approve(label: impl Into<String>) -> Self {
        Self { label: label.into(), reply: "yes".into(), kind: DecisionOptionKind::Approve }
    }

    pub fn deny(label: impl Into<String>) -> Self {
        Self { label: label.into(), reply: "no".into(), kind: DecisionOptionKind::Deny }
    }

    pub fn choice(label: impl Into<String>, reply: impl Into<String>) -> Self {
        Self { label: label.into(), reply: reply.into(), kind: DecisionOptionKind::Choice }
    }

    pub fn default_approve_deny() -> Vec<Self> {
        vec![Self::approve("允许执行"), Self::deny("拒绝")]
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChatItem {
    User { text: String },
    Thinking { text: String },
    Assistant { text: String },
    Tool { id: String, name: String, input: String, result: Option<String>, is_error: bool },
    Decision {
        id: String,
        title: String,
        detail: String,
        options: Vec<DecisionOption>,
        /// 原始协议上下文（JSON 字符串：Claude 的 request.input / Codex 的 question_id / Agy 的 optionId），用于严格对齐手机端 Conch 的审批回包格式
        raw_context: String,
        resolved: bool,
        chosen_label: Option<String>,
    },
    Notice { text: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConvStatus {
    Idle,
    Starting,
    Running,
    WaitingDecision,
    Done,
    Error,
}

impl ConvStatus {
    pub fn label(self) -> &'static str {
        match self {
            ConvStatus::Idle => "就绪",
            ConvStatus::Starting => "启动中",
            ConvStatus::Running => "运行中",
            ConvStatus::WaitingDecision => "等你回答",
            ConvStatus::Done => "已完成",
            ConvStatus::Error => "异常",
        }
    }

    pub fn is_active(self) -> bool {
        matches!(self, ConvStatus::Starting | ConvStatus::Running | ConvStatus::WaitingDecision)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum ConvRole {
    #[default]
    Standalone,
    /// 总控指挥官会话：可跨主机派发隔离 Worker、接收精炼战报并审核合并。
    Commander { orch_id: String },
    /// 隔离执行子代理：隶属于某个总控指挥官，独立 Worktree / 上下文隔离。
    Worker {
        orch_id: String,
        commander_conv_id: String,
        role: String,
        verify_cmd: Option<String>,
        source_cwd: String,
        last_verify_ok: Option<bool>,
        last_verify_output: String,
        last_diff_stat: String,
        last_report_summary: String,
        /// 已汇报给总控的回合编号，防止重复投递
        reported_turns: usize,
        completed_turns: usize,
    },
}

/// 一组总控编排舰队（1 个总控指挥官 + N 个跨主机隔离 Worker）。
#[derive(Debug, Clone)]
pub struct Orchestration {
    pub id: String,
    pub title: String,
    pub commander_conv_id: String,
    pub worker_conv_ids: Vec<String>,
    /// Worker 回合完成后是否自动采集证据战报并唤醒总控审核
    pub auto_report: bool,
    /// 若总控正在运行中，先将到达的 Worker 精炼战报入队，待总控回合结束自动统一投递
    pub pending_reports: Vec<String>,
    pub created_at: u64,
}

/// 自由画布模式下的浮动窗口几何坐标（单位：逻辑像素）。
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FloatingWindow {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    pub z_order: u64,
}

#[derive(Debug, Clone)]
pub struct Conversation {
    pub id: String,
    pub host_id: String,
    pub host_name: String,
    pub kind: AgentKind,
    pub cwd: String,
    pub title: String,
    pub worktree_branch: String,
    pub role: ConvRole,
    /// 用户手动切换的模型覆盖（`None` 时沿用代理默认模型）
    pub model_override: Option<String>,
    /// 本会话权限档位（自动干活 / 改前问我 / 只看不改）
    pub permission: PermissionPolicy,
    pub session_id: Option<String>,
    pub history_path: Option<String>,
    /// 本机/远端 `~/.conch/runs/<id>` 目录路径
    pub run_dir: Option<String>,
    pub remote_pid: Option<i32>,
    pub input_holder_pid: Option<i32>,
    /// true 表示接入了其他设备（如手机 Conch）发起的 run，退出/停止时只断读取不杀进程
    pub is_attached: bool,
    pub status: ConvStatus,
    pub loading_history: bool,
    pub items: Vec<ChatItem>,
    /// 默认折叠连续的思考+工具步骤组；记录用户手动展开的组起始下标
    pub expanded_groups: HashSet<usize>,
    /// 默认折叠单条思考与工具详情；记录用户手动展开的 `items` 下标
    pub expanded_items: HashSet<usize>,
    /// 记录用户手动展开/收起步骤卡片的覆盖态（`None` 时按运行时自动展开、运行完毕自动折叠）
    pub step_card_overrides: std::collections::HashMap<usize, bool>,
    /// 上下文窗口实时用量统计
    pub usage: ContextUsage,
    /// 对齐手机 Conch 的完整实时遥测 + 配额快照（含 3 段组成、TPS/TTFT、缓存命中、5h/周额度）
    pub live_telemetry: Option<AgentUsageSnapshot>,
    pub loading_telemetry: bool,
    pub selected_quota_group: Option<String>,
    /// 当前或上一回合运行开始时间（Unix 秒）与结束耗时（秒）
    pub turn_started_at: Option<u64>,
    pub last_turn_secs: Option<u64>,
    /// 当前会话输入框暂存的文件与截图附件
    pub attachments: Vec<Attachment>,
    pub draft: String,
    pub diff_text: String,
    pub worktrees: Vec<WorktreeInfo>,
    pub last_error: String,
    /// Freehand 运行中排队的插话：headless `-p` 全程独占 session.lock，不能并发起第二个进程，
    /// 先排队，等当前回合退出后再自动接续发送
    pub pending_followups: Vec<String>,
    /// 历史加载请求栅栏（防过时异步快照覆盖当前会话内容）
    pub history_epoch: u64,
    /// 实时写入单调版本号（防历史重载冲掉加载期间新发送/新流式的回合）
    pub live_write_seq: u64,
    /// 用户主动点停止的时间戳（Unix 秒；10 秒内进程退出不标未读不弹通知）
    pub user_stopped_at: Option<u64>,
}

impl Conversation {
    pub fn is_group_expanded(&self, group_start: usize) -> bool {
        self.expanded_groups.contains(&group_start)
    }

    pub fn toggle_group_expanded(&mut self, group_start: usize) {
        if !self.expanded_groups.remove(&group_start) {
            self.expanded_groups.insert(group_start);
        }
    }

    pub fn is_item_expanded(&self, idx: usize) -> bool {
        self.expanded_items.contains(&idx)
    }

    pub fn toggle_item_expanded(&mut self, idx: usize) {
        if !self.expanded_items.remove(&idx) {
            self.expanded_items.insert(idx);
        }
    }

    pub fn is_step_card_expanded(&self, group_start: usize, default_open: bool) -> bool {
        self.step_card_overrides
            .get(&group_start)
            .copied()
            .unwrap_or(default_open)
    }

    pub fn toggle_step_card_expanded(&mut self, group_start: usize, currently_open: bool) {
        self.step_card_overrides.insert(group_start, !currently_open);
    }

    /// 返回当前会话上下文估算或实测指标（若上游尚未上报真实 usage，自动按当前会话消息内容估算）。
    pub fn effective_usage(&self) -> ContextUsage {
        if self.usage.exact && self.usage.total_context_tokens() > 0 {
            return self.usage.clone();
        }
        let mut input_chars = 0usize;
        let mut output_chars = 0usize;
        for it in &self.items {
            match it {
                ChatItem::User { text } => input_chars += text.chars().count(),
                ChatItem::Tool { input, result, .. } => {
                    input_chars += input.chars().count();
                    if let Some(r) = result {
                        input_chars += r.chars().count();
                    }
                }
                ChatItem::Assistant { text } | ChatItem::Thinking { text } => {
                    output_chars += text.chars().count();
                }
                ChatItem::Decision { title, detail, .. } => {
                    input_chars += title.chars().count() + detail.chars().count();
                }
                ChatItem::Notice { .. } => {}
            }
        }
        // 中英文混合场景经验估算：~2.4 chars/token，另加基础系统提示词开销
        let est_in = if input_chars + output_chars == 0 {
            0
        } else {
            ((input_chars as f64 / 2.4).round() as u64).saturating_add(1_800)
        };
        let est_out = (output_chars as f64 / 2.4).round() as u64;
        ContextUsage {
            input_tokens: est_in,
            output_tokens: est_out,
            cache_read_tokens: 0,
            cache_creation_tokens: 0,
            context_window: self.usage.context_window,
            model_name: self.usage.model_name.clone(),
            exact: false,
        }
    }

    pub fn display_title(&self) -> String {
        if !self.title.is_empty() {
            return self.title.clone();
        }
        let dir = self.cwd.trim_end_matches('/').rsplit('/').next().unwrap_or("~");
        format!("{} · {}", self.kind.display_name(), dir)
    }

    pub fn is_commander(&self) -> bool {
        matches!(self.role, ConvRole::Commander { .. })
    }

    pub fn is_worker(&self) -> bool {
        matches!(self.role, ConvRole::Worker { .. })
    }

    pub fn orch_id(&self) -> Option<&str> {
        match &self.role {
            ConvRole::Commander { orch_id } | ConvRole::Worker { orch_id, .. } => Some(orch_id.as_str()),
            ConvRole::Standalone => None,
        }
    }

    pub fn worker_role_label(&self) -> Option<&str> {
        match &self.role {
            ConvRole::Worker { role, .. } if !role.is_empty() => Some(role.as_str()),
            _ => None,
        }
    }

    /// 提取最近一回合助手的精炼正文结论（过滤工具与思考噪音，限长防总控上下文膨胀）。
    pub fn final_assistant_summary(&self, max_chars: usize) -> String {
        let mut last_user_idx = 0usize;
        for (i, it) in self.items.iter().enumerate() {
            if matches!(it, ChatItem::User { .. }) {
                last_user_idx = i;
            }
        }
        let mut parts: Vec<&str> = Vec::new();
        for it in self.items.iter().skip(last_user_idx) {
            if let ChatItem::Assistant { text } = it {
                let t = text.trim();
                if !t.is_empty() {
                    parts.push(t);
                }
            }
        }
        if parts.is_empty() {
            if !self.last_error.is_empty() {
                return format!("执行异常：{}", self.last_error);
            }
            return self.latest_summary();
        }
        let joined = parts.join("\n\n");
        let total_chars = joined.chars().count();
        if total_chars <= max_chars {
            joined
        } else {
            let head: String = joined.chars().take(max_chars).collect();
            format!("{head}\n…(已截断，完整内容共 {total_chars} 字)")
        }
    }

    /// 提取最新一条助手回复或工具动态，供 Orca 风格 Fleet 舰队卡片一眼掌握进度。
    pub fn latest_summary(&self) -> String {
        for item in self.items.iter().rev() {
            match item {
                ChatItem::Decision { title, resolved, .. } if !*resolved => return format!("待确认 · {title}"),
                ChatItem::Decision { .. } => {}
                ChatItem::Assistant { text } => {
                    let s = text.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").trim();
                    if !s.is_empty() {
                        return s.chars().take(72).collect();
                    }
                }
                ChatItem::Tool { name, input, result, .. } => {
                    let st = if result.is_some() { "✓" } else { "⋯" };
                    return format!("{st} {}", humanize_tool_step(name, input));
                }
                ChatItem::Notice { text } => return text.chars().take(72).collect(),
                _ => {}
            }
        }
        "等待输出…".into()
    }

    pub fn mark_live_write(&mut self) {
        self.live_write_seq = self.live_write_seq.saturating_add(1);
    }

    pub fn is_recently_user_stopped(&self) -> bool {
        self.user_stopped_at
            .is_some_and(|ts| now_unix_secs().saturating_sub(ts) <= 10)
    }

    /// 规范化用于去重的消息键（折叠首尾空白），防止乐观发送气泡与服务端回显重复渲染。
    fn norm_msg_key(s: &str) -> String {
        s.split_whitespace().collect::<Vec<_>>().join(" ")
    }

    /// 记录用户刚发送的乐观消息。
    pub fn push_user_optimistic(&mut self, text: String) {
        self.mark_live_write();
        self.items.push(ChatItem::User { text });
    }

    /// 收到远端/进程回显的 `UserEcho` 时，与末尾最近两条中的用户乐观气泡去重，避免重复渲染。
    pub fn push_user_echo_dedup(&mut self, text: String) {
        let key = Self::norm_msg_key(&text);
        if !key.is_empty() {
            let dup = self.items.iter().rev().take(3).any(|it| match it {
                ChatItem::User { text: existing } => Self::norm_msg_key(existing) == key,
                _ => false,
            });
            if dup {
                return;
            }
        }
        self.mark_live_write();
        self.items.push(ChatItem::User { text });
    }

    /// 对账合并异步历史快照（借鉴 Alma ThreadLedger）：
    /// 1. 过时 epoch 直接忽略；
    /// 2. 加载期间若有新发送或实时流式写入（`live_write_seq > req_live_seq`），绝不直接覆盖清空，
    ///    而是以历史快照作为前缀、保留并拼接内存中新增的尾部回合（并对重叠的首条用户消息去重）。
    pub fn reconcile_history_snapshot(
        &mut self,
        req_epoch: u64,
        req_live_seq: u64,
        loaded: Vec<ChatItem>,
    ) -> bool {
        if req_epoch != self.history_epoch {
            return false;
        }
        self.loading_history = false;
        if loaded.is_empty() {
            if self.items.is_empty() {
                self.items.push(ChatItem::Notice {
                    text: "该历史会话暂无可展示的文本记录，可直接输入追问续聊。".into(),
                });
            }
            return true;
        }
        if self.live_write_seq == req_live_seq || self.items.is_empty() {
            self.items = loaded;
            return true;
        }

        // 加载期间已有实时写入：保留内存中末尾新增的非重复回合，避免流式输出或刚发的追问消失
        let mut merged = loaded;
        let last_loaded_user = merged
            .iter()
            .rev()
            .find_map(|it| match it {
                ChatItem::User { text } => Some(Self::norm_msg_key(text)),
                _ => None,
            });

        let mut skip_leading_dup = true;
        for it in std::mem::take(&mut self.items) {
            if skip_leading_dup {
                if let ChatItem::User { text } = &it {
                    if last_loaded_user.as_deref() == Some(Self::norm_msg_key(text).as_str()) {
                        skip_leading_dup = false;
                        continue;
                    }
                }
                skip_leading_dup = false;
            }
            merged.push(it);
        }
        self.items = merged;
        true
    }

    pub fn append_assistant_delta(&mut self, delta: &str) {
        if delta.is_empty() {
            return;
        }
        self.mark_live_write();
        if let Some(ChatItem::Assistant { text }) = self.items.last_mut() {
            text.push_str(delta);
        } else {
            self.items.push(ChatItem::Assistant { text: delta.to_string() });
        }
    }

    pub fn append_thinking_delta(&mut self, delta: &str) {
        if delta.is_empty() {
            return;
        }
        self.mark_live_write();
        if let Some(ChatItem::Thinking { text }) = self.items.last_mut() {
            text.push_str(delta);
        } else {
            self.items.push(ChatItem::Thinking { text: delta.to_string() });
        }
    }

    pub fn upsert_tool(&mut self, id: String, name: String, input: String) {
        self.mark_live_write();
        if let Some(ChatItem::Tool { input: existing_in, .. }) = self
            .items
            .iter_mut()
            .rev()
            .find(|it| matches!(it, ChatItem::Tool { id: tid, .. } if *tid == id && !id.is_empty()))
        {
            if !input.is_empty() {
                *existing_in = input;
            }
            return;
        }
        self.items.push(ChatItem::Tool {
            id,
            name,
            input,
            result: None,
            is_error: false,
        });
    }

    pub fn finish_tool(&mut self, id: &str, result: String, is_error: bool) {
        self.mark_live_write();
        if let Some(ChatItem::Tool { result: slot, is_error: err, .. }) = self
            .items
            .iter_mut()
            .rev()
            .find(|it| matches!(it, ChatItem::Tool { id: tid, result: None, .. } if tid == id || id.is_empty()))
        {
            *slot = Some(result);
            *err = is_error;
            return;
        }
        self.items.push(ChatItem::Tool {
            id: id.to_string(),
            name: "tool".into(),
            input: String::new(),
            result: Some(result),
            is_error,
        });
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorktreeInfo {
    pub path: String,
    pub branch: String,
    pub head: String,
}

pub fn now_unix_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub fn format_token_count(n: u64) -> String {
    if n >= 1_000_000 {
        format!("{:.2}M", n as f64 / 1_000_000.0)
    } else if n >= 10_000 {
        format!("{:.1}K", n as f64 / 1_000.0)
    } else if n >= 1_000 {
        format!("{:.2}K", n as f64 / 1_000.0)
    } else {
        format!("{n}")
    }
}

pub fn format_bytes(n: u64) -> String {
    if n >= 1024 * 1024 {
        format!("{:.1} MB", n as f64 / (1024.0 * 1024.0))
    } else if n >= 1024 {
        format!("{:.1} KB", n as f64 / 1024.0)
    } else {
        format!("{n} B")
    }
}

pub fn format_duration_cn(secs: u64) -> String {
    if secs < 60 {
        format!("{secs} 秒")
    } else if secs < 3600 {
        let m = secs / 60;
        let s = secs % 60;
        if s == 0 {
            format!("{m} 分钟")
        } else {
            format!("{m} 分 {s} 秒")
        }
    } else {
        format!("{} 小时 {} 分", secs / 3600, (secs % 3600) / 60)
    }
}

fn parse_step_status(s: &str) -> StepStatus {
    match s.trim().to_ascii_lowercase().as_str() {
        "done" | "completed" | "complete" | "finished" | "success" => StepStatus::Done,
        "in_progress" | "in-progress" | "running" | "active" => StepStatus::InProgress,
        "failed" | "error" => StepStatus::Failed,
        "skipped" | "cancelled" | "canceled" => StepStatus::Skipped,
        _ => StepStatus::Pending,
    }
}

fn try_parse_explicit_steps(name: &str, input: &str) -> Option<Vec<PlanStep>> {
    let lower = name.to_ascii_lowercase();
    if !(lower.contains("step") || lower.contains("todo") || lower.contains("plan")) {
        return None;
    }
    let v: serde_json::Value = serde_json::from_str(input).ok()?;
    let arr = v
        .get("steps")
        .or_else(|| v.get("todos"))
        .or_else(|| v.get("plan"))
        .and_then(|x| x.as_array())?;
    let mut out = Vec::new();
    for item in arr {
        let title = item
            .get("title")
            .or_else(|| item.get("content"))
            .or_else(|| item.get("step"))
            .or_else(|| item.get("description"))
            .and_then(|x| x.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let Some(title) = title else { continue };
        let st = item
            .get("status")
            .and_then(|x| x.as_str())
            .map(parse_step_status)
            .unwrap_or(StepStatus::Pending);
        out.push(PlanStep {
            title: title.to_string(),
            status: st,
        });
    }
    if out.is_empty() { None } else { Some(out) }
}

/// 把工具调用（名称 + JSON 参数）转成一句中文行动描述，供折叠标题/状态行展示，
/// 避免直接暴露 `Bash {"command": ...}`、`Edit {"file_path": ...}` 这类原始 JSON。
pub fn humanize_tool_step(name: &str, input: &str) -> String {
    let raw_name = name.rsplit(':').next().unwrap_or(name);
    // MCP 工具去掉 `mcp__server__` 前缀，只留最后一段工具名
    let clean_name = raw_name
        .strip_prefix("mcp__")
        .map(|s| s.rsplit("__").next().unwrap_or(s))
        .unwrap_or(raw_name);
    let lower = clean_name.to_ascii_lowercase();
    let one_line = |s: &str, n: usize| -> String {
        s.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(n).collect()
    };

    if let Ok(v) = serde_json::from_str::<serde_json::Value>(input) {
        let pick = |keys: &[&str]| -> Option<String> {
            keys.iter()
                .find_map(|k| v.get(*k).and_then(|x| x.as_str()))
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        };
        let base_of = |p: &str| p.trim_end_matches('/').rsplit('/').next().unwrap_or(p).to_string();

        // 1. 模型自己给出的自然语言摘要 / 动作说明（Claude Code 的 Bash description、toolSummary 等）
        if let Some(summary) = pick(&["toolSummary", "description", "focus", "summary", "title"]) {
            return one_line(&summary, 68);
        }
        let path = pick(&["file_path", "Path", "path", "filePath", "AbsolutePath", "TargetFile", "filename", "file"]);

        // 2. 网络类放在搜索类之前，避免 web_search 被 search 提前命中
        if lower.contains("websearch") || lower.contains("web_search") {
            if let Some(q) = pick(&["query", "Query", "q"]) {
                return format!("搜索网页「{}」", one_line(&q, 40));
            }
        }
        if lower.contains("webfetch") || lower.contains("fetch") || lower.contains("http") || lower == "curl" {
            if let Some(u) = pick(&["url", "Url", "URL", "uri"]) {
                let host = u.split("://").nth(1).unwrap_or(&u).split('/').next().unwrap_or(&u).to_string();
                return format!("访问 {host}");
            }
        }

        // 3. 文件类操作
        let is_edit = lower.contains("edit") || lower.contains("replace") || lower.contains("patch") || lower.contains("modify");
        let is_write = lower.contains("write") || lower.contains("create_file");
        let is_delete = lower.contains("delete") || lower.contains("remove");
        let is_read = lower == "read" || lower.contains("read_") || lower.starts_with("read") || lower.contains("view") || lower.contains("open_file") || lower == "cat" || lower.starts_with("cat_");
        if let Some(p) = path.as_deref() {
            let b = base_of(p);
            if is_edit {
                return format!("编辑 {b}");
            }
            if is_delete {
                return format!("删除 {b}");
            }
            if is_write {
                return format!("写入 {b}");
            }
            if is_read {
                return format!("读取 {b}");
            }
        }
        if lower == "read" || lower == "write" || lower == "edit" {
            // 有工具名没路径的极端情况
            return match lower.as_str() {
                "read" => "读取文件".into(),
                "write" => "写入文件".into(),
                _ => "编辑文件".into(),
            };
        }

        // 4. 搜索 / 列目录
        if lower.contains("grep") || lower.contains("search") || lower.contains("find") {
            if let Some(q) = pick(&["pattern", "query", "Query", "regex", "keyword", "text", "needle"]) {
                let q = one_line(&q, 40);
                return match path.as_deref() {
                    Some(p) if lower.contains("grep") || lower.contains("search") => format!("在 {} 中搜索「{q}」", base_of(p)),
                    _ => format!("搜索「{q}」"),
                };
            }
            if let Some(p) = path.as_deref() {
                return format!("搜索 {}", base_of(p));
            }
            return "搜索".into();
        }
        if lower.contains("glob") || lower.contains("list_dir") || lower.contains("list_files") || lower == "ls" {
            if let Some(q) = pick(&["pattern", "glob", "path", "dir"]) {
                return format!("查找文件 {q}");
            }
            return "查找文件".into();
        }

        // 5. 命令执行
        if lower.contains("bash") || lower.contains("command") || lower.contains("shell") || lower.contains("exec") || lower.contains("terminal") || lower == "run" {
            if let Some(cmd) = pick(&["command", "CommandLine", "cmd", "script"]) {
                return format!("执行 {}", one_line(&cmd, 54));
            }
        }

        // 6. 计划 / 子代理
        if lower.contains("update_focus") {
            return "更新当前进度".into();
        }
        if lower.contains("todo") || lower.contains("update_steps") || lower.contains("update_plan") || lower.contains("steps") || lower.contains("plan") {
            return "更新任务计划".into();
        }
        if lower == "task" || lower.contains("agent") || lower.contains("subagent") {
            return "委派子任务".into();
        }

        // 7. 兜底：带路径用文件名，其余只显示工具名，不直出原始 JSON
        if let Some(p) = path.as_deref() {
            return format!("{clean_name} · {}", base_of(p));
        }
        return clean_name.to_string();
    }

    // 非 JSON 参数（如纯命令行文本）
    let arg = one_line(input, 54);
    if arg.is_empty() {
        clean_name.to_string()
    } else if lower.contains("bash") || lower.contains("shell") || lower.contains("exec") || lower.contains("command") {
        format!("执行 {arg}")
    } else {
        format!("{clean_name} · {arg}")
    }
}

/// 仅在存在显式目标规划工具调用（`update_steps` / `TodoWrite` / `update_plan`）时返回步骤清单；
/// 普通零散工具调用不伪造步骤卡片。
pub fn extract_plan_steps_from_group(items: &[ChatItem]) -> Option<Vec<PlanStep>> {
    let mut latest_explicit: Option<Vec<PlanStep>> = None;
    for it in items {
        if let ChatItem::Tool { name, input, .. } = it {
            if let Some(parsed) = try_parse_explicit_steps(name, input) {
                latest_explicit = Some(parsed);
            }
        }
    }
    latest_explicit
}

/// 为连续思考/工具活动组提取自然语言简短描述（优先 `update_focus` / 工具 `toolSummary` / 思考首句，
/// 彻底替代机械的「思考 X 次 · 工具 Y 项」）。
pub fn summarize_activity_natural(items: &[ChatItem], is_running: bool) -> String {
    // 1. 优先取最新的 update_focus 或工具自然语言摘要
    for it in items.iter().rev() {
        if let ChatItem::Tool { name, input, .. } = it {
            let lower = name.to_ascii_lowercase();
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(input) {
                if lower.contains("update_focus") {
                    if let Some(f) = v.get("focus").and_then(|x| x.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                        return f.chars().take(36).collect();
                    }
                }
                if let Some(s) = v
                    .get("toolSummary")
                    .or_else(|| v.get("description"))
                    .and_then(|x| x.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    return s.chars().take(36).collect();
                }
            }
        }
    }
    // 2. 找最近一段思考中的第一句自然语言（跳过标题井号与空行）
    for it in items.iter().rev() {
        if let ChatItem::Thinking { text } = it {
            for ln in text.lines() {
                let clean = ln
                    .trim()
                    .trim_start_matches(['#', '-', '*', '>', '•', ' '])
                    .trim();
                if clean.chars().count() >= 4 {
                    let cut: String = clean
                        .split(['。', '！', '？', '；', '\n'])
                        .next()
                        .unwrap_or(clean)
                        .trim()
                        .chars()
                        .take(36)
                        .collect();
                    if !cut.is_empty() {
                        return cut;
                    }
                }
            }
        }
    }
    // 3. 回退到最新一个实质工具的人性化描述
    for it in items.iter().rev() {
        if let ChatItem::Tool { name, input, .. } = it {
            let lower = name.to_ascii_lowercase();
            if lower.contains("update_steps") || lower.contains("update_focus") || lower.contains("todo") {
                continue;
            }
            return humanize_tool_step(name, input).chars().take(36).collect();
        }
    }
    if is_running {
        "正在分析并处理请求".into()
    } else {
        "已完成分析与执行".into()
    }
}

/// 提取最新一条实质工具执行的完成/进行中单行提示（对齐 Agy-GUI 步骤卡片下方的精简状态行）。
pub fn latest_tool_status_line(items: &[ChatItem]) -> Option<(String, bool, bool)> {
    for it in items.iter().rev() {
        if let ChatItem::Tool { name, input, result, is_error, .. } = it {
            let lower = name.to_ascii_lowercase();
            if lower.contains("update_steps") || lower.contains("update_focus") || lower.contains("todo") {
                continue;
            }
            let desc = humanize_tool_step(name, input);
            let running = result.is_none();
            let line = if *is_error {
                format!("{desc} 失败")
            } else if running {
                format!("{desc}…")
            } else {
                format!("{desc} 已完成")
            };
            return Some((line, running, *is_error));
        }
    }
    None
}
