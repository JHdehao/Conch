#![forbid(unsafe_code)]

mod ctl;
mod desktop;
mod memory;
mod model;
mod pane;
mod parsers;
mod preview;
mod room;
mod runtime;
mod scripts;
mod theme;
mod ui;
mod view;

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

use crate::memory::{DecisionLedger, SavedPresetMember, TeamPreset};
use crate::model::{
    ActiveRun, AgentKind, Attachment, ChatItem, ContextUsage, ConvRole, ConvStatus, Conversation, DecisionOption,
    FloatingWindow, HistorySession, HostInfo, Orchestration, PermissionPolicy, now_unix_secs,
};
use crate::pane::{PaneNode, PaneSnapshot, SplitAxis};
use crate::room::{
    DiscussionRoom, ParticipantStatus, RoomDraft, RoomMessage, RoomParticipant, RoomStatus,
};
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
    pub next_z_order: u64,
    pub maximized_pane_id: Option<usize>,
    pub root_pane: PaneNode,
    pub focused_pane_id: usize,
    pub next_pane_id: usize,
    pub nav_back: Vec<NavSnapshot>,
    pub nav_forward: Vec<NavSnapshot>,
    in_nav_recording: bool,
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
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
struct UiPrefs {
    #[serde(default)]
    theme_mode: ThemeMode,
    #[serde(default)]
    font_size: FontSizePreset,
    #[serde(default)]
    font_style: FontStylePreset,
    #[serde(default = "default_true")]
    sidebar_open: bool,
    #[serde(default = "default_sidebar_w")]
    sidebar_width: f32,
    #[serde(default)]
    pinned_keys: HashSet<String>,
    #[serde(default)]
    archived_keys: HashSet<String>,
    #[serde(default)]
    hidden_history_keys: HashSet<String>,
    #[serde(default)]
    custom_titles: HashMap<String, String>,
    #[serde(default)]
    host_last_cwd: HashMap<String, String>,
}

fn default_true() -> bool {
    true
}

fn default_sidebar_w() -> f32 {
    264.0
}

impl Default for UiPrefs {
    fn default() -> Self {
        Self {
            theme_mode: ThemeMode::Frosted,
            font_size: FontSizePreset::Comfortable,
            font_style: FontStylePreset::Modern,
            sidebar_open: true,
            sidebar_width: default_sidebar_w(),
            pinned_keys: HashSet::new(),
            archived_keys: HashSet::new(),
            hidden_history_keys: HashSet::new(),
            custom_titles: HashMap::new(),
            host_last_cwd: HashMap::new(),
        }
    }
}

fn ui_prefs_path() -> Option<std::path::PathBuf> {
    Some(runtime::home_dir().join(".config/conch-rune/ui_state.json"))
}

