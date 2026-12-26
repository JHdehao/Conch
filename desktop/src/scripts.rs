//! 100% 兼容 iOS Conch 的 POSIX sh 远端脚本生成器。
//!
//! 覆盖：主机/代理探测、活跃 `~/.conch/runs/` 列表、5 种代理启动（claude / codex / agy / freehand / dsh）、
//! 字节偏移断点续读 attach、FIFO 运行中插话、安全停止、git diff 与 git worktree。

use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;

use crate::model::{AgentKind, PermissionPolicy};

const PATH_PRELUDE: &str = r#"export PATH="$PATH:$HOME/.local/bin:$HOME/.claude/local:/opt/homebrew/bin:/usr/local/bin:$HOME/.npm-global/bin:$HOME/.bun/bin:$HOME/.volta/bin:$HOME/.cargo/bin:$HOME/.local/share/mise/shims"
if ! command -v node >/dev/null 2>&1 && [ -s "$HOME/.nvm/nvm.sh" ]; then . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1; fi"#;

pub fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

pub fn shell_path(s: &str) -> String {
    let t = s.trim();
    if t.is_empty() || t == "~" {
        return "\"$HOME\"".into();
    }
    if let Some(rest) = t.strip_prefix("~/") {
        return format!("\"$HOME\"/{}", shell_quote(rest));
    }
    shell_quote(t)
}

/// 将任意 POSIX sh 脚本 base64 封装，在目标登录 shell 下执行，彻底杜绝多层引号转义问题。
pub fn wrap_login_sh(script: &str) -> String {
    let body = format!("{PATH_PRELUDE}\n{{\n{script}\n}} </dev/null\n");
    let encoded = B64.encode(body.as_bytes());
    format!(
        "/bin/sh -c 'exec \"${{SHELL:-/bin/sh}}\" -lc \"printf %s {encoded} | base64 -d | /bin/sh\"'"
    )
}

/// 探测目标主机 HOME 与 5 种代理（claude / codex / agy / freehand / dsh）的可用性与版本。
pub fn probe_script() -> String {
    r#"echo "@@HOME $HOME"
for c in claude codex agy freehand dsh; do
  if command -v "$c" >/dev/null 2>&1; then
    v=$("$c" --version 2>&1 | head -n 1 | tr '\r\n' '  ')
    echo "@@AGENT $c ok $v"
  else
    echo "@@AGENT $c"
  fi
done"#
        .to_string()
}

/// 列出目标主机 `~/.conch/runs/` 下所有仍在进行或等待审批的活跃 run（与 iOS Conch 完全同协议）。
pub fn list_runs_script() -> String {
    r#"for d in "$HOME"/.conch/runs/*/; do
  [ -d "$d" ] || continue
  d=${d%/}
  o="$d/out"
  [ -f "$o" ] && [ ! -f "$d/exit" ] || continue
  p=$(cat "$d/pid" 2>/dev/null)
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null || continue
  tail2=$(tail -n 2 "$o" 2>/dev/null)
  if printf '%s\n' "$tail2" | grep -q -e '"stopReason":"end_turn"' -e '"stopReason":"cancelled"' -e '"type":"result"' -e '"method":"turn/completed"'; then
    continue
  fi
  waiting="0"
  printf '%s\n' "$tail2" | grep -q -e '"control_request"' -e '/requestUserInput"' -e '/requestApproval"' -e '"session/request_permission"' && waiting="1"
  if [ "$waiting" = "0" ] && [ -z "$(find "$o" -mmin -30 2>/dev/null)" ]; then
    continue
  fi
  size=$(wc -c < "$o" 2>/dev/null | tr -d ' ')
  m=$(date -r "$o" +%s 2>/dev/null || stat -c %Y "$o" 2>/dev/null)
  kind=$(sed -nE 's/.*"kind":"(([^"\\]|\\.)*)".*/\1/p' "$d/meta.json" 2>/dev/null)
  cwd=$(sed -nE 's/.*"cwd":"(([^"\\]|\\.)*)".*/\1/p' "$d/meta.json" 2>/dev/null)
  title=$(sed -nE 's/.*"title":"(([^"\\]|\\.)*)".*/\1/p' "$d/meta.json" 2>/dev/null)
  sid=$(sed -nE 's/.*"sessionId":"(([^"\\]|\\.)*)".*/\1/p' "$d/meta.json" 2>/dev/null)
  if [ -z "$sid" ]; then
    sid=$(head -n 8 "$o" 2>/dev/null | sed -nE 's/.*"sessionId":"([^"]+)".*/\1/p; s/.*"session_id":"([^"]+)".*/\1/p' | head -n 1)
  fi
  printf '{"runDir":"%s","kind":"%s","cwd":"%s","title":"%s","sessionId":"%s","mtime":%s,"size":%s,"waiting":%s}\n' "$d" "${kind:-claude}" "$cwd" "$title" "$sid" "${m:-0}" "${size:-0}" "$waiting"
done"#
        .to_string()
}

/// 断点续读已有 `~/.conch/runs/<id>/out`（与 iOS Conch `AgentScripts.attach` 完全一致）。
pub fn attach_script(run_dir: &str, offset: u64, remove_on_exit: bool) -> String {
    let dir_expr = shell_path(run_dir);
    let rm_suffix = if remove_on_exit { " && rm -rf \"$d\"" } else { "" };
    format!(
        r#"d={dir_expr}
[ -f "$d/out" ] || {{ echo "@@NORUN"; exit 0; }}
off={offset}
[ -s "$d/pid" ] && echo "@@PID $(cat "$d/pid")"
h=$(cat "$d/hold" 2>/dev/null)
[ -n "$h" ] && kill -0 "$h" 2>/dev/null && echo "@@INPUT $h"
n=0
while :; do
  size=$(wc -c < "$d/out" | tr -d ' ')
  if [ "$size" -gt "$off" ]; then
    tail -c +$((off + 1)) "$d/out" | head -c $((size - off))
    off=$size
  fi
  done=""
  [ -f "$d/exit" ] && done=1
  # Claude/Codex 的流式输入进程回合结束后仍常驻等待下一条消息，但这一回合已产出 result：
  # 接力读取到回合完成即收尾，避免附着会话永久显示「运行中」。
  if [ -z "$done" ] && tail -n 3 "$d/out" 2>/dev/null | grep -q -e '"stopReason":"end_turn"' -e '"stopReason":"cancelled"' -e '"type":"result"' -e '"method":"turn/completed"'; then
    done=1
  fi
  [ -n "$done" ] && break
  n=$((n + 1))
  if [ $((n % 20)) -eq 1 ]; then
    echo "@@ALIVE" || exit 0
    touch "$d/seen" 2>/dev/null || true
  fi
  sleep 0.35
done
[ -n "$(tail -c 1 "$d/out" 2>/dev/null)" ] && echo
if [ -f "$d/exit" ]; then echo "@@EXIT $(cat "$d/exit")"; else echo "@@EXIT 0"; fi{rm_suffix}"#
    )
}

/// 启动代理时的可选扩展配置（模型覆盖、权限档位、指挥官控制面环境变量、会话级 MCP 桥等）。
#[derive(Debug, Clone, Default)]
pub struct LaunchExtra {
    pub model_override: Option<String>,
    pub permission: PermissionPolicy,
    pub env_vars: Vec<(String, String)>,
    /// 仅对 Claude 生效：通过 `--mcp-config <inline-json>` 做会话级隔离挂载，不污染全局配置。
    pub claude_mcp_json: Option<String>,
    /// 仅对 Codex 生效：附加 `-c key=val` 覆写配置。
    pub codex_config_overrides: Vec<String>,
}

