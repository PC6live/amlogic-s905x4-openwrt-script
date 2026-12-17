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
its bundled **doona** web panel — the successor to the now-archived `daed`
(<https://daeuniverse.org/zh-CN/openwrt/>). Because this kernel ships native BTF
(`/sys/kernel/btf/vmlinux`), honk needs no `vmlinux-btf` package.

> Terminology: this is **our own mainline kernel + forward-ported vendor patches**.
> SC2 support is forward-ported from the vendor-derived `lss717/linux-6.6` tree;
> the eMMC fix derives from the vendor 4.9.180 / devmfc work. Packaging uses
> `ophub/amlogic-s9xxx-openwrt` with an official OpenWrt rootfs.

## Status (runtime-verified on the box)

- Boots from USB to OpenWrt userspace (serial-proven): BTRFS root, procd,
  eth0 (RTL8211F, 1 Gbps) bridged to br-lan, Wi-Fi BCM4339.
- **eBPF / BTF**: `CONFIG_DEBUG_INFO_BTF=y` exposes `/sys/kernel/btf/vmlinux`;
  BPF syscall, JIT and maps available to userspace.
- **cpufreq**: `CONFIG_CPUFREQ_DT=y` (built-in) auto-registers at boot
  (`cpufreq-dt`, `schedutil`, 1.0–1.8 GHz default, hardware max 2.004 GHz, 13 OPPs).
- **thermal**: CPU + DDR zones both probe and respond to load (SC2 trim read fix,
  patch `0007`).
- **LED**: `CONFIG_OPENVFD=m` -> FD6551 front LED shows time + network icon
  (no temp), event-driven link detection, autostart verified.
- **eMMC-only boot works**: write image to USB -> boot -> LuCI "Install" ->
  power off, unplug USB -> boots from eMMC (`root=/dev/mmcblk2p2`).
- Board overlay is minimal; the rootfs is an official OpenWrt build and userspace
  packages are installed with `apk`.

## Kernel / OpenWrt compatibility

The kernel is **not** a vanilla kernel with hand-aligned ABI: it is built from
the same tree OpenWrt 25.12.6 used for armsr/armv8 (official source, patch queue,
`config.buildinfo` options) with this repo's SC2 patches appended. The module ABI
therefore matches the release by construction, so official kmods install and load
directly.

ABI invariants, re-checked after every build:

- vermagic `6.12.112 SMP mod_unload aarch64`; `__crc_*` symbols absent/zero.
- `MODVERSIONS`, `MODULE_SIG`, `KALLSYMS`, `PERF_EVENTS`, `BPF_EVENTS`,
  `DEBUG_INFO_BTF_MODULES` all off.
- `CONFIG_PREEMPT_NONE=y` -> `.gnu.linkonce.this_module` is **640 bytes** (0x280);
  the loader rejects modules whose section size differs.
- `CONFIG_LIST_HARDENED=y`; `CONFIG_DEBUG_INFO_BTF=y` for native eBPF/BTF.

Caveat: modules absent from the release feed cannot be installed, and modules
depending on OpenWrt-private kernel patches may still fail to load. Base modules
(nftables, tun, wireguard, USB) are expected to work.

Board-specific drivers that the generic armsr config disables (cpufreq,
`RESET_MESON`, PWM regulators, Meson PHY/MDIO/I2C, serial, OPENVFD, …) are
re-added explicitly via the board overlay; boot-critical ones are built-in (`=y`)
so they are available before USB / cpufreq probe. These are driver options, not
ABI-core, so the 640-byte module invariant is preserved.

## Build (OpenWrt same-source kernel)

**One-click (recommended):** run `./scripts/build-firmware.sh` as a normal user
(NOPASSWD sudo required). On a fresh clone it validates/prepares the host
environment, downloads and validates repo dependencies (toolchain, OpenWrt
v25.12.6 source, pinned ophub), applies the repo patches idempotently, then
drives kernel build, ABI check, staging tarballs, board-overlay sync,
ImageBuilder rootfs rebuild, `remake` packaging, offline verify, log audit and
local artifact output. It shows only stage progress on the console while
writing full output to `build-firmware.log`. By default the image stays in the
out directory; pass `--deliver` to move it as-is to the host `Downloads/` (WSL)
or local `~/Downloads/` and remove the out copy so only one copy uses space.
The script keeps the newest 5 images in out and in the download directory.

Manual dependency equivalents (the script now bootstraps these automatically):

- OpenWrt 25.12.6 kernel tree
  (`build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-6.12.112`),
  prepared once by OpenWrt, with `patches-6.12.112/0001..0007` copied into
  `target/linux/armsr/patches-6.12/900-0001..900-0007` **before** preparation.
- Prebuilt toolchain
  `openwrt-toolchain-25.12.6-armsr-armv8_gcc-14.3.0_musl.Linux-x86_64.tar.zst`
  from <https://downloads.openwrt.org/releases/25.12.6/targets/armsr/armv8/>,
  extracted under `deps/toolchains/`; prefix `aarch64-openwrt-linux-musl-`.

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

When bumping the kernel version, re-prepare the OpenWrt kernel tree and re-run
`apply-board-overlay.sh`. The overlay is just symbol names, so it carries forward
without a full-config snapshot to drift. If a symbol drops, its dependency is
missing from the overlay — add it there.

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
# tar with --owner=0 --group=0 --numeric-owner (bootfs is FAT32).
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
| `scripts/build-firmware.sh` | One-click full firmware build chain |
| `scripts/apply-board-overlay.sh` | Applies the board overlay onto the official kernel config, runs `olddefconfig`, fails if any symbol was silently dropped (Method A) |
| `scripts/emmc-boot/` | eMMC-only boot fix: devmfc multiboot adapted to OpenWrt + read-only probe (see its README) |
| `scripts/` | Reference forward-port / eMMC-fix scripts used during the port |

## Patch series (6.12.112)

1. `0001` clk: meson: SC2 clock controller (secure PLL via SMCCC, mpll locking, clk-regmap, clock/reset bindings)
2. `0002` pinctrl: meson: SC2 pinctrl driver + GPIO binding
3. `0003` arm64: dts: amlogic: SC2 S905X4 boards (ah212 / gbit / hk1-rbox-x4) + bifrost GPU dtsi + PWM binding
4. `0004` mmc: meson-gx: SC2/S4 eMMC fix (24 MHz clkin0, CMD_CFG_ERROR, s4-mmc compatible)
5. `0005` auxdisplay: openvfd: OpenVFD LED display driver (FD628/FD650 family incl. FD6551; SW/HW I2C + SPI)
6. `0006` auxdisplay: openvfd: fix 6.12 `-Werror` build failures
7. `0007` thermal: amlogic: read trim_info from the second memory resource on SC2 (backport of Heiner Kallweit's fix; SC2 trim is not in ao-secure)

## Boot notes (important)

- **devmfc boot scheme**: factory U-Boot -> `aml_autoscript` -> `bootscript` ->
  `boot.config` + `box-config` -> `booti`. No `u-boot.ext`, no initrd.
- **Memory addresses** (`box-vontarx4_gigabit.config`): the kernel image must end
  below `dtb_addr`. Proven-working: `os_addr=0x01000000`, `dtb_addr=0x04000000`,
  `dtbo_addr=0x04040000`. Higher `dtb_addr` crashes the vendor U-Boot's DTB
  relocation ("Synchronous Abort").
- **Serial console**: S905X4 UART is **921600 8N1**; the kernel registers it as
  **ttyS0** (not ttyAML0). `earlycon=meson,0xfe07a000` carries early output.
- **eMMC-only boot**: needs a persistent devmfc multiboot `bootcmd` plus two
  installer fixes (see `scripts/emmc-boot/`; writing U-Boot env / re-partitioning
  eMMC is user-driven, soft-brick risk):
  (1) **MPT alignment** — stock U-Boot finds partitions via the factory Amlogic
  MPT, not the DOS MBR, so the FAT32 boot partition is placed at the MPT `super`
  offset (708 MiB / sector 1449984, `BLANK1=708`); U-Boot reads it via `mmc 1:1b`.
  (2) **Root pinning** — this box enumerates eMMC as `mmcblk2` (mmc0=SDIO Wi-Fi,
  mmc1=SD slot, mmc2=eMMC), so the installer injects
  `cmd_pre_boot9=setenv root /dev/mmcblk2p2` into the eMMC boot partition only;
  USB boots keep the bootscript default `/dev/sda2`.

## Provenance & license

- SC2 support forward-ported from `lss717/linux-6.6` (Amlogic vendor-derived).
- eMMC fix derived from vendor 4.9.180 / `devmfc`.
- openvfd driver forward-ported from `lss717` (OpenVFD V1.4.2).
- SC2 thermal trim fix backported from Heiner Kallweit (via `warpme/minimyth2`).
- Packaging: `ophub/amlogic-s9xxx-openwrt`; rootfs: official OpenWrt.
- eMMC boot scripts adapted from `devmfc/debian-on-amlogic`.
- Kernel patches are GPL-2.0-only, consistent with the Linux kernel and the
  upstream sources they derive from.