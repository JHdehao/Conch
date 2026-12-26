//! 纯 Rust `tokio` 异步多机运行时：
//! - 解析 `~/.ssh/config` + 本机直连
//! - SSH `ControlMaster` 连接复用
//! - 并发探测 5 种代理与活跃 `~/.conch/runs/`
//! - 启动新 run / 多端 attach 续读 / FIFO 插话 / 停止 / git diff & worktree

use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::{Arc, Mutex, OnceLock};

use crate::StateHandle;
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;
use tokio::runtime::Runtime;
use tokio::task::AbortHandle;

use crate::model::{
    AccountBalance, ActiveRun, AgentKind, AgentProbe, AgentUsageSnapshot, ChatItem, ContextSegment, ConvStatus,
    HistorySession, HostInfo, PermissionPolicy, QuotaGroup, QuotaWindow, WorktreeInfo, now_unix_secs,
};
use crate::parsers::{self, ParsedEvent};
use crate::scripts;

static RT: OnceLock<Runtime> = OnceLock::new();
static ACTIVE_TASKS: OnceLock<Mutex<HashMap<String, AbortHandle>>> = OnceLock::new();

pub(crate) fn runtime() -> &'static Runtime {
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .enable_all()
            .build()
            .expect("create tokio runtime")
    })
}

pub fn spawn_bg<F>(fut: F) -> tokio::task::JoinHandle<F::Output>
where
    F: std::future::Future + Send + 'static,
    F::Output: Send + 'static,
{
    runtime().spawn(fut)
}

fn task_map() -> &'static Mutex<HashMap<String, AbortHandle>> {
    ACTIVE_TASKS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn register_task(conv_id: &str, abort: AbortHandle) {
    if let Ok(mut map) = task_map().lock() {
        if let Some(old) = map.insert(conv_id.to_string(), abort) {
            old.abort();
        }
    }
}

pub fn abort_task(conv_id: &str) {
    if let Ok(mut map) = task_map().lock() {
        if let Some(old) = map.remove(conv_id) {
            old.abort();
        }
    }
}

/// 零硬编码解析 `~/.ssh/config` 并加上本机节点。
/// 自动按 `(HostName, Port)` 与 `HostKeyAlias` 归并指向同一台主机的备用链路别名（如 `server-1` / `server-ts` / `server-fast`），
/// 保留排在最前面的主别名，避免重复显示主机和重复扫描历史会话。
/// 跨平台用户主目录（Unix 优先 `HOME`，Windows 优先 `USERPROFILE`）。
pub fn home_dir() -> PathBuf {
    std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(std::env::temp_dir)
}

pub fn discover_hosts() -> Vec<HostInfo> {
    let local_name = std::fs::read_to_string("/etc/hostname")
        .ok()
        .or_else(|| std::env::var("COMPUTERNAME").ok())
        .or_else(|| std::env::var("HOSTNAME").ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "local".into());
    let mut hosts = vec![HostInfo::local(local_name)];

    let cfg = home_dir().join(".ssh/config");
    let Ok(raw) = std::fs::read_to_string(cfg) else {
        return hosts;
    };

    struct PendingHost {
        info: HostInfo,
        port: String,
        host_key_alias: String,
    }

    let mut seen_endpoints: std::collections::HashSet<(String, String)> = std::collections::HashSet::new();
    let mut seen_key_aliases: std::collections::HashSet<String> = std::collections::HashSet::new();

    let push_if_unique = |p: PendingHost,
                          hosts: &mut Vec<HostInfo>,
                          seen_endpoints: &mut std::collections::HashSet<(String, String)>,
                          seen_key_aliases: &mut std::collections::HashSet<String>| {
        let hn = p.info.ssh_hostname.trim().to_ascii_lowercase();
        if hn.is_empty() || hn == "127.0.0.1" || hn == "localhost" {
            return;
        }
        let port = if p.port.is_empty() { "22".to_string() } else { p.port };
        let hka = p.host_key_alias.trim().to_ascii_lowercase();

        // 若 (HostName, Port) 已出现，或 HostKeyAlias 已出现，或 HostName 命中既有主机的 HostKeyAlias，均视为同一台主机
        if seen_endpoints.contains(&(hn.clone(), port.clone()))
            || (!hka.is_empty() && (seen_key_aliases.contains(&hka) || seen_endpoints.contains(&(hka.clone(), port.clone()))))
            || seen_key_aliases.contains(&hn)
        {
            return;
        }

        seen_endpoints.insert((hn, port.clone()));
        if !hka.is_empty() {
            seen_key_aliases.insert(hka.clone());
            seen_endpoints.insert((hka, port));
        }
        hosts.push(p.info);
    };

    let mut cur: Option<PendingHost> = None;
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(key) = parts.next() else { continue };
        let rest: Vec<&str> = parts.collect();
        if key.eq_ignore_ascii_case("host") {
            if let Some(p) = cur.take() {
                push_if_unique(p, &mut hosts, &mut seen_endpoints, &mut seen_key_aliases);
            }
            if let Some(alias) = rest.iter().find(|a| !a.contains('*') && !a.contains('?')) {
                cur = Some(PendingHost {
                    info: HostInfo {
                        id: (*alias).to_string(),
                        display_name: (*alias).to_string(),
                        is_local: false,
                        ssh_hostname: String::new(),
                        ssh_user: String::new(),
                        home_dir: "~".into(),
                        online: false,
                        probing: false,
                        last_error: String::new(),
                        agents: Vec::new(),
                        active_runs: Vec::new(),
                        history_sessions: Vec::new(),
                    },
                    port: String::new(),
                    host_key_alias: String::new(),
                });
            }
        } else if let Some(p) = cur.as_mut() {
            let val = rest.join(" ");
            if key.eq_ignore_ascii_case("hostname") {
                p.info.ssh_hostname = val;
            } else if key.eq_ignore_ascii_case("user") {
                p.info.ssh_user = val;
            } else if key.eq_ignore_ascii_case("port") {
                p.port = val;
            } else if key.eq_ignore_ascii_case("hostkeyalias") {
                p.host_key_alias = val;
            }
        }
    }
    if let Some(p) = cur {
        push_if_unique(p, &mut hosts, &mut seen_endpoints, &mut seen_key_aliases);
    }
    hosts
}

fn build_shell_command(host_id: &str, wrapped_cmd: &str) -> Command {
    build_shell_command_ex(host_id, wrapped_cmd, None)
}

fn build_shell_command_ex(
    host_id: &str,
    wrapped_cmd: &str,
    reverse_unix_forward: Option<(&str, &str)>,
) -> Command {
    if host_id == "local" {
        let mut cmd = Command::new("/bin/sh");
        cmd.arg("-c").arg(wrapped_cmd);
        cmd
    } else {
        let mut cmd = Command::new("ssh");
        cmd.args([
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=6",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ControlMaster=auto",
            "-o", "ControlPersist=120s",
            "-o", "ControlPath=/tmp/conch-rune-cm-%r@%h:%p",
        ]);
        if let Some((remote_sock, local_sock)) = reverse_unix_forward {
            cmd.args([
                "-o",
                "StreamLocalBindUnlink=yes",
                "-R",
                &format!("{remote_sock}:{local_sock}"),
            ]);
        }
        cmd.args([host_id, wrapped_cmd]);
        cmd
    }
}

/// 将 SSH / 远端探针的原始 stderr（含中文 Windows PowerShell 的 GBK 字节流或多行报错）
/// 清洗并归一化为干净单行提示，彻底杜绝 `` 乱码与多行文本溢出。
pub fn sanitize_ssh_error(stderr_bytes: &[u8], exit_code: Option<i32>) -> String {
    let lossy = String::from_utf8_lossy(stderr_bytes);
    let lower = lossy.to_ascii_lowercase();

    if lower.contains("/bin/sh")
        && (lower.contains("cmdlet")
            || lower.contains("commandnotfoundexception")
            || lower.contains("not recognized")
            || lossy.contains('\u{FFFD}'))
    {
        return "Windows 主机（非 POSIX Shell）".into();
    }
    if lower.contains("connection timed out") || lower.contains("operation timed out") {
        return "连接超时".into();
    }
    if lower.contains("no route to host") {
        return "主机不可达 (No route to host)".into();
    }
    if lower.contains("connection refused") {
        return "连接被拒绝 (Connection refused)".into();
    }
    if lower.contains("connection closed") || lower.contains("connection reset") {
        return "连接被远端关闭".into();
    }
    if lower.contains("permission denied") {
        return "SSH 认证失败 (Permission denied)".into();
    }
    if lower.contains("could not resolve hostname") || lower.contains("name or service not known") {
        return "域名无法解析".into();
    }

    // 兜底：去除替换乱码字符并压为单行
    let cleaned: String = lossy
        .replace('\u{FFFD}', "")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if cleaned.is_empty() {
        format!("退出码 {}", exit_code.unwrap_or(-1))
    } else {
        cleaned.chars().take(72).collect()
    }
}

async fn run_capture(host_id: &str, script: &str, timeout_secs: u64) -> Result<String, String> {
    let wrapped = scripts::wrap_login_sh(script);
    let mut cmd = build_shell_command(host_id, &wrapped);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let fut = cmd.output();
    let out = tokio::time::timeout(std::time::Duration::from_secs(timeout_secs), fut)
        .await
        .map_err(|_| format!("连接超时 ({timeout_secs}s)"))?
        .map_err(|e| format!("启动命令失败：{e}"))?;

    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).to_string())
    } else {
        Err(sanitize_ssh_error(&out.stderr, out.status.code()))
    }
}

fn parse_probe_output(out: &str) -> (String, Vec<AgentProbe>) {
    let mut home = "~".to_string();
    let mut probes = Vec::new();
    for ln in out.lines() {
        if let Some(h) = ln.strip_prefix("@@HOME ") {
            home = h.trim().to_string();
        } else if let Some(rest) = ln.strip_prefix("@@AGENT ") {
            let mut parts = rest.splitn(3, ' ');
            let cli = parts.next().unwrap_or("");
            let status = parts.next().unwrap_or("");
            let ver = parts.next().unwrap_or("").trim().to_string();
            if let Some(kind) = AgentKind::from_str_loose(cli) {
                probes.push(AgentProbe {
                    kind,
                    available: status == "ok",
                    version: ver,
                });
            }
        }
    }
    (home, probes)
}

fn parse_runs_output(host_id: &str, out: &str) -> Vec<ActiveRun> {
    let mut runs = Vec::new();
    for ln in out.lines() {
        let Ok(v) = serde_json::from_str::<Value>(ln.trim()) else { continue };
        let Some(run_dir) = v.get("runDir").and_then(Value::as_str).filter(|s| !s.is_empty()) else {
            continue;
        };
        let Some(kind) = v.get("kind").and_then(Value::as_str).and_then(AgentKind::from_str_loose) else {
            continue;
        };
        let run_id = run_dir.trim_end_matches('/').rsplit('/').next().unwrap_or(run_dir).to_string();
        runs.push(ActiveRun {
            host_id: host_id.to_string(),
            run_dir: run_dir.to_string(),
            run_id,
            kind,
            cwd: v.get("cwd").and_then(Value::as_str).unwrap_or("~").to_string(),
            title: v.get("title").and_then(Value::as_str).unwrap_or("").to_string(),
            session_id: v.get("sessionId").and_then(Value::as_str).unwrap_or("").to_string(),
            mtime: v.get("mtime").and_then(Value::as_i64).unwrap_or(0),
            size: v.get("size").and_then(Value::as_u64).unwrap_or(0),
            waiting_approval: v.get("waiting").and_then(Value::as_i64).unwrap_or(0) != 0,
        });
    }
    runs.sort_by(|a, b| b.mtime.cmp(&a.mtime));
    runs
}

