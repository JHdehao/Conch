import Foundation

struct AgyDriver: AgentDriver {
    let kind: AgentKind = .agy

    let capabilities = AgentCapabilities(
        acceptsMidTurnInput: true,
        supportsModelPicker: true,
        supportedModes: [.agyDefault, .agyAcceptEdits, .agyAuto, .agyPlan, .agyBypass],
        defaultMode: .agyDefault,
        supportedEfforts: ["low", "medium", "high", "xhigh"],
        usageFileIDs: ["agy", "antigravity"],
        customModelFooter: "填 `agy models` 支持的任意模型 ID，可直接指定完整档位（如 gemini-4-neon-xhigh）。"
    )

    func buildCommand(_ run: AgentScripts.Run) -> String {
        var args = ["agy", "acp", "--stdio"]
        if run.mode == .agyBypass || run.mode == .claudeBypass {
            args.append("--dangerously-skip-permissions")
        }
        if let folder = run.uploadFolder, !folder.isEmpty {
            args += ["--add-dir", folder]
        }
        return args.map(ShellQuoting.quote).joined(separator: " ") + #" --app-data-dir "$AGY_DIR""#
    }

    func launchCommandLine(command: String) -> String {
        #"\#(command) <"$d/in" >>"$d/out" 2>"$d/err" &"#
    }

    func supervisorPrelude() -> String {
        AgentScripts.agyDataDirInit
    }

    func makeParser() -> any AgentLineParser {
        AgyStreamParser()
    }

    func sessionListScript(limit: Int) -> String {
        """
        \(AgentScripts.agyDataDirInit)
        base="$HOME/.gemini/$AGY_DIR"
        if command -v python3 >/dev/null 2>&1; then
        python3 - "$base" \(limit) <<'PY'
        import datetime, os, sqlite3, sys
        base = sys.argv[1]
        limit = int(sys.argv[2])
        conv_dir = os.path.join(base, "conversations")
        db_path = os.path.join(base, "conversation_summaries.db")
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
                            idx = rest.index(sep)
                            frac, tz = rest[:idx], rest[idx:]
                            break
                    else:
                        frac = rest
                    s = f"{head}.{frac[:6]}{tz}"
                if s.endswith("Z"):
                    s = s[:-1] + "+00:00"
                return int(datetime.datetime.fromisoformat(s).timestamp())
            except Exception:
                return 0
        meta = {}
        if os.path.isfile(db_path):
            try:
                con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
                for cid, lm, sc, parent, depth in con.execute(
                    "SELECT conversation_id, last_modified_time, step_count, parent_conversation_id, nesting_depth FROM conversation_summaries"
                ):
                    meta[cid] = (parse_ts(lm), int(sc or 0), bool(parent) or int(depth or 0) > 0)
                con.close()
            except Exception:
                pass
        entries = []
        if os.path.isdir(conv_dir):
            for name in os.listdir(conv_dir):
                if not name.endswith(".db"):
                    continue
                cid = name[:-3]
                info = meta.get(cid)
                if info and info[2]:
                    continue
                p = os.path.join(conv_dir, name)
                if not os.path.isfile(p):
                    continue
                m = int(os.path.getmtime(p))
                wal = p + "-wal"
                has_wal = os.path.isfile(wal)
                if has_wal:
                    m = max(m, int(os.path.getmtime(wal)))
                if info and info[0] > m:
                    m = info[0]
                if info and info[1] == 0 and not has_wal:
                    continue
                entries.append((m, p))
        entries.sort(key=lambda x: x[0], reverse=True)
        for m, p in entries[:limit]:
            print(f"{m}\\t{p}")
        PY
        else
        for f in "$base/conversations"/*.db; do
          [ -f "$f" ] || continue
          \(Self.mtimeSnippet)
          if [ -f "${f}-wal" ]; then
            mw=$(date -r "${f}-wal" +%s 2>/dev/null || stat -c %Y "${f}-wal" 2>/dev/null)
            [ "${mw:-0}" -gt "${m:-0}" ] && m=$mw
          fi
          printf '%s\\t%s\\n' "${m:-0}" "$f"
        done | sort -rn | head -n \(limit)
        fi
        """
    }

