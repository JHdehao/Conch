//! 状态子模块：界面偏好持久化、前进/后退导航栈、主机探针与分屏/侧边栏会话打开逻辑。

use std::collections::{HashMap, HashSet};

use rune::{TextEdit, Tx};

use crate::i18n::Lang;
use crate::model::{
    AgentKind, ContextUsage, ConvRole, ConvStatus, Conversation, HistorySession, HostInfo,
};
use crate::pane::{PaneNode, SplitAxis};
use crate::theme::{FontSizePreset, FontStylePreset, ThemeMode};
use crate::{
    MAX_NAV_HISTORY, NavSnapshot, RightDrawer, State, WorkspaceLayout, runtime, theme,
};

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(crate) struct UiPrefs {
    #[serde(default)]
    pub(crate) theme_mode: ThemeMode,
    #[serde(default)]
    pub(crate) font_size: FontSizePreset,
    #[serde(default)]
    pub(crate) font_style: FontStylePreset,
    #[serde(default)]
    pub(crate) lang: Option<Lang>,
    #[serde(default = "default_true")]
    pub(crate) sidebar_open: bool,
    #[serde(default = "default_sidebar_w")]
    pub(crate) sidebar_width: f32,
    #[serde(default)]
    pub(crate) pinned_keys: HashSet<String>,
    #[serde(default)]
    pub(crate) archived_keys: HashSet<String>,
    #[serde(default)]
    pub(crate) hidden_history_keys: HashSet<String>,
    #[serde(default)]
    pub(crate) custom_titles: HashMap<String, String>,
    #[serde(default)]
    pub(crate) host_last_cwd: HashMap<String, String>,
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
            lang: None,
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
    let home = std::env::var_os("HOME")?;
    Some(std::path::PathBuf::from(home).join(".config/conch-rune/ui_state.json"))
}

pub(crate) fn load_ui_prefs() -> UiPrefs {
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
            lang: Some(crate::i18n::lang()),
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
}
