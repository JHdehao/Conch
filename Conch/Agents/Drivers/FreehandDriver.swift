import Foundation

struct FreehandDriver: AgentDriver {
    let kind: AgentKind = .freehand

    let capabilities = AgentCapabilities(
        acceptsMidTurnInput: true,
        supportsModelPicker: true,
        supportedModes: [.claudeAuto, .claudeBypass],
        defaultMode: .claudeAuto,
        supportedEfforts: ["off", "low", "medium", "high", "xhigh", "max"],
        usageFileIDs: ["freehand"],
        customModelFooter: "填该工具支持的模型名称。"
    )

    func launchCommandLine(command: String) -> String {
        #"\#(command) <"$d/in" >>"$d/out" 2>"$d/err" &"#
    }

    func buildCommand(_ run: AgentScripts.Run) -> String {
        let isFirstTurn = run.sessionID == nil || run.sessionID?.isEmpty == true
        let prompt = isFirstTurn
            ? AgentScripts.clientPreamble(run.prompt)
            : run.prompt
        let payload: [String: String] = [
            "cwd": run.cwd,
            "prompt": prompt,
            "sessionID": run.sessionID ?? "",
            "model": run.model ?? "",
            "effort": run.effort ?? "",
        ]
        let payloadData = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        let payloadB64 = payloadData.base64EncodedString()
        // 优先走 Freehand 官方后台单进程 daemon（`freehand web --background --json`），
        // 与电脑端 Freehand Web/桌面端共享同一进程、同一内存上下文与 KV Cache，零分叉且支持 SSE 实时同步；
        // 若目标机器不支持或启动失败，自动无缝回退到 `freehand -p --json`。
        let bridge = """
        import base64, http.client, json, os, signal, subprocess, sys, threading, time, urllib.parse, urllib.request

        cfg = json.loads(base64.b64decode(sys.argv[2]).decode("utf-8"))
        cwd = os.path.expanduser(cfg.get("cwd") or "~")
        prompt = cfg.get("prompt") or ""
        sid = cfg.get("sessionID") or ""
        model = cfg.get("model") or ""
        effort = cfg.get("effort") or ""

        def fallback_cli():
            # 回退到一次性 CLI 时，断开 FIFO stdin 避免阻塞。
            try:
                devnull = os.open(os.devnull, os.O_RDONLY)
                os.dup2(devnull, 0)
                os.close(devnull)
            except Exception:
                pass
            cmd = ["freehand", "-p", prompt, "--json"]
            if sid: cmd += ["--resume", sid]
            if model: cmd += ["--model", model]
            if effort: cmd += ["--effort", effort]
            os.execvp("freehand", cmd)

        # 1. 启动或复用唯一的 Freehand 后台单进程 daemon
        try:
            proc = subprocess.run(
                ["freehand", "web", "--background", "--json"],
                cwd=cwd if os.path.isdir(cwd) else None,
                capture_output=True, text=True, timeout=30
            )
            if proc.returncode != 0:
                fallback_cli()
            info = json.loads((proc.stdout or "").strip().splitlines()[-1])
            url = info.get("url") or ""
            parsed = urllib.parse.urlsplit(url)
            if parsed.scheme != "http" or (parsed.hostname or "") not in ("127.0.0.1", "localhost", "::1") or parsed.port is None or not (1 <= parsed.port <= 65535):
                fallback_cli()
            token = urllib.parse.parse_qs(parsed.query).get("token", [""])[0]
            if not token:
                st = json.load(open(os.path.expanduser("~/.freehand/web.json")))
                token = st.get("token") or ""
            base = f"{parsed.scheme}://{parsed.netloc}"
            host, port = parsed.hostname or "127.0.0.1", parsed.port or 80
            if not token or not parsed.netloc:
                fallback_cli()
        except Exception:
            fallback_cli()

        class _NoRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, req, fp, code, msg, headers, newurl):
                return None

        # 禁用系统代理与自动重定向，避免 Bearer 令牌经代理或 30x 跨主机外泄
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect())

        def api_post(path, body):
            req = urllib.request.Request(
                base + path,
                data=json.dumps(body).encode("utf-8"),
                method="POST",
                headers={
                    "Authorization": f"Bearer {token}",
                    "Content-Type": "application/json",
                },
            )
            with opener.open(req, timeout=30) as resp:
                return json.loads(resp.read() or b"{}")

        def api_get(path):
            req = urllib.request.Request(
                base + path,
                method="GET",
                headers={
                    "Authorization": f"Bearer {token}",
                },
            )
            with opener.open(req, timeout=10) as resp:
                return json.loads(resp.read() or b"{}")

        # 2. 新建或复用同一 daemon 里的 session
        try:
            if not sid:
                res = api_post("/api/sessions", {"cwd": cwd})
                sid = res.get("id") or ""
                if not sid:
                    fallback_cli()
            if model:
                try: api_post(f"/api/sessions/{sid}/config", {"key": "model", "value": model})
                except Exception: pass
            if effort:
                try: api_post(f"/api/sessions/{sid}/config", {"key": "reasoning_effort", "value": effort})
                except Exception: pass
        except Exception:
            fallback_cli()

        sdir = os.path.expanduser(f"~/.freehand/sessions/{sid}")
        print(json.dumps({"type": "session", "id": sid, "path": sdir, "model": model}, ensure_ascii=False), flush=True)

        state_lock = threading.Lock()
        completed = False

        def is_completed():
            with state_lock:
                return completed

        def mark_completed():
            global completed
            with state_lock:
                completed = True

        # 收到 Conch 停止信号时，转发给 daemon 中断当前回合，并等待会话退出 busy 态再结束。
        def handle_term(signum, frame):
            if is_completed():
                sys.exit(0)
            try:
                api_post(f"/api/sessions/{sid}/interrupt", {})
            except Exception:
                pass
            deadline = time.monotonic() + 2.0
            while time.monotonic() < deadline:
                try:
                    st = api_get(f"/api/sessions/{sid}")
                    busy = bool(st.get("busy") or (st.get("state") or {}).get("busy"))
                    if not busy:
                        break
                except Exception:
                    break
                time.sleep(0.15)
            sys.exit(0)
        signal.signal(signal.SIGTERM, handle_term)
        signal.signal(signal.SIGINT, handle_term)

        def stdin_loop():
            try:
                for raw_line in sys.stdin:
                    line = raw_line.strip()
                    if not line or is_completed():
                        continue
                    try:
                        msg = json.loads(line)
                    except Exception:
                        continue
                    if not isinstance(msg, dict) or msg.get("type") != "steer":
                        continue
                    text = msg.get("text") or ""
                    if not isinstance(text, str) or not text.strip():
                        continue
                    try:
                        api_post(f"/api/sessions/{sid}/message", {"text": text, "mode": "steer"})
                    except Exception as exc:
                        sys.stderr.write(f"[conch-freehand-bridge] steer failed: {exc}\\n")
                        sys.stderr.flush()
            except Exception as exc:
                sys.stderr.write(f"[conch-freehand-bridge] stdin_loop error: {exc}\\n")
                sys.stderr.flush()

        # 3. 先建立 SSE 订阅流，再 POST /message，确保不错过首包事件
        conn = http.client.HTTPConnection(host, port, timeout=300)
        conn.request("GET", f"/api/sessions/{sid}/events", headers={
            "Authorization": f"Bearer {token}",
            "Accept": "text/event-stream",
        })
        resp = conn.getresponse()
        if resp.status != 200:
            fallback_cli()

        sent_msg = False
        stdin_started = False
        saw_activity = False
        try:
            while True:
                try:
                    raw = resp.readline()
                except Exception as exc:
                    print(json.dumps({"type": "result", "status": "error", "error": f"读取事件流失败：{exc}"}, ensure_ascii=False), flush=True)
                    mark_completed()
                    break
                if not raw:
                    break
                line = raw.decode("utf-8", errors="replace").strip()
                if not line.startswith("data:"):
                    continue
                payload_str = line[5:].strip()
                if not payload_str:
                    continue
                try:
                    ev = json.loads(payload_str)
                except Exception:
                    continue
                et = ev.get("type") or ""
                if et == "hello":
                    if not sent_msg:
                        sent_msg = True
                        try:
                            api_post(f"/api/sessions/{sid}/message", {"text": prompt, "mode": "steer"})
                        except Exception as exc:
                            print(json.dumps({"type": "result", "status": "error", "error": f"发送消息失败：{exc}"}, ensure_ascii=False), flush=True)
                            mark_completed()
                            break
                        if not stdin_started:
                            stdin_started = True
                            threading.Thread(target=stdin_loop, name="freehand-steer-stdin", daemon=True).start()
                    continue
                if et in ("model_call", "text", "reasoning", "tool_start", "tool_end", "retry", "compaction_start", "compaction", "compaction_failed"):
                    saw_activity = True
                    print(json.dumps(ev, ensure_ascii=False), flush=True)
                elif et == "turn_end":
                    if bool((ev.get("state") or {}).get("busy")):
                        continue
                    status = ev.get("status") or "replied"
                    err = ev.get("summary") or "" if status == "error" else ""
                    print(json.dumps({"type": "result", "status": status, "error": err}, ensure_ascii=False), flush=True)
                    mark_completed()
                    break
                elif et == "idle" and saw_activity:
                    if bool((ev.get("state") or {}).get("busy")):
                        continue
                    err = ev.get("problem") or ""
                    print(json.dumps({"type": "result", "status": "error" if err else "ok", "error": err}, ensure_ascii=False), flush=True)
                    mark_completed()
                    break
        except Exception as exc:
            print(json.dumps({"type": "result", "status": "error", "error": str(exc)}, ensure_ascii=False), flush=True)
            mark_completed()
        finally:
            try: conn.close()
            except Exception: pass
        if not is_completed():
            mark_completed()
            print(json.dumps({"type": "result", "status": "error", "error": "Freehand 后台事件流意外断开"}, ensure_ascii=False), flush=True)
        """
        let bridgeB64 = Data(bridge.utf8).base64EncodedString()
        return "python3 -u -c \"import base64,sys;exec(base64.b64decode(sys.argv[1]).decode())\" \(ShellQuoting.quote(bridgeB64)) \(ShellQuoting.quote(payloadB64))"
    }