fn parse_history_sessions_output(host_id: &str, out: &str) -> Vec<HistorySession> {
    let mut sessions = Vec::new();
    for ln in out.lines() {
        let Ok(v) = serde_json::from_str::<Value>(ln.trim()) else { continue };
        let Some(kind) = v.get("kind").and_then(Value::as_str).and_then(AgentKind::from_str_loose) else {
            continue;
        };
        let Some(sid) = v.get("id").and_then(Value::as_str).filter(|s| !s.is_empty()) else {
            continue;
        };
        sessions.push(HistorySession {
            host_id: host_id.to_string(),
            kind,
            session_id: sid.to_string(),
            path: v.get("path").and_then(Value::as_str).unwrap_or("").to_string(),
            cwd: v.get("cwd").and_then(Value::as_str).unwrap_or("~").to_string(),
            title: v.get("title").and_then(Value::as_str).unwrap_or("").to_string(),
            mtime: v.get("mtime").and_then(Value::as_i64).unwrap_or(0),
        });
    }
    sessions.sort_by(|a, b| b.mtime.cmp(&a.mtime));
    sessions
}

fn parse_history_items_output(out: &str) -> Vec<ChatItem> {
    let mut items: Vec<ChatItem> = Vec::new();
    for ln in out.lines() {
        let Ok(v) = serde_json::from_str::<Value>(ln.trim()) else { continue };
        match v.get("t").and_then(Value::as_str).unwrap_or("") {
            "user" => {
                if let Some(t) = v.get("text").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    items.push(ChatItem::User { text: t.to_string() });
                }
            }
            "thinking" => {
                if let Some(t) = v.get("text").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    if let Some(ChatItem::Thinking { text }) = items.last_mut() {
                        text.push('\n');
                        text.push_str(t);
                    } else {
                        items.push(ChatItem::Thinking { text: t.to_string() });
                    }
                }
            }
            "assistant" => {
                if let Some(t) = v.get("text").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    if let Some(ChatItem::Assistant { text }) = items.last_mut() {
                        text.push_str("\n\n");
                        text.push_str(t);
                    } else {
                        items.push(ChatItem::Assistant { text: t.to_string() });
                    }
                }
            }
            "tool_use" => {
                let id = v.get("id").and_then(Value::as_str).unwrap_or("").to_string();
                let name = v.get("name").and_then(Value::as_str).unwrap_or("tool").to_string();
                let input = v.get("input").and_then(Value::as_str).unwrap_or("").to_string();
                items.push(ChatItem::Tool { id, name, input, result: None, is_error: false });
            }
            "tool_result" => {
                let id = v.get("id").and_then(Value::as_str).unwrap_or("");
                let output = v.get("output").and_then(Value::as_str).unwrap_or("").to_string();
                let is_error = v.get("is_error").and_then(Value::as_bool).unwrap_or(false);
                if let Some(ChatItem::Tool { result, is_error: err, .. }) = items
                    .iter_mut()
                    .rev()
                    .find(|it| matches!(it, ChatItem::Tool { id: tid, result: None, .. } if tid == id || id.is_empty()))
                {
                    *result = Some(output);
                    *err = is_error;
                } else {
                    items.push(ChatItem::Tool {
                        id: id.to_string(),
                        name: "tool".into(),
                        input: String::new(),
                        result: Some(output),
                        is_error,
                    });
                }
            }
            _ => {}
        }
    }
    items
}

/// 异步拉取某条历史会话的完整消息记录并通过请求栅栏对账合入对应 `Conversation`。
#[allow(clippy::too_many_arguments)]
pub fn load_history_session(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    kind: AgentKind,
    session_id: String,
    path: String,
    cwd: String,
    req_epoch: u64,
    req_live_seq: u64,
) {
    runtime().spawn(async move {
        let script = scripts::load_history_script(kind, &session_id, &path, &cwd);
        let res = run_capture(&host_id, &script, 15).await;
        let cid_u = conv_id.clone();
        let hid_u = host_id.clone();
        let sid_u = session_id.clone();
        let h_u = handle.clone();
        handle.update(move |st, tx| {
            tx.instant();
            if let Some(c) = st.conversations.iter_mut().find(|x| x.id == conv_id) {
                match res {
                    Ok(out) => {
                        let loaded = parse_history_items_output(&out);
                        c.reconcile_history_snapshot(req_epoch, req_live_seq, loaded);
                    }
                    Err(e) => {
                        if c.history_epoch == req_epoch {
                            c.loading_history = false;
                            c.items.push(ChatItem::Notice { text: format!("加载历史记录失败：{e}") });
                        }
                    }
                }
            }
        });
        fetch_conversation_usage(h_u, cid_u, hid_u, kind, Some(sid_u), false);
    });
}

/// 探测指定主机（5 种代理可用性 + 当前活跃 ~/.conch/runs/）。
pub fn probe_host(handle: StateHandle, host_id: String) {
    let h_clone = handle.clone();
    let hid_mark = host_id.clone();
    h_clone.update(move |st, tx| { tx.instant();
        if let Some(h) = st.hosts.iter_mut().find(|x| x.id == hid_mark) {
            h.probing = true;
            h.last_error.clear();
        }
    });

    runtime().spawn(async move {
        let probe_res = run_capture(&host_id, &scripts::probe_script(), 10).await;
        match probe_res {
            Ok(out) => {
                let (home, agents) = parse_probe_output(&out);
                let runs = run_capture(&host_id, &scripts::list_runs_script(), 10)
                    .await
                    .map(|r| parse_runs_output(&host_id, &r))
                    .unwrap_or_default();
                let history = run_capture(&host_id, &scripts::list_history_sessions_script(15), 12)
                    .await
                    .map(|r| parse_history_sessions_output(&host_id, &r))
                    .unwrap_or_default();
                handle.update(move |st, tx| { tx.instant();
                    if let Some(h) = st.hosts.iter_mut().find(|x| x.id == host_id) {
                        h.online = true;
                        h.probing = false;
                        h.home_dir = home;
                        h.agents = agents;
                        h.active_runs = runs;
                        h.history_sessions = history;
                        h.last_error.clear();
                    }
                });
            }
            Err(err) => {
                handle.update(move |st, tx| { tx.instant();
                    if let Some(h) = st.hosts.iter_mut().find(|x| x.id == host_id) {
                        h.online = false;
                        h.probing = false;
                        h.last_error = err;
                    }
                });
            }
        }
    });
}

/// 仅刷新所有在线主机的活跃 runs（轻量 10s 轮询）。
pub fn refresh_all_runs(handle: StateHandle, host_ids: Vec<String>) {
    for hid in host_ids {
        let h = handle.clone();
        runtime().spawn(async move {
            if let Ok(out) = run_capture(&hid, &scripts::list_runs_script(), 8).await {
                let runs = parse_runs_output(&hid, &out);
                h.update(move |st, tx| { tx.instant();
                    if let Some(host) = st.hosts.iter_mut().find(|x| x.id == hid) {
                        host.online = true;
                        host.active_runs = runs;
                    }
                });
            }
        });
    }
}

fn spawn_stream_reader(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    kind: AgentKind,
    script: String,
) {
    spawn_stream_reader_ex(handle, conv_id, host_id, kind, script, None);
}

