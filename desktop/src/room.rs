//! 多代理同框自由讨论室引擎（Group Discussion Room）：
//!
//! 融合本机 `agora` 的无主持人 `PASS` 自然散会机制与 `conch-rune` 跨主机真实编程 CLI 能力：
//! - 多个异构代理（Agy / Claude Code / Codex / Freehand / Dsh，支持本机 + SSH 跨主机混合编队）
//!   同处一个聊天框中自由讨论、互相反驳、查代码取证；
//! - **省 Token 增量会话复用**：每个参会者维持独立 `session_id` 与消息游标 `last_seen_msg_idx`，
//!   后续发言通过 `--resume` 只增量投喂新消息，最大化命中各家 Prompt Cache；
//! - 支持 3 种调度模式：自由竞拍+PASS 散会 / 定向 `@点名` / 结构化轮流辩论；
//! - 默认开启「只读守则」防多代理边讨论边改乱仓库；结束自动整理《共识 / 分歧 / 建议行动》纪要，
//!   并支持一键「⚔ 转交指挥官执行」无缝切入板块一！

use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};

use rune::TextEdit;

use crate::StateHandle;
use tokio::sync::oneshot;
use tokio::task::AbortHandle;

use crate::model::{AgentKind, ChatItem, now_unix_secs};
use crate::parsers::ParsedEvent;
use crate::runtime;

static ROOM_TASKS: OnceLock<Mutex<HashMap<String, AbortHandle>>> = OnceLock::new();

fn room_task_map() -> &'static Mutex<HashMap<String, AbortHandle>> {
    ROOM_TASKS.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn abort_room_task(room_id: &str) {
    if let Ok(mut map) = room_task_map().lock() {
        if let Some(h) = map.remove(room_id) {
            h.abort();
        }
    }
}

