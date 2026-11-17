# Amlogic S905X4 (Meson SC2) — mainline kernel + OpenWrt build scripts

Mainline kernel port and OpenWrt firmware build scripts for the Amlogic **S905X4**
(Meson **SC2**) SoC, targeting the **Vontar X4 Gigabit** TV box (4 GB RAM,
RTL8211F Gigabit Ethernet, BCM4339 SDIO Wi-Fi, FD6551 front LED).

The firmware kernel is the **OpenWrt release kernel tree** (official source +
official patch queue + official build config) plus forward-ported vendor SC2
support. The kernel version is kept in sync with the OpenWrt release in use;
each maintained series has its own patch directory and full config in this repo.
**eBPF is enabled** (native BTF, BPF syscall/JIT/maps) for transparent-proxy and
tracing workloads. The proxy target is **honk** (daeuniverse's eBPF engine) with
its bundled **doona** web panel — the successor to the now-archived `daed`; see
<https://daeuniverse.org/zh-CN/openwrt/> and `MIGRATION.md` §7. Because this
kernel ships native BTF (`/sys/kernel/btf/vmlinux`), honk needs no `vmlinux-btf`
package (omit the daeuniverse kmods feed line; packages line only).

> Terminology: this is **our own mainline kernel + forward-ported vendor patches**.
> SC2 support is forward-ported from the vendor-derived `lss717/linux-6.6` tree;
> the eMMC fix derives from the vendor 4.9.180 / devmfc work. Packaging uses
> `ophub/amlogic-s9xxx-openwrt` with an official OpenWrt rootfs.

## Status (runtime-verified on the box)

- Boots from USB to OpenWrt userspace (serial-proven): BTRFS root, procd,
  eth0 (RTL8211F, 1 Gbps) bridged to br-lan, Wi-Fi BCM4339.
- **eBPF**: `CONFIG_DEBUG_INFO_BTF=y` exposes `/sys/kernel/btf/vmlinux`; BPF
  syscall, JIT and maps are available to userspace.
- `CONFIG_CPUFREQ_DT=y` (built-in) -> cpufreq auto-registers at boot
  (`cpufreq-dt`, governor `schedutil`, 1.0–1.8 GHz, 13 OPPs; runtime-verified on
  the 6.18.59 series). The 6.12.112 switch initially **regressed** this (the
  official armsr config defaults cpufreq off); it is re-enabled in the canonical
  config — see "cpufreq regression" below. The residual `cpustat` "24 Mhz" banner
  is a cosmetic idle-clock-readback artifact, not a cpufreq fault (left as-is).
- `CONFIG_OPENVFD=m` -> FD6551 front LED shows **time + network icon** (no temp),
  autostart verified.
- Board overlay is minimal; the rootfs is an official OpenWrt build and userspace
  packages are installed with `apk`.
- **eMMC-only boot works** (runtime-verified): write the image to USB -> boot ->
  LuCI "Install" -> power off, unplug USB -> boots from eMMC
  (`root=/dev/mmcblk2p2`, `/boot=mmcblk2p1`). The installer writes
  `cmd_pre_boot9=setenv root /dev/mmcblk2p2` into the eMMC boot partition's
  box-config, and the shared box-config no longer touches `root`, so USB boots keep
  the bootscript default `/dev/sda2`.

## Kernel / OpenWrt compatibility

The firmware kernel is **not** a vanilla kernel with hand-aligned ABI: it is
built from the same tree OpenWrt 25.12.6 used for armsr/armv8 (official source,
official patch queue, official `config.buildinfo` options) with this repo's SC2
patches appended. The module ABI therefore matches the release by construction,
and official kmods install and load directly.

ABI invariants, re-checked after every build:

- vermagic `6.12.112 SMP mod_unload aarch64`; `__crc_*` symbols absent/zero.
- `# CONFIG_MODVERSIONS is not set`, `# CONFIG_MODULE_SIG is not set`,
  `# CONFIG_KALLSYMS is not set`, `# CONFIG_PERF_EVENTS is not set`,
  `# CONFIG_BPF_EVENTS is not set`, `# CONFIG_DEBUG_INFO_BTF_MODULES is not set`.
- `CONFIG_PREEMPT_NONE=y` -> `.gnu.linkonce.this_module` is **640 bytes**
  (0x280). The loader rejects modules whose section size differs.
- `CONFIG_LIST_HARDENED=y` (official modules reference
  `__list_del_entry_valid_or_report`).
- `CONFIG_DEBUG_INFO_BTF=y` for native eBPF/BTF.

Official kmod caveats: modules that do not exist in the release feed cannot be
installed, and modules depending on OpenWrt-private kernel patches may still fail
to load. Base modules (nftables, tun, wireguard, USB) are expected to work.

### cpufreq regression on the 6.18.59 → 6.12.112 switch

The first 6.12.112 firmware shipped with **cpufreq disabled**
(`# CONFIG_CPU_FREQ is not set`) — a regression from 6.18.59 (`CPUFREQ_DT=y`,
`schedutil`, 1.0–1.8 GHz). Two distinct causes:

1. **Config inheritance.** The canonical 6.12 config was converged from the
   official OpenWrt `armsr/armv8` config fragments, which default
   `# CONFIG_CPU_FREQ is not set` (generic ARM is board-agnostic). The SC2
   cpufreq enablement intended by the spec was never added, so the entire
   cpufreq subsystem was off — not merely the DT driver. Offline image check
   caught it: `CONFIG_CPU_FREQ` absent from `config-6.12.112`, no `cpufreq` in
   `modules.builtin`.

2. **Symbol naming + silent drop.** Mainline names the cpufreq *core*
   `CONFIG_CPU_FREQ` (with underscore) but the generic DT *driver*
   `CONFIG_CPUFREQ_DT` (**no** underscore between CPU and FREQ). An initial fix
   wrote `CONFIG_CPU_FREQ_DT=y`, an unknown symbol that `olddefconfig` silently
   discarded — so the driver stayed off even with the core enabled. The correct
   symbol is `CONFIG_CPUFREQ_DT` (`tristate`, depends on `HAVE_CLK && OF`,
   `select CPUFREQ_DT_PLATDEV` and `PM_OPP`).

Fix applied to `config/kernel-openwrt-6.12.112.config`:

```
CONFIG_CPU_FREQ=y
CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y
CONFIG_CPU_FREQ_GOV_SCHEDUTIL=y
CONFIG_CPUFREQ_DT=y
CONFIG_CPUFREQ_DT_PLATDEV=y
CONFIG_PM_OPP=y
```

Per `AGENTS.md`, after `cp` into the kernel tree and `olddefconfig`, the resolved
`.config` is re-checked to confirm `CPUFREQ_DT=y` **survived** (not silently
dropped) and the ABI invariants are unchanged. cpufreq does not alter
`struct module` layout, so the 640-byte `.gnu.linkonce.this_module` ABI is
preserved. The kernel is then rebuilt and the firmware re-verified offline
(`CPUFREQ_DT` in `modules.builtin`, `config-6.12.112` shows `CPU_FREQ=y`).

Lesson: when aligning to an official distro config, board-specific drivers
(cpufreq, LED, etc.) that the generic config disables must be re-added
explicitly, and every enabled symbol must be verified against the resolved
`.config` — `olddefconfig` drops unknown/unsatisfied symbols without warning.

### Missing SC2 board drivers (6.12.112 USB boot failure)

The same config-inheritance gap also disabled SC2 board drivers the generic
armsr config does not select, so the first 6.12.112 firmware hung at
`Waiting for root device /dev/sda2` (serial-proven):

- `dwc3-meson-g12a fe03a000.usb: failed to get device reset, err=-517`
  (EPROBE_DEFER, repeating) — **`CONFIG_RESET_MESON` was off**: the USB
  controller never got its reset controller and deferred forever → no `sda`, no
  root. PHYs / `cpufreq-dt` / SDIO deferred in cascade.
- `sysfs: cannot create duplicate filename '/class/tty/ttyS0'` + `unable to open
  an initial console` — the generic `CONFIG_SERIAL_8250_RUNTIME_UARTS=16`
  pre-registered ttyS0–15, so `meson_uart` could not claim ttyS0.

Fix: restore the proven 6.18.59 board-driver enablement in the canonical config
(a `scripts/config` merge of all `*MESON*`/`*SC2*` symbols), keeping the official
ABI core untouched:

- `RESET_MESON=y` (+ COMMON/AUX/AUDIO_ARB), `MESON_SM=y` (SMCCC secure PLL),
  `MESON_SECURE_PM_DOMAINS=y`, `MDIO_BUS_MUX_MESON_G12A/GXL=y`, `MESON_GXL_PHY=y`,
  `I2C_MESON=y`, `MESON_SARADC=y`, `NVMEM_MESON_EFUSE=y`, `DRM_MESON=y`,
  `MESON_CANVAS=y`, `SPI_MESON_*=y`, `PWM_MESON=y`, …
- `PWM=y` + `PWM_MESON=y` + `REGULATOR_PWM=y` — the SC2 CPU regulator (vddcpu0)
  is PWM-based; without it `cpufreq-dt` defers.
- `SERIAL_8250_NR_UARTS=4`, `SERIAL_8250_RUNTIME_UARTS=0` — let `meson_uart` own
  ttyS0 (matches 6.18.59).

`RESET_MESON`, `PWM_MESON`, `CPUFREQ_DT` are built-in (`=y`, in `modules.builtin`)
so they are available before USB / cpufreq probe. These are driver options, not
ABI-core, so the 640-byte `.gnu.linkonce.this_module` invariant is preserved.

## Build (OpenWrt same-source kernel)

**One-click (recommended):** run `./scripts/build-firmware.sh` as a normal user
(NOPASSWD sudo required). It drives the whole chain — kernel build, ABI check,
staging tarballs, board-overlay sync, ImageBuilder rootfs rebuild, `remake`
packaging, offline verify, and delivery to `Downloads/` — showing only stage
progress on the console while writing full output to `build-firmware.log`
(overwritten each run). The manual steps below are kept as a reference.

Prerequisites:

- OpenWrt 25.12.6 kernel tree
  (`build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-6.12.112`),
  prepared once by OpenWrt, with `patches-6.12.112/0001..0006` copied into
  `target/linux/armsr/patches-6.12/900-0001..900-0006` **before** that
  preparation, and the S905X4 options appended to
  `target/linux/armsr/armv8/config-6.12`.
- Prebuilt toolchain:
  `openwrt-toolchain-25.12.6-armsr-armv8_gcc-14.3.0_musl.Linux-x86_64.tar.zst`
  from <https://downloads.openwrt.org/releases/25.12.6/targets/armsr/armv8/>,
  extracted under `toolchains/`; prefix `aarch64-openwrt-linux-musl-`.

**Config — two methods:**

*Method A (recommended, portable across kernel versions):* start from the
official OpenWrt target config (kmod ABI authoritative) and apply the board
overlay — the single source of truth for our SC2 additions:

```sh
TC=<toolchains>/openwrt-toolchain-25.12.6-armsr-armv8_gcc-14.3.0_musl.Linux-x86_64/toolchain-aarch64_generic_gcc-14.3.0_musl
K=<openwrt-src>/build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-6.12.112

# applies config/sc2-board-overlay.config onto $K/.config.target, runs
# olddefconfig, and FAILS if any overlay symbol was silently dropped
scripts/apply-board-overlay.sh "$K" "$TC/bin"

cd "$K"
env -u LD_LIBRARY_PATH PATH="$TC/bin:$PATH" STAGING_DIR="$TC" \
  make ARCH=arm64 CROSS_COMPILE=aarch64-openwrt-linux-musl- LOCALVERSION= \
  -j"$(nproc)" Image dtbs modules
```

When bumping the kernel version, re-prepare the OpenWrt kernel tree (regenerating
the official baseline) and re-run `apply-board-overlay.sh`. The overlay is just
symbol names, so it carries forward without a full-config snapshot to drift. If a
symbol drops, its dependency is missing from the overlay — add it there (this is
how the cpufreq / RESET_MESON / PWM / AUXDISPLAY gaps were found and fixed).

*Method B (reproduce the exact delivered snapshot):*

```sh
cp config/kernel-openwrt-6.12.112.config "$K/.config"
cd "$K"
env -u LD_LIBRARY_PATH PATH="$TC/bin:$PATH" STAGING_DIR="$TC" \
  make ARCH=arm64 CROSS_COMPILE=aarch64-openwrt-linux-musl- LOCALVERSION= \
  -j"$(nproc)" Image dtbs modules
```

Packaging (ophub layout, `kernel/stable/${KVER}/`):

```sh
# modules_install with INSTALL_MOD_STRIP=1, then
# tar with --owner=0 --group=0 --numeric-owner: the bootfs is FAT32, so
# uid-1000 archives make tar print chown errors during extraction.
sudo ./remake -b s905x4 -k 6.12.112 -a false
```

## Repository layout

| Path | Contents |
|---|---|
| `patches*/` | Forward-ported SC2 + openvfd patch series, one directory per maintained kernel series |
| `config/sc2-board-overlay.config` | **Portable board enablement overlay** (single source of truth): SC2/Meson drivers + cpufreq + RESET_MESON + PWM + serial tuning + BTF + OPENVFD + ABI invariants. Applied on the official OpenWrt config; every symbol verified to survive `olddefconfig` |
| `config/kernel-openwrt-*.config` | Canonical full `.config` snapshot of the same-source OpenWrt kernel build (generated artifact, for exact reproduction — Method B) |
| `config/kernel-*.config` | Legacy vanilla-kernel configs, kept for the standalone mainline build path |
| `board/s905x4/` | ophub board support: bootfs (boot scripts, box-config) + rootfs overlay (network/dhcp/openvfd, `openwrt-install-amlogic` with eMMC root pinning) |
| `board/ophub-customization.patch` | Diff against ophub upstream: meson-sc2 family (`model_database.conf`, `remake`), local dependency reuse and ImageBuilder mirror (`imagebuilder.sh`) |
| `scripts/apply-board-overlay.sh` | Applies `config/sc2-board-overlay.config` onto the official kernel config, runs `olddefconfig`, and fails if any symbol was silently dropped (Method A) |
| `scripts/` | Reference forward-port / eMMC-fix scripts used during the port |
| `scripts/emmc-boot/` | eMMC-only boot fix: devmfc multiboot adapted to OpenWrt + read-only probe (see its README) |
| `docs/PORTING-PLAN.md` | Detailed working log (some early conclusions superseded — see Status above) |

## Patch series

1. `0001` clk: meson: SC2 clock controller (secure PLL via SMCCC, mpll locking, clk-regmap, clock/reset bindings)
2. `0002` pinctrl: meson: SC2 pinctrl driver + GPIO binding
3. `0003` arm64: dts: amlogic: SC2 S905X4 boards (ah212 / gbit / hk1-rbox-x4) + bifrost GPU dtsi + PWM binding
4. `0004` mmc: meson-gx: SC2/S4 eMMC fix (24 MHz clkin0, CMD_CFG_ERROR, s4-mmc compatible)
5. `0005` auxdisplay: openvfd: OpenVFD LED display driver (FD628/FD650 family incl. FD6551; SW/HW I2C + SPI)
6. `0006` auxdisplay: openvfd: fix 6.12 `-Werror` build failures (missing prototypes, `#undef`, empty body)

SC2 series (0001–0004): 23 source files, ~12.3k insertions. openvfd (0005): 41
files, ~6.9k insertions. No build artifacts.

## Boot notes (important)

- **devmfc boot scheme**: factory U-Boot -> `aml_autoscript` -> `bootscript` ->
  `boot.config` + `box-config` -> `booti`. No `u-boot.ext`, no initrd.
- **Memory addresses** (`box-vontarx4_gigabit.config`): the kernel image must end
  below `dtb_addr`. Proven-working: `os_addr=0x01000000`, `dtb_addr=0x04000000`,
  `dtbo_addr=0x04040000`. Higher `dtb_addr` (0x05000000 / 0x08000000) crashes the
  vendor U-Boot's DTB relocation ("Synchronous Abort").
- **Serial console**: S905X4 UART is **921600 8N1**; the kernel registers it as
  **ttyS0** (not ttyAML0). `earlycon=meson,0xfe07a000` carries early output.
- **eMMC-only boot**: the factory Android A/B U-Boot runs `imgread dtb boot_a` on
  plain power-on and fails without a persistent devmfc multiboot `bootcmd` (see
  `scripts/emmc-boot/`; writing the U-Boot env / re-partitioning eMMC is
  user-driven, soft-brick risk). Two installer fixes make eMMC boot work:
  (1) **MPT alignment** — stock U-Boot finds partitions via the factory Amlogic
  MPT, not the DOS MBR, so the FAT32 boot partition is placed at the MPT `super`
  offset (708 MiB / sector 1449984, `BLANK1=708` in `openwrt-install-amlogic`);
  U-Boot then reads it via `mmc 1:1b` (`boot_emmc_parts` includes `1b`). A boot
  partition at the ophub default 68 MiB is invisible to U-Boot. (2) **Root
  pinning** — devmfc's stock `root=/dev/mmcblk${devnum}p2` resolves to `mmcblk1p2`
  here (U-Boot devnum=1), but this box enumerates eMMC as `mmcblk2` (DT aliases:
  mmc0=SDIO Wi-Fi, mmc1=SD slot, mmc2=eMMC), so the installer injects
  `cmd_pre_boot9=setenv root /dev/mmcblk2p2` into the eMMC boot partition only.
  An earlier shared-box-config `cmd_pre_boot0=test ${devtype}=mmc …` mis-fired on
  USB boots (serial-proven) and was removed; USB keeps the default `/dev/sda2`.

## Provenance & license

- SC2 support forward-ported from `lss717/linux-6.6` (Amlogic vendor-derived).
- eMMC fix derived from vendor 4.9.180 / `devmfc`.
- openvfd driver forward-ported from `lss717` (OpenVFD V1.4.2).
- Packaging: `ophub/amlogic-s9xxx-openwrt`; rootfs: official OpenWrt.
- eMMC boot scripts adapted from `devmfc/debian-on-amlogic`.
- Kernel patches are GPL-2.0-only, consistent with the Linux kernel and the
  upstream sources they derive from.
