//! 离线脱敏演示模式（`conch-rune --demo [--demo-screen hub|chat|room]`）。
//! 全部主机、路径、会话与讨论室均为虚构示例数据，不读取真实 `~/.ssh/config`、
//! 不读取本机 hostname、不启动控制 socket，也不发起任何 SSH 连接。

use std::collections::{HashMap, HashSet};

use rune::TextEdit;

use crate::model::{
    AgentKind, AgentProbe, AgentUsageSnapshot, ChatItem, ContextSegment, ContextUsage, ConvRole,
    ConvStatus, Conversation, DecisionOption, HistorySession, HostInfo, Orchestration,
    PermissionPolicy, QuotaGroup, QuotaWindow, now_unix_secs,
};
use crate::pane::PaneNode;
use crate::room::{
    DiscussionRoom, ParticipantStatus, ProposedAction, RoomMessage, RoomParticipant,
    RoomScheduleMode, RoomStatus,
};
use crate::{State, WorkspaceLayout};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum DemoScreen {
    #[default]
    Hub,
    Chat,
    Room,
}

impl DemoScreen {
    pub fn from_arg(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "chat" | "workspace" | "approval" => DemoScreen::Chat,
            "room" | "rooms" | "discussion" => DemoScreen::Room,
            _ => DemoScreen::Hub,
        }
    }
}

pub fn parse_demo_args(args: &[String]) -> Option<DemoScreen> {
    let mut enabled = false;
    let mut screen = DemoScreen::Hub;
    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        if a == "--demo" {
            enabled = true;
        } else if let Some(val) = a.strip_prefix("--demo=") {
            enabled = true;
            screen = DemoScreen::from_arg(val);
        } else if a == "--demo-screen" {
            enabled = true;
            if let Some(val) = args.get(i + 1) {
                screen = DemoScreen::from_arg(val);
                i += 1;
            }
        } else if let Some(val) = a.strip_prefix("--demo-screen=") {
            enabled = true;
            screen = DemoScreen::from_arg(val);
        }
        i += 1;
    }
    enabled.then_some(screen)
}

fn probe(kind: AgentKind, version: &str) -> AgentProbe {
    AgentProbe {
        kind,
        available: true,
        version: version.into(),
    }
}

