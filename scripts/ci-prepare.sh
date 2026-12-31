#!/usr/bin/env bash
# Codemagic step 1: pinned companions, toolchain, dualboot patch and layout check.
# Mirrors .github/workflows/macos-lab.yml (macos-26 arm64, Xcode 26.6, Python 3.14).
# Adapted for the 512 GB sheng: macOS lives in the 260 GiB `unixnu` GPT partition.
set -euo pipefail

DEVICE="$CM_BUILD_DIR"
cd "$DEVICE"

echo "=== Device source ==="
git rev-parse HEAD
git submodule update --init --recursive
df -h / || true
sysctl -n hw.ncpu hw.memsize 2>/dev/null || true

echo "=== Pinned companions (v1.1.2 configs/companion-pins.toml) ==="
clone_pinned() {
  local repo="$1" sha="$2" dir="$3" submodules="$4"
  if [ ! -d "$dir/.git" ]; then
    git clone --filter=blob:none "https://github.com/UniXNU/${repo}.git" "$dir"
  fi
  if ! git -C "$dir" checkout --detach "$sha" 2>/dev/null; then
    git -C "$dir" fetch origin "$sha"
    git -C "$dir" checkout --detach "$sha"
  fi
  if [ "$submodules" = "yes" ]; then
    git -C "$dir" submodule update --init --recursive
  fi
  echo "$repo: $(git -C "$dir" rev-parse HEAD)"
}
clone_pinned UniXNU      114d5fa7cfd0a8108a5c40e95dea0fd6c6aa1197 "$DEVICE/UniXNU"      yes
clone_pinned NativeMetal 2ff51c48d99817a3ae586108388e8a3af4cd219b "$DEVICE/NativeMetal" no
clone_pinned uefi-sheng  f8cd5789f33614fabee0901fbb512b050efbaa58  "$DEVICE/uefi-sheng"  no

echo "=== Xcode ==="
echo "macOS: $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
ls -d /Applications/Xcode*.app 2>/dev/null || echo "(no Xcode apps listed)"
XCODE_DEV=""
for candidate in /Applications/Xcode-26.6.app /Applications/Xcode_26.6.app; do
  if [ -d "$candidate/Contents/Developer" ]; then XCODE_DEV="$candidate/Contents/Developer"; break; fi
done
if [ -z "$XCODE_DEV" ]; then
  LATEST=$(ls -d /Applications/Xcode_26.*.app /Applications/Xcode-26.*.app 2>/dev/null | sort -V | tail -n 1 || true)
  [ -n "$LATEST" ] && XCODE_DEV="$LATEST/Contents/Developer"
fi
if [ -z "$XCODE_DEV" ] && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
  XCODE_DEV="/Applications/Xcode.app/Contents/Developer"
fi
[ -n "$XCODE_DEV" ] || { echo "No Xcode 26.x under /Applications" >&2; exit 1; }
echo "DEVELOPER_DIR=$XCODE_DEV"
echo "DEVELOPER_DIR=$XCODE_DEV" >> "$CM_ENV"
DEVELOPER_DIR="$XCODE_DEV" xcodebuild -version
DEVELOPER_DIR="$XCODE_DEV" xcrun --sdk iphoneos --show-sdk-version

echo "=== Build tools ==="
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1
brew install dtc llvm lld cmake mtools ninja bison pkgconf rustup unifdef openssl@3 zstd glslang

# ipsw fetches the AEA key for the encrypted root images (UniXNU/scripts/unixnu/ipsw.py
# calls `ipsw fw aea --key`). The blacktop/tap/ipsw cask is broken against current
# Homebrew ("invalid 'zap' stanza: wrong number of arguments"), so install the official
# prebuilt macOS arm64 binary directly from GitHub releases instead of the cask.
IPSW_VER="3.1.764"
IPSW_BIN_DIR="$DEVICE/.ci-bin"
mkdir -p "$IPSW_BIN_DIR"
curl -fL --retry 3 --retry-all-errors \
  "https://github.com/blacktop/ipsw/releases/download/v${IPSW_VER}/ipsw_${IPSW_VER}_macOS_arm64.tar.gz" \
  -o "$IPSW_BIN_DIR/ipsw.tar.gz"