/// 带扩展环境变量、模型覆盖、权限档位与会话级 MCP 注入的 run 启动脚本生成器。
pub fn launch_run_script_ex(
    run_id: &str,
    kind: AgentKind,
    cwd: &str,
    prompt: &str,
    session_id: Option<&str>,
    extra: &LaunchExtra,
) -> String {
    let cwd_expr = shell_path(cwd);
    let title_short: String = prompt.chars().take(48).collect();
    let meta = serde_json::json!({
        "kind": kind.cli_name(),
        "cwd": cwd,
        "title": title_short,
        "sessionId": session_id.unwrap_or(""),
    });
    let meta_b64 = B64.encode(meta.to_string().as_bytes());

    let model_opt = extra
        .model_override
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let (cmd_line, initial_stdin_lines, use_fifo) = match kind {
        AgentKind::Claude => {
            let perm_val = match extra.permission {
                PermissionPolicy::Auto => "auto",
                PermissionPolicy::Ask => "default",
                PermissionPolicy::ReadOnly => "plan",
            };
            let mut args = vec![
                "claude".to_string(),
                "-p".into(),
                "--output-format".into(),
                "stream-json".into(),
                "--verbose".into(),
                "--include-partial-messages".into(),
                "--permission-mode".into(),
                perm_val.into(),
                "--input-format".into(),
                "stream-json".into(),
            ];
            if let Some(m) = model_opt {
                args.push("--model".into());
                args.push(m.into());
            }
            if let Some(mcp_json) = extra.claude_mcp_json.as_deref().filter(|s| !s.is_empty()) {
                args.push("--mcp-config".into());
                args.push(mcp_json.into());
            }
            if let Some(sid) = session_id.filter(|s| !s.is_empty()) {
                args.push("--resume".into());
                args.push(sid.into());
            }
            let cmd = args.iter().map(|a| shell_quote(a)).collect::<Vec<_>>().join(" ");
            let msg = serde_json::json!({
                "type": "user",
                "message": { "role": "user", "content": prompt }
            })
            .to_string();
            (cmd, vec![msg], true)
        }
        AgentKind::Codex => {
            let mut args = vec!["codex".to_string(), "exec".into()];
            if let Some(m) = model_opt {
                args.push("-m".into());
                args.push(m.into());
            }
            for ov in &extra.codex_config_overrides {
                args.push("-c".into());
                args.push(ov.clone());
            }
            if let Some(sid) = session_id.filter(|s| !s.is_empty()) {
                args.push("resume".into());
                args.push(sid.into());
                args.push("--json".into());
                args.push(prompt.to_string());
            } else {
                args.push("--json".into());
                match extra.permission {
                    PermissionPolicy::Auto => args.push("--full-auto".into()),
                    PermissionPolicy::Ask => {
                        args.push("--sandbox".into());
                        args.push("workspace-write".into());
                    }
                    PermissionPolicy::ReadOnly => {
                        args.push("--sandbox".into());
                        args.push("read-only".into());
                    }
                }
                args.push(prompt.to_string());
            }
            let cmd = args.iter().map(|a| shell_quote(a)).collect::<Vec<_>>().join(" ");
            (cmd, Vec::new(), false)
        }
        AgentKind::Agy => {
            let mode_val = match extra.permission {
                PermissionPolicy::Auto => "auto",
                PermissionPolicy::Ask => "accept-edits",
                PermissionPolicy::ReadOnly => "plan",
            };
            let mut args = vec![
                "agy".to_string(),
                "-p".into(),
                prompt.to_string(),
                "--output-format".into(),
                "stream-json".into(),
                "--mode".into(),
                mode_val.into(),
            ];
            if let Some(m) = model_opt {
                args.push("--model".into());
                args.push(m.into());
            }
            if let Some(sid) = session_id.filter(|s| !s.is_empty()) {
                args.push("--resume".into());
                args.push(sid.into());
            }
            let cmd = args.iter().map(|a| shell_quote(a)).collect::<Vec<_>>().join(" ");
            (cmd, Vec::new(), false)
        }
        AgentKind::Freehand => {
            let mut args = vec![
                "freehand".to_string(),
                "-p".into(),
                prompt.to_string(),
                "--json".into(),
            ];
            if let Some(m) = model_opt {
                args.push("--model".into());
                args.push(m.into());
            }
            if let Some(sid) = session_id.filter(|s| !s.is_empty()) {
                args.push("--resume".into());
                args.push(sid.into());
            }
            let cmd = args.iter().map(|a| shell_quote(a)).collect::<Vec<_>>().join(" ");
            (cmd, Vec::new(), false)
        }
        AgentKind::Dsh => {
            let args = vec![
                "dsh".to_string(),
                "--profile".into(),
                "headless".into(),
                prompt.to_string(),
            ];
            let cmd = args.iter().map(|a| shell_quote(a)).collect::<Vec<_>>().join(" ");
            (cmd, Vec::new(), false)
        }
    };

    let init_b64 = if initial_stdin_lines.is_empty() {
        String::new()
    } else {
        let joined = initial_stdin_lines.join("\n") + "\n";
        B64.encode(joined.as_bytes())
    };

    let env_prelude = extra
        .env_vars
        .iter()
        .map(|(k, v)| format!("export {k}={}", shell_quote(v)))
        .collect::<Vec<_>>()
        .join("\n");

    let run_sh_body = if use_fifo {
        format!(
            r#"#!/bin/sh
{PATH_PRELUDE}
{env_prelude}
d="$1"
cd {cwd_expr} 2>/dev/null || cd "$HOME"
mkfifo -m 600 "$d/in" 2>/dev/null || true
( sleep 86400 > "$d/in" ) >/dev/null 2>&1 &
hold=$!
echo "$hold" > "$d/hold"
{cmd_line} <"$d/in" >>"$d/out" 2>&1 &
pid=$!
echo "$pid" > "$d/pid"
if [ -n "{init_b64}" ]; then
  printf %s "{init_b64}" | base64 -d > "$d/in"
fi
wait "$pid"
rc=$?
kill "$hold" 2>/dev/null || true
echo "$rc" > "$d/exit"
"#
        )
    } else {
        format!(
            r#"#!/bin/sh
{PATH_PRELUDE}
{env_prelude}
d="$1"
cd {cwd_expr} 2>/dev/null || cd "$HOME"
{cmd_line} >>"$d/out" 2>&1 &
pid=$!
echo "$pid" > "$d/pid"
wait "$pid"
rc=$?
echo "$rc" > "$d/exit"
"#
        )
    };
    let run_sh_b64 = B64.encode(run_sh_body.as_bytes());
    let run_id_q = shell_quote(run_id);

    format!(
        r#"mkdir -p "$HOME/.conch/runs"
d="$HOME/.conch/runs/"{run_id_q}
mkdir -p "$d"
: > "$d/out"
printf %s "{meta_b64}" | base64 -d > "$d/meta.json"
printf %s "{run_sh_b64}" | base64 -d > "$d/run.sh"
chmod +x "$d/run.sh"
nohup /bin/sh "$d/run.sh" "$d" </dev/null >/dev/null 2>&1 &
echo "@@RUNDIR $d"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ -s "$d/pid" ] && break
  sleep 0.1
done
[ -s "$d/pid" ] && echo "@@PID $(cat "$d/pid")"
h=$(cat "$d/hold" 2>/dev/null)
[ -n "$h" ] && kill -0 "$h" 2>/dev/null && echo "@@INPUT $h"
off=0
n=0
while :; do
  done=""
  [ -f "$d/exit" ] && done=1
  size=$(wc -c < "$d/out" | tr -d ' ')
  if [ "$size" -gt "$off" ]; then
    tail -c +$((off + 1)) "$d/out" | head -c $((size - off))
    off=$size
  fi
  [ -n "$done" ] && break
  n=$((n + 1))
  if [ $((n % 20)) -eq 1 ]; then
    echo "@@ALIVE" || exit 0
    touch "$d/seen" 2>/dev/null || true
  fi
  sleep 0.35
done
[ -n "$(tail -c 1 "$d/out" 2>/dev/null)" ] && echo
echo "@@EXIT $(cat "$d/exit")""#
    )
}

/// 向正在运行的代理 FIFO 管道注入消息（用于 Claude/Codex/Agy 运行中插话）。
pub fn inject_script(run_dir: &str, pid: i32, line: &str) -> String {
    let pipe = format!("{}/in", run_dir.trim_end_matches('/'));
    let payload = B64.encode(format!("{line}\n").as_bytes());
    format!(
        r#"f={pipe}
kill -0 {pid} 2>/dev/null && [ -p "$f" ] || {{ echo "@@GONE"; exit 0; }}
printf %s {payload} | base64 -d >"$f" && echo "@@SENT""#,
        pipe = shell_path(&pipe)
    )
}

