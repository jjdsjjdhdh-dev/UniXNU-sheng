#!/usr/bin/env bash
# Codemagic step 3: stage artifacts and run the final fail-closed layout verification.
# Target device (512 GB, measured with TWRP, 4096-byte LBAs):
#   sda29 userdata (Android) : 3094592 .. 60427007    DO NOT WRITE
#   sda30 unixnu   (macOS)   : 60427008 .. 128584447  (260 GiB), data_gib=241
set -euo pipefail

DEVICE="$CM_BUILD_DIR"
WORK="$DEVICE/UniXNU/out/sheng/macos-27.3-26C5035r/sheng_macos"
OUT="$DEVICE/artifacts"
PYTHON="${PYTHON:-python3}"
mkdir -p "$OUT"

cp "$WORK"/boot/boot*.img "$WORK/payload/payload.img" "$WORK/kernel/kernel.macho" \
   "$WORK/package.manifest.json" "$OUT/"
[ -f "$WORK/runtime/data.dbr" ] && cp "$WORK/runtime/data.dbr" "$OUT/"

if [ "${DP_FIX_ONLY:-0}" = "1" ]; then
  echo "=== DP fix build: root storage was intentionally not rebuilt ==="
  if [ ! -f "$WORK/payload/payload.img" ]; then
    echo "FAIL: payload.img missing after DP fix build" >&2
    exit 1
  fi
  cd "$OUT"
  files=$(find . -maxdepth 1 -type f ! -name SHA256SUMS -print)
  shasum -a 256 $files > SHA256SUMS
  echo "=== artifacts ==="
  ls -lh "$OUT"
  echo "=== SHA256SUMS ==="
  cat SHA256SUMS
  exit 0
fi

if [ -f "$WORK/userdata/userdata-root.img" ]; then
  cp "$WORK/userdata/userdata-root.json" "$OUT/"
  echo "=== compressing root image (sparse, zstd -3) ==="
  ls -lh "$WORK/userdata/userdata-root.img"
  zstd -T0 -3 --sparse "$WORK/userdata/userdata-root.img" -o "$OUT/userdata-root.img.zst"
  # The uncompressed sparse image is only needed on the build machine; keep the
  # compressed copy as the downloadable artifact and reclaim the disk space.
  rm -f "$WORK/userdata/userdata-root.img"
else
  echo "FAIL: root storage image missing; root_storage must be enabled" >&2
  exit 1
fi

IMAGE_BYTES=$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["image_bytes"])' "$OUT/userdata-root.json")
echo "real root image_bytes = $IMAGE_BYTES"
"$PYTHON" "$DEVICE/scripts/check-dualboot-layout.py" \
  --root-image-bytes "$IMAGE_BYTES" \
  --report "$OUT/LAYOUT-REPORT.json"

cd "$OUT"
files=$(find . -maxdepth 1 -type f ! -name SHA256SUMS -print)
shasum -a 256 $files > SHA256SUMS
cat > BUILD-REPORT.txt <<EOF
UniXNU-sheng v1.1.2 / macOS 27.3 26C5035r dual-system rebuild
Branch: main (512GB target, built on Codemagic Mac mini M2)
Page size: 16k (16K CPU / 4K GPU hybrid), RAM target: 12gb, GPU backend: native (NativeMetal)

Device layout (measured, 4096-byte LBAs):
  sda29 userdata (ANDROID) : 3094592 .. 60427007   DO NOT WRITE
  sda30 unixnu   (macOS)   : 60427008 .. 128584447 (260 GiB)

Build customisations versus the stock v1.1.2 tag:
  board.toml [userdata]                  -> real unixnu geometry above
  board.toml macOS data_gib              -> 241 (official auto_gib for 260 GiB)
  drivers/ShengUfs/RootLayout.h wanted[] -> "unixnu" (patched by scripts/apply-dualboot-patch.py)
  macOS kernel_args / other sources      -> UNCHANGED

WARNING: userdata-root.json contains a HARDCODED flash_command
         "fastboot flash userdata ...". It is WRONG for this dual-system device.
         Never run it. The macOS root image belongs to the unixnu (sda30) partition.
         The official dual-system partition guide says the same: "the default build
         command may still target Android's userdata. Image-builder and UFS-driver
         configuration remain separate tasks" (unixnu.com/porting/dual-system-partition).

This build produced images only. No flashing has been performed.
EOF
echo "=== artifacts ==="
ls -lh "$OUT"
df -h / || true
echo "=== SHA256SUMS ==="
cat SHA256SUMS
