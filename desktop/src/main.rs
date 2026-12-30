#![forbid(unsafe_code)]

mod ctl;
mod demo;
mod desktop;
mod i18n;
mod memory;
mod model;
mod pane;
mod openui;
mod parsers;
mod preview;
mod room;
mod runtime;
mod scripts;
mod theme;
mod ui;
mod view;
mod state_nav;
mod state_orch;

use std::collections::{HashMap, HashSet};

use rune::{App, AppSpec, CloseResponse, PopupMenuRequest, TextEdit, Tx};

/// 统一更新事务句柄：GUI 模式透传 `rune::Tx`，无头后台模式为空操作。
pub struct UpdateTx<'a>(Option<&'a mut Tx>);

impl UpdateTx<'_> {
    pub fn instant(&mut self) {
        if let Some(tx) = self.0.as_deref_mut() {
            tx.instant();
        }
    }

    pub fn set_font_families(&mut self, sans: &str, mono: &str) {
        if let Some(tx) = self.0.as_deref_mut() {
            tx.set_font_families(sans, mono);
        }
    }
}

/// 统一状态句柄：GUI 模式封装 `rune::AppHandle<State>`，无头模式（`--headless` / `daemon`）
/// 封装单线程异步事件队列，不依赖任何 Wayland/X11/GPU 显示器即可常驻托管总控编排与讨论室。
#[derive(Clone)]
pub enum StateHandle {
    Gui(rune::AppHandle<State>),
    Headless(tokio::sync::mpsc::UnboundedSender<Box<dyn FnOnce(&mut State) + Send + 'static>>),
}

impl StateHandle {
    pub fn update<F>(&self, f: F)
    where
        F: FnOnce(&mut State, &mut UpdateTx<'_>) + Send + 'static,
    {
        match self {
            StateHandle::Gui(h) => {
                h.update(move |st, tx| {
                    let mut utx = UpdateTx(Some(tx));
                    f(st, &mut utx);
                });
            }
            StateHandle::Headless(tx) => {
                let _ = tx.send(Box::new(move |st: &mut State| {
                    let mut utx = UpdateTx(None);
                    f(st, &mut utx);
                }));
            }
        }
    }

    pub fn hide(&self) {
        if let StateHandle::Gui(h) = self {
            h.hide();
        }
    }

    pub fn open(&self) {
        if let StateHandle::Gui(h) = self {
            h.open();
        }
    }
}

use crate::memory::{DecisionLedger, TeamPreset};
use crate::model::{
    AgentKind, Attachment, ChatItem, ContextUsage, ConvRole, ConvStatus, Conversation, DecisionOption,
    FloatingWindow, HistorySession, HostInfo, Orchestration, PermissionPolicy, now_unix_secs,
};
use crate::pane::{PaneNode, PaneSnapshot, SplitAxis};
use crate::room::{DiscussionRoom, RoomDraft};
use crate::theme::{FontSizePreset, FontStylePreset, ThemeMode};

const MAX_NAV_HISTORY: usize = 64;

/// 附件与截图投放目标：具体会话输入框或舰队总览/空白新会话编排框。
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AttachTarget {
    Conversation(String),
    Hub,
}

/// 视图导航快照：用于支持前进/后退返回上一个界面（舰队总览、主机筛选、会话或分屏工作区）。
#[derive(Debug, Clone, PartialEq)]
pub struct NavSnapshot {
    pub layout: WorkspaceLayout,
    pub selected_host: Option<String>,
    pub root_pane: PaneSnapshot,
    pub focused_pane_id: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RightDrawer {
    None,
    Git,
}

/// 主工作区视图模式：
/// - `Fleet`：舰队总览（并行卡片实时看全部会话进度 + 并行/总控启动器 + 讨论室 + 主机工作位）
/// - `Workspace`：可无限递归拆分的会话工作区（支持平铺拖拽调比例 & 自由浮动窗口画布）
/// - `Room`：多代理同框自由讨论室（跨主机异构代理在一个聊天框自由讨论与举证）
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WorkspaceLayout {
    Fleet,
    Workspace,
    Room,
}

/// 工作区窗格排布形态：平铺分屏树（支持分割线拖拽调比例）或自由浮动画布（任意拖动位置/缩放/置顶）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WorkspaceArrangeMode {
    Tiled,
    FreeCanvas,
}

/// 舰队总览顶部 Composer 启动模式。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HubLaunchMode {
    Parallel,
    Commander,
}

pub struct State {
    pub hosts: Vec<HostInfo>,
    pub selected_host: Option<String>,
    pub show_offline_hosts: bool,
    pub conversations: Vec<Conversation>,
    pub orchestrations: Vec<Orchestration>,
    pub rooms: Vec<DiscussionRoom>,
    pub active_room_id: Option<String>,
    pub room_draft: RoomDraft,
    /// 跨代理共享版本化项目共识账本（自动静默注入，落盘 `~/.config/conch-rune/ledger.json`）
    pub ledger: DecisionLedger,
    /// 可复用多代理编队预设（内置 + 用户保存）
    pub team_presets: Vec<TeamPreset>,
    pub active_preset_name: String,
    pub layout: WorkspaceLayout,
    pub arrange_mode: WorkspaceArrangeMode,
    pub floating_windows: HashMap<String, FloatingWindow>,
    pub floating_drag_origin: Option<(String, f32, f32, f32, f32)>,
    pub next_z_order: u64,
    pub maximized_pane_id: Option<usize>,
    pub root_pane: PaneNode,
    pub focused_pane_id: usize,
    pub next_pane_id: usize,
    pub nav_back: Vec<NavSnapshot>,
    pub nav_forward: Vec<NavSnapshot>,
    pub(crate) in_nav_recording: bool,
    pub pane_input_fallback: TextEdit,
    pub git_conv_id: Option<String>,
    pub launch_mode: HubLaunchMode,
    pub launch_host: String,
    /// 支持多选代理进行并行 Fan-out 编排（默认选中 Claude）；总控模式选单个主帅（推荐 Agy / Claude）
    pub launch_agents: HashSet<AgentKind>,
    pub launch_commander_agent: AgentKind,
    pub launch_permission: PermissionPolicy,
    pub launch_models: HashMap<AgentKind, String>,
    pub launch_worktree: bool,
    pub launch_cwd: TextEdit,
    pub launch_prompt: TextEdit,
    pub hub_attachments: Vec<Attachment>,
    /// 并行会话舰队卡片的有序多选列表（点击选中高亮、再次点击放弃，多选后一键自动排布并行窗格）
    pub fleet_selected_convs: Vec<String>,
    pub screenshot_hide_window: bool,
    pub screenshot_editor: Option<ui::screenshot::ScreenshotEditorState>,
    /// 当前展开上下文窗口详情弹窗卡片的会话 ID（`None` 表示关闭）
    pub context_popover_conv_id: Option<String>,
    pub sidebar_open: bool,
    pub sidebar_width: f32,
    pub sidebar_search_open: bool,
    pub sidebar_search: TextEdit,
    pub host_last_cwd: HashMap<String, String>,
    pub show_hosts_in_sidebar: bool,
    pub show_archived_in_sidebar: bool,
    pub sidebar_idle_limit: usize,
    /// 侧栏会话元数据（key = `conv:<id>` 或 `hist:<host>:<kind>:<sid>`）
    pub pinned_keys: HashSet<String>,
    pub unread_keys: HashSet<String>,
    pub archived_keys: HashSet<String>,
    pub hidden_history_keys: HashSet<String>,
    pub custom_titles: HashMap<String, String>,
    pub renaming_key: Option<String>,
    pub rename_edit: TextEdit,
    pub open_popup: Option<PopupMenuRequest>,
    pub open_submenu_idx: Option<usize>,
    pub last_selection: String,
    pub drawer: RightDrawer,
    pub theme_mode: ThemeMode,
    pub font_size: FontSizePreset,
    pub font_style: FontStylePreset,
    pub force_quit: bool,
    pub desktop: Option<desktop::DesktopBridge>,
    pub handle: Option<StateHandle>,
    /// rune 原生图片解码缓存（全屏预览、聊天内图片卡片共用，由 AppSpec::setup 注入 Waker）
    pub image_cache: Option<std::sync::Arc<rune::ImageCache>>,
    /// 应用唤醒器（传给图片缓存与媒体播放器，解码/播放状态变化时重绘）
    pub waker: Option<rune::Waker>,
    /// 富媒体全屏预览状态（图片 / 音视频 / 3D / 文档 / 文本）
    pub preview: Option<preview::PreviewState>,
    /// OpenUI 生成式界面交互状态（key = `openui-<conv>-<idx>::$binding`，value = 选中项）
    pub openui_state: HashMap<String, String>,
}


impl State {
    pub fn new(handle: Option<StateHandle>) -> Self {
        let hosts = runtime::discover_hosts();
        let mut launch_agents = HashSet::new();
        launch_agents.insert(AgentKind::Claude);
        let mut team_presets = memory::builtin_team_presets();
        team_presets.extend(memory::load_custom_presets());
        let prefs = state_nav::load_ui_prefs();
        theme::set_font_scale(prefs.font_size.scale());
        Self {
            hosts,
            selected_host: None,
            show_offline_hosts: false,
            conversations: Vec::new(),
            orchestrations: Vec::new(),
            rooms: Vec::new(),
            active_room_id: None,
            room_draft: RoomDraft::default(),
            ledger: DecisionLedger::load(),
            team_presets,
            active_preset_name: "架构评审 · 3 代理".into(),
            layout: WorkspaceLayout::Fleet,
            arrange_mode: WorkspaceArrangeMode::Tiled,
            floating_windows: HashMap::new(),
            floating_drag_origin: None,
            next_z_order: 1,
            maximized_pane_id: None,
            root_pane: PaneNode::leaf(1, None),
            focused_pane_id: 1,
            next_pane_id: 2,
            nav_back: Vec::new(),
            nav_forward: Vec::new(),
            in_nav_recording: false,
            pane_input_fallback: TextEdit::new(""),
            git_conv_id: None,
            launch_mode: HubLaunchMode::Parallel,
            launch_host: "local".into(),
            launch_agents,
            launch_commander_agent: AgentKind::Agy,
            launch_permission: PermissionPolicy::Auto,
            launch_models: HashMap::new(),
            launch_worktree: true,
            launch_cwd: TextEdit::new("~"),
            launch_prompt: TextEdit::new(""),
            hub_attachments: Vec::new(),
            fleet_selected_convs: Vec::new(),
            screenshot_hide_window: false,
            screenshot_editor: None,
            context_popover_conv_id: None,
            sidebar_open: prefs.sidebar_open,
            sidebar_width: prefs.sidebar_width.clamp(210.0, 500.0),
            sidebar_search_open: false,
            sidebar_search: TextEdit::new(""),
            host_last_cwd: prefs.host_last_cwd,
            show_hosts_in_sidebar: false,
            show_archived_in_sidebar: false,
            sidebar_idle_limit: 14,
            pinned_keys: prefs.pinned_keys,
            unread_keys: HashSet::new(),
            archived_keys: prefs.archived_keys,
            hidden_history_keys: prefs.hidden_history_keys,
            custom_titles: prefs.custom_titles,
            renaming_key: None,
            rename_edit: TextEdit::new(""),
            open_popup: None,
            open_submenu_idx: None,
            last_selection: String::new(),
            drawer: RightDrawer::None,
            theme_mode: prefs.theme_mode,
            font_size: prefs.font_size,
            font_style: prefs.font_style,
            force_quit: false,
            desktop: None,
            handle,
            image_cache: None,
            waker: None,
            preview: None,
            openui_state: HashMap::new(),
        }
    }