/// 停止指定 run 的进程树（仅用于本端发起的 run；attach 模式只断流不杀进程）。
pub fn stop_script(pid: i32, run_dir: Option<&str>) -> String {
    let rm_part = match run_dir {
        Some(d) => format!("sleep 1; rm -rf {}; ", shell_path(d)),
        None => String::new(),
    };
    format!(
        "pkill -TERM -P {pid} 2>/dev/null; kill -TERM {pid} 2>/dev/null; sleep 1.5; kill -KILL {pid} 2>/dev/null; {rm_part}true"
    )
}

/// 获取指定目录的 git diff（用于右侧 Diff 抽屉；限制输出规模，防大仓库上万行变更拖慢 UI）。
pub fn git_diff_script(cwd: &str) -> String {
    format!(
        r#"cd {} 2>/dev/null || exit 0
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {{ echo "@@NOTGIT"; exit 0; }}
git status -sb | head -n 40
stat_out=$(git diff --stat --no-color 2>/dev/null)
if [ -n "$stat_out" ]; then
  echo "---"
  printf '%s\n' "$stat_out" | tail -n 24
fi
echo "---"
total=$(git diff --no-color 2>/dev/null | wc -l | tr -d ' ')
git diff --no-color 2>/dev/null | head -n 260
if [ "${{total:-0}}" -gt 260 ]; then
  echo ""
  echo "... (共 ${{total}} 行改动，仅展示前 260 行以保持流畅)"
fi"#,
        shell_path(cwd)
    )
}

/// 在指定 Git 仓库创建隔离 Worktree（`.worktrees/<slug>`）并返回新路径，用于多 Agent 并行零冲突编排。
pub fn create_worktree_script(repo_cwd: &str, slug: &str) -> String {
    let cwd_expr = shell_path(repo_cwd);
    let slug_q = shell_quote(slug);
    format!(
        r#"cd {cwd_expr} 2>/dev/null || {{ echo "@@WT_ERR 目录不存在"; exit 0; }}
root=$(git rev-parse --show-toplevel 2>/dev/null)
if [ -z "$root" ]; then
  echo "@@WT_PATH $(pwd)"
  exit 0
fi
wt="$root/.worktrees/"{slug_q}
mkdir -p "$root/.worktrees"
if [ -f "$root/.git/info/exclude" ] && ! grep -q "^\.worktrees/$" "$root/.git/info/exclude" 2>/dev/null; then
  printf '\n.worktrees/\n' >> "$root/.git/info/exclude" 2>/dev/null || true
fi
branch="conch/"{slug_q}
if [ -d "$wt" ]; then
  echo "@@WT_PATH $wt"
  exit 0
fi
if git -C "$root" worktree add -b "$branch" "$wt" HEAD >/dev/null 2>&1 || git -C "$root" worktree add "$wt" "$branch" >/dev/null 2>&1; then
  echo "@@WT_PATH $wt"
else
  echo "@@WT_PATH $root"
fi"#
    )
}
pub fn git_worktrees_script(cwd: &str) -> String {
    format!(
        r#"cd {} 2>/dev/null || exit 0
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || exit 0
git worktree list --porcelain"#,
        shell_path(cwd)
    )
}