    func postRunHookScript() -> String {
        """
        if command -v python3 >/dev/null 2>&1 && [ -s "$d/out" ]; then
          python3 - "$d/out" >>"$d/out" 2>/dev/null <<'FH_META'
        import json, os, sys
        sdir = None
        for line in open(sys.argv[1], errors="ignore"):
            if '"type": "session"' in line or '"type":"session"' in line:
                try:
                    ev = json.loads(line)
                    if ev.get("type") == "session" and ev.get("path"):
                        sdir = ev["path"]
                        break
                except Exception:
                    pass
        if sdir:
            meta = {}
            cfg = {}
            try:
                meta = json.load(open(os.path.join(sdir, ".state", "meta.json")))
            except Exception:
                pass
            for p in (os.path.join(sdir, "config.json"), os.path.expanduser("~/.freehand/config.json")):
                try:
                    c = json.load(open(p))
                    if c.get("context_window"):
                        cfg = c
                        break
                except Exception:
                    pass
            used = meta.get("last_context_tokens") or 0
            limit = cfg.get("context_window") or 0
            if used > 0 or limit > 0:
                print(json.dumps({"type": "conch_meta", "last_context_tokens": used, "context_window": limit}))
        FH_META
        fi
        """
    }

    func makeParser() -> any AgentLineParser {
        FreehandStreamParser()
    }

