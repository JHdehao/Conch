(() => {
  const I18N = {
    en: {
      page_title: "Conch — Your pocket command center for every coding agent",
      skip_link: "Skip to main content",
      nav_iphone: "iPhone",
      nav_capabilities: "Capabilities",
      nav_assistant: "Assistant",
      nav_companion: "Companion",
      nav_faq: "FAQ",
      nav_download: "Download",
      mobile_lang_label: "Switch to 中文",
      proof_repo: "GitHub repository",
      hero_pill: "iOS · SSH/Mosh · Tailscale · GPL 3.0",
      hero_title: "Your pocket command center<br>for every coding agent.",
      hero_sub:
        "Drive Claude Code, Codex, and ACP from iPhone with a built in AI operator that auto configures hosts, runs local Linux and phone controls, orchestrates every agent, and diagnoses phone or server faults. Pair the lightweight desktop companion only when you want a bigger screen.",
      cta_primary: "Download Conch for iOS",
      hero_proof_note: "Free and open source · GitHub repository",
      film_caption: "Conch v0.2.0 launch film · 1080p60 · 32 seconds",
      mob_eyebrow: "Primary client · iPhone and iPad",
      mob_title: "Built for one thumb, not a shrunk terminal.",
      mob_sub: "Captured from the built in offline demo mode with synthetic hosts and zero real credentials.",
      ios_chat_title: "Chat, diffs, and mid turn steer",
      ios_chat_desc: "Inspect syntax highlighted diffs, git worktrees, per turn billing usage, and steer agents mid run.",
      ios_approval_title: "Inline tool approval",
      ios_approval_desc: "Allow once, allow for the conversation, or deny with Lock Screen and Dynamic Island status updates.",
      ios_plan_title: "Plan review and questions",
      ios_plan_desc: "Review architecture plans and answer AskUserQuestion prompts away from your desk.",
      ios_agents_title: "Multi host agent inbox",
      ios_agents_desc: "Switch across claude, codex, and ACP sessions on multiple SSH and Tailscale machines instantly.",
      cap_eyebrow: "Mobile capabilities",
      cap_title: "A full engineering workstation in SwiftUI.",
      cap_sub: "Every feature below runs natively on iPhone and iPad with zero relay server and nothing installed on remote hosts.",
      cap_1_title: "Coding agents and rich previews",
      cap_1_desc:
        "Drive claude, codex, ACP, and shell with slash commands, /model, @ file completion, and mid turn steer. Preview PDF, Word, PPT, and Excel via QuickLook plus inline 3D GLB, audio, and HTML cards.",
      cap_2_title: "Lock Screen and Dynamic Island",
      cap_2_desc:
        "Live Activities track the active step and elapsed timer right on your Lock Screen and Dynamic Island. Home Screen widgets keep live host status visible at a glance.",
      cap_3_title: "Custom Mosh and userspace Tailscale",
      cap_3_desc:
        "Self written Mosh, automatic tmux, byte offset resume, half dead SSH watchdogs, and gzip history transfer. Built in userspace Tailscale leaves your system VPN slot free, paired with SSH port forwarding.",
      cap_4_title: "Terminal, VNC, and server monitor",
      cap_4_desc:
        "SwiftTerm native scrolling terminal, built in RFB/VNC remote desktop, zero install Linux /proc monitor for CPU, memory, disk, network, and top processes, plus an in app browser.",
      cap_5_title: "BYOK assistant and MCP hub",
      cap_5_desc:
        "Built in multi profile assistant supporting custom LLM keys, MCP server hub, web search and fetch, browser automation, file tools, and one tap handoff to remote coding agents.",
      cap_6_title: "Encrypted sharing and three languages",
      cap_6_desc:
        "End to end encrypted device to device sharing of server profiles and settings. Localized in Simplified Chinese, English, and Traditional Chinese, with an offline demo mode built in.",
      op_eyebrow: "Built in operator",
      op_title: "Say the parameters. Let it configure, orchestrate, and fix.",
      op_sub:
        "More than a chat tab: Conch ships an on device AI operator with automatic host setup, built in Linux and phone controls, cross host agent orchestration, and fault diagnostics guarded by command risk checks.",
      op_tab_host: "Auto host setup",
      op_tab_doctor: "Phone and server doctor",
      op_tab_control: "Local Linux and phone",
      op_tab_orch: "Orchestrate all agents",
      op_console_title: "Built in operator",
      op_console_meta: "load_tools on demand · ~70% fewer first turn tokens",
      op_you_label: "You",
      op_groups_label: "7 on demand tool groups",
      grp_ssh: "SSH and desktop",
      grp_device: "Device status",
      grp_phone: "Phone control",
      grp_documents: "Documents and files",
      grp_browser: "Built in browser",
      grp_sculta: "3D CAD",
      grp_mcp: "MCP hub",
      op_1_title: "Automatic host setup",
      op_1_desc:
        "Tell the assistant your host address, port, user, or Tailscale node. It calls add_server and configure_remote_desktop to detect TailRemote WebRTC and VNC while keeping passwords out of chat.",
      op_2_title: "Built in Linux and phone control",
      op_2_desc:
        "Includes a local Linux runtime (linux_run) and on device phone control tools to read the screen, tap, batch across apps, run Shortcuts, and inspect battery or network state.",
      op_3_title: "Orchestrate every coding agent",
      op_3_desc:
        "Coordinate claude, codex, agy, freehand, pi, and dsh across your machines with ask_coding_agent, SFTP file transfer, and explicit confirmation before risky commands.",
      op_4_title: "Diagnose phone and server faults",
      op_4_desc:
        "Checks local device state and active terminal errors first, then runs layered diagnose_connection checks across Tailscale, DNS, TCP ports, SSH handshakes, and host keys.",
      tagline_statement:
        "Leave your laptop in the bag. Approve tools on Lock Screen, inspect diffs in transit, and keep every server one tap away.",
      comp_eyebrow: "Optional desktop companion",
      comp_title: "Need a big screen? Add the lightweight companion.",
      comp_sub:
        "Conch on iPhone works completely standalone. When you want a multi host desktop view or 24/7 headless orchestration, add conch-rune on Linux, macOS, or Windows. Zero Electron, same SSH approval stream.",
      tab_hub: "Fleet hub",
      tab_chat: "Approval workspace",
      tab_room: "Agent room",
      cap_hub: "Track active and awaiting approval sessions across Linux, macOS, and edge nodes alongside your iPhone.",
      cap_chat: "Inline tool approval cards, plan confirmation, highlighted diffs, and instant cross device sync.",
      cap_room: "Multi agent discussion rooms with @mention routing, delta context delivery, and handoff.",
      how_eyebrow: "How it works",
      how_title: "Three steps starting from your phone.",
      step_1_title: "Install Conch on iPhone",
      step_1_desc:
        "Download Conch-unsigned.ipa and sideload with SideStore or AltStore using a free Apple ID, or build directly with Xcode 26.",
      step_2_title: "Connect via SSH or built in Tailscale",
      step_2_desc:
        "Add your existing host credentials or enable userspace Tailscale inside the app. Zero extra daemons or monitoring agents required on remote servers.",
      step_3_title: "Code, monitor, and approve anywhere",
      step_3_desc:
        "Run agents, terminal, VNC, and /proc server checks straight from iPhone. Add conch-rune in headless mode only when you want cross host orchestration rooms.",
      dl_eyebrow: "Download v0.2.0",
      dl_title: "Start on iPhone. Expand whenever you like.",
      dl_apple_title: "iPhone and iPad",
      dl_badge_primary: "Primary",
      dl_apple_desc:
        "Standalone SwiftUI app with SSH, Mosh, Tailscale, terminal, VNC, server monitor, and AI agent console. Also includes the native macOS arm64 bundle.",
      dl_btn_releases: "Open GitHub Releases",
      dl_desk_title: "Desktop companion",
      dl_badge_optional: "Optional",
      dl_desk_desc:
        "Lightweight Rust + Rune GPU binary for Linux, macOS, and Windows when you want a big screen inbox next to your phone.",
      dl_src_title: "Headless daemon",
      dl_src_desc:
        "Run conch-rune as a systemd user service so iPhone can launch cross host git worktree tasks and participate in agent rooms 24/7.",
      copy: "Copy",
      copied: "Copied",
      copied_sr: "Command copied to clipboard.",
      faq_eyebrow: "FAQ",
      faq_title: "Common questions before you install.",
      faq_q1: "Can I use Conch on iPhone alone without installing the desktop app?",
      faq_a1:
        "Yes. The iOS app is completely standalone with built in SSH, Mosh, userspace Tailscale, SwiftTerm terminal, VNC viewer, Linux monitor, BYOK assistant, and coding agent console. The desktop binary is strictly an optional companion.",
      faq_q2: "Do I need to install any daemon or monitoring plugin on remote servers?",
      faq_a2:
        "No. Conch connects over standard SSH, reads Linux metrics directly from /proc, and runs your existing claude, codex, ACP, or tmux tools already on PATH.",
      faq_q3: "Does the built in Tailscale node occupy my iPhone VPN slot?",
      faq_a3:
        "No. Conch runs userspace Tailscale inside the app process, leaving your system VPN slot completely free for corporate or personal profiles.",
      faq_q4: "Why is the iOS app shipped as an unsigned IPA and how do I install it?",
      faq_a4:
        "Conch is not on the App Store yet. Download Conch-unsigned.ipa from GitHub Releases and sign it locally with SideStore or AltStore using a free Apple ID, or build with Xcode 26.",
      faq_q5: "What happens when my iPhone switches between WiFi and cellular?",
      faq_a5:
        "Conch ships a custom Mosh implementation, automatic tmux attachment, half dead SSH channel watchdogs, gzip history transfer, and byte offset resume so sessions recover cleanly.",
      faq_q6: "What license does Conch use and does it send telemetry?",
      faq_a6:
        "Conch is open source under GPL 3.0. There is no telemetry, no relay server, and no external account. All screenshots come from local offline demo modes.",
      final_title: "Your whole stack,<br>always in your pocket.",
      final_sub: "Free and open source under GPL 3.0. No account, no telemetry, no relay server.",
      ft_releases: "Releases",
      ft_changelog: "Changelog",
      ft_contrib: "Contributing",
      ft_security: "Security",
      ft_conduct: "Code of Conduct",
    },
    zh: {
      page_title: "Conch — 装进口袋的 AI 编程与运维全能台",
      skip_link: "跳至主要内容",
      nav_iphone: "手机端",
      nav_capabilities: "核心功能",
      nav_assistant: "内置助手",
      nav_companion: "桌面伴侣",
      nav_faq: "常见问题",
      nav_download: "下载",
      mobile_lang_label: "Switch to English",
      proof_repo: "GitHub 仓库",
      hero_pill: "iOS · SSH/Mosh · Tailscale · GPL 3.0",
      hero_title: "装进口袋的<br>AI 编程与运维全能台。",
      hero_sub:
        "用 iPhone 直连驾驶 Claude Code、Codex 与 ACP。内置助手只需说出参数就能自动配置主机，自带本地 Linux 与手机控制，统一编排所有编程代理并排查手机与服务器故障；回到工位按需搭配轻量桌面伴侣即可。",
      cta_primary: "下载 iOS 版 Conch",
      hero_proof_note: "免费开源 · 查看 GitHub 仓库",
      film_caption: "Conch v0.2.0 发布宣传片 · 1080p60 · 32 秒",
      mob_eyebrow: "主力客户端 · iPhone 与 iPad",
      mob_title: "为单手掌控而生，而不是把终端缩小。",
      mob_sub: "全部截图取自内置离线演示模式，使用虚构主机与项目数据，不含任何真实凭证。",
      ios_chat_title: "对话、代码变更与随时插话",
      ios_chat_desc: "审阅高亮代码变更、Git 工作树面板、逐轮计费统计，运行中随时插话纠偏。",
      ios_approval_title: "内联工具审批",
      ios_approval_desc: "一键允许一次、本会话放行或拒绝，锁屏与灵动岛状态同步更新。",
      ios_plan_title: "计划确认与提问卡片",
      ios_plan_desc: "审阅架构方案并回答交互提问，离开电脑照常推进任务。",
      ios_agents_title: "多机代理收件箱",
      ios_agents_desc: "在多台 SSH 与 Tailscale 主机间瞬切 claude、codex 与 ACP 会话。",
      cap_eyebrow: "手机端硬核能力",
      cap_title: "装在 SwiftUI 里的完整工程工作站。",
      cap_sub: "以下全部功能原生运行在 iPhone 与 iPad 上，零中继服务器，远端主机什么都不用装。",
      cap_1_title: "编程代理与富媒体预览",
      cap_1_desc:
        "驱动 claude、codex、ACP 与终端，支持斜杠命令、/model、@ 文件补全与随时插话；内置 PDF、Word、PPT、Excel（系统预览）以及 3D GLB、音频和 HTML 内联卡片。",
      cap_2_title: "锁屏与灵动岛实时活动",
      cap_2_desc:
        "实时活动在锁屏与灵动岛动态展示当前执行步骤与耗时，主屏幕小组件随时盯住每台服务器的状态。",
      cap_3_title: "自研 Mosh 与用户态 Tailscale",
      cap_3_desc:
        "自研 Mosh、自动 tmux、断线字节偏移续读、半死 SSH 看门狗与历史 gzip 传输；内置用户态 Tailscale 不占系统 VPN 槽位，自带 SSH 端口转发隧道。",
      cap_4_title: "原生终端、VNC 与服务器监控",
      cap_4_desc:
        "SwiftTerm 原生滚动终端、内置 RFB/VNC 远程桌面、无需远端安装的 /proc 实时 Linux 监控（处理器、内存、磁盘、网络与高负载进程）以及应用内浏览器。",
      cap_5_title: "自带密钥 AI 助手与 MCP 中心",
      cap_5_desc:
        "内置多配置自带密钥的 AI 助手、MCP 服务中心、网页搜索与抓取、浏览器自动化、文件工具，以及一键交接给远端编程代理。",
      cap_6_title: "端到端加密分享与三语本地化",
      cap_6_desc:
        "设备间端到端加密同步服务器与配置；原生支持简体中文、英文与繁体中文，并内置离线演示模式随时体验。",
      op_eyebrow: "内置超级助手",
      op_title: "说出参数就行。配置、编排与排障，交给内置助手。",
      op_sub:
        "不只是聊天窗口：Conch 内置随身运维总控，支持对话自动配置主机、本地 Linux 与手机控制、跨机代理统一编排，以及带命令风控守护的故障排查。",
      op_tab_host: "一句话配主机",
      op_tab_doctor: "手机与服务器排障",
      op_tab_control: "本地 Linux 与手机控制",
      op_tab_orch: "编排所有编程代理",
      op_console_title: "内置助手控制台",
      op_console_meta: "load_tools 按需加载 · 省约 70% 上下文",
      op_you_label: "你",
      op_groups_label: "7 大按需工具组",
      grp_ssh: "SSH 与远程桌面",
      grp_device: "本机状态",
      grp_phone: "手机跨 App 操控",
      grp_documents: "文档与互传",
      grp_browser: "内置浏览器",
      grp_sculta: "3D CAD 建模",
      grp_mcp: "MCP 扩展中心",
      op_1_title: "说出参数自动配主机",
      op_1_desc:
        "直接告诉助手主机地址、端口、用户或 Tailscale 节点，自动调用 add_server 与 configure_remote_desktop 探测 TailRemote WebRTC 和备用 VNC，密码绝不经聊天泄露。",
      op_2_title: "自带本地 Linux 与手机操控",
      op_2_desc:
        "内置轻量 Linux 运行环境（linux_run），并支持读屏、点击、批量跨 App 操控这台 iPhone、运行快捷指令与读取电量及网络状态。",
      op_3_title: "统一编排所有编程代理",
      op_3_desc:
        "通过 ask_coding_agent 统筹调度多台机器上的 claude、codex、agy、freehand、pi、dsh，配合 SFTP 文件互传与危险命令风控授权。",
      op_4_title: "逐层排查手机与服务器故障",
      op_4_desc:
        "先查本机状态与当前终端报错，再执行 diagnose_connection 逐层诊断 Tailscale、DNS、TCP 端口、SSH 握手与主机指纹，能修的直接修好。",
      tagline_statement:
        "把电脑留在包里。锁屏直接放行工具调用，通勤路上审阅代码变更，让每台服务器触手可及。",
      comp_eyebrow: "可选桌面伴侣",
      comp_title: "回到工位？按需搭配轻量桌面伴侣。",
      comp_sub:
        "iPhone 版完全独立可用。当你需要大屏多机总览或 24/7 后台跨机编排时，可搭配零 Electron 的 Rust + Rune 伴侣 conch-rune（Linux、macOS、Windows），与手机共享同一套 SSH 审批流。",
      tab_hub: "多机总览",
      tab_chat: "审批工作区",
      tab_room: "讨论室",
      cap_hub: "配合手机，在桌面大屏实时追踪 Linux、macOS 与边缘节点上的运行中与待审批任务。",
      cap_chat: "内联工具审批卡片、计划确认、高亮代码变更审阅以及与手机端的瞬时同步。",
      cap_room: "支持 @ 提及路由、增量上下文投递与可执行交接的多代理讨论室。",
      how_eyebrow: "工作原理",
      how_title: "三步从你的手机开始。",
      step_1_title: "在 iPhone 安装 Conch",
      step_1_desc:
        "下载 Conch-unsigned.ipa 并用免费 Apple ID 通过 SideStore 或 AltStore 自签安装，或使用 Xcode 26 源码编译。",
      step_2_title: "直连 SSH 或启用内置 Tailscale",
      step_2_desc:
        "填入现有主机信息，或直接在应用内启用用户态 Tailscale 组网。远端服务器无需安装任何额外守护进程或监控插件。",
      step_3_title: "随时随地编程、监控与审批",
      step_3_desc:
        "手机直接搞定编程代理、终端、VNC 与 /proc 监控；仅在需要跨机编排讨论室时，再加配 conch-rune 无头模式。",
      dl_eyebrow: "下载 v0.2.0",
      dl_title: "从 iPhone 出发，按需扩展到大屏。",
      dl_apple_title: "iPhone 与 iPad",
      dl_badge_primary: "主力端",
      dl_apple_desc:
        "完全独立的 SwiftUI 客户端，内置 SSH、Mosh、Tailscale、终端、VNC、服务器监控与 AI 代理控制台，同时提供原生 macOS arm64 包。",
      dl_btn_releases: "打开 GitHub 发布页",
      dl_desk_title: "桌面伴侣",
      dl_badge_optional: "可选",
      dl_desk_desc:
        "轻量 Rust + Rune 原生 GPU 单文件（Linux、macOS、Windows），仅在你想给手机配个大屏副手时下载。",
      dl_src_title: "无头守护进程",
      dl_src_desc:
        "以 systemd 用户服务常驻运行，让 iPhone 随时发起跨机 git worktree 编排并参与多代理讨论室。",
      copy: "复制",
      copied: "已复制",
      copied_sr: "命令已复制到剪贴板。",
      faq_eyebrow: "常见问题",
      faq_title: "安装前最关心的六个问题。",
      faq_q1: "可以只用 iPhone 版、完全不装电脑端吗？",
      faq_a1:
        "完全可以。iOS 版独立内置 SSH、Mosh、用户态 Tailscale、SwiftTerm 终端、VNC 远程桌面、Linux 监控、自带密钥助手与 AI 代理控制台，电脑端纯属可选伴侣。",
      faq_q2: "远端服务器需要安装守护进程或监控插件吗？",
      faq_a2:
        "不需要。Conch 只走标准 SSH，直接读取 /proc 展示 Linux 实时指标，并驱动远端 PATH 中已有的 claude、codex、ACP 与 tmux。",
      faq_q3: "内置 Tailscale 会占用手机现有的 VPN 槽位吗？",
      faq_a3:
        "不会。Conch 在应用进程内运行用户态 Tailscale，完全不占用 iOS 系统 VPN 槽位，不影响你原有的公司或个人 VPN。",
      faq_q4: "为什么 iOS 版是无签名 IPA，怎么安装？",
      faq_a4:
        "Conch 尚未上架 App Store。从 GitHub Releases 下载 Conch-unsigned.ipa 后，可用免费 Apple ID 通过 SideStore 或 AltStore 本地自签安装，或用 Xcode 26 编译。",
      faq_q5: "手机在 WiFi 与蜂窝网络间切换会丢会话吗？",
      faq_a5:
        "Conch 内置自研 Mosh、自动 tmux 挂载、半死 SSH 通道看门狗、历史 gzip 传输与字节偏移断点续读，断网重连平滑接回。",
      faq_q6: "采用什么开源协议，会收集遥测数据吗？",
      faq_a6:
        "Conch 采用 GPL 3.0 协议开源，无遥测、无中继服务器、无外部账号。所有演示截图均来自本地离线演示模式。",
      final_title: "你的整套工程环境，<br>随时装在口袋里。",
      final_sub: "GPL 3.0 免费开源。无需账号，无遥测，无中继服务器。",
      ft_releases: "版本发布",
      ft_changelog: "更新日志",
      ft_contrib: "参与贡献",
      ft_security: "安全策略",
      ft_conduct: "行为准则",
    },
  };

  const DESKTOP_SHOTS = {
    en: {
      hub: "screenshots/desktop-hub.png",
      chat: "screenshots/desktop-chat.png",
      room: "screenshots/desktop-room.png",
    },
    zh: {
      hub: "screenshots/desktop-zh-hub.png",
      chat: "screenshots/desktop-chat.png",
      room: "screenshots/desktop-zh-room.png",
    },
  };

  const IOS_PREFIX = {
    en: "screenshots/en-",
    zh: "screenshots/zh-Hans-",
  };

  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  let currentLang = resolveInitialLang();
  let currentTab = "hub";
  let taglineUnits = [];

  function resolveInitialLang() {
    const param = new URLSearchParams(window.location.search).get("lang");
    if (param === "en" || param === "zh") return param;
    const saved = localStorage.getItem("conch_lang");
    if (saved === "en" || saved === "zh") return saved;
    return (navigator.language || "").toLowerCase().startsWith("zh") ? "zh" : "en";
  }

  function renderTagline(lang) {
    const el = document.getElementById("tagline-reveal");
    if (!el) return;
    const text = I18N[lang].tagline_statement;
    el.innerHTML = "";
    taglineUnits = [];

    const chunks = lang === "zh"
      ? Array.from(text.matchAll(/.{1,2}/g)).map((m) => m[0])
      : text.split(/\s+/);

    chunks.forEach((chunk, idx) => {
      const span = document.createElement("span");
      span.className = reducedMotion ? "tagline-word lit" : "tagline-word";
      span.textContent = chunk;
      el.appendChild(span);
      if (lang === "en" && idx < chunks.length - 1) {
        el.appendChild(document.createTextNode(" "));
      }
      taglineUnits.push(span);
    });

    updateTaglineProgress();
  }

  function updateTaglineProgress() {
    if (!taglineUnits.length || reducedMotion) return;
    const section = document.getElementById("tagline");
    if (!section) return;
    const rect = section.getBoundingClientRect();
    const vh = window.innerHeight || 900;
    const start = vh * 0.82;
    const end = vh * 0.28 - rect.height * 0.35;
    const raw = (start - rect.top) / (start - end);
    const progress = Math.max(0, Math.min(1, raw));
    const litCount = Math.round(progress * taglineUnits.length);

    taglineUnits.forEach((span, idx) => {
      span.classList.toggle("lit", idx < litCount);
    });
  }

  let rafPending = false;
  function onScroll() {
    if (rafPending) return;
    rafPending = true;
    requestAnimationFrame(() => {
      updateTaglineProgress();
      rafPending = false;
    });
  }
  window.addEventListener("scroll", onScroll, { passive: true });
  window.addEventListener("resize", onScroll, { passive: true });

  const OP_SCENARIOS = {
    en: {
      host: {
        prompt: '"Add 100.64.0.8 port 22 user dev and configure remote desktop too."',
        groups: ["ssh"],
        steps: [
          {
            tool: "add_server",
            desc: "Saved host parameters (100.64.0.8 · port 22 · user dev). Passwords stay out of chat and prompt securely in Keychain on connect.",
            status: "Saved",
          },
          {
            tool: "configure_remote_desktop (action=detect)",
            desc: "Probed TailRemote WebRTC and fallback VNC over SSH without creating a duplicate VNC card.",
            status: "Detected",
          },
          {
            tool: "connect",
            desc: "Opened terminal tab and confirmed live SSH session.",
            status: "Connected",
          },
        ],
      },
      doctor: {
        prompt: '"dev-linux stopped connecting. Check whether it is my phone or the server."',
        groups: ["ssh", "device"],
        steps: [
          {
            tool: "get_app_state + device_status",
            desc: "Checked iPhone network, battery, built in Tailscale state, and recent terminal errors.",
            status: "Checked",
          },
          {
            tool: "diagnose_connection",
            desc: "Layered probe: Tailscale → DNS → TCP port → SSH banner → host key → login.",
            status: "Located",
          },
          {
            tool: "update_server / run_remote_command",
            desc: "Repaired mismatched port or stale host fingerprint directly after confirmation.",
            status: "Fixed",
          },
        ],
      },
      control: {
        prompt: '"Run the check script in local Linux, then open the target app on my iPhone."',
        groups: ["phone", "device"],
        steps: [
          {
            tool: "linux_run",
            desc: "Executed verification script inside Conch's built in local Linux environment.",
            status: "Passed",
          },
          {
            tool: "phone_launch + phone_observe",
            desc: "Launched the target app by name and inspected on screen controls.",
            status: "Observed",
          },
          {
            tool: "phone_batch",
            desc: "Completed tap, input, and scroll sequence; risky actions always ask for approval first.",
            status: "Completed",
          },
        ],
      },
      orchestrate: {
        prompt: '"Send this log to gpu-worker and have Claude Code and Codex fix the failing tests."',
        groups: ["ssh", "documents"],
        steps: [
          {
            tool: "transfer_file",
            desc: "Uploaded local log file over SFTP to the remote project workspace.",
            status: "Uploaded",
          },
          {
            tool: "ask_coding_agent",
            desc: "Dispatched claude, codex, agy, freehand, pi, or dsh sessions on the remote host.",
            status: "Running",
          },
          {
            tool: "read_terminal",
            desc: "Monitored test output while CommandRisk guards pause destructive commands for consent.",
            status: "Verified",
          },
        ],
      },
    },
    zh: {
      host: {
        prompt: "“帮我加上 100.64.0.8，端口 22，用户 dev，顺便把远程桌面也配好。”",
        groups: ["ssh"],
        steps: [
          {
            tool: "add_server",
            desc: "自动写入主机地址、端口与用户名；密码绝不经聊天索取，连接时弹出安全框并存入钥匙串。",
            status: "已保存",
          },
          {
            tool: "configure_remote_desktop (action=detect)",
            desc: "经 SSH 自动探测远端 TailRemote WebRTC 与备用 VNC 地址，不重复建卡。",
            status: "已探测",
          },
          {
            tool: "connect",
            desc: "拉起终端标签页并验证 SSH 会话连通。",
            status: "已连通",
          },
        ],
      },
      doctor: {
        prompt: "“dev-linux 突然连不上了，帮我查下是手机网络还是服务器问题。”",
        groups: ["ssh", "device"],
        steps: [
          {
            tool: "get_app_state + device_status",
            desc: "读取本机电量、网络、内置 Tailscale 运行状态及终端最近报错。",
            status: "已巡检",
          },
          {
            tool: "diagnose_connection",
            desc: "逐层诊断：Tailscale → DNS → TCP 端口 → SSH 握手 → 主机指纹 → 登录验证。",
            status: "已定位",
          },
          {
            tool: "update_server / run_remote_command",
            desc: "自动修正错误端口、用户名或旧指纹，并在授权后执行修复命令。",
            status: "已修复",
          },
        ],
      },
      control: {
        prompt: "“先在本地 Linux 跑一下校验脚本，再打开手机里的目标 App 截图给我看。”",
        groups: ["phone", "device"],
        steps: [
          {
            tool: "linux_run",
            desc: "在内置轻量 Linux 运行环境中直接执行校验脚本并取回输出。",
            status: "已通过",
          },
          {
            tool: "phone_launch + phone_observe",
            desc: "按名称启动本机目标 App 并读屏识别控件编号与布局。",
            status: "已读屏",
          },
          {
            tool: "phone_batch",
            desc: "连续执行点击、输入与翻页；发送、删除、授权等敏感操作必先征得确认。",
            status: "已完成",
          },
        ],
      },
      orchestrate: {
        prompt: "“把这份日志传到 gpu-worker，让 Claude Code 和 Codex 一起排查并修复测试。”",
        groups: ["ssh", "documents"],
        steps: [
          {
            tool: "transfer_file",
            desc: "经 SFTP 将本机日志文件安全传输至远端项目目录。",
            status: "已上传",
          },
          {
            tool: "ask_coding_agent",
            desc: "统一调度远端 claude、codex、agy、freehand、pi 与 dsh 编程代理。",
            status: "执行中",
          },
          {
            tool: "read_terminal",
            desc: "实时读取测试输出，高危命令自动由风控守卫拦截等待确认。",
            status: "已验证",
          },
        ],
      },
    },
  };

  let currentOpTab = "host";

  function renderOperatorScenario() {
    const promptEl = document.getElementById("op-prompt-text");
    const stepsEl = document.getElementById("op-steps");
    if (!promptEl || !stepsEl) return;
    const data = OP_SCENARIOS[currentLang][currentOpTab];
    promptEl.textContent = data.prompt;
    stepsEl.innerHTML = "";

    data.steps.forEach((step) => {
      const row = document.createElement("div");
      row.className = "op-step";
      row.innerHTML = `
        <span class="op-check" aria-hidden="true">
          <svg width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"><path d="M20 6 9 17l-5-5"/></svg>
        </span>
        <div class="op-step-body">
          <div class="op-step-tool"></div>
          <div class="op-step-desc"></div>
        </div>
        <span class="op-step-status"></span>
      `;
      row.querySelector(".op-step-tool").textContent = step.tool;
      row.querySelector(".op-step-desc").textContent = step.desc;
      row.querySelector(".op-step-status").textContent = step.status;
      stepsEl.appendChild(row);
    });

    document.querySelectorAll(".op-group-pill").forEach((pill) => {
      const g = pill.getAttribute("data-group");
      pill.classList.toggle("active", data.groups.includes(g));
    });
  }

  document.querySelectorAll(".op-tab").forEach((btn) => {
    btn.addEventListener("click", () => {
      const tab = btn.getAttribute("data-op-tab");
      if (!tab) return;
      currentOpTab = tab;
      document.querySelectorAll(".op-tab").forEach((b) => {
        const active = b === btn;
        b.classList.toggle("active", active);
        b.setAttribute("aria-selected", String(active));
      });
      renderOperatorScenario();
    });
  });

  function updateDesktopPreview() {
    const img = document.getElementById("desktop-preview");
    const cap = document.getElementById("desktop-caption");
    const dict = I18N[currentLang];
    if (img) {
      img.src = DESKTOP_SHOTS[currentLang][currentTab];
      img.alt = `Conch desktop companion ${dict[`tab_${currentTab}`]}`;
    }
    if (cap) {
      cap.textContent = dict[`cap_${currentTab}`];
    }
  }

  function applyLang(lang) {
    currentLang = lang;
    localStorage.setItem("conch_lang", lang);
    document.documentElement.lang = lang === "zh" ? "zh-Hans" : "en";

    const dict = I18N[lang];
    document.title = dict.page_title;

    document.querySelectorAll("[data-i18n]").forEach((el) => {
      const key = el.getAttribute("data-i18n");
      if (dict[key] !== undefined) el.textContent = dict[key];
    });

    document.querySelectorAll("[data-i18n-html]").forEach((el) => {
      const key = el.getAttribute("data-i18n-html");
      if (dict[key] !== undefined) el.innerHTML = dict[key];
    });

    document.querySelectorAll("[data-lang-opt]").forEach((el) => {
      el.classList.toggle("active", el.getAttribute("data-lang-opt") === lang);
    });

    document.querySelectorAll("img[data-ios]").forEach((img) => {
      const name = img.getAttribute("data-ios");
      img.src = `${IOS_PREFIX[lang]}${name}.png`;
    });

    updateDesktopPreview();
    renderOperatorScenario();
    renderTagline(lang);
  }

  const langToggle = document.getElementById("lang-toggle");
  if (langToggle) {
    langToggle.addEventListener("click", () => {
      applyLang(currentLang === "en" ? "zh" : "en");
    });
  }

  const mobileLangToggle = document.getElementById("mobile-lang-toggle");
  if (mobileLangToggle) {
    mobileLangToggle.addEventListener("click", () => {
      applyLang(currentLang === "en" ? "zh" : "en");
      closeMenu();
    });
  }

  const menuBtn = document.getElementById("menu-toggle");
  const drawer = document.getElementById("mobile-drawer");

  function openMenu() {
    if (!drawer || !menuBtn) return;
    drawer.hidden = false;
    drawer.setAttribute("aria-hidden", "false");
    menuBtn.setAttribute("aria-expanded", "true");
    menuBtn.setAttribute("aria-label", "Close menu");
    document.body.style.overflow = "hidden";
    requestAnimationFrame(() => drawer.classList.add("open"));
  }

  function closeMenu() {
    if (!drawer || !menuBtn) return;
    drawer.classList.remove("open");
    drawer.setAttribute("aria-hidden", "true");
    menuBtn.setAttribute("aria-expanded", "false");
    menuBtn.setAttribute("aria-label", "Open menu");
    document.body.style.overflow = "";
    setTimeout(() => {
      if (!drawer.classList.contains("open")) drawer.hidden = true;
    }, reducedMotion ? 0 : 480);
  }

  if (menuBtn && drawer) {
    menuBtn.addEventListener("click", () => {
      const expanded = menuBtn.getAttribute("aria-expanded") === "true";
      expanded ? closeMenu() : openMenu();
    });
    drawer.querySelectorAll("a").forEach((link) => {
      link.addEventListener("click", closeMenu);
    });
    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape" && menuBtn.getAttribute("aria-expanded") === "true") {
        closeMenu();
        menuBtn.focus();
      }
    });
  }

  document.querySelectorAll(".tab-btn").forEach((btn) => {
    btn.addEventListener("click", () => {
      const tab = btn.getAttribute("data-tab");
      if (!tab) return;
      currentTab = tab;
      document.querySelectorAll(".tab-btn").forEach((b) => {
        const active = b === btn;
        b.classList.toggle("active", active);
        b.setAttribute("aria-selected", String(active));
      });
      updateDesktopPreview();
    });
  });

  const copyStatus = document.getElementById("copy-status");
  document.querySelectorAll(".copy-btn").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const text = btn.getAttribute("data-copy") || "";
      try {
        await navigator.clipboard.writeText(text);
      } catch {
        const ta = document.createElement("textarea");
        ta.value = text;
        ta.style.position = "fixed";
        ta.style.opacity = "0";
        document.body.appendChild(ta);
        ta.select();
        document.execCommand("copy");
        document.body.removeChild(ta);
      }
      const dict = I18N[currentLang];
      btn.textContent = dict.copied;
      btn.classList.add("copied");
      if (copyStatus) copyStatus.textContent = dict.copied_sr;
      setTimeout(() => {
        btn.textContent = I18N[currentLang].copy;
        btn.classList.remove("copied");
      }, 1600);
    });
  });

  const reveals = document.querySelectorAll(".reveal");
  if (reducedMotion || !("IntersectionObserver" in window)) {
    reveals.forEach((el) => el.classList.add("in-view"));
  } else {
    const revObs = new IntersectionObserver(
      (entries, obs) => {
        entries.forEach((entry) => {
          if (entry.isIntersecting) {
            entry.target.classList.add("in-view");
            obs.unobserve(entry.target);
          }
        });
      },
      { threshold: 0.1 }
    );
    reveals.forEach((el) => revObs.observe(el));
  }

  const navLinks = Array.from(document.querySelectorAll(".nav-links a[data-nav]"));
  const sections = navLinks
    .map((a) => document.getElementById(a.getAttribute("data-nav")))
    .filter(Boolean);

  if ("IntersectionObserver" in window && sections.length) {
    const spy = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (!entry.isIntersecting) return;
          const id = entry.target.id;
          navLinks.forEach((a) => {
            if (a.getAttribute("data-nav") === id) {
              a.setAttribute("aria-current", "true");
            } else {
              a.removeAttribute("aria-current");
            }
          });
        });
      },
      { rootMargin: "-40% 0px -50% 0px" }
    );
    sections.forEach((sec) => spy.observe(sec));
  }

  applyLang(currentLang);
})();
