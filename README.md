# Amlogic S905X4 (Meson SC2) — mainline kernel + OpenWrt build scripts

Build scripts, kernel patches/configs and board support for running OpenWrt
25.12.6 (Linux 6.12.112) on the Amlogic S905X4 (Meson SC2) SoC, targeting the
Vontar X4 Gigabit TV box (4 GB RAM, RTL8211F Gigabit Ethernet, BCM4339 SDIO
Wi-Fi, FD6551 front LED).

The kernel is built from the OpenWrt release kernel tree plus forward-ported
vendor SC2 support. Packaging uses `ophub/amlogic-s9xxx-openwrt` with an
official OpenWrt rootfs.

## Custom packages / 自定义软件包

Baked into the rootfs:

- `luci-app-amlogic`, `luci-theme-argon`, `luci-app-argon-config`,
  `luci-i18n-argon-config-zh-cn`
- `libdrm`, `libmesa-panfrost` (Panfrost render node + EGL/GLES 3D)
- `honk`, `luci-app-honk`, `luci-lib-daeuniverse`,
  `luci-i18n-daeuniverse-zh-cn`, `vmlinux-btf-builtin` (honk only, not dae)
- `easytier`, `luci-app-easytier`, `luci-i18n-easytier-zh-cn`

Disabled by default / intentionally not included:

- Docker stack (`luci-app-dockerman`, `dockerd`, `containerd`, `runc`)
- `luci-app-frpc`, `luci-app-frps`
- `dae` / `luci-app-dae`

To turn off a bundled custom package, remove or comment its
`CONFIG_PACKAGE_<name>=y` entry in the ImageBuilder package section of
`board/ophub-customization.patch` (the patched `config/imagebuilder/config`).
For an externally downloaded APK, also remove its download entry from
`custom_packages()` in the same patch. Regenerate the patch with
`git -C deps/amlogic-s9xxx-openwrt diff` after editing (do not commit inside the
ophub clone), then rebuild the rootfs:

```sh
./scripts/build-firmware.sh --skip "1 2 3"
```

## Build

Run as a normal user (NOPASSWD sudo required):

```sh
./scripts/build-firmware.sh
```

The script bootstraps missing dependencies (prebuilt OpenWrt toolchain,
OpenWrt 25.12.6 source and pinned ophub) and drives the build, verification and
packaging stages.

Script options:

- `--from N` — resume from stage N (artifacts from earlier stages must exist)
- `--skip "1 2 3"` — skip the specified stages
- `--probe-mirror` — re-probe and cache the OpenWrt package mirror, without building
- `--deliver` — move the output image as-is to host `Downloads/` (WSL) or local
  `~/Downloads/` and remove the out copy

By default the image is left under `deps/amlogic-s9xxx-openwrt/openwrt/out/`.

## Repository layout

| Path | Contents |
|---|---|
| `patches*/` | Forward-ported SC2 and OpenVFD kernel patch series |
| `config/` | Board overlay config (`sc2-board-overlay.config`), OpenWrt target seed and canonical kernel config snapshot |
| `board/s905x4/` | Board bootfs and rootfs overlay |
| `board/ophub-customization.patch` | Customizations against the pinned ophub upstream |
| `scripts/` | Build scripts and board/eMMC helpers (`build-firmware.sh`, `apply-board-overlay.sh`, `emmc-boot/`) |

## Patch series (6.12.112)

1. `0001` clk: meson: SC2 clock controller (secure PLL via SMCCC, mpll locking, clk-regmap, clock/reset bindings)
2. `0002` pinctrl: meson: SC2 pinctrl driver + GPIO binding
3. `0003` arm64: dts: amlogic: SC2 S905X4 boards (ah212 / gbit / hk1-rbox-x4) + bifrost GPU dtsi + PWM binding
4. `0004` mmc: meson-gx: SC2/S4 eMMC fix (24 MHz clkin0, CMD_CFG_ERROR, s4-mmc compatible)
5. `0005` auxdisplay: openvfd: OpenVFD LED display driver (FD628/FD650 family incl. FD6551; SW/HW I2C + SPI)
6. `0006` auxdisplay: openvfd: fix 6.12 `-Werror` build failures
7. `0007` thermal: amlogic: read trim_info from the second memory resource on SC2 (backport of Heiner Kallweit's fix)
8. `0008` arm64: dts: amlogic: enable Panfrost GPU on SC2 (mainline `arm,mali-bifrost` compatible fallback, no OPP/regulator override)

## Provenance & license

- SC2 support forward-ported from `lss717/linux-6.6` (Amlogic vendor-derived).
- eMMC fix derived from vendor 4.9.180 / `devmfc`.
- OpenVFD driver forward-ported from `lss717` (OpenVFD V1.4.2).
- SC2 thermal trim fix backported from Heiner Kallweit (via `warpme/minimyth2`).
- Packaging: `ophub/amlogic-s9xxx-openwrt`; rootfs: official OpenWrt.
- eMMC boot scripts adapted from `devmfc/debian-on-amlogic`.
- Kernel patches are GPL-2.0-only, consistent with the Linux kernel and the
  upstream sources they derive from.
