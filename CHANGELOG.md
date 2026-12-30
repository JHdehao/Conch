# Changelog

All notable changes to Conch will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.0] - 2026-12-30

### Added
- **Cross-Platform Desktop App & Headless Daemon (`desktop/`, `conch-rune`)**: Native GPU-accelerated Rust + Rune desktop client for Linux (`x86_64` / `aarch64`), macOS (`arm64` / `x86_64`), and Windows (`x86_64`) with zero Electron overhead and 24×7 `--headless` daemon (`systemd --user` template included).
- **Multi-Host Orchestration & Discussion Rooms**: Commander git-worktree orchestration, `@mention` multi-agent discussion rooms, and protocol-aligned cross-device approvals synced between iOS and desktop.
- **Inline Document & Rich Media Cards**: Added `InlineDocumentCard` for PDF/Word/PPT/Excel thumbnails and QuickLook full-screen preview, plus enhanced HTML/3D/audio inline previews.
- **Automated 7-Platform Release Pipeline**: Tagging `v*` builds and publishes Linux (`x86_64`/`arm64`), macOS (`arm64`/`x86_64`), Windows (`x86_64`), unsigned iOS IPA, and macOS SwiftUI app with `SHA256SUMS.txt`.
- **Community & Governance Files**: Added `SECURITY.md`, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `CHANGELOG.md`, and GitHub issue/PR templates.

### Changed
- Modularized `desktop/src/` (`ctl/`, `scripts/`, `view/`, `state_nav.rs`, `state_orch.rs`) and expanded desktop unit test suite from 31 to 52 passing tests.
- Updated `MARKETING_VERSION` (Xcode) and `desktop/Cargo.toml` version to `0.2.0`.
- Sanitized example Tailscale/LAN URLs and paths in comments, tests, and documentation.
- Broadened `desktop/` CI & repository metadata to cover Linux, macOS, and Windows.

### Security
- Synced comprehensive security and stability fixes across `Conch/` covering SSH/Mosh transport, Tailscale integration, command risk checks, key/credential handling, agent tools, file/document parsing, VNC/RFB, and sharing protocol.
- Preserved `#if os(iOS)` / `#if os(macOS)` conditional compilation guards for clean macOS builds.

## [0.1.0] - 2026-10-07

### Added
- Initial public GPL-3.0 release of Conch for iOS/macOS (`Conch/`): native SwiftUI SSH/Mosh/VNC client for driving Claude Code, Codex, and ACP coding agents directly over SSH with zero third-party relay.
- Live Activities, Home Screen widgets (`ConchWidgets/`), built-in userspace Tailscale, Demo screenshot mode, and unsigned IPA GitHub Actions workflow.
