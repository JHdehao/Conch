//! Git Worktree 隔离、增量 Diff 证据验收与分支合并脚本。

use super::{sanitize_slug, shell_path, shell_quote};

/// 在指定 Git 仓库创建隔离 Worktree（`.worktrees/<slug>`）并返回新路径，用于多 Agent 并行零冲突编排。
pub fn create_worktree_script(repo_cwd: &str, slug: &str) -> String {
    let cwd_expr = shell_path(repo_cwd);
    let safe_slug = sanitize_slug(slug);
    let slug_q = shell_quote(&safe_slug);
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
    let commit_msg_q = shell_quote(&format!("conch: worker checkpoint ({branch})"));
    format!(
        r#"set -e
cd {wt_expr} 2>/dev/null || {{ echo "@@MERGE_ERR Worktree 目录不存在"; exit 0; }}
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
  git add -A
  git commit -m {commit_msg_q} >/dev/null 2>&1 || true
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
rm -f /tmp/conch-merge-$$.log"#
    )
}
