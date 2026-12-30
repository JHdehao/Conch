//! 100% 兼容 iOS Conch 的 POSIX sh 远端脚本生成器。
//!
//! 覆盖：主机/代理探测、5 种代理启动（claude / codex / agy / freehand / dsh）、
//! FIFO 运行中插话、安全停止、git diff 与 git worktree。

use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;

use crate::model::{AgentKind, PermissionPolicy};

const PATH_PRELUDE: &str = r#"export PATH="$PATH:$HOME/.local/bin:$HOME/.claude/local:/opt/homebrew/bin:/usr/local/bin:$HOME/.npm-global/bin:$HOME/.bun/bin:$HOME/.volta/bin:$HOME/.cargo/bin:$HOME/.local/share/mise/shims"
if ! command -v node >/dev/null 2>&1 && [ -s "$HOME/.nvm/nvm.sh" ]; then . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1; fi"#;

pub fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// 校验是否为合法 POSIX 环境变量名（防止 `export <key>=...` 注入）。
pub(crate) fn is_valid_env_key(k: &str) -> bool {
    let mut chars = k.chars();
    match chars.next() {
        Some(c) if c.is_ascii_alphabetic() || c == '_' => {}
        _ => return false,
    }
    chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
}

/// 清洗 Worktree/分支 slug：仅保留 `[A-Za-z0-9_-]`，杜绝 `..` 路径穿越与 shell 元字符。
pub(crate) fn sanitize_slug(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for c in raw.chars() {
        if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
            out.push(c);
        } else {
            out.push('-');
        }
    }
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        "worktree".into()
    } else {
        trimmed.chars().take(64).collect()
    }
}

/// 校验 `run_dir` 是否安全可删：必须非空、非根/家目录，且位于 `.conch/runs/` 之下，杜绝 `rm -rf "$HOME"`。
fn is_safe_run_dir(dir: &str) -> bool {
    let t = dir.trim().trim_end_matches('/');
    if t.is_empty() || t == "~" || t == "/" || t == "$HOME" || t.contains("..") {
        return false;
    }
    let Some((_, tail)) = t.rsplit_once("/.conch/runs/") else {
        return false;
    };
    !tail.is_empty() && !tail.contains('/')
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
            let apply_codex_perm = |a: &mut Vec<String>| match extra.permission {
                PermissionPolicy::Auto => a.push("--full-auto".into()),
                PermissionPolicy::Ask => {
                    a.push("--sandbox".into());
                    a.push("workspace-write".into());
                }
                PermissionPolicy::ReadOnly => {
                    a.push("--sandbox".into());
                    a.push("read-only".into());
                }
            };
            if let Some(sid) = session_id.filter(|s| !s.is_empty()) {
                args.push("resume".into());
                args.push(sid.into());
                args.push("--json".into());
                apply_codex_perm(&mut args);
                args.push(prompt.to_string());
            } else {
                args.push("--json".into());
                apply_codex_perm(&mut args);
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
        .filter(|(k, _)| is_valid_env_key(k))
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

/// 停止指定 run 的进程树。
pub fn stop_script(pid: i32, run_dir: Option<&str>) -> String {
    let rm_part = match run_dir.filter(|d| is_safe_run_dir(d)) {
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

mod history;
mod telemetry;
mod worktree;

pub use history::{list_history_sessions_script, load_history_script};
pub use telemetry::fetch_usage_telemetry_script;
pub use worktree::{
    create_worktree_script, git_diff_stat_script, git_file_diff_script, git_worktrees_script,
    merge_worktree_script, run_verify_script,
};

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::PermissionPolicy;

    #[test]
    fn env_key_validation_blocks_injection() {
        assert!(is_valid_env_key("CONCH_ORCH_ID"));
        assert!(is_valid_env_key("_A1"));
        assert!(!is_valid_env_key(""));
        assert!(!is_valid_env_key("1BAD"));
        assert!(!is_valid_env_key("FOO;rm -rf /"));
        assert!(!is_valid_env_key("FOO=BAR"));
    }

    #[test]
    fn stop_script_refuses_unsafe_run_dir() {
        for bad in ["", "/", "~", "~/", "/home/alice", "~/.conch/runs", "~/.conch/runs/..", "~/.conch/runs/a/../b"] {
            let s = stop_script(1234, Some(bad));
            assert!(!s.contains("rm -rf"), "unsafe dir leaked rm -rf: {bad} -> {s}");
        }
        let ok = stop_script(1234, Some("~/.conch/runs/cr-170000"));
        assert!(ok.contains("rm -rf"));
    }

    #[test]
    fn worktree_slug_and_merge_quoting_are_safe() {
        let slug = sanitize_slug("../escape;whoami");
        assert!(!slug.contains(".."));
        assert!(!slug.contains(';'));
        assert!(!slug.contains('/'));
        let wt = create_worktree_script("/repo", "../escape;whoami");
        assert!(wt.contains(&format!("wt=\"$root/.worktrees/\"'{slug}'")));
        let mg = merge_worktree_script("/repo", "/repo/.worktrees/b", "feat/$(id)'`x`");
        assert!(mg.contains("git commit -m '"));
        assert!(!mg.contains("git commit -m \""));
    }

    #[test]
    fn codex_resume_preserves_permission_policy() {
        let extra = LaunchExtra {
            permission: PermissionPolicy::ReadOnly,
            ..Default::default()
        };
        let s = launch_run_script_ex("cr-1", AgentKind::Codex, "/repo", "hi", Some("sid-1"), &extra);
        let b64 = s
            .split("printf %s \"")
            .find_map(|rest| rest.split("\" | base64 -d > \"$d/run.sh\"").next().filter(|p| p.len() < rest.len()))
            .expect("run.sh base64 payload");
        let decoded = String::from_utf8(B64.decode(b64).expect("valid b64")).expect("utf8");
        assert!(decoded.contains("read-only"), "decoded run.sh missing read-only:\n{decoded}");
    }
}