/// 扫描目标主机上 Claude / Codex / Antigravity / Freehand 的最近历史会话摘要，输出统一 JSONL。
pub fn list_history_sessions_script(limit_per_kind: usize) -> String {
    let body = r###"python3 - __LIMIT__ <<'CONCH_HIST_LIST'
import datetime, glob, json, os, re, sqlite3, sys, urllib.parse

limit = int(sys.argv[1])
home = os.path.expanduser("~")
results = []

def clean_title(s):
    if not s:
        return ""
    s = re.sub(r"<USER_REQUEST>\s*", "", s)
    s = re.sub(r"</USER_REQUEST>.*", "", s, flags=re.S)
    if "</context>" in s:
        s = s.split("</context>", 1)[-1]
    if "</conch-client>" in s:
        s = s.split("</conch-client>", 1)[-1]
    s = " ".join(s.strip().split())
    return s[:96]

# 1. Claude Code (~/.claude/projects/*/*.jsonl)
claude_files = glob.glob(os.path.join(home, ".claude", "projects", "*", "*.jsonl"))
claude_files.sort(key=lambda p: os.path.getmtime(p) if os.path.isfile(p) else 0, reverse=True)
for p in claude_files[:limit]:
    try:
        m = int(os.path.getmtime(p))
        sid = os.path.splitext(os.path.basename(p))[0]
        cwd = ""
        title = ""
        last_prompt = ""
        first_user = ""
        with open(p, "r", errors="ignore") as f:
            for idx, line in enumerate(f):
                if idx > 400 and cwd and (title or first_user):
                    break
                if '"cwd"' not in line and '"customTitle"' not in line and '"lastPrompt"' not in line and '"type":"user"' not in line and '"type": "user"' not in line:
                    continue
                try:
                    obj = json.loads(line)
                except Exception:
                    continue
                if not cwd and isinstance(obj.get("cwd"), str) and obj["cwd"]:
                    cwd = obj["cwd"]
                if isinstance(obj.get("customTitle"), str) and obj["customTitle"].strip():
                    title = obj["customTitle"].strip()
                if isinstance(obj.get("lastPrompt"), str) and obj["lastPrompt"].strip():
                    last_prompt = obj["lastPrompt"].strip()
                if not first_user and obj.get("type") == "user":
                    msg = obj.get("message") or {}
                    content = msg.get("content")
                    txt = ""
                    if isinstance(content, str):
                        txt = content
                    elif isinstance(content, list):
                        for b in content:
                            if isinstance(b, dict) and b.get("type") == "text" and isinstance(b.get("text"), str):
                                txt = b["text"]
                                break
                    c = clean_title(txt)
                    if c and not c.startswith("<command-") and not c.startswith("Caveat:") and not c.startswith("The conversation history before this point was compacted"):
                        first_user = c
        final_title = clean_title(title or first_user or last_prompt)
        if not final_title and not cwd:
            continue
        results.append({"kind": "claude", "id": sid, "path": p, "cwd": cwd or home, "title": final_title, "mtime": m})
    except Exception:
        pass

# 2. Codex (~/.codex/sessions/*/*/*/rollout-*.jsonl)
codex_files = glob.glob(os.path.join(home, ".codex", "sessions", "*", "*", "*", "rollout-*.jsonl"))
codex_files.sort(key=lambda p: os.path.getmtime(p) if os.path.isfile(p) else 0, reverse=True)
for p in codex_files[:limit]:
    try:
        m = int(os.path.getmtime(p))
        sid = os.path.splitext(os.path.basename(p))[0]
        cwd = ""
        title = ""
        with open(p, "r", errors="ignore") as f:
            for idx, line in enumerate(f):
                if idx > 120 and cwd and title:
                    break
                try:
                    obj = json.loads(line)
                except Exception:
                    continue
                typ = obj.get("type")
                pl = obj.get("payload") or {}
                if typ == "session_meta" and isinstance(pl, dict):
                    if isinstance(pl.get("id"), str) and pl["id"]:
                        sid = pl["id"]
                    if isinstance(pl.get("cwd"), str) and pl["cwd"]:
                        cwd = pl["cwd"]
                elif typ == "response_item" and not title and isinstance(pl, dict):
                    if pl.get("type") == "message" and pl.get("role") == "user":
                        for b in pl.get("content") or []:
                            if isinstance(b, dict) and b.get("type") in ("input_text", "text"):
                                t = b.get("text") or ""
                                if "# AGENTS.md instructions" in t or "INSTRUCTIONS>" in t or "You have a way to give a user" in t:
                                    continue
                                if "## My request:" in t:
                                    t = t.split("## My request:", 1)[-1]
                                c = clean_title(t)
                                if c:
                                    title = c
                                    break
        results.append({"kind": "codex", "id": sid, "path": p, "cwd": cwd or home, "title": title, "mtime": m})
    except Exception:
        pass

# 3. Antigravity (~/.gemini/antigravity)
for agy_dir in ("antigravity", "antigravity-dev"):
    base = os.path.join(home, ".gemini", agy_dir)
    conv_dir = os.path.join(base, "conversations")
    db_path = os.path.join(base, "conversation_summaries.db")
    if not os.path.isdir(conv_dir):
        continue
    def parse_ts(val):
        if not val:
            return 0
        try:
            s = str(val).replace(" ", "T")
            if "." in s:
                head, rest = s.split(".", 1)
                tz = ""
                for sep in ("+", "-", "Z"):
                    if sep in rest:
                        i = rest.index(sep)
                        rest, tz = rest[:i], rest[i:]
                        break
                s = f"{head}.{rest[:6]}{tz}"
            if s.endswith("Z"):
                s = s[:-1] + "+00:00"
            return int(datetime.datetime.fromisoformat(s).timestamp())
        except Exception:
            return 0
    meta = {}
    if os.path.isfile(db_path):
        try:
            con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
            for cid, title, preview, uris, lm, sc, parent, depth in con.execute(
                "SELECT conversation_id, title, preview, workspace_uris, last_modified_time, step_count, parent_conversation_id, nesting_depth FROM conversation_summaries"
            ):
                meta[cid] = (title or "", preview or "", uris or "", parse_ts(lm), int(sc or 0), bool(parent) or int(depth or 0) > 0)
            con.close()
        except Exception:
            pass
    entries = []
    for name in os.listdir(conv_dir):
        if not name.endswith(".db"):
            continue
        cid = name[:-3]
        info = meta.get(cid)
        if info and info[5]:
            continue
        p = os.path.join(conv_dir, name)
        if not os.path.isfile(p):
            continue
        m = int(os.path.getmtime(p))
        wal = p + "-wal"
        if os.path.isfile(wal):
            m = max(m, int(os.path.getmtime(wal)))
        if info and info[3] > m:
            m = info[3]
        if info and info[4] == 0 and not os.path.isfile(wal):
            continue
        entries.append((m, cid, p, info))
    entries.sort(key=lambda x: x[0], reverse=True)
    for m, cid, p, info in entries[:limit]:
        title = ""
        cwd = home
        if info:
            title = clean_title(info[0] or info[1])
            if info[2]:
                try:
                    parsed = json.loads(info[2])
                    if isinstance(parsed, list):
                        for u in parsed:
                            if isinstance(u, str) and u.startswith("file://"):
                                cwd = urllib.parse.unquote(urllib.parse.urlparse(u).path)
                                break
                except Exception:
                    pass
        results.append({"kind": "agy", "id": cid, "path": p, "cwd": cwd, "title": title, "mtime": m})
    break

# 4. Freehand (~/.freehand/sessions/*/)
fh_root = os.path.join(home, ".freehand", "sessions")
if os.path.isdir(fh_root):
    fh_dirs = []
    for name in os.listdir(fh_root):
        d = os.path.join(fh_root, name)
        if not os.path.isdir(d):
            continue
        tp = os.path.join(d, "transcript.json")
        sp = os.path.join(d, "session.json")
        ref = tp if os.path.isfile(tp) else (sp if os.path.isfile(sp) else None)
        if ref:
            fh_dirs.append((int(os.path.getmtime(ref)), name, d, sp, tp))
    fh_dirs.sort(key=lambda x: x[0], reverse=True)
    for m, sid, d, sp, tp in fh_dirs[:limit]:
        cwd = home
        title = ""
        try:
            if os.path.isfile(sp):
                cwd = json.load(open(sp)).get("cwd") or home
        except Exception:
            pass
        fallback_title = ""
        try:
            if os.path.isfile(tp):
                for it in json.load(open(tp)).get("items", []):
                    if it.get("role") == "user":
                        raw_c = it.get("content") or ""
                        c = clean_title(raw_c)
                        if c.startswith("The conversation history before this point was compacted"):
                            # 本地模型上下文自动压缩后的占位首条消息：不拿它当标题，改从摘要标题取
                            if not fallback_title:
                                m = re.search(r"^#\s*(?:检查点[:：]\s*)?(.+)$", raw_c, re.M)
                                if m:
                                    fallback_title = clean_title(m.group(1))
                            continue
                        if c and not c.startswith("[harness]"):
                            title = c
                            break
        except Exception:
            pass
        title = title or fallback_title
        results.append({"kind": "freehand", "id": sid, "path": d, "cwd": cwd, "title": title, "mtime": m})

results.sort(key=lambda x: x["mtime"], reverse=True)
for r in results:
    print(json.dumps(r, ensure_ascii=False))
CONCH_HIST_LIST"###;
    body.replace("__LIMIT__", &limit_per_kind.to_string())
}

