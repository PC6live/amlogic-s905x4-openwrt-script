# Amlogic S905X4 (Meson SC2) — mainline Linux port

Mainline Linux port for the Amlogic **S905X4** (Meson **SC2**) SoC, targeting the
**Vontar X4 Gigabit** TV box (4 GB RAM, RTL8211F Gigabit Ethernet, BCM4339 SDIO
Wi-Fi, FD6551 front LED). Two kernel series are maintained:

- **6.18.59** — original port (`patches/`, `config/kernel-6.18.59.config`).
- **6.12.112** — matches OpenWrt 25.12.6 / ImmortalWrt 25.12 (`patches-6.12.112/`,
  `config/kernel-6.12.112.config`); official kmods use vermagic
  `6.12.112 SMP mod_unload aarch64`.

Both are built to run OpenWrt with **daed** (dae eBPF transparent proxy), which
requires native BTF.

> Terminology: this is **our own mainline kernel + forward-ported vendor patches**.
> SC2 support is forward-ported from the vendor-derived `lss717/linux-6.6` tree;
> the eMMC fix derives from the vendor 4.9.180 / devmfc work. Packaging uses
> `ophub/amlogic-s9xxx-openwrt` with ophub's **official OpenWrt SNAPSHOT** rootfs.

## Status (runtime-verified on the box)

- Boots from USB to OpenWrt userspace (serial-proven): kernel 6.18.59, BTRFS root,
  procd, eth0 (RTL8211F) / br-lan `.253`, Wi-Fi BCM4339.
- `CONFIG_DEBUG_INFO_BTF=y` -> `/sys/kernel/btf/vmlinux` (~6 MB) present.
- `CONFIG_BPF_EVENTS=y` -> **daed 1.27.0 loads its eBPF programs/maps**
  (`/sys/fs/bpf/daed/`) and serves the dashboard on `:2023`. All official dae
  kernel requirements satisfied.
- `CONFIG_CPUFREQ_DT=y` (built-in) -> cpufreq auto-registers at boot
  (`cpufreq-dt`, governor `schedutil`, 1.0–1.8 GHz, 13 OPPs). The residual
  `cpustat` "24 Mhz" banner is a cosmetic idle-clock-readback artifact, not a
  cpufreq fault (left as-is by choice).
- `CONFIG_OPENVFD=m` -> FD6551 front LED shows **time + network icon** (no temp),
  autostart verified.
- Rootfs switched to ophub's official OpenWrt SNAPSHOT (749 pkgs, `apk`); board
  overlay slimmed to 11 files. **daed is not built in** (installed post-boot).

- **eMMC-only boot works** (runtime-verified 2026-11-15): write the image to USB ->
  boot -> LuCI "Install" -> power off, unplug USB -> boots from eMMC
  (`root=/dev/mmcblk2p2`, `/boot=mmcblk2p1`). The installer writes
  `cmd_pre_boot9=setenv root /dev/mmcblk2p2` into the eMMC boot partition's
  box-config, and the shared box-config no longer touches `root`, so USB boots keep
  the bootscript default `/dev/sda2`.

## Kernel 6.12.112 (OpenWrt 25.12.6)

The 6.12.112 series lets the firmware run with the same kernel version as the
OpenWrt 25.12.6 userland/feed. The config is deliberately aligned with the
official armsr/armv8 kernel for module ABI:

- `CONFIG_PREEMPT_NONE=y` -> vermagic has **no** `preempt` token, matching
  official modules (`6.12.112 SMP mod_unload aarch64`).
- `# CONFIG_MODVERSIONS is not set`, `# CONFIG_MODULE_SIG is not set`.
- `# CONFIG_KALLSYMS is not set`, `# CONFIG_PERF_EVENTS is not set`,
  `# CONFIG_BPF_EVENTS is not set`, `# CONFIG_DEBUG_INFO_BTF_MODULES is not set`
  to keep `sizeof(struct module)` at the official **640 bytes** (the 6.12 loader
  rejects modules whose `.gnu.linkonce.this_module` section size differs).
- `CONFIG_LIST_HARDENED=y` to export `__list_del_entry_valid_or_report`; official
  modules inline that call, and without it they fail to load with
  `Unknown symbol __list_del_entry_valid_or_report`.
- `CONFIG_DEBUG_INFO_BTF=y` for `/sys/kernel/btf/vmlinux` (dae/daed).

Official kmod caveats: the 25.12.6 armsr kmods feed has no `kmod-sched-bpf`
(`sch_bpf` is not in Linux 6.12). Modules that depend on OpenWrt-private kernel
patches may still fail to load; base kmods (nftables, tun, wireguard, USB) are
expected to work.

