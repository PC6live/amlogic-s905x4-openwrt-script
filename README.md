# Amlogic S905X4 (Meson SC2) — mainline kernel + OpenWrt build scripts

Mainline kernel port and OpenWrt firmware build scripts for the Amlogic **S905X4**
(Meson **SC2**) SoC, targeting the **Vontar X4 Gigabit** TV box (4 GB RAM,
RTL8211F Gigabit Ethernet, BCM4339 SDIO Wi-Fi, FD6551 front LED).

The kernel is a mainline tree plus forward-ported vendor SC2 support. The kernel
version is kept in sync with the OpenWrt release in use; each maintained series
has its own patch directory and full config in this repo. **eBPF is enabled**
(native BTF, BPF syscall/JIT/maps) for transparent-proxy and tracing workloads.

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

Module ABI is deliberately aligned with the official armsr/armv8 kernel so that
official kmods can be installed directly:

- `CONFIG_PREEMPT_NONE=y` -> vermagic has **no** `preempt` token.
- `# CONFIG_MODVERSIONS is not set`, `# CONFIG_MODULE_SIG is not set`.
- `# CONFIG_KALLSYMS is not set`, `# CONFIG_PERF_EVENTS is not set`,
  `# CONFIG_BPF_EVENTS is not set`, `# CONFIG_DEBUG_INFO_BTF_MODULES is not set`
  to keep `sizeof(struct module)` at the official **640 bytes** (the module loader
  rejects modules whose `.gnu.linkonce.this_module` section size differs).
- `CONFIG_LIST_HARDENED=y` to export `__list_del_entry_valid_or_report`; official
  modules inline that call, and without it they fail to load with
  `Unknown symbol __list_del_entry_valid_or_report`.
- `CONFIG_DEBUG_INFO_BTF=y` for native eBPF/BTF support.

Official kmod caveats: modules that do not exist in the release feed cannot be
installed, and modules depending on OpenWrt-private kernel patches may still fail
to load. Base modules (nftables, tun, wireguard, USB) are expected to work.

## Build

```sh
# KVER = kernel version matching the OpenWrt release in use
KVER=<kernel-version>
wget "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-${KVER}.tar.xz"
tar xf "linux-${KVER}.tar.xz" && cd "linux-${KVER}"

git init && git add -A && git commit -m vanilla
git am "/path/to/patches-${KVER}/000"*.patch
cp "/path/to/config/kernel-${KVER}.config" .config
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig
# LOCALVERSION= prevents the kernelrelease "+" suffix from git
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- LOCALVERSION= -j"$(nproc)" Image dtbs modules
```

Packaging uses the ophub layout (`kernel/stable/${KVER}/`) and:

```sh
sudo ./remake -b s905x4 -k "${KVER}" -a false
```

## Repository layout

| Path | Contents |
|---|---|
| `patches*/` | Forward-ported SC2 + openvfd patch series, one directory per maintained kernel series |
| `config/kernel-*.config` | Full kernel `.config` for the matching series (SC2 drivers + native BTF + eBPF + CPUFREQ_DT + OPENVFD) |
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
