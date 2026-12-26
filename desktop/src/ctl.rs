//! Conch-Rune 本地控制面（Unix Domain Socket）+ `conch-rune ctl` CLI + `conch-rune mcp` stdio 桥。
//!
//! 职责：
//! - 桌面端启动时自动监听 `~/.conch/rune-ctl-<pid>.sock`（并维护 `~/.conch/rune-ctl.sock` 软链），
//!   让任意总控代理（Agy / Claude Code / Codex / Freehand / Dsh，本机或通过 SSH `-R` 反向转发的远端）
//!   以统一协议派发隔离 Worker、查看精炼战报、按需审查 Diff、打回修改或合并分支。
//! - 同一二进制支持：
//!   - `conch-rune ctl <subcmd> ...`：零配置、跨代理通吃的命令通道（通过 `$CONCH_CTL_SOCK` / `$CONCH_ORCH_ID` 自动鉴权）；
//!   - `conch-rune mcp`：标准 JSON-RPC 2.0 MCP stdio 桥，将强 Schema 编排工具透传到本地控制面。

use std::io::{BufRead, Write};
#[cfg(not(unix))]
use std::net::TcpStream as StdTcpStream;
#[cfg(unix)]
use std::os::unix::net::UnixStream as StdUnixStream;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
#[cfg(not(unix))]
use tokio::net::TcpListener;
#[cfg(unix)]
use tokio::net::UnixListener;
use tokio::sync::oneshot;

use crate::StateHandle;
use crate::model::{AgentKind, ConvRole};
use crate::room::RoomStatus;
use crate::runtime;

