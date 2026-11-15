# eMMC-only boot fix (devmfc multiboot, adapted to OpenWrt)

## Problem

The Vontar X4 (S905X4) ships a **factory Android A/B U-Boot 2019.01**. Its default
`bootcmd` runs the Android flow `imgread dtb boot_a`, which expects the Amlogic
**MPT** partition table and a multi-DTB image (format `0x3`). After flashing our
OpenWrt to eMMC there is no `boot_a`, so plain eMMC power-on fails:

```
active_slot: _a
libfdt fdt_check_header(): FDT_ERR_BADMAGIC
Err imgread(L203):Fmt unsupported! only support 0x3
sc2_ah212#
```

USB boot works because the removable-media / reset-button path runs our
`aml_autoscript` → `bootscript` directly. Our `aml_autoscript` is the full devmfc
version but its `saveenv` is commented out by design, so it never persists a
multiboot `bootcmd`. The ophub eMMC install also never installs multiboot and uses
its own boot scheme (`emmc_autoscript` / `uEnv.txt` / `zImage`, btrfs 4-partition).

## Solution (devmfc, confirmed bootable on this box)

Persist devmfc's **boot-order multiboot** into the factory U-Boot environment, so
plain power-on tries `sd → usb → emmc → original` and loads our `bootscript` from
the eMMC boot partition — **without replacing U-Boot**.

Upstream reference: <https://github.com/devmfc/debian-on-amlogic>
(`aml-multiboot-setup.sh`, `aml-part.sh`, `aml-install-to-emmc.sh`).

## Scripts (OpenWrt-adapted)

| Script | Role | Writes? |
|---|---|---|
| `aml-find-uboot-env.sh` | Read-only CRC probe of the U-Boot env offset (S905X4: `0x7400000` then `0x4f400000`). Busybox-safe. | no |
| `probe-emmc-boot.sh` | Read-only diagnosis: installs `uboot-envtools`, dumps env / partition layout / MPT / eMMC p1. | only `apk add uboot-envtools` on the running USB rootfs |
| `aml-multiboot-setup.sh` | Persists the boot-order `bootcmd` via `fw_setenv` (logic identical to devmfc; `apk`/`opkg` + bundled finder). | **YES — U-Boot env** |
| `aml-part.sh` | Parses the Amlogic MPT (factory partition table) for partition offsets. | no |

## Status

Prepared and syntax-checked offline. **Not yet device-verified.** A read-only probe
(`probe-emmc-boot.sh`, run from a USB-booted shell) must first confirm:

1. the U-Boot env offset is intact — ophub writes boot at 4 MiB, which can cover an
   env stored at 116 MiB (`0x7400000`); devmfc instead places boot at the MPT
   `super` boundary (~708 MiB) to preserve the low-gap env;
2. what boot files actually sit on eMMC p1 (ophub `emmc_autoscript` vs our devmfc
   `bootscript`), since `cmd_bootsript_load` looks for
   `bootscript cfgload s905_autoscript boot.scr`.

Depending on the probe, the fix is either a minimal env install (+ copying our
devmfc boot files onto eMMC p1) or a devmfc-style MPT-aligned re-install (btrfs).

## Dependencies

Our ophub rootfs (749 pkgs) lacks `fw_printenv`/`fw_setenv` (`uboot-envtools`) and
`rsync`; it has `parted`, `btrfs-progs`, `dosfstools`, `e2fsprogs`, `bash`.
`uboot-envtools` is installed via `apk add uboot-envtools`.

## Safety / red line

Writing the U-Boot env and re-partitioning eMMC carry a small soft-brick risk
(recoverable with the Amlogic USB burning tool). **These write steps are user-driven.**
The assistant prepares the scripts and runs read-only verification only, and never
runs `fw_setenv` / re-partitioning. `aml-multiboot-setup.sh` backs up the current env
to `uEnv.bak` before any change.