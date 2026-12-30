//! 控制面请求分发器（总控编排 / 讨论室 / 跨端元数据同步 / Worker 生命周期）。

use serde_json::{Value, json};
use tokio::sync::oneshot;

use crate::model::{AgentKind, ConvRole, ConvStatus};
use crate::room::RoomStatus;
use crate::{StateHandle, runtime};
use super::{CtlRequest, CtlResponse};

fn param_opt(params: &Value, key: &str) -> Option<String> {
    params
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

fn param_str(params: &Value, key: &str) -> String {
    param_opt(params, key).unwrap_or_default()
}

pub(super) async fn dispatch_request(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    match req.action.as_str() {
        "ping" => CtlResponse::ok(json!({ "status": "ok", "service": "conch-rune-ctl" })),
        "hosts" => handle_hosts(handle).await,
        "spawn" | "send" | "status" | "report" | "diff" | "merge" | "stop" | "close" => {
            handle_worker_action(handle, req).await
        }
        "orch-list" | "orch-start" => handle_orch_action(handle, req).await,
        "room-list" | "room-start" | "room-detail" | "room-say" | "room-action" => {
            handle_room_action(handle, req).await
        }
        "sync-pull" | "sync-meta" => handle_sync_action(handle, req).await,
        other => CtlResponse::err(format!("未知操作：{other}")),
    }
}

async fn handle_hosts(handle: StateHandle) -> CtlResponse {
    let (tx, rx) = oneshot::channel();
    handle.update(move |st, _| {
        let hosts: Vec<Value> = st
            .hosts
            .iter()
            .map(|h| {
                let agents: Vec<&str> = h.available_agents().into_iter().map(|k| k.cli_name()).collect();
                json!({
                    "id": h.id,
                    "name": h.display_name,
                    "is_local": h.is_local,
                    "online": h.online,
                    "home": h.home_dir,
                    "agents": agents,
                })
            })
            .collect();
        let _ = tx.send(CtlResponse::ok(json!({ "hosts": hosts })));
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_worker_action(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    match req.action.as_str() {
        "spawn" => handle_worker_spawn(handle, req).await,
        "send" => handle_worker_send(handle, req).await,
        "status" => handle_worker_status(handle, req).await,
        "report" => handle_worker_report(handle, req).await,
        "diff" => handle_worker_diff(handle, req).await,
        "merge" => handle_worker_merge(handle, req).await,
        "stop" | "close" => handle_worker_stop_or_close(handle, req).await,
        other => CtlResponse::err(format!("未知操作：{other}")),
    }
}

async fn handle_worker_spawn(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let agent_s = req.params.get("agent").and_then(Value::as_str).unwrap_or("claude");
    let Some(kind) = AgentKind::from_str_loose(agent_s) else {
        return CtlResponse::err(format!("未知代理类型：{agent_s}（支持 claude/codex/agy/freehand/dsh）"));
    };
    let task = param_str(&req.params, "task");
    if task.is_empty() {
        return CtlResponse::err("缺少必填参数 task");
    }
    let host_id = param_opt(&req.params, "host");
    let cwd = param_opt(&req.params, "cwd");
    let role = param_str(&req.params, "role");
    let worktree = req.params.get("worktree").and_then(Value::as_bool).unwrap_or(true);
    let verify_cmd = param_opt(&req.params, "verify_cmd").or_else(|| param_opt(&req.params, "verify"));
    let orch_id = req.orch_id.or_else(|| param_opt(&req.params, "orch_id"));

    let (tx, rx) = oneshot::channel();
    handle.update(move |st, ui_tx| {
        ui_tx.instant();
        match st.spawn_orchestrated_worker(orch_id.as_deref(), host_id, kind, cwd, role, task, worktree, verify_cmd) {
            Ok(info) => {
                let _ = tx.send(CtlResponse::ok(info));
            }
            Err(e) => {
                let _ = tx.send(CtlResponse::err(e));
            }
        }
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_worker_send(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let worker_id = param_str(&req.params, "worker_id");
    let message = param_opt(&req.params, "message")
        .or_else(|| param_opt(&req.params, "task"))
        .unwrap_or_default();
    if worker_id.is_empty() || message.is_empty() {
        return CtlResponse::err("缺少必填参数 worker_id 或 message");
    }
    let (tx, rx) = oneshot::channel();
    handle.update(move |st, ui_tx| {
        ui_tx.instant();
        match st.send_to_worker(&worker_id, message) {
            Ok(info) => {
                let _ = tx.send(CtlResponse::ok(info));
            }
            Err(e) => {
                let _ = tx.send(CtlResponse::err(e));
            }
        }
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_worker_status(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let worker_id = param_opt(&req.params, "worker_id");
    let orch_id = req.orch_id.or_else(|| param_opt(&req.params, "orch_id"));
    let (tx, rx) = oneshot::channel();
    handle.update(move |st, _| {
        let workers: Vec<Value> = st
            .conversations
            .iter()
            .filter(|c| {
                if let Some(wid) = worker_id.as_deref() {
                    return c.id == wid;
                }
                match (&c.role, orch_id.as_deref()) {
                    (ConvRole::Worker { orch_id: oid, .. }, Some(target)) => oid == target,
                    (ConvRole::Worker { .. }, None) => true,
                    _ => false,
                }
            })
            .map(|c| {
                let (role_name, verify_ok, verify_cmd) = match &c.role {
                    ConvRole::Worker { role, last_verify_ok, verify_cmd, .. } => {
                        (role.as_str(), *last_verify_ok, verify_cmd.as_deref())
                    }
                    _ => ("", None, None),
                };
                let eff = c.effective_usage();
                json!({
                    "worker_id": c.id,
                    "host": c.host_id,
                    "agent": c.kind.cli_name(),
                    "role": role_name,
                    "status": c.status.label(),
                    "active": c.status.is_active(),
                    "cwd": c.cwd,
                    "worktree_branch": c.worktree_branch,
                    "verify_cmd": verify_cmd,
                    "verify_ok": verify_ok,
                    "last_turn_secs": c.last_turn_secs,
                    "tokens": eff.total_context_tokens(),
                    "latest": c.latest_summary(),
                })
            })
            .collect();
        let _ = tx.send(CtlResponse::ok(json!({ "workers": workers })));
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_worker_report(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let worker_id = param_str(&req.params, "worker_id");
    if worker_id.is_empty() {
        return CtlResponse::err("缺少必填参数 worker_id");
    }
    let (tx, rx) = oneshot::channel();
    handle.update(move |st, _| {
        let Some(c) = st.conversations.iter().find(|x| x.id == worker_id) else {
            let _ = tx.send(CtlResponse::err(format!("未找到 Worker：{worker_id}")));
            return;
        };
        let (role_name, verify_ok, verify_out, diff_stat, cached_summary) = match &c.role {
            ConvRole::Worker {
                role,
                last_verify_ok,
                last_verify_output,
                last_diff_stat,
                last_report_summary,
                ..
            } => (
                role.as_str(),
                *last_verify_ok,
                last_verify_output.as_str(),
                last_diff_stat.as_str(),
                last_report_summary.as_str(),
            ),
            _ => ("", None, "", "", ""),
        };
        let summary = if cached_summary.is_empty() {
            c.final_assistant_summary(1200)
        } else {
            cached_summary.to_string()
        };
        let _ = tx.send(CtlResponse::ok(json!({
            "worker_id": c.id,
            "host": c.host_id,
            "agent": c.kind.cli_name(),
            "role": role_name,
            "status": c.status.label(),
            "cwd": c.cwd,
            "worktree_branch": c.worktree_branch,
            "verify_ok": verify_ok,
            "verify_output": verify_out,
            "diff_stat": diff_stat,
            "summary": summary,
        })));
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_worker_diff(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let worker_id = param_str(&req.params, "worker_id");
    let file = param_opt(&req.params, "file");
    if worker_id.is_empty() {
        return CtlResponse::err("缺少必填参数 worker_id");
    }
    let (tx, rx) = oneshot::channel();
    let wid_q = worker_id.clone();
    handle.update(move |st, _| {
        if let Some(c) = st.conversations.iter().find(|x| x.id == wid_q) {
            let _ = tx.send(Ok((c.host_id.clone(), c.cwd.clone())));
        } else {
            let _ = tx.send(Err(format!("未找到 Worker：{wid_q}")));
        }
    });
    match rx.await {
        Ok(Ok((host_id, cwd))) => match runtime::capture_worker_diff(&host_id, &cwd, file.as_deref()).await {
            Ok(diff) => CtlResponse::ok(json!({ "worker_id": worker_id, "diff": diff })),
            Err(e) => CtlResponse::err(e),
        },
        Ok(Err(e)) => CtlResponse::err(e),
        Err(_) => CtlResponse::err("主线程未响应"),
    }
}

async fn handle_worker_merge(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let worker_id = param_str(&req.params, "worker_id");
    if worker_id.is_empty() {
        return CtlResponse::err("缺少必填参数 worker_id");
    }
    let (tx, rx) = oneshot::channel();
    let wid_q = worker_id.clone();
    handle.update(move |st, _| {
        let Some(c) = st.conversations.iter().find(|x| x.id == wid_q) else {
            let _ = tx.send(Err(format!("未找到 Worker：{wid_q}")));
            return;
        };
        if c.worktree_branch.is_empty() {
            let _ = tx.send(Err("该 Worker 未使用隔离 Worktree 分支，无需合并".into()));
            return;
        }
        let src_cwd = match &c.role {
            ConvRole::Worker { source_cwd, .. } if !source_cwd.is_empty() => source_cwd.clone(),
            _ => c.cwd.clone(),
        };
        let _ = tx.send(Ok((
            c.host_id.clone(),
            src_cwd,
            c.cwd.clone(),
            c.worktree_branch.clone(),
        )));
    });
    match rx.await {
        Ok(Ok((host_id, src_cwd, wt_cwd, branch))) => {
            match runtime::merge_worker_branch(&host_id, &src_cwd, &wt_cwd, &branch).await {
                Ok((merged, detail)) => {
                    let wid_notice = worker_id.clone();
                    let note = if merged {
                        format!("已通过总控审核并合并分支 `{branch}` 至主工作区")
                    } else {
                        format!("合并分支 `{branch}` 发生冲突，请处理：\n{detail}")
                    };
                    handle.update(move |st, ui_tx| {
                        ui_tx.instant();
                        if let Some(c) = st.conversations.iter_mut().find(|x| x.id == wid_notice) {
                            c.items.push(crate::model::ChatItem::Notice { text: note });
                        }
                    });
                    CtlResponse::ok(json!({
                        "worker_id": worker_id,
                        "branch": branch,
                        "merged": merged,
                        "output": detail,
                    }))
                }
                Err(e) => CtlResponse::err(e),
            }
        }
        Ok(Err(e)) => CtlResponse::err(e),
        Err(_) => CtlResponse::err("主线程未响应"),
    }
}

async fn handle_worker_stop_or_close(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let worker_id = param_str(&req.params, "worker_id");
    let do_close = req.action == "close";
    if worker_id.is_empty() {
        return CtlResponse::err("缺少必填参数 worker_id");
    }
    let (tx, rx) = oneshot::channel();
    handle.update(move |st, ui_tx| {
        ui_tx.instant();
        if do_close {
            st.close_conversation(&worker_id);
            let _ = tx.send(CtlResponse::ok(json!({ "worker_id": worker_id, "closed": true })));
        } else if let Some(c) = st.conversations.iter().find(|x| x.id == worker_id) {
            if let Some(h) = st.handle.clone() {
                runtime::stop_conversation(
                    h,
                    c.id.clone(),
                    c.host_id.clone(),
                    c.remote_pid,
                    c.run_dir.clone(),
                );
            }
            let _ = tx.send(CtlResponse::ok(json!({ "worker_id": worker_id, "stopped": true })));
        } else {
            let _ = tx.send(CtlResponse::err(format!("未找到 Worker：{worker_id}")));
        }
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_orch_action(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    match req.action.as_str() {
        "orch-list" => {
            let (tx, rx) = oneshot::channel();
            handle.update(move |st, _| {
                let list: Vec<Value> = st
                    .orchestrations
                    .iter()
                    .map(|o| {
                        let cmd = st.conversations.iter().find(|c| c.id == o.commander_conv_id);
                        let workers: Vec<Value> = o
                            .worker_conv_ids
                            .iter()
                            .filter_map(|wid| st.conversations.iter().find(|c| c.id == *wid))
                            .map(|w| {
                                let (role_name, verify_ok) = match &w.role {
                                    ConvRole::Worker { role, last_verify_ok, .. } => (role.as_str(), *last_verify_ok),
                                    _ => ("", None),
                                };
                                json!({
                                    "conv_id": w.id,
                                    "title": w.display_title(),
                                    "role": role_name,
                                    "host_id": w.host_id,
                                    "host_name": w.host_name,
                                    "agent": w.kind.cli_name(),
                                    "cwd": w.cwd,
                                    "status": w.status.label(),
                                    "active": w.status.is_active(),
                                    "waiting": w.status == ConvStatus::WaitingDecision,
                                    "worktree_branch": w.worktree_branch,
                                    "run_dir": w.run_dir,
                                    "session_id": w.session_id,
                                    "verify_ok": verify_ok,
                                    "latest": w.latest_summary(),
                                })
                            })
                            .collect();
                        json!({
                            "id": o.id,
                            "title": o.title,
                            "created_at": o.created_at,
                            "commander_conv_id": o.commander_conv_id,
                            "commander_host": cmd.map(|c| c.host_id.as_str()).unwrap_or("local"),
                            "commander_host_name": cmd.map(|c| c.host_name.as_str()).unwrap_or("local"),
                            "commander_agent": cmd.map(|c| c.kind.cli_name()).unwrap_or("agy"),
                            "commander_cwd": cmd.map(|c| c.cwd.as_str()).unwrap_or("~"),
                            "commander_status": cmd.map(|c| c.status.label()).unwrap_or("已结束"),
                            "commander_active": cmd.map(|c| c.status.is_active()).unwrap_or(false),
                            "commander_waiting": cmd.map(|c| c.status == ConvStatus::WaitingDecision).unwrap_or(false),
                            "commander_run_dir": cmd.and_then(|c| c.run_dir.as_deref()),
                            "commander_session_id": cmd.and_then(|c| c.session_id.as_deref()),
                            "commander_latest": cmd.map(|c| c.latest_summary()).unwrap_or_default(),
                            "workers": workers,
                        })
                    })
                    .collect();
                let _ = tx.send(CtlResponse::ok(json!({ "orchestrations": list })));
            });
            rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
        }
        "orch-start" => {
            let goal = param_opt(&req.params, "goal")
                .or_else(|| param_opt(&req.params, "task"))
                .unwrap_or_default();
            if goal.is_empty() {
                return CtlResponse::err("缺少必填参数 goal");
            }
            let host_id = param_opt(&req.params, "host").unwrap_or_else(|| "local".to_string());
            let agent_s = req.params.get("agent").and_then(Value::as_str).unwrap_or("agy");
            let Some(kind) = AgentKind::from_str_loose(agent_s) else {
                return CtlResponse::err(format!("未知代理类型：{agent_s}"));
            };
            let cwd = param_opt(&req.params, "cwd").unwrap_or_else(|| "~".to_string());

            let (tx, rx) = oneshot::channel();
            handle.update(move |st, ui_tx| {
                ui_tx.instant();
                match st.launch_commander_session(host_id, kind, cwd, goal) {
                    Some(cmd_id) => {
                        let oid = st
                            .orchestrations
                            .iter()
                            .find(|o| o.commander_conv_id == cmd_id)
                            .map(|o| o.id.clone())
                            .unwrap_or_default();
                        let _ = tx.send(CtlResponse::ok(json!({
                            "orch_id": oid,
                            "commander_conv_id": cmd_id,
                        })));
                    }
                    None => {
                        let _ = tx.send(CtlResponse::err("启动总控指挥官失败"));
                    }
                }
            });
            rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
        }
        other => CtlResponse::err(format!("未知操作：{other}")),
    }
}

async fn handle_room_action(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    match req.action.as_str() {
        "room-list" => handle_room_list(handle).await,
        "room-start" => handle_room_start(handle, req).await,
        "room-detail" => handle_room_detail(handle, req).await,
        "room-say" => handle_room_say(handle, req).await,
        "room-action" => handle_room_op(handle, req).await,
        other => CtlResponse::err(format!("未知操作：{other}")),
    }
}

async fn handle_room_list(handle: StateHandle) -> CtlResponse {
    let (tx, rx) = oneshot::channel();
    handle.update(move |st, _| {
        let list: Vec<Value> = st
            .rooms
            .iter()
            .map(|r| {
                let parts: Vec<Value> = r
                    .participants
                    .iter()
                    .map(|p| {
                        json!({
                            "id": p.id,
                            "alias": p.alias,
                            "agent": p.kind.cli_name(),
                            "host_name": p.host_name,
                            "status": p.status.label(),
                        })
                    })
                    .collect();
                json!({
                    "id": r.id,
                    "topic": r.topic,
                    "cwd": r.cwd,
                    "status": r.status.label(),
                    "active": r.status.is_active(),
                    "mode": r.mode.label(),
                    "read_only": r.read_only_guard,
                    "turns_used": r.agent_turns_used,
                    "max_turns": r.max_turns,
                    "msg_count": r.public_msg_count(),
                    "has_summary": !r.summary.trim().is_empty(),
                    "end_reason": r.end_reason,
                    "created_at": r.created_at,
                    "participants": parts,
                })
            })
            .collect();
        let _ = tx.send(CtlResponse::ok(json!({ "rooms": list })));
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_room_start(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let topic = param_str(&req.params, "topic");
    if topic.is_empty() {
        return CtlResponse::err("缺少必填参数 topic");
    }
    let cwd = param_opt(&req.params, "cwd").unwrap_or_else(|| "~".to_string());
    let preset = param_opt(&req.params, "preset");
    let read_only = req.params.get("read_only").and_then(Value::as_bool);

    let (tx, rx) = oneshot::channel();
    handle.update(move |st, ui_tx| {
        ui_tx.instant();
        if let Some(pname) = preset.as_deref() {
            st.apply_team_preset(pname);
        }
        if let Some(ro) = read_only {
            st.room_draft.read_only_guard = ro;
        }
        st.room_draft.cwd = rune::TextEdit::new(&cwd);
        st.room_draft.topic = rune::TextEdit::new(&topic);
        match st.launch_discussion_room() {
            Some(rid) => {
                let _ = tx.send(CtlResponse::ok(json!({ "room_id": rid })));
            }
            None => {
                let _ = tx.send(CtlResponse::err("启动讨论室失败（需至少 2 名启用代理）"));
            }
        }
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_room_detail(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let room_id = param_str(&req.params, "room_id");
    if room_id.is_empty() {
        return CtlResponse::err("缺少必填参数 room_id");
    }
    let (tx, rx) = oneshot::channel();
    handle.update(move |st, _| {
        let Some(r) = st.rooms.iter().find(|x| x.id == room_id) else {
            let _ = tx.send(CtlResponse::err(format!("未找到讨论室：{room_id}")));
            return;
        };
        let participants: Vec<Value> = r
            .participants
            .iter()
            .map(|p| {
                json!({
                    "id": p.id,
                    "alias": p.alias,
                    "agent": p.kind.cli_name(),
                    "host_name": p.host_name,
                    "status": p.status.label(),
                })
            })
            .collect();
        let messages: Vec<Value> = r
            .messages
            .iter()
            .map(|m| {
                json!({
                    "id": m.id,
                    "speaker_name": m.speaker_name,
                    "speaker_agent": m.speaker_kind.map(|k| k.cli_name()),
                    "host_name": m.host_name,
                    "is_user": m.is_user,
                    "is_summary": m.is_summary,
                    "is_system": m.is_system,
                    "text": m.text,
                    "ts": m.ts,
                    "streaming": m.streaming,
                })
            })
            .collect();
        let actions: Vec<Value> = r
            .proposed_actions
            .iter()
            .map(|a| json!({ "text": a.text, "checked": a.checked }))
            .collect();
        let _ = tx.send(CtlResponse::ok(json!({
            "id": r.id,
            "topic": r.topic,
            "cwd": r.cwd,
            "status": r.status.label(),
            "active": r.status.is_active(),
            "paused": r.status == RoomStatus::Paused,
            "mode": r.mode.label(),
            "read_only": r.read_only_guard,
            "turns_used": r.agent_turns_used,
            "max_turns": r.max_turns,
            "end_reason": r.end_reason,
            "summary": r.summary,
            "participants": participants,
            "messages": messages,
            "proposed_actions": actions,
        })));
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_room_say(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let room_id = param_str(&req.params, "room_id");
    let message = param_str(&req.params, "message");
    if room_id.is_empty() || message.is_empty() {
        return CtlResponse::err("缺少必填参数 room_id 或 message");
    }
    let (tx, rx) = oneshot::channel();
    handle.update(move |st, ui_tx| {
        ui_tx.instant();
        if let Some(r) = st.rooms.iter_mut().find(|x| x.id == room_id) {
            r.input = rune::TextEdit::new(&message);
            st.send_room_user_message(&room_id);
            let _ = tx.send(CtlResponse::ok(json!({ "room_id": room_id, "sent": true })));
        } else {
            let _ = tx.send(CtlResponse::err(format!("未找到讨论室：{room_id}")));
        }
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_room_op(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    let room_id = param_str(&req.params, "room_id");
    let op = param_str(&req.params, "op");
    if room_id.is_empty() || op.is_empty() {
        return CtlResponse::err("缺少必填参数 room_id 或 op (pause/resume/summarize/handoff)");
    }
    let (tx, rx) = oneshot::channel();
    handle.update(move |st, ui_tx| {
        ui_tx.instant();
        if !st.rooms.iter().any(|x| x.id == room_id) {
            let _ = tx.send(CtlResponse::err(format!("未找到讨论室：{room_id}")));
            return;
        }
        match op.as_str() {
            "pause" => {
                if st.rooms.iter().any(|x| x.id == room_id && x.status == RoomStatus::Running) {
                    st.toggle_room_pause(&room_id);
                }
                let _ = tx.send(CtlResponse::ok(json!({ "room_id": room_id, "op": "pause" })));
            }
            "resume" => {
                if st.rooms.iter().any(|x| x.id == room_id && x.status != RoomStatus::Running) {
                    st.toggle_room_pause(&room_id);
                }
                let _ = tx.send(CtlResponse::ok(json!({ "room_id": room_id, "op": "resume" })));
            }
            "summarize" => {
                st.finish_and_summarize_room(&room_id);
                let _ = tx.send(CtlResponse::ok(json!({ "room_id": room_id, "op": "summarize" })));
            }
            "handoff" => {
                if st.rooms.iter().any(|x| x.id == room_id && x.status == RoomStatus::Summarizing) {
                    let _ = tx.send(CtlResponse::err("讨论室正在生成总结，请稍候再交接总控"));
                    return;
                }
                st.handoff_room_to_commander(&room_id);
                let oid = st.orchestrations.first().map(|o| o.id.clone()).unwrap_or_default();
                let _ = tx.send(CtlResponse::ok(json!({
                    "room_id": room_id,
                    "op": "handoff",
                    "orch_id": oid,
                })));
            }
            other => {
                let _ = tx.send(CtlResponse::err(format!("未知讨论室操作：{other}")));
            }
        }
    });
    rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
}

async fn handle_sync_action(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    match req.action.as_str() {
        "sync-pull" => {
            let (tx, rx) = oneshot::channel();
            handle.update(move |st, _| {
                let presets: Vec<Value> = st
                    .team_presets
                    .iter()
                    .map(|p| {
                        let members: Vec<Value> = p
                            .members
                            .iter()
                            .filter(|m| m.enabled)
                            .map(|m| {
                                json!({
                                    "agent": m.kind.cli_name(),
                                    "alias": m.alias,
                                    "host_id": m.host_id,
                                })
                            })
                            .collect();
                        json!({
                            "name": p.name,
                            "mode": p.mode,
                            "read_only": p.read_only_guard,
                            "max_turns": p.max_turns,
                            "members": members,
                        })
                    })
                    .collect();
                let ledger: Value = serde_json::to_value(&st.ledger.projects).unwrap_or_else(|_| json!({}));
                let pinned: Vec<&String> = st.pinned_keys.iter().collect();
                let archived: Vec<&String> = st.archived_keys.iter().collect();
                let hosts: Vec<Value> = st
                    .hosts
                    .iter()
                    .map(|h| {
                        let agents: Vec<&str> = h.available_agents().into_iter().map(|k| k.cli_name()).collect();
                        json!({
                            "id": h.id,
                            "name": h.display_name,
                            "online": h.online,
                            "agents": agents,
                            "last_cwd": st.host_last_cwd.get(&h.id).cloned().unwrap_or_else(|| "~".into()),
                        })
                    })
                    .collect();
                let _ = tx.send(CtlResponse::ok(json!({
                    "presets": presets,
                    "ledger": ledger,
                    "pinned_keys": pinned,
                    "archived_keys": archived,
                    "custom_titles": st.custom_titles,
                    "host_last_cwd": st.host_last_cwd,
                    "hosts": hosts,
                    "orch_count": st.orchestrations.len(),
                    "room_count": st.rooms.len(),
                })));
            });
            rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
        }
        "sync-meta" => {
            let pin = req.params.get("pin").and_then(Value::as_str).map(ToOwned::to_owned);
            let unpin = req.params.get("unpin").and_then(Value::as_str).map(ToOwned::to_owned);
            let rename_key = req.params.get("rename_key").and_then(Value::as_str).map(ToOwned::to_owned);
            let rename_title = req.params.get("rename_title").and_then(Value::as_str).map(ToOwned::to_owned);
            let (tx, rx) = oneshot::channel();
            handle.update(move |st, ui_tx| {
                ui_tx.instant();
                let mut changed = false;
                if let Some(k) = pin.filter(|s| !s.is_empty()) {
                    st.pinned_keys.insert(k);
                    changed = true;
                }
                if let Some(k) = unpin.filter(|s| !s.is_empty()) {
                    st.pinned_keys.remove(&k);
                    changed = true;
                }
                if let (Some(k), Some(t)) = (rename_key, rename_title) {
                    let trimmed = t.trim().to_string();
                    if !k.is_empty() && !trimmed.is_empty() {
                        st.custom_titles.insert(k, trimmed);
                        changed = true;
                    }
                }
                if changed {
                    st.save_ui_prefs();
                }
                let _ = tx.send(CtlResponse::ok(json!({ "updated": changed })));
            });
            rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
        }
        other => CtlResponse::err(format!("未知操作：{other}")),
    }
}
