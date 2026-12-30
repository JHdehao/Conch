//! Conch-Rune 本地控制面（Unix Domain Socket）+ `conch-rune ctl` CLI + `conch-rune mcp` stdio 桥。
//!
//! 职责：
//! - 桌面端启动时自动监听 `~/.conch/rune-ctl-<pid>.sock`（并维护 `~/.conch/rune-ctl.sock` 软链），
//!   让任意总控代理（Agy / Claude Code / Codex / Freehand / Dsh，本机或通过 SSH `-R` 反向转发的远端）
//!   以统一协议派发隔离 Worker、查看精炼战报、按需审查 Diff、打回修改或合并分支。
//! - 同一二进制支持：
//!   - `conch-rune ctl <subcmd> ...`：零配置、跨代理通吃的命令通道（通过 `$CONCH_CTL_SOCK` / `$CONCH_ORCH_ID` 自动鉴权）；
//!   - `conch-rune mcp`：标准 JSON-RPC 2.0 MCP stdio 桥，将强 Schema 编排工具透传到本地控制面。

mod cli;
mod dispatch;

pub use cli::{run_ctl_cli, run_mcp_bridge};
use dispatch::dispatch_request;

#[cfg(not(unix))]
use std::net::TcpStream as StdTcpStream;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
#[cfg(unix)]
use std::os::unix::net::UnixStream as StdUnixStream;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
#[cfg(not(unix))]
use tokio::net::TcpListener;
#[cfg(unix)]
use tokio::net::UnixListener;

use crate::StateHandle;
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

fn default_conch_dir() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
    PathBuf::from(home).join(".conch")
}

/// 判断给定路径是否为本机默认软链 `~/.conch/rune-ctl.sock`（而非自定义 `CONCH_CTL_SOCK`）。
pub(super) fn is_default_ctl_symlink_path(p: &Path) -> bool {
    p == default_conch_dir().join("rune-ctl.sock")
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
    default_conch_dir().join("rune-ctl.sock")
}

pub fn headless_socket_path() -> PathBuf {
    default_conch_dir().join("rune-ctl-headless.sock")
}

/// GUI 退出时若独立无头守护存活，将 `~/.conch/rune-ctl.sock` 软链平滑切回无头守护（不碰自定义 `CONCH_CTL_SOCK`）。
pub fn restore_headless_symlink_if_alive() {
    let hs = headless_socket_path();
    let latest = default_conch_dir().join("rune-ctl.sock");
    #[cfg(unix)]
    if StdUnixStream::connect(&hs).is_ok() && latest != hs {
        let _ = std::fs::remove_file(&latest);
        let _ = std::os::unix::fs::symlink(&hs, &latest);
    }
    #[cfg(not(unix))]
    if let Ok(addr) = std::fs::read_to_string(&hs) {
        let addr = addr.trim();
        if !addr.is_empty() && StdTcpStream::connect(addr).is_ok() && latest != hs {
            let _ = std::fs::write(&latest, addr);
        }
    }
}

/// 启动本机控制面 Unix Socket 监听服务（GUI 模式默认入口）。
pub fn start_control_server(handle: StateHandle) -> PathBuf {
    start_control_server_ex(handle, false)
}

/// 启动控制面监听：`headless == true` 绑定固定 `rune-ctl-headless.sock`（若已有存活守护则拒绝覆盖防脑裂），
/// `headless == false` 绑定 `rune-ctl-<pid>.sock` 并接管默认软链，确保桌面端与无头守护零冲突共存。
pub fn start_control_server_ex(handle: StateHandle, headless: bool) -> PathBuf {
    let dir = default_conch_dir();
    let _ = std::fs::create_dir_all(&dir);
    #[cfg(unix)]
    let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
    let sock_path = if headless {
        dir.join("rune-ctl-headless.sock")
    } else {
        dir.join(format!("rune-ctl-{}.sock", std::process::id()))
    };
    let latest_link = dir.join("rune-ctl.sock");
    // 无头守护已存活时绝不 unlink 既有监听 socket，避免脑裂。
    #[cfg(unix)]
    if headless && StdUnixStream::connect(&sock_path).is_ok() {
        eprintln!("[conch-rune] 已有存活无头控制面监听在 {}，跳过重复绑定", sock_path.display());
        let _ = CONTROL_SOCKET_PATH.set(sock_path.clone());
        return sock_path;
    }
    #[cfg(not(unix))]
    if headless
        && std::fs::read_to_string(&sock_path)
            .ok()
            .map(|a| StdTcpStream::connect(a.trim()).is_ok())
            .unwrap_or(false)
    {
        eprintln!("[conch-rune] 已有存活无头控制面监听在 {}，跳过重复绑定", sock_path.display());
        let _ = CONTROL_SOCKET_PATH.set(sock_path.clone());
        return sock_path;
    }
    let _ = std::fs::remove_file(&sock_path);
    let _ = CONTROL_SOCKET_PATH.set(sock_path.clone());

    let sock_for_task = sock_path.clone();
    runtime::spawn_bg(async move {
        #[cfg(unix)]
        {
            let Ok(listener) = UnixListener::bind(&sock_for_task) else {
                return;
            };
            let _ = std::fs::set_permissions(&sock_for_task, std::fs::Permissions::from_mode(0o600));
            // 仅在同 UID 访问时放行，防止同机其他用户通过控制面注入命令。
            let self_uid = std::fs::metadata(&sock_for_task)
                .map(|m| std::os::unix::fs::MetadataExt::uid(&m))
                .ok();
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
                if let (Some(expected_uid), Ok(cred)) = (self_uid, stream.peer_cred()) {
                    if cred.uid() != expected_uid {
                        continue;
                    }
                }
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
    fn custom_ctl_sock_is_not_treated_as_default_symlink() {
        let default_p = default_socket_path();
        assert!(is_default_ctl_symlink_path(&default_p));
        assert!(!is_default_ctl_symlink_path(Path::new("/tmp/custom-conch-ctl.sock")));
    }
}
