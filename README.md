# Amlogic S905X4 (Meson SC2) — mainline kernel + OpenWrt build scripts

Mainline kernel port and OpenWrt firmware build scripts for the Amlogic **S905X4**
(Meson **SC2**) SoC, targeting the **Vontar X4 Gigabit** TV box (4 GB RAM,
RTL8211F Gigabit Ethernet, BCM4339 SDIO Wi-Fi, FD6551 front LED).

The firmware kernel is the **OpenWrt release kernel tree** (official source +
official patch queue + official build config) plus forward-ported vendor SC2
support. The kernel version is kept in sync with the OpenWrt release in use;
each maintained series has its own patch directory and full config in this repo.
**eBPF is enabled** (native BTF, BPF syscall/JIT/maps) for transparent-proxy and
tracing workloads.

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
  (`cpufreq-dt`, governor `schedutil`, 1.0–1.8 GHz, 13 OPPs). The residual
  `cpustat` "24 Mhz" banner is a cosmetic idle-clock-readback artifact, not a
  cpufreq fault (left as-is by choice).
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

## Build (OpenWrt same-source kernel)

Prerequisites:

- OpenWrt 25.12.6 kernel tree
  (`build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-6.12.112`),
  prepared once by OpenWrt, with `patches-6.12.112/0001..0006` copied into
  `target/linux/armsr/patches-6.12/900-0001..900-0006` **before** that
  preparation, and the S905X4 options appended to
  `target/linux/armsr/armv8/config-6.12`. Treat the prepared tree as a build
  input: never run `make target/linux/clean`, `make clean` or `make dirclean`
  on it. Losing it is the only situation that requires another one-time
  OpenWrt preparation.
- Prebuilt toolchain (**never build GCC**):
  `openwrt-toolchain-25.12.6-armsr-armv8_gcc-14.3.0_musl.Linux-x86_64.tar.zst`
  from <https://downloads.openwrt.org/releases/25.12.6/targets/armsr/armv8/>,
  extracted under `toolchains/`; prefix `aarch64-openwrt-linux-musl-`.

```sh
TC=<toolchains>/openwrt-toolchain-25.12.6-armsr-armv8_gcc-14.3.0_musl.Linux-x86_64/toolchain-aarch64_generic_gcc-14.3.0_musl
K=<openwrt-src>/build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-6.12.112

cp config/kernel-openwrt-6.12.112.config "$K/.config"
cd "$K"
env -u LD_LIBRARY_PATH PATH="$TC/bin:$PATH" STAGING_DIR="$TC" \
  make ARCH=arm64 CROSS_COMPILE=aarch64-openwrt-linux-musl- LOCALVERSION= \
  -j"$(nproc)" Image dtbs modules
```

Hard rules — these exist because violating them silently starts a full OpenWrt
GCC/binutils/musl build (hours) and can change the ABI:

1. Never run `make target/linux/compile`, `make kernel_oldconfig`,
   `make toolchain/install` or `make tools/install` inside the OpenWrt tree.
2. Always build with the prebuilt toolchain above. Keep
   `env -u LD_LIBRARY_PATH` so the host's libraries cannot leak in.
3. Kernel options live in `config/kernel-openwrt-6.12.112.config` and are copied
   into the tree; do not use OpenWrt `menuconfig` for kernel options.
4. Do not let `olddefconfig`/`oldconfig` silently rewrite the config. If a
   symbol is rejected, fix the canonical config explicitly.
5. Re-check the ABI invariants above before packaging.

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
| `config/kernel-openwrt-*.config` | Canonical `.config` of the same-source OpenWrt kernel build (SC2 drivers + native BTF + nf_tables/nfqueue/act_bpf modules + OPENVFD) |
| `config/kernel-*.config` | Legacy vanilla-kernel configs, kept for the standalone mainline build path |
| `board/s905x4/` | ophub board support: bootfs (boot scripts, box-config) + rootfs overlay (network/dhcp/boot-diag/openvfd, `openwrt-install-amlogic` with eMMC root pinning) |
| `board/ophub-customization.patch` | Diff against ophub upstream (`model_database.conf`, `remake`) adding the meson-sc2 family |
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
  user-driven, soft-brick risk). devmfc's stock `root=/dev/mmcblk${devnum}p2`
  resolves to `mmcblk1p2` here (U-Boot devnum=1), but this box enumerates eMMC as
  `mmcblk2` (DT aliases: mmc0=SDIO Wi-Fi, mmc1=SD slot, mmc2=eMMC), so the
  installer pins the eMMC root explicitly at install time.

## Provenance & license

- SC2 support forward-ported from `lss717/linux-6.6` (Amlogic vendor-derived).
- eMMC fix derived from vendor 4.9.180 / `devmfc`.
- openvfd driver forward-ported from `lss717` (OpenVFD V1.4.2).
- Packaging: `ophub/amlogic-s9xxx-openwrt`; rootfs: official OpenWrt.
- eMMC boot scripts adapted from `devmfc/debian-on-amlogic`.
- Kernel patches are GPL-2.0-only, consistent with the Linux kernel and the
  upstream sources they derive from.
