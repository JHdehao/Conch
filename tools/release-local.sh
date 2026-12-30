#!/usr/bin/env bash
# Build Conch release artifacts locally and publish them to a GitHub Release.
#
# Replaces the cloud-only path in .github/workflows/release.yml:
#   Linux desktop (x86_64)      -> built on this machine (cargo)
#   iOS unsigned IPA            -> built on this machine (tools/linux-build.sh: Swift + xtool, no Mac)
#   macOS desktop + macOS app   -> optional, built over SSH on MAC_HOST (macOS + Xcode + Rust)
#   Windows desktop (optional)  -> built over SSH on WINDOWS_HOST (Rust + Git Bash)
#   Linux arm64 desktop (opt.)  -> built over SSH on LINUX_ARM64_HOST (aarch64 Linux + Rust)
#
# Usage: tools/release-local.sh v0.2.1 [--no-publish] [--skip-ios] [--skip-mac]
# Env:
#   MAC_HOST            optional ssh host alias of the macOS builder (macOS desktop + macOS app only)
#   WINDOWS_HOST        optional ssh host alias of a Windows builder with Rust + Git Bash
#   LINUX_ARM64_HOST    optional ssh host alias of an aarch64 Linux builder with Rust
#   BUILD_NUMBER        optional integer build number (default: git rev-list --count HEAD)
#   DIST                output dir (default: build/release-local/<tag>)
#   SWIFT_ENV / SWIFT_SDKS / SPM_MIRRORS  passed through to tools/linux-build.sh
#   ~/.config/conch/release-local.env is sourced when present (e.g. MAC_HOST=...)
#
# Every artifact is compiled from the current working tree (uncommitted changes
# included), checked into DIST, hashed into SHA256SUMS.txt, then uploaded with gh.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

TAG=${1:-}
if [ -z "$TAG" ] || [[ "$TAG" == -* ]]; then
  sed -n '2,22p' "$0" >&2
  exit 2
fi
shift
PUBLISH=1
SKIP_MAC=0
SKIP_IOS=0
for arg in "$@"; do
  case "$arg" in
    --no-publish) PUBLISH=0 ;;
    --skip-mac) SKIP_MAC=1 ;;
    --skip-ios|--skip-apple) SKIP_IOS=1 ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [ -f "$HOME/.config/conch/release-local.env" ]; then
  # shellcheck disable=SC1091
  . "$HOME/.config/conch/release-local.env"
fi