fn load_ui_prefs() -> UiPrefs {
    if cfg!(test) {
        return UiPrefs::default();
    }
    let Some(path) = ui_prefs_path() else {
        return UiPrefs::default();
    };
    let Ok(raw) = std::fs::read_to_string(path) else {
        return UiPrefs::default();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

impl State {
    pub fn new(handle: Option<StateHandle>) -> Self {
        let hosts = runtime::discover_hosts();
        let mut launch_agents = HashSet::new();
        launch_agents.insert(AgentKind::Claude);
        let mut team_presets = memory::builtin_team_presets();
        team_presets.extend(memory::load_custom_presets());
        let prefs = load_ui_prefs();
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
        }
    }

    pub fn save_ui_prefs(&self) {
        if cfg!(test) {
            return;
        }
        let Some(path) = ui_prefs_path() else {
            return;
        };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let prefs = UiPrefs {
            theme_mode: self.theme_mode,
            font_size: self.font_size,
            font_style: self.font_style,
            sidebar_open: self.sidebar_open,
            sidebar_width: self.sidebar_width.clamp(210.0, 500.0),
            pinned_keys: self.pinned_keys.clone(),
            archived_keys: self.archived_keys.clone(),
            hidden_history_keys: self.hidden_history_keys.clone(),
            custom_titles: self.custom_titles.clone(),
            host_last_cwd: self.host_last_cwd.clone(),
        };
        if let Ok(json) = serde_json::to_string_pretty(&prefs) {
            let tmp = path.with_extension("json.tmp");
            if std::fs::write(&tmp, json).is_ok() {
                let _ = std::fs::rename(tmp, path);
            }
        }
    }

    pub fn set_font_size(&mut self, preset: FontSizePreset) {
        self.font_size = preset;
        theme::set_font_scale(preset.scale());
        self.save_ui_prefs();
    }

    pub fn step_font_size(&mut self, delta: i32) {
        let next = self.font_size.step(delta);
        self.set_font_size(next);
    }

    pub fn set_font_style(&mut self, preset: FontStylePreset, tx: &mut Tx) {
        self.font_style = preset;
        let (sans, mono) = preset.families();
        tx.set_font_families(sans, mono);
        self.save_ui_prefs();
    }

    pub fn alloc_pane_id(&mut self) -> usize {
        let id = self.next_pane_id;
        self.next_pane_id += 1;
        id
    }

    pub fn nav_snapshot(&self) -> NavSnapshot {
        NavSnapshot {
            layout: self.layout,
            selected_host: self.selected_host.clone(),
            root_pane: self.root_pane.snapshot(),
            focused_pane_id: self.focused_pane_id,
        }
    }

    pub fn can_go_back(&self) -> bool {
        !self.nav_back.is_empty()
    }

    pub fn can_go_forward(&self) -> bool {
        !self.nav_forward.is_empty()
    }

    /// 执行一次会产生界面跳转的状态变更，自动记录到后退栈并清空前进栈（支持嵌套调用防重入）。
    pub fn navigate_with(&mut self, f: impl FnOnce(&mut Self)) {
        if self.in_nav_recording {
            f(self);
            return;
        }
        let before = self.nav_snapshot();
        self.in_nav_recording = true;
        f(self);
        self.in_nav_recording = false;
        let after = self.nav_snapshot();
        if before != after {
            if self.nav_back.last() != Some(&before) {
                self.nav_back.push(before);
                if self.nav_back.len() > MAX_NAV_HISTORY {
                    self.nav_back.remove(0);
                }
            }
            self.nav_forward.clear();
        }
    }

    fn apply_nav_snapshot(&mut self, snap: NavSnapshot) {
        let mut saved_inputs = HashMap::new();
        self.root_pane.collect_inputs(&mut saved_inputs);

        let mut next_root = PaneNode::from_snapshot(&snap.root_pane, &mut saved_inputs);
        let valid_ids: HashSet<String> = self.conversations.iter().map(|c| c.id.clone()).collect();
        next_root.prune_missing_convs(&|cid| valid_ids.contains(cid));

        self.layout = snap.layout;
        self.selected_host = snap.selected_host;
        self.root_pane = next_root;
        self.focused_pane_id = if self.root_pane.contains_pane(snap.focused_pane_id) {
            snap.focused_pane_id
        } else {
            self.root_pane.first_leaf_id()
        };
        if self.layout == WorkspaceLayout::Fleet {
            self.drawer = RightDrawer::None;
        }
    }

    pub fn go_back(&mut self) -> bool {
        let current = self.nav_snapshot();
        while let Some(target) = self.nav_back.pop() {
            if target != current {
                if self.nav_forward.last() != Some(&current) {
                    self.nav_forward.push(current);
                    if self.nav_forward.len() > MAX_NAV_HISTORY {
                        self.nav_forward.remove(0);
                    }
                }
                self.apply_nav_snapshot(target);
                return true;
            }
        }
        false
    }

    pub fn go_forward(&mut self) -> bool {
        let current = self.nav_snapshot();
        while let Some(target) = self.nav_forward.pop() {
            if target != current {
                if self.nav_back.last() != Some(&current) {
                    self.nav_back.push(current);
                    if self.nav_back.len() > MAX_NAV_HISTORY {
                        self.nav_back.remove(0);
                    }
                }
                self.apply_nav_snapshot(target);
                return true;
            }
        }
        false
    }

    pub fn navigate_to_fleet(&mut self, clear_host_filter: bool) {
        self.navigate_with(|st| {
            st.layout = WorkspaceLayout::Fleet;
            if clear_host_filter {
                st.selected_host = None;
            }
        });
    }

    pub fn set_layout(&mut self, layout: WorkspaceLayout) {
        self.navigate_with(|st| {
            st.layout = layout;
        });
    }

    pub fn toggle_selected_host(&mut self, host_id: String) {
        self.navigate_with(|st| {
            if st.selected_host.as_deref() == Some(host_id.as_str()) {
                st.selected_host = None;
            } else {
                st.selected_host = Some(host_id.clone());
                st.launch_host = host_id;
            }
        });
    }

    pub fn active_conv_id(&self) -> Option<String> {
        self.root_pane
            .conv_of_pane(self.focused_pane_id)
            .map(ToOwned::to_owned)
            .or_else(|| self.conversations.first().map(|c| c.id.clone()))
    }

    pub fn pane_input_mut(&mut self, pane_id: usize) -> &mut TextEdit {
        self.focused_pane_id = pane_id;
        if let Some(ed) = self.root_pane.leaf_input_mut(pane_id) {
            ed
        } else {
            &mut self.pane_input_fallback
        }
    }

    /// 划词自动复制：同步写入系统剪贴板与 Linux PRIMARY 选区（支持跨应用中键粘贴）。
    pub fn handle_selection_change(&mut self, selected: &str, tx: &mut Tx) {
        if selected.is_empty() {
            return;
        }
        if self.last_selection == selected {
            return;
        }
        self.last_selection = selected.to_string();
        tx.copy(selected.to_string());
        tx.offer_primary_selection(|s: &State| s.last_selection.clone());
    }

    /// 返回排序后的主机索引列表：本机优先 → 在线优先 → 按原序；并统计离线数量。
    pub fn sorted_hosts(&self) -> (Vec<&HostInfo>, Vec<&HostInfo>) {
        let mut online: Vec<&HostInfo> = self.hosts.iter().filter(|h| h.is_local || h.online || h.probing).collect();
        online.sort_by_key(|h| (!h.is_local, !h.online));
        let offline: Vec<&HostInfo> = self.hosts.iter().filter(|h| !h.is_local && !h.online && !h.probing).collect();
        (online, offline)
    }

    pub fn probe_all_hosts(&self) {
        let Some(handle) = self.handle.clone() else { return };
        for h in &self.hosts {
            runtime::probe_host(handle.clone(), h.id.clone());
        }
    }

    pub fn toggle_launch_agent(&mut self, kind: AgentKind) {
        if self.launch_agents.contains(&kind) {
            if self.launch_agents.len() > 1 {
                self.launch_agents.remove(&kind);
            }
        } else {
            self.launch_agents.insert(kind);
        }
    }

    pub fn open_conversation_with_mode(&mut self, conv_id: String, split_axis: Option<SplitAxis>) {
        let cid_for_usage = conv_id.clone();
        self.navigate_with(|st| {
            st.unread_keys.remove(&format!("conv:{conv_id}"));
            if let Some(axis) = split_axis {
                let cur_has_conv = st.root_pane.conv_of_pane(st.focused_pane_id).is_some();
                if st.layout == WorkspaceLayout::Fleet && !cur_has_conv {
                    st.root_pane.set_leaf_conv(st.focused_pane_id, Some(conv_id));
                } else {
                    let split_id = st.alloc_pane_id();
                    let leaf_id = st.alloc_pane_id();
                    let target = if st.root_pane.contains_pane(st.focused_pane_id) {
                        st.focused_pane_id
                    } else {
                        st.root_pane.first_leaf_id()
                    };
                    st.root_pane.split_leaf(target, axis, split_id, leaf_id, Some(conv_id));
                    st.focused_pane_id = leaf_id;
                }
                st.layout = WorkspaceLayout::Workspace;
            } else {
                if let Some(existing_pane) = st.root_pane.find_pane_with_conv(&conv_id) {
                    st.focused_pane_id = existing_pane;
                } else {
                    let target = if st.root_pane.contains_pane(st.focused_pane_id) {
                        st.focused_pane_id
                    } else {
                        st.root_pane.first_leaf_id()
                    };
                    st.root_pane.set_leaf_conv(target, Some(conv_id));
                    st.focused_pane_id = target;
                }
                st.layout = WorkspaceLayout::Workspace;
            }
        });
        let need_fetch = self
            .conversations
            .iter()
            .find(|c| c.id == cid_for_usage)
            .map(|c| c.live_telemetry.is_none() && !c.loading_telemetry && !c.loading_history)
            .unwrap_or(false);
        if need_fetch {
            self.refresh_conversation_usage(&cid_for_usage, false);
        }
    }

    pub fn open_conversation(&mut self, conv_id: String, in_right_split: bool) {
        self.open_conversation_with_mode(
            conv_id,
            if in_right_split { Some(SplitAxis::Horizontal) } else { None },
        );
    }

    pub fn default_cwd_for_host(&self, host_id: &str) -> String {
        if let Some(d) = self.host_last_cwd.get(host_id).filter(|s| !s.trim().is_empty()) {
            return d.clone();
        }
        if let Some(c) = self
            .conversations
            .iter()
            .find(|c| c.host_id == host_id && !c.cwd.trim().is_empty())
        {
            return c.cwd.clone();
        }
        if let Some(h) = self.hosts.iter().find(|h| h.id == host_id) {
            if let Some(s) = h.history_sessions.first().filter(|s| !s.cwd.trim().is_empty()) {
                return s.cwd.clone();
            }
        }
        "~".into()
    }

    pub fn remember_host_cwd(&mut self, host_id: &str, cwd: &str) {
        let trimmed = cwd.trim();
        if !trimmed.is_empty() {
            self.host_last_cwd.insert(host_id.to_string(), trimmed.to_string());
        }
    }

    /// 点击某台主机的代理标签：直接在该主机上一个工作目录创建一个就绪对话并进入会话页，跳过中间启动页。
    pub fn quick_new_session_for_host_agent(&mut self, host_id: &str, kind: AgentKind, tx: &mut Tx) {
        let cwd = self.default_cwd_for_host(host_id);
        self.launch_host = host_id.to_string();
        self.launch_agents.clear();
        self.launch_agents.insert(kind);
        self.launch_cwd = TextEdit::new(&cwd);

        let host_name = self
            .hosts
            .iter()
            .find(|h| h.id == host_id)
            .map(|h| h.display_name.clone())
            .unwrap_or_else(|| host_id.to_string());
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let conv_id = format!("conv-{ts}-q");
        let init_model = self.launch_models.get(&kind).cloned();
        let init_perm = self.launch_permission;
        let conv = Conversation {
            id: conv_id.clone(),
            host_id: host_id.to_string(),
            host_name,
            kind,
            cwd,
            title: String::new(),
            worktree_branch: String::new(),
            role: ConvRole::Standalone,
            model_override: init_model,
            permission: init_perm,
            session_id: None,
            history_path: None,
            run_dir: None,
            remote_pid: None,
            input_holder_pid: None,
            is_attached: false,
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
        };
        self.conversations.insert(0, conv);
        self.open_conversation_with_mode(conv_id, None);
        let pane_id = self.focused_pane_id;
        tx.focus(format!("chat-input-{pane_id}"), false);
    }

    pub fn open_new_session_in_focused(&mut self) {
        self.navigate_with(|st| {
            let target = if st.root_pane.contains_pane(st.focused_pane_id) {
                st.focused_pane_id
            } else {
                st.root_pane.first_leaf_id()
            };
            st.root_pane.set_leaf_conv(target, None);
            st.focused_pane_id = target;
            st.layout = WorkspaceLayout::Workspace;
        });
    }

    pub fn fork_session_in_focused(&mut self, host_id: &str, kind: AgentKind, cwd: &str, isolate_worktree: bool) {
        self.launch_host = host_id.to_string();
        self.launch_agents.clear();
        self.launch_agents.insert(kind);
        self.launch_cwd = TextEdit::new(cwd);
        self.launch_worktree = isolate_worktree;
        self.open_new_session_in_focused();
    }

    pub fn start_rename(&mut self, key: String, current_title: &str) {
        self.renaming_key = Some(key);
        self.rename_edit = TextEdit::new(current_title);
    }

    pub fn commit_rename(&mut self) {
        if let Some(key) = self.renaming_key.take() {
            let trimmed = self.rename_edit.text.trim().to_string();
            if !trimmed.is_empty() {
                if let Some(cid) = key.strip_prefix("conv:") {
                    if let Some(conv) = self.conversations.iter_mut().find(|c| c.id == cid) {
                        conv.title = trimmed.clone();
                    }
                }
                self.custom_titles.insert(key, trimmed);
                self.save_ui_prefs();
            }
        }
    }

    pub fn toggle_pin(&mut self, key: &str) {
        if !self.pinned_keys.remove(key) {
            self.pinned_keys.insert(key.to_string());
        }
        self.save_ui_prefs();
    }

    pub fn toggle_unread(&mut self, key: &str) {
        if !self.unread_keys.remove(key) {
            self.unread_keys.insert(key.to_string());
        }
    }

    pub fn toggle_archive(&mut self, key: &str) {
        if !self.archived_keys.remove(key) {
            self.archived_keys.insert(key.to_string());
            self.pinned_keys.remove(key);
        }
        self.save_ui_prefs();
    }

    pub fn open_history_with_mode(&mut self, host_name: &str, sess: &HistorySession, split_axis: Option<SplitAxis>) {
        self.remember_host_cwd(&sess.host_id, &sess.cwd);
        let hkey = format!("hist:{}:{}:{}", sess.host_id, sess.kind.cli_name(), sess.session_id);
        self.unread_keys.remove(&hkey);
        if let Some(existing) = self.conversations.iter().find(|c| {
            c.host_id == sess.host_id
                && c.kind == sess.kind
                && c.session_id.as_deref() == Some(sess.session_id.as_str())
        }) {
            let cid = existing.id.clone();
            self.open_conversation_with_mode(cid, split_axis);
            return;
        }

        let title = self
            .custom_titles
            .get(&hkey)
            .cloned()
            .unwrap_or_else(|| sess.display_title());
        let conv_id = format!("hist-{}-{}-{}", sess.host_id, sess.kind.cli_name(), sess.session_id);
        let conv = Conversation {
            id: conv_id.clone(),
            host_id: sess.host_id.clone(),
            host_name: host_name.to_string(),
            kind: sess.kind,
            cwd: sess.cwd.clone(),
            title,
            worktree_branch: String::new(),
            role: ConvRole::Standalone,
            model_override: None,
            permission: self.launch_permission,
            session_id: Some(sess.session_id.clone()),
            history_path: Some(sess.path.clone()),
            run_dir: None,
            remote_pid: None,
            input_holder_pid: None,
            is_attached: false,
            status: ConvStatus::Idle,
            loading_history: true,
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
        };
        self.conversations.insert(0, conv);
        self.open_conversation_with_mode(conv_id.clone(), split_axis);

        if let Some(handle) = self.handle.clone() {
            let (epoch, live_seq) = if let Some(c) = self.conversations.iter_mut().find(|x| x.id == conv_id) {
                c.history_epoch = c.history_epoch.saturating_add(1);
                (c.history_epoch, c.live_write_seq)
            } else {
                (1, 0)
            };
            runtime::load_history_session(
                handle,
                conv_id,
                sess.host_id.clone(),
                sess.kind,
                sess.session_id.clone(),
                sess.path.clone(),
                sess.cwd.clone(),
                epoch,
                live_seq,
            );
        }
    }

    pub fn split_pane(&mut self, pane_id: usize, axis: SplitAxis) {
        self.navigate_with(|st| {
            let split_id = st.alloc_pane_id();
            let leaf_id = st.alloc_pane_id();
            if st.root_pane.split_leaf(pane_id, axis, split_id, leaf_id, None) {
                st.focused_pane_id = leaf_id;
                st.layout = WorkspaceLayout::Workspace;
            }
        });
    }

    pub fn replace_pane_with_new(&mut self, pane_id: usize) {
        self.navigate_with(|st| {
            st.root_pane.set_leaf_conv(pane_id, None);
            st.focused_pane_id = pane_id;
            st.layout = WorkspaceLayout::Workspace;
        });
    }

    pub fn close_pane(&mut self, pane_id: usize) {
        self.navigate_with(|st| {
            let placeholder = PaneNode::leaf(0, None);
            let old = std::mem::replace(&mut st.root_pane, placeholder);
            match old.close_leaf(pane_id) {
                Some(next_root) => {
                    st.root_pane = next_root;
                    if !st.root_pane.contains_pane(st.focused_pane_id) {
                        st.focused_pane_id = st.root_pane.first_leaf_id();
                    }
                }
                None => {
                    let fresh = st.alloc_pane_id();
                    st.root_pane = PaneNode::leaf(fresh, None);
                    st.focused_pane_id = fresh;
                    st.layout = WorkspaceLayout::Fleet;
                }
            }
        });
    }

    /// 在空白「新会话」窗格中原地发起一个会话，不破坏当前任意嵌套分屏结构。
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
            is_attached: false,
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
                        conv.is_attached,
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
        #[cfg(target_os = "macos")]
        {
            let target_cmd = if host_id == "local" {
                format!("cd {} 2>/dev/null; exec \"${{SHELL:-/bin/zsh}}\"", scripts::shell_path(cwd))
            } else {
                format!(
                    "ssh -t {} 'cd {} 2>/dev/null; exec \"${{SHELL:-/bin/sh}}\" -l'",
                    scripts::shell_quote(host_id),
                    scripts::shell_path(cwd)
                )
            };
            let escaped = target_cmd.replace('\\', "\\\\").replace('"', "\\\"");
            let script = format!("tell application \"Terminal\" to do script \"{escaped}\"\ntell application \"Terminal\" to activate");
            let _ = std::process::Command::new("osascript").args(["-e", &script]).spawn();
            return;
        }
        #[cfg(target_os = "windows")]
        {
            if host_id == "local" {
                let _ = std::process::Command::new("cmd").args(["/C", "start", "cmd", "/K", &format!("cd /d \"{cwd}\"")]).spawn();
            } else {
                let _ = std::process::Command::new("cmd").args(["/C", "start", "ssh", "-t", host_id]).spawn();
            }
            return;
        }
        #[cfg(all(unix, not(target_os = "macos")))]
        {
            let target_cmd = if host_id == "local" {
                format!("cd {} 2>/dev/null; exec \"${{SHELL:-/bin/bash}}\"", scripts::shell_path(cwd))
            } else {
                format!(
                    "ssh -t {} 'cd {} 2>/dev/null; exec \"${{SHELL:-/bin/sh}}\" -l'",
                    scripts::shell_quote(host_id),
                    scripts::shell_path(cwd)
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
                is_attached: false,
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

    pub fn attach_to_active_run(&mut self, host_name: &str, run: &ActiveRun) {
        if let Some(existing) = self.conversations.iter().find(|c| {
            (c.host_id == run.host_id && c.run_dir.as_deref() == Some(run.run_dir.as_str()))
                || (!run.session_id.is_empty()
                    && c.host_id == run.host_id
                    && c.kind == run.kind
                    && c.session_id.as_deref() == Some(run.session_id.as_str()))
        }) {
            let cid = existing.id.clone();
            self.open_conversation(cid, false);
            return;
        }

        let conv_id = format!("att-{}-{}", run.host_id, run.run_id);
        let conv = Conversation {
            id: conv_id.clone(),
            host_id: run.host_id.clone(),
            host_name: host_name.to_string(),
            kind: run.kind,
            cwd: run.cwd.clone(),
            title: run.display_title(),
            worktree_branch: String::new(),
            role: ConvRole::Standalone,
            model_override: None,
            permission: PermissionPolicy::Auto,
            session_id: if run.session_id.is_empty() { None } else { Some(run.session_id.clone()) },
            history_path: None,
            run_dir: Some(run.run_dir.clone()),
            remote_pid: None,
            input_holder_pid: None,
            is_attached: true,
            status: if run.waiting_approval { ConvStatus::WaitingDecision } else { ConvStatus::Running },
            loading_history: false,
            items: vec![ChatItem::Notice {
                text: format!("已接力接入 {} 上的会话（{}）", host_name, run.run_dir),
            }],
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
        self.open_conversation(conv_id.clone(), false);

        if let Some(handle) = self.handle.clone() {
            runtime::attach_run(handle, conv_id, run.host_id.clone(), run.kind, run.run_dir.clone());
        }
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
        if conv.kind == AgentKind::Freehand && conv.status.is_active() {
            conv.pending_followups.push(display_user_text.clone());
            conv.items.push(ChatItem::Notice {
                text: "Freehand 正在运行，消息已排队，本回合结束后自动发送".into(),
            });
            return;
        }

        let can_mid_turn = conv.status.is_active()
            && conv.kind.accepts_mid_turn_input()
            && conv.run_dir.is_some()
            && conv.remote_pid.is_some();
        // Claude 的流式输入进程在回合结束后仍持有 FIFO（等待下一条 user 消息）：
        // 空闲时直接复用同一进程续写，避免每轮新起 `claude --resume` 造成多进程争写同一会话/分叉。
        let reuse_claude_fifo = !can_mid_turn
            && conv.status == ConvStatus::Done
            && conv.kind == AgentKind::Claude
            && !conv.is_attached
            && conv.run_dir.is_some()
            && conv.remote_pid.is_some()
            && conv.input_holder_pid.is_some();

        if can_mid_turn || reuse_claude_fifo {
            if reuse_claude_fifo {
                conv.status = ConvStatus::Starting;
                conv.is_attached = false;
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
            conv.is_attached = false;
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
        conv.is_attached = false;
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

    /// 若该项目目录存在共享版本化共识，自动将其静默前置到首回合指令中（零心智负担）。
    pub fn prepend_project_ledger(&self, cwd: &str, prompt: &str) -> String {
        match self.ledger.format_context_block(cwd) {
            Some(block) if !prompt.contains("[项目共享共识") => format!("{block}\n\n{prompt}"),
            _ => prompt.to_string(),
        }
    }

    pub fn set_conversation_model(&mut self, conv_id: &str, model_id: &str) {
        let trimmed = model_id.trim();
        if let Some(c) = self.conversations.iter_mut().find(|x| x.id == conv_id) {
            c.model_override = (!trimmed.is_empty() && trimmed != AgentKind::DEFAULT_MODEL_ID)
                .then(|| trimmed.to_string());
        }
    }

    pub fn set_conversation_permission(&mut self, conv_id: &str, perm: PermissionPolicy) {
        if let Some(c) = self.conversations.iter_mut().find(|x| x.id == conv_id) {
            c.permission = perm;
        }
    }

    pub fn record_conversation_to_ledger(&mut self, conv_id: &str) {
        let info = self.conversations.iter().find(|c| c.id == conv_id).map(|c| {
            (
                c.cwd.clone(),
                format!("{} · {}", c.kind.short_badge(), c.display_title()),
                c.final_assistant_summary(240),
            )
        });
        if let Some((cwd, src, sum)) = info {
            self.ledger.record(&cwd, src, sum);
            if let Some(c) = self.conversations.iter_mut().find(|x| x.id == conv_id) {
                c.items.push(ChatItem::Notice {
                    text: "已将本轮结论记入项目共享共识（后续所有代理自动同步）".into(),
                });
            }
        }
    }

    pub fn clear_project_ledger(&mut self, cwd: &str) {
        self.ledger.clear_for(cwd);
    }

    pub fn apply_team_preset(&mut self, name: &str) {
        let Some(p) = self.team_presets.iter().find(|x| x.name == name).cloned() else {
            return;
        };
        self.active_preset_name = p.name.clone();
        self.room_draft.mode = p.schedule_mode();
        self.room_draft.read_only_guard = p.read_only_guard;
        self.room_draft.max_turns = p.max_turns;
        self.room_draft.members = p.to_member_drafts();
    }

    pub fn save_current_room_preset(&mut self) {
        let active_names: Vec<&str> = self
            .room_draft
            .members
            .iter()
            .filter(|m| m.enabled)
            .map(|m| m.kind.short_badge())
            .collect();
        let idx = self.team_presets.iter().filter(|p| !p.builtin).count() + 1;
        let name = format!("自定义 #{idx} ({})", active_names.join("+"));
        let mode = match self.room_draft.mode {
            crate::room::RoomScheduleMode::FreePass => "free_pass",
            crate::room::RoomScheduleMode::MentionOnly => "mention",
            crate::room::RoomScheduleMode::RoundRobin => "round_robin",
        };
        let preset = TeamPreset {
            name: name.clone(),
            mode: mode.into(),
            read_only_guard: self.room_draft.read_only_guard,
            max_turns: self.room_draft.max_turns,
            members: self
                .room_draft
                .members
                .iter()
                .map(|m| SavedPresetMember {
                    enabled: m.enabled,
                    alias: m.alias.clone(),
                    host_id: m.host_id.clone(),
                    kind: m.kind,
                    persona: m.persona.clone(),
                })
                .collect(),
            builtin: false,
        };
        self.team_presets.push(preset);
        self.active_preset_name = name;
        memory::save_custom_presets(&self.team_presets);
    }

    pub fn toggle_room_action(&mut self, room_id: &str, action_idx: usize) {
        if let Some(r) = self.rooms.iter_mut().find(|x| x.id == room_id) {
            if let Some(a) = r.proposed_actions.get_mut(action_idx) {
                a.checked = !a.checked;
            }
        }
    }

    // =========================================================================
    // 板块一：总控指挥官 + 跨主机隔离 Worker + 证据验收自动回传闭环
    // =========================================================================

    /// 汇总当前全部在线/离线主机与可用代理矩阵，写入总控指挥官首回合导语。
    pub fn format_hosts_matrix_for_commander(&self) -> String {
        let mut lines = Vec::new();
        for h in &self.hosts {
            let status = if h.online { "在线" } else { "离线" };
            let agents: Vec<&str> = h.available_agents().into_iter().map(|k| k.cli_name()).collect();
            let ag_str = if agents.is_empty() {
                "(未探测到代理)".to_string()
            } else {
                agents.join(", ")
            };
            lines.push(format!("- `{}`（{}，{}）：可用代理 [{}]", h.id, h.display_name, status, ag_str));
        }
        if lines.is_empty() {
            "- `local`（本机，在线）：claude, codex, agy, freehand, dsh".into()
        } else {
            lines.join("\n")
        }
    }

    /// 发起一场总控指挥官会话（本机或任意 SSH 主机均可担任总控）。
    pub fn launch_commander_session(
        &mut self,
        host_id: String,
        kind: AgentKind,
        cwd: String,
        goal: String,
    ) -> Option<String> {
        let trimmed = goal.trim();
        if trimmed.is_empty() {
            return None;
        }
        let eff_cwd = if cwd.trim().is_empty() { "~".to_string() } else { cwd.trim().to_string() };
        self.remember_host_cwd(&host_id, &eff_cwd);
        let host_name = self
            .hosts
            .iter()
            .find(|h| h.id == host_id)
            .map(|h| h.display_name.clone())
            .unwrap_or_else(|| host_id.clone());

        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let orch_id = format!("orch-{}", ts % 10_000_000);
        let conv_id = format!("cmd-{ts}");
        let short_goal: String = trimmed.chars().take(32).collect();
        let title = format!("总控 · {short_goal}");

        let ctl_bin = std::env::current_exe()
            .ok()
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_else(|| "conch-rune".into());
        let remote_sock = (host_id != "local").then(|| format!("/tmp/conch-ctl-{orch_id}.sock"));
        let hosts_matrix = self.format_hosts_matrix_for_commander();
        let goal_with_mem = self.prepend_project_ledger(&eff_cwd, trimmed);
        let full_prompt = ctl::build_commander_system_brief(
            &orch_id,
            &host_id,
            &eff_cwd,
            &hosts_matrix,
            &ctl_bin,
            remote_sock.as_deref(),
            &goal_with_mem,
        );
        let init_model = self.launch_models.get(&kind).cloned();
        let init_perm = self.launch_permission;

        let conv = Conversation {
            id: conv_id.clone(),
            host_id: host_id.clone(),
            host_name,
            kind,
            cwd: eff_cwd.clone(),
            title: title.clone(),
            worktree_branch: String::new(),
            role: ConvRole::Commander { orch_id: orch_id.clone() },
            model_override: init_model.clone(),
            permission: init_perm,
            session_id: None,
            history_path: None,
            run_dir: None,
            remote_pid: None,
            input_holder_pid: None,
            is_attached: false,
            status: ConvStatus::Starting,
            loading_history: false,
            items: vec![
                ChatItem::Notice {
                    text: format!(
                        "已启动总控指挥官（{} · 编排 {}），子代理将自动隔离并全量展示于右侧自由工作区",
                        kind.display_name(),
                        orch_id
                    ),
                },
                ChatItem::User { text: trimmed.to_string() },
            ],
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
        self.orchestrations.insert(
            0,
            Orchestration {
                id: orch_id.clone(),
                title,
                commander_conv_id: conv_id.clone(),
                worker_conv_ids: Vec::new(),
                auto_report: true,
                pending_reports: Vec::new(),
                created_at: now_unix_secs(),
            },
        );
        self.open_commander_bridge_layout(&orch_id);

        if let Some(handle) = self.handle.clone() {
            runtime::start_commander_turn(
                handle,
                conv_id.clone(),
                host_id,
                kind,
                eff_cwd,
                full_prompt,
                None,
                orch_id,
                init_model,
                init_perm,
            );
        }
        Some(conv_id)
    }

    /// 供舰队总览页顶部 Composer 调用：根据当前启动模式分流「并行 Fan-out」或「总控指挥官」。
    pub fn launch_from_hub(&mut self) {
        match self.launch_mode {
            HubLaunchMode::Parallel => self.launch_orchestrated(),
            HubLaunchMode::Commander => {
                let goal = self.launch_prompt.text.trim().to_string();
                let attachments = std::mem::take(&mut self.hub_attachments);
                let full_goal = runtime::compose_prompt_with_paths(&goal, &attachments, None);
                if full_goal.trim().is_empty() {
                    return;
                }
                let host = self.launch_host.clone();
                let kind = self.launch_commander_agent;
                let cwd = self.launch_cwd.text.trim().to_string();
                if self.launch_commander_session(host, kind, cwd, full_goal).is_some() {
                    self.launch_prompt = TextEdit::new("");
                }
            }
        }
    }

    /// 由本地控制面（`conch-rune ctl spawn` / `conch_spawn_worker` MCP）调用：
    /// 自动跨主机创建隔离 Worker 会话，并立即更新主从自由工作区全量实时展示！
    #[allow(clippy::too_many_arguments)]
    pub fn spawn_orchestrated_worker(
        &mut self,
        orch_id: Option<&str>,
        host_override: Option<String>,
        kind: AgentKind,
        cwd_override: Option<String>,
        role_label: String,
        task: String,
        isolate_worktree: bool,
        verify_cmd: Option<String>,
    ) -> Result<serde_json::Value, String> {
        let orch_idx = if let Some(oid) = orch_id {
            self.orchestrations.iter().position(|o| o.id == oid)
        } else {
            (!self.orchestrations.is_empty()).then_some(0)
        };

        let (eff_orch_id, cmd_conv_id, default_host, default_cwd) = if let Some(idx) = orch_idx {
            let o = &self.orchestrations[idx];
            let cmd = self.conversations.iter().find(|c| c.id == o.commander_conv_id);
            (
                o.id.clone(),
                o.commander_conv_id.clone(),
                cmd.map(|c| c.host_id.clone()).unwrap_or_else(|| "local".into()),
                cmd.map(|c| c.cwd.clone()).unwrap_or_else(|| "~".into()),
            )
        } else {
            let oid = format!("orch-ad-hoc-{}", now_unix_secs());
            let fallback_cmd = self.active_conv_id().unwrap_or_default();
            self.orchestrations.insert(
                0,
                Orchestration {
                    id: oid.clone(),
                    title: "自由编排组".into(),
                    commander_conv_id: fallback_cmd.clone(),
                    worker_conv_ids: Vec::new(),
                    auto_report: true,
                    pending_reports: Vec::new(),
                    created_at: now_unix_secs(),
                },
            );
            (oid, fallback_cmd, self.launch_host.clone(), self.launch_cwd.text.trim().to_string())
        };

        let host_id = host_override.unwrap_or(default_host);
        let cwd = cwd_override
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| if default_cwd.is_empty() { "~".into() } else { default_cwd });
        let host_name = self
            .hosts
            .iter()
            .find(|h| h.id == host_id)
            .map(|h| h.display_name.clone())
            .unwrap_or_else(|| host_id.clone());

        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let worker_seq = self
            .orchestrations
            .iter()
            .find(|o| o.id == eff_orch_id)
            .map(|o| o.worker_conv_ids.len() + 1)
            .unwrap_or(1);
        let worker_id = format!("w{worker_seq}-{}-{ts}", kind.cli_name());
        let display_role = if role_label.trim().is_empty() {
            format!("任务 #{worker_seq}")
        } else {
            role_label.trim().to_string()
        };
        let title = format!("{display_role} · {}", kind.display_name());
        let worker_prompt = self.prepend_project_ledger(
            &cwd,
            &format!(
                "[隔离执行子代理 · 角色：{display_role} · 编排 {eff_orch_id}]\n你正在一个与其他代理完全隔离的工作区中执行子任务。\n要求：专注完成下方任务，保持改动克制干净；完成后用简洁中文总结改动文件、关键逻辑与自测结果（方便总控审核）。\n\n任务内容：\n{task}"
            ),
        );
        let init_model = self.launch_models.get(&kind).cloned();
        let init_perm = self.launch_permission;

        let conv = Conversation {
            id: worker_id.clone(),
            host_id: host_id.clone(),
            host_name: host_name.clone(),
            kind,
            cwd: cwd.clone(),
            title,
            worktree_branch: String::new(),
            role: ConvRole::Worker {
                orch_id: eff_orch_id.clone(),
                commander_conv_id: cmd_conv_id.clone(),
                role: display_role.clone(),
                verify_cmd: verify_cmd.clone(),
                source_cwd: cwd.clone(),
                last_verify_ok: None,
                last_verify_output: String::new(),
                last_diff_stat: String::new(),
                last_report_summary: String::new(),
                reported_turns: 0,
                completed_turns: 0,
            },
            model_override: init_model.clone(),
            permission: init_perm,
            session_id: None,
            history_path: None,
            run_dir: None,
            remote_pid: None,
            input_holder_pid: None,
            is_attached: false,
            status: ConvStatus::Starting,
            loading_history: false,
            items: vec![
                ChatItem::Notice {
                    text: format!(
                        "↳ 总控派单（{} @ {}）{}",
                        display_role,
                        host_name,
                        verify_cmd
                            .as_deref()
                            .map(|v| format!(" · 证据验收：`{v}`"))
                            .unwrap_or_default()
                    ),
                },
                ChatItem::User { text: task.clone() },
            ],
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
        if let Some(o) = self.orchestrations.iter_mut().find(|o| o.id == eff_orch_id) {
            o.worker_conv_ids.push(worker_id.clone());
        }

        // 自动将新增 Worker 排入主从指挥台或自由画布，全量实时可见
        self.open_commander_bridge_layout(&eff_orch_id);

        if let Some(handle) = self.handle.clone() {
            let eff_iso = isolate_worktree && cwd != "~";
            runtime::start_turn_configured(
                handle,
                worker_id.clone(),
                host_id.clone(),
                kind,
                cwd.clone(),
                worker_prompt,
                None,
                eff_iso,
                init_model,
                init_perm,
            );
        }

        Ok(serde_json::json!({
            "worker_id": worker_id,
            "orch_id": eff_orch_id,
            "host": host_id,
            "agent": kind.cli_name(),
            "role": display_role,
            "cwd": cwd,
            "worktree": isolate_worktree,
            "verify_cmd": verify_cmd,
            "status": "started",
        }))
    }

    /// 总控向既有隔离 Worker 追加指令/打回修改（复用该 Worker 自己的 `--resume` 或 FIFO）。
    pub fn send_to_worker(&mut self, worker_id: &str, message: String) -> Result<serde_json::Value, String> {
        let Some(conv) = self.conversations.iter_mut().find(|c| c.id == worker_id) else {
            return Err(format!("未找到 Worker：{worker_id}"));
        };
        conv.items.push(ChatItem::User { text: message.clone() });
        let host_id = conv.host_id.clone();
        let kind = conv.kind;
        let cwd = conv.cwd.clone();
        let sid = conv.session_id.clone();
        if kind == AgentKind::Freehand && conv.status.is_active() {
            conv.pending_followups.push(message);
            return Ok(serde_json::json!({
                "worker_id": worker_id,
                "dispatched": true,
                "mode": "queued_after_turn"
            }));
        }
        let can_mid_turn = conv.status.is_active()
            && conv.kind.accepts_mid_turn_input()
            && conv.run_dir.is_some()
            && conv.remote_pid.is_some();
        let reuse_claude_fifo = !can_mid_turn
            && conv.status == ConvStatus::Done
            && conv.kind == AgentKind::Claude
            && !conv.is_attached
            && conv.run_dir.is_some()
            && conv.remote_pid.is_some()
            && conv.input_holder_pid.is_some();
        if reuse_claude_fifo {
            conv.status = ConvStatus::Starting;
            conv.turn_started_at = Some(now_unix_secs());
        }

        if let Some(handle) = self.handle.clone() {
            if can_mid_turn || reuse_claude_fifo {
                let rdir = conv.run_dir.clone().unwrap();
                let pid = conv.remote_pid.unwrap();
                runtime::inject_mid_turn(handle, worker_id.to_string(), host_id, kind, rdir, pid, message);
            } else {
                conv.status = ConvStatus::Starting;
                conv.turn_started_at = Some(now_unix_secs());
                runtime::start_turn(handle, worker_id.to_string(), host_id, kind, cwd, message, sid, false);
            }
        }
        Ok(serde_json::json!({
            "worker_id": worker_id,
            "dispatched": true,
            "mode": if can_mid_turn { "mid_turn_fifo" } else if reuse_claude_fifo { "idle_fifo_reuse" } else { "resume_turn" }
        }))
    }

    /// 将 Worker 的精炼战报投递给总控指挥官：若总控空闲则立刻自动唤醒审核；若总控正忙则入队防撞车。
    pub fn deliver_worker_report_to_commander(
        &mut self,
        orch_id: &str,
        commander_conv_id: &str,
        report_text: String,
    ) {
        let auto_report = self
            .orchestrations
            .iter()
            .find(|o| o.id == orch_id)
            .map(|o| o.auto_report)
            .unwrap_or(true);
        if !auto_report {
            return;
        }
        let commander_busy = self
            .conversations
            .iter()
            .find(|c| c.id == commander_conv_id)
            .map(|c| c.status.is_active())
            .unwrap_or(false);

        if commander_busy {
            if let Some(o) = self.orchestrations.iter_mut().find(|o| o.id == orch_id) {
                o.pending_reports.push(report_text);
            }
            return;
        }
        self.wake_commander_with_message(orch_id, commander_conv_id, report_text);
    }

    /// 当总控指挥官自身回合结束时，将排队期间到达的 Worker 战报合并一次性唤醒总控审核。
    pub fn flush_pending_commander_reports(&mut self, orch_id: &str) {
        let (cmd_id, batch) = {
            let Some(o) = self.orchestrations.iter_mut().find(|o| o.id == orch_id) else {
                return;
            };
            if o.pending_reports.is_empty() || !o.auto_report {
                return;
            }
            (o.commander_conv_id.clone(), std::mem::take(&mut o.pending_reports))
        };
        let merged = if batch.len() == 1 {
            batch.into_iter().next().unwrap()
        } else {
            format!(
                "以下 {} 个隔离 Worker 在你上一回合期间已完成并产出验收战报：\n\n{}",
                batch.len(),
                batch.join("\n\n---\n\n")
            )
        };
        self.wake_commander_with_message(orch_id, &cmd_id, merged);
    }

    fn wake_commander_with_message(&mut self, orch_id: &str, commander_conv_id: &str, msg: String) {
        let Some(cmd) = self.conversations.iter_mut().find(|c| c.id == commander_conv_id) else {
            return;
        };
        cmd.items.push(ChatItem::User { text: msg.clone() });
        cmd.status = ConvStatus::Starting;
        cmd.turn_started_at = Some(now_unix_secs());
        let host_id = cmd.host_id.clone();
        let kind = cmd.kind;
        let cwd = cmd.cwd.clone();
        let sid = cmd.session_id.clone();
        let model_ov = cmd.model_override.clone();
        let perm = cmd.permission;
        if let Some(handle) = self.handle.clone() {
            runtime::start_commander_turn(
                handle,
                commander_conv_id.to_string(),
                host_id,
                kind,
                cwd,
                msg,
                sid,
                orch_id.to_string(),
                model_ov,
                perm,
            );
        }
    }

    /// 按「主从舰桥」排布打开某场编排（左 38% 总控指挥官 + 右 62% 自动网格铺开全部 Worker）；
    /// 若当前处于自由画布模式，同时为新增窗口分配不重叠的初始坐标。
    pub fn open_commander_bridge_layout(&mut self, orch_id: &str) {
        let Some((cmd_id, workers)) = self.orchestrations.iter().find(|o| o.id == orch_id).map(|o| {
            let valid_workers: Vec<String> = o
                .worker_conv_ids
                .iter()
                .filter(|wid| self.conversations.iter().any(|c| c.id == **wid))
                .cloned()
                .collect();
            (o.commander_conv_id.clone(), valid_workers)
        }) else {
            return;
        };
        if !self.conversations.iter().any(|c| c.id == cmd_id) {
            return;
        }
        self.maximized_pane_id = None;
        self.navigate_with(|st| {
            let mut saved_drafts = HashMap::new();
            st.root_pane.collect_inputs_by_conv(&mut saved_drafts);
            let mut next_id = st.next_pane_id;
            let mut alloc = || {
                let id = next_id;
                next_id += 1;
                id
            };
            let (root, cmd_pane_id) = PaneNode::commander_bridge(&cmd_id, &workers, &mut alloc, &mut saved_drafts);
            st.next_pane_id = next_id;
            st.root_pane = root;
            st.focused_pane_id = cmd_pane_id;
            st.layout = WorkspaceLayout::Workspace;
        });
        self.ensure_floating_layout_for_visible(1040.0, 760.0);
    }

    /// 人工手动点击「汇报总控」：立即把某个 Worker 当前最新结论推送给其所属总控指挥官。
    pub fn manual_report_worker_to_commander(&mut self, worker_id: &str) {
        let info = self.conversations.iter().find(|c| c.id == worker_id).and_then(|c| {
            if let ConvRole::Worker { orch_id, commander_conv_id, role, last_diff_stat, last_verify_output, .. } = &c.role {
                let summary = c.final_assistant_summary(1200);
                let text = format!(
                    "[人工触发 Worker 战报 · {} · {}]\n主机：{} ｜ 状态：{}\n■ 变更统计：\n{}\n■ 校验：\n{}\n■ 最新结论：\n{}",
                    c.id,
                    role,
                    c.host_id,
                    c.status.label(),
                    if last_diff_stat.is_empty() { "（尚未采集）" } else { last_diff_stat.as_str() },
                    if last_verify_output.is_empty() { "（无）" } else { last_verify_output.as_str() },
                    summary
                );
                Some((orch_id.clone(), commander_conv_id.clone(), text))
            } else {
                None
            }
        });
        if let Some((oid, cmd_id, text)) = info {
            self.deliver_worker_report_to_commander(&oid, &cmd_id, text);
        }
    }

    /// 人工点击「合并分支」：在后台合并该 Worker 的隔离 Worktree 分支回源仓库。
    pub fn trigger_merge_worker_branch(&self, worker_id: &str) {
        let Some(handle) = self.handle.clone() else { return };
        let Some(c) = self.conversations.iter().find(|x| x.id == worker_id) else { return };
        if c.worktree_branch.is_empty() {
            return;
        }
        let wid = c.id.clone();
        let host_id = c.host_id.clone();
        let wt_cwd = c.cwd.clone();
        let branch = c.worktree_branch.clone();
        let src_cwd = match &c.role {
            ConvRole::Worker { source_cwd, .. } if !source_cwd.is_empty() => source_cwd.clone(),
            _ => c.cwd.clone(),
        };
        runtime::spawn_bg(async move {
            let res = runtime::merge_worker_branch(&host_id, &src_cwd, &wt_cwd, &branch).await;
            handle.update(move |st, tx| {
                tx.instant();
                let mut merged_record = false;
                if let Some(conv) = st.conversations.iter_mut().find(|x| x.id == wid) {
                    let msg = match res {
                        Ok((true, detail)) => {
                            merged_record = true;
                            format!("✓ 已合并分支 `{branch}` 至主仓\n{detail}")
                        }
                        Ok((false, detail)) => format!("合并分支 `{branch}` 存在冲突：\n{detail}"),
                        Err(e) => format!("合并失败：{e}"),
                    };
                    conv.items.push(ChatItem::Notice { text: msg });
                }
                if merged_record {
                    st.ledger.record(&src_cwd, format!("合并分支 {branch}"), format!("已审核合并隔离分支 `{branch}` 至主仓"));
                }
            });
        });
    }

    // =========================================================================
    // 自由排布工作区增强：分割线拖拽调比例、窗格互换、最大化、自由浮动画布
    // =========================================================================

    pub fn set_split_ratio(&mut self, split_id: usize, ratio: f32) {
        self.root_pane.set_split_ratio(split_id, ratio);
    }

    pub fn toggle_maximize_pane(&mut self, pane_id: usize) {
        if self.maximized_pane_id == Some(pane_id) {
            self.maximized_pane_id = None;
        } else {
            self.maximized_pane_id = Some(pane_id);
            self.focused_pane_id = pane_id;
        }
    }

    pub fn swap_pane_with_focused(&mut self, pane_id: usize) {
        if self.focused_pane_id != pane_id {
            self.root_pane.swap_leaves(self.focused_pane_id, pane_id);
        }
    }

    pub fn bring_floating_to_front(&mut self, conv_id: &str) {
        self.next_z_order += 1;
        let z = self.next_z_order;
        if let Some(fw) = self.floating_windows.get_mut(conv_id) {
            fw.z_order = z;
        }
    }

    /// 为当前工作区可见的全部会话自动生成整齐无遮挡的自由画布坐标（支持一键整理）。
    pub fn arrange_floating_grid(&mut self, canvas_w: f32, canvas_h: f32) {
        let mut leaves = Vec::new();
        self.root_pane.collect_leaves(&mut leaves);
        let conv_ids: Vec<String> = leaves.into_iter().filter_map(|(_, cid)| cid).collect();
        if conv_ids.is_empty() {
            return;
        }
        let cw = canvas_w.max(640.0);
        let ch = canvas_h.max(460.0);
        let pad = 14.0_f32;
        let gap = 12.0_f32;

        // 若包含总控指挥官 + Worker，采用经典左帅右将自由布局
        if let Some(cmd_pos) = conv_ids
            .iter()
            .position(|id| self.conversations.iter().any(|c| c.id == *id && c.is_commander()))
        {
            let cmd_id = conv_ids[cmd_pos].clone();
            let others: Vec<String> = conv_ids.iter().filter(|id| **id != cmd_id).cloned().collect();
            let cmd_w = if others.is_empty() { (cw - pad * 2.0).min(860.0) } else { (cw - pad * 2.0 - gap) * 0.38 };
            self.next_z_order += 1;
            self.floating_windows.insert(
                cmd_id,
                FloatingWindow {
                    x: pad,
                    y: pad,
                    w: cmd_w.max(300.0),
                    h: (ch - pad * 2.0).max(320.0),
                    z_order: self.next_z_order,
                },
            );
            if !others.is_empty() {
                let rx = pad + cmd_w + gap;
                let rw = (cw - rx - pad).max(320.0);
                let cols = (others.len() as f32).sqrt().ceil() as usize;
                let rows = others.len().div_ceil(cols);
                let cell_w = ((rw - gap * (cols.saturating_sub(1) as f32)) / cols as f32).max(260.0);
                let cell_h = (((ch - pad * 2.0) - gap * (rows.saturating_sub(1) as f32)) / rows as f32).max(220.0);
                for (i, cid) in others.into_iter().enumerate() {
                    let c_i = i % cols;
                    let r_i = i / cols;
                    self.next_z_order += 1;
                    self.floating_windows.insert(
                        cid,
                        FloatingWindow {
                            x: rx + c_i as f32 * (cell_w + gap),
                            y: pad + r_i as f32 * (cell_h + gap),
                            w: cell_w,
                            h: cell_h,
                            z_order: self.next_z_order,
                        },
                    );
                }
            }
            return;
        }

        let cols = (conv_ids.len() as f32).sqrt().ceil() as usize;
        let rows = conv_ids.len().div_ceil(cols);
        let cell_w = (((cw - pad * 2.0) - gap * (cols.saturating_sub(1) as f32)) / cols as f32).max(280.0);
        let cell_h = (((ch - pad * 2.0) - gap * (rows.saturating_sub(1) as f32)) / rows as f32).max(240.0);
        for (i, cid) in conv_ids.into_iter().enumerate() {
            let c_i = i % cols;
            let r_i = i / cols;
            self.next_z_order += 1;
            self.floating_windows.insert(
                cid,
                FloatingWindow {
                    x: pad + c_i as f32 * (cell_w + gap),
                    y: pad + r_i as f32 * (cell_h + gap),
                    w: cell_w,
                    h: cell_h,
                    z_order: self.next_z_order,
                },
            );
        }
    }

    pub fn ensure_floating_layout_for_visible(&mut self, canvas_w: f32, canvas_h: f32) {
        let mut leaves = Vec::new();
        self.root_pane.collect_leaves(&mut leaves);
        let missing = leaves
            .iter()
            .filter_map(|(_, cid)| cid.as_ref())
            .any(|cid| !self.floating_windows.contains_key(cid));
        if missing {
            self.arrange_floating_grid(canvas_w, canvas_h);
        }
    }

    // =========================================================================
    // 板块二：多代理同框自由讨论室（支持跨主机混合编队 + 一键转交指挥官）
    // =========================================================================

    pub fn open_room_view(&mut self, room_id: Option<String>) {
        self.navigate_with(|st| {
            st.active_room_id = room_id;
            st.layout = WorkspaceLayout::Room;
        });
    }

    pub fn launch_discussion_room(&mut self) -> Option<String> {
        let topic = self.room_draft.topic.text.trim().to_string();
        if topic.is_empty() {
            return None;
        }
        let cwd = {
            let t = self.room_draft.cwd.text.trim();
            if t.is_empty() { self.default_cwd_for_host("local") } else { t.to_string() }
        };
        let mut participants = Vec::new();
        for (idx, m) in self.room_draft.members.iter().enumerate() {
            if !m.enabled {
                continue;
            }
            let hname = self
                .hosts
                .iter()
                .find(|h| h.id == m.host_id)
                .map(|h| h.display_name.clone())
                .unwrap_or_else(|| m.host_id.clone());
            let p_cwd = if m.host_id == "local" {
                cwd.clone()
            } else {
                self.default_cwd_for_host(&m.host_id)
            };
            participants.push(RoomParticipant {
                id: format!("p-{idx}-{}", m.kind.cli_name()),
                alias: m.alias.clone(),
                host_id: m.host_id.clone(),
                host_name: hname,
                kind: m.kind,
                cwd: p_cwd,
                persona: m.persona.clone(),
                session_id: None,
                last_seen_idx: 0,
                responded_at_len: None,
                status: ParticipantStatus::Idle,
                tokens_used: 0,
            });
        }
        if participants.len() < 2 {
            return None;
        }

        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let room_id = format!("room-{ts}");
        let members_desc = participants
            .iter()
            .map(|p| format!("{} ({}@{})", p.alias, p.kind.short_badge(), p.host_name))
            .collect::<Vec<_>>()
            .join(" · ");

        let room = DiscussionRoom {
            id: room_id.clone(),
            topic: topic.clone(),
            cwd: cwd.clone(),
            mode: self.room_draft.mode,
            read_only_guard: self.room_draft.read_only_guard,
            max_turns: self.room_draft.max_turns.clamp(4, 40),
            agent_turns_used: 0,
            status: RoomStatus::Running,
            end_reason: String::new(),
            participants,
            messages: vec![RoomMessage {
                id: 0,
                speaker_id: "sys".into(),
                speaker_name: "系统".into(),
                speaker_kind: None,
                host_name: String::new(),
                is_user: false,
                is_summary: false,
                is_system: true,
                activities: Vec::new(),
                expanded_activities: false,
                text: format!(
                    "讨论室已开启（{} · {}）：{}",
                    self.room_draft.mode.label(),
                    if self.room_draft.read_only_guard { "只读取证" } else { "读写开放" },
                    members_desc
                ),
                ts: now_unix_secs(),
                streaming: false,
            }],
            summary: String::new(),
            proposed_actions: Vec::new(),
            project_memory_context: self.ledger.format_context_block(&cwd),
            input: TextEdit::new(""),
            next_turn_cursor: 0,
            priority_queue: Vec::new(),
            created_at: now_unix_secs(),
        };

        self.rooms.insert(0, room);
        self.room_draft.topic = TextEdit::new("");
        self.open_room_view(Some(room_id.clone()));

        if let Some(handle) = self.handle.clone() {
            room::start_room_loop(handle, room_id.clone());
        }
        Some(room_id)
    }

    /// 用户在讨论室底栏发言插话（支持 `@代理`/`@别名` 定向点名，自动唤醒讨论）。
    pub fn send_room_user_message(&mut self, room_id: &str) {
        let Some(r) = self.rooms.iter_mut().find(|x| x.id == room_id) else {
            return;
        };
        let text = r.input.text.trim().to_string();
        if text.is_empty() {
            return;
        }
        r.input = TextEdit::new("");
        let id = r.messages.len();
        r.messages.push(RoomMessage {
            id,
            speaker_id: "user".into(),
            speaker_name: "你".into(),
            speaker_kind: None,
            host_name: String::new(),
            is_user: true,
            is_summary: false,
            is_system: false,
            activities: Vec::new(),
            expanded_activities: false,
            text: text.clone(),
            ts: now_unix_secs(),
            streaming: false,
        });
        let mentions = room::extract_mentions(&text, &r.participants);
        for m in mentions {
            if !r.priority_queue.contains(&m) {
                r.priority_queue.push(m);
            }
        }
        // 新插话打破之前的 PASS 稳态，若已暂停/结束则重启调度循环
        for p in &mut r.participants {
            if p.status == ParticipantStatus::Passed {
                p.status = ParticipantStatus::Idle;
            }
        }
        let need_restart = r.status != RoomStatus::Running;
        if r.agent_turns_used >= r.max_turns {
            r.max_turns += 6;
        }
        r.status = RoomStatus::Running;
        r.end_reason.clear();
        if need_restart {
            if let Some(handle) = self.handle.clone() {
                room::start_room_loop(handle, room_id.to_string());
            }
        }
    }

    pub fn toggle_room_pause(&mut self, room_id: &str) {
        let Some(r) = self.rooms.iter_mut().find(|x| x.id == room_id) else {
            return;
        };
        if r.status == RoomStatus::Running {
            room::abort_room_task(room_id);
            r.status = RoomStatus::Paused;
            r.end_reason = "用户暂停".into();
            for p in &mut r.participants {
                if matches!(p.status, ParticipantStatus::Thinking | ParticipantStatus::Speaking) {
                    p.status = ParticipantStatus::Idle;
                }
            }
        } else if matches!(r.status, RoomStatus::Paused | RoomStatus::Finished) {
            if r.agent_turns_used >= r.max_turns {
                r.max_turns += 6;
            }
            r.status = RoomStatus::Running;
            r.end_reason.clear();
            if let Some(handle) = self.handle.clone() {
                room::start_room_loop(handle, room_id.to_string());
            }
        }
    }

    pub fn finish_and_summarize_room(&mut self, room_id: &str) {
        room::abort_room_task(room_id);
        if let Some(r) = self.rooms.iter_mut().find(|x| x.id == room_id) {
            r.end_reason = "用户结束并整理纪要".into();
        }
        if let Some(handle) = self.handle.clone() {
            let rid = room_id.to_string();
            runtime::spawn_bg(async move {
                room::run_room_summary(handle, rid).await;
            });
        }
    }

    /// 闭环打通：一键将讨论室结论/纪要转交给总控指挥官拆单执行！
    pub fn handoff_room_to_commander(&mut self, room_id: &str) {
        let Some((cwd, brief)) = self
            .rooms
            .iter()
            .find(|r| r.id == room_id)
            .map(|r| (r.cwd.clone(), r.export_handoff_brief()))
        else {
            return;
        };
        room::abort_room_task(room_id);
        if let Some(r) = self.rooms.iter_mut().find(|r| r.id == room_id) {
            if r.status == RoomStatus::Running {
                r.status = RoomStatus::Finished;
                r.end_reason = "已转交总控指挥官执行".into();
            }
        }
        let cmd_kind = self.launch_commander_agent;
        let cmd_host = self.launch_host.clone();
        self.launch_commander_session(cmd_host, cmd_kind, cwd, brief);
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
    runtime::start_background_poller(handle.clone());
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
    let poll_handle = handle.clone();
    let ctl_handle = handle.clone();
    let desktop_bridge = desktop::init(gui_handle);
    let init_desktop = desktop_bridge.clone();

    app.init(move || {
        let mut st = State::new(Some(handle.clone()));
        st.desktop = Some(init_desktop.clone());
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
        let _sock = ctl::start_control_server(ctl_handle.clone());
        ready_handle.update(|s, tx| {
            let (sans, mono) = s.font_style.families();
            tx.set_font_families(sans, mono);
            s.probe_all_hosts();
            tx.instant();
        });
        runtime::start_background_poller(poll_handle.clone());
    })
    .run();
    // GUI 退出时若独立无头守护存活，自动将 rune-ctl.sock 软链恢复指回无头守护
    ctl::restore_headless_symlink_if_alive();
}

#[cfg(test)]
mod nav_tests {
    use super::*;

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
            is_attached: false,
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

        // 模拟跨主机派发两个隔离 Worker（local Claude + server-1 Codex）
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
                Some("server-1".into()),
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