    func sessionListScript(limit: Int) -> String {
        """
        for d in "$HOME/.freehand/sessions"/*/; do
          [ -d "$d" ] || continue
          d="${d%/}"
          f="$d/transcript.json"
          [ -f "$f" ] || f="$d/session.json"
          [ -f "$f" ] || continue
          m=$(date -r "$f" +%s 2>/dev/null || stat -c %Y "$f" 2>/dev/null)
          printf '%s\\t%s\\n' "$m" "$d"
        done | sort -rn | head -n \(limit)
        """
    }

    func sessionDetailsScript(paths: [String]) -> String {
        let quoted = paths.map(ShellQuoting.quote).joined(separator: " ")
        return """
        python3 - \(quoted) <<'FH_SESSIONS'
        import json, os, sys
        for d in sys.argv[1:]:
            d = d.rstrip("/")
            sp = os.path.join(d, "session.json")
            tp = os.path.join(d, "transcript.json")
            if not os.path.isfile(sp) and not os.path.isfile(tp):
                continue
            m = int(os.path.getmtime(tp if os.path.isfile(tp) else sp))
            print("@@S\\t%d\\t%s" % (m, d))
            try:
                meta = json.load(open(sp))
            except Exception:
                meta = {}
            cwd = meta.get("cwd") or os.path.expanduser("~")
            title = preview = ""
            try:
                items = json.load(open(os.path.join(d, "transcript.json"))).get("items", [])
                for it in items:
                    if it.get("role") != "user":
                        continue
                    c = it.get("content") or ""
                    if "</context>" in c:
                        c = c.split("</context>", 1)[-1]
                    if "</conch-client>" in c:
                        c = c.split("</conch-client>", 1)[-1]
                    c = c.strip()
                    if not c or c.startswith("[harness]"):
                        continue
                    title = c.splitlines()[0][:80]
                    preview = c[:200]
                    break
            except Exception:
                pass
            print('C\\t"cwd":' + json.dumps(cwd, ensure_ascii=False))
            if title:
                print('T\\t"title":' + json.dumps(title, ensure_ascii=False))
            if preview:
                print('L\\t"lastPrompt":' + json.dumps(preview, ensure_ascii=False))
        FH_SESSIONS
        """
    }

