//! 跨主机历史会话扫描与加载脚本（Claude / Codex / Antigravity / Freehand）。

use crate::model::AgentKind;
use super::shell_quote;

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
                                # 注意：循环变量 m 是 mtime，这里用独立变量名，避免覆盖成 Match 对象
                                mm = re.search(r"^#\s*(?:检查点[:：]\s*)?(.+)$", raw_c, re.M)
                                if mm:
                                    fallback_title = clean_title(mm.group(1))
                            continue
                        if c and not c.startswith("[harness]"):
                            title = c
                            break
        except Exception:
            pass
        title = title or fallback_title
        results.append({"kind": "freehand", "id": sid, "path": d, "cwd": cwd, "title": title, "mtime": m})

results.sort(key=lambda x: x["mtime"] if isinstance(x.get("mtime"), int) else 0, reverse=True)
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
