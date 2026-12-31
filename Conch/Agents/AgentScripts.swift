import Foundation

/// Shell scripts Conch runs on the remote machine to drive Claude Code / Codex.
/// Everything is POSIX sh and works on macOS and Linux.
enum AgentScripts {
    /// Non-interactive SSH sessions skip .zshrc/.bashrc, where tools installed by
    /// npm, nvm, Homebrew or the Claude installer usually add themselves to PATH.
    /// These go after the user's own PATH so their choice of binary still wins.
    static let pathPrelude = """
    export PATH="$PATH:$HOME/.local/bin:$HOME/.claude/local:/opt/homebrew/bin:/usr/local/bin:$HOME/.npm-global/bin:$HOME/.bun/bin:$HOME/.volta/bin:$HOME/.cargo/bin:$HOME/.local/share/mise/shims"
    if ! command -v node >/dev/null 2>&1 && [ -s "$HOME/.nvm/nvm.sh" ]; then . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1; fi
    """

    /// Runs `script` under the user's login shell (so their profile's PATH applies),
    /// whatever that shell is — the script is passed base64-encoded so no quoting
    /// survives more than one layer.
    static func wrap(_ script: String) -> String {
        // sh reads the script from the pipe, so commands must not inherit it as stdin
        // (Node-based CLIs read stdin and would swallow the rest of the script).
        let body = pathPrelude + "\n{\n" + script + "\n} </dev/null\n"
        let encoded = Data(body.utf8).base64EncodedString()
        return "/bin/sh -c 'exec \"${SHELL:-/bin/sh}\" -lc \"printf %s \(encoded) | base64 -d | /bin/sh\"'"
    }

    /// A string as the inside of a JSON string literal (quotes and backslashes escaped).
    static func jsonBody(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed),
           let quoted = String(data: data, encoding: .utf8), quoted.hasPrefix("\""), quoted.hasSuffix("\"") {
            return String(quoted.dropFirst().dropLast())
        }
        return value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// A path for the shell: a leading `~` expands to $HOME, the rest is quoted.
    static func path(_ value: String) -> String {
        if value == "~" || value.isEmpty { return "\"$HOME\"" }
        if value.hasPrefix("~/") { return "\"$HOME\"/" + ShellQuoting.quote(String(value.dropFirst(2))) }
        return ShellQuoting.quote(value)
    }

    static let probe = """
    echo "@@HOME $HOME"
    if command -v ip >/dev/null 2>&1; then
      lan=$(ip -4 -o addr show scope global 2>/dev/null | awk '$2 !~ /^(lo|docker|br-|virbr|veth|tailscale|utun|tun|wg|Mihomo|mihomo|cni|flannel|podman)/ { split($4,a,"/"); ip=a[1]; if (ip ~ /^(192\\.168\\.|10\\.|172\\.(1[6-9]|2[0-9]|3[0-1])\\.)/) print ip }' | tr '\\n' ' ')
    elif command -v ifconfig >/dev/null 2>&1; then
      lan=$(ifconfig 2>/dev/null | awk '/^[a-zA-Z0-9]/ { iface=$1 } $1=="inet" && iface !~ /^(lo|utun|bridge|awdl|llw|anpi|docker|vmnet)/ { if ($2 ~ /^(192\\.168\\.|10\\.|172\\.(1[6-9]|2[0-9]|3[0-1])\\.)/) print $2 }' | tr '\\n' ' ')
    fi
    [ -n "${lan:-}" ] && echo "@@LAN $lan"
    for c in claude codex agy pi dsh freehand; do
      if command -v "$c" >/dev/null 2>&1; then
        echo "@@AGENT $c ok $("$c" --version 2>&1 | head -n 1)"
      else
        echo "@@AGENT $c"
      fi
    done
    """

    /// Freehand's model catalog, default model/effort, and context window.
    /// Reads config.json first, probes a local api_base (/models) with a short timeout
    /// so locally served models appear at the top, then appends models.json cache.
    static let freehandModels = """
    if command -v python3 >/dev/null 2>&1; then
      python3 - <<'FH_MODELS'
    import json, os, urllib.request
    home = os.path.expanduser("~/.freehand")
    cfg = {}
    try:
        cfg = json.load(open(os.path.join(home, "config.json")))
    except Exception:
        pass
    default_model = (cfg.get("model") or "").strip()
    default_effort = (cfg.get("reasoning_effort") or "").strip()
    if default_model or default_effort:
        print("@@DEFAULT\\t%s\\t%s" % (default_model, default_effort))
    ctx = cfg.get("context_window")
    if isinstance(ctx, int) and ctx > 0:
        print("@@CTX\\t%d" % ctx)
    seen = set()
    def emit(mid, title, detail=""):
        mid = (mid or "").strip()
        if not mid or mid in seen:
            return
        seen.add(mid)
        print("@@MODEL\\t%s\\t%s\\t%s" % (mid, (title or mid).strip(), detail))
    api_base = (cfg.get("api_base") or "").strip().rstrip("/")
    if api_base and ("127.0.0.1" in api_base or "localhost" in api_base):
        try:
            req = urllib.request.Request(api_base + "/models")
            with urllib.request.urlopen(req, timeout=2) as resp:
                data = json.loads(resp.read().decode("utf-8", "ignore"))
                for item in (data.get("data") or []):
                    mid = item.get("id") if isinstance(item, dict) else None
                    if mid:
                        emit(mid, mid, "本地")
        except Exception:
            pass
    if default_model:
        emit(default_model, default_model, "当前配置")
    try:
        data = json.load(open(os.path.join(home, "models.json")))
        for key, value in (data.get("models") or {}).items():
            title = (value or {}).get("display_name") or key
            emit(key, title, "")
    except Exception:
        pass
    FH_MODELS
    else
      freehand models 2>/dev/null | while read -r m; do
        [ -n "$m" ] && printf '@@MODEL\t%s\t%s\t\n' "$m" "$m"
      done
    fi
    """