/// 读取指定历史会话的消息记录，并在目标主机侧标准化为统一事件 JSONL（去 base64 噪声、限长防卡顿）。
pub fn load_history_script(kind: AgentKind, session_id: &str, path: &str, cwd: &str) -> String {
    let kind_s = shell_quote(kind.cli_name());
    let sid_q = shell_quote(session_id);
    let path_q = shell_quote(path);
    let cwd_q = shell_quote(cwd);
    let body = r###"python3 - __KIND__ __SID__ __PATH__ __CWD__ <<'CONCH_HIST_LOAD'
import json, os, re, sys

kind, sid, path, cwd = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
home = os.path.expanduser("~")

def emit(obj):
    print(json.dumps(obj, ensure_ascii=False))

def clip(s, n=6000):
    if not isinstance(s, str):
        s = json.dumps(s, ensure_ascii=False)
    return s if len(s) <= n else s[:n] + "\n…(已截断)"

def clean_user(s):
    if not isinstance(s, str):
        return ""
    if "<USER_REQUEST>" in s:
        m = re.search(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", s, flags=re.S)
        if m:
            s = m.group(1)
    if "</context>" in s:
        s = s.split("</context>", 1)[-1]
    if "</conch-client>" in s:
        s = s.split("</conch-client>", 1)[-1]
    return s.strip()

if kind == "claude" and os.path.isfile(path):
    lines = []
    with open(path, "r", errors="ignore") as f:
        for ln in f:
            if '"type":"user"' in ln or '"type": "user"' in ln or '"type":"assistant"' in ln or '"type": "assistant"' in ln:
                lines.append(ln)
    for ln in lines[-320:]:
        try:
            obj = json.loads(ln)
        except Exception:
            continue
        typ = obj.get("type")
        content = (obj.get("message") or {}).get("content")
        if typ == "user":
            if isinstance(content, str):
                u = clean_user(content)
                if u and not u.startswith("<command-") and not u.startswith("Caveat:"):
                    emit({"t": "user", "text": clip(u, 4000)})
            elif isinstance(content, list):
                for b in content:
                    if not isinstance(b, dict):
                        continue
                    bt = b.get("type")
                    if bt == "text":
                        u = clean_user(b.get("text") or "")
                        if u and not u.startswith("<command-") and not u.startswith("Caveat:"):
                            emit({"t": "user", "text": clip(u, 4000)})
                    elif bt == "tool_result":
                        out = b.get("content")
                        if isinstance(out, list):
                            out = "\n".join(x.get("text", "") for x in out if isinstance(x, dict) and x.get("type") == "text")
                        emit({"t": "tool_result", "id": b.get("tool_use_id") or "", "output": clip(out or ""), "is_error": bool(b.get("is_error"))})
        elif typ == "assistant" and isinstance(content, list):
            for b in content:
                if not isinstance(b, dict):
                    continue
                bt = b.get("type")
                if bt == "thinking" and b.get("thinking"):
                    emit({"t": "thinking", "text": clip(b["thinking"], 8000)})
                elif bt == "text" and b.get("text"):
                    emit({"t": "assistant", "text": clip(b["text"], 12000)})
                elif bt == "tool_use":
                    emit({"t": "tool_use", "id": b.get("id") or "", "name": b.get("name") or "tool", "input": clip(b.get("input") or "", 2000)})

elif kind == "codex" and os.path.isfile(path):
    lines = []
    with open(path, "r", errors="ignore") as f:
        for ln in f:
            if '"response_item"' in ln:
                lines.append(ln)
    for ln in lines[-400:]:
        try:
            obj = json.loads(ln)
        except Exception:
            continue
        pl = obj.get("payload") or {}
        pt = pl.get("type")
        if pt == "message":
            role = pl.get("role")
            if role == "developer":
                continue
            parts = []
            for b in pl.get("content") or []:
                if isinstance(b, dict) and isinstance(b.get("text"), str):
                    parts.append(b["text"])
            txt = "\n".join(parts).strip()
            if not txt:
                continue
            if role == "user":
                if "# AGENTS.md instructions" in txt or "INSTRUCTIONS>" in txt or "You have a way to give a user" in txt:
                    continue
                if "## My request:" in txt:
                    txt = txt.split("## My request:", 1)[-1].strip()
                emit({"t": "user", "text": clip(txt, 4000)})
            elif role == "assistant":
                emit({"t": "assistant", "text": clip(txt, 12000)})
        elif pt == "reasoning":
            summary = []
            for s in pl.get("summary") or []:
                if isinstance(s, dict) and isinstance(s.get("text"), str):
                    summary.append(s["text"])
            if summary:
                emit({"t": "thinking", "text": clip("\n".join(summary), 8000)})
        elif pt in ("function_call", "custom_tool_call"):
            emit({"t": "tool_use", "id": pl.get("call_id") or "", "name": pl.get("name") or pt, "input": clip(pl.get("arguments") or pl.get("input") or "", 2000)})
        elif pt in ("function_call_output", "custom_tool_call_output"):
            emit({"t": "tool_result", "id": pl.get("call_id") or "", "output": clip(pl.get("output") or ""), "is_error": False})

elif kind == "freehand":
    tp = os.path.join(path, "transcript.json")
    if os.path.isfile(tp):
        try:
            items = json.load(open(tp)).get("items", [])
        except Exception:
            items = []
        for it in items[-240:]:
            role = it.get("role")
            if role == "user":
                u = clean_user(it.get("content") or "")
                if u and not u.startswith("[harness]"):
                    emit({"t": "user", "text": clip(u, 4000)})
            elif role == "assistant":
                if it.get("reasoning"):
                    emit({"t": "thinking", "text": clip(it["reasoning"], 8000)})
                if it.get("content"):
                    emit({"t": "assistant", "text": clip(it["content"], 12000)})
                for tc in it.get("tool_calls") or []:
                    fn = tc.get("function") or {}
                    emit({"t": "tool_use", "id": tc.get("id") or "", "name": fn.get("name") or tc.get("name") or "tool", "input": clip(fn.get("arguments") or tc.get("arguments") or "", 2000)})
            elif role == "tool":
                emit({"t": "tool_result", "id": it.get("tool_call_id") or "", "output": clip(it.get("content") or ""), "is_error": False})

elif kind == "agy":
    tpath = None
    for agy_dir in ("antigravity", "antigravity-dev"):
        cand = os.path.join(home, ".gemini", agy_dir, "brain", sid, ".system_generated", "logs", "transcript.jsonl")
        if os.path.isfile(cand):
            tpath = cand
            break
    if tpath:
        pending_ids = []
        with open(tpath, "r", errors="ignore") as f:
            raw_lines = f.readlines()
        for ln in raw_lines[-320:]:
            try:
                obj = json.loads(ln)
            except Exception:
                continue
            typ = obj.get("type")
            if typ == "USER_INPUT":
                u = clean_user(obj.get("content") or "")
                if u:
                    emit({"t": "user", "text": clip(u, 4000)})
            elif typ == "PLANNER_RESPONSE":
                if obj.get("thinking"):
                    emit({"t": "thinking", "text": clip(obj["thinking"], 8000)})
                for tc in obj.get("tool_calls") or []:
                    cid = tc.get("id") or f"tc-{len(pending_ids)}"
                    name = tc.get("name") or "tool"
                    args = tc.get("arguments") or tc.get("args") or ""
                    pending_ids.append(cid)
                    emit({"t": "tool_use", "id": cid, "name": name, "input": clip(args, 2000)})
                resp = obj.get("response") or obj.get("content") or ""
                if isinstance(resp, str) and resp.strip():
                    emit({"t": "assistant", "text": clip(resp.strip(), 12000)})
            elif typ == "GENERIC" and obj.get("content"):
                cid = pending_ids.pop(0) if pending_ids else ""
                if cid:
                    emit({"t": "tool_result", "id": cid, "output": clip(obj["content"]), "is_error": False})
CONCH_HIST_LOAD"###;
    body.replace("__KIND__", &kind_s)
        .replace("__SID__", &sid_q)
        .replace("__PATH__", &path_q)
        .replace("__CWD__", &cwd_q)
}

/// 采集实时上下文遥测 + 账户额度（100% 对齐手机 Conch `AgentUsage.swift`）：
/// - Agy：直连 `obsidian-prism` `MetricsStore` + 实时磁盘 `transcript_full.jsonl`/`transcript.jsonl`，回退 `agy.json`
/// - Freehand：直读 `~/.freehand/sessions/<sid>/.state/meta.json` + `transcript.json`，回退 `omarchy/usage`
/// - Claude / Codex / Dsh：提取当前会话磁盘 JSONL 精确 token/缓存/模型 + 合并 `~/.local/state/omarchy/agents/usage/<id>.json` 实时配额
pub fn fetch_usage_telemetry_script(kind: AgentKind, session_id: Option<&str>, refresh: bool) -> String {
    let kind_q = shell_quote(kind.cli_name());
    let sid_q = shell_quote(session_id.unwrap_or(""));
    let force_q = if refresh { "1" } else { "0" };

    if kind == AgentKind::Agy {
        let body = r###"PRISM_STORE="$HOME/.gemini/config/plugins/obsidian-prism/vendor/pulse-dashboard/sidecars/panel/store.mjs"
if [ -r "$PRISM_STORE" ] && command -v node >/dev/null 2>&1; then
  CONCH_SID=__SID__ CONCH_FORCE=__FORCE__ node --input-type=module - <<'CONCH_PRISM_JS' 2>/dev/null && exit 0
import fs from "node:fs";
import path from "node:path";
import os from "node:os";

const sid = process.env.CONCH_SID || "";
const force = process.env.CONCH_FORCE === "1";
const home = os.homedir();
const panelDir = path.join(home, ".gemini/config/plugins/obsidian-prism/vendor/pulse-dashboard/sidecars/panel");
const storePath = path.join(panelDir, "store.mjs");
const dataDir = path.join(home, ".gemini/antigravity/sidecar_data/obsidian-prism/telemetry");
const { MetricsStore } = await import(storePath);
const { trajectoryMetrics } = await import(path.join(panelDir, "metrics.mjs"));
const s = new MetricsStore({ dataDir });
const snap = await s.snapshot({ conversationId: sid || null, force, quotaRefresh: true, selectLatest: false });
let sp = sid ? (snap.speed || null) : null;
if (sid && !sp) {
  try {
    await s.client.discover();
    const raw = await s.client.call("GetCascadeTrajectory", { cascadeId: sid });
    if (raw?.trajectory) sp = trajectoryMetrics(raw);
  } catch {}
}

let savedStats = null;
if (sid) {
  const histRoot = path.join(dataDir, "history-v1");
  try {
    for (const acc of fs.readdirSync(histRoot)) {
      const f = path.join(histRoot, acc, sid + ".json");
      if (fs.existsSync(f)) {
        const j = JSON.parse(fs.readFileSync(f, "utf8"));
        if (j?.metrics?.transcriptStats?.totalTokens > 0) { savedStats = j.metrics.transcriptStats; break; }
      }
    }
  } catch {}
}

let liveTranscript = null;
if (sid) {
  try {
    const logsDir = path.join(home, ".gemini/antigravity/brain", sid, ".system_generated/logs");
    const fullPath = path.join(logsDir, "transcript_full.jsonl");
    const compactPath = path.join(logsDir, "transcript.jsonl");
    let tp = null;
    try {
      const st = fs.statSync(fullPath);
      if (st.size > 0 && st.size <= 25 * 1024 * 1024) tp = fullPath;
    } catch {}
    if (!tp && fs.existsSync(compactPath)) tp = compactPath;
    if (tp) {
      const estTok = (str) => (str ? Math.ceil(Buffer.byteLength(str, "utf8") / 3.5) : 0);
      let reqCount = 0, userTurns = 0, sumU = 0, sumCR = 0, sumCW = 0, sumO = 0;
      let firstPrompt = 0, firstUserTok = 0, gotFirstUser = false, lastPrompt = 0, prevPrompt = 0;
      let msgEst = 0, toolEst = 0, extraSysEst = 0, lastModel = null;
      for (const line of fs.readFileSync(tp, "utf8").split("\n")) {
        if (!line.trim()) continue;
        let j;
        try { j = JSON.parse(line); } catch { continue; }
        if (j.type === "USER_INPUT") {
          userTurns++;
          const t = estTok(typeof j.content === "string" ? j.content : JSON.stringify(j.content || ""));
          if (!gotFirstUser) { firstUserTok = t; gotFirstUser = true; }
          msgEst += t;
        } else if (j.type === "SYSTEM_MESSAGE") {
          extraSysEst += estTok(typeof j.content === "string" ? j.content : JSON.stringify(j.content || ""));
        } else if (j.type === "GENERIC") {
          toolEst += estTok(typeof j.content === "string" ? j.content : JSON.stringify(j.content || ""));
        } else if (j.type === "PLANNER_RESPONSE") {
          const u = Number(j.input_tokens) || 0;
          const cr = Number(j.cache_read_tokens) || 0;
          const cw = Number(j.cache_write_tokens) || 0;
          const o = Number(j.output_tokens) || 0;
          const prompt = u + cr + cw;
          if (prompt > 0 || o > 0) {
            reqCount++;
            sumU += u; sumCR += cr; sumCW += cw; sumO += o;
            if (!firstPrompt && prompt > 0) firstPrompt = prompt;
            if (prevPrompt > 40000 && prompt > 0 && prompt < prevPrompt * 0.65) {
              msgEst = 0; toolEst = 0; extraSysEst = 0;
            }
            if (prompt > 0) { lastPrompt = prompt; prevPrompt = prompt; }
          }
          if (j.model) lastModel = j.model;
          msgEst += estTok(typeof j.content === "string" ? j.content : "") + estTok(typeof j.thinking === "string" ? j.thinking : "");
          if (j.tool_calls) toolEst += estTok(JSON.stringify(j.tool_calls));
        }
      }
      if (reqCount > 0 && lastPrompt > 0) {
        const totalInput = sumU + sumCR + sumCW;
        const baseSys = firstPrompt > 0 ? Math.max(2000, firstPrompt - firstUserTok) : 12000;
        const sysTok = Math.min(Math.round(baseSys + extraSysEst * 0.5), Math.round(lastPrompt * 0.5));
        const rem = Math.max(0, lastPrompt - sysTok);
        const contentSum = Math.max(msgEst + toolEst, 1);
        const toolTok = Math.round(rem * (toolEst / contentSum));
        const msgTok = Math.max(0, rem - toolTok);
        liveTranscript = {
          reqCount,
          userTurns,
          lastModel,
          usedTokens: lastPrompt,
          cache: {
            hitRate: totalInput > 0 ? sumCR / totalInput : 0,
            inputTokens: totalInput,
            cachedTokens: sumCR,
            uncachedTokens: sumU,
            outputTokens: sumO
          },
          transcriptStats: {
            systemTokens: sysTok,
            userTokens: msgTok,
            assistantTokens: 0,
            toolTokens: toolTok,
            totalTokens: lastPrompt,
            estimated: false
          }
        };
      }
    }
  } catch {}
}

let tierLabel = "";
let todayTotalTokens = 0;
let omarchyObj = null;
try {
  const agyJson = path.join(process.env.XDG_STATE_HOME || path.join(home, ".local/state"), "omarchy/agents/usage/agy.json");
  if (fs.existsSync(agyJson)) {
    omarchyObj = JSON.parse(fs.readFileSync(agyJson, "utf8"));
    tierLabel = omarchyObj.tierLabel || "";
    todayTotalTokens = Number(omarchyObj.todayTotalTokens) || 0;
  }
} catch {}

function formatModelLabel(raw) {
  const v = String(raw || "").trim();
  if (!v) return null;
  const l = v.toLowerCase();
  const eff = l.endsWith("-xhigh") ? " (XHigh)" : l.endsWith("-high") ? " (High)" : l.endsWith("-medium") ? " (Medium)" : l.endsWith("-low") ? " (Low)" : "";
  if (l.includes("neon")) return "Gemini 4 Neon" + eff;
  if (l.includes("carbon")) return "Gemini 4 Carbon" + eff;
  if (l.includes("hydrogen")) return "Gemini 4 Hydrogen" + eff;
  if (l.includes("helium")) return "Gemini 4 Helium" + eff;
  if (l.includes("argon")) return "Gemini 4 Argon" + eff;
  if (l.includes("opus")) return "Claude Opus" + eff;
  if (l.includes("sonnet")) return "Claude Sonnet" + eff;
  return v;
}

if (liveTranscript) {
  const spReqs = sp?.cache?.measuredRequests || 0;
  const spUsed = sp?.context?.usedTokens || 0;
  if (!sp || liveTranscript.reqCount > spReqs || liveTranscript.usedTokens > spUsed) {
    const maxTok = sp?.context?.maxTokens || 512000;
    const usedTok = liveTranscript.usedTokens;
    const label = formatModelLabel(liveTranscript.lastModel) || sp?.model || sp?.context?.model || null;
    sp = {
      ...(sp || {}),
      model: label,
      turns: liveTranscript.userTurns > 0 ? liveTranscript.userTurns : (sp?.turns ?? null),
      cache: liveTranscript.cache,
      context: {
        ...(sp?.context || {}),
        usedTokens: usedTok,
        maxTokens: maxTok,
        model: label
      },
      transcriptStats: liveTranscript.transcriptStats
    };
  }
}
const ts = (sp?.transcriptStats?.totalTokens > 0 ? sp.transcriptStats : null) || savedStats;

console.log(JSON.stringify({
  source: "obsidian-prism",
  tierLabel,
  todayTotalTokens,
  omarchy: omarchyObj,
  groups: snap.groups || [],
  speed: sp ? {
    model: sp.model || sp.context?.model || null,
    turns: sp.turns ?? null,
    ttftSeconds: sp.ttftSeconds ?? null,
    tps: sp.tps ?? null,
    latestTps: sp.latestTps ?? null,
    cache: sp.cache || null,
    context: sp.context || null,
    transcriptStats: ts || null
  } : null
}));
process.exit(0);
CONCH_PRISM_JS
fi
if [ "__FORCE__" = "1" ] && command -v omarchy-agent-usage-update >/dev/null 2>&1; then
  omarchy-agent-usage-update --limits-only agy >/dev/null 2>&1 || true
fi
dir="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/agents/usage"
for id in agy antigravity; do
  if [ -r "$dir/$id.json" ]; then cat "$dir/$id.json"; exit 0; fi
done
"###;
        return body.replace("__SID__", &sid_q).replace("__FORCE__", force_q);
    }

    // Claude / Codex / Freehand / Dsh 统一 Python 遥测+配额融合采集器
    let body = r###"if [ "__FORCE__" = "1" ] && command -v omarchy-agent-usage-update >/dev/null 2>&1; then
  case __KIND__ in
    claude) omarchy-agent-usage-update --limits-only claude >/dev/null 2>&1 || true ;;
    codex) omarchy-agent-usage-update --limits-only codex >/dev/null 2>&1 || true ;;
    dsh) omarchy-agent-usage-update --limits-only deepseek >/dev/null 2>&1 || true ;;
  esac
