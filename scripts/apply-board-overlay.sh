#!/usr/bin/env bash
# Apply the SC2 board overlay on top of the official OpenWrt kernel config, run
# olddefconfig, and verify EVERY overlay symbol survived (olddefconfig silently
# drops unknown / unsatisfied symbols — this guards against that).
#
# This is the maintainable, version-portable build path: the official config
# keeps the kmod ABI authoritative; config/sc2-board-overlay.config is the single
# source of truth for OUR board additions (SC2 drivers, cpufreq, reset, PWM,
# serial, BTF, OPENVFD). When bumping the kernel version, regenerate the official
# baseline and re-run this script — no full-config snapshot to drift.
#
# Usage:
#   scripts/apply-board-overlay.sh <kernel-tree> <toolchain-bin-dir> [baseline-config]
#     baseline-config defaults to <kernel-tree>/.config.target (official OpenWrt
#     target config produced during kernel preparation).
#
# After this succeeds, build with:
#   env -u LD_LIBRARY_PATH PATH="<tc-bin>:$PATH" STAGING_DIR="<tc>" \
#     make ARCH=arm64 CROSS_COMPILE=aarch64-openwrt-linux-musl- LOCALVERSION= \
#     -j"$(nproc)" Image dtbs modules
set -euo pipefail

K=${1:?usage: apply-board-overlay.sh <kernel-tree> <toolchain-bin-dir> [baseline-config]}
TCBIN=${2:?usage: apply-board-overlay.sh <kernel-tree> <toolchain-bin-dir> [baseline-config]}
HERE=$(cd "$(dirname "$0")" && pwd)
FRAG="$HERE/../config/sc2-board-overlay.config"
BASE=${3:-$K/.config.target}
SC="$K/scripts/config"

[ -f "$FRAG" ] || { echo "ERROR: missing overlay $FRAG" >&2; exit 1; }
[ -f "$BASE" ] || { echo "ERROR: missing baseline $BASE" >&2; exit 1; }
[ -x "$SC" ]   || { echo "ERROR: missing $SC" >&2; exit 1; }

cp "$BASE" "$K/.config"

apply_line() {
    local line=$1 sym val
    case "$line" in
        "# CONFIG_"*" is not set")
            sym=$(printf '%s' "$line" | sed -E 's/^# (CONFIG_[A-Z0-9_]+) is not set/\1/')
            "$SC" --file "$K/.config" --disable "${sym#CONFIG_}" ;;
        CONFIG_*=y) sym=${line%%=*}; "$SC" --file "$K/.config" --enable "${sym#CONFIG_}" ;;
        CONFIG_*=m) sym=${line%%=*}; "$SC" --file "$K/.config" --module "${sym#CONFIG_}" ;;
        CONFIG_*=*) sym=${line%%=*}; val=${line#*=}; "$SC" --file "$K/.config" --set-val "${sym#CONFIG_}" "$val" ;;
        *) : ;;  # comments / blanks
    esac
}

while IFS= read -r line; do apply_line "$line"; done < "$FRAG"

cd "$K"
env -u LD_LIBRARY_PATH PATH="$TCBIN:$PATH" STAGING_DIR="$(dirname "$TCBIN")" \
    make ARCH=arm64 CROSS_COMPILE=aarch64-openwrt-linux-musl- LOCALVERSION= \
    olddefconfig </dev/null

# Verify every enabled overlay symbol survived with the requested value.
drop=0
while IFS= read -r line; do
    case "$line" in
        CONFIG_*=y|CONFIG_*=m)
            sym=${line%%=*}; want=${line#*=}
            got=$(grep -E "^${sym}=" "$K/.config" | head -1 || true)
            if [ "$got" != "${sym}=${want}" ]; then
                echo "DROP: want ${sym}=${want} got[${got:-absent}]" >&2
                drop=$((drop+1))
            fi ;;
    esac
done < "$FRAG"

echo "overlay symbols dropped/changed: $drop"
if [ "$drop" -ne 0 ]; then
    echo "FAIL: fix the missing dependencies in config/sc2-board-overlay.config" >&2
    exit 1
fi
echo "OK: board overlay applied to $K/.config; all symbols survived."