    private static let mtime = #"m=$(date -r "$f" +%s 2>/dev/null || stat -c %Y "$f" 2>/dev/null)"#

    /// Prefers Antigravity 2.0 desktop GUI's data dir (`~/.gemini/antigravity`) when present
    /// so conversations, skills, MCP and models stay in sync with the desktop app; falls back
    /// to `antigravity-cli` on headless servers.
    static let agyDataDirInit = #"AGY_DIR=antigravity-cli; [ -d "$HOME/.gemini/antigravity" ] && AGY_DIR=antigravity"#

    /// Cheap: just the newest session files and their modification times ("mtime\tpath").
    static func listSessionFiles(_ kind: AgentKind, limit: Int = 60) -> String {
        kind.driver.sessionListScript(limit: limit)
    }

    /// Titles and projects for just the given files (the ones not already cached).
    static func sessionDetails(_ kind: AgentKind, paths: [String]) -> String {
        kind.driver.sessionDetailsScript(paths: paths)
    }

    static func history(_ session: AgentSessionSummary) -> String {
        session.kind.driver.historyScript(session)
    }

    /// Undoes the gzip `history` may apply; anything else comes back unchanged.
    static func ungzip(_ data: Data) throws -> Data {
        let bytes = [UInt8](data.prefix(10))
        guard bytes.count == 10, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return data }
        // gzip writing a pipe sets no optional header fields; the body is raw DEFLATE
        // (Apple's "zlib"), followed by an 8-byte CRC and length.
        guard bytes[3] == 0, data.count > 18 else { throw CocoaError(.fileReadCorruptFile) }
        let body = data.subdata(in: data.startIndex + 10 ..< data.endIndex - 8)
        return try (body as NSData).decompressed(using: .zlib) as Data
    }

    static func listDirectories(_ directory: String) -> String {
        """
        cd \(path(directory)) 2>/dev/null || { echo "@@NODIR"; cd; }
        echo "@@PWD $(pwd)"
        ls -1Ap 2>/dev/null | grep '/$' | head -n 400
        """
    }

    struct Run {
        var kind: AgentKind
        var cwd: String
        var prompt: String
        var sessionID: String?
        var mode: AgentMode
        var allowedTools: [String]
        var model: String?
        var effort: String?
        /// Claude only: emit a next-prompt suggestion after each turn (needs a recent Claude Code).
        var promptSuggestions = false
        /// Where this turn's attachments were uploaded (see AgentAttachmentPrompt).
        var uploadFolder: String?
        /// Remote paths of attached images: Codex gets them as localImage input.
        var imagePaths: [String] = []
        /// Claude only: a stream-json message file to read the prompt from, when it carries images.
        var messageFile: String?
        /// Lines written first to the agent's input pipe (`<runDir>/in`): Claude's message,
        /// the app server's handshake. More can be added while it works (`inject`); Claude
        /// Code and the Codex app server keep reading until the pipe closes.
        var opening: [String] = []
        /// Where the run lives on the computer: its log, pid files and input pipe. The
        /// agent runs detached and writes to the log, so a dropped connection doesn't end
        /// the turn; Conch reattaches and reads on from where it was (`attach`).
        var runDir = "~/.conch/runs/" + UUID().uuidString.lowercased()
        /// 用户确认已关闭电脑端窗口后强制接管，跳过本次跨端防分叉拦截并刷新基线。
        var forceTakeover = false

        var inputPipe: String { runDir + "/in" }
    }

    /// Tells Claude it's talking to someone holding a phone, not sitting at the computer.
    /// Terminal-only output (show_image / show_video) is invisible there; a
    /// `[[conch-video:/path]]` line becomes a playable card in Conch instead.
    static let phoneClientPrompt = """
    手机端 Conch 对话（看不到电脑屏）。展示本地文件独占一行写绝对路径：
    [[conch-image:/path]] 图 | [[conch-video:/path]] 视频 | [[conch-audio:/path]] 音频
    [[conch-3d:/path.glb]] / [[conch-sculta:/path.sculta]] 3D（旧 conch-forma 也可）
    [[conch-html:/path.html]] 网页（直传原文件，支持CDN与全屏交互，勿贴大HTML或阉割版）
    [[conch-doc:/path]] 文档(pdf/docx/pptx/xlsx)
    极短片段（表格/SVG）可写裸HTML（勿用```）。回复简洁。
    """

    /// 第一条消息前统一包上客户端说明（Claude 走 --append-system-prompt，其余代理用这段前缀）。
    static func clientPreamble(_ prompt: String) -> String {
        "<conch-client>\n\(phoneClientPrompt)\n</conch-client>\n\n" + prompt
    }

    /// The line parser for each CLI's output.
    static func parser(for kind: AgentKind) -> any AgentLineParser {
        kind.driver.makeParser()
    }

    /// Starts the agent in the background, reports its pid so Stop can kill it,
    /// and streams its JSON events on stdout.
    static func run(_ run: Run) -> String {
        let driver = run.kind.driver
        let command = driver.buildCommand(run)
        let dir = path(run.runDir)
        let feed = run.messageFile.map { "cat \(ShellQuoting.quote($0))" }
            ?? "printf %s \(Data((run.opening.joined(separator: "\n") + "\n").utf8).base64EncodedString()) | base64 -d"
        let start = driver.launchCommandLine(command: command)
        let launch: String
        if driver.capabilities.acceptsMidTurnInput {
            launch = """
            mkfifo -m 600 "$d/in" || { echo 1 > "$d/exit"; exit 1; }
            filter=""
            \(start)
            pid=$!
            sleep 86400 >"$d/in" &
            hold=$!
            echo $hold > "$d/hold"
            { \(feed); } >"$d/in" &
            feeder=$!
            """
        } else {
            launch = """
            filter=""
            hold=""
            feeder=""
            \(start)
            pid=$!
            """
        }
        let prelude = driver.supervisorPrelude()
        let postRunHook = driver.postRunHookScript()
        let cleanTitle = String(
            run.prompt
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(60)
        )
        let metaSession = run.sessionID ?? ""
        let stopPreviousSameSession: String
        if !metaSession.isEmpty {
            let sidNeedle = ShellQuoting.quote("\"sessionId\":\"\(jsonBody(metaSession))\"")
            let sidAltNeedle = ShellQuoting.quote("\"session_id\":\"\(jsonBody(metaSession))\"")
            let kindNeedle = ShellQuoting.quote("\"kind\":\"\(jsonBody(run.kind.rawValue))\"")
            // 在启动新进程之前先结束同 (kind, sessionId) 的旧 run（含首个新建会话时 meta.json 中 sessionId 为空、
            // 仅在 out 头部出现 session_id 的情况），避免两个 --resume 进程并发读写同一个会话。
            stopPreviousSameSession = """
            for old in "$HOME"/.conch/runs/*/; do
              old=${old%/}
              [ "$old" = "$d" ] && continue
              [ ! -f "$old/exit" ] && [ -f "$old/meta.json" ] || continue
              grep -qF \(kindNeedle) "$old/meta.json" 2>/dev/null || continue
              if ! grep -qF \(sidNeedle) "$old/meta.json" 2>/dev/null; then
                head -n 16 "$old/out" 2>/dev/null | grep -q -F -e \(sidNeedle) -e \(sidAltNeedle) || continue
              fi
              oh=$(cat "$old/hold" 2>/dev/null)
              [ -n "$oh" ] && kill "$oh" 2>/dev/null
              op=$(cat "$old/pid" 2>/dev/null)
              if [ -n "$op" ] && kill -0 "$op" 2>/dev/null; then
                pkill -TERM -P "$op" 2>/dev/null
                kill -TERM "$op" 2>/dev/null
                w=0
                while kill -0 "$op" 2>/dev/null && [ $w -lt 10 ]; do sleep 0.2; w=$((w + 1)); done
                kill -0 "$op" 2>/dev/null && kill -KILL "$op" 2>/dev/null
              fi
            done
            """
        } else {
            stopPreviousSameSession = ""
        }
        let recordAgyStep: String
        if run.kind == .agy {
            let sidQuoted = ShellQuoting.quote(metaSession)
            recordAgyStep = """
            if command -v python3 >/dev/null 2>&1; then
              python3 - "$d/out" \(sidQuoted) "$AGY_DIR" <<'AGY_MARK' 2>/dev/null || true
            import json, os, sys
            out_path, sid, agy_dir = sys.argv[1], sys.argv[2], sys.argv[3]
            if not sid:
                try:
                    for line in open(out_path, errors="ignore"):
                        if '"sessionId"' in line:
                            obj = json.loads(line)
                            sid = (obj.get("result") or {}).get("sessionId") or ""
                            if sid: break
                except Exception:
                    pass
            if sid:
                tpath = os.path.expanduser(f"~/.gemini/{agy_dir}/brain/{sid}/.system_generated/logs/transcript.jsonl")
                last_step = -1
                if os.path.isfile(tpath):
                    try:
                        with open(tpath, "rb") as f:
                            f.seek(max(0, os.path.getsize(tpath) - 65536))
                            for raw in f.read().splitlines():
                                if not raw: continue
                                try:
                                    si = json.loads(raw).get("step_index")
                                    if isinstance(si, int) and si > last_step: last_step = si
                                except Exception:
                                    pass
                    except Exception:
                        pass
                if last_step >= 0:
                    mdir = os.path.expanduser("~/.conch/agy-steps")
                    os.makedirs(mdir, mode=0o700, exist_ok=True)
                    with open(os.path.join(mdir, sid), "w") as wf:
                        wf.write(str(last_step))
            AGY_MARK
            fi
            """
        } else {
            recordAgyStep = ""
        }

        let conflictCheck: String
        if !metaSession.isEmpty, !run.forceTakeover, (run.kind == .agy || run.kind == .freehand) {
            let sidQuoted = ShellQuoting.quote(metaSession)
            if run.kind == .agy {
                conflictCheck = """
                \(agyDataDirInit)
                if command -v python3 >/dev/null 2>&1; then
                  python3 - \(sidQuoted) "$AGY_DIR" <<'AGY_GUARD'
                import json, os, subprocess, sys, time
                sid, agy_dir = sys.argv[1], sys.argv[2]
                tpath = os.path.expanduser(f"~/.gemini/{agy_dir}/brain/{sid}/.system_generated/logs/transcript.jsonl")
                if not os.path.isfile(tpath):
                    sys.exit(0)
                # 检查桌面 Antigravity language_server 是否在线
                try:
                    ps = subprocess.run(["pgrep", "-f", "language_server.*--app_data_dir"], capture_output=True, text=True)
                    desktop_alive = ps.returncode == 0 and bool(ps.stdout.strip())
                except Exception:
                    desktop_alive = False
                if not desktop_alive:
                    sys.exit(0)
                last_step = -1
                try:
                    with open(tpath, "rb") as f:
                        f.seek(max(0, os.path.getsize(tpath) - 65536))
                        for raw in f.read().splitlines():
                            if not raw: continue
                            try:
                                si = json.loads(raw).get("step_index")
                                if isinstance(si, int) and si > last_step: last_step = si
                            except Exception:
                                pass
                except Exception:
                    sys.exit(0)
                mpath = os.path.expanduser(f"~/.conch/agy-steps/{sid}")
                saved = None
                if os.path.isfile(mpath):
                    try:
                        saved = int(open(mpath).read().strip())
                    except Exception:
                        saved = None
                age = time.time() - os.path.getmtime(tpath)
                if saved is not None and last_step > saved:
                    print(f"@@CONFLICT 电脑端 Antigravity 已推进此会话（step {saved} → {last_step}），直接续发会分叉并重算全部上下文缓存。请先关闭电脑端该窗口，或点下方「强制接管」。")
                    sys.exit(2)
                if saved is None and age < 1200 and last_step >= 0:
                    print(f"@@CONFLICT 此会话在 {int(age//60)} 分钟前由电脑端 Antigravity 更新（step {last_step}），直接续发可能与桌面窗口分叉并重算缓存。请确认已关闭电脑端窗口，或点下方「强制接管」。")
                    sys.exit(2)
                AGY_GUARD
                  rc=$?
                  [ $rc -eq 2 ] && exit 2
                fi
                """
            } else {
                conflictCheck = """
                if command -v python3 >/dev/null 2>&1; then
                  python3 - \(sidQuoted) <<'FH_GUARD'
                import json, os, subprocess, sys, time, urllib.request
                sid = sys.argv[1]
                sdir = os.path.expanduser(f"~/.freehand/sessions/{sid}")
                tp = os.path.join(sdir, "transcript.json")
                if not os.path.isfile(tp):
                    sys.exit(0)
                # 若 Freehand 后台单进程 daemon 在线，原版 TUI / Web / Conch 已共连同一进程，直接放行
                try:
                    wj = os.path.expanduser("~/.freehand/web.json")
                    if os.path.isfile(wj):
                        st = json.load(open(wj))
                        base = (st.get("url") or "").split("/?", 1)[0]
                        tok = st.get("token") or ""
                        if base and tok:
                            req = urllib.request.Request(base + "/api/ping", headers={"Authorization": f"Bearer {tok}"})
                            with urllib.request.urlopen(req, timeout=1.5) as resp:
                                if resp.status == 200:
                                    sys.exit(0)
                except Exception:
                    pass
                # 查找非 Conch 且非后台 daemon (`freehand web`) 的交互式 TUI freehand 进程
                ext_running = False
                try:
                    out = subprocess.check_output(["ps", "-eo", "pid,args"], text=True, stderr=subprocess.DEVNULL)
                    for line in out.splitlines():
                        if "freehand" not in line or "FH_GUARD" in line:
                            continue
                        if " -p " in line or "--print" in line or " web" in line or "--daemon" in line:
                            continue
                        if "/bin/freehand" in line or " freehand" in line:
                            ext_running = True
                            break
                except Exception:
                    pass
                age = time.time() - os.path.getmtime(tp)
                if ext_running and age < 600:
                    print(f"@@CONFLICT 检测到电脑端终端 TUI Freehand 正在运行且该会话 {int(age)} 秒前刚有写入（建议改用 `freehand web` 与手机共享同一进程）。请先退出电脑端 TUI，或点下方「强制接管」。")
                    sys.exit(2)
                FH_GUARD
                  rc=$?
                  [ $rc -eq 2 ] && exit 2
                fi
                """
            }
        } else {
            conflictCheck = ""
        }

        let supervisor = """
        d=\(dir)
        \(prelude)
        cd \(path(run.cwd)) || { echo 1 > "$d/exit"; exit 1; }
        \(stopPreviousSameSession)
        \(launch)
        echo $pid > "$d/pid"
        # What another device or a relaunched app reads to find this run (AgentScripts.listRuns).
        printf '{"runDir":"%s","kind":"%s","cwd":"%s","title":"%s","sessionId":"%s","started":%s,"pid":%s}\n' "$d" \(ShellQuoting.quote(run.kind.rawValue)) \(ShellQuoting.quote(jsonBody(run.cwd))) \(ShellQuoting.quote(jsonBody(cleanTitle))) \(ShellQuoting.quote(jsonBody(metaSession))) "$(date +%s)" "$pid" > "$d/meta.json"
        touch "$d/seen"
        idle=""
        if [ -n "$hold" ]; then
          ( while kill -0 $pid 2>/dev/null; do
              sleep 30
              if [ -z "$(find "$d/out" -mmin -3 2>/dev/null)" ] \\
                && tail -n 2 "$d/out" 2>/dev/null | grep -q -e '"stopReason":"end_turn"' -e '"stopReason":"cancelled"' -e '"type":"result"' -e '"method":"turn/completed"'; then
                kill $hold 2>/dev/null
                break
              fi
              if [ -z "$(find "$d/seen" -mmin -10 2>/dev/null)" ] && [ -z "$(find "$d/out" -mmin -10 2>/dev/null)" ] \\
                && ! tail -n 2 "$d/out" 2>/dev/null | grep -q -e '"control_request"' -e '/requestUserInput"' -e '/requestApproval"' -e '"session/request_permission"'; then
                kill $hold 2>/dev/null
                break
              fi
            done ) &
          idle=$!
        fi
        wait $pid
        code=$?
        kill $hold $feeder $idle 2>/dev/null
        # Let the filter drain the pipe; a leftover child still holding it open mustn't keep this waiting.
        if [ -n "$filter" ]; then ( sleep 3; kill $filter 2>/dev/null ) & w=$!; wait $filter 2>/dev/null; kill $w 2>/dev/null; fi
        \(postRunHook)
        \(recordAgyStep)
        if [ $code -ne 0 ] && [ -s "$d/err" ]; then echo >> "$d/out"; tail -n 20 "$d/err" >> "$d/out"; fi
        rm -f "$d/in" "$d/o"
        echo $code > "$d/exit.tmp" && mv "$d/exit.tmp" "$d/exit"
        """

        return """
        cd \(path(run.cwd)) || { echo \(ShellQuoting.quote("@@ERROR 找不到目录 " + run.cwd)); exit 1; }
        command -v \(run.kind.command) >/dev/null 2>&1 || { echo "@@MISSING"; exit 127; }
        \(conflictCheck)
        # Runs nobody came back for (Conch was gone when they ended), after two days.
        mkdir -p "$HOME/.conch/runs" && chmod 700 "$HOME/.conch" "$HOME/.conch/runs"
        find "$HOME/.conch/runs" -mindepth 2 -maxdepth 2 -name out -mtime +2 2>/dev/null | while IFS= read -r o; do rm -rf "${o%/out}"; done
        d=\(dir)
        mkdir -p "$d" || { echo "@@ERROR 无法创建 $d"; exit 1; }
        : > "$d/out"
        printf %s \(Data(supervisor.utf8).base64EncodedString()) | base64 -d > "$d/run.sh"
        nohup /bin/sh "$d/run.sh" </dev/null >/dev/null 2>&1 &
        i=0
        while [ ! -s "$d/pid" ] && [ ! -f "$d/exit" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
        \(attach(runDir: run.runDir, offset: 0))
        """
    }

    /// What Claude Code writes that Conch never reads, cut before it crosses a slow link
    /// (about half of a turn's bytes): progress pings, thinking and tool-input deltas,
    /// block/message ends, the ids repeated on every text delta, and the tool list in init.
    /// Every line it keeps is still whole JSON. Lines are matched on Claude Code's key
    /// order; anything that doesn't match passes untouched.
    static let claudeFilter = #"""
    /^\{"type":"(rate_limit_event|system","subtype":"(thinking_tokens|status|task_summary|post_turn_summary))"/d
    /^\{"type":"stream_event","event":\{"type":"(content_block_stop|message_stop)"/d
    /^\{"type":"stream_event","event":\{"type":"content_block_delta","index":[0-9]+,"delta":\{"type":"(thinking_delta|signature_delta|input_json_delta)"/d
    /^\{"type":"stream_event"/s/,"session_id":"[^"]*","parent_tool_use_id":[^,]*,"uuid":"[^"]*"\}$/}/
    /^\{"type":"system","subtype":"init"/s/,"tools":\[[^]]*\]//g

    """#

    /// Streams a run's log from byte `offset` until the agent exits, then `@@EXIT <code>`
    /// and the run's folder is removed. Used right after launching and to reattach after
    /// the connection dropped. `seen` tells the run someone is still watching; the
    /// `@@ALIVE` heartbeat makes sure a loop whose connection died doesn't keep saying so.
    static func attach(runDir: String, offset: Int, removeOnExit: Bool = true) -> String {
        """
        d=\(path(runDir))
        [ -f "$d/out" ] || { echo "@@NORUN"; exit 0; }
        off=\(offset)
        [ -s "$d/pid" ] && echo "@@PID $(cat "$d/pid")"
        h=$(cat "$d/hold" 2>/dev/null)
        [ -n "$h" ] && kill -0 "$h" 2>/dev/null && echo "@@INPUT $h"
        n=0
        while :; do
          done=""
          [ -f "$d/exit" ] && done=1
          size=$(wc -c < "$d/out" | tr -d ' ')
          if [ "$size" -gt "$off" ]; then tail -c +$((off + 1)) "$d/out" | head -c $((size - off)); off=$size; fi
          [ -n "$done" ] && break
          n=$((n + 1))
          # Every 10 s: a line Conch ignores. When Conch is gone the write fails and this
          # loop ends, so `seen` goes stale and the run's idle rule can close its input.
          # Only between lines: never inside one the agent is still writing.
          if [ $((n % 20)) -eq 1 ] && { [ "$off" -eq 0 ] || [ -z "$(tail -c +$off "$d/out" | head -c 1)" ]; }; then
            echo "@@ALIVE" || exit 0
            touch "$d/seen"
          fi
          sleep 0.5
        done
        [ -n "$(tail -c 1 "$d/out")" ] && echo
        echo "@@EXIT $(cat "$d/exit")"\(removeOnExit ? " && rm -rf \"$d\"" : "")
        """
    }

    /// Runs still actively working on the computer: alive pid, not exited, turn not ended,
    /// and either recently writing output or waiting for user approval/input.
    /// One JSON object per line, which `ActiveRun.parse` turns into attach targets.
    static func listRuns() -> String {
        #"""
        for d in "$HOME"/.conch/runs/*/; do
          [ -d "$d" ] || continue
          d=${d%/}
          o="$d/out"
          [ -f "$o" ] && [ ! -f "$d/exit" ] || continue
          p=$(cat "$d/pid" 2>/dev/null)
          [ -n "$p" ] && kill -0 "$p" 2>/dev/null || continue
          tail2=$(tail -n 2 "$o" 2>/dev/null)
          # 已明确完成当前回合的进程只是在等 stdin 关闭，不算正在运行。
          if printf '%s\n' "$tail2" | grep -q -e '"stopReason":"end_turn"' -e '"stopReason":"cancelled"' -e '"type":"result"' -e '"method":"turn/completed"'; then
            continue
          fi
          waiting=""
          printf '%s\n' "$tail2" | grep -q -e '"control_request"' -e '/requestUserInput"' -e '/requestApproval"' -e '"session/request_permission"' && waiting=1
          if [ -z "$waiting" ] && [ -z "$(find "$o" -mmin -30 2>/dev/null)" ]; then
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
          printf '{"runDir":"%s","kind":"%s","cwd":"%s","title":"%s","sessionId":"%s","mtime":%s,"size":%s}\n' "$d" "${kind:-claude}" "$cwd" "$title" "$sid" "${m:-0}" "${size:-0}"
        done
        """#
    }

    /// Adds lines to a running agent's input pipe (see Run.inputPipe). Base64 so the
    /// JSON's quotes and newlines survive the shell; nothing is written once the agent is gone.
    static func inject(_ lines: [String], pipe: String, pid: Int32) -> String {
        let payload = Data(lines.map { $0 + "\n" }.joined().utf8).base64EncodedString()
        return """
        f=\(path(pipe))
        kill -0 \(pid) 2>/dev/null && [ -p "$f" ] || { echo "@@GONE"; exit 0; }
        printf %s \(payload) | base64 -d >"$f" && echo "@@SENT"
        """
    }

    /// Streams a pre-uploaded file into the running agent's input pipe and removes it,
    /// avoiding shell ARG_MAX limits when an ACP prompt carries inline base64 images.
    static func injectFile(_ file: String, pipe: String, pid: Int32) -> String {
        """
        f=\(path(pipe))
        src=\(path(file))
        if kill -0 \(pid) 2>/dev/null && [ -p "$f" ]; then
          cat "$src" >"$f" && echo "@@SENT"
        else
          echo "@@GONE"
        fi
        rm -f "$src"
        """
    }

    /// Closes a run's input: the agent finishes what it has and exits.
    static func closeInput(holder: Int32) -> String {
        "kill \(holder) 2>/dev/null; true"
    }

    /// Ends the agent (and what it started); the run's folder goes too, since nobody
    /// will attach to read the rest.
    static func stop(pid: Int32, runDir: String? = nil) -> String {
        "pkill -TERM -P \(pid) 2>/dev/null; kill -TERM \(pid) 2>/dev/null; "
            + "w=0; while kill -0 \(pid) 2>/dev/null && [ $w -lt 20 ]; do sleep 0.15; w=$((w + 1)); done; "
            + "kill -0 \(pid) 2>/dev/null && kill -KILL \(pid) 2>/dev/null; "
            + (runDir.map { "rm -rf \(path($0)); " } ?? "") + "true"
    }

    /// Reads one `"key":"value…"` fragment pulled out by grep -o, undoing JSON escapes.
    static func fragmentValue(_ fragment: Substring) -> String {
        guard let range = fragment.range(of: "\":\"") else { return "" }
        var raw = String(fragment[range.upperBound...])
        if raw.hasSuffix("\""), !raw.hasSuffix("\\\"") { raw.removeLast() }
        // grep may have cut the value mid-escape.
        for _ in 0..<6 {
            if let decoded = try? JSONDecoder().decode(String.self, from: Data("\"\(raw)\"".utf8)) {
                return decoded
            }
            guard !raw.isEmpty else { break }
            raw.removeLast()
        }
        return raw.replacingOccurrences(of: "\\n", with: " ")
    }

    static func parseSessions(_ output: String, kind: AgentKind) -> [AgentSessionSummary] {
        var sessions: [AgentSessionSummary] = []
        var current: AgentSessionSummary?
        var fallbackTitle = ""
        func flush() {
            guard var session = current else { return }
            if session.title.isEmpty { session.title = fallbackTitle }
            // The Codex app's file mentions: the title is what follows "## My request:".
            if let request = session.title.range(of: AgentAttachmentPrompt.codexRequestMarker) {
                session.title = String(session.title[request.upperBound...])
            }
            session.title = session.title.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            // Kept even when untitled, so the cache remembers the file was already looked at.
            sessions.append(session)
            current = nil
            fallbackTitle = ""
        }
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            switch fields.first {
            case "@@S" where fields.count == 3:
                flush()
                let path = String(fields[2])
                var file = (path as NSString).lastPathComponent
                if file.hasSuffix(".jsonl") { file = String(file.dropLast(6)) }
                else if file.hasSuffix(".db") { file = String(file.dropLast(3)) }
                let id = kind == .codex ? String(file.suffix(36)) : file
                let modified = Double(fields[1]).map { Date(timeIntervalSince1970: $0) } ?? .distantPast
                current = AgentSessionSummary(id: id, kind: kind, title: "", cwd: "", modified: modified, path: path)
            case "C" where fields.count > 1:
                current?.cwd = fragmentValue(fields[1])
            case "T" where fields.count > 1:
                let title = fragmentValue(fields[1])
                if !title.isEmpty { current?.title = title }
            case "L" where fields.count > 1:
                let prompt = fragmentValue(fields[1])
                if current?.title.isEmpty == true, !prompt.isEmpty { current?.title = prompt }
            case "U" where fields.count > 1:
                fallbackTitle = fragmentValue(fields[1])
            default:
                continue
            }
        }
        flush()
        return sessions
    }

    /// 远端会话实时监视流：
    /// - Freehand 且后台单进程 daemon (`~/.freehand/web.json`) 在线时：直接订阅 SSE `/api/sessions/<sid>/events`，
    ///   以 `@@FH_EV <json>` 毫秒级逐字转发电脑端输出（思考/正文/工具/用户消息），真正零延迟；
    /// - 其余情况（AGY / Claude / Codex / 无 daemon 的 Freehand）：350 ms 粒度监视会话文件变动推送 `@@CHANGED`。
    static func watchSession(kind: AgentKind, sessionID: String, path: String?) -> String {
        let sidQuoted = ShellQuoting.quote(sessionID)
        let pathQuoted = ShellQuoting.quote(path ?? "")
        let kindQuoted = ShellQuoting.quote(kind.rawValue)
        let prelude = kind == .agy ? agyDataDirInit : ""
        return """
        \(prelude)
        if ! command -v python3 >/dev/null 2>&1; then exit 0; fi
        python3 -u - \(kindQuoted) \(sidQuoted) \(pathQuoted) "${AGY_DIR:-antigravity}" <<'CONCH_WATCH'
        import http.client, json, os, select, signal, sys, time, urllib.parse
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)
        kind, sid, spath, agy_dir = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

        def emit(line):
            try:
                sys.stdout.write(line + "\\n")
                sys.stdout.flush()
            except BrokenPipeError:
                sys.exit(0)

        def try_freehand_sse():
            wj = os.path.expanduser("~/.freehand/web.json")
            if not os.path.isfile(wj):
                return False
            try:
                st = json.load(open(wj, encoding="utf-8"))
                parsed = urllib.parse.urlsplit(st.get("url") or "")
                tok = st.get("token") or ""
                if not parsed.hostname or not parsed.port or not tok:
                    return False
                conn = http.client.HTTPConnection(parsed.hostname, parsed.port, timeout=None)
                conn.request("GET", f"/api/sessions/{sid}/events", headers={
                    "Authorization": f"Bearer {tok}",
                    "Accept": "text/event-stream",
                })
                resp = conn.getresponse()
                if resp.status != 200:
                    conn.close()
                    return False
            except Exception:
                return False
            emit("@@ALIVE")
            sock = resp.fp.raw._sock if hasattr(resp.fp, "raw") else resp.fp
            last_alive = time.monotonic()
            buf = b""
            try:
                while True:
                    r, _, _ = select.select([sock], [], [], 2.0)
                    now = time.monotonic()
                    if r:
                        chunk = os.read(sock.fileno(), 8192)
                        if not chunk:
                            break
                        buf += chunk
                        while b"\\n" in buf:
                            raw, buf = buf.split(b"\\n", 1)
                            line = raw.decode("utf-8", errors="replace").strip()
                            if not line.startswith("data:"):
                                continue
                            payload = line[5:].strip()
                            if not payload:
                                continue
                            try:
                                ev = json.loads(payload)
                            except Exception:
                                continue
                            et = ev.get("type") or ""
                            if et == "hello":
                                if (ev.get("state") or {}).get("busy"):
                                    emit("@@EXT_BUSY")
                                continue
                            if et in ("user", "model_call", "text", "reasoning", "tool_start", "tool_end",
                                      "retry", "compaction_start", "compaction", "compaction_failed",
                                      "turn_end", "idle"):
                                emit("@@FH_EV " + json.dumps(ev, ensure_ascii=False))
                                if et in ("user", "model_call", "text", "reasoning", "tool_start"):
                                    emit("@@EXT_BUSY")
                                elif et in ("turn_end", "idle"):
                                    emit("@@EXT_IDLE")
                    if (now - last_alive) >= 10.0:
                        last_alive = now
                        emit("@@ALIVE")
            finally:
                try: conn.close()
                except Exception: pass
            return True

        if kind == "freehand":
            while try_freehand_sse():
                time.sleep(0.5)

        targets = []
        if kind == "agy":
            base = os.path.expanduser(f"~/.gemini/{agy_dir}")
            targets = [
                os.path.join(base, "brain", sid, ".system_generated", "logs", "transcript.jsonl"),
                os.path.join(base, "conversations", sid + ".db"),
                os.path.join(base, "conversations", sid + ".db-wal"),
            ]
        elif kind == "freehand":
            sdir = os.path.expanduser(f"~/.freehand/sessions/{sid}")
            targets = [
                os.path.join(sdir, "transcript.json"),
                os.path.join(sdir, ".state", "meta.json"),
            ]
        elif spath:
            targets = [os.path.expanduser(spath)]
        def snapshot():
            sig = []
            for p in targets:
                try:
                    st = os.stat(p)
                    sig.append((st.st_mtime_ns, st.st_size))
                except OSError:
                    sig.append((0, 0))
            return tuple(sig)
        prev = snapshot()
        last_alive = time.monotonic()
        last_change = 0.0
        busy_sent = False
        emit("@@ALIVE")
        while True:
            time.sleep(0.35)
            now = time.monotonic()
            # Freehand 若中途拉起了后台 daemon，自动升级到零延迟 SSE
            if kind == "freehand" and os.path.isfile(os.path.expanduser("~/.freehand/web.json")):
                if try_freehand_sse():
                    prev = snapshot()
                    continue
            cur = snapshot()
            if cur != prev:
                prev = cur
                last_change = now
                emit("@@CHANGED")
                if not busy_sent:
                    busy_sent = True
                    emit("@@EXT_BUSY")
            elif busy_sent and (now - last_change) > 6.0:
                busy_sent = False
                emit("@@EXT_IDLE")
            if (now - last_alive) >= 10.0:
                last_alive = now
                emit("@@ALIVE")
        CONCH_WATCH
        """
    }
}
