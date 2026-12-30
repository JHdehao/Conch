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
      op_1_title: "Automatic host setup",
      op_1_desc:
        "Tell the assistant your host address, port, user, key, or Tailscale node. It creates the profile and verifies connectivity so you skip repetitive forms.",
      op_2_title: "Built in Linux and phone control",
      op_2_desc:
        "Includes a local Linux runtime and on device phone control tools. The assistant executes scripts locally, inspects the screen, and drives actions directly.",
      op_3_title: "Orchestrate every coding agent",
      op_3_desc:
        "Coordinate claude, codex, and ACP agents across all your machines from one prompt, protected by command risk guards and explicit approval prompts.",
      op_4_title: "Diagnose phone and server faults",
      op_4_desc:
        "Built in connection and system doctors isolate phone network issues, Tailscale routes, SSH handshakes, disk pressure, or stuck processes and propose fixes.",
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
      op_1_title: "一句话自动配置主机",
      op_1_desc:
        "告诉助手主机地址、端口、用户、密钥或 Tailscale 节点，自动创建连接配置并完成连通测试，告别繁琐表单填写。",
      op_2_title: "自带本地 Linux 与手机控制",
      op_2_desc:
        "内置轻量 Linux 运行环境与手机控制工具，助手可在手机本地直接执行脚本、查看屏幕并联动完成操作。",
      op_3_title: "统一编排所有编程代理",
      op_3_desc:
        "由内置助手统筹调度多台机器上的 claude、codex 与 ACP 代理，自带危险命令风控与授权确认，安全可控。",
      op_4_title: "排查手机与服务器故障",
      op_4_desc:
        "内置连接与系统诊断工具，自动定位手机网络、Tailscale 路由、SSH 握手、磁盘占用与异常进程，并给出修复动作。",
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