    pub fn launch_in_pane(&mut self, pane_id: usize) {
        let prompt = self
            .root_pane
            .leaf_input_mut(pane_id)
            .map(|ed| ed.text.trim().to_string())
            .unwrap_or_default();
        let attachments = std::mem::take(&mut self.hub_attachments);
        if prompt.is_empty() && attachments.is_empty() {
            return;
        }
        let kind = AgentKind::ALL
            .into_iter()
            .find(|k| self.launch_agents.contains(k))
            .unwrap_or(AgentKind::Claude);
        let host_id = self.launch_host.clone();
        let host_name = self
            .hosts
            .iter()
            .find(|h| h.id == host_id)
            .map(|h| h.display_name.clone())
            .unwrap_or_else(|| host_id.clone());
        let cwd = {
            let t = self.launch_cwd.text.trim();
            if t.is_empty() { "~".to_string() } else { t.to_string() }
        };
        self.remember_host_cwd(&host_id, &cwd);
        let isolate = self.launch_worktree && cwd != "~";
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let conv_id = format!("conv-{ts}-p{pane_id}");
        let display_user_text = runtime::compose_prompt_with_paths(&prompt, &attachments, None);
        let title_src = if prompt.is_empty() {
            attachments.first().map(|a| a.name.as_str()).unwrap_or("附件会话")
        } else {
            prompt.as_str()
        };
        let title: String = title_src.chars().take(38).collect();
        let init_model = self.launch_models.get(&kind).cloned();
        let init_perm = self.launch_permission;
        let prompt_with_mem = self.prepend_project_ledger(&cwd, &prompt);
        let conv = Conversation {
            id: conv_id.clone(),
            host_id: host_id.clone(),
            host_name,
            kind,
            cwd: cwd.clone(),
            title,
            worktree_branch: String::new(),
            role: ConvRole::Standalone,
            model_override: init_model.clone(),
            permission: init_perm,
            session_id: None,
            history_path: None,
            run_dir: None,
            remote_pid: None,
            input_holder_pid: None,
            status: ConvStatus::Starting,
            loading_history: false,
            items: vec![ChatItem::User { text: display_user_text }],
            expanded_groups: HashSet::new(),
            expanded_items: HashSet::new(),
            step_card_overrides: HashMap::new(),
            usage: ContextUsage::default(),
            live_telemetry: None,
            loading_telemetry: false,
            selected_quota_group: None,
            turn_started_at: Some(now_unix_secs()),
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
        self.conversations.insert(0, conv);
        self.navigate_with(|st| {
            st.root_pane.set_leaf_conv(pane_id, Some(conv_id.clone()));
            st.focused_pane_id = pane_id;
            st.layout = WorkspaceLayout::Workspace;
        });

        if let Some(handle) = self.handle.clone() {
            runtime::start_turn_with_attachments(
                handle,
                conv_id,
                host_id,
                kind,
                cwd,
                prompt_with_mem,
                attachments,
                None,
                isolate,
                init_model,
                init_perm,
            );
        }
    }

    pub fn open_history_in_pane(&mut self, pane_id: usize, host_name: &str, sess: &HistorySession) {
        self.navigate_with(|st| {
            st.focused_pane_id = pane_id;
            st.open_history_session(host_name, sess, false);
        });
    }

    pub fn expand_all_activities(&mut self, conv_id: &str) {
        if let Some(conv) = self.conversations.iter_mut().find(|c| c.id == conv_id) {
            let mut i = 0;
            while i < conv.items.len() {
                if matches!(conv.items[i], ChatItem::Thinking { .. } | ChatItem::Tool { .. }) {
                    conv.expanded_groups.insert(i);
                    while i < conv.items.len()
                        && matches!(conv.items[i], ChatItem::Thinking { .. } | ChatItem::Tool { .. })
                    {
                        conv.expanded_items.insert(i);
                        i += 1;
                    }
                } else {
                    i += 1;
                }
            }
        }
    }

    pub fn collapse_all_activities(&mut self, conv_id: &str) {
        if let Some(conv) = self.conversations.iter_mut().find(|c| c.id == conv_id) {
            conv.expanded_groups.clear();
            conv.expanded_items.clear();
        }
    }

    pub fn reload_conversation_history(&mut self, conv_id: &str) {
        let Some(handle) = self.handle.clone() else { return };
        let Some(conv) = self.conversations.iter_mut().find(|c| c.id == conv_id) else { return };
        let Some(sid) = conv.session_id.clone() else { return };
        let path = conv.history_path.clone().unwrap_or_default();
        conv.loading_history = true;
        conv.history_epoch = conv.history_epoch.saturating_add(1);
        let epoch = conv.history_epoch;
        let live_seq = conv.live_write_seq;
        runtime::load_history_session(
            handle,
            conv.id.clone(),
            conv.host_id.clone(),
            conv.kind,
            sid,
            path,
            conv.cwd.clone(),
            epoch,
            live_seq,
        );
    }

    /// 当前会话是否正呈现在用户的工作区视图中（用于精准控制「未读 / 等你处理」标记，避免看到还标未读）。
    pub fn is_conv_visible_in_workspace(&self, conv_id: &str) -> bool {
        self.layout == WorkspaceLayout::Workspace && self.root_pane.find_pane_with_conv(conv_id).is_some()
    }

    /// 响应决策/权限确认卡片的一键点选（借鉴 Alma 交互审批闭环）：
    /// - 立即标记卡片已处理并记录所选项；
    /// - 若进程仍存活且支持 FIFO 写入，直接发送原生审批/回复包；
    /// - 若进程已退出，则以选中文本自动续聊开启下一回合。
    pub fn answer_decision(&mut self, conv_id: &str, decision_id: &str, opt: DecisionOption) {
        self.unread_keys.remove(&format!("conv:{conv_id}"));
        let Some(conv) = self.conversations.iter_mut().find(|c| c.id == conv_id) else {
            return;
        };
        let mut matched_raw_ctx: Option<String> = None;
        for it in conv.items.iter_mut().rev() {
            if let ChatItem::Decision { id, raw_context, resolved, chosen_label, .. } = it {
                if *id == decision_id && !*resolved {
                    *resolved = true;
                    *chosen_label = Some(opt.label.clone());
                    matched_raw_ctx = Some(raw_context.clone());
                    break;
                }
            }
        }
        let Some(raw_ctx) = matched_raw_ctx else {
            return;
        };
        conv.mark_live_write();
        conv.user_stopped_at = None;
        if conv.status == ConvStatus::WaitingDecision {
            conv.status = ConvStatus::Running;
        }

        let Some(handle) = self.handle.clone() else { return };
        let host_id = conv.host_id.clone();
        let kind = conv.kind;
        if let (Some(rdir), Some(pid)) = (conv.run_dir.clone(), conv.remote_pid) {
            runtime::reply_to_decision(
                handle,
                conv_id.to_string(),
                host_id,
                kind,
                rdir,
                pid,
                decision_id.to_string(),
                raw_ctx,
                opt,
            );
        } else {
            // 进程不在运行中时，优雅降级为续聊发送所选答复
            let reply_text = if opt.reply.is_empty() { opt.label.clone() } else { opt.reply.clone() };
            conv.status = ConvStatus::Starting;
            conv.turn_started_at = Some(now_unix_secs());
            conv.push_user_optimistic(reply_text.clone());
            let cwd = conv.cwd.clone();
            let sid = conv.session_id.clone();
            let model_ov = conv.model_override.clone();
            let perm = conv.permission;
            runtime::start_turn_configured(
                handle,
                conv_id.to_string(),
                host_id,
                kind,
                cwd,
                reply_text,
                sid,
                false,
                model_ov,
                perm,
            );
        }
    }

    pub fn close_conversation(&mut self, conv_id: &str) {
        if let Some(conv) = self.conversations.iter().find(|c| c.id == conv_id) {
            if conv.status.is_active() {
                if let Some(handle) = self.handle.clone() {
                    runtime::stop_conversation(
                        handle,
                        conv.id.clone(),
                        conv.host_id.clone(),
                        conv.remote_pid,
                        conv.run_dir.clone(),
                    );
                }
            }
        }
        self.conversations.retain(|c| c.id != conv_id);
        self.fleet_selected_convs.retain(|id| id != conv_id);
        self.root_pane.remove_conv_refs(conv_id);
        for snap in &mut self.nav_back {
            snap.root_pane.remove_conv_refs(conv_id);
        }
        for snap in &mut self.nav_forward {
            snap.root_pane.remove_conv_refs(conv_id);
        }
        self.nav_back.dedup();
        self.nav_forward.dedup();
        if self.git_conv_id.as_deref() == Some(conv_id) {
            self.git_conv_id = None;
            self.drawer = RightDrawer::None;
        }
    }

    pub fn open_terminal_at(&self, host_id: &str, cwd: &str) {
        let target_cmd = if host_id == "local" {
            format!("cd {} 2>/dev/null; exec \"${{SHELL:-/bin/bash}}\"", scripts::shell_path(cwd))
        } else {
            let remote_cmd = format!(
                "cd {} 2>/dev/null; exec \"${{SHELL:-/bin/sh}}\" -l",
                scripts::shell_path(cwd)
            );
            format!(
                "ssh -t {} {}",
                scripts::shell_quote(host_id),
                scripts::shell_quote(&remote_cmd)
            )
        };
        let _ = std::process::Command::new("/bin/sh")
            .arg("-c")
            .arg(format!(
                "for term in ghostty alacritty kitty foot wezterm xdg-terminal-exec; do \
                   if command -v \"$term\" >/dev/null 2>&1; then \
                     case \"$term\" in \
                       ghostty) setsid -f ghostty -e /bin/sh -c {cmd} >/dev/null 2>&1; exit 0;; \
                       alacritty) setsid -f alacritty -e /bin/sh -c {cmd} >/dev/null 2>&1; exit 0;; \
                       kitty) setsid -f kitty /bin/sh -c {cmd} >/dev/null 2>&1; exit 0;; \
                       foot) setsid -f foot /bin/sh -c {cmd} >/dev/null 2>&1; exit 0;; \
                       wezterm) setsid -f wezterm start -- /bin/sh -c {cmd} >/dev/null 2>&1; exit 0;; \
                       *) setsid -f \"$term\" /bin/sh -c {cmd} >/dev/null 2>&1; exit 0;; \
                     esac; \
                   fi; \
                 done",
                cmd = scripts::shell_quote(&target_cmd)
            ))
            .spawn();
    }

    pub fn toggle_fleet_selection(&mut self, conv_id: String) {
        if let Some(pos) = self.fleet_selected_convs.iter().position(|id| id == &conv_id) {
            self.fleet_selected_convs.remove(pos);
        } else if self.conversations.iter().any(|c| c.id == conv_id) {
            self.fleet_selected_convs.push(conv_id);
        }
    }

    pub fn clear_fleet_selection(&mut self) {
        self.fleet_selected_convs.clear();
    }

    pub fn fleet_selection_order(&self, conv_id: &str) -> Option<usize> {
        self.fleet_selected_convs.iter().position(|id| id == conv_id).map(|i| i + 1)
    }

    /// 将指定的一组会话自动排布为均衡并行分屏工作区（1→单格，2→左右，3→上2下1，4→2×2，5→上3下2，6→3×2…）。
    pub fn open_conversations_as_parallel_grid(&mut self, conv_ids: Vec<String>) {
        let valid: Vec<String> = conv_ids
            .into_iter()
            .filter(|id| self.conversations.iter().any(|c| c.id == *id))
            .collect();
        if valid.is_empty() {
            return;
        }
        self.navigate_with(|st| {
            for cid in &valid {
                st.unread_keys.remove(&format!("conv:{cid}"));
            }
            let mut saved_drafts = HashMap::new();
            st.root_pane.collect_inputs_by_conv(&mut saved_drafts);
            let mut next_id = st.next_pane_id;
            let mut alloc = || {
                let id = next_id;
                next_id += 1;
                id
            };
            let (grid_root, focus_id) = PaneNode::auto_grid(&valid, &mut alloc, &mut saved_drafts);
            st.next_pane_id = next_id;
            st.root_pane = grid_root;
            st.focused_pane_id = focus_id;
            st.layout = WorkspaceLayout::Workspace;
        });
    }

    /// 将当前舰队卡片多选中的所有会话自动排布成并行窗格并立即进入并行工作区。
    pub fn open_fleet_selection_as_panes(&mut self) {
        let ids: Vec<String> = self
            .fleet_selected_convs
            .iter()
            .filter(|id| self.conversations.iter().any(|c| c.id == **id))
            .cloned()
            .collect();
        self.fleet_selected_convs = ids.clone();
        self.open_conversations_as_parallel_grid(ids);
    }

    /// 并行编排派发（Fan-out）：根据选中的 1~5 个代理并发启动独立会话；
    /// 自动使用 `PaneNode::auto_grid` 排布 1/2/3/4/5 窗格并切入并行工作区，同时同步舰队多选列表！
    pub fn launch_orchestrated(&mut self) {
        let prompt = self.launch_prompt.text.trim().to_string();
        let attachments = std::mem::take(&mut self.hub_attachments);
        if prompt.is_empty() && attachments.is_empty() {
            return;
        }
        let mut kinds: Vec<AgentKind> = AgentKind::ALL
            .into_iter()
            .filter(|k| self.launch_agents.contains(k))
            .collect();
        if kinds.is_empty() {
            kinds.push(AgentKind::Claude);
        }

        let host_id = self.launch_host.clone();
        let host_name = self
            .hosts
            .iter()
            .find(|h| h.id == host_id)
            .map(|h| h.display_name.clone())
            .unwrap_or_else(|| host_id.clone());
        let cwd = {
            let t = self.launch_cwd.text.trim();
            if t.is_empty() { "~".to_string() } else { t.to_string() }
        };
        self.remember_host_cwd(&host_id, &cwd);
        let isolate = self.launch_worktree && (kinds.len() > 1 || cwd != "~");
        let base_ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);

        let display_user_text = runtime::compose_prompt_with_paths(&prompt, &attachments, None);
        let title_src = if prompt.is_empty() {
            attachments.first().map(|a| a.name.as_str()).unwrap_or("附件会话")
        } else {
            prompt.as_str()
        };

        let init_perm = self.launch_permission;
        let prompt_with_mem = self.prepend_project_ledger(&cwd, &prompt);
        let mut spawned_ids = Vec::new();
        for (idx, kind) in kinds.into_iter().enumerate() {
            let conv_id = format!("conv-{}-{idx}", base_ts + idx as u128);
            let title: String = title_src.chars().take(38).collect();
            let init_model = self.launch_models.get(&kind).cloned();
            let conv = Conversation {
                id: conv_id.clone(),
                host_id: host_id.clone(),
                host_name: host_name.clone(),
                kind,
                cwd: cwd.clone(),
                title,
                worktree_branch: String::new(),
                role: ConvRole::Standalone,
                model_override: init_model.clone(),
                permission: init_perm,
                session_id: None,
                history_path: None,
                run_dir: None,
                remote_pid: None,
                input_holder_pid: None,
                status: ConvStatus::Starting,
                loading_history: false,
                items: vec![ChatItem::User { text: display_user_text.clone() }],
                expanded_groups: HashSet::new(),
                expanded_items: HashSet::new(),
                step_card_overrides: HashMap::new(),
                usage: ContextUsage::default(),
                live_telemetry: None,
                loading_telemetry: false,
                selected_quota_group: None,
                turn_started_at: Some(now_unix_secs()),
                last_turn_secs: None,
                attachments: Vec::new(),
                draft: String::new(),
                diff_text: String::new(),
                worktrees: Vec::new(),
                last_error: String::new(),
                pending_followups: Vec::new(),
                history_epoch: 0,
                live_write_seq: 1,
                user_stopped_at: None,
            };
            self.conversations.insert(0, conv);
            spawned_ids.push(conv_id.clone());

            if let Some(handle) = self.handle.clone() {
                runtime::start_turn_with_attachments(
                    handle,
                    conv_id,
                    host_id.clone(),
                    kind,
                    cwd.clone(),
                    prompt_with_mem.clone(),
                    attachments.clone(),
                    None,
                    isolate,
                    init_model,
                    init_perm,
                );
            }
        }

        self.launch_prompt = TextEdit::new("");
        self.fleet_selected_convs = spawned_ids.clone();
        self.open_conversations_as_parallel_grid(spawned_ids);
    }

