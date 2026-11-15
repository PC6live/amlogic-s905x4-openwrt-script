#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# Adapted from devmfc aml-multiboot-setup.sh for our OpenWrt (S905X4 / Vontar X4).
# Persists a 'boot order' multiboot bootcmd into the FACTORY u-boot environment so
# the box boots our bootscript from eMMC on plain power-on (no reset button),
# WITHOUT replacing u-boot.
#
# !!! USER-DRIVEN. This WRITES the u-boot env (small soft-brick risk). !!!
# !!! Assistant prepares only; the user runs this from a USB-booted shell. !!!
#
# Changes vs devmfc original:
#   - apt-get libubootenv-tool  ->  apk/opkg uboot-envtools
#   - /usr/lib/u-boot-meson64/aml-find-uboot-env.sh  ->  bundled ./aml-find-uboot-env.sh
#   - all fw_setenv boot-order logic kept IDENTICAL (proven on S905X4)
#
# Bundled helpers expected in same dir: aml-find-uboot-env.sh
# Run:  bash aml-multiboot-setup.sh

set -Eeu
HERE="$(cd "$(dirname "$0")" && pwd)"

DEFAULT_BOOT_ORDER="sd usb emmc org"
BOOT_SCRIPT_ORDER="bootscript cfgload s905_autoscript boot.scr "

exit_with_message() {
	local errmsg=${1:-'Error occured, exitting...'}
	echo -e "[Error]\n$errmsg"
	exit 1
}

echo "Setup multiboot. This reconfigures the bootloader environment to use a 'boot order'"
echo "to load boot scripts. Default boot order: 1.sd 2.usb 3.emmc 4.original boot."
echo
echo "This CHANGES your bootloader environment. There is always a small risk to 'brick'"
echo "the box. If you lack the tools/image/knowledge to unbrick (Amlogic USB burning tool),"
echo "reconsider. devmfc reports never bricking a box with this; ymmv."
read -p "Are you sure to proceed? y/N " answer
if [[ ! ${answer} =~ ^[yY]$ ]]; then echo "Bye"; exit 0; fi
echo "Ok, proceeding"

# --- ensure fw_printenv/fw_setenv ---
if ! command -v fw_printenv >/dev/null 2>&1; then
	echo -n "Installing uboot-envtools... "
	if command -v apk >/dev/null 2>&1; then
		apk add uboot-envtools || exit_with_message "apk add uboot-envtools failed"
	elif command -v opkg >/dev/null 2>&1; then
		opkg update && opkg install uboot-envtools || exit_with_message "opkg install failed"
	else
		exit_with_message "no apk/opkg to install uboot-envtools"
	fi
	echo "[Ok]"
fi

# --- locate env storage (read-only probe) ---
echo -n "Trying to config u-boot environment storage location... "
fw_env_config="$(bash "$HERE/aml-find-uboot-env.sh")" || {
	echo -e "\n[Error]\nCould not find a valid u-boot environment storage location."
	echo "Modification of the bootloader environment is not possible."
	echo "Often caused by a non-stock u-boot, or env storage overwritten by a prior"
	echo "eMMC install (e.g. ophub boot@4MiB covering env@116MiB). In that case a"
	echo "devmfc-style MPT-aligned re-install is required first."
	exit 1
}
echo "${fw_env_config}" > /etc/fw_env.config
echo "[Ok]  (${fw_env_config})"

# --- backup current env ---
if [[ ! -f uEnv.bak ]]; then
	echo -n "Backing up current u-boot environment to uEnv.bak... "
	fw_printenv > uEnv.bak || exit_with_message "Could not read u-boot environment!"
	echo "[Ok]"
fi

echo "Writing boot commands to bootloader... "

fw_setenv cmd_make_compat 'cmd_read="fatload ${devtype} ${devnum}:${distro_bootpart}"; device=${devtype};devnr=${devnum};partnr=${distro_bootpart};partnum=${distro_bootpart};autoscript_source=${devtype}' || exit_with_message "fw_setenv cmd_make_compat"
fw_setenv cmd_bootsript_load 'for scrpt in "${boot_script_order}"; do fatload ${devtype} ${devnum}:${distro_bootpart} ${loadaddr} ${scrpt} && run cmd_make_compat && autoscr ${loadaddr}; done;' || exit_with_message "fw_setenv cmd_bootsript_load"
fw_setenv cmd_boot_emmc 'setenv devtype mmc; setenv devnum 1; for partnum in "${boot_emmc_parts}"; do setenv distro_bootpart ${partnum}; run cmd_bootsript_load; done' || exit_with_message "fw_setenv cmd_boot_emmc"
fw_setenv cmd_boot_sd 'if mmcinfo; then setenv devtype mmc; setenv devnum 0; setenv distro_bootpart 1; run cmd_bootsript_load; fi' || exit_with_message "fw_setenv cmd_boot_sd"
fw_setenv cmd_boot_usb 'if usb storage; then ; else usb start; fi; setenv devtype usb; setenv distro_bootpart 1; for devnum in "0 1 2 3"; do setenv devnum ${devnum}; run cmd_bootsript_load; done' || exit_with_message "fw_setenv cmd_boot_usb"
fw_setenv cmd_boot_get_order 'boot_order="${default_boot_order}"; if test "${onetime_boot_order}" != "" ; then boot_order=${onetime_boot_order}; setenv onetime_boot_order; saveenv; fi; if test "${bootfromnand}" = "1"; then setenv bootfromnand 0; saveenv; boot_order="org ${boot_order}"; fi; echo "resulting boot_order:${boot_order}";' || exit_with_message "fw_setenv cmd_boot_get_order"

fw_setenv default_boot_order "${DEFAULT_BOOT_ORDER}" || exit_with_message "fw_setenv default_boot_order"
fw_setenv boot_script_order "${BOOT_SCRIPT_ORDER}" || exit_with_message "fw_setenv boot_script_order"
fw_setenv boot_emmc_parts "1 2 1c 1b" || exit_with_message "fw_setenv boot_emmc_parts"

if ! fw_printenv | grep -E "^cmd_boot_org="; then
	fw_setenv cmd_boot_org "$(fw_printenv -n bootcmd)" || exit_with_message "Error backing up original bootcmd"
fi

fw_setenv bootcmd 'run cmd_boot_get_order; for var in "${boot_order}"; do run cmd_boot_${var}; done; run cmd_boot_org' || exit_with_message "fw_setenv bootcmd"

echo "Done. Multiboot bootcmd persisted."
echo "Verify:  fw_printenv bootcmd"
echo "Now power off, remove USB, and power on to test eMMC-only boot."
echo "To restore the original env later:  fw_setenv bootcmd \"\$(cat uEnv.bak | sed -n 's/^bootcmd=//p')\""