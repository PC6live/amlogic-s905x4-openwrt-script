#!/bin/bash
# READ-ONLY eMMC boot diagnosis for our OpenWrt (S905X4 / Vontar X4).
# Gathers everything needed to decide: multiboot-env-only fix vs devmfc re-install.
#
# SAFETY:
#   - The ONLY system change is installing uboot-envtools (userspace pkg on the
#     running USB rootfs) so fw_printenv exists. Reversible: apk del uboot-envtools.
#   - NO fw_setenv. NO writes to eMMC. NO partition changes. NO boot config edits.
#   - eMMC boot partition is mounted READ-ONLY only.
#
# Run from a USB-booted our-OpenWrt shell:  bash probe-emmc-boot.sh
# Bundled helpers expected in the same dir: aml-find-uboot-env.sh, aml-part.sh

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="/tmp/emmc-boot-probe.txt"

log() { echo "$@" | tee -a "$OUT"; }
run() { log "\$ $*"; "$@" 2>&1 | tee -a "$OUT"; log ""; }

: > "$OUT"
log "===== eMMC boot read-only probe  $(date) ====="
log ""

# --- 0. tooling (only benign change: install fw_printenv/fw_setenv) ---
if ! command -v fw_printenv >/dev/null 2>&1; then
	log "fw_printenv missing -> installing uboot-envtools (USB rootfs only)"
	if command -v apk >/dev/null 2>&1; then
		apk add uboot-envtools 2>&1 | tee -a "$OUT"
	elif command -v opkg >/dev/null 2>&1; then
		opkg update 2>&1 | tee -a "$OUT"; opkg install uboot-envtools 2>&1 | tee -a "$OUT"
	else
		log "ERROR: no apk/opkg; cannot install uboot-envtools"; exit 1
	fi
	log ""
fi
command -v fw_printenv >/dev/null 2>&1 || { log "ERROR: fw_printenv still missing"; exit 1; }

# --- 1. platform identity ---
log "----- platform -----"
run cat /sys/bus/soc/devices/soc0/soc_id
run uname -a
log "current kernel cmdline (USB boot):"; run cat /proc/cmdline
log "mmc device types:"; run sh -c 'for f in /sys/bus/mmc/devices/*/type; do echo "$f = $(cat "$f")"; done'

# --- 2. locate u-boot env storage (read-only CRC probe) ---
log "----- u-boot env location -----"
ENVCFG="$(bash "$HERE/aml-find-uboot-env.sh" 2>>"$OUT")"
if [ -n "$ENVCFG" ]; then
	log "FOUND env config: $ENVCFG"
	printf '%s\n' "$ENVCFG" > /tmp/fw_env.probe
	log ""
	log "----- full u-boot environment (read-only) -----"
	fw_printenv -c /tmp/fw_env.probe 2>&1 | tee -a "$OUT"
	log ""
	log "----- key boot vars -----"
	for v in bootcmd cmd_boot_org default_boot_order boot_script_order boot_emmc_parts ab bootfromnand bootfromsd bootfromrecovery onetime_boot_order; do
		val="$(fw_printenv -c /tmp/fw_env.probe -n "$v" 2>/dev/null)"
		log "$v = ${val:-<unset>}"
	done
else
	log "WARNING: no valid env location found (env may be overwritten by ophub install)."
	log "fw_printenv with default config:"; fw_printenv 2>&1 | tee -a "$OUT"
fi
log ""

# --- 3. eMMC block layout (read-only) ---
log "----- eMMC block layout -----"
EMMC="/dev/"$(basename $(dirname $(grep -l MMC /sys/bus/mmc/devices/*/type | head -n1))/block/*)
log "eMMC disk = $EMMC"
run lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT "$EMMC"
if command -v parted >/dev/null 2>&1; then run parted -s "$EMMC" unit MiB print; fi
run sh -c "cat /sys/block/$(basename "$EMMC")/size"

# --- 4. Amlogic MPT (factory partition table) dump (read-only) ---
log "----- Amlogic MPT (factory) -----"
if [ -f "$HERE/aml-part.sh" ]; then
	bash "$HERE/aml-part.sh" "$EMMC" 2>&1 | tee -a "$OUT"
	log ""
	log "super partition lookup:"; bash "$HERE/aml-part.sh" "$EMMC" super 2>&1 | tee -a "$OUT"
else
	log "(aml-part.sh not bundled)"
fi
log ""

# --- 5. eMMC boot partition contents (READ-ONLY mount) ---
log "----- eMMC boot partition (p1) contents, read-only -----"
MP="/tmp/emmc-boot-ro"
mkdir -p "$MP"
if mount -o ro "${EMMC}p1" "$MP" 2>>"$OUT"; then
	run ls -la "$MP"
	log "boot.config:"; run cat "$MP/boot.config"
	log "box-config present:"; run ls -la "$MP/box-config"
	log "has bootscript? "; [ -f "$MP/bootscript" ] && log "YES bootscript" || log "NO bootscript"
	log "has vmlinuz? "; run sh -c "ls -la '$MP'/vmlinuz* 2>/dev/null"
	log "dtb dir:"; run sh -c "ls -la '$MP'/dtb*/amlogic/ 2>/dev/null | head"
	umount "$MP" 2>/dev/null
else
	log "could not mount ${EMMC}p1 read-only (maybe not FAT32 / ophub layout differs)"
fi
log ""

log "===== probe complete. output saved to $OUT ====="
log "NO writes were made to u-boot env or eMMC."