    /// 打开一条历史会话（若已打开则直接聚焦，否则创建会话并异步加载历史消息，支持后续 `--resume` 续聊）。
    pub fn open_history_session(&mut self, host_name: &str, sess: &HistorySession, in_right_split: bool) {
        self.open_history_with_mode(
            host_name,
            sess,
            if in_right_split { Some(SplitAxis::Horizontal) } else { None },
        );
    }

    pub fn toggle_chat_group(&mut self, conv_id: &str, group_start: usize) {
        if let Some(conv) = self.conversations.iter_mut().find(|c| c.id == conv_id) {
            conv.toggle_group_expanded(group_start);
        }
    }

    pub fn toggle_chat_item(&mut self, conv_id: &str, idx: usize) {
        if let Some(conv) = self.conversations.iter_mut().find(|c| c.id == conv_id) {
            conv.toggle_item_expanded(idx);
        }
    }

    pub fn toggle_step_card(&mut self, conv_id: &str, group_start: usize, currently_open: bool) {
        if let Some(conv) = self.conversations.iter_mut().find(|c| c.id == conv_id) {
            conv.toggle_step_card_expanded(group_start, currently_open);
        }
    }

    pub fn refresh_conversation_usage(&self, conv_id: &str, force: bool) {
        let Some(handle) = self.handle.clone() else { return };
        let Some(conv) = self.conversations.iter().find(|c| c.id == conv_id) else { return };
        if conv.loading_telemetry {
            return;
        }
        runtime::fetch_conversation_usage(
            handle,
            conv.id.clone(),
            conv.host_id.clone(),
            conv.kind,
            conv.session_id.clone(),
            force,
        );
    }

