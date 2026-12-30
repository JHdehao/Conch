(() => {
  const I18N = {
    en: {
      page_title: "Conch — Drive every coding agent over plain SSH",
      skip_link: "Skip to main content",
      nav_film: "Film",
      nav_interface: "Interface",
      nav_how: "How it works",
      nav_faq: "FAQ",
      nav_download: "Download",
      mobile_lang_label: "Switch to 中文",
      proof_repo: "GitHub repository",
      hero_pill: "GPL 3.0 · 7 native targets · No relay",
      hero_title: "Drive every coding agent<br>over plain SSH.",
      hero_sub:
        "Native apps for iPhone, macOS, Linux, and Windows that connect straight to your own machines for Claude Code, Codex, and ACP sessions. Nothing installed on remote servers.",
      cta_primary: "Download Conch v0.2.0",
      hero_proof_note: "Free and open source · GitHub repository",
      film_caption: "Conch v0.2.0 launch film · 1080p60 · 32 seconds",
      cmp_eyebrow: "Why Conch exists",
      cmp_title: "Skip the relay layer entirely.",
      cmp_old_label: "The usual remote setup",
      cmp_old_1: "Sessions route through vendor relay servers and require subscription logins.",
      cmp_old_2: "Switching from WiFi to cellular drops half dead SSH channels and loses output.",
      cmp_old_3: "Tool approvals stay trapped inside a desktop terminal while you are away.",
      cmp_old_4: "Desktop wrappers ship Electron runtimes consuming hundreds of megabytes of RAM.",
      cmp_new_label: "How Conch handles it",
      cmp_new_1: "Direct SSH and built in userspace Tailscale drive any CLI, API key, or endpoint.",
      cmp_new_2: "Custom Mosh, automatic tmux, and byte offset resume recover cleanly after drops.",
      cmp_new_3: "Approve tools on Lock Screen or Dynamic Island and watch desktop cards clear live.",
      cmp_new_4: "Pure SwiftUI on Apple and Rust + Rune GPU binaries on desktop with zero Electron.",
      tagline_statement:
        "Your code stays on your machines. Your agents answer on your phone. Approve once and every screen clears together.",
      ben_eyebrow: "Capabilities and interface",
      ben_title: "One protocol from desktop to pocket.",
      ben_sub: "Screenshots are captured from the offline demo modes with synthetic hosts and zero real credentials.",
      ben_1_title: "Remote daemons required",
      ben_1_desc: "Connect straight to servers that only have ssh and your coding CLIs on PATH.",
      ben_2_title: "Native release targets",
      ben_2_desc: "iOS, macOS SwiftUI, macOS arm64 and x86_64 desktop, Linux x86_64 and arm64, and Windows x86_64.",
      ben_3_title: "Passing desktop tests",
      ben_3_desc: "Verified Rust + Rune workspace with live font scaling, Ctrl+K search, and instant EN/中文 UI switching.",
      ben_4_title: "Headless orchestration",
      ben_4_desc: "Run conch-rune as a systemd user service so iPhone can launch worktree tasks and join discussion rooms anytime.",
      tab_hub: "Fleet hub",
      tab_chat: "Approval workspace",
      tab_room: "Agent room",
      cap_hub: "Track active, awaiting approval, and recent sessions across Linux, macOS, and edge nodes in one inbox.",
      cap_chat: "Inline tool approval cards, plan confirmation, highlighted diffs, and instant cross device sync.",
      cap_room: "Multi agent discussion rooms with @mention routing, delta context delivery, and handoff.",
      mob_title: "Native iOS client",
      mob_sub: "Review diffs, approve tool calls, confirm plans, and jump across hosts with one thumb.",
      ios_chat: "Chat and diff",
      ios_approval: "Tool approval",
      ios_plan: "Plan review",
      ios_agents: "Agents and hosts",
      how_eyebrow: "How it works",
      how_title: "Three steps to multi host control.",
      step_1_title: "Point at your SSH hosts",
      step_1_desc:
        "Desktop reads your existing ~/.ssh/config automatically. On iOS, connect over plain SSH or enable the built in userspace Tailscale node without taking the system VPN slot.",
      step_2_title: "Drive and approve from any screen",
      step_2_desc:
        "Launch claude, codex, or ACP sessions attached to tmux. Both desktop and iPhone share the remote byte offset FIFO stream so resolving one card clears every connected device.",
      step_3_title: "Leave orchestration running headless",
      step_3_desc:
        "Run conch-rune in headless mode with the included systemd user template. Dispatch isolated git worktree tasks and steer @mention agent rooms straight from your phone.",
      dl_eyebrow: "Download v0.2.0",
      dl_title: "Install binaries or build from source.",
      dl_apple_title: "iOS and macOS",
      dl_apple_desc: "Sideload the unsigned IPA through SideStore or AltStore with a free Apple ID, or grab the native macOS arm64 bundle.",
      dl_btn_releases: "Open GitHub Releases",
      dl_desk_title: "Desktop binaries",
      dl_desk_desc: "Single GPU native executable for Linux, macOS, and Windows. Launch the offline demo with zero SSH configuration.",
      dl_src_title: "Source and headless",
      dl_src_desc: "Compile locally or run headless with the systemd user template in desktop/systemd for continuous mobile control.",
      copy: "Copy",
      copied: "Copied",
      copied_sr: "Command copied to clipboard.",
      faq_eyebrow: "FAQ",
      faq_title: "Common questions before you install.",
      faq_q1: "Do I need to install a daemon or agent on my remote servers?",
      faq_a1: "No. Conch uses standard SSH and expects only your existing CLI tools such as claude, codex, or tmux on PATH. Nothing extra runs on remote hosts.",
      faq_q2: "Does Conch require a vendor subscription or third party account?",
      faq_a2: "No. Because Conch drives local and remote CLIs directly over your own SSH connection, vendor subscriptions, API keys, and compatible custom endpoints all work identically.",
      faq_q3: "Why is the iOS app shipped as an unsigned IPA?",
      faq_a3: "Conch is not on the App Store yet. Download Conch-unsigned.ipa from GitHub Releases and sign it locally with SideStore or AltStore using a free Apple ID.",
      faq_q4: "What happens when my phone switches networks or loses signal?",
      faq_a4: "Conch ships a custom Mosh implementation, automatic tmux attachment, half dead SSH channel watchdogs, and byte offset resume so active sessions recover cleanly.",
      faq_q5: "How do approvals stay in sync between iPhone and desktop?",
      faq_a5: "Both clients read and write the same remote session stream and byte offset FIFO envelope. Resolving a prompt on one device clears the matching card on the other automatically.",
      faq_q6: "What license does Conch use and does it collect telemetry?",
      faq_a6: "Conch is open source under GPL 3.0. There is no telemetry, no relay server, and no external account. All screenshots come from local offline demo modes.",
      final_title: "Free, open source,<br>and yours to inspect.",
      final_sub: "No account, no telemetry, no relay server. Download the latest release or compile desktop in one command.",
      ft_releases: "Releases",
      ft_contrib: "Contributing",
      ft_security: "Security",
      ft_conduct: "Code of Conduct",
    },
    zh: {
      page_title: "Conch — 纯 SSH 驾驶你的全部编程代理",
      skip_link: "跳至主要内容",
      nav_film: "宣传片",
      nav_interface: "界面展厅",
      nav_how: "工作原理",
      nav_faq: "常见问题",
      nav_download: "下载",
      mobile_lang_label: "Switch to English",
      proof_repo: "GitHub 仓库",
      hero_pill: "GPL 3.0 · 7 平台原生 · 零中继",
      hero_title: "纯 SSH 驾驶你的<br>全部编程代理。",
      hero_sub:
        "覆盖 iPhone、macOS、Linux 与 Windows 的原生客户端，端到端直连你自己的机器运行 Claude Code、Codex 与 ACP 会话。远端服务器零安装。",
      cta_primary: "下载 Conch v0.2.0",
      hero_proof_note: "免费开源 · 查看 GitHub 仓库",
      film_caption: "Conch v0.2.0 发布宣传片 · 1080p60 · 32 秒",
      cmp_eyebrow: "为什么做 Conch",
      cmp_title: "彻底省掉中继这一层。",
      cmp_old_label: "常见远程方案",
      cmp_old_1: "会话经过厂商中继服务器，强制登录订阅账号。",
      cmp_old_2: "WiFi 切换蜂窝网络容易出现半死 SSH 连接并丢失输出。",
      cmp_old_3: "工具审批卡在电脑终端里，离开座位就无法继续推进。",
      cmp_old_4: "套壳桌面端携带完整 Electron 运行时，动辄占用数百 MB 内存。",
      cmp_new_label: "Conch 的做法",
      cmp_new_1: "标准 SSH 与内置用户态 Tailscale 直连，订阅、API Key 或自定义接口通用。",
      cmp_new_2: "自研 Mosh、自动 tmux 与字节偏移续传，断网重连完整接回。",
      cmp_new_3: "锁屏与灵动岛直接点选放行，桌面端卡片瞬时同步消退。",
      cmp_new_4: "Apple 端纯 SwiftUI，桌面端 Rust + Rune 原生 GPU 单文件，零 Electron。",
      tagline_statement:
        "代码留在你自己的机器。代理进度实时直达手机。一端点击放行，所有屏幕瞬时同步消退。",
      ben_eyebrow: "核心能力与界面",
      ben_title: "桌面与口袋共用同一套协议。",
      ben_sub: "全部截图取自内置离线演示模式，使用虚构主机与项目数据，不含任何真实凭证。",
      ben_1_title: "远端零常驻服务",
      ben_1_desc: "只要远端机器有 ssh 和你的编程 CLI，立即可连，不额外安装任何组件。",
      ben_2_title: "个原生发布目标",
      ben_2_desc: "涵盖 iOS、macOS SwiftUI、macOS 双架构桌面端、Linux 双架构以及 Windows x86_64。",
      ben_3_title: "项桌面测试通过",
      ben_3_desc: "Rust + Rune 工作区支持实时字号缩放、Ctrl+K 检索与 EN/中文 即时切换。",
      ben_4_title: "全天候无头编排",
      ben_4_desc: "以 systemd 用户服务常驻运行，iPhone 随时发起 worktree 任务或加入多代理讨论室。",
      tab_hub: "多机总览",
      tab_chat: "审批工作区",
      tab_room: "讨论室",
      cap_hub: "在单一收件箱中追踪 Linux、macOS 与边缘节点上的运行中、待审批与近期任务。",
      cap_chat: "内联工具审批卡片、计划确认、高亮 Diff 审阅以及跨端瞬时同步。",
      cap_room: "支持 @mention 路由、增量上下文投递与可执行交接的多代理讨论室。",
      mob_title: "原生 iOS 客户端",
      mob_sub: "单手审阅 Diff、批准工具调用、确认计划并在多台主机间自由切换。",
      ios_chat: "对话与 Diff",
      ios_approval: "工具审批",
      ios_plan: "计划确认",
      ios_agents: "代理与主机",
      how_eyebrow: "工作原理",
      how_title: "三步接入多主机控制。",
      step_1_title: "指向现有 SSH 主机",
      step_1_desc: "桌面端自动读取 ~/.ssh/config；iOS 端可直连 SSH 或启用内置用户态 Tailscale 节点，不占用系统 VPN 位。",
      step_2_title: "在任意屏幕驱动与审批",
      step_2_desc: "以 tmux 托管 claude、codex 或 ACP 会话，桌面与手机共享字节偏移 FIFO 流，一端处理后所有设备自动清除。",
      step_3_title: "保持无头编排常驻后台",
      step_3_desc: "使用随附的 systemd 用户模板运行 conch-rune 无头模式，随时从手机派发隔离 git worktree 任务并指挥讨论室。",
      dl_eyebrow: "下载 v0.2.0",
      dl_title: "直接安装二进制，或源码一行编译。",
      dl_apple_title: "iOS 与 macOS",
      dl_apple_desc: "使用免费 Apple ID 通过 SideStore 或 AltStore 自签安装无签名 IPA，或下载原生 macOS arm64 应用包。",
      dl_btn_releases: "打开 GitHub Releases",
      dl_desk_title: "桌面端预编译包",
      dl_desk_desc: "Linux、macOS 与 Windows 单文件原生 GPU 可执行程序，零 SSH 配置即可体验离线演示模式。",
      dl_src_title: "源码编译与无头服务",
      dl_src_desc: "本地编译或搭配 desktop/systemd 模板以用户守护进程运行，保持手机端随时可控。",
      copy: "复制",
      copied: "已复制",
      copied_sr: "命令已复制到剪贴板。",
      faq_eyebrow: "常见问题",
      faq_title: "安装前最关心的六个问题。",
      faq_q1: "需要在远端服务器安装守护进程或代理吗？",
      faq_a1: "不需要。Conch 只使用标准 SSH，远端仅需 PATH 中已有的 claude、codex 或 tmux 等 CLI，不运行任何额外组件。",
      faq_q2: "必须使用官方订阅或第三方账号吗？",
      faq_a2: "不需要。Conch 通过你自己的 SSH 直连驱动 CLI，因此官方订阅、API Key 以及兼容第三方端点都可以正常使用。",
      faq_q3: "为什么 iOS 版提供的是无签名 IPA？",
      faq_a3: "Conch 目前尚未上架 App Store。从 GitHub Releases 下载 Conch-unsigned.ipa 后，可用免费 Apple ID 通过 SideStore 或 AltStore 自签安装。",
      faq_q4: "手机切换网络或断线后会丢会话吗？",
      faq_a4: "Conch 内置自研 Mosh、自动 tmux 挂载、半死 SSH 通道看门狗与字节偏移断点续读，重连后可平滑恢复。",
      faq_q5: "iPhone 与桌面端的审批如何保持同步？",
      faq_a5: "两端读写同一条远端会话流与字节偏移 FIFO 信封，任一端完成审批后，另一端对应的卡片会自动消退。",
      faq_q6: "采用什么开源协议，会收集遥测数据吗？",
      faq_a6: "Conch 采用 GPL 3.0 协议开源，无遥测、无中继服务器、无外部账号。所有演示截图均来自本地离线演示模式。",
      final_title: "免费开源，<br>代码完全透明可审。",
      final_sub: "无需账号，无遥测，无中继服务器。下载最新版本，或用一条命令自行编译桌面端。",
      ft_releases: "版本发布",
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

  // Split tagline text into word/phrase spans for B11 progressive reveal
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
    // Start lighting when section enters bottom 82% of viewport, finish around top 28%
    const start = vh * 0.82;
    const end = vh * 0.28 - rect.height * 0.35;
    const raw = (start - rect.top) / (start - end);
    const progress = Math.max(0, Math.min(1, raw));
    const litCount = Math.round(progress * taglineUnits.length);

    taglineUnits.forEach((span, idx) => {
      span.classList.toggle("lit", idx < litCount);
    });
  }

  // Single rAF-throttled scroll listener for tagline reveal (B11)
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
      img.alt = `Conch desktop ${dict[`tab_${currentTab}`]}`;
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

  // Language toggles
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

  // Mobile full height drawer (B7)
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

  // Copy buttons with calm specific confirmation (B8)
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

  // Single shot IntersectionObserver section reveals (B7)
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
      { threshold: 0.12 }
    );
    reveals.forEach((el) => revObs.observe(el));
  }

  // Active nav indicator (B9)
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
