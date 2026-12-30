# Conch Desktop (`conch-rune`)

Native GPU-accelerated cross-platform desktop companion for [Conch](../README.md) (**Linux**, **macOS**, **Windows**), written in Rust with [Rune](https://github.com/anomalyco/rune). Zero Electron, zero cloud relay, zero background server required on remote machines — it connects directly over SSH using your existing `~/.ssh/config`.

## Supported Platforms

<p align="center">
  <img src="../docs/screenshots/desktop-hub.png" width="48%" alt="Fleet Hub">
  <img src="../docs/screenshots/desktop-chat.png" width="48%" alt="Workspace & Approvals">
</p>
<p align="center">
  <img src="../docs/screenshots/desktop-room.png" width="76%" alt="Multi-Agent Discussion Room">
</p>

<sub>Captured with <code>conch-rune --demo --lang en --demo-screen {hub,chat,room}</code> (offline synthetic data, zero private hosts). Switch between English and Simplified Chinese anytime from the top bar (<code>EN</code> / <code>中</code>) or via <code>--lang en|zh</code>.</sub>

| Platform | Architectures | Control Plane | Prebuilt CI Artifact |
| --- | --- | --- | --- |
| **Linux** | `x86_64`, `aarch64` | Unix Domain Socket (`~/.conch/rune-ctl.sock`) | `conch-rune-linux-{x86_64,aarch64}.tar.gz` |
| **macOS** | Apple Silicon (`arm64`), Intel (`x86_64`) | Unix Domain Socket (`~/.conch/rune-ctl.sock`) | `conch-rune-macos-{aarch64,x86_64}.tar.gz` |
| **Windows** | `x86_64` | Localhost TCP (`%USERPROFILE%\.conch\rune-ctl.sock`) | `conch-rune-windows-x86_64.zip` |

## Highlights

- **Unified Multi-Host Agent Console** — Drive local and remote SSH agents (Claude Code, Codex, Antigravity/ACP, Freehand, shell) in one interface, automatically deduplicating multi-route aliases pointing to the same host.
- **Zero-Hue Graphite UI & Dynamic Typography** — Calm high-contrast dark theme with segmented sidebar (`All / Needs / Active`), host filter pills with live online status, `Ctrl+K` instant search, code-block copy buttons, and a top-bar `Aa` switcher for live font scale (85%–150%) and 5 font presets (`Ctrl+=`, `Ctrl+-`, `Ctrl+0`).
- **Interactive Cross-Device Approvals** — One-click approval/question cards protocol-aligned with iOS Conch (`control_response` / `control_cancel_request`), so resolving a prompt on either desktop or phone immediately clears it on the other.
- **Commander Orchestration & Multi-Agent Rooms** — Dispatch isolated git-worktree workers across multiple machines with verification commands, or run structured multi-agent discussion rooms with `@mention` routing and action execution.
- **24×7 Headless Daemon + `ctl` CLI** — Run `conch-rune --headless` on a workstation or server (`systemd --user` unit included) so iOS Conch can start, inspect, and interact with orchestrations and discussion rooms over SSH even when the desktop GUI is closed.

## Build & Install (Linux / macOS / Windows)

### Prerequisites

- Rust toolchain (Edition 2024 / Rust 1.85+)
- OpenSSH client (`ssh`)

### Build

```bash
cd desktop
cargo build --release
```

Install binary on Linux / macOS:

```bash
install -Dm755 target/release/conch-rune ~/.local/bin/conch-rune
```

On Windows, copy `target\release\conch-rune.exe` onto your `PATH`.

### Run Desktop GUI

```bash
conch-rune
```

### Run Headless Daemon (for iOS / SSH remote control)

```bash
mkdir -p ~/.config/systemd/user
cp systemd/conch-rune-headless.service.example ~/.config/systemd/user/conch-rune-headless.service
systemctl --user daemon-reload
systemctl --user enable --now conch-rune-headless.service
```

Check control socket status:

```bash
conch-rune ctl status
conch-rune ctl orch-list
conch-rune ctl room-list
```

## Testing

```bash
cd desktop
cargo test
```

## License

GPL-3.0 — see [LICENSE](../LICENSE).