fn register_room_task(room_id: &str, h: AbortHandle) {
    if let Ok(mut map) = room_task_map().lock() {
        if let Some(old) = map.insert(room_id.to_string(), h) {
            old.abort();
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RoomScheduleMode {
    /// 自由讨论：轮转竞拍 + 无新观点必须输出 `PASS`，全员连续 PASS 自动散会
    FreePass,
    /// 定向点名：只有被用户 `@别名` / `@代理` 点名的成员才发言，零多余 Token
    MentionOnly,
    /// 结构化辩论：固定轮次逐一开陈与质询
    RoundRobin,
}

impl RoomScheduleMode {
    pub fn label(self) -> &'static str {
        match self {
            RoomScheduleMode::FreePass => crate::i18n::tr("自由讨论 · PASS 散会", "Free · Auto PASS"),
            RoomScheduleMode::MentionOnly => crate::i18n::tr("@点名响应", "@Mention Only"),
            RoomScheduleMode::RoundRobin => crate::i18n::tr("结构化轮辩", "Round Robin"),
        }
    }

    pub fn next(self) -> Self {
        match self {
            RoomScheduleMode::FreePass => RoomScheduleMode::MentionOnly,
            RoomScheduleMode::MentionOnly => RoomScheduleMode::RoundRobin,
            RoomScheduleMode::RoundRobin => RoomScheduleMode::FreePass,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RoomStatus {
    Running,
    Paused,
    Summarizing,
    Finished,
}

impl RoomStatus {
    pub fn label(self) -> &'static str {
        match self {
            RoomStatus::Running => crate::i18n::tr("讨论中", "Active"),
            RoomStatus::Paused => crate::i18n::tr("已暂停", "Paused"),
            RoomStatus::Summarizing => crate::i18n::tr("整理纪要中", "Summarizing"),
            RoomStatus::Finished => crate::i18n::tr("已结束", "Finished"),
        }
    }

    pub fn is_active(self) -> bool {
        matches!(self, RoomStatus::Running | RoomStatus::Summarizing)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ParticipantStatus {
    Idle,
    Thinking,
    Speaking,
    Passed,
    Error,
}

impl ParticipantStatus {
    pub fn label(self) -> &'static str {
        match self {
            ParticipantStatus::Idle => crate::i18n::tr("待命", "Idle"),
            ParticipantStatus::Thinking => crate::i18n::tr("思考中…", "Thinking…"),
            ParticipantStatus::Speaking => crate::i18n::tr("发言中", "Speaking"),
            ParticipantStatus::Passed => "PASS",
            ParticipantStatus::Error => crate::i18n::tr("异常", "Error"),
        }
    }
}

#[derive(Debug, Clone)]
pub struct RoomParticipant {
    pub id: String,
    pub alias: String,
    pub host_id: String,
    pub host_name: String,
    pub kind: AgentKind,
    pub cwd: String,
    pub persona: String,
    pub session_id: Option<String>,
    /// 该参与者已读到的 `messages` 下标（用于 `--resume` 增量投喂省 Token）
    pub last_seen_idx: usize,
    /// 最近一次表态 PASS 或发言时看到的公共消息条数
    pub responded_at_len: Option<usize>,
    pub status: ParticipantStatus,
    pub tokens_used: u64,
}

#[derive(Debug, Clone)]
pub struct RoomMessage {
    pub id: usize,
    pub speaker_id: String,
    pub speaker_name: String,
    pub speaker_kind: Option<AgentKind>,
    pub host_name: String,
    pub is_user: bool,
    pub is_summary: bool,
    pub is_system: bool,
    /// 该条发言前代理执行只读查代码/思考产生的活动记录（复用折叠条渲染）
    pub activities: Vec<ChatItem>,
    pub expanded_activities: bool,
    pub text: String,
    pub ts: u64,
    pub streaming: bool,
}

#[derive(Debug, Clone)]
pub struct ProposedAction {
    pub text: String,
    pub checked: bool,
}

#[derive(Debug, Clone)]
pub struct DiscussionRoom {
    pub id: String,
    pub topic: String,
    pub cwd: String,
    pub mode: RoomScheduleMode,
    pub read_only_guard: bool,
    pub max_turns: usize,
    pub agent_turns_used: usize,
    pub status: RoomStatus,
    pub end_reason: String,
    pub participants: Vec<RoomParticipant>,
    pub messages: Vec<RoomMessage>,
    pub summary: String,
    /// 从会议纪要自动解析出的可勾选行动项（内联展示于纪要底部，勾选后再交总控执行）
    pub proposed_actions: Vec<ProposedAction>,
    /// 本项目的共享版本化共识快照（自动静默注入首回合）
    pub project_memory_context: Option<String>,
    pub input: TextEdit,
    pub next_turn_cursor: usize,
    /// 用户 `@点名` 产生的优先发言队列（participant.id）
    pub priority_queue: Vec<String>,
    pub created_at: u64,
}

impl DiscussionRoom {
    pub fn public_msg_count(&self) -> usize {
        self.messages.iter().filter(|m| !m.is_system && !m.is_summary).count()
    }

    pub fn last_public_speaker(&self) -> Option<&str> {
        self.messages
            .iter()
            .rev()
            .find(|m| !m.is_system && !m.is_summary)
            .map(|m| m.speaker_id.as_str())
    }

    /// 所有参与者是否已对最新公开消息版本表态（发言或 PASS），用于自然散会判定。
    pub fn all_participants_settled(&self) -> bool {
        let cur = self.messages.len();
        if self.participants.is_empty() || self.agent_turns_used == 0 {
            return false;
        }
        self.participants
            .iter()
            .all(|p| p.responded_at_len == Some(cur))
    }

    /// 导出可一键转交总控指挥官的精炼方案简报（若用户勾选了行动项，仅派发被勾选的条目）。
    pub fn export_handoff_brief(&self) -> String {
        let names = self
            .participants
            .iter()
            .map(|p| format!("{}({}@{})", p.alias, p.kind.cli_name(), p.host_name))
            .collect::<Vec<_>>()
            .join("、");
        let chosen: Vec<String> = self
            .proposed_actions
            .iter()
            .filter(|a| a.checked)
            .enumerate()
            .map(|(i, a)| format!("{}. {}", i + 1, a.text))
            .collect();
        if !chosen.is_empty() {
            let concl = crate::memory::extract_one_line_conclusion(&self.summary, &self.topic);
            return format!(
                "根据多代理讨论室共识，请总控按以下用户确认勾选的行动项拆解并派发隔离 Worker 执行：\n议题：{}\n参会代理：{names}\n核心结论：{concl}\n\n用户确认执行的行动项：\n{}",
                self.topic,
                chosen.join("\n")
            );
        }
        if !self.summary.trim().is_empty() {
            return format!(
                "根据多代理讨论室共识执行以下方案：\n议题：{}\n参会代理：{names}\n\n{}\n\n请总控根据以上共识拆解并派发隔离 Worker 执行落地。",
                self.topic,
                self.summary.trim()
            );
        }
        let recent: Vec<String> = self
            .messages
            .iter()
            .filter(|m| !m.is_system)
            .rev()
            .take(8)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .map(|m| format!("【{}】{}", m.speaker_name, m.text.chars().take(420).collect::<String>()))
            .collect();
        format!(
            "根据多代理讨论室记录落地执行：\n议题：{}\n参会代理：{names}\n\n关键讨论记录：\n{}\n\n请总控提炼方案、拆分模块并派发隔离 Worker 执行。",
            self.topic,
            recent.join("\n\n")
        )
    }
}

/// 讨论室新建配置表单（UI 绑定状态）。
#[derive(Debug, Clone)]
pub struct RoomDraft {
    pub topic: TextEdit,
    pub cwd: TextEdit,
    pub mode: RoomScheduleMode,
    pub read_only_guard: bool,
    pub max_turns: usize,
    pub members: Vec<RoomMemberDraft>,
}

#[derive(Debug, Clone)]
pub struct RoomMemberDraft {
    pub enabled: bool,
    pub alias: String,
    pub host_id: String,
    pub kind: AgentKind,
    pub persona: String,
}

impl Default for RoomDraft {
    fn default() -> Self {
        Self {
            topic: TextEdit::new(""),
            cwd: TextEdit::new("~"),
            mode: RoomScheduleMode::FreePass,
            read_only_guard: true,
            max_turns: 16,
            members: vec![
                RoomMemberDraft {
                    enabled: true,
                    alias: "Agy·架构师".into(),
                    host_id: "local".into(),
                    kind: AgentKind::Agy,
                    persona: "关注系统架构、扩展性、模块边界与长期可维护性，擅长抓主线矛盾。".into(),
                },
                RoomMemberDraft {
                    enabled: true,
                    alias: "Claude·实战派".into(),
                    host_id: "local".into(),
                    kind: AgentKind::Claude,
                    persona: "关注工程落地细节、代码实证、边界条件与直接可执行的方案，反感空谈。".into(),
                },
                RoomMemberDraft {
                    enabled: true,
                    alias: "Codex·红队审计".into(),
                    host_id: "local".into(),
                    kind: AgentKind::Codex,
                    persona: "扮演批判性审查者与反方，专门找逻辑漏洞、并发竞态、性能瓶颈与隐藏风险。".into(),
                },
                RoomMemberDraft {
                    enabled: false,
                    alias: "Freehand·极简派".into(),
                    host_id: "local".into(),
                    kind: AgentKind::Freehand,
                    persona: "追求奥卡姆剃刀与最少代码量，质疑一切过度设计与不必要依赖。".into(),
                },
            ],
        }
    }
}

/// 严格判定代理是否输出 `PASS`（无实质新观点，跳过公开展示）。
pub fn is_pass_response(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return true;
    }
    let clean = trimmed
        .trim_matches(|c: char| matches!(c, '`' | '*' | '_' | '"' | '\'' | '[' | ']' | '【' | '】' | '.' | '。' | '!' | '！'))
        .trim();
    if clean.eq_ignore_ascii_case("pass") {
        return true;
    }
    // 兼容模型输出 "[别名] PASS"
    let last_token = clean.split_whitespace().last().unwrap_or("");
    clean.chars().count() <= 24 && last_token.eq_ignore_ascii_case("pass")
}

/// 剥离模型偶尔自带的 `【别名】` / `别名：` 前缀，保持聊天气泡清爽。
pub fn strip_speaker_prefix(alias: &str, text: &str) -> String {
    let mut s = text.trim();
    for pat in [
        format!("【{alias}】"),
        format!("[{alias}]"),
        format!("{alias}："),
        format!("{alias}:"),
    ] {
        if let Some(rest) = s.strip_prefix(&pat) {
            s = rest.trim_start_matches([':', '：', ' ', '\t']);
            break;
        }
    }
    s.trim().to_string()
}

/// 从发言中解析 `@别名` 或 `@claude`/`@codex`/`@agy`/`@freehand` 点名目标。
pub fn extract_mentions(text: &str, participants: &[RoomParticipant]) -> Vec<String> {
    let lower = text.to_ascii_lowercase();
    let mut hits = Vec::new();
    for p in participants {
        let alias_pat = format!("@{}", p.alias.to_ascii_lowercase());
        let short_alias = p.alias.split(['·', ' ', '-']).next().unwrap_or(&p.alias).to_ascii_lowercase();
        let short_pat = format!("@{short_alias}");
        let cli_pat = format!("@{}", p.kind.cli_name());
        if lower.contains(&alias_pat)
            || (!short_alias.is_empty() && lower.contains(&short_pat))
            || lower.contains(&cli_pat)
        {
            hits.push(p.id.clone());
        }
    }
    hits
}

/// 为指定参与者构造本轮 Prompt：
/// - 首次调用（`session_id.is_none()`）：发送完整讨论规则 + 身份人设 + 只读守则 + 当前所有记录；
/// - 续聊调用（`session_id.is_some()`）：仅增量投喂 `messages[last_seen_idx..]`，极致省 Token！
pub fn build_participant_prompt(room: &DiscussionRoom, participant: &RoomParticipant) -> String {
    let names = room
        .participants
        .iter()
        .map(|p| format!("{}（{}@{}）", p.alias, p.kind.display_name(), p.host_name))
        .collect::<Vec<_>>()
        .join("、");
    let readonly_rule = if room.read_only_guard {
        "- **严格只读讨论**：你可以读取项目文件、搜索代码、查日志来拿出硬核证据，但**禁止修改任何代码或文件**。\n"
    } else {
        ""
    };
    let pass_rule = match room.mode {
        RoomScheduleMode::FreePass => {
            "- 自主决定是否发言：仅当你有新观点、反驳、补充代码证据或需回应别人/用户提问时才发言；若无新内容或核心观点已说完，**必须只输出大写 `PASS`**（不要附带寒暄或解释）。\n"
        }
        RoomScheduleMode::MentionOnly => {
            "- 你已被定向点名，请直接针对最新问题给出高密度回应。\n"
        }
        RoomScheduleMode::RoundRobin => {
            "- 本场为结构化轮辩：请针对上一轮关键分歧给出明确立场与依据；若已完全达成共识可输出 `PASS`。\n"
        }
    };

    if participant.session_id.is_none() || participant.last_seen_idx == 0 {
        let transcript = format_messages_slice(&room.messages, 0);
        let mem_block = room
            .project_memory_context
            .as_deref()
            .map(|m| format!("\n{m}\n"))
            .unwrap_or_default();
        format!(
            r#"[Conch-Rune 多代理自由讨论室]
议题：{topic}
工作目录：{cwd}（主机：{host}）
参会成员：{names}，以及随时可能插话的用户。
你的身份：**{alias}**
你的立场/人设：{persona}{mem_block}

讨论纪律：
{pass_rule}{readonly_rule}- 发言简洁犀利，每次聚焦 1–2 个核心要点（建议 250 字以内），不同意就直说并给理由或代码行号证据，禁止和稀泥或互相吹捧。
- 可直接 `@某人` 提问或反驳；记录中标着【{alias}】的是你自己的发言，勿反驳自己；发言正文不要加自己的名字前缀。

当前讨论记录：
{transcript}

请以 **{alias}** 身份直接发言（或只输出 PASS）："#,
            topic = room.topic,
            cwd = participant.cwd,
            host = participant.host_name,
            names = names,
            alias = participant.alias,
            persona = participant.persona,
            mem_block = mem_block,
            pass_rule = pass_rule,
            readonly_rule = readonly_rule,
            transcript = transcript,
        )
    } else {
        let delta = format_messages_slice(&room.messages, participant.last_seen_idx);
        let tail = match room.mode {
            RoomScheduleMode::MentionOnly => format!("你（{0}）被点名了，请直接简洁回应（250 字内，不加名字前缀）：", participant.alias),
            _ => format!("以上是你上次表态之后的新发言。请以 {} 身份直接回应（250 字内，不加名字前缀），若无新观点或反驳则只输出 PASS：", participant.alias),
        };
        format!("[讨论室新增发言]\n{delta}\n\n{tail}")
    }
}

fn format_messages_slice(messages: &[RoomMessage], from_idx: usize) -> String {
    let lines: Vec<String> = messages
        .iter()
        .skip(from_idx)
        .filter(|m| !m.is_system && !m.is_summary && !m.text.trim().is_empty())
        .map(|m| format!("【{}】{}", m.speaker_name, m.text.trim()))
        .collect();
    if lines.is_empty() {
        "（目前尚未有人发言，你是第一位发言者，请先抛砖引玉亮明观点）".into()
    } else {
        lines.join("\n\n")
    }
}

fn build_summary_prompt(room: &DiscussionRoom) -> String {
    let transcript = format_messages_slice(&room.messages, 0);
    format!(
        r#"下面是一场多代理技术讨论的完整记录。请作为中立书记员整理一份精炼可执行的会议纪要（Markdown），包含：
## 结论（一句话）
## 共识
## 核心分歧（谁持什么立场与证据）
## 待验证假设
## 建议的下一步执行拆分（可直接交给总控指挥官派单）

只依据记录内容，不要编造。

议题：{topic}

{transcript}"#,
        topic = room.topic,
        transcript = transcript,
    )
}

/// 挑选下一位应该发言的参与者索引。
fn pick_next_participant(room: &mut DiscussionRoom) -> Option<usize> {
    if room.participants.is_empty() {
        return None;
    }
    let cur_len = room.messages.len();
    let last_speaker = room.last_public_speaker().map(ToOwned::to_owned);

    // 1. 优先响应 `@点名` 队列
    while let Some(pid) = room.priority_queue.first().cloned() {
        room.priority_queue.remove(0);
        if let Some(idx) = room.participants.iter().position(|p| p.id == pid) {
            if room.participants[idx].responded_at_len != Some(cur_len) {
                return Some(idx);
            }
        }
    }

    // 点名模式下没有待响应的点名就暂停等用户输入
    if room.mode == RoomScheduleMode::MentionOnly {
        return None;
    }

    // 2. 轮转找下一个尚未对最新消息版本表态（且不是刚发言的那位）的成员
    let n = room.participants.len();
    for offset in 0..n {
        let idx = (room.next_turn_cursor + offset) % n;
        let p = &room.participants[idx];
        if p.responded_at_len == Some(cur_len) {
            continue;
        }
        if n > 1 && last_speaker.as_deref() == Some(p.id.as_str()) && room.agent_turns_used > 0 {
            continue;
        }
        room.next_turn_cursor = (idx + 1) % n;
        return Some(idx);
    }
    None
}

/// 启动多代理讨论室异步调度循环（一个 Room 一个轻量 tokio 任务，串行有序发言，零并发撞车）。
pub fn start_room_loop(handle: StateHandle, room_id: String) {
    abort_room_task(&room_id);
    let rid_reg = room_id.clone();

    let jh = runtime::spawn_bg(async move {
        loop {
            // 1. 向主状态询问下一位发言者与增量 Prompt
            let (tx, rx) = oneshot::channel();
            let rid_q = room_id.clone();
            handle.update(move |st, ui_tx| {
                ui_tx.instant();
                let Some(room) = st.rooms.iter_mut().find(|r| r.id == rid_q) else {
                    let _ = tx.send(StepDecision::Stop);
                    return;
                };
                if room.status != RoomStatus::Running {
                    let _ = tx.send(StepDecision::Stop);
                    return;
                }
                if room.agent_turns_used >= room.max_turns {
                    room.end_reason = format!("已达发言上限（{} 条）", room.max_turns);
                    let _ = tx.send(StepDecision::FinishAndSummarize);
                    return;
                }
                if room.mode != RoomScheduleMode::MentionOnly && room.all_participants_settled() {
                    room.end_reason = "全员 PASS，讨论自然达成收尾".into();
                    let _ = tx.send(StepDecision::FinishAndSummarize);
                    return;
                }
                let Some(p_idx) = pick_next_participant(room) else {
                    if room.mode == RoomScheduleMode::MentionOnly {
                        room.status = RoomStatus::Paused;
                        room.end_reason = "等待用户 @点名".into();
                        let _ = tx.send(StepDecision::Stop);
                    } else {
                        room.end_reason = "全员表态完毕，自然结束".into();
                        let _ = tx.send(StepDecision::FinishAndSummarize);
                    }
                    return;
                };

                let read_only = room.read_only_guard;
                let prompt = build_participant_prompt(room, &room.participants[p_idx]);
                let p = &mut room.participants[p_idx];
                p.status = ParticipantStatus::Thinking;
                let snapshot = TurnJob {
                    participant_id: p.id.clone(),
                    alias: p.alias.clone(),
                    host_id: p.host_id.clone(),
                    host_name: p.host_name.clone(),
                    kind: p.kind,
                    cwd: p.cwd.clone(),
                    session_id: p.session_id.clone(),
                    read_only,
                    prompt,
                    seen_before_turn: room.messages.len(),
                };
                let _ = tx.send(StepDecision::RunTurn(snapshot));
            });

            match rx.await.unwrap_or(StepDecision::Stop) {
                StepDecision::Stop => break,
                StepDecision::FinishAndSummarize => {
                    run_room_summary(handle.clone(), room_id.clone()).await;
                    break;
                }
                StepDecision::RunTurn(job) => {
                    let h_ev = handle.clone();
                    let rid_ev = room_id.clone();
                    let pid_ev = job.participant_id.clone();
                    let alias_ev = job.alias.clone();
                    let hname_ev = job.host_name.clone();
                    let kind_ev = job.kind;
                    let mut live_msg_inserted = false;
                    let mut pending_activities: Vec<ChatItem> = Vec::new();
                    let mut text_buf = String::new();

                    let res = runtime::run_room_participant_turn(
                        job.host_id.clone(),
                        job.kind,
                        job.cwd.clone(),
                        job.prompt,
                        job.session_id.clone(),
                        job.read_only,
                        |ev| {
                            match ev {
                                ParsedEvent::ThinkingDelta(d) => {
                                    if let Some(ChatItem::Thinking { text }) = pending_activities.last_mut() {
                                        text.push_str(&d);
                                    } else {
                                        pending_activities.push(ChatItem::Thinking { text: d });
                                    }
                                    if live_msg_inserted {
                                        let acts = pending_activities.clone();
                                        let rid_u = rid_ev.clone();
                                        let pid_u = pid_ev.clone();
                                        h_ev.update(move |st, ui_tx| {
                                            ui_tx.instant();
                                            if let Some(r) = st.rooms.iter_mut().find(|x| x.id == rid_u) {
                                                if let Some(m) = r
                                                    .messages
                                                    .iter_mut()
                                                    .rev()
                                                    .find(|m| m.streaming && m.speaker_id == pid_u)
                                                {
                                                    m.activities = acts;
                                                }
                                            }
                                        });
                                    }
                                }
                                ParsedEvent::ToolUse { id, name, input } => {
                                    pending_activities.push(ChatItem::Tool {
                                        id,
                                        name,
                                        input,
                                        result: None,
                                        is_error: false,
                                    });
                                }
                                ParsedEvent::ToolResult { id, output, is_error } => {
                                    if let Some(ChatItem::Tool { result, is_error: err, .. }) = pending_activities
                                        .iter_mut()
                                        .rev()
                                        .find(|it| matches!(it, ChatItem::Tool { id: tid, result: None, .. } if tid == &id || id.is_empty()))
                                    {
                                        *result = Some(output);
                                        *err = is_error;
                                    }
                                }
                                ParsedEvent::TextDelta(d) => {
                                    text_buf.push_str(&d);
                                    let trimmed = text_buf.trim();
                                    // 先攒 8 个字符判断是不是 PASS，避免闪烁出“P”“PA”“PASS”气泡
                                    if !live_msg_inserted && trimmed.chars().count() >= 8 && !is_pass_response(trimmed) {
                                        live_msg_inserted = true;
                                        let initial_text = strip_speaker_prefix(&alias_ev, &text_buf);
                                        let acts = pending_activities.clone();
                                        let rid_u = rid_ev.clone();
                                        let pid_u = pid_ev.clone();
                                        let al_u = alias_ev.clone();
                                        let hn_u = hname_ev.clone();
                                        h_ev.update(move |st, ui_tx| {
                                            ui_tx.instant();
                                            if let Some(r) = st.rooms.iter_mut().find(|x| x.id == rid_u) {
                                                if let Some(p) = r.participants.iter_mut().find(|x| x.id == pid_u) {
                                                    p.status = ParticipantStatus::Speaking;
                                                }
                                                let assigned_id = r.messages.len();
                                                r.messages.push(RoomMessage {
                                                    id: assigned_id,
                                                    speaker_id: pid_u,
                                                    speaker_name: al_u,
                                                    speaker_kind: Some(kind_ev),
                                                    host_name: hn_u,
                                                    is_user: false,
                                                    is_summary: false,
                                                    is_system: false,
                                                    activities: acts,
                                                    expanded_activities: false,
                                                    text: initial_text,
                                                    ts: now_unix_secs(),
                                                    streaming: true,
                                                });
                                            }
                                        });
                                    } else if live_msg_inserted {
                                        let cleaned = strip_speaker_prefix(&alias_ev, &text_buf);
                                        let rid_u = rid_ev.clone();
                                        let pid_u = pid_ev.clone();
                                        h_ev.update(move |st, ui_tx| {
                                            ui_tx.instant();
                                            if let Some(r) = st.rooms.iter_mut().find(|x| x.id == rid_u) {
                                                if let Some(m) = r.messages.iter_mut().rev().find(|m| m.streaming && m.speaker_id == pid_u) {
                                                    m.text = cleaned;
                                                }
                                            }
                                        });
                                    }
                                }
                                _ => {}
                            }
                        },
                    )
                    .await;

                    let rid_fin = room_id.clone();
                    let acts_fin = pending_activities;
                    handle.update(move |st, ui_tx| {
                        ui_tx.instant();
                        let Some(r) = st.rooms.iter_mut().find(|x| x.id == rid_fin) else { return };
                        match res {
                            Ok((new_sid, final_raw, tokens)) => {
                                let clean_text = strip_speaker_prefix(&job.alias, &final_raw);
                                let is_pass = is_pass_response(&clean_text);
                                if is_pass {
                                    // 若中途误插了流式消息，回收
                                    if let Some(pos) = r.messages.iter().rposition(|m| m.streaming && m.speaker_id == job.participant_id) {
                                        r.messages.remove(pos);
                                    }
                                    let cur_len = r.messages.len();
                                    let has_mid_turn_other = r
                                        .messages
                                        .iter()
                                        .skip(job.seen_before_turn)
                                        .any(|m| !m.is_system && m.speaker_id != job.participant_id);
                                    if let Some(p) = r.participants.iter_mut().find(|x| x.id == job.participant_id) {
                                        if let Some(sid) = new_sid {
                                            p.session_id = Some(sid);
                                        }
                                        p.tokens_used = p.tokens_used.saturating_add(tokens);
                                        if has_mid_turn_other {
                                            p.last_seen_idx = job.seen_before_turn.min(cur_len);
                                            p.responded_at_len = Some(job.seen_before_turn.min(cur_len));
                                            p.status = ParticipantStatus::Idle;
                                        } else {
                                            p.last_seen_idx = cur_len;
                                            p.responded_at_len = Some(cur_len);
                                            p.status = ParticipantStatus::Passed;
                                        }
                                    }
                                } else {
                                    if let Some(m) = r.messages.iter_mut().rev().find(|m| m.streaming && m.speaker_id == job.participant_id) {
                                        m.text = clean_text.clone();
                                        m.activities = acts_fin;
                                        m.streaming = false;
                                    } else {
                                        let id = r.messages.len();
                                        r.messages.push(RoomMessage {
                                            id,
                                            speaker_id: job.participant_id.clone(),
                                            speaker_name: job.alias.clone(),
                                            speaker_kind: Some(job.kind),
                                            host_name: job.host_name.clone(),
                                            is_user: false,
                                            is_summary: false,
                                            is_system: false,
                                            activities: acts_fin,
                                            expanded_activities: false,
                                            text: clean_text.clone(),
                                            ts: now_unix_secs(),
                                            streaming: false,
                                        });
                                    }
                                    r.agent_turns_used += 1;
                                    let cur_len = r.messages.len();
                                    let has_mid_turn_other = r
                                        .messages
                                        .iter()
                                        .skip(job.seen_before_turn)
                                        .any(|m| !m.is_system && m.speaker_id != job.participant_id);
                                    // 扫描发言中是否 @ 了其他成员，加入优先队列
                                    let mentions = extract_mentions(&clean_text, &r.participants);
                                    for mpid in mentions {
                                        if mpid != job.participant_id && !r.priority_queue.contains(&mpid) {
                                            r.priority_queue.push(mpid);
                                        }
                                    }
                                    if let Some(p) = r.participants.iter_mut().find(|x| x.id == job.participant_id) {
                                        if let Some(sid) = new_sid {
                                            p.session_id = Some(sid);
                                        }
                                        p.tokens_used = p.tokens_used.saturating_add(tokens);
                                        if has_mid_turn_other {
                                            p.last_seen_idx = job.seen_before_turn.min(cur_len);
                                            p.responded_at_len = Some(job.seen_before_turn.min(cur_len));
                                        } else {
                                            p.last_seen_idx = cur_len;
                                            p.responded_at_len = Some(cur_len);
                                        }
                                        p.status = ParticipantStatus::Idle;
                                    }
                                }
                            }
                            Err(err) => {
                                if let Some(pos) = r.messages.iter().rposition(|m| m.streaming && m.speaker_id == job.participant_id) {
                                    r.messages.remove(pos);
                                }
                                let cur_len = r.messages.len();
                                r.messages.push(RoomMessage {
                                    id: cur_len,
                                    speaker_id: "sys".into(),
                                    speaker_name: "系统".into(),
                                    speaker_kind: None,
                                    host_name: job.host_name.clone(),
                                    is_user: false,
                                    is_summary: false,
                                    is_system: true,
                                    activities: Vec::new(),
                                    expanded_activities: false,
                                    text: format!("{} 调用失败，本轮跳过：{err}", job.alias),
                                    ts: now_unix_secs(),
                                    streaming: false,
                                });
                                r.agent_turns_used += 1;
                                let new_len = r.messages.len();
                                if let Some(p) = r.participants.iter_mut().find(|x| x.id == job.participant_id) {
                                    p.status = ParticipantStatus::Error;
                                    p.last_seen_idx = new_len;
                                    p.responded_at_len = Some(new_len);
                                }
                            }
                        }
                    });

                    // 轻微节拍间隔，给用户留出插话或暂停窗口
                    tokio::time::sleep(std::time::Duration::from_millis(350)).await;
                }
            }
        }
    });

    register_room_task(&rid_reg, jh.abort_handle());
}

/// 讨论结束后自动由首位参会代理作为中立书记员整理会议纪要。
pub async fn run_room_summary(handle: StateHandle, room_id: String) {
    let (tx, rx) = oneshot::channel();
    let rid_q = room_id.clone();
    handle.update(move |st, ui_tx| {
        ui_tx.instant();
        let Some(r) = st.rooms.iter_mut().find(|x| x.id == rid_q) else {
            let _ = tx.send(None);
            return;
        };
        if r.agent_turns_used < 2 {
            r.status = RoomStatus::Finished;
            let _ = tx.send(None);
            return;
        }
        r.status = RoomStatus::Summarizing;
        let prompt = build_summary_prompt(r);
        let scribe = r.participants.first().cloned();
        let _ = tx.send(scribe.map(|p| (p.host_id, p.kind, p.cwd, prompt)));
    });

    let Ok(Some((host_id, kind, cwd, prompt))) = rx.await else {
        return;
    };

    let res = runtime::run_room_participant_turn(host_id, kind, cwd, prompt, None, true, |_| {}).await;
    handle.update(move |st, ui_tx| {
        ui_tx.instant();
        let mut ledger_record: Option<(String, String, String)> = None;
        if let Some(r) = st.rooms.iter_mut().find(|x| x.id == room_id) {
            if let Ok((_sid, summary_text, _tok)) = res {
                let s = summary_text.trim().to_string();
                if !s.is_empty() {
                    r.summary = s.clone();
                    r.proposed_actions = crate::memory::extract_proposed_actions(&s)
                        .into_iter()
                        .map(|t| ProposedAction { text: t, checked: true })
                        .collect();
                    let concl = crate::memory::extract_one_line_conclusion(&s, &r.topic);
                    ledger_record = Some((r.cwd.clone(), format!("讨论室 · {}", r.topic), concl));
                    let id = r.messages.len();
                    r.messages.push(RoomMessage {
                        id,
                        speaker_id: "scribe".into(),
                        speaker_name: "会议纪要".into(),
                        speaker_kind: None,
                        host_name: String::new(),
                        is_user: false,
                        is_summary: true,
                        is_system: false,
                        activities: Vec::new(),
                        expanded_activities: false,
                        text: s,
                        ts: now_unix_secs(),
                        streaming: false,
                    });
                }
            }
            r.status = RoomStatus::Finished;
            for p in &mut r.participants {
                if matches!(p.status, ParticipantStatus::Thinking | ParticipantStatus::Speaking) {
                    p.status = ParticipantStatus::Idle;
                }
            }
        }
        if let Some((rcwd, src, concl)) = ledger_record {
            st.ledger.record(&rcwd, src, concl);
        }
    });
}

enum StepDecision {
    Stop,
    FinishAndSummarize,
    RunTurn(TurnJob),
}

struct TurnJob {
    participant_id: String,
    alias: String,
    host_id: String,
    host_name: String,
    kind: AgentKind,
    cwd: String,
    session_id: Option<String>,
    read_only: bool,
    prompt: String,
    seen_before_turn: usize,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_room() -> DiscussionRoom {
        DiscussionRoom {
            id: "r1".into(),
            topic: "是否引入本地控制面".into(),
            cwd: "/repo".into(),
            mode: RoomScheduleMode::FreePass,
            read_only_guard: true,
            max_turns: 12,
            agent_turns_used: 0,
            status: RoomStatus::Running,
            end_reason: String::new(),
            participants: vec![
                RoomParticipant {
                    id: "p1".into(),
                    alias: "Agy·架构师".into(),
                    host_id: "local".into(),
                    host_name: "local".into(),
                    kind: AgentKind::Agy,
                    cwd: "/repo".into(),
                    persona: "架构".into(),
                    session_id: None,
                    last_seen_idx: 0,
                    responded_at_len: None,
                    status: ParticipantStatus::Idle,
                    tokens_used: 0,
                },
                RoomParticipant {
                    id: "p2".into(),
                    alias: "Claude·实战派".into(),
                    host_id: "OCI".into(),
                    host_name: "OCI".into(),
                    kind: AgentKind::Claude,
                    cwd: "/srv/app".into(),
                    persona: "实战".into(),
                    session_id: Some("sid-c".into()),
                    last_seen_idx: 1,
                    responded_at_len: None,
                    status: ParticipantStatus::Idle,
                    tokens_used: 0,
                },
            ],
            messages: vec![
                RoomMessage {
                    id: 0,
                    speaker_id: "p1".into(),
                    speaker_name: "Agy·架构师".into(),
                    speaker_kind: Some(AgentKind::Agy),
                    host_name: "local".into(),
                    is_user: false,
                    is_summary: false,
                    is_system: false,
                    activities: Vec::new(),
                    expanded_activities: false,
                    text: "我建议用 Unix Socket 控制面。".into(),
                    ts: 1,
                    streaming: false,
                },
                RoomMessage {
                    id: 1,
                    speaker_id: "user".into(),
                    speaker_name: "你".into(),
                    speaker_kind: None,
                    host_name: String::new(),
                    is_user: true,
                    is_summary: false,
                    is_system: false,
                    activities: Vec::new(),
                    expanded_activities: false,
                    text: "@Claude 你在 OCI 节点上怎么看？".into(),
                    ts: 2,
                    streaming: false,
                },
            ],
            summary: String::new(),
            proposed_actions: Vec::new(),
            project_memory_context: None,
            input: TextEdit::new(""),
            next_turn_cursor: 0,
            priority_queue: Vec::new(),
            created_at: 1,
        }
    }

    #[test]
    fn pass_detection_and_prefix_stripping_work() {
        assert!(is_pass_response("PASS"));
        assert!(is_pass_response("  `pass.` "));
        assert!(is_pass_response("【Claude】 PASS"));
        assert!(!is_pass_response("我反对这个方案，因为没有考虑 SSH 断线"));
        assert_eq!(strip_speaker_prefix("Claude·实战派", "【Claude·实战派】：建议直接上"), "建议直接上");
    }

    #[test]
    fn incremental_prompt_and_mentions_work() {
        let room = sample_room();
        let hits = extract_mentions("@Claude 你怎么看？", &room.participants);
        assert_eq!(hits, vec!["p2".to_string()]);

        // p2 已有 session_id 且 last_seen_idx=1，应只收到增量第 2 条消息
        let delta_prompt = build_participant_prompt(&room, &room.participants[1]);
        assert!(delta_prompt.contains("[讨论室新增发言]"));
        assert!(delta_prompt.contains("你在 OCI 节点上怎么看"));
        assert!(!delta_prompt.contains("我建议用 Unix Socket 控制面"));

        // p1 尚无 session_id，应收到完整引导+全部消息
        let full_prompt = build_participant_prompt(&room, &room.participants[0]);
        assert!(full_prompt.contains("是否引入本地控制面"));
        assert!(full_prompt.contains("严格只读讨论"));
    }
}