tar -xzf "$IPSW_BIN_DIR/ipsw.tar.gz" -C "$IPSW_BIN_DIR"
IPSW_BIN="$(find "$IPSW_BIN_DIR" -maxdepth 2 -type f -name ipsw 2>/dev/null | head -n1 || true)"
[ -n "$IPSW_BIN" ] || { echo "ipsw binary not found after extraction" >&2; exit 1; }
chmod +x "$IPSW_BIN"
if [ "$IPSW_BIN" != "$IPSW_BIN_DIR/ipsw" ]; then
  ln -sf "$IPSW_BIN" "$IPSW_BIN_DIR/ipsw"
fi
ln -sf "$IPSW_BIN_DIR/ipsw" /usr/local/bin/ipsw 2>/dev/null || true
"$IPSW_BIN_DIR/ipsw" version

if ! python3 -c 'import tomllib' 2>/dev/null; then
  brew install python@3.14
  # Make the later steps' plain `python3` resolve to 3.14 as well (they need tomllib).
  mkdir -p "$DEVICE/.ci-bin"
  ln -sf "$(brew --prefix python@3.14)/bin/python3.14" "$DEVICE/.ci-bin/python3"
  PYTHON="$DEVICE/.ci-bin/python3"
else
  PYTHON="$(command -v python3)"
fi
"$PYTHON" -c 'import sys, tomllib; print("python", sys.version.split()[0], "tomllib OK")'
echo "PYTHON=$PYTHON" >> "$CM_ENV"

LLVM_PREFIX="$(brew --prefix llvm)"
LLD_PREFIX="$(brew --prefix lld)"
BISON_PREFIX="$(brew --prefix bison)"
TOOLCHAIN_DIR="$DEVICE/uefi-toolchain"
mkdir -p "$TOOLCHAIN_DIR"
for name in clang llvm-lib llvm-rc llvm-nm llvm-objcopy; do
  ln -sf "$LLVM_PREFIX/bin/$name" "$TOOLCHAIN_DIR/$name"
done
ln -sf "$LLD_PREFIX/bin/lld-link" "$TOOLCHAIN_DIR/lld-link"
{
  echo "CLANG_BIN=$TOOLCHAIN_DIR/"
  echo "NATIVE_METAL_DIR=$DEVICE/NativeMetal"
  echo "UNIXNU_NATIVEMETAL_DIR=$DEVICE/NativeMetal"
  echo "UNIXNU_ROOT=$DEVICE/UniXNU"
  echo "UNIXNU_IPSW_JOBS=16"
} >> "$CM_ENV"
RUSTUP_BIN="$(brew --prefix rustup)/bin"
EXTRA_PATH="$RUSTUP_BIN:$BISON_PREFIX/bin"
if [ -d "$DEVICE/.ci-bin" ]; then EXTRA_PATH="$DEVICE/.ci-bin:$EXTRA_PATH"; fi
echo "PATH=$EXTRA_PATH:$PATH" >> "$CM_ENV"

RUST_CHANNEL="stable"
if [ -f "$DEVICE/NativeMetal/rust-toolchain.toml" ]; then
  RUST_CHANNEL=$("$PYTHON" -c 'import tomllib,pathlib; print(tomllib.loads(pathlib.Path("NativeMetal/rust-toolchain.toml").read_text()).get("toolchain",{}).get("channel","stable"))')
fi
rustup toolchain install "$RUST_CHANNEL" --profile minimal --component rust-src
rustup default "$RUST_CHANNEL"

# Homebrew's rustup formula is keg-only and places its cargo/rustc/rustup proxies
# under $(brew --prefix rustup)/bin (NOT the standard $HOME/.cargo/bin), which is
# why the NativeMetal plugin build reported "cargo: missing". Add that directory
# to PATH and symlink the binaries onto the default Homebrew bin path.
RUSTUP_BIN="$(brew --prefix rustup)/bin"
export PATH="$RUSTUP_BIN:$PATH"
command -v cargo >/dev/null || { echo "FATAL: cargo not found under $RUSTUP_BIN" >&2; ls -la "$RUSTUP_BIN" || true; exit 1; }
command -v rustc >/dev/null || { echo "FATAL: rustc not found under $RUSTUP_BIN" >&2; exit 1; }
for b in cargo rustc rustup; do
  ln -sf "$RUSTUP_BIN/$b" "$(brew --prefix)/bin/$b" 2>/dev/null || true
done
cargo --version
rustc --version

echo "=== Dualboot patch and layout check ==="
"$PYTHON" scripts/apply-dualboot-patch.py
"$PYTHON" scripts/apply-dualboot-patch.py --verify
"$PYTHON" scripts/check-dualboot-layout.py