Reproduce:

```sh
wget https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.112.tar.xz
tar xf linux-6.12.112.tar.xz && cd linux-6.12.112

git init && git add -A && git commit -m vanilla
git am /path/to/patches-6.12.112/000*.patch
cp /path/to/config/kernel-6.12.112.config .config
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig
# LOCALVERSION= prevents the kernelrelease "+" suffix from git
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- LOCALVERSION= -j"$(nproc)" Image dtbs modules
```

Packaging uses the same ophub layout (`kernel/stable/6.12.112/`) and
`sudo ./remake -b s905x4 -k 6.12.112 -a false`.

## Repository layout

| Path | Contents |
|---|---|
| `patches/` | 5-patch series, vanilla 6.18.59 -> SC2 port + openvfd (apply with `patch -p1` / `git am`) |
| `patches-6.12.112/` | 5-patch series, vanilla 6.12.112 -> SC2 port + openvfd (adapted for 6.12 APIs) |
| `config/kernel-6.18.59.config` | Full kernel `.config` (SC2 drivers + native BTF + dae BPF + CPUFREQ_DT=y + OPENVFD=m) |
| `config/kernel-6.12.112.config` | Same for 6.12.112, with official module ABI alignment (see above) |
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

## Reproduce

```sh
# 1. Vanilla kernel
wget https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.59.tar.xz
tar xf linux-6.18.59.tar.xz && cd linux-6.18.59

# 2. Apply the port
git init && git add -A && git commit -m vanilla   # optional, for git am
git am /path/to/patches/000*.patch
#   (or: for p in /path/to/patches/000*.patch; do patch -p1 < "$p"; done)

# 3. Config
cp /path/to/config/kernel-6.18.59.config .config
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig

# 4. Build
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -j"$(nproc)" Image dtbs modules

# 5. Package with ophub: apply board/ophub-customization.patch to the ophub tree,
#    drop board/s905x4 into make-openwrt/openwrt-files/different-files/, then
sudo ./remake -b s905x4 -k 6.18.59 -a false
```

## Boot notes (important)

- **devmfc boot scheme**: factory U-Boot -> `aml_autoscript` -> `bootscript` ->
  `boot.config` + `box-config` -> `booti`. No `u-boot.ext`, no initrd.
- **Memory addresses** (`box-vontarx4_gigabit.config`): the 34 MB kernel
  (`image_size` 0x20F0000) must not overlap the DTB. Proven-working:
  `os_addr=0x01000000`, `dtb_addr=0x04000000`, `dtbo_addr=0x04040000`.
  Higher `dtb_addr` (0x05000000 / 0x08000000) crashes the vendor U-Boot's DTB
  relocation ("Synchronous Abort").
- **Serial console**: S905X4 UART is **921600 8N1**; the kernel registers it as
  **ttyS0** (not ttyAML0). `earlycon=meson,0xfe07a000` carries early output.
- **eMMC-only boot**: the factory Android A/B U-Boot runs `imgread dtb boot_a` on
  plain power-on and fails without a persistent devmfc multiboot `bootcmd` (see
  `scripts/emmc-boot/`; writing the U-Boot env / re-partitioning eMMC is
  user-driven, soft-brick risk). devmfc's stock `root=/dev/mmcblk${devnum}p2`
  resolves to `mmcblk1p2` here (U-Boot devnum=1), but this box enumerates eMMC as
  `mmcblk2` (DT aliases: mmc0=SDIO Wi-Fi, mmc1=SD slot, mmc2=eMMC), so the
  installer pins the eMMC root explicitly at install time.
- **daed kmods**: the rootfs feed's `kmod-*` target the distro kernel and do not
  load on 6.18.59; all required features are built into this kernel. daed itself
  is installed post-boot (`apk`); `XDP_SOCKETS_DIAG` is optional per dae docs.

## Provenance & license

- SC2 support forward-ported from `lss717/linux-6.6` (Amlogic vendor-derived).
- eMMC fix derived from vendor 4.9.180 / `devmfc`.
- openvfd driver forward-ported from `lss717` (OpenVFD V1.4.2).
- Packaging: `ophub/amlogic-s9xxx-openwrt`; rootfs: ophub official OpenWrt SNAPSHOT.
- eMMC boot scripts adapted from `devmfc/debian-on-amlogic`.
- Kernel patches are GPL-2.0-only, consistent with the Linux kernel and the
  upstream sources they derive from.