fn demo_hosts(now: i64) -> Vec<HostInfo> {
    vec![
        HostInfo {
            id: "mac-studio".into(),
            display_name: "mac-studio".into(),
            is_local: false,
            ssh_hostname: "192.168.1.12".into(),
            ssh_user: "alice".into(),
            home_dir: "/Users/alice".into(),
            online: true,
            probing: false,
            last_error: String::new(),
            agents: vec![
                probe(AgentKind::Claude, "2.1.4"),
                probe(AgentKind::Codex, "0.44.0"),
                probe(AgentKind::Agy, "1.8.2"),
            ],
            history_sessions: vec![HistorySession {
                host_id: "mac-studio".into(),
                kind: AgentKind::Claude,
                session_id: "sess-swift-1".into(),
                path: "/Users/alice/.claude/sessions/sess-swift-1.jsonl".into(),
                cwd: "/Users/alice/Developer/Conch".into(),
                title: "Tune Dynamic Island progress ring".into(),
                mtime: now - 1400,
            }],
        },
        HostInfo {
            id: "gpu-worker".into(),
            display_name: "gpu-worker".into(),
            is_local: false,
            ssh_hostname: "100.64.0.21".into(),
            ssh_user: "alice".into(),
            home_dir: "/home/alice".into(),
            online: true,
            probing: false,
            last_error: String::new(),
            agents: vec![
                probe(AgentKind::Claude, "2.1.4"),
                probe(AgentKind::Codex, "0.44.0"),
                probe(AgentKind::Agy, "1.8.2"),
                probe(AgentKind::Freehand, "0.9.1"),
            ],
            history_sessions: vec![HistorySession {
                host_id: "gpu-worker".into(),
                kind: AgentKind::Codex,
                session_id: "sess-gpu-1".into(),
                path: "/home/alice/.codex/sessions/sess-gpu-1.jsonl".into(),
                cwd: "/home/alice/projects/conch".into(),
                title: "Benchmark WebGPU frame cache hit rate".into(),
                mtime: now - 4200,
            }],
        },
        HostInfo {
            id: "dev-linux".into(),
            display_name: "dev-linux".into(),
            is_local: true,
            ssh_hostname: "100.64.0.34".into(),
            ssh_user: "alice".into(),
            home_dir: "/home/alice".into(),
            online: true,
            probing: false,
            last_error: String::new(),
            agents: vec![
                probe(AgentKind::Claude, "2.1.4"),
                probe(AgentKind::Codex, "0.44.0"),
                probe(AgentKind::Agy, "1.8.2"),
                probe(AgentKind::Dsh, "1.2.0"),
            ],
            history_sessions: vec![HistorySession {
                host_id: "dev-linux".into(),
                kind: AgentKind::Agy,
                session_id: "sess-lin-1".into(),
                path: "/home/alice/.gemini/sessions/sess-lin-1.jsonl".into(),
                cwd: "/home/alice/projects/conch".into(),
                title: "Cross-compile Linux arm64 release".into(),
                mtime: now - 9800,
            }],
        },
        HostInfo {
            id: "edge-arm64".into(),
            display_name: "edge-arm64".into(),
            is_local: false,
            ssh_hostname: "100.64.0.48".into(),
            ssh_user: "dev".into(),
            home_dir: "/home/dev".into(),
            online: true,
            probing: false,
            last_error: String::new(),
            agents: vec![
                probe(AgentKind::Codex, "0.44.0"),
                probe(AgentKind::Dsh, "1.2.0"),
            ],
            history_sessions: Vec::new(),
        },
    ]
}

fn demo_telemetry(model: &str, used: u64, max: u64, now_u: u64) -> AgentUsageSnapshot {
    AgentUsageSnapshot {
        provider_name: "Claude".into(),
        tier_label: "Pro".into(),
        usage_status_text: String::new(),
        auth_help_text: String::new(),
        used_tokens: used,
        max_tokens: max,
        model: model.into(),
        ttft_seconds: Some(1.4),
        tps: Some(68.2),
        latest_tps: Some(74.6),
        cache_hit_rate: Some(0.91),
        input_tokens: 48_200,
        cached_tokens: 43_860,
        uncached_tokens: 4_340,
        output_tokens: 3_620,
        turn_count: 7,
        segments: vec![
            ContextSegment {
                kind: "system".into(),
                label: "System & Rules".into(),
                tokens: 11_200,
                window_fraction: (11_200.0 / max as f32).clamp(0.0, 1.0),
            },
            ContextSegment {
                kind: "messages".into(),
                label: "Messages".into(),
                tokens: 24_600,
                window_fraction: (24_600.0 / max as f32).clamp(0.0, 1.0),
            },
            ContextSegment {
                kind: "tools".into(),
                label: "Tool Outputs".into(),
                tokens: 16_020,
                window_fraction: (16_020.0 / max as f32).clamp(0.0, 1.0),
            },
        ],
        groups: vec![QuotaGroup {
            id: "primary".into(),
            short_name: "Claude".into(),
            display_name: "Claude".into(),
            windows: vec![
                QuotaWindow {
                    id: "5h".into(),
                    title: "5-hour".into(),
                    remaining: 0.78,
                    reset_countdown: "3h 18m".into(),
                    is_stale: false,
                },
                QuotaWindow {
                    id: "weekly".into(),
                    title: "Weekly".into(),
                    remaining: 0.84,
                    reset_countdown: "4d 11h".into(),
                    is_stale: false,
                },
            ],
        }],
        balance: None,
        today_total_tokens: 142_800,
        updated_at_secs: now_u,
        has_session_telemetry: true,
    }
}