fn spawn_stream_reader_ex(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    kind: AgentKind,
    script: String,
    reverse_unix_forward: Option<(String, String)>,
) {
    let cid_reg = conv_id.clone();
    let jh = runtime().spawn(async move {
        let wrapped = scripts::wrap_login_sh(&script);
        let fwd_ref = reverse_unix_forward
            .as_ref()
            .map(|(r, l)| (r.as_str(), l.as_str()));
        let mut cmd = build_shell_command_ex(&host_id, &wrapped, fwd_ref);
        cmd.stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                let msg = format!("启动进程失败：{e}");
                handle.update(move |st, tx| { tx.instant();
                    if let Some(c) = st.conversations.iter_mut().find(|x| x.id == conv_id) {
                        c.status = ConvStatus::Error;
                        c.last_error = msg.clone();
                        c.items.push(ChatItem::Notice { text: msg });
                    }
                });
                return;
            }
        };

        let Some(stdout) = child.stdout.take() else { return };
        let mut lines = BufReader::new(stdout).lines();

        while let Ok(Some(line)) = lines.next_line().await {
            if let Some(rd) = line.strip_prefix("@@RUNDIR ") {
                let rd = rd.trim().to_string();
                let cid = conv_id.clone();
                handle.update(move |st, tx| { tx.instant();
                    if let Some(c) = st.conversations.iter_mut().find(|x| x.id == cid) {
                        c.run_dir = Some(rd);
                        c.status = ConvStatus::Running;
                    }
                });
                continue;
            }
            if let Some(pid_s) = line.strip_prefix("@@PID ") {
                if let Ok(pid) = pid_s.trim().parse::<i32>() {
                    let cid = conv_id.clone();
                    handle.update(move |st, tx| { tx.instant();
                        if let Some(c) = st.conversations.iter_mut().find(|x| x.id == cid) {
                            c.remote_pid = Some(pid);
                            if c.status == ConvStatus::Starting {
                                c.status = ConvStatus::Running;
                            }
                        }
                    });
                }
                continue;
            }
            if let Some(h_s) = line.strip_prefix("@@INPUT ") {
                if let Ok(hp) = h_s.trim().parse::<i32>() {
                    let cid = conv_id.clone();
                    handle.update(move |st, tx| { tx.instant();
                        if let Some(c) = st.conversations.iter_mut().find(|x| x.id == cid) {
                            c.input_holder_pid = Some(hp);
                        }
                    });
                }
                continue;
            }
            if line == "@@ALIVE" {
                continue;
            }
            if line == "@@NORUN" {
                let cid = conv_id.clone();
                handle.update(move |st, tx| { tx.instant();
                    if let Some(c) = st.conversations.iter_mut().find(|x| x.id == cid) {
                        c.status = ConvStatus::Done;
                        c.items.push(ChatItem::Notice { text: "远端会话已结束或已清理".into() });
                    }
                });
                break;
            }
            if let Some(rc_s) = line.strip_prefix("@@EXIT ") {
                let rc = rc_s.trim().parse::<i32>().unwrap_or(0);
                let cid = conv_id.clone();
                handle.update(move |st, tx| { tx.instant();
                    let mut notify_title = None;
                    let mut mark_unread = false;
                    let visible = st.is_conv_visible_in_workspace(&cid);
                    if let Some(c) = st.conversations.iter_mut().find(|x| x.id == cid) {
                        let was_active = c.status.is_active();
                        let suppressed = c.is_recently_user_stopped();
                        c.status = if rc == 0 { ConvStatus::Done } else { ConvStatus::Error };
                        if rc != 0 && !suppressed {
                            c.items.push(ChatItem::Notice { text: format!("进程退出（code={rc}）") });
                        }
                        if was_active && !suppressed {
                            notify_title = Some((c.display_title(), rc == 0));
                            if !visible {
                                mark_unread = true;
                            }
                        }
                    }
                    if mark_unread {
                        st.unread_keys.insert(format!("conv:{cid}"));
                    }
                    if let (Some(desk), Some((title, ok))) = (&st.desktop, notify_title) {
                        desk.notify_turn_finished(&title, ok);
                    }
                });
                break;
            }

            let events = parsers::parse_line(kind, &line);
            if events.is_empty() {
                continue;
            }
            let cid = conv_id.clone();
            handle.update(move |st, tx| { tx.instant();
                let mut decision_alert = None;
                let mut mark_unread = false;
                let visible = st.is_conv_visible_in_workspace(&cid);
                if let Some(c) = st.conversations.iter_mut().find(|x| x.id == cid) {
                    if c.status == ConvStatus::Starting {
                        c.status = ConvStatus::Running;
                    }
                    if c.turn_started_at.is_none() {
                        c.turn_started_at = Some(crate::model::now_unix_secs());
                    }
                    for ev in events {
                        match ev {
                            ParsedEvent::SessionId(sid) => c.session_id = Some(sid),
                            ParsedEvent::UserEcho(t) => c.push_user_echo_dedup(t),
                            ParsedEvent::ThinkingDelta(d) => c.append_thinking_delta(&d),
                            ParsedEvent::TextDelta(d) => c.append_assistant_delta(&d),
                            ParsedEvent::ToolUse { id, name, input } => c.upsert_tool(id, name, input),
                            ParsedEvent::ToolResult { id, output, is_error } => c.finish_tool(&id, output, is_error),
                            ParsedEvent::Decision { id, title, detail, options, raw_context } => {
                                c.status = ConvStatus::WaitingDecision;
                                c.mark_live_write();
                                decision_alert = Some((c.display_title(), title.clone()));
                                if !visible {
                                    mark_unread = true;
                                }
                                c.items.push(ChatItem::Decision {
                                    id,
                                    title,
                                    detail,
                                    options,
                                    raw_context,
                                    resolved: false,
                                    chosen_label: None,
                                });
                            }
                            ParsedEvent::DecisionResolved(rid) => {
                                for it in c.items.iter_mut().rev() {
                                    if let ChatItem::Decision { id, resolved, chosen_label, .. } = it {
                                        if *id == rid && !*resolved {
                                            *resolved = true;
                                            if chosen_label.is_none() {
                                                *chosen_label = Some("已在其他端处理".into());
                                            }
                                            break;
                                        }
                                    }
                                }
                                let still_waiting = c
                                    .items
                                    .iter()
                                    .any(|it| matches!(it, ChatItem::Decision { resolved: false, .. }));
                                if !still_waiting && c.status == ConvStatus::WaitingDecision {
                                    c.status = ConvStatus::Running;
                                }
                            }
                            ParsedEvent::Usage {
                                input_tokens,
                                output_tokens,
                                cache_read_tokens,
                                cache_creation_tokens,
                                model_name,
                            } => {
                                c.usage.input_tokens = input_tokens;
                                c.usage.output_tokens = output_tokens;
                                c.usage.cache_read_tokens = cache_read_tokens;
                                c.usage.cache_creation_tokens = cache_creation_tokens;
                                if let Some(m) = model_name.filter(|s| !s.is_empty()) {
                                    c.usage.model_name = m;
                                }
                                c.usage.exact = true;
                            }
                            ParsedEvent::TurnDone => {
                                let was_active = c.status.is_active();
                                if c.status != ConvStatus::Error {
                                    c.status = ConvStatus::Done;
                                }
                                if let Some(start) = c.turn_started_at.take() {
                                    c.last_turn_secs = Some(crate::model::now_unix_secs().saturating_sub(start).max(1));
                                }
                                if was_active && !visible && !c.is_recently_user_stopped() {
                                    mark_unread = true;
                                }
                            }
                            ParsedEvent::Notice(n) => {
                                c.mark_live_write();
                                c.items.push(ChatItem::Notice { text: n });
                            }
                        }
                    }
                }
                if mark_unread {
                    st.unread_keys.insert(format!("conv:{cid}"));
                }
                if let (Some(desk), Some((conv_title, req_title))) = (&st.desktop, decision_alert) {
                    desk.notify_decision(&conv_title, &req_title);
                }
            });
        }

        let _ = child.wait().await;
        let cid = conv_id.clone();
        let h_done = handle.clone();
        let hid_done = host_id.clone();
        let h_orch = handle.clone();
        handle.update(move |st, tx| { tx.instant();
            let mut sid_for_usage = None;
            let mut worker_report_job: Option<(String, String, String, String, String, Option<String>, String, String, String)> = None;
            let mut flush_commander_orch: Option<String> = None;

            let mut mark_unread = false;
            let visible = st.is_conv_visible_in_workspace(&cid);
            if let Some(c) = st.conversations.iter_mut().find(|x| x.id == cid) {
                let was_active = c.status.is_active();
                if was_active {
                    c.status = ConvStatus::Done;
                    if !visible && !c.is_recently_user_stopped() {
                        mark_unread = true;
                    }
                }
                if let Some(start) = c.turn_started_at.take() {
                    c.last_turn_secs = Some(crate::model::now_unix_secs().saturating_sub(start).max(1));
                }
                // 回合结束后清除临时手动覆盖，让全部完成的步骤卡片自动回归简洁折叠态
                c.step_card_overrides.clear();
                sid_for_usage = c.session_id.clone();

                let summary = c.final_assistant_summary(1200);
                let host_id_w = c.host_id.clone();
                let cwd_w = c.cwd.clone();
                let branch_w = c.worktree_branch.clone();
                let kind_badge = c.kind.display_name().to_string();
                let status_lbl = c.status.label().to_string();

                match &mut c.role {
                    crate::model::ConvRole::Worker {
                        orch_id,
                        commander_conv_id,
                        role,
                        verify_cmd,
                        completed_turns,
                        reported_turns,
                        last_report_summary,
                        ..
                    } => {
                        *completed_turns += 1;
                        *last_report_summary = summary.clone();
                        if *completed_turns > *reported_turns {
                            *reported_turns = *completed_turns;
                            worker_report_job = Some((
                                orch_id.clone(),
                                commander_conv_id.clone(),
                                c.id.clone(),
                                host_id_w,
                                cwd_w,
                                verify_cmd.clone(),
                                format!(
                                    "{} · {}{}",
                                    if role.is_empty() { "Worker" } else { role.as_str() },
                                    kind_badge,
                                    if branch_w.is_empty() { String::new() } else { format!(" (分支 {branch_w})") }
                                ),
                                status_lbl,
                                summary,
                            ));
                        }
                    }
                    crate::model::ConvRole::Commander { orch_id } => {
                        flush_commander_orch = Some(orch_id.clone());
                    }
                    crate::model::ConvRole::Standalone => {}
                }
            }
            if mark_unread {
                st.unread_keys.insert(format!("conv:{cid}"));
            }
            // Freehand 等不支持运行中插话的代理：本回合结束后自动发送排队的下一条消息
            st.dispatch_pending_followup(&cid);
            fetch_conversation_usage(h_done, cid, hid_done, kind, sid_for_usage, false);
            if let Some(job) = worker_report_job {
                let (orch_id, cmd_id, wid, whost, wcwd, vcmd, label, st_lbl, summary) = job;
                collect_worker_evidence_and_report(h_orch, orch_id, cmd_id, wid, whost, wcwd, vcmd, label, st_lbl, summary);
            } else if let Some(oid) = flush_commander_orch {
                st.flush_pending_commander_reports(&oid);
            }
        });
    });

    register_task(&cid_reg, jh.abort_handle());
}

/// Worker 回合结束后在宿主侧自动执行 NOCA 风格证据门控验收（`verify_cmd` + `git diff --stat`），
/// 构造精炼战报并投递/唤醒总控指挥官进行审核。
#[allow(clippy::too_many_arguments)]
fn collect_worker_evidence_and_report(
    handle: StateHandle,
    orch_id: String,
    commander_conv_id: String,
    worker_id: String,
    worker_host: String,
    worker_cwd: String,
    verify_cmd: Option<String>,
    worker_label: String,
    status_label: String,
    summary: String,
) {
    runtime().spawn(async move {
        let diff_stat = run_capture(&worker_host, &scripts::git_diff_stat_script(&worker_cwd), 10)
            .await
            .unwrap_or_else(|_| "(无法拉取 git diff --stat)".into())
            .trim()
            .to_string();

        let (verify_ok, verify_out) = if let Some(cmd) = verify_cmd.as_deref().filter(|s| !s.trim().is_empty()) {
            match run_capture(&worker_host, &scripts::run_verify_script(&worker_cwd, cmd), 120).await {
                Ok(raw) => {
                    let mut rc: i32 = -1;
                    let mut body_lines = Vec::new();
                    for ln in raw.lines() {
                        if let Some(code_s) = ln.strip_prefix("@@VERIFY_RC ") {
                            rc = code_s.trim().parse().unwrap_or(-1);
                        } else {
                            body_lines.push(ln);
                        }
                    }
                    let tail = body_lines.join("\n").trim().to_string();
                    (Some(rc == 0), format!("命令 `{cmd}` 退出码 {rc}\n{tail}"))
                }
                Err(e) => (Some(false), format!("执行验收命令失败：{e}")),
            }
        } else {
            (None, String::new())
        };

        let verify_section = match verify_ok {
            Some(true) => format!("✓ 证据验收通过\n{}", verify_out.chars().take(600).collect::<String>()),
            Some(false) => format!("✗ 证据验收失败\n{}", verify_out.chars().take(800).collect::<String>()),
            None => "（未配置自动验收命令）".into(),
        };

        let report_text = format!(
            "[Worker 战报 · {worker_id} · {worker_label}]\n主机：{worker_host} ｜ 状态：{status_label} ｜ 目录：{worker_cwd}\n\n■ 证据验收：\n{verify_section}\n\n■ 变更统计（git diff --stat）：\n{}\n\n■ 精炼结论：\n{summary}\n\n请总控审核：按需用 `diff` 抽查代码；不满意用 `send {worker_id} ...` 打回；满意则 `merge {worker_id}` 并决定下一阶段派单。",
            diff_stat.chars().take(600).collect::<String>()
        );

        handle.update(move |st, tx| {
            tx.instant();
            if let Some(w) = st.conversations.iter_mut().find(|c| c.id == worker_id) {
                if let crate::model::ConvRole::Worker {
                    last_verify_ok,
                    last_verify_output,
                    last_diff_stat,
                    last_report_summary,
                    ..
                } = &mut w.role
                {
                    *last_verify_ok = verify_ok;
                    *last_verify_output = verify_out;
                    *last_diff_stat = diff_stat;
                    *last_report_summary = summary;
                }
            }
            st.deliver_worker_report_to_commander(&orch_id, &commander_conv_id, report_text);
        });
    });
}

/// 跨主机拉取指定 Worker 的按需 git diff（供总控审核）。
pub async fn capture_worker_diff(host_id: &str, cwd: &str, file: Option<&str>) -> Result<String, String> {
    let out = run_capture(host_id, &scripts::git_file_diff_script(cwd, file), 15).await?;
    Ok(if out.trim().is_empty() {
        "工作区暂无未提交 diff（改动可能已提交至 Worktree 分支）。".into()
    } else {
        out
    })
}