    pub fn toggle_context_popover(&mut self, conv_id: String) {
        if self.context_popover_conv_id.as_deref() == Some(conv_id.as_str()) {
            self.context_popover_conv_id = None;
        } else {
            self.context_popover_conv_id = Some(conv_id.clone());
            // 打开卡片时自动触发一次实时遥测/额度采集（若尚未拉取或超过 15s）
            let should_fetch = self
                .conversations
                .iter()
                .find(|c| c.id == conv_id)
                .map(|c| {
                    !c.loading_telemetry
                        && c.live_telemetry
                            .as_ref()
                            .map(|t| now_unix_secs().saturating_sub(t.updated_at_secs) >= 15)
                            .unwrap_or(true)
                })
                .unwrap_or(false);
            if should_fetch {
                self.refresh_conversation_usage(&conv_id, false);
            }
        }
    }

    pub fn select_quota_group(&mut self, conv_id: &str, group_id: String) {
        if let Some(conv) = self.conversations.iter_mut().find(|c| c.id == conv_id) {
            conv.selected_quota_group = Some(group_id);
        }
    }

    pub fn push_attachment(&mut self, target: &AttachTarget, att: Attachment) {
        match target {
            AttachTarget::Hub => self.hub_attachments.push(att),
            AttachTarget::Conversation(cid) => {
                if let Some(c) = self.conversations.iter_mut().find(|x| x.id == *cid) {
                    c.attachments.push(att);
                } else {
                    self.hub_attachments.push(att);
                }
            }
        }
    }

