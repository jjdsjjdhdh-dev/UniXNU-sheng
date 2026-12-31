#!/usr/bin/env bash
# Codemagic step 2: build macOS 27.3 (26C5035r) images and the complete root storage.
# Equivalent to .github/workflows/macos-lab.yml with page_size=16k, ram=12gb, root_storage=true.
# Target geometry: unixnu sda30 (60427008..128584447), macOS data_gib=241.
set -euo pipefail

# Ensure the Rust toolchain (installed in the previous step) is on PATH for the
# NativeMetal plugin build. Homebrew's rustup is keg-only, so the proxies live
# under $(brew --prefix rustup)/bin. Belt-and-braces with the Homebrew bin symlinks.
export PATH="$(brew --prefix rustup)/bin:$PATH"

DEVICE="$CM_BUILD_DIR"
CORE="$DEVICE/UniXNU"
WORK="$CORE/out/sheng/macos-27.3-26C5035r/sheng_macos"
PYTHON="${PYTHON:-python3}"
export UNIXNU_ROOT="$CORE"
export UNIXNU_UNIQUE_CHIP_ID="${UNIXNU_UNIQUE_CHIP_ID:-}"
export UNIXNU_DATA_GIB="${UNIXNU_DATA_GIB:-241}"
# Refuse the official default seed: a shared 00000001 collides across devices and
# gets the Apple ID locked. A unique per-device seed is required (see codemagic.yaml).
if [ -z "$UNIXNU_UNIQUE_CHIP_ID" ] || [ "$UNIXNU_UNIQUE_CHIP_ID" = "00000001" ]; then
  echo "FATAL: UNIXNU_UNIQUE_CHIP_ID must be a unique per-device seed, not the default 00000001" >&2
  exit 1
fi
if [ "$UNIXNU_DATA_GIB" != "241" ]; then
  echo "FATAL: this 512GB dualboot build expects UNIXNU_DATA_GIB=241, got '$UNIXNU_DATA_GIB'" >&2
  exit 1
fi
: "${UNIXNU_LAB_PASSWORD:?UNIXNU_LAB_PASSWORD must be set (prepare-macos-install.py refuses to run without it)}"
export UNIXNU_LAB_PASSWORD

echo "=== Build target ==="
echo "UniXNU:       $CORE"
echo "Device:       $DEVICE"
echo "Work dir:     $WORK"
echo "macOS data:   ${UNIXNU_DATA_GIB} GiB"
echo "Chip ID seed: ${UNIXNU_UNIQUE_CHIP_ID}"
df -h / || true

echo "=== defconfig + fetch ==="
cd "$CORE"
./unixnu defconfig sheng_macos_defconfig -D "$DEVICE" --os macos-27
./unixnu fetch --os macos-27

echo "=== prepare fresh macOS Data seed and signed root windows ==="
"$PYTHON" "$DEVICE/scripts/prepare-macos-install.py"

# Keep the already-installed Data seed/identity. This one-off payload rebuild
# must not rotate the Data UUID or Apple ID / AKS identity of the tablet.
if [ -f "$DEVICE/dpfix/data.dbr" ]; then
  cp "$DEVICE/dpfix/data.dbr" "$WORK/runtime/data.dbr"
  echo "Using preserved Data seed: $(shasum -a 256 "$WORK/runtime/data.dbr" | awk '{print $1}')"
else
  echo "FATAL: dpfix/data.dbr (installed Data seed) is missing" >&2
  exit 1
fi

echo "=== package boot / payload / kernel (12 GB RAM, 16 KiB pages, NativeMetal) ==="
cd "$DEVICE"
scripts/package.sh \
  --os macos-27 \
  --page-size 16k \
  --ram 12gb \
  --gpu-backend native \
  --unixnu "$CORE" \
  --uefi "$DEVICE/uefi-sheng"

if [ "${DP_FIX_ONLY:-0}" = "1" ]; then
  echo "=== DP fix build: skipping root storage (existing macOS Data is preserved) ==="
  ls -l "$WORK/boot/" "$WORK/payload/payload.img" "$WORK/kernel/kernel.macho" "$WORK/runtime/data.dbr"
  exit 0
fi

echo "=== build root storage (verified root windows) ==="
df -h / || true
cd "$CORE"
# Official build guide recommends a dry run before the large userdata step.
./unixnu build userdata -D "$DEVICE" --os macos-27 --dry-run
"$PYTHON" - <<'PY'
import os, subprocess, sys
sys.path.insert(0, 'scripts')
from unixnu.cli import parser
from unixnu.config import Context
device = os.environ['CM_BUILD_DIR']
ctx = Context(parser().parse_args(['build', 'userdata', '-D', device, '--os', 'macos-27']))
objects = []
for window in ctx.board['userdata']['windows']:
    name = window['name']
    objects += ['--object', f'{name}.vroot={ctx.tree}/build/verified-root-{name}/hashes.bin']
subprocess.run(['./unixnu', 'build', 'userdata', '--os', 'macos-27', *objects], check=True)
PY
echo "=== root storage done ==="
df -h / || true

echo "=== built files ==="
ls -l "$WORK/boot/" "$WORK/payload/payload.img" "$WORK/userdata/"
