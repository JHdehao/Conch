# Conch

**Drive Claude Code, Codex, and multi-host coding agents from iPhone, macOS, Linux, and Windows — over plain SSH. No relay, no account, nothing required on remote servers.**

[**Website**](https://jhdehao.github.io/Conch/) · [**Releases**](https://github.com/JHdehao/Conch/releases) · [**Discussions**](https://github.com/JHdehao/Conch/discussions) · [中文](#中文)

Conch is an **iOS-first** cross-device coding-agent workspace and SSH/Mosh client with an optional native desktop companion:

- **iOS & macOS Native App (`Conch/`, Primary)** — Standalone SwiftUI SSH / Mosh / VNC / userspace Tailscale client built for coding agents: inline approval cards, plan review, Lock Screen & Dynamic Island Live Activities, Home Screen widgets, Linux `/proc` monitor, inline PDF/Office/3D/HTML previews, and a built-in AI operator with 7 on-demand tool groups.
- **Optional Cross-Platform Desktop Companion & Headless Daemon (`desktop/`)** — Native GPU-accelerated Rust app for **Linux (`x86_64` / `arm64`)**, **macOS (`arm64` / `x86_64`)**, and **Windows (`x86_64`)** ([Rune](https://github.com/anomalyco/rune), zero Electron) with a unified multi-host agent inbox, Commander git-worktree orchestration, multi-agent discussion rooms, protocol-aligned cross-device approvals, and a 24×7 `--headless` daemon controllable from iOS over SSH.

> Status: active beta. Built and used daily; expect rough edges.

<p align="center">
  <a href="docs/media/conch-launch.mp4">
    <img src="docs/screenshots/launch-poster.png" width="88%" alt="Watch Conch Launch Film (1080p60)">
  </a>
  <br>
  <a href="docs/media/conch-launch.mp4"><strong>▶ Watch Launch Film (1080p60 · 32s)</strong></a>
</p>

<p align="center">
  <img src="docs/screenshots/desktop-hub.png" width="48%" alt="desktop fleet hub">
  <img src="docs/screenshots/desktop-chat.png" width="48%" alt="desktop approval workspace">
</p>
<p align="center">
  <img src="docs/screenshots/desktop-room.png" width="72%" alt="desktop multi-agent discussion room">
</p>
<p align="center">
  <img src="docs/screenshots/en-chat.png" width="200" alt="chat">
  <img src="docs/screenshots/en-approval.png" width="200" alt="approval">
  <img src="docs/screenshots/en-plan.png" width="200" alt="plan">
  <img src="docs/screenshots/en-agents.png" width="200" alt="agents">
</p>

<sub>Screenshots come from the built-in offline demo modes (<code>conch-rune --demo</code> on desktop, <code>-ConchDemo YES</code> on iOS) with synthetic hosts and projects.</sub>

## Why Conch

- **Works with any backend.** Official remote-control features require a vendor subscription login. Conch drives your local or remote CLIs (`claude`, `codex`, Antigravity/ACP, etc.) directly over SSH, so API keys and third-party model endpoints work just as well.
- **No middleman.** Your sessions never touch a third-party relay server. Everything runs end-to-end over your own SSH connection (or your own Tailscale tailnet).
- **Cross-device continuity.** Resolve an approval or answer a question on your phone and the desktop card clears automatically (and vice versa). Start or inspect multi-machine orchestrations and discussion rooms on iPhone via `conch-rune --headless`.
- **Built for bad networks.** Mosh, automatic tmux, resume-from-offset after disconnects, stall watchdog for half-dead SSH channels, gzip for history transfer.
- **Terminal, VNC, tunnels, and agents in one app.** SwiftTerm terminal with native scrolling, built-in RFB/VNC viewer, SSH port forwarding, inline 3D GLB/audio/HTML/diff review cards, and in-app browser.

## Features

### Mobile (iOS / macOS)
- **Coding Agents (`claude`, `codex`, ACP/Agy, Freehand, shell)**: new and resumed sessions, history, slash commands, `/model`, mid-turn interjections, git diff review, git worktree panel, context usage ring, and billing-accurate per-turn usage.
- **Decision Cards**: `AskUserQuestion`, tool approvals (allow / allow for conversation / deny), plan approval, and `@` file completion.
- **Orchestration & Discussion Rooms**: connect to any machine running `conch-rune` (GUI or `--headless`) to launch cross-host Commander orchestrations, read/participate in multi-agent rooms, and run room actions from iPhone.
- **Live Activities & Widgets**: current step and timer on the Lock Screen and Dynamic Island; Home Screen host status widgets.
- **Connectivity**: self-written Mosh implementation, auto-reconnect, SSH port forwarding (`TunnelManager`), native VNC viewer, built-in userspace Tailscale node (doesn't take the system VPN slot).
- **Server Monitor (Linux)**: CPU / memory / disk / network / top processes via `/proc`, nothing to install.
- **Built-in AI Operator (BYOK, 7 On-Demand Tool Groups via `load_tools`)**: say host parameters to auto-configure SSH and TailRemote WebRTC/VNC (`add_server`, `configure_remote_desktop`), run the built-in local Linux runtime (`linux_run`) and on-device phone controls, orchestrate 6 coding agents (`ask_coding_agent`: `claude`, `codex`, `agy`, `freehand`, `pi`, `dsh`), diagnose phone/server faults layer by layer (`device_status`, `diagnose_connection`), edit PDF/Office documents, build 3D CAD models (Sculta), browse the web, and connect external MCP servers — with command risk checks and explicit user consent.
- **Device-to-device sharing** of servers and settings, end-to-end encrypted.
- Localized: Simplified Chinese, English, Traditional Chinese.

### Desktop (`desktop/`, Linux / macOS / Windows)
- **Native GPU UI**: Rust + Rune, zero Electron, zero external C/GTK runtime bloat — builds natively for Linux (`x86_64`/`aarch64`), macOS (`arm64`/`x86_64`), and Windows (`x86_64`). Bilingual UI (**English / Simplified Chinese**), auto-detected from system locale, switchable from the top bar (`EN` / `中`), or forced with `--lang en|zh`.
- **Zero-Hue Graphite Theme & Dynamic Typography**: segmented sidebar (`All / Needs / Active`), host filter pills with live online status, `Ctrl+K` live search, code-block copy buttons, and live font scale (85%–150%) + 5 font style presets via top-bar `Aa` (`Ctrl+=`, `Ctrl+-`, `Ctrl+0`).
- **Commander Orchestration**: dispatch isolated git-worktree workers across local and remote SSH hosts with verification commands.
- **Multi-Agent Rooms**: structured multi-agent discussions with `@mention` routing, delta context delivery, and actionable outcomes.
- **Headless Mode (`conch-rune --headless`)**: run 24×7 as a `systemd --user` service (template in [`desktop/systemd/`](desktop/systemd/conch-rune-headless.service.example)) so iOS Conch can manage orchestrations and rooms anytime.

## Repository Layout

```text
.
├── Conch/              # iOS & macOS SwiftUI application
├── ConchWidgets/       # Live Activities & Home Screen widgets
├── Shared/             # Shared Swift models between app & widgets
├── Conch.xcodeproj/    # Xcode project (iOS 18+ / macOS 15+)
├── Frameworks/         # Prebuilt Tailscale & PDFium xcframeworks
├── desktop/            # Linux native GPU desktop app & headless daemon (Rust + Rune)
├── tools/              # Framework build scripts, SideStore source generator, localization helpers
└── .github/workflows/  # Unsigned IPA build, Linux Desktop CI, Demo Screenshots
```

## Install & Build

### iOS

Conch is not on the App Store. Releases are built locally with [`tools/release-local.sh`](tools/release-local.sh) (see [docs/LOCAL_RELEASE.md](docs/LOCAL_RELEASE.md)) and publish an **unsigned IPA** (`Conch-unsigned.ipa`) and macOS app (`Conch-macOS-arm64.zip`) to [Releases](../../releases); sign and install the IPA with [SideStore](https://sidestore.io), [AltStore](https://altstore.io), or any sideloading tool with your own Apple ID.

1. Download `Conch-unsigned.ipa` from [Releases](../../releases) (or build it locally with `tools/release-local.sh`, see [docs/LOCAL_RELEASE.md](docs/LOCAL_RELEASE.md)).
2. Open it with SideStore / AltStore.

Free Apple IDs re-sign every 7 days; Live Activities work, remote push does not.

To build from source (requires Xcode 26, iOS 18+ / macOS 15+):

```sh
open Conch.xcodeproj   # pick your own Team & Bundle ID in Signing & Capabilities
```

Debug builds include a screenshot demo mode: launch with `-ConchDemo YES -ConchDemoScreen chat` (also `home`, `agents`, `approval`, `question`, `plan`, `codex`, `settings`). It uses an in-memory store with made-up data and never connects anywhere.

`Frameworks/` ships prebuilt `Tailscale.xcframework` and `PDFium.xcframework`; rebuild them with `tools/build-tailscale.sh` and `tools/build-pdfium.sh`.

### Desktop (`desktop/`, Linux / macOS / Windows)

Download prebuilt binaries from [Releases](../../releases) (`conch-rune-linux-{x86_64,aarch64}`, `conch-rune-macos-{aarch64,x86_64}`, `conch-rune-windows-x86_64`), or build from source (Rust 1.85+ / Edition 2024 and `ssh`):

```sh
cd desktop
cargo build --release
```

macOS users can also download the native SwiftUI `Conch-macOS-arm64.zip` build from [Actions](../../actions).

For 24×7 headless orchestration & iPhone remote control, see [`desktop/README.md`](desktop/README.md) and [`desktop/systemd/conch-rune-headless.service.example`](desktop/systemd/conch-rune-headless.service.example).

On remote servers you only need `ssh` and your agent CLIs (`claude`, `codex`, etc.) on `PATH`.

## Contributing

Issues and PRs are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md), and [SECURITY.md](SECURITY.md). See [CHANGELOG.md](CHANGELOG.md) for release notes. By submitting a contribution you agree that it may be distributed under the GPL-3.0 and that the maintainer may also relicense it (for example, to publish Conch on the App Store).

## License

[GPL-3.0](LICENSE). Third-party components keep their own licenses: SwiftTerm (MIT), Citadel (MIT), SwiftNIO (Apache-2.0), libtailscale (BSD-3-Clause), PDFium (BSD-3-Clause / Apache-2.0, see `Frameworks/PDFium-licenses/`), Rune (see `desktop/Cargo.toml`).

---

## 中文

**在 iPhone、macOS、Linux 和 Windows 上驾驶 Claude Code、Codex 与多机 AI 编程代理：直连 SSH，不经中继，不要官方账号，远端服务器什么都不用装。**

[**官方网站**](https://jhdehao.github.io/Conch/) · [**版本下载**](https://github.com/JHdehao/Conch/releases) · [**社区讨论**](https://github.com/JHdehao/Conch/discussions)

Conch 是一个以 **iPhone 原生客户端为主力**、可选配轻量桌面伴侣的跨端 AI 编程工作台与 SSH/Mosh 客户端：

- **iOS & macOS 原生客户端（`Conch/`，主力端）**：完全独立的 SwiftUI 客户端，集成 SSH / Mosh / 用户态 Tailscale / VNC / 端口转发、Linux `/proc` 实时监控、内联文档（PDF/Word/PPT/Excel）与 3D/音频/HTML 预览、锁屏灵动岛实时活动、桌面小组件，以及搭载 **7 大按需工具组（`load_tools`）** 的内置超级助手。
- **可选全平台原生 GPU 桌面伴侣 & 无头守护进程（`desktop/`）**：Rust + [Rune](https://github.com/anomalyco/rune) 编写，支持 **Linux (`x86_64`/`arm64`)、macOS (`arm64`/`x86_64`)、Windows (`x86_64`)**，零 Electron、零云端中继，直读 `~/.ssh/config` 统一纳管本机与多台远端机器上的 Agent；支持 Commander 跨机 Git Worktree 编排、多 Agent `@mention` 讨论室、与手机端协议级对齐的实时审批同步，以及 24×7 后台 `--headless` 模式。

<p align="center">
  <a href="docs/media/conch-launch.mp4"><strong>▶ 观看发布宣传片（1080p60 · 32s）</strong></a>
</p>

<p align="center">
  <img src="docs/screenshots/desktop-zh-hub.png" width="48%" alt="desktop fleet hub">
  <img src="docs/screenshots/desktop-zh-room.png" width="48%" alt="desktop multi-agent discussion room">
</p>
<p align="center">
  <img src="docs/screenshots/zh-Hans-chat.png" width="200" alt="chat">
  <img src="docs/screenshots/zh-Hans-approval.png" width="200" alt="approval">
  <img src="docs/screenshots/zh-Hans-plan.png" width="200" alt="plan">
  <img src="docs/screenshots/zh-Hans-agents.png" width="200" alt="agents">
</p>

### 核心亮点

- **什么后端都能驱动**：不依赖官方订阅登录；Conch 走标准 SSH 驱动 CLI，接官方 API Key 或任意兼容第三方模型都照常使用。
- **零第三方中继**：端到端就是你自己的 SSH 连接（支持内置用户态 Tailscale 节点，不占系统 VPN 位）。
- **手机 ↔ 电脑跨端联动**：同一套协议的审批卡片在一端处理后另一端自动消退；在电脑/服务器开启 `conch-rune --headless`（附 `systemd --user` 模板），手机随时发起跨机编排、查看进度或在讨论室发言。
- **为弱网而生**：自研 Mosh、自动 tmux、断线断点续读、半死连接看门狗、历史 gzip 传输。
- **内置超级助手（自带密钥，7 大按需工具组 `load_tools`）**：说出主机参数即可自动调用 `add_server` / `configure_remote_desktop` 配置 SSH 与 TailRemote/VNC；自带本地 Linux 环境（`linux_run`）与手机跨 App 操控；通过 `ask_coding_agent` 统一编排 `claude`、`codex`、`agy`、`freehand`、`pi`、`dsh` 六种编程代理；通过 `device_status` + `diagnose_connection` 逐层排查手机与服务器故障；并支持文档读写、3D CAD（Sculta）、内置浏览器与 MCP 服务中心。
- **一站式运维与开发**：SwiftTerm 终端、原生 VNC 远程桌面、SSH 端口转发、Linux `/proc` 实时监控、端到端加密设备间配置分享与三语界面（简中/英/繁中）。

### 安装与构建

- **iOS & macOS 原生 App**：从 [Releases](../../releases) 下载无签名 `Conch-unsigned.ipa`（SideStore / AltStore 自签）或 `Conch-macOS-arm64.zip`；或用 Xcode 26 打开 `Conch.xcodeproj` 选择自己的 Team 编译。
- **全平台桌面端 / 无头服务（Linux / macOS / Windows）**：从 [Releases](../../releases) 直接下载对应平台预编译包，或进入 [`desktop/`](desktop/README.md) 执行 `cargo build --release` 编译单文件二进制，详细用法与 `systemd --user` 配置见 [`desktop/README.md`](desktop/README.md)。
- **发版说明**：日常 `push main` 仅运行轻量单测；正式发布在本地运行 `tools/release-local.sh vX.Y.Z` 编译并上传 GitHub Release（详见 [`docs/LOCAL_RELEASE.md`](docs/LOCAL_RELEASE.md)），GitHub Actions 发布工作流仅保留手动触发作为备用。

许可证：[GPL-3.0](LICENSE)。