/// 跨主机合并 Worker 的隔离 Worktree 分支回源仓库。
pub async fn merge_worker_branch(
    host_id: &str,
    source_cwd: &str,
    worktree_cwd: &str,
    branch: &str,
) -> Result<(bool, String), String> {
    let out = run_capture(
        host_id,
        &scripts::merge_worktree_script(source_cwd, worktree_cwd, branch),
        25,
    )
    .await?;
    if out.contains("@@MERGE_OK") {
        let cleaned = out.replace("@@MERGE_OK", "").trim().to_string();
        Ok((true, cleaned))
    } else if out.contains("@@MERGE_CONFLICT") {
        let cleaned = out.replace("@@MERGE_CONFLICT", "").trim().to_string();
        Ok((false, cleaned))
    } else if let Some(idx) = out.find("@@MERGE_ERR") {
        Err(out[idx + 11..].trim().to_string())
    } else {
        Err(format!("合并返回异常输出：{}", out.trim()))
    }
}

/// 构造总控指挥官启动扩展配置（环境变量 + Claude/Codex 会话级 MCP 注入 + 远端 SSH 反向转发）。
pub fn build_commander_launch_config(
    host_id: &str,
    kind: AgentKind,
    orch_id: &str,
) -> (scripts::LaunchExtra, Option<(String, String)>) {
    let local_sock = crate::ctl::current_socket_path();
    let local_sock_s = local_sock.to_string_lossy().to_string();
    let ctl_bin = std::env::current_exe()
        .ok()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_else(|| "conch-rune".into());

    let (effective_sock, reverse_fwd) = if host_id == "local" {
        (local_sock_s, None)
    } else {
        let remote_sock = format!("/tmp/conch-ctl-{orch_id}.sock");
        (remote_sock.clone(), Some((remote_sock, local_sock_s)))
    };

    let mut extra = scripts::LaunchExtra {
        model_override: None,
        permission: PermissionPolicy::Auto,
        env_vars: vec![
            ("CONCH_CTL_SOCK".into(), effective_sock.clone()),
            ("CONCH_ORCH_ID".into(), orch_id.to_string()),
            ("CONCH_CTL_BIN".into(), ctl_bin.clone()),
        ],
        claude_mcp_json: None,
        codex_config_overrides: Vec::new(),
    };

    // 本机 Claude / Codex 会话级隔离注入 MCP 桥（零污染用户全局配置）
    if host_id == "local" {
        match kind {
            AgentKind::Claude => {
                let cfg = serde_json::json!({
                    "mcpServers": {
                        "conch_orch": {
                            "command": ctl_bin,
                            "args": ["mcp"],
                            "env": {
                                "CONCH_CTL_SOCK": effective_sock,
                                "CONCH_ORCH_ID": orch_id,
                            }
                        }
                    }
                });
                extra.claude_mcp_json = Some(cfg.to_string());
            }
            AgentKind::Codex => {
                let bin_escaped = ctl_bin.replace('"', "\\\"");
                let sock_escaped = effective_sock.replace('"', "\\\"");
                let oid_escaped = orch_id.replace('"', "\\\"");
                extra
                    .codex_config_overrides
                    .push(format!("mcp_servers.conch_orch.command=\"{bin_escaped}\""));
                extra
                    .codex_config_overrides
                    .push("mcp_servers.conch_orch.args=[\"mcp\"]".into());
                extra.codex_config_overrides.push(format!(
                    "mcp_servers.conch_orch.env={{CONCH_CTL_SOCK=\"{sock_escaped}\",CONCH_ORCH_ID=\"{oid_escaped}\"}}"
                ));
            }
            _ => {}
        }
    }

    (extra, reverse_fwd)
}

/// 启动总控指挥官回合（自动挂载控制面环境变量、会话级 MCP 桥、模型/权限设置与跨主机 SSH 反向 Socket 转发）。
#[allow(clippy::too_many_arguments)]
pub fn start_commander_turn(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    kind: AgentKind,
    cwd: String,
    prompt: String,
    session_id: Option<String>,
    orch_id: String,
    model_override: Option<String>,
    permission: PermissionPolicy,
) {
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let run_id = format!("cr-cmd-{ts}");
    let (mut extra, reverse_fwd) = build_commander_launch_config(&host_id, kind, &orch_id);
    extra.model_override = model_override;
    extra.permission = permission;
    let script = scripts::launch_run_script_ex(&run_id, kind, &cwd, &prompt, session_id.as_deref(), &extra);
    spawn_stream_reader_ex(handle, conv_id, host_id, kind, script, reverse_fwd);
}

/// 讨论室单成员流式执行器（支持跨主机 SSH、原生只读权限锁、增量 `--resume`、实时把思考/工具/正文推入 Room 时间线）。
pub async fn run_room_participant_turn(
    host_id: String,
    kind: AgentKind,
    cwd: String,
    prompt: String,
    session_id: Option<String>,
    read_only: bool,
    mut on_event: impl FnMut(ParsedEvent) + Send,
) -> Result<(Option<String>, String, u64), String> {
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let run_id = format!("cr-room-{ts}");
    let extra = scripts::LaunchExtra {
        permission: if read_only { PermissionPolicy::ReadOnly } else { PermissionPolicy::Auto },
        ..Default::default()
    };
    let script = scripts::launch_run_script_ex(&run_id, kind, &cwd, &prompt, session_id.as_deref(), &extra);
    let wrapped = scripts::wrap_login_sh(&script);
    let mut cmd = build_shell_command(&host_id, &wrapped);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd.spawn().map_err(|e| format!("启动代理失败：{e}"))?;
    let stdout = child.stdout.take().ok_or_else(|| "无法读取代理输出流".to_string())?;
    let mut lines = BufReader::new(stdout).lines();

    let mut captured_sid = session_id;
    let mut full_text = String::new();
    let mut last_tokens: u64 = 0;

    while let Ok(Some(line)) = lines.next_line().await {
        if line.starts_with("@@") {
            if line.starts_with("@@EXIT ") || line == "@@NORUN" {
                break;
            }
            continue;
        }
        let events = parsers::parse_line(kind, &line);
        for ev in events {
            match &ev {
                ParsedEvent::SessionId(sid) if !sid.is_empty() => {
                    captured_sid = Some(sid.clone());
                }
                ParsedEvent::TextDelta(d) => {
                    full_text.push_str(d);
                }
                ParsedEvent::Usage {
                    input_tokens,
                    output_tokens,
                    cache_read_tokens,
                    cache_creation_tokens,
                    ..
                } => {
                    last_tokens = input_tokens
                        .saturating_add(*output_tokens)
                        .saturating_add(*cache_read_tokens)
                        .saturating_add(*cache_creation_tokens);
                }
                _ => {}
            }
            on_event(ev);
        }
    }
    let _ = child.wait().await;
    Ok((captured_sid, full_text.trim().to_string(), last_tokens))
}

/// 启动一个新回合（若 isolate_worktree=true，先在目标主机自动建 `.worktrees/<slug>` 隔离工作树，防止并行冲突）。
#[allow(clippy::too_many_arguments)]
pub fn start_turn(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    kind: AgentKind,
    cwd: String,
    prompt: String,
    session_id: Option<String>,
    isolate_worktree: bool,
) {
    start_turn_configured(
        handle,
        conv_id,
        host_id,
        kind,
        cwd,
        prompt,
        session_id,
        isolate_worktree,
        None,
        PermissionPolicy::Auto,
    );
}

#[allow(clippy::too_many_arguments)]
pub fn start_turn_configured(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    kind: AgentKind,
    cwd: String,
    prompt: String,
    session_id: Option<String>,
    isolate_worktree: bool,
    model_override: Option<String>,
    permission: PermissionPolicy,
) {
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let run_id = format!("cr-{ts}");
    let extra = scripts::LaunchExtra {
        model_override,
        permission,
        ..Default::default()
    };

    if !isolate_worktree || session_id.is_some() {
        let script = scripts::launch_run_script_ex(&run_id, kind, &cwd, &prompt, session_id.as_deref(), &extra);
        spawn_stream_reader(handle, conv_id, host_id, kind, script);
        return;
    }

    let slug = format!("{}-{}", kind.cli_name(), ts % 100_000);
    let h_spawn = handle.clone();
    runtime().spawn(async move {
        let mut effective_cwd = cwd.clone();
        let mut branch_name = String::new();
        if let Ok(out) = run_capture(&host_id, &scripts::create_worktree_script(&cwd, &slug), 12).await {
            for ln in out.lines() {
                if let Some(p) = ln.strip_prefix("@@WT_PATH ") {
                    let p = p.trim().to_string();
                    if !p.is_empty() {
                        effective_cwd = p;
                        if effective_cwd.contains(".worktrees/") {
                            branch_name = format!("conch/{slug}");
                        }
                    }
                }
            }
        }
        let cid_u = conv_id.clone();
        let cwd_u = effective_cwd.clone();
        let br_u = branch_name.clone();
        h_spawn.update(move |st, tx| {
            tx.instant();
            if let Some(c) = st.conversations.iter_mut().find(|x| x.id == cid_u) {
                c.cwd = cwd_u;
                c.worktree_branch = br_u.clone();
                if !br_u.is_empty() {
                    c.items.push(ChatItem::Notice {
                        text: format!("已自动隔离 Git Worktree 分支 `{br_u}`"),
                    });
                }
            }
        });
        let script = scripts::launch_run_script_ex(&run_id, kind, &effective_cwd, &prompt, None, &extra);
        spawn_stream_reader(h_spawn, conv_id, host_id, kind, script);
    });
}

/// 多端接力：attach 到其他设备（如手机 Conch）正在运行的 `~/.conch/runs/<id>`。
pub fn attach_run(handle: StateHandle, conv_id: String, host_id: String, kind: AgentKind, run_dir: String) {
    // attach 模式 remove_on_exit = false，不清理发起端目录
    let script = scripts::attach_script(&run_dir, 0, false);
    spawn_stream_reader(handle, conv_id, host_id, kind, script);
}

/// 运行中插话（写 `in` FIFO）。
pub fn inject_mid_turn(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    kind: AgentKind,
    run_dir: String,
    pid: i32,
    text: String,
) {
    let payload_line = match kind {
        AgentKind::Claude => serde_json::json!({
            "type": "user",
            "message": { "role": "user", "content": text }
        })
        .to_string(),
        _ => text,
    };
    runtime().spawn(async move {
        let script = scripts::inject_script(&run_dir, pid, &payload_line);
        let res = run_capture(&host_id, &script, 8).await;
        handle.update(move |st, tx| { tx.instant();
            if let Some(c) = st.conversations.iter_mut().find(|x| x.id == conv_id) {
                match res {
                    Ok(out) if out.contains("@@SENT") => {}
                    Ok(_) => c.items.push(ChatItem::Notice { text: "当前进程已结束，无法插话；请直接发送开启新回合".into() }),
                    Err(e) => c.items.push(ChatItem::Notice { text: format!("插话失败：{e}") }),
                }
            }
        });
    });
}

