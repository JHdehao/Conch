# Contributing to Conch

Thank you for your interest in contributing to Conch!

## Development Setup

### iOS / macOS (`Conch/`)
- **Xcode 26+** (targets iOS 18+ / macOS 15+)
- Open `Conch.xcodeproj` and configure your own Team & Bundle ID under **Signing & Capabilities**.
- Do **not** commit your personal `DEVELOPMENT_TEAM`, real hostnames, Tailscale URLs, private IPs, or API keys.
- Debug screenshot demo mode: launch with `-ConchDemo YES -ConchDemoScreen chat` (also supports `home`, `agents`, `approval`, `question`, `plan`, `codex`, `settings`).

### Cross-Platform Desktop & Headless Daemon (`desktop/`)
- **Rust 1.85+** (Edition 2024) and `ssh` on `PATH`.
- Run tests before submitting a PR:

```sh
cd desktop
cargo test --locked
cargo build --release --locked
```

## Guidelines

1. Keep changes focused and minimal; avoid mixing unrelated refactors with bug fixes.
2. Add or update unit tests for parser, protocol, and security-sensitive logic (`desktop/src/`, `Conch/Agents/`).
3. For Swift changes affecting shared views, ensure iOS-only APIs (`UIKit`, `.fullScreenCover`, `.navigationBarTitleDisplayMode`, `.tabBar`) are properly guarded with `#if os(iOS)` so both iOS and macOS builds stay green.
4. Use synthetic placeholder values in docs, comments, and tests (e.g. `example.com`, `192.168.1.10`, `host.tail1234.ts.net`, `/home/alice`).
5. For UI strings in `Conch/`, update `Conch/Localizable.xcstrings` (Simplified Chinese, English, Traditional Chinese) using `tools/add-strings.py` when adding localized copy.

## Licensing & CLA

By submitting a contribution, you agree that it may be distributed under the [GPL-3.0](LICENSE) license and that the maintainer may also relicense it (for example, to publish Conch on the App Store).

## Pull Request Process

- Push your branch and open a PR targeting `main`.
- Wait for `Desktop CI` to pass. For iOS/macOS changes, describe how you verified both targets (or trigger the build workflow on your fork).