    pub fn replace_or_push_attachment(&mut self, target: &AttachTarget, replace_id: Option<&str>, att: Attachment) {
        if let Some(old_id) = replace_id {
            let list = match target {
                AttachTarget::Hub => Some(&mut self.hub_attachments),
                AttachTarget::Conversation(cid) => self
                    .conversations
                    .iter_mut()
                    .find(|x| x.id == *cid)
                    .map(|c| &mut c.attachments),
            };
            if let Some(vec) = list {
                if let Some(slot) = vec.iter_mut().find(|a| a.id == old_id) {
                    *slot = att;
                    return;
                }
            }
        }
        self.push_attachment(target, att);
    }

    pub fn remove_attachment(&mut self, target: &AttachTarget, att_id: &str) {
        match target {
            AttachTarget::Hub => self.hub_attachments.retain(|a| a.id != att_id),
            AttachTarget::Conversation(cid) => {
                if let Some(c) = self.conversations.iter_mut().find(|x| x.id == *cid) {
                    c.attachments.retain(|a| a.id != att_id);
                }
            }
        }
    }

    pub fn open_attachment_in_editor(&self, target: AttachTarget, att_id: String, path: String) {
        if let Some(h) = self.handle.clone() {
            runtime::open_image_in_editor(h, target, att_id, path);
        }
    }

    pub fn trigger_file_picker(&self, target: AttachTarget) {
        if let Some(h) = self.handle.clone() {
            runtime::pick_files_for_target(h, target);
        }
    }

    pub fn trigger_screenshot(&self, target: AttachTarget, hide_window: bool) {
        if let Some(h) = self.handle.clone() {
            runtime::capture_screen_for_editor(h, target, hide_window);
        }
    }

    pub fn trigger_paste_clipboard_image(&self, target: AttachTarget) {
        if let Some(h) = self.handle.clone() {
            runtime::paste_clipboard_image_for_target(h, target);
        }
    }

    pub fn commit_screenshot_editor(&mut self) {
        let Some(editor) = self.screenshot_editor.take() else { return };
        let target = editor.target.clone();
        let replace_id = editor.replace_att_id.clone();
        match editor.export_attachment() {
            Ok((att, png_bytes)) => {
                runtime::copy_png_to_clipboard(png_bytes);
                self.replace_or_push_attachment(&target, replace_id.as_deref(), att);
            }
            Err(e) => {
                if let AttachTarget::Conversation(cid) = &target {
                    if let Some(c) = self.conversations.iter_mut().find(|x| x.id == *cid) {
                        c.items.push(ChatItem::Notice { text: format!("导出截图失败：{e}") });
                    }
                }
            }
        }
    }

    pub fn send_pane_message(&mut self, pane_id: usize) {
        let Some(conv_id) = self.root_pane.conv_of_pane(pane_id).map(ToOwned::to_owned) else {
            self.launch_in_pane(pane_id);
            return;
        };
        let msg = self
            .root_pane
            .leaf_input_mut(pane_id)
            .map(|ed| ed.text.trim().to_string())
            .unwrap_or_default();
        let Some(handle) = self.handle.clone() else { return };
        self.unread_keys.remove(&format!("conv:{conv_id}"));
        let Some(conv) = self.conversations.iter_mut().find(|c| c.id == conv_id) else {
            return;
        };
        conv.user_stopped_at = None;
        let has_remote_attachments = conv.host_id != "local" && !conv.attachments.is_empty();
        let is_freehand_busy = conv.kind == AgentKind::Freehand && conv.status.is_active();
        let can_mid_turn = conv.status.is_active()
            && conv.kind.accepts_mid_turn_input()
            && conv.run_dir.is_some()
            && conv.remote_pid.is_some();
        // 远端会话运行中无法走 SCP 附件上传通道：先保留附件与草稿，待回合结束再发，防止附件静默丢失。
        if has_remote_attachments && (is_freehand_busy || can_mid_turn) {
            conv.items.push(ChatItem::Notice {
                text: "远端会话运行中暂不支持中途上传附件，已保留附件与草稿，请待本回合结束后发送".into(),
            });
            return;
        }
        let attachments = std::mem::take(&mut conv.attachments);
        if msg.is_empty() && attachments.is_empty() {
            return;
        }

        if let Some(ed) = self.root_pane.leaf_input_mut(pane_id) {
            *ed = TextEdit::new("");
        }
        let display_user_text = runtime::compose_prompt_with_paths(&msg, &attachments, None);
        if conv.title.is_empty() {
            let src = if msg.is_empty() {
                attachments.first().map(|a| a.name.as_str()).unwrap_or("附件会话")
            } else {
                msg.as_str()
            };
            conv.title = src.chars().take(38).collect();
        }
        conv.push_user_optimistic(display_user_text.clone());

        // Freehand headless `-p` 在整段自主运行期间独占 session.lock：运行中再起第二个进程会立刻
        // SessionBusy 报错并把界面顶成异常。这里先排队，等当前回合退出后自动接续发送。
        if is_freehand_busy {
            conv.pending_followups.push(display_user_text.clone());
            conv.items.push(ChatItem::Notice {
                text: "Freehand 正在运行，消息已排队，本回合结束后自动发送".into(),
            });
            return;
        }

        // Claude 的流式输入进程在回合结束后仍持有 FIFO（等待下一条 user 消息）：
        // 空闲且无远程待上传附件时直接复用同一进程续写，避免多进程争写；有远程附件时落入上传通道。
        let reuse_claude_fifo = !can_mid_turn
            && !has_remote_attachments
            && conv.status == ConvStatus::Done
            && conv.kind == AgentKind::Claude
            && conv.run_dir.is_some()
            && conv.remote_pid.is_some()
            && conv.input_holder_pid.is_some();

        if can_mid_turn || reuse_claude_fifo {
            if reuse_claude_fifo {
                conv.status = ConvStatus::Starting;
                conv.turn_started_at = Some(now_unix_secs());
                conv.last_error.clear();
            }
            let host_id = conv.host_id.clone();
            let kind = conv.kind;
            let rdir = conv.run_dir.clone().unwrap();
            let pid = conv.remote_pid.unwrap();
            runtime::inject_mid_turn(handle, conv_id, host_id, kind, rdir, pid, display_user_text);
        } else {
            conv.status = ConvStatus::Starting;
            conv.turn_started_at = Some(now_unix_secs());
            let host_id = conv.host_id.clone();
            let kind = conv.kind;
            let cwd = conv.cwd.clone();
            let sid = conv.session_id.clone();
            let model_ov = conv.model_override.clone();
            let perm = conv.permission;
            let is_first_turn = sid.is_none();
            let is_commander_oid = match &conv.role {
                ConvRole::Commander { orch_id } => Some(orch_id.clone()),
                _ => None,
            };
            let eff_msg = if is_first_turn {
                self.prepend_project_ledger(&cwd, &msg)
            } else {
                msg
            };
            if let Some(oid) = is_commander_oid {
                let full_prompt = runtime::compose_prompt_with_paths(&eff_msg, &attachments, None);
                runtime::start_commander_turn(handle, conv_id, host_id, kind, cwd, full_prompt, sid, oid, model_ov, perm);
            } else {
                runtime::start_turn_with_attachments(
                    handle,
                    conv_id,
                    host_id,
                    kind,
                    cwd,
                    eff_msg,
                    attachments,
                    sid,
                    false,
                    model_ov,
                    perm,
                );
            }
        }
    }