/// 构造与手机端 Conch（`AgentParsers.swift` / `CodexAppServer.swift` / `AgyAcpSession.swift`）
/// 100% 协议一致的决策/审批回包 JSON，支持跨端接力同一 `~/.conch/runs/<id>/in` FIFO 互操作。
pub fn build_decision_reply_payload(
    kind: AgentKind,
    decision_id: &str,
    raw_context: &str,
    opt: &crate::model::DecisionOption,
) -> String {
    use crate::model::DecisionOptionKind;
    let ctx: serde_json::Value = serde_json::from_str(raw_context).unwrap_or_else(|_| serde_json::json!({}));
    match kind {
        AgentKind::Claude => {
            let tool_name = ctx.get("tool_name").and_then(|v| v.as_str()).unwrap_or("");
            let orig_input = ctx.get("input").cloned().unwrap_or_else(|| serde_json::json!({}));
            let response = if tool_name == "AskUserQuestion" && opt.kind != DecisionOptionKind::Deny {
                let mut updated = match orig_input {
                    serde_json::Value::Object(map) => map,
                    _ => serde_json::Map::new(),
                };
                let q_key = ctx.get("question").and_then(|v| v.as_str()).unwrap_or("");
                let mut ans = serde_json::Map::new();
                if !q_key.is_empty() {
                    ans.insert(q_key.to_string(), serde_json::Value::String(opt.label.clone()));
                }
                updated.insert("answers".into(), serde_json::Value::Object(ans));
                serde_json::json!({ "behavior": "allow", "updatedInput": serde_json::Value::Object(updated) })
            } else {
                match opt.kind {
                    DecisionOptionKind::Approve | DecisionOptionKind::Choice => {
                        serde_json::json!({ "behavior": "allow", "updatedInput": orig_input })
                    }
                    DecisionOptionKind::Deny => {
                        let is_plan = tool_name == "ExitPlanMode";
                        let msg = if is_plan {
                            "The user wants to keep refining the plan before any changes are made. Ask what to change."
                        } else {
                            "The user declined this. Don't retry it; ask what they would like instead."
                        };
                        serde_json::json!({ "behavior": "deny", "message": msg })
                    }
                }
            };
            serde_json::json!({
                "type": "control_response",
                "response": {
                    "subtype": "success",
                    "request_id": decision_id,
                    "response": response
                }
            })
            .to_string()
        }
        AgentKind::Agy => {
            let outcome = match opt.kind {
                DecisionOptionKind::Approve | DecisionOptionKind::Choice => {
                    if !opt.reply.is_empty() && opt.reply != "yes" {
                        serde_json::json!({ "outcome": "selected", "optionId": opt.reply })
                    } else {
                        let allow_id = ctx
                            .get("options")
                            .and_then(|v| v.as_array())
                            .and_then(|arr| {
                                arr.iter().find_map(|o| {
                                    let k = o.get("kind").and_then(|v| v.as_str()).unwrap_or("");
                                    let oid = o.get("optionId").and_then(|v| v.as_str())?;
                                    (k.starts_with("allow") || oid.contains("allow")).then_some(oid)
                                })
                            });
                        match allow_id {
                            Some(oid) => serde_json::json!({ "outcome": "selected", "optionId": oid }),
                            None => serde_json::json!({ "outcome": "cancelled" }),
                        }
                    }
                }
                DecisionOptionKind::Deny => {
                    let reject_id = if !opt.reply.is_empty() && opt.reply != "no" {
                        Some(opt.reply.as_str())
                    } else {
                        ctx.get("options").and_then(|v| v.as_array()).and_then(|arr| {
                            arr.iter().find_map(|o| {
                                let k = o.get("kind").and_then(|v| v.as_str()).unwrap_or("");
                                let oid = o.get("optionId").and_then(|v| v.as_str())?;
                                (k.starts_with("reject") || oid.contains("reject") || oid.contains("deny"))
                                    .then_some(oid)
                            })
                        })
                    };
                    match reject_id {
                        Some(oid) => serde_json::json!({ "outcome": "selected", "optionId": oid }),
                        None => serde_json::json!({ "outcome": "cancelled" }),
                    }
                }
            };
            let id_val: serde_json::Value =
                serde_json::from_str(decision_id).unwrap_or_else(|_| serde_json::Value::String(decision_id.to_string()));
            serde_json::json!({
                "jsonrpc": "2.0",
                "id": id_val,
                "result": { "outcome": outcome }
            })
            .to_string()
        }
        AgentKind::Codex => {
            let id_val: serde_json::Value =
                serde_json::from_str(decision_id).unwrap_or_else(|_| serde_json::Value::String(decision_id.to_string()));
            let method = ctx.get("method").and_then(|v| v.as_str()).unwrap_or("");
            let is_question = method.ends_with("/requestUserInput");
            let result = if is_question {
                if opt.kind == DecisionOptionKind::Deny {
                    serde_json::json!({ "answers": {} })
                } else {
                    let qid = ctx.get("question_id").and_then(|v| v.as_str()).unwrap_or("");
                    let mut map = serde_json::Map::new();
                    if !qid.is_empty() {
                        map.insert(qid.to_string(), serde_json::json!({ "answers": [opt.label] }));
                    }
                    serde_json::json!({ "answers": serde_json::Value::Object(map) })
                }
            } else {
                let decision = match opt.kind {
                    DecisionOptionKind::Approve | DecisionOptionKind::Choice => "accept",
                    DecisionOptionKind::Deny => "decline",
                };
                serde_json::json!({ "decision": decision })
            };
            serde_json::json!({
                "id": id_val,
                "result": result
            })
            .to_string()
        }
        _ => opt.reply.clone(),
    }
}

/// 向正在等待确认/提问的代理写回结构化决策响应（严格对齐手机端 Conch 协议）。
#[allow(clippy::too_many_arguments)]
pub fn reply_to_decision(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    kind: AgentKind,
    run_dir: String,
    pid: i32,
    decision_id: String,
    raw_context: String,
    opt: crate::model::DecisionOption,
) {
    let payload_line = build_decision_reply_payload(kind, &decision_id, &raw_context, &opt);
    runtime().spawn(async move {
        let script = scripts::inject_script(&run_dir, pid, &payload_line);
        let res = run_capture(&host_id, &script, 8).await;
        handle.update(move |st, tx| {
            tx.instant();
            if let Some(c) = st.conversations.iter_mut().find(|x| x.id == conv_id) {
                match res {
                    Ok(out) if out.contains("@@SENT") => {}
                    Ok(_) => c.items.push(ChatItem::Notice {
                        text: "当前确认请求已失效，可直接输入新指令继续".into(),
                    }),
                    Err(e) => c.items.push(ChatItem::Notice { text: format!("发送确认失败：{e}") }),
                }
            }
        });
    });
}

/// 停止会话（若为 attach 模式，只断本地流不杀远端进程；本端发起则终止远端进程树）。
pub fn stop_conversation(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    is_attached: bool,
    pid: Option<i32>,
    run_dir: Option<String>,
) {
    abort_task(&conv_id);
    if is_attached {
        handle.update(move |st, tx| { tx.instant();
            st.unread_keys.remove(&format!("conv:{conv_id}"));
            if let Some(c) = st.conversations.iter_mut().find(|x| x.id == conv_id) {
                c.user_stopped_at = Some(crate::model::now_unix_secs());
                c.status = ConvStatus::Done;
                c.pending_followups.clear();
                c.items.push(ChatItem::Notice { text: "已断开接力监听（未终止远端进程）".into() });
            }
        });
        return;
    }
    if let Some(p) = pid {
        let cid_mark = conv_id.clone();
        handle.update(move |st, tx| {
            tx.instant();
            st.unread_keys.remove(&format!("conv:{cid_mark}"));
            if let Some(c) = st.conversations.iter_mut().find(|x| x.id == cid_mark) {
                c.user_stopped_at = Some(crate::model::now_unix_secs());
            }
        });
        runtime().spawn(async move {
            let _ = run_capture(&host_id, &scripts::stop_script(p, run_dir.as_deref()), 10).await;
            handle.update(move |st, tx| { tx.instant();
                st.unread_keys.remove(&format!("conv:{conv_id}"));
                if let Some(c) = st.conversations.iter_mut().find(|x| x.id == conv_id) {
                    c.user_stopped_at = Some(crate::model::now_unix_secs());
                    c.status = ConvStatus::Done;
                    c.pending_followups.clear();
                    c.items.push(ChatItem::Notice { text: "已停止当前回合".into() });
                }
            });
        });
    }
}

/// 拉取当前会话目录的 `git diff` 与 `git worktree list`。
pub fn load_git_context(handle: StateHandle, conv_id: String, host_id: String, cwd: String) {
    runtime().spawn(async move {
        let diff_out = run_capture(&host_id, &scripts::git_diff_script(&cwd), 10)
            .await
            .unwrap_or_else(|e| format!("拉取 diff 失败：{e}"));
        let wt_out = run_capture(&host_id, &scripts::git_worktrees_script(&cwd), 8)
            .await
            .unwrap_or_default();

        let mut worktrees = Vec::new();
        let mut cur_path = String::new();
        let mut cur_head = String::new();
        let mut cur_branch = String::new();
        for ln in wt_out.lines().chain(std::iter::once("")) {
            if ln.trim().is_empty() {
                if !cur_path.is_empty() {
                    worktrees.push(WorktreeInfo {
                        path: std::mem::take(&mut cur_path),
                        branch: std::mem::take(&mut cur_branch),
                        head: std::mem::take(&mut cur_head),
                    });
                }
            } else if let Some(p) = ln.strip_prefix("worktree ") {
                cur_path = p.trim().to_string();
            } else if let Some(h) = ln.strip_prefix("HEAD ") {
                cur_head = h.trim().chars().take(8).collect();
            } else if let Some(b) = ln.strip_prefix("branch ") {
                cur_branch = b.trim().trim_start_matches("refs/heads/").to_string();
            }
        }

        handle.update(move |st, tx| { tx.instant();
            if let Some(c) = st.conversations.iter_mut().find(|x| x.id == conv_id) {
                c.diff_text = if diff_out.contains("@@NOTGIT") {
                    "当前目录不是 Git 仓库。".into()
                } else if diff_out.trim().is_empty() {
                    "工作区干净，暂无未提交改动。".into()
                } else {
                    diff_out
                };
                c.worktrees = worktrees;
            }
        });
    });
}

/// 启动后台每 15s 轻量刷新活跃 runs 的循环。
pub fn start_background_poller(handle: StateHandle) {
    let h = Arc::new(handle);
    runtime().spawn(async move {
        loop {
            tokio::time::sleep(std::time::Duration::from_secs(15)).await;
            let host_ids = Arc::new(Mutex::new(Vec::<String>::new()));
            let ids_c = host_ids.clone();
            h.update(move |st, tx| { tx.instant();
                if let Ok(mut g) = ids_c.lock() {
                    *g = st.hosts.iter().filter(|x| x.online).map(|x| x.id.clone()).collect();
                }
            });
            tokio::time::sleep(std::time::Duration::from_millis(80)).await;
            let list = host_ids.lock().map(|g| g.clone()).unwrap_or_default();
            if !list.is_empty() {
                refresh_all_runs((*h).clone(), list);
            }
        }
    });
}