fn make_conv(
    id: &str,
    host_id: &str,
    host_name: &str,
    kind: AgentKind,
    cwd: &str,
    title: &str,
    branch: &str,
    status: ConvStatus,
    role: ConvRole,
    items: Vec<ChatItem>,
    expanded_items: HashSet<usize>,
    now_u: u64,
    used_tokens: u64,
    max_tokens: u64,
    model_name: &str,
) -> Conversation {
    Conversation {
        id: id.into(),
        host_id: host_id.into(),
        host_name: host_name.into(),
        kind,
        cwd: cwd.into(),
        title: title.into(),
        worktree_branch: branch.into(),
        role,
        model_override: Some(model_name.into()),
        permission: PermissionPolicy::Ask,
        session_id: Some(format!("demo-sess-{id}")),
        history_path: None,
        run_dir: Some(format!("/home/alice/.conch/runs/{id}")),
        remote_pid: Some(42010),
        input_holder_pid: None,
        status,
        loading_history: false,
        items,
        expanded_groups: HashSet::new(),
        expanded_items,
        step_card_overrides: HashMap::new(),
        usage: ContextUsage {
            input_tokens: used_tokens.saturating_sub(3_620),
            output_tokens: 3_620,
            cache_read_tokens: (used_tokens * 9) / 10,
            cache_creation_tokens: 0,
            context_window: max_tokens,
            model_name: model_name.into(),
            exact: true,
        },
        live_telemetry: Some(demo_telemetry(model_name, used_tokens, max_tokens, now_u)),
        loading_telemetry: false,
        selected_quota_group: Some("primary".into()),
        turn_started_at: Some(now_u.saturating_sub(42)),
        last_turn_secs: Some(38),
        attachments: Vec::new(),
        draft: String::new(),
        diff_text: String::new(),
        worktrees: Vec::new(),
        last_error: String::new(),
        pending_followups: Vec::new(),
        history_epoch: 1,
        live_write_seq: 3,
        user_stopped_at: None,
    }
}