fi
python3 - __KIND__ __SID__ <<'CONCH_USAGE_PY'
import glob, json, os, sys
from datetime import datetime as _dt

def _iso_ts(s):
    try:
        return _dt.fromisoformat(str(s).replace("Z", "+00:00")).timestamp()
    except Exception:
        return None

kind, sid = sys.argv[1], sys.argv[2].strip()
home = os.path.expanduser("~")
state_dir = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.join(home, ".local", "state"), "omarchy", "agents", "usage")

omarchy_ids = {
    "claude": ["claude"],
    "codex": ["codex"],
    "freehand": ["deepseek", "opencode"],
    "dsh": ["deepseek"],
}.get(kind, [kind])

omarchy = None
for oid in omarchy_ids:
    p = os.path.join(state_dir, f"{oid}.json")
    if os.path.isfile(p):
        try:
            omarchy = json.load(open(p, encoding="utf-8"))
            break
        except Exception:
            pass

telemetry = None

if kind == "freehand" and sid and "/" not in sid and ".." not in sid:
    sdir = os.path.join(home, ".freehand", "sessions", sid)
    if os.path.isdir(sdir):
        meta = {}
        try:
            meta = json.load(open(os.path.join(sdir, ".state", "meta.json"), encoding="utf-8"))
        except Exception:
            pass
        cfg = {}
        for cp in (os.path.join(sdir, "config.json"), os.path.join(home, ".freehand", "config.json")):
            try:
                c = json.load(open(cp, encoding="utf-8"))
                if isinstance(c, dict):
                    if not cfg.get("model") and c.get("model"):
                        cfg["model"] = c["model"]
                    if not cfg.get("context_window") and c.get("context_window"):
                        cfg["context_window"] = c["context_window"]
            except Exception:
                pass
        used = int(meta.get("last_context_tokens") or 0)
        limit = int(cfg.get("context_window") or 200000)
        inp = int(meta.get("input_tokens") or 0)
        cached = int(meta.get("cached_tokens") or 0)
        out_tok = int(meta.get("output_tokens") or 0)
        turns = int(meta.get("model_calls") or meta.get("turn") or 0)
        try:
            lat = float(meta.get("model_latency_s") or 0)
        except Exception:
            lat = 0.0
        # 逐次 model_call 日志比 meta 聚合更准：可给出最近一次 TPS（实时感）与精确加权均值
        calls = []
        jr = os.path.join(sdir, "log", "journal.jsonl")
        if os.path.isfile(jr):
            try:
                with open(jr, encoding="utf-8", errors="ignore") as jf:
                    for jl in jf:
                        if '"model_call"' not in jl:
                            continue
                        try:
                            r = json.loads(jl)
                        except Exception:
                            continue
                        if r.get("kind") != "model_call":
                            continue
                        o = int(r.get("output_tokens") or 0)
                        try:
                            l = float(r.get("latency_s") or 0)
                        except Exception:
                            l = 0.0
                        if o > 0 and l > 0:
                            calls.append((o, l))
            except Exception:
                calls = []
        tps_v = latest_v = None
        if calls:
            tot_o = sum(o for o, _ in calls)
            tot_l = sum(l for _, l in calls)
            if tot_l > 0:
                tps_v = round(tot_o / tot_l, 1)
            latest_v = round(calls[-1][0] / calls[-1][1], 1)
        elif lat > 0 and out_tok > 0:
            tps_v = round(out_tok / lat, 1)
        # 从 transcript.json + prompt.md 估算「系统与规则 / 对话消息 / 工具输出」三段构成（对齐手机 Conch）
        ts_obj = None
        try:
            def _fh_len(v):
                if isinstance(v, str):
                    return len(v)
                if isinstance(v, list):
                    return sum(_fh_len(x) for x in v)
                if isinstance(v, dict):
                    return sum(_fh_len(x) for x in v.values())
                return 0
            sys_c = usr_c = asst_c = tool_c = 0
            pm = os.path.join(sdir, "prompt.md")
            if os.path.isfile(pm):
                sys_c += len(open(pm, encoding="utf-8", errors="ignore").read())
            tr = None
            for tp in (os.path.join(sdir, "transcript.json"), os.path.join(sdir, ".state", "transcript.last_good.json")):
                try:
                    tr = json.load(open(tp, encoding="utf-8"))
                    break
                except Exception:
                    tr = None
            if isinstance(tr, dict):
                for it in tr.get("items") or []:
                    if not isinstance(it, dict):
                        continue
                    role = it.get("role") or ""
                    c = it.get("content")
                    if role == "system":
                        sys_c += _fh_len(c)
                    elif role == "tool":
                        tool_c += _fh_len(c)
                    elif role == "user":
                        usr_c += _fh_len(c)
                    elif role == "assistant":
                        asst_c += _fh_len(c) + _fh_len(it.get("reasoning_content")) + _fh_len(it.get("tool_calls"))
            tot_c = sys_c + usr_c + asst_c + tool_c
            if tot_c > 0:
                ts_obj = {
                    "systemTokens": max(1, sys_c // 3) if sys_c > 0 else 0,
                    "userTokens": max(1, usr_c // 3) if usr_c > 0 else 0,
                    "assistantTokens": max(1, asst_c // 3) if asst_c > 0 else 0,
                    "toolTokens": max(1, tool_c // 3) if tool_c > 0 else 0,
                    "totalTokens": max(1, tot_c // 3),
                    "estimated": True,
                }
        except Exception:
            ts_obj = None
        if used > 0 or inp > 0 or out_tok > 0:
            telemetry = {
                "usedTokens": used,
                "maxTokens": limit,
                "model": cfg.get("model") or "",
                "inputTokens": inp,
                "cachedTokens": cached,
                "uncachedTokens": max(0, inp - cached),
                "outputTokens": out_tok,
                "hitRate": (cached / inp) if inp > 0 else 0.0,
                "turns": turns,
                "tps": tps_v,
                "latestTps": latest_v,
                "ttftSeconds": None,
                "transcriptStats": ts_obj,
            }

elif kind == "claude" and sid:
    cands = glob.glob(os.path.join(home, ".claude", "projects", "*", f"{sid}.jsonl"))
    if cands:
        p = cands[0]
        last_ctx = 0
        sum_in = sum_cr = sum_cw = sum_out = turns = 0
        sys_c = msg_c = tool_c = 0
        model = ""
        req_start = {}   # api-request id -> 请求开始时间戳（秒）
        req_stats = {}   # requestRef -> [首个 assistant 时间戳, 末个 assistant 时间戳, output_tokens]
        try:
            with open(p, "r", errors="ignore") as f:
                for ln in f:
                    if ('"usage"' not in ln and '"type":"user"' not in ln and '"type": "user"' not in ln
                            and '"api-request"' not in ln):
                        continue
                    try:
                        obj = json.loads(ln)
                    except Exception:
                        continue
                    typ = obj.get("type")
                    if typ == "api-request":
                        _rid = obj.get("id")
                        _t0 = _iso_ts(obj.get("timestamp"))
                        if _rid and _t0 is not None:
                            req_start[_rid] = _t0
                        continue
                    msg = obj.get("message") or {}
                    if typ == "user":
                        turns += 1
                        c = msg.get("content")
                        if isinstance(c, str):
                            msg_c += len(c)
                        elif isinstance(c, list):
                            for b in c:
                                if isinstance(b, dict):
                                    if b.get("type") == "tool_result":
                                        tool_c += len(str(b.get("content") or ""))
                                    else:
                                        msg_c += len(str(b.get("text") or ""))
                    elif typ == "assistant":
                        if msg.get("model"):
                            model = str(msg["model"])
                        u = msg.get("usage")
                        if isinstance(u, dict):
                            it = int(u.get("input_tokens") or 0)
                            cr = int(u.get("cache_read_input_tokens") or 0)
                            cw = int(u.get("cache_creation_input_tokens") or 0)
                            ot = int(u.get("output_tokens") or 0)
                            ctx_now = it + cr + cw
                            if ctx_now > 0:
                                last_ctx = ctx_now
                            sum_in += it + cr + cw
                            sum_cr += cr
                            sum_cw += cw
                            sum_out += ot
                            # 关联同一轮 API 请求的开始/首个/末个内容块时间，用来估算输出速率与首块等待
                            _ref = obj.get("requestRef")
                            _tev = _iso_ts(obj.get("timestamp"))
                            if _ref and _tev is not None:
                                _st = req_stats.get(_ref)
                                if _st is None:
                                    req_stats[_ref] = [_tev, _tev, ot]
                                else:
                                    if _tev < _st[0]:
                                        _st[0] = _tev
                                    if _tev > _st[1]:
                                        _st[1] = _tev
                                    if ot > _st[2]:
                                        _st[2] = ot
                        for b in msg.get("content") or []:
                            if isinstance(b, dict):
                                if b.get("type") == "tool_use":
                                    tool_c += len(json.dumps(b.get("input") or {}, ensure_ascii=False))
                                else:
                                    msg_c += len(str(b.get("text") or b.get("thinking") or ""))
        except Exception:
            pass
        # 从 Jsonl 的 api-request / assistant 时间戳估算各轮输出速率：
        # 单轮 TPS = output_tokens / (末个内容块时间 - 请求开始)；TTFT ≈ 首个内容块时间 - 请求开始
        _trips = []
        for _ref, (_tf, _tl, _ot) in req_stats.items():
            _t0 = req_start.get(_ref)
            if _t0 is None or _ot <= 0 or _tl <= _t0:
                continue
            _trips.append((_t0, max(0.0, _tf - _t0), _tl - _t0, _ot))
        _trips.sort()
        _tps = _latest_tps = _ttft = None
        if _trips:
            _t0, _first_wait, _elapsed, _ot = _trips[-1]
            _ttft = round(_first_wait, 2)
            _latest_tps = round(_ot / _elapsed, 1)
            _tot_out = sum(x[3] for x in _trips)
            _tot_el = sum(x[2] for x in _trips)
            if _tot_el > 0:
                _tps = round(_tot_out / _tot_el, 1)
        if last_ctx > 0 or sum_in > 0:
            limit = 1000000 if ("1m" in model.lower()) else 200000
            sys_tok = min(int(limit * 0.08), max(3000, int(last_ctx * 0.14))) if last_ctx > 0 else 0
            rem = max(0, last_ctx - sys_tok)
            tot_c = max(msg_c + tool_c, 1)
            tool_tok = int(rem * (tool_c / tot_c))
            msg_tok = max(0, rem - tool_tok)
            telemetry = {
                "usedTokens": last_ctx,
                "maxTokens": limit,
                "model": model,
                "inputTokens": sum_in,
                "cachedTokens": sum_cr,
                "uncachedTokens": max(0, sum_in - sum_cr),
                "outputTokens": sum_out,
                "hitRate": (sum_cr / sum_in) if sum_in > 0 else 0.0,
                "turns": turns,
                "tps": _tps,
                "latestTps": _latest_tps,
                "ttftSeconds": _ttft,
                "transcriptStats": {
                    "systemTokens": sys_tok,
                    "userTokens": msg_tok,
                    "assistantTokens": 0,
                    "toolTokens": tool_tok,
                    "totalTokens": last_ctx,
                },
            }

elif kind == "codex" and sid:
    cands = glob.glob(os.path.join(home, ".codex", "sessions", "*", "*", "*", f"*{sid}*.jsonl"))
    if cands:
        p = cands[0]
        last_ctx = 0
        limit = 200000
        sum_in = sum_cr = sum_out = turns = 0
        model = ""
        try:
            with open(p, "r", errors="ignore") as f:
                for ln in f:
                    try:
                        obj = json.loads(ln)
                    except Exception:
                        continue
                    pl = obj.get("payload") or {}
                    if obj.get("type") == "turn_context" and pl.get("model"):
                        model = str(pl["model"])
                    if pl.get("type") == "token_count":
                        info = pl.get("info") or {}
                        cw = int(info.get("model_context_window") or 0)
                        if cw > 0:
                            limit = cw
                        last_u = info.get("last_token_usage") or {}
                        tot_u = info.get("total_token_usage") or {}
                        lt = int(last_u.get("total_tokens") or last_u.get("input_tokens") or 0)
                        if lt > 0:
                            last_ctx = lt
                        if tot_u:
                            sum_in = int(tot_u.get("input_tokens") or 0)
                            sum_cr = int(tot_u.get("cached_input_tokens") or 0)
                            sum_out = int(tot_u.get("output_tokens") or 0)
                    elif obj.get("type") == "response_item" and pl.get("type") == "message" and pl.get("role") == "user":
                        turns += 1
        except Exception:
            pass
        if last_ctx > 0 or sum_in > 0:
            telemetry = {
                "usedTokens": last_ctx,
                "maxTokens": limit,
                "model": model,
                "inputTokens": sum_in,
                "cachedTokens": sum_cr,
                "uncachedTokens": max(0, sum_in - sum_cr),
                "outputTokens": sum_out,
                "hitRate": (sum_cr / sum_in) if sum_in > 0 else 0.0,
                "turns": turns,
            }

print(json.dumps({
    "source": "conch-combined",
    "kind": kind,
    "omarchy": omarchy,
    "telemetry": telemetry,
}, ensure_ascii=False))
CONCH_USAGE_PY
"###;
    body.replace("__KIND__", &kind_q)
        .replace("__SID__", &sid_q)
        .replace("__FORCE__", force_q)
}

/// 轻量拉取 Worker 目录的 `git status -sb` 与 `git diff --stat`（总控审核省 Token 利器）。
pub fn git_diff_stat_script(cwd: &str) -> String {
    format!(
        r#"cd {} 2>/dev/null || exit 0
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {{ echo "(非 Git 仓库)"; exit 0; }}
git status -sb
echo "---"
git diff --stat --no-color
git diff --cached --stat --no-color"#,
        shell_path(cwd)
    )
}

/// 按需拉取指定文件或完整 git diff（限 500 行防撑爆上下文）。
pub fn git_file_diff_script(cwd: &str, file: Option<&str>) -> String {
    let target = file
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|f| format!(" -- {}", shell_quote(f)))
        .unwrap_or_default();
    format!(
        r#"cd {} 2>/dev/null || exit 0
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {{ echo "(非 Git 仓库)"; exit 0; }}
git diff --no-color{target} | head -n 500"#,
        shell_path(cwd)
    )
}

/// NOCA 风格证据门控验收：在目标目录执行真实校验命令并返回退出码与精简输出尾部。
pub fn run_verify_script(cwd: &str, verify_cmd: &str) -> String {
    let cmd_q = shell_quote(verify_cmd);
    format!(
        r#"cd {} 2>/dev/null || {{ echo "@@VERIFY_RC 127"; echo "工作目录不存在"; exit 0; }}
out=$(/bin/sh -c {cmd_q} 2>&1)
rc=$?
echo "@@VERIFY_RC $rc"
printf '%s\n' "$out" | tail -n 60"#,
        shell_path(cwd)
    )
}

/// 审核通过后将隔离 Worktree 分支合并回源仓库（自动兜底未提交改动为 checkpoint commit）。
pub fn merge_worktree_script(source_cwd: &str, worktree_cwd: &str, branch: &str) -> String {
    let src_expr = shell_path(source_cwd);
    let wt_expr = shell_path(worktree_cwd);
    let br_q = shell_quote(branch);
    format!(
        r#"set -e
cd {wt_expr} 2>/dev/null || {{ echo "@@MERGE_ERR Worktree 目录不存在"; exit 0; }}
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
  git add -A
  git commit -m "conch: worker checkpoint ({branch})" >/dev/null 2>&1 || true
fi
cd {src_expr} 2>/dev/null || {{ echo "@@MERGE_ERR 源仓库目录不存在"; exit 0; }}
if git merge --no-edit {br_q} >/tmp/conch-merge-$$.log 2>&1; then
  echo "@@MERGE_OK"
  tail -n 20 /tmp/conch-merge-$$.log
else
  echo "@@MERGE_CONFLICT"
  tail -n 30 /tmp/conch-merge-$$.log
  git status -sb
fi
rm -f /tmp/conch-merge-$$.log"#,
        branch = branch.replace('"', "")
    )
}