    /// Freehand 运行中排队的插话：当前回合结束后自动接续发送下一条。
    pub fn dispatch_pending_followup(&mut self, conv_id: &str) {
        let Some(conv) = self.conversations.iter_mut().find(|c| c.id == conv_id) else { return };
        if conv.pending_followups.is_empty() || conv.status.is_active() {
            return;
        }
        let msg = conv.pending_followups.remove(0);
        conv.status = ConvStatus::Starting;
        conv.turn_started_at = Some(now_unix_secs());
        let host_id = conv.host_id.clone();
        let kind = conv.kind;
        let cwd = conv.cwd.clone();
        let sid = conv.session_id.clone();
        let model_ov = conv.model_override.clone();
        let perm = conv.permission;
        let conv_id = conv.id.clone();
        if let Some(handle) = self.handle.clone() {
            runtime::start_turn_with_attachments(
                handle,
                conv_id,
                host_id,
                kind,
                cwd,
                msg,
                Vec::new(),
                sid,
                false,
                model_ov,
                perm,
            );
        }
    }
}

fn app_setup(st: &mut State, waker: rune::Waker) {
    st.image_cache = Some(std::sync::Arc::new(rune::ImageCache::new(waker.clone())));
    st.waker = Some(waker);
}

fn app_poll(st: &mut State, _t: f64, tx: &mut rune::Tx) -> bool {
    preview::poll(st, tx)
}

/// 独立无头后台模式（`conch-rune --headless` / `conch-rune daemon`）：
/// 无需 Wayland/X11/GPU，常驻监听 `~/.conch/rune-ctl-headless.sock`（并自动兜底 `~/.conch/rune-ctl.sock`），
/// 供手机端 Conch 或远端代理 24×7 随时发起总控编排、多代理讨论室与元数据同步。
fn run_headless_daemon() -> i32 {
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Box<dyn FnOnce(&mut State) + Send + 'static>>();
    let handle = StateHandle::Headless(tx);
    let mut state = State::new(Some(handle.clone()));

    let sock = ctl::start_control_server_ex(handle.clone(), true);
    state.probe_all_hosts();
    eprintln!("[conch-rune headless] 控制面已启动：{}", sock.display());

    runtime::runtime().block_on(async move {
        while let Some(job) = rx.recv().await {
            job(&mut state);
        }
    });
    0
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Some(first) = args.first().map(String::as_str) {
        match first {
            "ctl" => std::process::exit(ctl::run_ctl_cli(&args[1..])),
            "mcp" => std::process::exit(ctl::run_mcp_bridge()),
            "--headless" | "headless" | "daemon" => std::process::exit(run_headless_daemon()),
            _ => {}
        }
    }

    let demo_screen = demo::parse_demo_args(&args);
    let cli_lang = i18n::parse_lang_arg(&args);
    if let Some(l) = cli_lang {
        i18n::set_lang(l);
    } else if !cfg!(test) {
        let prefs = state_nav::load_ui_prefs();
        i18n::set_lang(prefs.lang.unwrap_or_else(i18n::detect_system_lang));
    }

    let mut spec = AppSpec::new(
        "Conch · Native",
        (1320.0, 860.0),
        || unreachable!(),
        view::view,
    );
    spec.setup = Some(app_setup);
    spec.poll = Some(app_poll);
    let app = App::new(spec);
    let gui_handle = app.handle();
    let handle = StateHandle::Gui(gui_handle.clone());
    let ready_handle = handle.clone();
    let ctl_handle = handle.clone();
    let desktop_bridge = desktop::init(gui_handle);
    let init_desktop = desktop_bridge.clone();
    let is_demo = demo_screen.is_some();

    app.init(move || {
        let mut st = State::new(Some(handle.clone()));
        st.desktop = Some(init_desktop.clone());
        if let Some(screen) = demo_screen {
            demo::populate_demo_state(&mut st, screen);
        }
        st
    })
    .on_popup_menu(|st: &mut State, req: PopupMenuRequest, _tx: &mut Tx| {
        st.open_popup = Some(req);
        st.open_submenu_idx = None;
    })
    .on_close_request(|s, _tx| {
        if !s.force_quit && s.desktop.as_ref().is_some_and(|d| d.has_tray()) {
            if let Some(h) = &s.handle {
                h.hide();
            }
            CloseResponse::Defer
        } else {
            CloseResponse::Close
        }
    })
    .on_ready(move |_| {
        let _sock = if is_demo {
            None
        } else {
            Some(ctl::start_control_server(ctl_handle.clone()))
        };
        ready_handle.update(move |s, tx| {
            let (sans, mono) = s.font_style.families();
            tx.set_font_families(sans, mono);
            if !is_demo {
                s.probe_all_hosts();
            }
            tx.instant();
        });
    })
    // 窗口级按键捕获：不依赖焦点（全屏预览的 Esc/缩放等快捷键在点击空白失焦后也要生效）
    .on_key_capture(view::on_key_preview)
    .run();
    // GUI 退出时若独立无头守护存活，自动将 rune-ctl.sock 软链恢复指回无头守护
    if !is_demo {
        ctl::restore_headless_symlink_if_alive();
    }
}

#[cfg(test)]
mod nav_tests {
    use super::*;
    use crate::room::RoomStatus;

    fn dummy_conv(id: &str) -> Conversation {
        Conversation {
            id: id.into(),
            host_id: "local".into(),
            host_name: "本机".into(),
            kind: AgentKind::Claude,
            cwd: "~".into(),
            title: id.into(),
            worktree_branch: String::new(),
            role: ConvRole::Standalone,
            model_override: None,
            permission: PermissionPolicy::Auto,
            session_id: None,
            history_path: None,
            run_dir: None,
            remote_pid: None,
            input_holder_pid: None,
            status: ConvStatus::Idle,
            loading_history: false,
            items: Vec::new(),
            expanded_groups: HashSet::new(),
            expanded_items: HashSet::new(),
            step_card_overrides: HashMap::new(),
            usage: ContextUsage::default(),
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
        }
    }

    #[test]
    fn back_and_forward_between_fleet_and_conversations() {
        let mut st = State::new(None);
        st.conversations.push(dummy_conv("c1"));
        st.conversations.push(dummy_conv("c2"));

        assert_eq!(st.layout, WorkspaceLayout::Fleet);
        assert!(!st.can_go_back());
        assert!(!st.can_go_forward());

        // 从舰队总览进入会话 c1
        st.open_conversation_with_mode("c1".into(), None);
        assert_eq!(st.layout, WorkspaceLayout::Workspace);
        assert_eq!(st.active_conv_id().as_deref(), Some("c1"));
        assert!(st.can_go_back());
        assert!(!st.can_go_forward());

        // 切到会话 c2
        st.open_conversation_with_mode("c2".into(), None);
        assert_eq!(st.active_conv_id().as_deref(), Some("c2"));

        // 后退回 c1
        assert!(st.go_back());
        assert_eq!(st.layout, WorkspaceLayout::Workspace);
        assert_eq!(st.active_conv_id().as_deref(), Some("c1"));
        assert!(st.can_go_forward());

        // 再后退回舰队总览
        assert!(st.go_back());
        assert_eq!(st.layout, WorkspaceLayout::Fleet);
        assert!(!st.can_go_back());
        assert!(st.can_go_forward());

        // 前进回 c1
        assert!(st.go_forward());
        assert_eq!(st.layout, WorkspaceLayout::Workspace);
        assert_eq!(st.active_conv_id().as_deref(), Some("c1"));

        // 从中间位置发起新导航会清空前进栈
        st.toggle_selected_host("local".into());
        assert!(!st.can_go_forward());
        assert!(st.go_back());
        assert_eq!(st.selected_host, None);
    }