pub fn populate_demo_state(st: &mut State, screen: DemoScreen) {
    let now_u = now_unix_secs();
    let now_i = now_u as i64;

    st.hosts = demo_hosts(now_i);
    st.force_quit = true;
    st.selected_host = None;
    st.show_offline_hosts = false;
    st.sidebar_open = true;
    st.sidebar_width = 272.0;
    st.pinned_keys.clear();
    st.archived_keys.clear();
    st.hidden_history_keys.clear();
    st.custom_titles.clear();
    st.unread_keys.clear();
    st.launch_host = "gpu-worker".into();
    st.launch_cwd = TextEdit::new("/home/alice/projects/conch");
    st.launch_agents = HashSet::from([AgentKind::Claude, AgentKind::Codex]);
    st.launch_worktree = true;

    let conv_keepalive = make_conv(
        "demo-keepalive",
        "dev-linux",
        "dev-linux",
        AgentKind::Claude,
        "/home/alice/projects/conch",
        "Refactor SSH multiplex keepalive",
        "feat/ssh-keepalive",
        ConvStatus::WaitingDecision,
        ConvRole::Worker {
            orch_id: "orch-demo-1".into(),
            commander_conv_id: "demo-commander".into(),
            role: "SSH Transport".into(),
            verify_cmd: Some("cargo test --locked".into()),
            source_cwd: "/home/alice/projects/conch".into(),
            last_verify_ok: Some(true),
            last_verify_output: "52 passed; 0 failed".into(),
            last_diff_stat: "2 files changed, +34 -11".into(),
            last_report_summary: "Added adaptive ServerAliveInterval watchdog with bounded backoff.".into(),
            reported_turns: 0,
            completed_turns: 1,
        },
        vec![
            ChatItem::User {
                text: "Harden SSH multiplex keepalive for flaky mobile networks. Abort half-dead channels after 3 missed probes and reconnect with exponential backoff.".into(),
            },
            ChatItem::Thinking {
                text: "Half-dead TCP links after Wi-Fi/5G handoff keep blocking read(). Adding ServerAliveInterval=10, ServerAliveCountMax=3, plus an explicit 2s->15s retry ceiling will match iOS Conch behavior.".into(),
            },
            ChatItem::Tool {
                id: "tool-edit-1".into(),
                name: "Edit".into(),
                input: r#"{"file":"desktop/src/runtime.rs","old":"cmd.arg(\"-o\").arg(\"BatchMode=yes\")","new":"cmd.args([\"-o\",\"BatchMode=yes\",\"-o\",\"ServerAliveInterval=10\",\"-o\",\"ServerAliveCountMax=3\"])"}"#.into(),
                result: Some("@@ -118,6 +118,12 @@ fn build_ssh_command()\n   cmd.arg(\"-o\").arg(\"BatchMode=yes\");\n+  cmd.arg(\"-o\").arg(\"ServerAliveInterval=10\");\n+  cmd.arg(\"-o\").arg(\"ServerAliveCountMax=3\");\n+  cmd.arg(\"-o\").arg(\"ConnectTimeout=10\");\n   cmd.arg(\"-o\").arg(\"StrictHostKeyChecking=accept-new\");".into()),
                is_error: false,
            },
            ChatItem::Assistant {
                text: "I updated `build_ssh_command()` with 10s keepalive probes and a 3-miss deadline (30s stall detection), and wired capped 2s → 15s backoff in the reader loop. Ready to run the full test suite and commit on `feat/ssh-keepalive`.".into(),
            },
            ChatItem::Decision {
                id: "dec-demo-1".into(),
                title: "Approve command: cargo test --locked".into(),
                detail: "Run desktop unit tests inside /home/alice/projects/conch on dev-linux (worktree feat/ssh-keepalive) before reporting back to Commander.".into(),
                options: vec![
                    DecisionOption::approve("Allow once"),
                    DecisionOption::choice("Allow for conversation", "always"),
                    DecisionOption::deny("Deny"),
                ],
                raw_context: "{}".into(),
                resolved: false,
                chosen_label: None,
            },
        ],
        HashSet::from([2]),
        now_u,
        51_820,
        200_000,
        "sonnet",
    );

    let conv_commander = make_conv(
        "demo-commander",
        "mac-studio",
        "mac-studio",
        AgentKind::Agy,
        "/Users/alice/Developer/Conch",
        "Release v0.2.0 Verification",
        "main",
        ConvStatus::Running,
        ConvRole::Commander {
            orch_id: "orch-demo-1".into(),
        },
        vec![
            ChatItem::User {
                text: "Coordinate SSH keepalive hardening on dev-linux and WebGPU shader cache benchmarking on gpu-worker. Collect diff stats and tests before merging.".into(),
            },
            ChatItem::Assistant {
                text: "Dispatched two isolated git-worktree workers:\n- `dev-linux` · `feat/ssh-keepalive` (Claude Code): awaiting test approval\n- `gpu-worker` · `perf/shader-cache` (Codex): running release benchmark".into(),
            },
        ],
        HashSet::new(),
        now_u,
        64_500,
        512_000,
        "gemini-4-neon-medium",
    );

    let conv_gpu = make_conv(
        "demo-gpu",
        "gpu-worker",
        "gpu-worker",
        AgentKind::Codex,
        "/home/alice/projects/conch",
        "Add WebGPU shader cache",
        "perf/shader-cache",
        ConvStatus::Done,
        ConvRole::Worker {
            orch_id: "orch-demo-1".into(),
            commander_conv_id: "demo-commander".into(),
            role: "Render Perf".into(),
            verify_cmd: Some("cargo test --release --locked".into()),
            source_cwd: "/home/alice/projects/conch".into(),
            last_verify_ok: Some(true),
            last_verify_output: "52 passed; cold start -38%".into(),
            last_diff_stat: "3 files changed, +91 -18".into(),
            last_report_summary: "Pipeline cache cuts warm startup from 410ms to 254ms.".into(),
            reported_turns: 1,
            completed_turns: 1,
        },
        vec![
            ChatItem::User {
                text: "Persist compiled shader pipeline cache across launches and measure startup latency.".into(),
            },
            ChatItem::Assistant {
                text: "Done. Cached pipelines under `$XDG_CACHE_HOME/conch-rune/shaders` and verified on Linux x86_64: cold start unchanged, warm start dropped **38%** (410ms → 254ms). All 52 tests pass.".into(),
            },
        ],
        HashSet::new(),
        now_u,
        38_400,
        200_000,
        "gpt-5.4",
    );

    st.conversations = vec![conv_keepalive, conv_commander, conv_gpu];
    st.orchestrations = vec![Orchestration {
        id: "orch-demo-1".into(),
        title: "v0.2.0 Cross-Host Hardening".into(),
        commander_conv_id: "demo-commander".into(),
        worker_conv_ids: vec!["demo-keepalive".into(), "demo-gpu".into()],
        auto_report: true,
        pending_reports: Vec::new(),
        created_at: now_u.saturating_sub(320),
    }];

    let demo_room = DiscussionRoom {
        id: "room-demo-1".into(),
        topic: "Architecture Review · SSH Multiplexing & Cross-Device Sync".into(),
        cwd: "/home/alice/projects/conch".into(),
        mode: RoomScheduleMode::FreePass,
        read_only_guard: true,
        max_turns: 12,
        agent_turns_used: 3,
        status: RoomStatus::Finished,
        end_reason: "Consensus reached — all participants passed".into(),
        participants: vec![
            RoomParticipant {
                id: "p-claude".into(),
                alias: "Architect".into(),
                host_id: "mac-studio".into(),
                host_name: "mac-studio".into(),
                kind: AgentKind::Claude,
                cwd: "/Users/alice/Developer/Conch".into(),
                persona: "Protocol & mobile UX".into(),
                session_id: Some("room-s-1".into()),
                last_seen_idx: 3,
                responded_at_len: Some(3),
                status: ParticipantStatus::Passed,
                tokens_used: 18_420,
            },
            RoomParticipant {
                id: "p-codex".into(),
                alias: "Systems".into(),
                host_id: "gpu-worker".into(),
                host_name: "gpu-worker".into(),
                kind: AgentKind::Codex,
                cwd: "/home/alice/projects/conch".into(),
                persona: "Linux transport & concurrency".into(),
                session_id: Some("room-s-2".into()),
                last_seen_idx: 3,
                responded_at_len: Some(3),
                status: ParticipantStatus::Passed,
                tokens_used: 15_910,
            },
            RoomParticipant {
                id: "p-agy".into(),
                alias: "Reviewer".into(),
                host_id: "dev-linux".into(),
                host_name: "dev-linux".into(),
                kind: AgentKind::Agy,
                cwd: "/home/alice/projects/conch".into(),
                persona: "Security & failure modes".into(),
                session_id: Some("room-s-3".into()),
                last_seen_idx: 3,
                responded_at_len: Some(3),
                status: ParticipantStatus::Passed,
                tokens_used: 12_380,
            },
        ],
        messages: vec![
            RoomMessage {
                id: 1,
                speaker_id: "user".into(),
                speaker_name: "alice".into(),
                speaker_kind: None,
                host_name: "mac-studio".into(),
                is_user: true,
                is_summary: false,
                is_system: false,
                activities: Vec::new(),
                expanded_activities: false,
                text: "How should iOS and Linux desktop stay perfectly in sync when approving a tool call over flaky cellular networks without adding any relay server?".into(),
                ts: now_u.saturating_sub(240),
                streaming: false,
            },
            RoomMessage {
                id: 2,
                speaker_id: "p-claude".into(),
                speaker_name: "Architect".into(),
                speaker_kind: Some(AgentKind::Claude),
                host_name: "mac-studio".into(),
                is_user: false,
                is_summary: false,
                is_system: false,
                activities: Vec::new(),
                expanded_activities: false,
                text: "Keep the remote `~/.conch/runs/<id>/out` log as the single source of truth. Both clients append identical `control_response` envelopes to the `in` FIFO and mark the request ID resolved as soon as the echo arrives on the byte-offset stream. Zero central broker required.".into(),
                ts: now_u.saturating_sub(180),
                streaming: false,
            },
            RoomMessage {
                id: 3,
                speaker_id: "p-codex".into(),
                speaker_name: "Systems".into(),
                speaker_kind: Some(AgentKind::Codex),
                host_name: "gpu-worker".into(),
                is_user: false,
                is_summary: false,
                is_system: false,
                activities: Vec::new(),
                expanded_activities: false,
                text: "@Architect Agreed. Pair that with `ServerAliveInterval=10` and `ServerAliveCountMax=3` so half-dead SSH channels fail fast instead of stalling FIFO writes. Let `conch-rune --headless` expose the same control socket over SSH for iPhone orchestration.".into(),
                ts: now_u.saturating_sub(120),
                streaming: false,
            },
        ],
        summary: "Consensus: Treat `~/.conch/runs/<id>/out` as the canonical append-only log, emit identical `control_response` frames from iOS and desktop over SSH, and bound stall detection to 30s with keepalive probes.".into(),
        proposed_actions: vec![
            ProposedAction {
                text: "Add ServerAliveInterval=10 & CountMax=3 to desktop SSH transport".into(),
                checked: true,
            },
            ProposedAction {
                text: "Verify cross-device approval clearing via `conch-rune --headless`".into(),
                checked: true,
            },
            ProposedAction {
                text: "Publish unsigned iOS IPA + 6 desktop binaries on v0.2.0 tag".into(),
                checked: false,
            },
        ],
        project_memory_context: None,
        input: TextEdit::new(""),
        next_turn_cursor: 0,
        priority_queue: Vec::new(),
        created_at: now_u.saturating_sub(300),
    };

    st.rooms = vec![demo_room];
    st.active_room_id = Some("room-demo-1".into());

    match screen {
        DemoScreen::Hub => {
            st.layout = WorkspaceLayout::Fleet;
            st.root_pane = PaneNode::leaf(1, None);
            st.focused_pane_id = 1;
        }
        DemoScreen::Chat => {
            st.layout = WorkspaceLayout::Workspace;
            st.root_pane = PaneNode::leaf(1, Some("demo-keepalive".into()));
            st.focused_pane_id = 1;
        }
        DemoScreen::Room => {
            st.layout = WorkspaceLayout::Room;
            st.active_room_id = Some("room-demo-1".into());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn demo_screens_populate_cleanly_without_private_data() {
        for screen in [DemoScreen::Hub, DemoScreen::Chat, DemoScreen::Room] {
            let mut st = State::new(None);
            populate_demo_state(&mut st, screen);
            assert_eq!(st.hosts.len(), 4);
            assert_eq!(st.conversations.len(), 3);
            assert_eq!(st.rooms.len(), 1);
            for h in &st.hosts {
                assert!(!h.display_name.contains("jianghu"));
                assert!(!h.ssh_hostname.contains("ts.net"));
                assert!(!h.home_dir.contains("jianghu"));
            }
            match screen {
                DemoScreen::Hub => assert_eq!(st.layout, WorkspaceLayout::Fleet),
                DemoScreen::Chat => {
                    assert_eq!(st.layout, WorkspaceLayout::Workspace);
                    assert_eq!(st.root_pane.conv_of_pane(1), Some("demo-keepalive"));
                }
                DemoScreen::Room => {
                    assert_eq!(st.layout, WorkspaceLayout::Room);
                    assert_eq!(st.active_room_id.as_deref(), Some("room-demo-1"));
                }
            }
        }
    }
}