/// 附件输出目录：优先 `$XDG_CACHE_HOME/conch-rune/attachments`，默认 `<home>/.cache/conch-rune/attachments`。
pub fn attachments_dir() -> PathBuf {
    let base = std::env::var("XDG_CACHE_HOME")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home_dir().join(".cache"));
    let dir = base.join("conch-rune/attachments");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

/// 解析二进制 P6 PPM（`grim -t ppm -` 输出）为 `(width, height, rgba_bytes)`。
pub fn decode_ppm_rgba(bytes: &[u8]) -> Result<(u32, u32, Vec<u8>), String> {
    let mut i = 0usize;
    let next_token = |idx: &mut usize| -> Option<String> {
        while *idx < bytes.len() {
            let b = bytes[*idx];
            if b.is_ascii_whitespace() {
                *idx += 1;
            } else if b == b'#' {
                while *idx < bytes.len() && bytes[*idx] != b'\n' {
                    *idx += 1;
                }
            } else {
                break;
            }
        }
        let start = *idx;
        while *idx < bytes.len() && !bytes[*idx].is_ascii_whitespace() && bytes[*idx] != b'#' {
            *idx += 1;
        }
        if *idx > start {
            String::from_utf8(bytes[start..*idx].to_vec()).ok()
        } else {
            None
        }
    };

    let magic = next_token(&mut i).ok_or_else(|| "PPM 缺少魔数".to_string())?;
    if magic != "P6" {
        return Err(format!("不支持的 PPM 格式：{magic}"));
    }
    let w: u32 = next_token(&mut i)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| "PPM 宽度无效".to_string())?;
    let h: u32 = next_token(&mut i)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| "PPM 高度无效".to_string())?;
    let maxv: u32 = next_token(&mut i)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| "PPM maxval 无效".to_string())?;
    if maxv != 255 || w == 0 || h == 0 {
        return Err(format!("PPM 参数异常：{w}x{h} max={maxv}"));
    }
    // 跳过 maxval 后的单个空白分隔字节
    if i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    let expected = (w as usize) * (h as usize) * 3;
    if bytes.len().saturating_sub(i) < expected {
        return Err("PPM 像素数据不完整".into());
    }
    let rgb = &bytes[i..i + expected];
    let mut rgba = Vec::with_capacity((w as usize) * (h as usize) * 4);
    for px in rgb.chunks_exact(3) {
        rgba.push(px[0]);
        rgba.push(px[1]);
        rgba.push(px[2]);
        rgba.push(255);
    }
    Ok((w, h, rgba))
}

fn is_image_ext(path: &str) -> bool {
    crate::preview::kind_for_path(path) == crate::preview::PreviewKind::Image
}

/// 用 rune 原生图片解码器（PNG/JPEG/WebP/GIF/BMP/ICO/SVG）生成 96px 缩略图，不依赖外部 Python/PIL。
async fn make_image_thumb_async(path: &str) -> (Option<(u32, u32)>, Option<rune::Pixels>) {
    let path = path.to_string();
    let res = tokio::task::spawn_blocking(move || -> Option<((u32, u32), rune::Pixels)> {
        let bytes = std::fs::read(&path).ok()?;
        let cache = rune::ImageCache::new(std::sync::Arc::new(|| {}));
        let img = cache.load_scaled(bytes, 96.0, 1.0);
        img.wait().ok()?;
        let dims = img
            .intrinsic_size()
            .map(|s| (s[0].round().max(1.0) as u32, s[1].round().max(1.0) as u32))
            .or_else(|| img.size().map(|s| (s[0].max(1), s[1].max(1))))?;
        let (w, h, rgba) = img.pixels().to_rgba()?;
        if w == 0 || h == 0 {
            return None;
        }
        Some((dims, build_thumb_from_rgba(w, h, &rgba, 96)))
    })
    .await
    .ok()
    .flatten();
    match res {
        Some((dims, px)) => (Some(dims), Some(px)),
        None => (None, None),
    }
}

pub fn build_thumb_from_rgba(w: u32, h: u32, rgba: &[u8], max_side: u32) -> rune::Pixels {
    if w == 0 || h == 0 {
        return rune::Pixels::new();
    }
    let scale = (max_side as f32 / w.max(h) as f32).min(1.0);
    let tw = ((w as f32 * scale).round() as u32).max(1);
    let th = ((h as f32 * scale).round() as u32).max(1);
    let mut out = vec![0u8; (tw as usize) * (th as usize) * 4];
    for ty in 0..th {
        let sy = ((ty as f32 / th as f32) * h as f32).min((h - 1) as f32) as u32;
        for tx in 0..tw {
            let sx = ((tx as f32 / tw as f32) * w as f32).min((w - 1) as f32) as u32;
            let si = ((sy * w + sx) * 4) as usize;
            let di = ((ty * tw + tx) * 4) as usize;
            out[di..di + 4].copy_from_slice(&rgba[si..si + 4]);
        }
    }
    rune::Pixels::from_rgba(tw, th, out)
}

async fn build_attachment_from_path(path: String) -> Option<crate::model::Attachment> {
    let meta = std::fs::metadata(&path).ok()?;
    let name = PathBuf::from(&path)
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| path.clone());
    let is_image = is_image_ext(&path);
    let (dimensions, thumb) = if is_image {
        make_image_thumb_async(&path).await
    } else {
        (None, None)
    };
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    Some(crate::model::Attachment {
        id: format!("att-{ts}"),
        path,
        name,
        size_bytes: meta.len(),
        is_image,
        dimensions,
        thumb,
    })
}

/// 打开原生多文件选择器（zenity）并将选中文件挂载到目标输入框。
pub fn pick_files_for_target(handle: StateHandle, target: crate::AttachTarget) {
    runtime().spawn(async move {
        let out = Command::new("zenity")
            .args([
                "--file-selection",
                "--multiple",
                "--separator=\n",
                "--title=选择文件或图片",
            ])
            .output()
            .await;
        let Ok(out) = out else { return };
        if !out.status.success() {
            return;
        }
        let stdout = String::from_utf8_lossy(&out.stdout);
        let mut built = Vec::new();
        for ln in stdout.lines() {
            let p = ln.trim();
            if p.is_empty() {
                continue;
            }
            if let Some(att) = build_attachment_from_path(p.to_string()).await {
                built.push(att);
            }
        }
        if built.is_empty() {
            return;
        }
        handle.update(move |st, tx| {
            tx.instant();
            for att in built {
                st.push_attachment(&target, att);
            }
        });
    });
}

/// 从系统剪贴板粘贴 PNG 图片作为附件（Linux Wayland / macOS / Windows）。
pub fn paste_clipboard_image_for_target(handle: StateHandle, target: crate::AttachTarget) {
    runtime().spawn(async move {
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let path = attachments_dir().join(format!("clip-{ts}.png"));

        #[cfg(target_os = "macos")]
        {
            let script = format!(
                "set f to POSIX file \"{}\"\n\
                 try\n\
                   set d to the clipboard as «class PNGf»\n\
                   set refn to open for access f with write permission\n\
                   set eof refn to 0\n\
                   write d to refn\n\
                   close access refn\n\
                 on error\n\
                   error number -1\n\
                 end try",
                path.to_string_lossy().replace('\"', "\\\"")
            );
            let Ok(out) = Command::new("osascript").args(["-e", &script]).output().await else {
                return;
            };
            if !out.status.success() || !path.exists() {
                return;
            }
        }
        #[cfg(target_os = "windows")]
        {
            let ps = format!(
                "Add-Type -AssemblyName System.Windows.Forms; \
                 $img = [System.Windows.Forms.Clipboard]::GetImage(); \
                 if ($null -eq $img) {{ exit 1 }}; \
                 $img.Save('{}', [System.Drawing.Imaging.ImageFormat]::Png)",
                path.to_string_lossy().replace('\'', "''")
            );
            let Ok(out) = Command::new("powershell").args(["-NoProfile", "-Command", &ps]).output().await else {
                return;
            };
            if !out.status.success() || !path.exists() {
                return;
            }
        }
        #[cfg(all(unix, not(target_os = "macos")))]
        {
            let Ok(types) = Command::new("wl-paste").arg("--list-types").output().await else {
                return;
            };
            let list = String::from_utf8_lossy(&types.stdout);
            if !list.lines().any(|l| l.trim() == "image/png") {
                return;
            }
            let Ok(img) = Command::new("wl-paste").args(["--type", "image/png"]).output().await else {
                return;
            };
            if !img.status.success() || img.stdout.is_empty() {
                return;
            }
            if std::fs::write(&path, &img.stdout).is_err() {
                return;
            }
        }

        let Some(att) = build_attachment_from_path(path.to_string_lossy().to_string()).await else {
            return;
        };
        handle.update(move |st, tx| {
            tx.instant();
            st.push_attachment(&target, att);
        });
    });
}

/// 微信风格全屏自由拉框截图：
/// 1. 若选择「隐藏当前窗口」，先隐藏 Conch 窗口；
/// 2. 立即拉起 Wayland 全屏 1:1 自由框选（`slurp`），像微信一样在屏幕上用鼠标自由拖出截图框并实时看尺寸；
/// 3. 截取该选区高清原图后，恢复窗口并在编辑浮层中变小展示，随时支持二次调选框大小 + □ 红框 + ✎ 红笔圈画！
pub fn capture_screen_for_editor(handle: StateHandle, target: crate::AttachTarget, hide_window: bool) {
    runtime().spawn(async move {
        if hide_window {
            handle.hide();
            tokio::time::sleep(std::time::Duration::from_millis(220)).await;
        }

        let slurp_out = Command::new("slurp")
            .args(["-d", "-b", "00000078", "-c", "38D0E8FF", "-s", "00000000", "-w", "2"])
            .output()
            .await;

        let region = match slurp_out {
            Ok(o) if o.status.success() => String::from_utf8_lossy(&o.stdout).trim().to_string(),
            _ => {
                if hide_window {
                    handle.open();
                }
                return;
            }
        };
        if region.is_empty() {
            if hide_window {
                handle.open();
            }
            return;
        }

        // 等 slurp 遮罩层在合成器上彻底撤离一帧后再抓像素，避免截到暗幕残影
        tokio::time::sleep(std::time::Duration::from_millis(60)).await;
        let out = Command::new("grim").args(["-g", &region, "-t", "ppm", "-"]).output().await;

        if hide_window {
            handle.open();
        }

        let Ok(out) = out else { return };
        if !out.status.success() {
            return;
        }
        let Ok((w, h, rgba)) = decode_ppm_rgba(&out.stdout) else {
            return;
        };
        let pixels = rune::Pixels::from_rgba(w, h, rgba.clone());
        handle.update(move |st, tx| {
            tx.instant();
            st.screenshot_editor = Some(crate::ui::screenshot::ScreenshotEditorState::new_cropped(
                target,
                None,
                w,
                h,
                rgba,
                pixels,
            ));
        });
    });
}

