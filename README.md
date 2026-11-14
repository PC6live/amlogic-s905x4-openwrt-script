# Amlogic S905X4 (Meson SC2) — mainline Linux port

Mainline Linux **6.18.59** port for the Amlogic **S905X4** (Meson **SC2**) SoC,
targeting the **Vontar X4 Gigabit** TV box (4 GB RAM, RTL8211F Gigabit Ethernet,
BCM4339 SDIO Wi-Fi). Built to run OpenWrt (ImmortalWrt) with **daed** (dae eBPF
transparent proxy), which requires native BTF and BPF events.

> Terminology: this is **our own mainline kernel + forward-ported vendor patches**.
> SC2 support is forward-ported from the vendor-derived `lss717/linux-6.6` tree;
> the eMMC fix derives from the vendor 4.9.180 / devmfc work. Packaging uses
> `ophub/amlogic-s9xxx-openwrt` with the official ImmortalWrt rootfs.

## Status (runtime-verified)

- Boots from USB to OpenWrt userspace (serial-proven): kernel 6.18.59, BTRFS root,
  procd, eth0 (RTL8211F) / br-lan, Wi-Fi BCM4339.
- `CONFIG_DEBUG_INFO_BTF=y` -> `/sys/kernel/btf/vmlinux` (~6 MB) present.
- `CONFIG_BPF_EVENTS=y` -> `trace_call_bpf` in kallsyms; **daed 1.27.0 loads its
  eBPF programs/maps** (`/sys/fs/bpf/daed/`) and serves the dashboard on `:2023`.
- All official dae kernel requirements satisfied (BPF / BPF_SYSCALL / BPF_JIT /
  CGROUPS / KPROBES / KPROBE_EVENTS / UPROBE_EVENTS / NET_INGRESS / NET_EGRESS /
  NET_SCH_INGRESS / NET_CLS_BPF / NET_CLS_ACT / BPF_STREAM_PARSER / DEBUG_INFO_BTF /
  BPF_EVENTS).

## Repository layout

| Path | Contents |
|---|---|
| `patches/` | 4-patch series, vanilla 6.18.59 -> SC2 port (verified to apply with `patch -p1` / `git am`) |
| `config/kernel-6.18.59.config` | Full kernel `.config` (SC2 drivers + native BTF + dae BPF options) |
| `board/s905x4/` | ophub board support: bootfs (boot scripts, box-config) + rootfs (network/dhcp/boot-diag) |
| `board/ophub-customization.patch` | Diff against ophub upstream (`model_database.conf`, `remake`) adding the meson-sc2 family |
| `scripts/` | Reference forward-port / eMMC-fix scripts used during the port |
| `docs/PORTING-PLAN.md` | Detailed working log (some early conclusions superseded — see Status above) |

## Patch series

1. `0001` clk: meson: SC2 clock controller (secure PLL via SMCCC, mpll locking, clk-regmap, clock/reset bindings)
2. `0002` pinctrl: meson: SC2 pinctrl driver + GPIO binding
3. `0003` arm64: dts: amlogic: SC2 S905X4 boards (ah212 / gbit / hk1-rbox-x4) + bifrost GPU dtsi + PWM binding
4. `0004` mmc: meson-gx: SC2/S4 eMMC fix (24 MHz clkin0, CMD_CFG_ERROR, s4-mmc compatible)

23 source files, ~12.3k insertions. No build artifacts.

## Reproduce

```sh
# 1. Vanilla kernel
wget https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.59.tar.xz
tar xf linux-6.18.59.tar.xz && cd linux-6.18.59

# 2. Apply the SC2 port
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
- **daed kmods**: the ImmortalWrt feed's `kmod-*` target the distro kernel (6.12.x)
  and do not load on 6.18.59; all required features are built into this kernel
  (`VETH=m` uses our own module). `XDP_SOCKETS_DIAG` is optional per dae docs.

## Provenance & license

- SC2 support forward-ported from `lss717/linux-6.6` (Amlogic vendor-derived).
- eMMC fix derived from vendor 4.9.180 / `devmfc`.
- Packaging: `ophub/amlogic-s9xxx-openwrt`; rootfs: official ImmortalWrt 25.12.2.
- Kernel patches are GPL-2.0-only, consistent with the Linux kernel and the
  upstream sources they derive from.
