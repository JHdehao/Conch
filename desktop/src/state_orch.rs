//! 状态子模块：项目共识账本、编队预设、总控指挥官与 Worker 编排、自由浮窗布局与多代理讨论室调度。

use std::collections::{HashMap, HashSet};

use rune::TextEdit;

use crate::memory::{SavedPresetMember, TeamPreset};
use crate::model::{
    AgentKind, ChatItem, ContextUsage, ConvRole, ConvStatus, Conversation, FloatingWindow,
    Orchestration, PermissionPolicy, now_unix_secs,
};
use crate::pane::PaneNode;
use crate::room::{
    DiscussionRoom, ParticipantStatus, RoomMessage, RoomParticipant, RoomStatus,
};
use crate::{HubLaunchMode, State, WorkspaceLayout, ctl, memory, room, runtime};

impl State {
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
                let model_ov = conv.model_override.clone();
                let perm = conv.permission;
                runtime::start_turn_configured(
                    handle,
                    worker_id.to_string(),
                    host_id,
                    kind,
                    cwd,
                    message,
                    sid,
                    false,
                    model_ov,
                    perm,
                );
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
        let Some(cmd_id) = self
            .orchestrations
            .iter()
            .find(|o| o.id == orch_id && !o.pending_reports.is_empty() && o.auto_report)
            .map(|o| o.commander_conv_id.clone())
        else {
            return;
        };
        if !self.conversations.iter().any(|c| c.id == cmd_id) {
            eprintln!("[conch-rune] 总控会话 {cmd_id} 已关闭，保留未投递战报于 orch={orch_id}");
            return;
        }
        let batch = {
            let Some(o) = self.orchestrations.iter_mut().find(|o| o.id == orch_id) else {
                return;
            };
            std::mem::take(&mut o.pending_reports)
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
            eprintln!("[conch-rune] 未找到总控会话 {commander_conv_id}，战报已暂存等待恢复");
            if let Some(o) = self.orchestrations.iter_mut().find(|o| o.id == orch_id) {
                o.pending_reports.push(msg);
            }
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