/// 将已附加的图片文件重新加载进标注编辑器，支持再次调选框/画红框/画红圈。
pub fn open_image_in_editor(
    handle: StateHandle,
    target: crate::AttachTarget,
    replace_att_id: String,
    path: String,
) {
    runtime().spawn(async move {
        let py = r#"
import sys
from PIL import Image
im = Image.open(sys.argv[1]).convert("RGBA")
w, h = im.size
sys.stdout.buffer.write(f"{w} {h}\n".encode())
sys.stdout.buffer.write(im.tobytes())
"#;
        let Ok(out) = Command::new("python3").args(["-c", py, &path]).output().await else {
            return;
        };
        if !out.status.success() {
            return;
        }
        let Some(nl) = out.stdout.iter().position(|&b| b == b'\n') else {
            return;
        };
        let head = String::from_utf8_lossy(&out.stdout[..nl]);
        let nums: Vec<u32> = head.split_whitespace().filter_map(|s| s.parse().ok()).collect();
        if nums.len() != 2 {
            return;
        }
        let (w, h) = (nums[0], nums[1]);
        let rgba = out.stdout[nl + 1..].to_vec();
        if rgba.len() != (w as usize) * (h as usize) * 4 || w == 0 || h == 0 {
            return;
        }
        let pixels = rune::Pixels::from_rgba(w, h, rgba.clone());
        handle.update(move |st, tx| {
            tx.instant();
            st.screenshot_editor = Some(crate::ui::screenshot::ScreenshotEditorState::new_cropped(
                target,
                Some(replace_att_id),
                w,
                h,
                rgba,
                pixels,
            ));
        });
    });
}

/// 将本地图片文件写入 Wayland 剪贴板（用于输入框小图右键「复制 / 剪切」）。
pub fn copy_image_file_to_clipboard(path: String) {
    runtime().spawn(async move {
        if let Ok(bytes) = std::fs::read(&path) {
            copy_png_to_clipboard(bytes);
        }
    });
}

/// 将 PNG 字节同步写入系统剪贴板（Linux Wayland / macOS / Windows 后台静默执行）。
pub fn copy_png_to_clipboard(png_bytes: Vec<u8>) {
    runtime().spawn(async move {
        #[cfg(target_os = "macos")]
        {
            let tmp = attachments_dir().join("clip-out.png");
            if std::fs::write(&tmp, &png_bytes).is_err() {
                return;
            }
            let script = format!(
                "set the clipboard to (read (POSIX file \"{}\") as «class PNGf»)",
                tmp.to_string_lossy().replace('\"', "\\\"")
            );
            let _ = Command::new("osascript").args(["-e", &script]).output().await;
            return;
        }
        #[cfg(target_os = "windows")]
        {
            let tmp = attachments_dir().join("clip-out.png");
            if std::fs::write(&tmp, &png_bytes).is_err() {
                return;
            }
            let ps = format!(
                "Add-Type -AssemblyName System.Windows.Forms; \
                 $img = [System.Drawing.Image]::FromFile('{}'); \
                 [System.Windows.Forms.Clipboard]::SetImage($img); \
                 $img.Dispose()",
                tmp.to_string_lossy().replace('\'', "''")
            );
            let _ = Command::new("powershell").args(["-NoProfile", "-Command", &ps]).output().await;
            return;
        }
        #[cfg(all(unix, not(target_os = "macos")))]
        {
            let Ok(mut child) = Command::new("wl-copy")
                .args(["--type", "image/png"])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
            else {
                return;
            };
            if let Some(mut stdin) = child.stdin.take() {
                use tokio::io::AsyncWriteExt;
                let _ = stdin.write_all(&png_bytes).await;
                let _ = stdin.shutdown().await;
            }
            let _ = child.wait().await;
        }
    });
}

/// 若发送目标是远端 SSH 主机，自动将本地附件同步上传至远端 `/tmp/conch-attachments/` 后再启动回合。
#[allow(clippy::too_many_arguments)]
pub fn start_turn_with_attachments(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    kind: AgentKind,
    cwd: String,
    prompt: String,
    attachments: Vec<crate::model::Attachment>,
    session_id: Option<String>,
    isolate_worktree: bool,
    model_override: Option<String>,
    permission: PermissionPolicy,
) {
    if attachments.is_empty() || host_id == "local" {
        let full_prompt = compose_prompt_with_paths(&prompt, &attachments, None);
        start_turn_configured(
            handle,
            conv_id,
            host_id,
            kind,
            cwd,
            full_prompt,
            session_id,
            isolate_worktree,
            model_override,
            permission,
        );
        return;
    }

    runtime().spawn(async move {
        let mut remote_paths = Vec::with_capacity(attachments.len());
        let _ = run_capture(&host_id, "mkdir -p /tmp/conch-attachments", 6).await;
        for att in &attachments {
            let safe_name: String = att
                .name
                .chars()
                .map(|ch| if ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-' | '_') { ch } else { '_' })
                .collect();
            let remote_path = format!("/tmp/conch-attachments/{}-{}", att.id, safe_name);
            let dst = format!("{host_id}:{remote_path}");
            let ok = Command::new("scp")
                .args([
                    "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=6",
                    "-o", "ControlMaster=auto",
                    "-o", "ControlPersist=120s",
                    "-o", "ControlPath=/tmp/conch-rune-cm-%r@%h:%p",
                    &att.path,
                    &dst,
                ])
                .status()
                .await
                .map(|s| s.success())
                .unwrap_or(false);
            if ok {
                remote_paths.push(remote_path);
            } else {
                remote_paths.push(att.path.clone());
            }
        }
        let full_prompt = compose_prompt_with_paths(&prompt, &attachments, Some(&remote_paths));
        start_turn_configured(
            handle,
            conv_id,
            host_id,
            kind,
            cwd,
            full_prompt,
            session_id,
            isolate_worktree,
            model_override,
            permission,
        );
    });
}

pub fn compose_prompt_with_paths(
    prompt: &str,
    attachments: &[crate::model::Attachment],
    override_paths: Option<&[String]>,
) -> String {
    if attachments.is_empty() {
        return prompt.to_string();
    }
    let mut lines = Vec::new();
    for (i, att) in attachments.iter().enumerate() {
        let p = override_paths
            .and_then(|v| v.get(i))
            .map(String::as_str)
            .unwrap_or(att.path.as_str());
        let tag = if att.is_image { "附件图片" } else { "附件文件" };
        lines.push(format!("[{tag}: {p}]"));
    }
    let header = lines.join("\n");
    if prompt.trim().is_empty() {
        format!("{header}\n请查看以上附件内容。")
    } else {
        format!("{header}\n\n{prompt}")
    }
}

fn parse_iso8601_countdown(raw: &str) -> String {
    let s = raw.trim();
    if s.is_empty() {
        return String::new();
    }
    // 解析 YYYY-MM-DDTHH:MM:SS(.frac)?(Z|+HH:MM)
    let bytes = s.as_bytes();
    if bytes.len() < 19 || bytes[4] != b'-' || bytes[7] != b'-' {
        return String::new();
    }
    let y: i64 = s[0..4].parse().unwrap_or(0);
    let mo: i64 = s[5..7].parse().unwrap_or(0);
    let d: i64 = s[8..10].parse().unwrap_or(0);
    let hh: i64 = s[11..13].parse().unwrap_or(0);
    let mm: i64 = s[14..16].parse().unwrap_or(0);
    let ss: i64 = s[17..19].parse().unwrap_or(0);
    if y < 2020 || !(1..=12).contains(&mo) || !(1..=31).contains(&d) {
        return String::new();
    }
    // Civil date to Unix days (Howard Hinnant algorithm)
    let y_adj = if mo <= 2 { y - 1 } else { y };
    let era = y_adj.div_euclid(400);
    let yoe = y_adj.rem_euclid(400);
    let m_adj = if mo > 2 { mo - 3 } else { mo + 9 };
    let doy = (153 * m_adj + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146097 + doe - 719468;
    let target_utc = days * 86400 + hh * 3600 + mm * 60 + ss;
    let now = now_unix_secs() as i64;
    let diff = target_utc - now;
    if diff <= 0 {
        return String::new();
    }
    let mins = (diff / 60).max(1);
    let hours = mins / 60;
    let d_rem = hours / 24;
    if d_rem > 0 {
        format!("{d_rem}d{}h", hours % 24)
    } else if hours > 0 {
        format!("{hours}h{}m", mins % 60)
    } else {
        format!("{mins}m")
    }
}

fn localized_quota_title(label: &str, title: &str) -> String {
    let ll = label.to_ascii_lowercase();
    let lt = title.to_ascii_lowercase();
    if lt == "session" || ll.contains("5-hour") || ll.contains("5h") {
        return "5h 窗口".into();
    }
    if lt == "weekly" || ll == "weekly (7-day)" || (ll.contains("7-day") && lt.is_empty()) {
        return "周额度".into();
    }
    if lt == "monthly" || ll.contains("30-day") {
        return "月额度".into();
    }
    if !title.is_empty() {
        title.to_string()
    } else if !label.is_empty() {
        label.to_string()
    } else {
        "额度".into()
    }
}

fn build_segments_from_stats(used: u64, limit: u64, ts: Option<&Value>) -> Vec<ContextSegment> {
    if used == 0 || limit == 0 {
        return Vec::new();
    }
    if let Some(ts) = ts {
        let total = ts.get("totalTokens").and_then(Value::as_u64).unwrap_or(0);
        if total > 0 {
            let sys_raw = ts.get("systemTokens").and_then(Value::as_f64).unwrap_or(0.0);
            let msg_raw = ts.get("userTokens").and_then(Value::as_f64).unwrap_or(0.0)
                + ts.get("assistantTokens").and_then(Value::as_f64).unwrap_or(0.0);
            let tool_raw = ts.get("toolTokens").and_then(Value::as_f64).unwrap_or(0.0);
            let sum = (sys_raw + msg_raw + tool_raw).max(1.0);
            let used_f = used as f64;
            let lim_f = limit as f64;
            let sys_tok = (used_f * (sys_raw / sum)).round() as u64;
            let tool_tok = (used_f * (tool_raw / sum)).round() as u64;
            let msg_tok = used.saturating_sub(sys_tok).saturating_sub(tool_tok);
            return vec![
                ContextSegment {
                    kind: "system".into(),
                    label: "系统与规则".into(),
                    tokens: sys_tok,
                    window_fraction: (sys_tok as f64 / lim_f) as f32,
                },
                ContextSegment {
                    kind: "messages".into(),
                    label: "对话消息".into(),
                    tokens: msg_tok,
                    window_fraction: (msg_tok as f64 / lim_f) as f32,
                },
                ContextSegment {
                    kind: "tools".into(),
                    label: "工具输出".into(),
                    tokens: tool_tok,
                    window_fraction: (tool_tok as f64 / lim_f) as f32,
                },
            ];
        }
    }
    AgentUsageSnapshot::fallback_segments(used, limit)
}

fn merge_omarchy_into_snapshot(snap: &mut AgentUsageSnapshot, om: &Value, kind: AgentKind) {
    if let Some(name) = om.get("name").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        if snap.provider_name.is_empty() {
            snap.provider_name = name.to_string();
        }
    }
    if let Some(tier) = om.get("tierLabel").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        if snap.tier_label.is_empty() {
            snap.tier_label = tier.to_string();
        }
    }
    if let Some(st) = om.get("usageStatusText").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        snap.usage_status_text = st.to_string();
    }
    if let Some(ah) = om.get("authHelpText").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        snap.auth_help_text = ah.to_string();
    }
    if let Some(tt) = om.get("todayTotalTokens").and_then(Value::as_u64).filter(|&n| n > 0) {
        snap.today_total_tokens = tt;
    }
    let is_stale = om.get("limitsStale").and_then(Value::as_bool).unwrap_or(false);
    if snap.groups.is_empty() {
        let mut windows = Vec::new();
        if let Some(arr) = om.get("limits").and_then(Value::as_array) {
            for (i, item) in arr.iter().enumerate() {
                let Some(used_pct) = item.get("percent").and_then(Value::as_f64) else { continue };
                if used_pct < 0.0 {
                    continue;
                }
                let label = item.get("label").and_then(Value::as_str).unwrap_or("");
                let raw_title = item.get("title").and_then(Value::as_str).unwrap_or("");
                let title = localized_quota_title(label, raw_title);
                let reset = item
                    .get("resetsAt")
                    .and_then(Value::as_str)
                    .map(parse_iso8601_countdown)
                    .unwrap_or_default();
                windows.push(QuotaWindow {
                    id: format!("om-{i}"),
                    title,
                    remaining: (1.0 - used_pct).clamp(0.0, 1.0) as f32,
                    reset_countdown: reset,
                    is_stale,
                });
            }
        }
        if !windows.is_empty() {
            let gname = om
                .get("name")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or(kind.display_name())
                .to_string();
            snap.groups.push(QuotaGroup {
                id: om.get("id").and_then(Value::as_str).unwrap_or(kind.cli_name()).into(),
                short_name: gname.clone(),
                display_name: gname,
                windows,
            });
        }
    }
    if let Some(bal) = om.get("balance").and_then(Value::as_object) {
        if let Some(rem) = bal.get("remaining").and_then(Value::as_f64) {
            snap.balance = Some(AccountBalance {
                remaining: rem,
                funded: bal.get("funded").and_then(Value::as_f64).unwrap_or(0.0),
                spent: bal.get("spent").and_then(Value::as_f64).unwrap_or(0.0),
                currency: bal
                    .get("currency")
                    .and_then(Value::as_str)
                    .unwrap_or("USD")
                    .to_string(),
            });
        }
    }
}