    func historyScript(_ session: AgentSessionSummary) -> String {
        let dir = ShellQuoting.quote(session.path)
        return """
        if [ -f \(dir)/transcript.json ]; then
          cat \(dir)/transcript.json | \(Self.stripImagesSnippet) | if command -v gzip >/dev/null 2>&1; then gzip -c; else cat; fi
        else
          printf '{"items":[]}'
        fi
        """
    }

    func parseHistory(_ lines: [Substring]) -> (items: [AgentItem], context: AgentContextUsage?) {
        (FreehandTranscript.items(from: lines), FreehandTranscript.lastContext(from: lines))
    }

    @MainActor func modelOptions(hub: AgentHub, hostID: UUID) -> [AgentModelOption] {
        hub.freehandModels[hostID] ?? []
    }

    @MainActor func defaultModel(hub: AgentHub, hostID: UUID) -> String? {
        hub.freehandDefaultModel[hostID]
    }

    @MainActor func defaultEffort(hub: AgentHub, hostID: UUID) -> String? {
        hub.freehandDefaultEffort[hostID]
    }

    @MainActor func loadModels(for conversation: AgentConversation, hub: AgentHub) async {
        await hub.loadFreehandModels(for: conversation)
    }

    @MainActor func slashCommands(hub: AgentHub, hostID: UUID) -> [AgentSlashCommand] {
        if let data = UserDefaults.standard.data(forKey: "agent.freehandCommands.\(hostID.uuidString)"),
           let saved = try? JSONDecoder().decode([[String]].self, from: data), !saved.isEmpty {
            let pairs = saved.compactMap { $0.count >= 2 ? (name: $0[0], description: $0[1]) : nil }
            return AgentCommands.freehand(remote: pairs)
        }
        return AgentCommands.freehand(remote: [])
    }

    @MainActor func loadSlashCommands(for conversation: AgentConversation, hub: AgentHub) async {
        let script = #"""
        python3 - <<'FH_CMDS'
        import glob, os, re
        seen = set()
        def emit(name, desc):
            name = name.strip().lstrip("/")
            if not name or name in seen: return
            seen.add(name)
            desc = " ".join(desc.split())[:120]
            print(f"{name}\t{desc}")
        def parse_fm(path):
            try:
                txt = open(path, errors="ignore").read(4096)
            except Exception:
                return "", ""
            m = re.match(r"^---\n(.*?)\n---", txt, re.S)
            if not m: return "", ""
            fm = m.group(1)
            nm = re.search(r"^name:\s*[\"']?([^\n\"']+)[\"']?", fm, re.M)
            dm = re.search(r"^description:\s*(?:[>|]-?\s*\n)?(.*?)(?=\n[a-zA-Z_-]+:|\Z)", fm, re.S | re.M)
            return (nm.group(1).strip() if nm else ""), (dm.group(1).strip().strip("\"'") if dm else "")
        for p in sorted(glob.glob(os.path.expanduser("~/.freehand/commands/*.md"))):
            stem = os.path.splitext(os.path.basename(p))[0]
            nm, dm = parse_fm(p)
            emit(nm or stem, dm)
        for p in sorted(glob.glob(os.path.expanduser("~/.agents/skills/*/SKILL.md"))):
            stem = os.path.basename(os.path.dirname(p))
            nm, dm = parse_fm(p)
            emit(nm or stem, dm)
        FH_CMDS
        """#
        guard let output = try? await conversation.connection.capture(script, timeout: 15) else { return }
        let pairs: [(name: String, description: String)] = output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard !fields[0].isEmpty else { return nil }
            return (name: fields[0], description: fields.count > 1 ? fields[1] : "")
        }
        hub.rememberFreehandCommands(pairs, hostID: conversation.target.hostID)
    }
}