VERSION=${TAG#v}
SHORT=$(git rev-parse --short=7 HEAD)
DIRTY=$(git diff --quiet HEAD -- . && echo "" || echo "+")
BUILD_NUMBER=${BUILD_NUMBER:-$(git rev-list --count HEAD)}
DIST=${DIST:-$ROOT/build/release-local/$TAG}
mkdir -p "$DIST"
echo "== Conch local release $TAG (version $VERSION, commit ${SHORT}${DIRTY}, build $BUILD_NUMBER)"
echo "== output: $DIST"

# ---- Linux x86_64 desktop (native) -----------------------------------------
if [ "$(uname -s)-$(uname -m)" = "Linux-x86_64" ]; then
  echo "== [linux-x86_64] cargo build --release"
  (cd desktop && cargo build --release --locked --target x86_64-unknown-linux-gnu)
  pkg="$DIST/.pkg-linux-x86_64"
  rm -rf "$pkg" && mkdir -p "$pkg"
  cp desktop/target/x86_64-unknown-linux-gnu/release/conch-rune "$pkg/conch-rune"
  tar -C "$pkg" -czf "$DIST/conch-rune-linux-x86_64.tar.gz" conch-rune
  rm -rf "$pkg"
else
  echo "!! not on Linux x86_64: skipping native Linux desktop build" >&2
fi

# ---- iOS unsigned IPA (this machine: Swift 6.2.3 + xtool, no Mac) ----------
if [ "$SKIP_IOS" = 0 ]; then
  echo "== [ios] tools/linux-build.sh --version $VERSION --build $BUILD_NUMBER"
  tools/linux-build.sh --version "$VERSION" --build "$BUILD_NUMBER" -o "$DIST/Conch-unsigned.ipa"
else
  echo "-- --skip-ios: skipping iOS build" >&2
fi

# ---- macOS desktop + macOS app (optional, remote Mac over SSH) --------------
if [ "$SKIP_MAC" = 0 ] && [ -n "${MAC_HOST:-}" ]; then
  REMOTE_DIR=${MAC_REMOTE_DIR:-/tmp/conch-release-$TAG}
  echo "== [mac] syncing working tree to $MAC_HOST:$REMOTE_DIR"
  ssh -o BatchMode=yes "$MAC_HOST" "rm -rf '$REMOTE_DIR' && mkdir -p '$REMOTE_DIR/src'"
  tar czf - --exclude=.git --exclude=./desktop/target --exclude=./build . \
    | ssh -o BatchMode=yes "$MAC_HOST" "tar xzf - -C '$REMOTE_DIR/src'"

  REMOTE_SCRIPT=$(cat <<'REMOTE'
set -euo pipefail
cd "$REMOTE_DIR/src"
OUT="$REMOTE_DIR/out"
mkdir -p "$OUT"

# macOS desktop (arm64 + x86_64)
(
    cd desktop
    export CARGO_TARGET_DIR="$REMOTE_DIR/cargo-target"
    for triple in aarch64-apple-darwin x86_64-apple-darwin; do
      echo "== [mac] cargo build $triple"
      cargo build --release --locked --target "$triple"
    done
    tar -C "$CARGO_TARGET_DIR/aarch64-apple-darwin/release" -czf "$OUT/conch-rune-macos-aarch64.tar.gz" conch-rune
    tar -C "$CARGO_TARGET_DIR/x86_64-apple-darwin/release" -czf "$OUT/conch-rune-macos-x86_64.tar.gz" conch-rune
)
rm -rf "$REMOTE_DIR/cargo-target"

# macOS unsigned Release app (arm64)
echo "== [mac] xcodebuild macOS"
xcodebuild -project Conch.xcodeproj -scheme Conch -configuration Release \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  CONCH_COMMIT="$SHORT" \
  -derivedDataPath "$REMOTE_DIR/dd-macos" \
  -destination 'generic/platform=macOS' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  -skipPackageUpdates -skipPackagePluginValidation -skipMacroValidation \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build > "$REMOTE_DIR/macos-build.log" 2>&1 || { tail -40 "$REMOTE_DIR/macos-build.log"; exit 1; }
MAPP="$REMOTE_DIR/dd-macos/Build/Products/Release/Conch.app"
test -d "$MAPP"
ditto -c -k --sequesterRsrc --keepParent "$MAPP" "$OUT/Conch-macOS-arm64.zip"
rm -rf "$REMOTE_DIR/dd-macos"
ls -lh "$OUT"
REMOTE
)
  ssh -o BatchMode=yes "$MAC_HOST" \
    "REMOTE_DIR='$REMOTE_DIR' VERSION='$VERSION' BUILD_NUMBER='$BUILD_NUMBER' SHORT='$SHORT' bash -s" <<<"$REMOTE_SCRIPT"

  echo "== [mac] fetching artifacts"
  tar czf - -C "$REMOTE_DIR/out" . | tar xzf - -C "$DIST"
  ssh -o BatchMode=yes "$MAC_HOST" "rm -rf '$REMOTE_DIR'" || true
elif [ "$SKIP_MAC" = 0 ]; then
  echo "-- MAC_HOST not set; skipping macOS desktop + macOS app (iOS is built locally above)" >&2
fi

# ---- Optional remote builders ----------------------------------------------
if [ -n "${WINDOWS_HOST:-}" ]; then
  echo "== [windows] syncing working tree to $WINDOWS_HOST"
  REMOTE_WIN=${WIN_REMOTE_DIR:-conch-release-$TAG}
  # Git Bash on the Windows host. Requires rustup/cargo in PATH.
  ssh -o BatchMode=yes "$WINDOWS_HOST" "rm -rf '$REMOTE_WIN' && mkdir -p '$REMOTE_WIN/src'"
  tar czf - --exclude=.git --exclude=./desktop/target --exclude=./build . \
    | ssh -o BatchMode=yes "$WINDOWS_HOST" "tar xzf - -C '$REMOTE_WIN/src'"
  ssh -o BatchMode=yes "$WINDOWS_HOST" "bash -lc 'set -euo pipefail; cd \"$REMOTE_WIN/src/desktop\"; cargo build --release --locked --target x86_64-pc-windows-msvc; mkdir -p \"$REMOTE_WIN/out\"; cp target/x86_64-pc-windows-msvc/release/conch-rune.exe \"$REMOTE_WIN/out/\"; cd \"$REMOTE_WIN/out\" && powershell -NoProfile -Command \"Compress-Archive -Path conch-rune.exe -DestinationPath conch-rune-windows-x86_64.zip -Force\"'"
  scp -q "$WINDOWS_HOST:$REMOTE_WIN/out/conch-rune-windows-x86_64.zip" "$DIST/"
  ssh -o BatchMode=yes "$WINDOWS_HOST" "rm -rf '$REMOTE_WIN'" || true
else
  echo "-- WINDOWS_HOST not set; skipping Windows desktop build" >&2
fi

if [ -n "${LINUX_ARM64_HOST:-}" ]; then
  echo "== [linux-aarch64] syncing working tree to $LINUX_ARM64_HOST"
  REMOTE_ARM=${ARM_REMOTE_DIR:-/tmp/conch-release-$TAG}
  ssh -o BatchMode=yes "$LINUX_ARM64_HOST" "rm -rf '$REMOTE_ARM' && mkdir -p '$REMOTE_ARM/src'"
  tar czf - --exclude=.git --exclude=./desktop/target --exclude=./build . \
    | ssh -o BatchMode=yes "$LINUX_ARM64_HOST" "tar xzf - -C '$REMOTE_ARM/src'"
  ssh -o BatchMode=yes "$LINUX_ARM64_HOST" "bash -lc 'set -euo pipefail; cd \"$REMOTE_ARM/src/desktop\"; cargo build --release --locked --target aarch64-unknown-linux-gnu; mkdir -p \"$REMOTE_ARM/out\"; cp target/aarch64-unknown-linux-gnu/release/conch-rune \"$REMOTE_ARM/out/\"'"
  ssh -o BatchMode=yes "$LINUX_ARM64_HOST" "tar czf - -C '$REMOTE_ARM/out' ." | tar xzf - -C "$DIST"
  mv "$DIST/conch-rune" "$DIST/.conch-rune-arm64"
  tar -C "$DIST" -czf "$DIST/conch-rune-linux-aarch64.tar.gz" .conch-rune-arm64 --transform 's#^\\.conch-rune-arm64#conch-rune#'
  rm -f "$DIST/.conch-rune-arm64"
  ssh -o BatchMode=yes "$LINUX_ARM64_HOST" "rm -rf '$REMOTE_ARM'" || true
else
  echo "-- LINUX_ARM64_HOST not set; skipping Linux aarch64 desktop build" >&2
fi

# ---- Checksums + publish ---------------------------------------------------
( cd "$DIST" && rm -f SHA256SUMS.txt && shopt -s nullglob && files=(conch-rune-* Conch-*) && [ ${#files[@]} -gt 0 ] && sha256sum "${files[@]}" > SHA256SUMS.txt )
echo "== artifacts in $DIST"
ls -lh "$DIST"

if [ "$PUBLISH" = 0 ]; then
  echo "== --no-publish: not uploading"
  exit 0
fi

mapfile -t FILES < <(cd "$DIST" && shopt -s nullglob && printf '%s\n' conch-rune-* Conch-* SHA256SUMS.txt)
if [ ${#FILES[@]} -eq 0 ]; then echo "no artifacts to publish" >&2; exit 1; fi
if gh release view "$TAG" >/dev/null 2>&1; then
  echo "== uploading to existing release $TAG"
  (cd "$DIST" && gh release upload "$TAG" "${FILES[@]}" --clobber)
else
  echo "== creating release $TAG"
  (cd "$DIST" && gh release create "$TAG" "${FILES[@]}" --title "Conch $TAG" --generate-notes)
fi
echo "== published $TAG"
