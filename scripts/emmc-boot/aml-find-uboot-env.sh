#!/bin/bash
# Adapted from devmfc aml-find-uboot-env.sh for OpenWrt (busybox-safe).
# READ-ONLY: probes candidate u-boot env offsets via fw_printenv CRC check.
# Echoes the first valid "<dev> <offset> <len> <secsize>" fw_env.config line.
#
# Requires fw_printenv (OpenWrt: apk add uboot-envtools).

command -v fw_printenv >/dev/null 2>&1 || {
	echo "fw_printenv missing. Install it first: apk add uboot-envtools" >&2
	exit 1
}

grep -l MMC /sys/bus/mmc/devices/*/type >/dev/null 2>&1 || {
	echo "No eMMC storage detected! u-boot env storage not available." >&2
	exit 1
}

MMC_DEV="/dev/"$(basename $(dirname $(grep -l MMC /sys/bus/mmc/devices/*/type | head -n1))/block/*)
soc="$(cat /sys/bus/soc/devices/soc0/soc_id 2>/dev/null)"

try_config() {
	local tmp res
	tmp="$(mktemp)"
	printf '%s\n' "$1" > "$tmp"
	# warning: no process substitution; newer fw_printenv versions fail on it
	fw_printenv -c "$tmp" bootcmd >/dev/null 2>&1
	res=$?
	rm -f "$tmp"
	return ${res}
}

# Candidate offsets ordered by SOC likelihood. S905X4 (SC2) tries the low
# offset 0x7400000 (116 MiB) first, then the newer-android 0x4f400000.
case "$soc" in
	*S905X4*|*S905W2*|*S905Y4*|*SC2*|*S4*)
		candidates="0x7400000 0x4f400000 0x4d400000" ;;
	*S905X2*|*S905X3*|*S922*|*G12*|*SM1*)
		candidates="0x4d400000 0x7400000 0x4f400000" ;;
	*S905*|*S912*|*GX*)
		candidates="0x27400000 0x4d400000 0x7400000" ;;
	*)
		candidates="0x7400000 0x4f400000 0x4d400000 0x27400000" ;;
esac

for off in ${candidates}; do
	cfg="${MMC_DEV} ${off} 0x10000 0x200"
	if try_config "${cfg}"; then
		echo "${cfg}"
		exit 0
	fi
done

echo "Could not find a valid u-boot environment storage location." >&2
echo "(soc_id=${soc:-unknown}, dev=${MMC_DEV})" >&2
exit 1