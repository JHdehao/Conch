(() => {
  const I18N = {
    en: {
      page_title: "Conch — Cross-Platform SSH/Mosh Coding-Agent Workspace",
      nav_film: "Film",
      nav_showcase: "Showcase",
      nav_arch: "Architecture",
      nav_download: "Download",
      hero_pill: "Plain SSH · No Relay · GPL-3.0",
      hero_title: 'Drive coding agents everywhere.<br><span class="muted">Zero relay. Native speed.</span>',
      hero_sub:
        "A cross-platform workspace and SSH/Mosh client for Claude Code, Codex, and multi-host agents across iPhone, macOS, Linux, and Windows — straight over your own SSH connection, with nothing to install on remote servers.",
      cta_download: "Download v0.2.0",
      cta_github: "View on GitHub",
      spec_zero_electron: "Rust + Rune · Zero Electron",
      film_caption: "Conch v0.2.0 — Launch Film (1080p60 · 32s)",
      feat_eyebrow: "CORE CAPABILITIES",
      feat_title: "Built for developers who live in SSH.",
      b1_title: "Plain SSH & Zero Relay",
      b1_desc:
        "Your sessions never touch a third-party broker or vendor cloud. Conch drives local and remote CLIs (claude, codex, ACP/Agy) directly over SSH with optional userspace Tailscale that leaves your system VPN slot free.",
      b1_chip: "No account required",
      b2_title: "Cross-Device Approval Sync",
      b2_desc:
        "Approve a tool call or plan on your iPhone Lock Screen or Dynamic Island, and the desktop card clears automatically — and vice versa, over byte-offset FIFO streams.",
      b3_title: "Commander & Multi-Agent Rooms",
      b3_desc:
        "Dispatch isolated git-worktree workers across hosts, steer @mention discussion rooms, and run 24×7 with conch-rune --headless controllable from iPhone.",
      b4_title: "Native GPU UI & Zero Electron",
      b4_desc:
        "Desktop is compiled with Rust + Rune to a crisp native GPU binary for Linux, macOS, and Windows — featuring a zero-hue graphite theme, live typography scaling, Ctrl+K search, and EN/中文 switching. Mobile is pure SwiftUI with SwiftTerm, RFB/VNC, and self-written Mosh.",
      show_eyebrow: "LIVE INTERFACE",
      show_title: "One protocol across desktop and pocket.",
      show_sub:
        "Captured from the built-in offline demo modes (conch-rune --demo and -ConchDemo YES) with synthetic hosts and zero real credentials.",
      tab_hub: "Fleet Hub",
      tab_chat: "Approval Workspace",
      tab_room: "Multi-Agent Room",
      cap_hub:
        "Unified multi-host inbox tracking active, awaiting-approval, and recent agent runs across Linux, macOS, and edge nodes.",
      cap_chat:
        "Inline tool approval cards, plan review, syntax-highlighted diffs, and one-tap cross-device synchronization.",
      cap_room:
        "Structured multi-agent discussions with @mention routing, delta context delivery, and actionable handoff.",
      mobile_title: "Native iOS Client",
      mobile_sub:
        "Review diffs, approve tool calls, confirm plans, and jump between hosts from anywhere.",
      ios_chat: "Chat & Diff",
      ios_approval: "Tool Approval",
      ios_plan: "Plan Review",
      ios_agents: "Agents & Hosts",
      arch_eyebrow: "ARCHITECTURE",
      arch_title: "Direct end-to-end. Nothing in the middle.",
      arch_n1_tag: "MOBILE",
      arch_n1_title: "iPhone / iPad",
      arch_n1_desc: "SwiftUI · Live Activities · Mosh · VNC",
      arch_n2_tag: "DESKTOP / DAEMON",
      arch_n2_title: "conch-rune",
      arch_n2_desc: "GUI or --headless · ~/.ssh/config · Rooms",
      arch_n3_tag: "REMOTE HOSTS",
      arch_n3_title: "Your Servers",
      arch_n3_desc: "claude · codex · ACP · tmux (0 extra install)",
      dl_eyebrow: "GET CONCH v0.2.0",
      dl_title: "Download or build in minutes.",
      dl_apple_badge: "Native SwiftUI",
      dl_apple_desc:
        "Download the unsigned IPA for SideStore / AltStore (free Apple ID supported) or the native macOS arm64 app bundle from GitHub Releases.",
      dl_open_releases: "Open GitHub Releases",
      dl_desk_title: "Desktop (5 Targets)",
      dl_desk_desc:
        "Single GPU-accelerated native binary with zero Electron overhead. Try the offline demo immediately with no SSH setup.",
      dl_build_title: "Build & Headless",
      dl_build_desc:
        "Compile from source with Rust 1.85+ or run headless as a systemd --user service so iPhone can control orchestrations anytime.",
      copy: "Copy",
      copied: "Copied!",
      ft_releases: "Releases",
      ft_issues: "Issues",
    },
    zh: {
      page_title: "Conch — 跨平台 SSH/Mosh AI 编程代理工作台",
      nav_film: "宣传片",
      nav_showcase: "界面展厅",
      nav_arch: "架构",
      nav_download: "下载",
      hero_pill: "直连 SSH · 零中继 · GPL-3.0",
      hero_title: '随时随地驾驶多机编程代理。<br><span class="muted">零中继，原生 GPU 速度。</span>',
      hero_sub:
        "面向 Claude Code、Codex 与多机 AI 编程代理的跨端工作台与原生 SSH/Mosh 客户端，覆盖 iPhone、macOS、Linux 与 Windows——端到端直连你的 SSH，远端服务器零安装。",
      cta_download: "下载 v0.2.0",
      cta_github: "查看 GitHub",
      spec_zero_electron: "Rust + Rune · 零 Electron",
      film_caption: "Conch v0.2.0 — 官方发布宣传片（1080p60 · 32s）",
      feat_eyebrow: "核心能力",
      feat_title: "为重度 SSH 开发者而生。",
      b1_title: "直连 SSH，零第三方中继",
      b1_desc:
        "会话从不经过任何第三方中继或厂商云端。Conch 通过标准 SSH 直接驱动本机与远端 CLI（claude、codex、ACP/Agy），内置用户态 Tailscale 节点，不占用系统 VPN 位。",
      b1_chip: "无需官方账号",
      b2_title: "跨端实时审批同步",
      b2_desc:
        "在 iPhone 锁屏或灵动岛点下批准，桌面端审批卡片自动消退——反向同样成立，基于字节偏移 FIFO 流保持协议级一致。",
      b3_title: "Commander 编排与多 Agent 讨论室",
      b3_desc:
        "跨主机派发隔离 Git Worktree 工作节点，组织 @mention 多 Agent 讨论室，支持 24×7 后台 conch-rune --headless 模式由手机随时接管。",
      b4_title: "原生 GPU 界面与零 Electron",
      b4_desc:
        "桌面端以 Rust + Rune 编译为单文件原生 GPU 程序，覆盖 Linux、macOS 与 Windows——零色相石墨主题、实时字号缩放、Ctrl+K 检索与 EN/中文 一键切换。移动端采用纯 SwiftUI、SwiftTerm、RFB/VNC 与自研 Mosh。",
      show_eyebrow: "实机界面",
      show_title: "桌面与口袋共用同一套协议。",
      show_sub:
        "全部截图取自内置离线演示模式（conch-rune --demo 与 -ConchDemo YES），使用虚构主机与项目数据，不含任何真实凭证。",
      tab_hub: "多机总览",
      tab_chat: "审批工作区",
      tab_room: "多 Agent 讨论室",
      cap_hub: "统一多机收件箱，实时追踪 Linux、macOS 与边缘节点上的运行中、待审批与近期任务。",
      cap_chat: "内联工具审批卡片、计划确认、高亮 Diff 审阅以及一键跨端同步消退。",
      cap_room: "支持 @mention 路由、增量上下文投递与可执行交接的多 Agent 讨论室。",
      mobile_title: "原生 iOS 客户端",
      mobile_sub: "随时随地审阅 Diff、审批工具调用、确认计划并在多台主机间自由切换。",
      ios_chat: "对话与 Diff",
      ios_approval: "工具审批",
      ios_plan: "计划确认",
      ios_agents: "代理与主机",
      arch_eyebrow: "系统架构",
      arch_title: "端到端直连，中间什么都没有。",
      arch_n1_tag: "移动端",
      arch_n1_title: "iPhone / iPad",
      arch_n1_desc: "SwiftUI · 灵动岛 · Mosh · VNC",
      arch_n2_tag: "桌面端 / 守护进程",
      arch_n2_title: "conch-rune",
      arch_n2_desc: "GUI 或 --headless · ~/.ssh/config · 讨论室",
      arch_n3_tag: "远端主机",
      arch_n3_title: "你的服务器",
      arch_n3_desc: "claude · codex · ACP · tmux（零额外安装）",
      dl_eyebrow: "获取 CONCH v0.2.0",
      dl_title: "几分钟内下载或自行编译。",
      dl_apple_badge: "原生 SwiftUI",
      dl_apple_desc:
        "前往 GitHub Releases 下载无签名 IPA（支持 SideStore / AltStore 免费 Apple ID 自签）或原生 macOS arm64 应用包。",
      dl_open_releases: "前往 GitHub Releases",
      dl_desk_title: "桌面端（5 个目标平台）",
      dl_desk_desc: "零 Electron 开销的原生 GPU 单文件二进制，无需配置 SSH 即可先体验离线演示模式。",
      dl_build_title: "源码编译与无头服务",
      dl_build_desc: "使用 Rust 1.85+ 源码编译，或以 systemd --user 守护运行，让手机随时远程操控多机编排。",
      copy: "复制",
      copied: "已复制",
      ft_releases: "版本发布",
      ft_issues: "问题反馈",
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

  let currentLang = resolveInitialLang();
  let currentTab = "hub";

  function resolveInitialLang() {
    const param = new URLSearchParams(window.location.search).get("lang");
    if (param === "en" || param === "zh") return param;
    const saved = localStorage.getItem("conch_lang");
    if (saved === "en" || saved === "zh") return saved;
    return (navigator.language || "").toLowerCase().startsWith("zh") ? "zh" : "en";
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

    // Update iOS screenshots
    document.querySelectorAll("img[data-ios]").forEach((img) => {
      const name = img.getAttribute("data-ios");
      img.src = `${IOS_PREFIX[lang]}${name}.png`;
    });

    updateDesktopPreview();
  }

  function updateDesktopPreview() {
    const img = document.getElementById("desktop-preview");
    const cap = document.getElementById("desktop-caption");
    const dict = I18N[currentLang];
    if (img) {
      img.src = DESKTOP_SHOTS[currentLang][currentTab];
      img.alt = `Conch Desktop ${dict[`tab_${currentTab}`]}`;
    }
    if (cap) {
      cap.textContent = dict[`cap_${currentTab}`];
    }
  }

  // Language toggle
  const langToggle = document.getElementById("lang-toggle");
  if (langToggle) {
    langToggle.addEventListener("click", () => {
      applyLang(currentLang === "en" ? "zh" : "en");
    });
  }

  // Desktop tabs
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

  // Copy buttons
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
      setTimeout(() => {
        btn.textContent = I18N[currentLang].copy;
        btn.classList.remove("copied");
      }, 1600);
    });
  });

  applyLang(currentLang);
})();