    func sessionDetailsScript(paths: [String]) -> String {
        let quoted = paths.map(ShellQuoting.quote).joined(separator: " ")
        return """
        \(AgentScripts.agyDataDirInit)
        db="$HOME/.gemini/$AGY_DIR/conversation_summaries.db"
        if command -v python3 >/dev/null 2>&1; then
        python3 - "$db" \(quoted) <<'PY'
        import datetime, json, os, sqlite3, sys, urllib.parse
        db_path = sys.argv[1]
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
                            idx = rest.index(sep)
                            frac, tz = rest[:idx], rest[idx:]
                            break
                    else:
                        frac = rest
                    s = f"{head}.{frac[:6]}{tz}"
                if s.endswith("Z"):
                    s = s[:-1] + "+00:00"
                return int(datetime.datetime.fromisoformat(s).timestamp())
            except Exception:
                return 0
        rows = {}
        if os.path.isfile(db_path):
            try:
                con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
                for cid, title, preview, uris, lm in con.execute(
                    "SELECT conversation_id, title, preview, workspace_uris, last_modified_time FROM conversation_summaries"
                ):
                    rows[cid] = (title or "", preview or "", uris or "", parse_ts(lm))
                con.close()
            except Exception:
                pass
        for p in sys.argv[2:]:
            if not os.path.isfile(p):
                continue
            cid = os.path.basename(p)
            if cid.endswith(".db"):
                cid = cid[:-3]
            title, preview, uris, sum_m = rows.get(cid, ("", "", "", 0))
            m = int(os.path.getmtime(p))
            wal = p + "-wal"
            if os.path.isfile(wal):
                m = max(m, int(os.path.getmtime(wal)))
            if sum_m > m:
                m = sum_m
            print(f"@@S\\t{m}\\t{p}")
            cwd = ""
            if uris:
                try:
                    parsed = json.loads(uris)
                    if isinstance(parsed, list):
                        for u in parsed:
                            if isinstance(u, str) and u.startswith("file://"):
                                cwd = urllib.parse.unquote(urllib.parse.urlparse(u).path)
                                break
                except Exception:
                    pass
            if not cwd:
                cwd = os.path.expanduser("~")
            print("C\\t\\"cwd\\":" + json.dumps(cwd, ensure_ascii=False))
            if title:
                print("T\\t\\"title\\":" + json.dumps(title[:200], ensure_ascii=False))
            if preview:
                print("L\\t\\"lastPrompt\\":" + json.dumps(preview[:200], ensure_ascii=False))
        PY
        else
        for f in \(quoted); do
          [ -f "$f" ] || continue
          \(Self.mtimeSnippet)
          if [ -f "${f}-wal" ]; then
            mw=$(date -r "${f}-wal" +%s 2>/dev/null || stat -c %Y "${f}-wal" 2>/dev/null)
            [ "${mw:-0}" -gt "${m:-0}" ] && m=$mw
          fi
          printf '@@S\\t%s\\t%s\\n' "$m" "$f"
          id=$(basename "$f" .db)
          id_sql=$(printf '%s' "$id" | sed "s/'/''/g")
          printf 'C\\t"cwd":"%s"\\n' "$HOME"
          t=$(sqlite3 "$db" "select title from conversation_summaries where conversation_id='$id_sql'" 2>/dev/null)
          [ -z "$t" ] && t=$(sqlite3 "$db" "select preview from conversation_summaries where conversation_id='$id_sql'" 2>/dev/null | head -c 80)
          printf 'T\\t"title":"%s"\\n' "$(printf '%s' "$t" | tr -d '"' | tr '\\n' ' ')"
          printf 'L\\t"lastPrompt":"%s"\\n' "$(sqlite3 "$db" "select preview from conversation_summaries where conversation_id='$id_sql'" 2>/dev/null | head -c 200 | tr -d '"' | tr '\\n' ' ')"
        done
        fi
        """
    }

    func historyScript(_ session: AgentSessionSummary) -> String {
        let sid = ShellQuoting.quote(session.id)
        let cwd = session.cwd.isEmpty ? "\"$HOME\"" : AgentScripts.path(session.cwd)
        return """
        \(AgentScripts.agyDataDirInit)
        {
        python3 - "$AGY_DIR" \(sid) \(cwd) <<'PY'
        import json, select, subprocess, sys, time
        agy_dir, sid, cwd = sys.argv[1], sys.argv[2], sys.argv[3]
        p = subprocess.Popen(
            ["agy", "acp", "--stdio", "--app-data-dir", agy_dir],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=False, bufsize=0
        )
        def send(o):
            p.stdin.write((json.dumps(o) + "\\n").encode("utf-8"))
            p.stdin.flush()
        send({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{},"clientInfo":{"name":"conch","version":"0.1"}}})
        send({"jsonrpc":"2.0","id":2,"method":"session/load","params":{"sessionId":sid,"cwd":cwd,"mcpServers":[]}})
        deadline = time.time() + 45
        while time.time() < deadline:
            r, _, _ = select.select([p.stdout], [], [], 0.5)
            if not r:
                if p.poll() is not None:
                    break
                continue
            line = p.stdout.readline()
            if not line:
                break
            text_line = line.decode("utf-8", "replace")
            sys.stdout.write(text_line)
            sys.stdout.flush()
            try:
                obj = json.loads(text_line)
                if obj.get("id") == 2:
                    break
            except Exception:
                pass
        try:
            p.terminate()
            p.wait(timeout=2)
        except Exception:
            p.kill()
        PY
        } | \(Self.stripImagesSnippet) | if command -v gzip >/dev/null 2>&1; then gzip -c; else cat; fi
        """
    }

    func parseHistory(_ lines: [Substring]) -> (items: [AgentItem], context: AgentContextUsage?) {
        (AgyAcpSession.history(lines), nil)
    }

    @MainActor func modelOptions(hub: AgentHub, hostID: UUID) -> [AgentModelOption] {
        hub.cachedAgyModels(hostID: hostID)
    }

    @MainActor func defaultModel(hub: AgentHub, hostID: UUID) -> String? {
        hub.cachedAgyDefaultModel(hostID: hostID)
    }

    @MainActor func defaultEffort(hub: AgentHub, hostID: UUID) -> String? {
        hub.cachedAgyDefaultEffort(hostID: hostID)
    }

    @MainActor func loadModels(for conversation: AgentConversation, hub: AgentHub) async {
        await hub.loadAgyModels(for: conversation)
    }

    @MainActor func slashCommands(hub: AgentHub, hostID: UUID) -> [AgentSlashCommand] {
        if let data = UserDefaults.standard.data(forKey: "agent.agyCommands.\(hostID.uuidString)"),
           let saved = try? JSONDecoder().decode([[String]].self, from: data), !saved.isEmpty {
            let pairs = saved.compactMap { $0.count >= 2 ? (name: $0[0], description: $0[1]) : nil }
            if !pairs.isEmpty { return AgentCommands.agy(remote: pairs) }
        }
        return AgentCommands.agyFallback
    }
}