static CONTROL_SOCKET_PATH: OnceLock<PathBuf> = OnceLock::new();

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CtlRequest {
    pub action: String,
    #[serde(default)]
    pub orch_id: Option<String>,
    #[serde(default)]
    pub params: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CtlResponse {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

impl CtlResponse {
    pub fn ok(data: Value) -> Self {
        Self { ok: true, data: Some(data), error: None }
    }

    pub fn err(msg: impl Into<String>) -> Self {
        Self { ok: false, data: None, error: Some(msg.into()) }
    }
}

/// 当前桌面端实例的控制面 Unix Socket 路径（未启动时回退 `~/.conch/rune-ctl.sock`）。
pub fn current_socket_path() -> PathBuf {
    if let Some(p) = CONTROL_SOCKET_PATH.get() {
        return p.clone();
    }
    default_socket_path()
}

pub fn default_socket_path() -> PathBuf {
    if let Ok(env_p) = std::env::var("CONCH_CTL_SOCK") {
        let trimmed = env_p.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    runtime::home_dir().join(".conch").join("rune-ctl.sock")
}

pub fn headless_socket_path() -> PathBuf {
    runtime::home_dir().join(".conch").join("rune-ctl-headless.sock")
}

/// GUI 退出时若独立无头守护存活，将 `~/.conch/rune-ctl.sock` 平滑切回无头守护。
pub fn restore_headless_symlink_if_alive() {
    let hs = headless_socket_path();
    #[cfg(unix)]
    if StdUnixStream::connect(&hs).is_ok() {
        let latest = default_socket_path();
        if latest != hs {
            let _ = std::fs::remove_file(&latest);
            let _ = std::os::unix::fs::symlink(&hs, &latest);
        }
    }
    #[cfg(not(unix))]
    if let Ok(addr) = std::fs::read_to_string(&hs) {
        let addr = addr.trim();
        if !addr.is_empty() && StdTcpStream::connect(addr).is_ok() {
            let latest = default_socket_path();
            if latest != hs {
                let _ = std::fs::write(&latest, addr);
            }
        }
    }
}

/// 启动本机控制面监听服务（GUI 模式默认入口）。
pub fn start_control_server(handle: StateHandle) -> PathBuf {
    start_control_server_ex(handle, false)
}

/// 启动控制面监听：`headless == true` 绑定固定 `rune-ctl-headless.sock`（仅在无存活 GUI 时更新默认指针），
/// `headless == false` 绑定 `rune-ctl-<pid>.sock` 并接管默认指针，确保桌面端与无头守护零冲突共存。
pub fn start_control_server_ex(handle: StateHandle, headless: bool) -> PathBuf {
    let dir = runtime::home_dir().join(".conch");
    let _ = std::fs::create_dir_all(&dir);
    let sock_path = if headless {
        dir.join("rune-ctl-headless.sock")
    } else {
        dir.join(format!("rune-ctl-{}.sock", std::process::id()))
    };
    let latest_link = dir.join("rune-ctl.sock");
    let _ = std::fs::remove_file(&sock_path);
    let _ = CONTROL_SOCKET_PATH.set(sock_path.clone());

    let sock_for_task = sock_path.clone();
    runtime::spawn_bg(async move {
        #[cfg(unix)]
        {
            let Ok(listener) = UnixListener::bind(&sock_for_task) else {
                return;
            };
            // 无头模式下：若已有存活 GUI 控制面正在服务，不抢占 rune-ctl.sock；否则自动指向无头 socket
            let gui_alive = headless && StdUnixStream::connect(&latest_link).is_ok();
            if !gui_alive {
                let _ = std::fs::remove_file(&latest_link);
                let _ = std::os::unix::fs::symlink(&sock_for_task, &latest_link);
            }

            loop {
                let Ok((stream, _)) = listener.accept().await else {
                    continue;
                };
                let h = handle.clone();
                tokio::spawn(async move {
                    let (reader, mut writer) = stream.into_split();
                    let mut lines = BufReader::new(reader).lines();
                    while let Ok(Some(line)) = lines.next_line().await {
                        let trimmed = line.trim();
                        if trimmed.is_empty() {
                            continue;
                        }
                        let resp = match serde_json::from_str::<CtlRequest>(trimmed) {
                            Ok(req) => dispatch_request(h.clone(), req).await,
                            Err(e) => CtlResponse::err(format!("无效请求 JSON：{e}")),
                        };
                        let mut out = serde_json::to_string(&resp).unwrap_or_else(|_| r#"{"ok":false,"error":"encode"}"#.into());
                        out.push('\n');
                        if writer.write_all(out.as_bytes()).await.is_err() {
                            break;
                        }
                    }
                });
            }
        }
        #[cfg(not(unix))]
        {
            let Ok(listener) = TcpListener::bind("127.0.0.1:0").await else {
                return;
            };
            let Ok(local_addr) = listener.local_addr() else {
                return;
            };
            let addr_str = local_addr.to_string();
            let _ = std::fs::write(&sock_for_task, &addr_str);
            let gui_alive = headless
                && std::fs::read_to_string(&latest_link)
                    .ok()
                    .map(|a| StdTcpStream::connect(a.trim()).is_ok())
                    .unwrap_or(false);
            if !gui_alive {
                let _ = std::fs::write(&latest_link, &addr_str);
            }

            loop {
                let Ok((stream, _)) = listener.accept().await else {
                    continue;
                };
                let h = handle.clone();
                tokio::spawn(async move {
                    let (reader, mut writer) = stream.into_split();
                    let mut lines = BufReader::new(reader).lines();
                    while let Ok(Some(line)) = lines.next_line().await {
                        let trimmed = line.trim();
                        if trimmed.is_empty() {
                            continue;
                        }
                        let resp = match serde_json::from_str::<CtlRequest>(trimmed) {
                            Ok(req) => dispatch_request(h.clone(), req).await,
                            Err(e) => CtlResponse::err(format!("无效请求 JSON：{e}")),
                        };
                        let mut out = serde_json::to_string(&resp).unwrap_or_else(|_| r#"{"ok":false,"error":"encode"}"#.into());
                        out.push('\n');
                        if writer.write_all(out.as_bytes()).await.is_err() {
                            break;
                        }
                    }
                });
            }
        }
    });

    sock_path
}

async fn dispatch_request(handle: StateHandle, req: CtlRequest) -> CtlResponse {
    match req.action.as_str() {
        "ping" => CtlResponse::ok(json!({ "status": "ok", "service": "conch-rune-ctl" })),
        "hosts" => {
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
                            "active_runs": h.active_runs.len(),
                        })
                    })
                    .collect();
                let _ = tx.send(CtlResponse::ok(json!({ "hosts": hosts })));
            });
            rx.await.unwrap_or_else(|_| CtlResponse::err("主线程未响应"))
        }
        "spawn" => {
            let agent_s = req.params.get("agent").and_then(Value::as_str).unwrap_or("claude");
            let Some(kind) = AgentKind::from_str_loose(agent_s) else {
                return CtlResponse::err(format!("未知代理类型：{agent_s}（支持 claude/codex/agy/freehand/dsh）"));
            };
            let task = req
                .params
                .get("task")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            if task.is_empty() {
                return CtlResponse::err("缺少必填参数 task");
            }
            let host_id = req
                .params
                .get("host")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            let cwd = req
                .params
                .get("cwd")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            let role = req
                .params
                .get("role")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            let worktree = req.params.get("worktree").and_then(Value::as_bool).unwrap_or(true);
            let verify_cmd = req
                .params
                .get("verify_cmd")
                .or_else(|| req.params.get("verify"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            let orch_id = req
                .orch_id
                .or_else(|| req.params.get("orch_id").and_then(Value::as_str).map(ToOwned::to_owned));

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
        "send" => {
            let worker_id = req
                .params
                .get("worker_id")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            let message = req
                .params
                .get("message")
                .or_else(|| req.params.get("task"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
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
        "status" => {
            let worker_id = req
                .params
                .get("worker_id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
            let orch_id = req
                .orch_id
                .or_else(|| req.params.get("orch_id").and_then(Value::as_str).map(ToOwned::to_owned));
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
        "report" => {
            let worker_id = req
                .params
                .get("worker_id")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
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
        "diff" => {
            let worker_id = req
                .params
                .get("worker_id")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            let file = req
                .params
                .get("file")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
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
                Ok(Ok((host_id, cwd))) => {
                    let out = runtime::capture_worker_diff(&host_id, &cwd, file.as_deref()).await;
                    match out {
                        Ok(diff) => CtlResponse::ok(json!({ "worker_id": worker_id, "diff": diff })),
                        Err(e) => CtlResponse::err(e),
                    }
                }
                Ok(Err(e)) => CtlResponse::err(e),
                Err(_) => CtlResponse::err("主线程未响应"),
            }
        }
        "merge" => {
            let worker_id = req
                .params
                .get("worker_id")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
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
        "stop" | "close" => {
            let worker_id = req
                .params
                .get("worker_id")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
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
                            c.is_attached,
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
                                    "waiting": w.status == crate::model::ConvStatus::WaitingDecision,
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
                            "commander_waiting": cmd.map(|c| c.status == crate::model::ConvStatus::WaitingDecision).unwrap_or(false),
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
            let goal = req
                .params
                .get("goal")
                .or_else(|| req.params.get("task"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            if goal.is_empty() {
                return CtlResponse::err("缺少必填参数 goal");
            }
            let host_id = req
                .params
                .get("host")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("local")
                .to_string();
            let agent_s = req.params.get("agent").and_then(Value::as_str).unwrap_or("agy");
            let Some(kind) = AgentKind::from_str_loose(agent_s) else {
                return CtlResponse::err(format!("未知代理类型：{agent_s}"));
            };
            let cwd = req
                .params
                .get("cwd")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("~")
                .to_string();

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
        "room-list" => {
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
        "room-start" => {
            let topic = req
                .params
                .get("topic")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            if topic.is_empty() {
                return CtlResponse::err("缺少必填参数 topic");
            }
            let cwd = req
                .params
                .get("cwd")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("~")
                .to_string();
            let preset = req
                .params
                .get("preset")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned);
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
        "room-detail" => {
            let room_id = req
                .params
                .get("room_id")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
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
        "room-say" => {
            let room_id = req
                .params
                .get("room_id")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            let message = req
                .params
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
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
        "room-action" => {
            let room_id = req
                .params
                .get("room_id")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            let op = req
                .params
                .get("op")
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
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

/// 同步向本地控制面发送一次 JSON 请求（供 `ctl` CLI 与 `mcp` stdio 桥复用）。
/// Unix 走 Unix Domain Socket，Windows 走 127.0.0.1 本地端口文件。
pub fn send_ctl_sync(sock_path: &Path, req: &CtlRequest) -> Result<CtlResponse, String> {
    #[cfg(unix)]
    let mut stream = match StdUnixStream::connect(sock_path) {
        Ok(s) => s,
        Err(first_err) => {
            let hs = headless_socket_path();
            if sock_path != hs {
                if let Ok(s) = StdUnixStream::connect(&hs) {
                    let _ = std::fs::remove_file(sock_path);
                    let _ = std::os::unix::fs::symlink(&hs, sock_path);
                    s
                } else {
                    return Err(format!("无法连接 Conch-Rune 控制面（{}）：{first_err}", sock_path.display()));
                }
            } else {
                return Err(format!("无法连接 Conch-Rune 控制面（{}）：{first_err}", sock_path.display()));
            }
        }
    };
    #[cfg(not(unix))]
    let mut stream = {
        let connect_file = |p: &Path| -> Result<StdTcpStream, String> {
            let addr = std::fs::read_to_string(p).map_err(|e| e.to_string())?;
            StdTcpStream::connect(addr.trim()).map_err(|e| e.to_string())
        };
        match connect_file(sock_path) {
            Ok(s) => s,
            Err(first_err) => {
                let hs = headless_socket_path();
                if sock_path != hs {
                    if let Ok(s) = connect_file(&hs) {
                        if let Ok(addr) = std::fs::read_to_string(&hs) {
                            let _ = std::fs::write(sock_path, addr.trim());
                        }
                        s
                    } else {
                        return Err(format!("无法连接 Conch-Rune 控制面（{}）：{first_err}", sock_path.display()));
                    }
                } else {
                    return Err(format!("无法连接 Conch-Rune 控制面（{}）：{first_err}", sock_path.display()));
                }
            }
        }
    };
    let line = serde_json::to_string(req).map_err(|e| format!("序列化失败：{e}"))?;
    stream
        .write_all(format!("{line}\n").as_bytes())
        .map_err(|e| format!("写入控制面失败：{e}"))?;
    let _ = stream.flush();
    let mut reader = std::io::BufReader::new(stream);
    let mut resp_line = String::new();
    reader
        .read_line(&mut resp_line)
        .map_err(|e| format!("读取控制面响应失败：{e}"))?;
    serde_json::from_str::<CtlResponse>(resp_line.trim())
        .map_err(|e| format!("解析控制面响应失败：{e}（原始：{resp_line}）"))
}

fn cli_usage() -> &'static str {
    r#"Conch-Rune 跨主机编排控制面 CLI

用法：
  conch-rune ctl hosts
  conch-rune ctl spawn --agent <claude|codex|agy|freehand|dsh> [--host <local|server-1|...>] [--cwd <dir>] [--role <名称>] [--verify <验收命令>] [--no-worktree] --task <任务内容>
  conch-rune ctl send <worker_id> <追加或修改要求>
  conch-rune ctl status [worker_id]
  conch-rune ctl report <worker_id>
  conch-rune ctl diff <worker_id> [--file <路径>]
  conch-rune ctl merge <worker_id>
  conch-rune ctl stop <worker_id>
  conch-rune ctl close <worker_id>
  conch-rune ctl orch-list
  conch-rune ctl orch-start [--agent <agy|claude|codex|freehand>] [--host <local|...>] [--cwd <dir>] --goal <目标>
  conch-rune ctl room-list
  conch-rune ctl room-start [--preset <名称>] [--cwd <dir>] [--read-only|--writable] --topic <议题>
  conch-rune ctl room-detail <room_id>
  conch-rune ctl room-say <room_id> <发言内容>
  conch-rune ctl room-action <room_id> <pause|resume|summarize|handoff>
  conch-rune ctl sync-pull
  conch-rune ctl json <base64_json_request>
"#
}

fn decode_b64_ctl_request(b64: &str) -> Result<CtlRequest, String> {
    let raw = base64::engine::general_purpose::STANDARD
        .decode(b64.trim())
        .map_err(|e| format!("base64 解码失败：{e}"))?;
    serde_json::from_slice::<CtlRequest>(&raw).map_err(|e| format!("JSON 解析失败：{e}"))
}

/// 命令行模式：`conch-rune ctl ...`
pub fn run_ctl_cli(args: &[String]) -> i32 {
    if args.is_empty() || matches!(args[0].as_str(), "-h" | "--help" | "help") {
        print!("{}", cli_usage());
        return 0;
    }
    let sock = default_socket_path();
    let orch_id = std::env::var("CONCH_ORCH_ID").ok().filter(|s| !s.trim().is_empty());
    let sub = args[0].as_str();
    let rest = &args[1..];

    let req = match sub {
        "ping" => CtlRequest { action: "ping".into(), orch_id, params: json!({}) },
        "hosts" => CtlRequest { action: "hosts".into(), orch_id, params: json!({}) },
        "spawn" => {
            let mut agent = "claude".to_string();
            let mut host: Option<String> = None;
            let mut cwd: Option<String> = None;
            let mut role = String::new();
            let mut verify: Option<String> = None;
            let mut worktree = true;
            let mut task_parts: Vec<String> = Vec::new();
            let mut i = 0;
            while i < rest.len() {
                match rest[i].as_str() {
                    "--agent" | "-a" if i + 1 < rest.len() => {
                        agent = rest[i + 1].clone();
                        i += 2;
                    }
                    "--host" | "-H" if i + 1 < rest.len() => {
                        host = Some(rest[i + 1].clone());
                        i += 2;
                    }
                    "--cwd" | "-C" if i + 1 < rest.len() => {
                        cwd = Some(rest[i + 1].clone());
                        i += 2;
                    }
                    "--role" | "-r" if i + 1 < rest.len() => {
                        role = rest[i + 1].clone();
                        i += 2;
                    }
                    "--verify" | "-v" if i + 1 < rest.len() => {
                        verify = Some(rest[i + 1].clone());
                        i += 2;
                    }
                    "--worktree" => {
                        worktree = true;
                        i += 1;
                    }
                    "--no-worktree" => {
                        worktree = false;
                        i += 1;
                    }
                    "--task" | "-t" if i + 1 < rest.len() => {
                        task_parts.push(rest[i + 1].clone());
                        i += 2;
                    }
                    other => {
                        task_parts.push(other.to_string());
                        i += 1;
                    }
                }
            }
            let task = task_parts.join(" ").trim().to_string();
            CtlRequest {
                action: "spawn".into(),
                orch_id,
                params: json!({
                    "agent": agent,
                    "host": host,
                    "cwd": cwd,
                    "role": role,
                    "verify_cmd": verify,
                    "worktree": worktree,
                    "task": task,
                }),
            }
        }
        "send" => {
            if rest.len() < 2 {
                eprintln!("用法：conch-rune ctl send <worker_id> <message>");
                return 2;
            }
            CtlRequest {
                action: "send".into(),
                orch_id,
                params: json!({
                    "worker_id": rest[0],
                    "message": rest[1..].join(" "),
                }),
            }
        }
        "status" => CtlRequest {
            action: "status".into(),
            orch_id,
            params: json!({ "worker_id": rest.first() }),
        },
        "report" => {
            let Some(wid) = rest.first() else {
                eprintln!("用法：conch-rune ctl report <worker_id>");
                return 2;
            };
            CtlRequest {
                action: "report".into(),
                orch_id,
                params: json!({ "worker_id": wid }),
            }
        }
        "diff" => {
            let Some(wid) = rest.first() else {
                eprintln!("用法：conch-rune ctl diff <worker_id> [--file <path>]");
                return 2;
            };
            let mut file: Option<String> = None;
            let mut i = 1;
            while i < rest.len() {
                if rest[i] == "--file" && i + 1 < rest.len() {
                    file = Some(rest[i + 1].clone());
                    i += 2;
                } else {
                    file = Some(rest[i].clone());
                    i += 1;
                }
            }
            CtlRequest {
                action: "diff".into(),
                orch_id,
                params: json!({ "worker_id": wid, "file": file }),
            }
        }
        "merge" | "stop" | "close" => {
            let Some(wid) = rest.first() else {
                eprintln!("用法：conch-rune ctl {sub} <worker_id>");
                return 2;
            };
            CtlRequest {
                action: sub.into(),
                orch_id,
                params: json!({ "worker_id": wid }),
            }
        }
        "orch-list" | "room-list" | "sync-pull" => CtlRequest {
            action: sub.into(),
            orch_id,
            params: json!({}),
        },
        "orch-start" => {
            let mut agent = "agy".to_string();
            let mut host = "local".to_string();
            let mut cwd = "~".to_string();
            let mut goal_parts: Vec<String> = Vec::new();
            let mut i = 0;
            while i < rest.len() {
                match rest[i].as_str() {
                    "--agent" | "-a" if i + 1 < rest.len() => {
                        agent = rest[i + 1].clone();
                        i += 2;
                    }
                    "--host" | "-H" if i + 1 < rest.len() => {
                        host = rest[i + 1].clone();
                        i += 2;
                    }
                    "--cwd" | "-C" if i + 1 < rest.len() => {
                        cwd = rest[i + 1].clone();
                        i += 2;
                    }
                    "--goal" | "-g" if i + 1 < rest.len() => {
                        goal_parts.push(rest[i + 1].clone());
                        i += 2;
                    }
                    other => {
                        goal_parts.push(other.to_string());
                        i += 1;
                    }
                }
            }
            CtlRequest {
                action: "orch-start".into(),
                orch_id,
                params: json!({ "agent": agent, "host": host, "cwd": cwd, "goal": goal_parts.join(" ") }),
            }
        }
        "room-start" => {
            let mut preset: Option<String> = None;
            let mut cwd = "~".to_string();
            let mut read_only: Option<bool> = None;
            let mut topic_parts: Vec<String> = Vec::new();
            let mut i = 0;
            while i < rest.len() {
                match rest[i].as_str() {
                    "--preset" | "-p" if i + 1 < rest.len() => {
                        preset = Some(rest[i + 1].clone());
                        i += 2;
                    }
                    "--cwd" | "-C" if i + 1 < rest.len() => {
                        cwd = rest[i + 1].clone();
                        i += 2;
                    }
                    "--read-only" => {
                        read_only = Some(true);
                        i += 1;
                    }
                    "--writable" => {
                        read_only = Some(false);
                        i += 1;
                    }
                    "--topic" | "-t" if i + 1 < rest.len() => {
                        topic_parts.push(rest[i + 1].clone());
                        i += 2;
                    }
                    other => {
                        topic_parts.push(other.to_string());
                        i += 1;
                    }
                }
            }
            CtlRequest {
                action: "room-start".into(),
                orch_id,
                params: json!({
                    "preset": preset,
                    "cwd": cwd,
                    "read_only": read_only,
                    "topic": topic_parts.join(" "),
                }),
            }
        }
        "room-detail" => {
            let Some(rid) = rest.first() else {
                eprintln!("用法：conch-rune ctl room-detail <room_id>");
                return 2;
            };
            CtlRequest {
                action: "room-detail".into(),
                orch_id,
                params: json!({ "room_id": rid }),
            }
        }
        "room-say" => {
            if rest.len() < 2 {
                eprintln!("用法：conch-rune ctl room-say <room_id> <message>");
                return 2;
            }
            CtlRequest {
                action: "room-say".into(),
                orch_id,
                params: json!({ "room_id": rest[0], "message": rest[1..].join(" ") }),
            }
        }
        "room-action" => {
            if rest.len() < 2 {
                eprintln!("用法：conch-rune ctl room-action <room_id> <pause|resume|summarize|handoff>");
                return 2;
            }
            CtlRequest {
                action: "room-action".into(),
                orch_id,
                params: json!({ "room_id": rest[0], "op": rest[1] }),
            }
        }
        "json" => {
            let Some(b64) = rest.first() else {
                eprintln!("用法：conch-rune ctl json <base64_json>");
                return 2;
            };
            match decode_b64_ctl_request(b64) {
                Ok(r) => r,
                Err(e) => {
                    eprintln!("{e}");
                    return 2;
                }
            }
        }
        other => {
            eprintln!("未知子命令：{other}\n{}", cli_usage());
            return 2;
        }
    };

    match send_ctl_sync(&sock, &req) {
        Ok(resp) if resp.ok => {
            if let Some(d) = resp.data {
                println!("{}", serde_json::to_string_pretty(&d).unwrap_or_default());
            }
            0
        }
        Ok(resp) => {
            eprintln!("错误：{}", resp.error.unwrap_or_else(|| "未知错误".into()));
            1
        }
        Err(e) => {
            eprintln!("{e}");
            1
        }
    }
}

fn mcp_tool_definitions() -> Value {
    json!([
        {
            "name": "conch_hosts",
            "description": "列出 Conch-Rune 中所有主机（本机与远端 SSH）及其在线状态与可用代理（claude/codex/agy/freehand/dsh）。",
            "inputSchema": { "type": "object", "properties": {} }
        },
        {
            "name": "conch_spawn_worker",
            "description": "在指定主机（默认同总控主机）派发一个上下文与 Git Worktree 完全隔离的子代理（Claude Code / Codex / Antigravity / Freehand / Dsh），并在 Conch-Rune 桌面端自由工作区全量实时展示。子代理完成后会自动回传精炼战报与证据验收结果。",
            "inputSchema": {
                "type": "object",
                "required": ["agent", "task"],
                "properties": {
                    "agent": { "type": "string", "enum": ["claude", "codex", "agy", "freehand", "dsh"] },
                    "host": { "type": "string", "description": "目标主机 ID，如 local 或 SSH 别名（不填则默认与总控同机）" },
                    "cwd": { "type": "string", "description": "工作目录（不填则继承总控目录）" },
                    "role": { "type": "string", "description": "子代理职责标签，如 后端接口 / 单测 / 审计" },
                    "worktree": { "type": "boolean", "default": true, "description": "是否创建隔离 Git Worktree 分支" },
                    "verify_cmd": { "type": "string", "description": "可选证据验收命令（如 cargo test），Worker 完成后由宿主程序化执行并返回真实退出码" },
                    "task": { "type": "string", "description": "明确的任务说明、验收标准与文件归属边界" }
                }
            }
        },
        {
            "name": "conch_send_worker",
            "description": "向既有隔离 Worker 追加指令或打回修改（复用该 Worker 自己的 --resume 上下文，无需重读仓库）。",
            "inputSchema": {
                "type": "object",
                "required": ["worker_id", "message"],
                "properties": {
                    "worker_id": { "type": "string" },
                    "message": { "type": "string" }
                }
            }
        },
        {
            "name": "conch_status",
            "description": "查询当前编排下全部或指定 Worker 的运行状态、最新进度与 Token 消耗。",
            "inputSchema": {
                "type": "object",
                "properties": { "worker_id": { "type": "string" } }
            }
        },
        {
            "name": "conch_report",
            "description": "获取指定 Worker 的精炼结构化战报（最终摘要 + git diff --stat + 证据校验结果），避免把冗长探索日志塞进总控上下文。",
            "inputSchema": {
                "type": "object",
                "required": ["worker_id"],
                "properties": { "worker_id": { "type": "string" } }
            }
        },
        {
            "name": "conch_diff",
            "description": "按需读取指定 Worker 的完整或单文件 git diff，用于代码审核。",
            "inputSchema": {
                "type": "object",
                "required": ["worker_id"],
                "properties": {
                    "worker_id": { "type": "string" },
                    "file": { "type": "string" }
                }
            }
        },
        {
            "name": "conch_merge",
            "description": "审核通过后将 Worker 的隔离 Worktree 分支合并回源仓库主分支。",
            "inputSchema": {
                "type": "object",
                "required": ["worker_id"],
                "properties": { "worker_id": { "type": "string" } }
            }
        },
        {
            "name": "conch_stop",
            "description": "停止正在运行的指定 Worker。",
            "inputSchema": {
                "type": "object",
                "required": ["worker_id"],
                "properties": { "worker_id": { "type": "string" } }
            }
        }
    ])
}

/// 标准 JSON-RPC 2.0 MCP stdio 桥：`conch-rune mcp`
pub fn run_mcp_bridge() -> i32 {
    let sock = default_socket_path();
    let orch_id = std::env::var("CONCH_ORCH_ID").ok().filter(|s| !s.trim().is_empty());
    let stdin = std::io::stdin();
    let mut stdout = std::io::stdout();

    for line in stdin.lock().lines().map_while(Result::ok) {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(msg) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let id = msg.get("id").cloned();
        let method = msg.get("method").and_then(Value::as_str).unwrap_or("");

        // JSON-RPC Notification 无 id，不回包
        let Some(req_id) = id else {
            continue;
        };

        let response = match method {
            "initialize" => json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": "2024-11-05",
                    "capabilities": { "tools": {} },
                    "serverInfo": { "name": "conch-rune-orchestrator", "version": "0.1.0" }
                }
            }),
            "ping" => json!({ "jsonrpc": "2.0", "id": req_id, "result": {} }),
            "tools/list" => json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": { "tools": mcp_tool_definitions() }
            }),
            "tools/call" => {
                let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));
                let name = params.get("name").and_then(Value::as_str).unwrap_or("");
                let arguments = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
                let action = match name {
                    "conch_hosts" => "hosts",
                    "conch_spawn_worker" => "spawn",
                    "conch_send_worker" => "send",
                    "conch_status" => "status",
                    "conch_report" => "report",
                    "conch_diff" => "diff",
                    "conch_merge" => "merge",
                    "conch_stop" => "stop",
                    _ => "",
                };
                if action.is_empty() {
                    json!({
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "isError": true,
                            "content": [{ "type": "text", "text": format!("未知工具：{name}") }]
                        }
                    })
                } else {
                    let ctl_req = CtlRequest {
                        action: action.into(),
                        orch_id: orch_id.clone(),
                        params: arguments,
                    };
                    match send_ctl_sync(&sock, &ctl_req) {
                        Ok(resp) if resp.ok => {
                            let body = serde_json::to_string_pretty(&resp.data.unwrap_or_else(|| json!({})))
                                .unwrap_or_default();
                            json!({
                                "jsonrpc": "2.0",
                                "id": req_id,
                                "result": {
                                    "content": [{ "type": "text", "text": body }]
                                }
                            })
                        }
                        Ok(resp) => json!({
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "result": {
                                "isError": true,
                                "content": [{ "type": "text", "text": resp.error.unwrap_or_else(|| "执行失败".into()) }]
                            }
                        }),
                        Err(e) => json!({
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "result": {
                                "isError": true,
                                "content": [{ "type": "text", "text": e }]
                            }
                        }),
                    }
                }
            }
            _ => json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "error": { "code": -32601, "message": format!("Method not found: {method}") }
            }),
        };

        if let Ok(s) = serde_json::to_string(&response) {
            if writeln!(stdout, "{s}").is_err() || stdout.flush().is_err() {
                break;
            }
        }
    }
    0
}

/// 构造总控指挥官首回合编排导语（注入主机/代理矩阵、隔离规则与省 Token 调度指南）。
pub fn build_commander_system_brief(
    orch_id: &str,
    commander_host: &str,
    commander_cwd: &str,
    hosts_summary: &str,
    ctl_bin: &str,
    remote_sock: Option<&str>,
    user_goal: &str,
) -> String {
    let cli_hint = if let Some(rs) = remote_sock {
        format!(
            "远端控制面 Socket 已通过 SSH 反向转发至 `{rs}`（环境变量 `CONCH_CTL_SOCK` 已注入）；若本机无 `{ctl_bin}`，可用 `python3` 连接该 Unix Socket 发送单行 JSON `{{\"action\":\"spawn\",\"orch_id\":\"{orch_id}\",\"params\":{{...}}}}`。"
        )
    } else {
        format!(
            "控制面命令：`{ctl_bin} ctl <subcmd>`（或直接调用已挂载的 `conch_*` MCP 工具；`CONCH_CTL_SOCK` 与 `CONCH_ORCH_ID={orch_id}` 已自动注入环境）。"
        )
    };

    format!(
        r#"[Conch-Rune 总控指挥官模式 · 编排 ID: {orch_id}]
你是本场任务的总控指挥官（所在主机：{commander_host}，目录：{commander_cwd}）。你的职责是**拆解任务 → 派发隔离 Worker 并行执行 → 审核精炼战报与证据 → 决定打回重做、合并分支或派发下一阶段任务**，从而把繁重的代码探索与试错隔离在 Worker 上下文中、极致节省主控 Token。

可用主机与代理矩阵：
{hosts_summary}

{cli_hint}
常用指令速查：
- 派发隔离 Worker（自动建 Worktree 并在右侧自由工作区实时全量展示）：
  `{ctl_bin} ctl spawn --agent claude --host local --cwd {commander_cwd} --role 后端 --verify "cargo test" --task "明确目标与文件归属"`
  （`--agent` 支持 `claude` / `codex` / `agy` / `freehand` / `dsh`，`--host` 可跨任意在线主机）
- 查看进度：`{ctl_bin} ctl status`
- 获取精炼战报：`{ctl_bin} ctl report <worker_id>`
- 按需审查代码 diff：`{ctl_bin} ctl diff <worker_id> [--file <path>]`
- 打回/追派修改（复用该 Worker 原上下文）：`{ctl_bin} ctl send <worker_id> "具体修改意见"`
- 审核通过合并分支：`{ctl_bin} ctl merge <worker_id>`

执行纪律：
1. 并行派发多个 Worker 时必须显式划清**文件/模块归属边界**，避免合并冲突；尽可能提供 `--verify` 证据验收命令。
2. 派发完 Worker 后可直接简述分工并**立即结束本回合**（不要在 shell 里 sleep 死等）——Worker 完成并通过宿主程序化验收后，系统会自动把精炼战报推送给你唤醒下一轮审核。
3. 收到战报后只按需看关键文件 diff，确认无误再合并或派发后续任务。

---
用户总目标：
{user_goal}"#
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mcp_tool_definitions_expose_complete_orchestration_surface() {
        let tools = mcp_tool_definitions();
        let arr = tools.as_array().expect("tools array");
        let names: Vec<&str> = arr
            .iter()
            .filter_map(|t| t.get("name").and_then(Value::as_str))
            .collect();
        for required in [
            "conch_hosts",
            "conch_spawn_worker",
            "conch_send_worker",
            "conch_status",
            "conch_report",
            "conch_diff",
            "conch_merge",
            "conch_stop",
        ] {
            assert!(names.contains(&required), "missing mcp tool {required}");
        }
    }

    #[test]
    fn commander_brief_contains_orch_id_and_goal() {
        let b = build_commander_system_brief(
            "orch-42",
            "local",
            "/repo",
            "- local: claude, codex",
            "/usr/bin/conch-rune",
            None,
            "重构认证模块并补齐测试",
        );
        assert!(b.contains("orch-42"));
        assert!(b.contains("重构认证模块并补齐测试"));
        assert!(b.contains("--verify"));
    }

    #[test]
    fn base64_json_ctl_request_roundtrips_cjk_and_quotes() {
        let req = CtlRequest {
            action: "room-start".into(),
            orch_id: None,
            params: json!({ "topic": "评审「跨端同步」\"边界\"", "cwd": "~/projects/my-app" }),
        };
        let encoded = base64::engine::general_purpose::STANDARD.encode(serde_json::to_vec(&req).unwrap());
        let decoded = decode_b64_ctl_request(&encoded).expect("decode ok");
        assert_eq!(decoded.action, "room-start");
        assert_eq!(decoded.params["topic"], "评审「跨端同步」\"边界\"");
    }
}
