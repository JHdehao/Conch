//! 跨主机实时上下文遥测与账户配额采集脚本（对齐手机 Conch）。

use crate::model::AgentKind;
use super::shell_quote;

/// - Claude / Codex / Dsh：提取当前会话磁盘 JSONL 精确 token/缓存/模型 + 合并可选外部配额缓存（`$XDG_STATE_HOME/omarchy/agents/usage/<id>.json`）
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

