//! `conch-rune ctl` CLI 与标准 JSON-RPC 2.0 `conch-rune mcp` stdio 桥。

use std::io::{BufRead, Write};
#[cfg(not(unix))]
use std::net::TcpStream as StdTcpStream;
#[cfg(unix)]
use std::os::unix::net::UnixStream as StdUnixStream;
use std::path::Path;

use base64::Engine;
use serde_json::{Value, json};

use super::{CtlRequest, CtlResponse, default_socket_path, headless_socket_path, is_default_ctl_symlink_path};

/// 同步向本地控制面发送一次 JSON 请求（Unix Domain Socket / Windows Localhost TCP），供 `ctl` CLI 与 `mcp` stdio 桥复用。
/// 若默认 `rune-ctl.sock` 指向已退出的旧 GUI，自动回退连接独立无头守护 `rune-ctl-headless.sock` 并修复指针。
pub fn send_ctl_sync(sock_path: &Path, req: &CtlRequest) -> Result<CtlResponse, String> {
    #[cfg(unix)]
    let mut stream = match StdUnixStream::connect(sock_path) {
        Ok(s) => s,
        Err(first_err) => {
            let hs = headless_socket_path();
            // 仅对本机默认软链 `~/.conch/rune-ctl.sock` 回退并修复软链，绝不误删用户自定义 `CONCH_CTL_SOCK` 路径。
            if is_default_ctl_symlink_path(sock_path) && sock_path != hs {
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
            let addr = std::fs::read_to_string(p)
                .map_err(|e| format!("无法读取控制面地址文件（{}）：{e}", p.display()))?;
            StdTcpStream::connect(addr.trim())
                .map_err(|e| format!("无法连接 Conch-Rune 控制面（{}）：{e}", addr.trim()))
        };
        match connect_file(sock_path) {
            Ok(s) => s,
            Err(first_err) => {
                let hs = headless_socket_path();
                if is_default_ctl_symlink_path(sock_path) && sock_path != hs {
                    if let Ok(addr) = std::fs::read_to_string(&hs) {
                        if let Ok(s) = StdTcpStream::connect(addr.trim()) {
                            let _ = std::fs::write(sock_path, addr.trim());
                            s
                        } else {
                            return Err(first_err);
                        }
                    } else {
                        return Err(first_err);
                    }
                } else {
                    return Err(first_err);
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
  conch-rune ctl spawn --agent <claude|codex|agy|freehand|dsh> [--host <local|OCI|...>] [--cwd <dir>] [--role <名称>] [--verify <验收命令>] [--no-worktree] --task <任务内容>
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

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine;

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
    fn base64_json_ctl_request_roundtrips_cjk_and_quotes() {
        let req = CtlRequest {
            action: "room-start".into(),
            orch_id: None,
            params: json!({ "topic": "评审「跨端同步」\"边界\"", "cwd": "~/data/projects/Conch" }),
        };
        let encoded = base64::engine::general_purpose::STANDARD.encode(serde_json::to_vec(&req).unwrap());
        let decoded = decode_b64_ctl_request(&encoded).expect("decode ok");
        assert_eq!(decoded.action, "room-start");
        assert_eq!(decoded.params["topic"], "评审「跨端同步」\"边界\"");
    }
}
