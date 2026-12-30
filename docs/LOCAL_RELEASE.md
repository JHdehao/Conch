# Local release build

`tools/release-local.sh` builds the GitHub Release artifacts on the local machine (and optional SSH builders) and uploads them to GitHub with `gh`. It does not rely on GitHub Actions.

```bash
tools/release-local.sh v0.2.1              # build all configured platforms + publish
tools/release-local.sh v0.2.1 --no-publish # build and verify SHA256SUMS.txt only
tools/release-local.sh v0.2.1 --skip-ios   # skip the iOS IPA
tools/release-local.sh v0.2.1 --skip-mac   # skip macOS desktop + macOS app (needs MAC_HOST)
```

The script builds from the current working tree (including uncommitted changes) and writes artifacts to `build/release-local/<tag>/`:

| Platform | Built on | Output |
| --- | --- | --- |
| Linux x86_64 desktop | this machine (Rust) | `conch-rune-linux-x86_64.tar.gz` |
| iOS unsigned release | this machine (`tools/linux-build.sh`, Swift + xtool, no Mac) | `Conch-unsigned.ipa` |
| macOS arm64 / x86_64 desktop | optional `MAC_HOST` over SSH | `conch-rune-macos-{aarch64,x86_64}.tar.gz` |
| macOS arm64 app | optional `MAC_HOST` (Xcode) | `Conch-macOS-arm64.zip` |
| Windows x86_64 desktop | optional `WINDOWS_HOST` | `conch-rune-windows-x86_64.zip` |
| Linux aarch64 desktop | optional `LINUX_ARM64_HOST` | `conch-rune-linux-aarch64.tar.gz` |

After building, the script writes `SHA256SUMS.txt`, then runs `gh release upload <tag> ... --clobber` (or `gh release create` when the release does not exist yet). The target commit must already be pushed so the release points at the right revision.

## iOS build on Linux (no Mac)

`tools/linux-build.sh` compiles `Conch.xcodeproj`'s Swift sources for `arm64-apple-ios` with SwiftPM + the Xcode SDK via xtool, then assembles an unsigned `Conch-unsigned.ipa` (app + `ConchWidgets.appex` + `PDFium` + `Tailscale`). Root `Info.plist`, app icons, the Metal shader and SwiftPM resource bundles that normally come from Xcode are taken from `tools/linux/cache/` (see `tools/linux/refresh-cache.sh`; only needed when `Conch/Assets.xcassets` or `Package.resolved` changes).

```bash
tools/linux-build.sh --version 0.2.1 --build 47 -o build/release-local/v0.2.1/Conch-unsigned.ipa
```

Environment (override if your toolchain lives elsewhere):

- `SWIFT_ENV` — script that sets up Swift 6.2.3 + xtool (default `~/data/sdk/swift/env.sh`)
- `SWIFT_SDKS` — directory containing `darwin.artifactbundle` with the iPhoneOS SDK (default `~/data/sdk/swift-sdks`)
- `SPM_MIRRORS` — optional SwiftPM mirror directory (default `~/data/sdk/spm-mirrors`)

Release builds compile files in parallel across all cores by default (whole-module optimization is off; ~2.5 min on 16 cores). Set `SWIFT_RELEASE_WMO=1` to match Xcode's whole-module optimization instead (single-core, ~7 min). Incremental builds reuse `build/linux/pkg/`.

Private/optional components are detected, never required: `vendor/kernarium` + the `KRuntime`/`KosmicKrisp`/`MesaEGL`/`MesaGallium` frameworks (Linux VM runtime on iOS), `Frameworks/ConchWDA.xcframework` (iPhone WDA remote tools) and `Frameworks/Sculta` (3D engine). Without them the corresponding Swift code is compiled out and the IPA matches what the public Xcode build produces.

The Linux build does not produce a `.dSYM` bundle. If `Conch/Models/Host.swift` changes, regenerate `tools/linux/generated/Host.swift` with `tools/linux/expand-models.sh` (needs `MAC=user@host` of a Mac with Xcode, only to run the SwiftData macro expansion).

## macOS desktop + macOS app (optional)

These still need a Mac with Rust (`aarch64-apple-darwin`, `x86_64-apple-darwin`), Xcode and the `MetalToolchain` component (`xcodebuild -downloadComponent MetalToolchain`). Set `MAC_HOST` to use them; otherwise they are skipped.

## Requirements

- Linux builder: `cargo`, `git`, `gh` (logged in), `ssh`, `zip`, `unzip`, and the Swift 6.2.3 + xtool toolchain described above.
- Put local-only settings in `~/.config/conch/release-local.env`, for example:

```bash
MAC_HOST=my-mac
# WINDOWS_HOST=my-windows
# LINUX_ARM64_HOST=my-arm64-linux
```

The script never embeds host names or credentials in the repository.