    #[test]
    fn humanize_tool_step_is_natural_language() {
        use crate::model::humanize_tool_step;
        // 有 description 的 Bash 直接用模型的自然语言描述
        assert_eq!(
            humanize_tool_step(
                "Bash",
                r#"{"command":"cat /proc/1349/cgroup","description":"查看显存看门人所属服务"}"#
            ),
            "查看显存看门人所属服务"
        );
        // 无 description 的过程类工具不直出原始 JSON
        assert_eq!(
            humanize_tool_step("Edit", r#"{"file_path":"/a/b/gpu_yield.py","old_string":"x","new_string":"y"}"#),
            "编辑 gpu_yield.py"
        );
        assert_eq!(humanize_tool_step("Read", r#"{"file_path":"/a/b/chat.rs"}"#), "读取 chat.rs");
        assert_eq!(humanize_tool_step("Grep", r#"{"pattern":"foo","path":"/a/src"}"#), "在 src 中搜索「foo」");
        assert_eq!(humanize_tool_step("Bash", r#"{"command":"echo hi"}"#), "执行 echo hi");
        assert_eq!(humanize_tool_step("mcp__srv__ctx_execute", r#"{}"#), "ctx_execute");
    }

    #[test]
    fn conch_combined_usage_snapshot_parses_tps() {
        let raw = r#"{"source":"conch-combined","kind":"claude","omarchy":null,"telemetry":{"usedTokens":1000,"maxTokens":200000,"model":"x","inputTokens":100,"cachedTokens":50,"uncachedTokens":50,"outputTokens":10,"hitRate":0.5,"turns":2,"tps":58.1,"latestTps":72.2,"ttftSeconds":6.4}}"#;
        let snap = runtime::parse_usage_snapshot_json(raw, AgentKind::Claude).unwrap();
        assert_eq!(snap.tps, Some(58.1));
        assert_eq!(snap.latest_tps, Some(72.2));
        assert_eq!(snap.ttft_seconds, Some(6.4));
        assert_eq!(snap.used_tokens, 1000);
    }

    #[test]
    fn ppm_decode_and_steps_extraction_work() {
        let ppm = b"P6\n2 1\n255\n\xff\x00\x00\x00\xff\x00";
        let (w, h, rgba) = runtime::decode_ppm_rgba(ppm).unwrap();
        assert_eq!((w, h), (2, 1));
        assert_eq!(rgba, vec![255, 0, 0, 255, 0, 255, 0, 255]);

        let items = vec![
            ChatItem::Tool {
                id: "t1".into(),
                name: "update_steps".into(),
                input: r#"{"steps":[{"title":"第一步","status":"done"},{"title":"第二步","status":"in_progress"}]}"#.into(),
                result: Some("OK".into()),
                is_error: false,
            },
        ];
        let steps = crate::model::extract_plan_steps_from_group(&items).unwrap();
        assert_eq!(steps.len(), 2);
        assert_eq!(steps[0].status, crate::model::StepStatus::Done);
        assert_eq!(steps[1].status, crate::model::StepStatus::InProgress);

        // 普通工具不伪造规划步骤卡片，且能提炼自然语言摘要
        let plain_tools = vec![
            ChatItem::Tool {
                id: "t2".into(),
                name: "run_command".into(),
                input: r#"{"toolSummary":"运行单元测试并编译 Release"}"#.into(),
                result: Some("ok".into()),
                is_error: false,
            },
            ChatItem::Tool {
                id: "t3".into(),
                name: "read_file".into(),
                input: r#"{"Path":"/tmp/demo.rs"}"#.into(),
                result: Some("ok".into()),
                is_error: false,
            },
        ];
        assert!(crate::model::extract_plan_steps_from_group(&plain_tools).is_none());
        let nat = crate::model::summarize_activity_natural(&plain_tools, false);
        assert_eq!(nat, "运行单元测试并编译 Release");

        let prism_json = r#"{"source":"obsidian-prism","tierLabel":"Ultra","todayTotalTokens":123456,"groups":[{"id":"gemini","name":"Gemini","windows":{"5h":{"remaining":0.72,"resetAt":"2026-12-22T12:00:00Z"}}}],"speed":{"model":"Gemini 4 Neon","turns":3,"tps":64.5,"cache":{"hitRate":0.88,"inputTokens":90000,"cachedTokens":79200,"uncachedTokens":10800,"outputTokens":4200},"context":{"usedTokens":85000,"maxTokens":512000}}}"#;
        let snap = runtime::parse_usage_snapshot_json(prism_json, AgentKind::Agy).unwrap();
        assert_eq!(snap.used_tokens, 85000);
        assert_eq!(snap.max_tokens, 512000);
        assert_eq!(snap.groups.len(), 1);
        assert_eq!(snap.segments.len(), 3);
    }

    #[test]
    fn fleet_card_toggle_selection_and_parallel_grid_open() {
        let mut st = State::new(None);
        st.conversations.push(dummy_conv("c1"));
        st.conversations.push(dummy_conv("c2"));
        st.conversations.push(dummy_conv("c3"));
        st.conversations.push(dummy_conv("c4"));

        // 点击选中高亮，保持顺序；再次点击被放弃
        st.toggle_fleet_selection("c2".into());
        st.toggle_fleet_selection("c4".into());
        st.toggle_fleet_selection("c1".into());
        assert_eq!(st.fleet_selection_order("c2"), Some(1));
        assert_eq!(st.fleet_selection_order("c4"), Some(2));
        assert_eq!(st.fleet_selection_order("c1"), Some(3));

        st.toggle_fleet_selection("c4".into());
        assert_eq!(st.fleet_selection_order("c4"), None);
        assert_eq!(st.fleet_selection_order("c1"), Some(2));

        // 再选 c3，共 3 张自动排布为 3 窗格并行显示并支持后退回舰队总览
        st.toggle_fleet_selection("c3".into());
        st.open_fleet_selection_as_panes();
        assert_eq!(st.layout, WorkspaceLayout::Workspace);
        assert_eq!(st.root_pane.leaf_count(), 3);
        assert!(st.root_pane.find_pane_with_conv("c2").is_some());
        assert!(st.root_pane.find_pane_with_conv("c1").is_some());
        assert!(st.root_pane.find_pane_with_conv("c3").is_some());
        assert!(st.go_back());
        assert_eq!(st.layout, WorkspaceLayout::Fleet);
    }

    #[test]
    fn commander_orchestration_worker_spawn_and_report_queue_work() {
        let mut st = State::new(None);
        let cmd_id = st
            .launch_commander_session("local".into(), AgentKind::Agy, "/tmp/demo".into(), "重构网络层".into())
            .expect("commander created");
        assert_eq!(st.orchestrations.len(), 1);
        let oid = st.orchestrations[0].id.clone();

        // 模拟跨主机派发两个隔离 Worker（local Claude + OCI Codex）
        let w1 = st
            .spawn_orchestrated_worker(
                Some(&oid),
                Some("local".into()),
                AgentKind::Claude,
                Some("/tmp/demo".into()),
                "后端接口".into(),
                "实现核心 API".into(),
                true,
                Some("cargo test".into()),
            )
            .expect("spawn w1");
        let w2 = st
            .spawn_orchestrated_worker(
                Some(&oid),
                Some("OCI".into()),
                AgentKind::Codex,
                Some("/srv/app".into()),
                "单测审计".into(),
                "补齐边界测试".into(),
                true,
                None,
            )
            .expect("spawn w2");

        let w1_id = w1["worker_id"].as_str().unwrap().to_string();
        let w2_id = w2["worker_id"].as_str().unwrap().to_string();
        assert_eq!(st.root_pane.leaf_count(), 3);
        assert!(st.root_pane.find_pane_with_conv(&cmd_id).is_some());
        assert!(st.root_pane.find_pane_with_conv(&w1_id).is_some());
        assert!(st.root_pane.find_pane_with_conv(&w2_id).is_some());

        // 总控处于 Starting/Running 时，Worker 战报先入队防撞车；总控空闲后自动出队唤醒
        st.deliver_worker_report_to_commander(&oid, &cmd_id, "战报 #1".into());
        assert_eq!(st.orchestrations[0].pending_reports.len(), 1);
        st.conversations.iter_mut().find(|c| c.id == cmd_id).unwrap().status = ConvStatus::Done;
        st.flush_pending_commander_reports(&oid);
        assert!(st.orchestrations[0].pending_reports.is_empty());
        assert!(st.conversations.iter().find(|c| c.id == cmd_id).unwrap().items.iter().any(|it| matches!(it, ChatItem::User { text } if text.contains("战报 #1"))));

        // 自由画布整理排布覆盖全部 3 个窗口且无负坐标
        st.arrange_floating_grid(1200.0, 800.0);
        assert_eq!(st.floating_windows.len(), 3);
        for fw in st.floating_windows.values() {
            assert!(fw.x >= 0.0 && fw.y >= 0.0 && fw.w >= 260.0 && fw.h >= 220.0);
        }
    }

    #[test]
    fn discussion_room_lifecycle_and_commander_handoff_work() {
        let mut st = State::new(None);
        st.room_draft.topic = TextEdit::new("评审跨主机同步策略");
        st.room_draft.cwd = TextEdit::new("/tmp/demo");
        let rid = st.launch_discussion_room().expect("room created");
        assert_eq!(st.layout, WorkspaceLayout::Room);
        assert_eq!(st.rooms.len(), 1);
        assert_eq!(st.rooms[0].participants.len(), 3);

        // 用户插话 @Codex 自动加入优先队列
        st.rooms[0].input = TextEdit::new("@Codex 你觉得有什么风险？");
        st.send_room_user_message(&rid);
        assert!(st.rooms[0].priority_queue.iter().any(|pid| pid.contains("codex")));

        // 一键转交指挥官执行，自动切入总控工作区
        st.handoff_room_to_commander(&rid);
        assert_eq!(st.layout, WorkspaceLayout::Workspace);
        assert_eq!(st.orchestrations.len(), 1);
        assert_eq!(st.rooms[0].status, RoomStatus::Finished);
    }

    #[test]
    fn model_menu_items_have_valid_non_empty_ids_and_switch_cleanly() {
        for kind in AgentKind::ALL {
            let mut seen = HashSet::new();
            for (id, label) in kind.model_choices() {
                assert!(!id.is_empty(), "{kind:?} model id must be non-empty for PopupMenu::validate");
                assert!(!label.is_empty());
                assert!(seen.insert(*id), "duplicate model id {id} in {kind:?}");
            }
        }
        let mut st = State::new(None);
        st.conversations.push(dummy_conv("m1"));
        st.set_conversation_model("m1", "opus");
        assert_eq!(st.conversations[0].model_override.as_deref(), Some("opus"));
        st.set_conversation_model("m1", AgentKind::DEFAULT_MODEL_ID);
        assert_eq!(st.conversations[0].model_override, None);

        // Windows GBK PowerShell 报错清洗为可读单行，绝不输出乱码或换行
        let gbk_err = b"/bin/sh : \xce\xde\xb7\xa8\xbd\xab\xa1\xb0/bin/sh\xa1\xb1 cmdlet\r\n+ /bin/sh -c";
        let msg = runtime::sanitize_ssh_error(gbk_err, Some(1));
        assert_eq!(msg, "Windows 主机（非 POSIX Shell）");
        assert!(!msg.contains('\n') && !msg.contains('\u{FFFD}'));
        assert_eq!(
            runtime::sanitize_ssh_error(b"ssh: connect to host 1.2.3.4 port 22: No route to host\n", Some(255)),
            "主机不可达 (No route to host)"
        );
    }

    #[test]
    fn history_reconcile_guards_live_writes_and_dedups_echo() {
        let mut conv = dummy_conv("r1");
        conv.loading_history = true;
        conv.history_epoch = 2;

        // 1. 过时 epoch 的旧快照必须被丢弃
        let stale_applied = conv.reconcile_history_snapshot(1, 0, vec![ChatItem::User { text: "旧".into() }]);
        assert!(!stale_applied);
        assert!(conv.items.is_empty());

        // 2. 加载期间用户发出了新追问 + 收到服务端回显（去重不重复画气泡）
        let req_live_seq = conv.live_write_seq;
        conv.push_user_optimistic("追问一下".into());
        conv.push_user_echo_dedup("  追问一下  ".into());
        assert_eq!(conv.items.len(), 1);
        conv.append_assistant_delta("正在处理…");

        // 3. 历史快照晚到：绝不覆盖丢失刚发出的追问与流式回复
        let applied = conv.reconcile_history_snapshot(
            2,
            req_live_seq,
            vec![
                ChatItem::User { text: "早期问题".into() },
                ChatItem::Assistant { text: "早期答复".into() },
            ],
        );
        assert!(applied);
        assert!(!conv.loading_history);
        assert_eq!(conv.items.len(), 4);
        assert!(matches!(&conv.items[0], ChatItem::User { text } if text == "早期问题"));
        assert!(matches!(&conv.items[2], ChatItem::User { text } if text == "追问一下"));
        assert!(matches!(&conv.items[3], ChatItem::Assistant { text } if text == "正在处理…"));
    }

    #[test]
    fn decision_card_options_parse_and_resolve_cleanly() {
        let mut st = State::new(None);
        let mut conv = dummy_conv("d1");
        conv.status = ConvStatus::WaitingDecision;
        conv.items.push(ChatItem::Decision {
            id: "req-1".into(),
            title: "请求执行 Bash".into(),
            detail: "cargo test".into(),
            options: DecisionOption::default_approve_deny(),
            raw_context: r#"{"tool_name":"Bash","input":{"command":"cargo test"}}"#.into(),
            resolved: false,
            chosen_label: None,
        });
        st.conversations.push(conv);
        st.unread_keys.insert("conv:d1".into());

        st.answer_decision("d1", "req-1", DecisionOption::approve("允许执行"));
        let c = &st.conversations[0];
        assert_eq!(c.status, ConvStatus::Running);
        assert!(!st.unread_keys.contains("conv:d1"));
        assert!(matches!(
            c.items.last(),
            Some(ChatItem::Decision { resolved: true, chosen_label: Some(lbl), .. }) if lbl == "允许执行"
        ));
        // 已解决的决策卡在舰队摘要里不再报“待确认”
        assert!(!c.latest_summary().contains("待确认"));

        // 核对与手机端 Conch 100% 一致的审批/问答回包协议（Claude updatedInput、Codex accept/decline、Agy optionId）
        let claude_allow: serde_json::Value = serde_json::from_str(&runtime::build_decision_reply_payload(
            AgentKind::Claude,
            "req-1",
            r#"{"tool_name":"Bash","input":{"command":"ls"}}"#,
            &DecisionOption::approve("允许执行"),
        ))
        .unwrap();
        assert_eq!(claude_allow.pointer("/response/response/behavior").and_then(|v| v.as_str()), Some("allow"));
        assert_eq!(
            claude_allow.pointer("/response/response/updatedInput/command").and_then(|v| v.as_str()),
            Some("ls")
        );

        let claude_q: serde_json::Value = serde_json::from_str(&runtime::build_decision_reply_payload(
            AgentKind::Claude,
            "req-q",
            r#"{"tool_name":"AskUserQuestion","question":"用哪个方案？","input":{"questions":[{"question":"用哪个方案？"}]}}"#,
            &DecisionOption::choice("方案A", "方案A"),
        ))
        .unwrap();
        assert_eq!(
            claude_q.pointer("/response/response/updatedInput/answers/用哪个方案？").and_then(|v| v.as_str()),
            Some("方案A")
        );

        let codex_accept: serde_json::Value = serde_json::from_str(&runtime::build_decision_reply_payload(
            AgentKind::Codex,
            "7",
            r#"{"method":"item/commandExecution/requestApproval"}"#,
            &DecisionOption::approve("允许"),
        ))
        .unwrap();
        assert_eq!(codex_accept.pointer("/result/decision").and_then(|v| v.as_str()), Some("accept"));

        let agy_reject: serde_json::Value = serde_json::from_str(&runtime::build_decision_reply_payload(
            AgentKind::Agy,
            "9",
            r#"{"options":[{"optionId":"opt_allow","kind":"allow_once"},{"optionId":"opt_reject","kind":"reject_once"}]}"#,
            &DecisionOption::deny("拒绝"),
        ))
        .unwrap();
        assert_eq!(
            agy_reject.pointer("/result/outcome/optionId").and_then(|v| v.as_str()),
            Some("opt_reject")
        );
    }
}