pub fn parse_usage_snapshot_json(raw: &str, kind: AgentKind) -> Option<AgentUsageSnapshot> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    // 兼容前置噪声行，取最后一个合法 JSON 对象行
    let root: Value = serde_json::from_str(trimmed).ok().or_else(|| {
        trimmed
            .lines()
            .rev()
            .find_map(|ln| serde_json::from_str::<Value>(ln.trim()).ok())
    })?;
    let source = root.get("source").and_then(Value::as_str).unwrap_or("");
    let mut snap = AgentUsageSnapshot {
        provider_name: kind.display_name().to_string(),
        max_tokens: kind.default_context_window(),
        updated_at_secs: now_unix_secs(),
        ..Default::default()
    };

    if source == "obsidian-prism" {
        snap.provider_name = "Antigravity".into();
        snap.tier_label = root.get("tierLabel").and_then(Value::as_str).unwrap_or("").into();
        snap.today_total_tokens = root.get("todayTotalTokens").and_then(Value::as_u64).unwrap_or(0);
        if let Some(groups) = root.get("groups").and_then(Value::as_array) {
            for g in groups {
                let raw_id = g.get("id").and_then(Value::as_str).unwrap_or("");
                let raw_name = g.get("name").and_then(Value::as_str).unwrap_or(raw_id);
                let lower = format!("{raw_id} {raw_name}").to_ascii_lowercase();
                let (short_name, display_name) = if lower.contains("claude") || lower.contains("gpt") || raw_id == "3p" {
                    ("Claude".to_string(), "Claude / GPT".to_string())
                } else if lower.contains("argon") {
                    ("Argon".to_string(), "Gemini (Argon)".to_string())
                } else if lower.contains("gemini") || lower.contains("google") {
                    ("Gemini".to_string(), "Gemini".to_string())
                } else {
                    (raw_name.chars().take(10).collect(), raw_name.to_string())
                };
                let mut windows = Vec::new();
                if let Some(wmap) = g.get("windows").and_then(Value::as_object) {
                    for (wk, title) in [("5h", "5h 窗口"), ("weekly", "周额度")] {
                        if let Some(wobj) = wmap.get(wk) {
                            if wobj.get("available").and_then(Value::as_bool) == Some(false)
                                || wobj.get("disabled").and_then(Value::as_bool) == Some(true)
                            {
                                continue;
                            }
                            let expired = wobj.get("expired").and_then(Value::as_bool) == Some(true);
                            let rem = if expired {
                                Some(1.0)
                            } else {
                                wobj.get("remaining").and_then(Value::as_f64).map(|r| r.clamp(0.0, 1.0))
                            };
                            if let Some(r) = rem {
                                let reset = wobj
                                    .get("resetAt")
                                    .and_then(Value::as_str)
                                    .map(parse_iso8601_countdown)
                                    .unwrap_or_default();
                                windows.push(QuotaWindow {
                                    id: format!("{raw_id}-{wk}"),
                                    title: title.into(),
                                    remaining: r as f32,
                                    reset_countdown: reset,
                                    is_stale: false,
                                });
                            }
                        }
                    }
                }
                if !windows.is_empty() {
                    snap.groups.push(QuotaGroup {
                        id: if raw_id.is_empty() { short_name.to_ascii_lowercase() } else { raw_id.into() },
                        short_name,
                        display_name,
                        windows,
                    });
                }
            }
        }
        if let Some(sp) = root.get("speed").and_then(Value::as_object) {
            let ctx = sp.get("context");
            let used = ctx.and_then(|c| c.get("usedTokens")).and_then(Value::as_u64).unwrap_or(0);
            let max_t = ctx
                .and_then(|c| c.get("maxTokens"))
                .and_then(Value::as_u64)
                .filter(|&n| n > 0)
                .unwrap_or(512_000);
            snap.used_tokens = used;
            snap.max_tokens = max_t;
            snap.model = ctx
                .and_then(|c| c.get("model"))
                .and_then(Value::as_str)
                .or_else(|| sp.get("model").and_then(Value::as_str))
                .unwrap_or("")
                .to_string();
            snap.ttft_seconds = sp.get("ttftSeconds").and_then(Value::as_f64);
            snap.tps = sp.get("tps").and_then(Value::as_f64);
            snap.latest_tps = sp.get("latestTps").and_then(Value::as_f64);
            snap.turn_count = sp.get("turns").and_then(Value::as_u64).unwrap_or(0);
            if let Some(cache) = sp.get("cache") {
                snap.cache_hit_rate = cache.get("hitRate").and_then(Value::as_f64);
                snap.cached_tokens = cache.get("cachedTokens").and_then(Value::as_u64).unwrap_or(0);
                snap.uncached_tokens = cache.get("uncachedTokens").and_then(Value::as_u64).unwrap_or(0);
                snap.input_tokens = cache
                    .get("inputTokens")
                    .and_then(Value::as_u64)
                    .unwrap_or_else(|| snap.cached_tokens.saturating_add(snap.uncached_tokens));
                snap.output_tokens = cache.get("outputTokens").and_then(Value::as_u64).unwrap_or(0);
            }
            snap.segments = build_segments_from_stats(used, max_t, sp.get("transcriptStats"));
            snap.has_session_telemetry = used > 0 || snap.input_tokens > 0 || snap.output_tokens > 0;
        }
        // 当 obsidian-prism 离线未返回 groups 时，自动用 omarchy/agy.json 补齐实时 5h/周额度与今日总量
        if let Some(om) = root.get("omarchy").filter(|v| v.is_object()) {
            merge_omarchy_into_snapshot(&mut snap, om, kind);
        }
        return Some(snap);
    }

    if source == "conch-combined" {
        if let Some(om) = root.get("omarchy").filter(|v| v.is_object()) {
            merge_omarchy_into_snapshot(&mut snap, om, kind);
        }
        if let Some(tel) = root.get("telemetry").filter(|v| v.is_object()) {
            let used = tel.get("usedTokens").and_then(Value::as_u64).unwrap_or(0);
            let max_t = tel
                .get("maxTokens")
                .and_then(Value::as_u64)
                .filter(|&n| n > 0)
                .unwrap_or(kind.default_context_window());
            snap.used_tokens = used;
            snap.max_tokens = max_t;
            snap.model = tel.get("model").and_then(Value::as_str).unwrap_or("").to_string();
            snap.input_tokens = tel.get("inputTokens").and_then(Value::as_u64).unwrap_or(0);
            snap.cached_tokens = tel.get("cachedTokens").and_then(Value::as_u64).unwrap_or(0);
            snap.uncached_tokens = tel.get("uncachedTokens").and_then(Value::as_u64).unwrap_or(0);
            snap.output_tokens = tel.get("outputTokens").and_then(Value::as_u64).unwrap_or(0);
            snap.cache_hit_rate = tel.get("hitRate").and_then(Value::as_f64).filter(|_| snap.input_tokens > 0);
            snap.turn_count = tel.get("turns").and_then(Value::as_u64).unwrap_or(0);
            snap.ttft_seconds = tel.get("ttftSeconds").and_then(Value::as_f64);
            snap.tps = tel.get("tps").and_then(Value::as_f64);
            snap.latest_tps = tel.get("latestTps").and_then(Value::as_f64);
            snap.segments = build_segments_from_stats(used, max_t, tel.get("transcriptStats"));
            snap.has_session_telemetry = used > 0 || snap.input_tokens > 0 || snap.output_tokens > 0;
        }
        return Some(snap);
    }

    // 回退：直接解析 Omarchy usage JSON
    if root.get("id").is_some() {
        merge_omarchy_into_snapshot(&mut snap, &root, kind);
        return Some(snap);
    }
    None
}

/// 异步拉取当前会话的真实上下文遥测 + 账户实时配额（对齐手机 Conch `AgentUsageStore.load`）。
pub fn fetch_conversation_usage(
    handle: StateHandle,
    conv_id: String,
    host_id: String,
    kind: AgentKind,
    session_id: Option<String>,
    force: bool,
) {
    let h_mark = handle.clone();
    let cid_mark = conv_id.clone();
    h_mark.update(move |st, tx| {
        tx.instant();
        if let Some(c) = st.conversations.iter_mut().find(|x| x.id == cid_mark) {
            c.loading_telemetry = true;
        }
    });

    runtime().spawn(async move {
        let script = scripts::fetch_usage_telemetry_script(kind, session_id.as_deref(), force);
        let timeout = if force { 18 } else { 12 };
        let res = run_capture(&host_id, &script, timeout).await;
        let parsed = res.ok().and_then(|out| parse_usage_snapshot_json(&out, kind));

        handle.update(move |st, tx| {
            tx.instant();
            if let Some(c) = st.conversations.iter_mut().find(|x| x.id == conv_id) {
                c.loading_telemetry = false;
                if let Some(snap) = parsed {
                    if snap.has_session_telemetry && snap.used_tokens > 0 {
                        c.usage.input_tokens = snap.uncached_tokens.max(if snap.cached_tokens == 0 { snap.used_tokens } else { 0 });
                        c.usage.cache_read_tokens = snap.cached_tokens;
                        c.usage.output_tokens = snap.output_tokens;
                        c.usage.context_window = snap.max_tokens;
                        if !snap.model.is_empty() {
                            c.usage.model_name = snap.model.clone();
                        }
                        c.usage.exact = true;
                    }
                    c.live_telemetry = Some(snap);
                }
            }
        });
    });
}
