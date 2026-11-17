# 迁移 / 复现指南（S905X4 OpenWrt + honk/doona 内核移植）

> 目的：换机器 / WSL 重置后，凭本文 + 项目仓库即可完整复现固件构建。
> 更新：2026-11-17。配套规则见 `AGENTS.md`，技术细节见 `README.md`。

## 0. 一句话架构

**OpenWrt 25.12.6 官方内核树（6.12.112，官方源码+补丁队列+配置，kmod ABI 天然对齐）
+ 本仓库前向移植的 SC2 补丁 + 板级 config 片段 + ophub 打包 + 官方 OpenWrt rootfs。**
不是 vanilla kernel.org 内核；目标让官方 feed 的 kmod 直接 `apk add` 加载，并原生 BTF 跑 **honk**（eBPF 透明代理，内置 **doona** 网页面板）。

> **代理目标变更（2026-11-17）**：原目标 `daed` 已归档停更，改用 daeuniverse 新引擎 **honk** + 网页面板 **doona**，
> 依官方指南 <https://daeuniverse.org/zh-CN/openwrt/>。内核侧需求不变（原生 BTF + eBPF，honk 需内核 ≥6.12，我们 6.12.112 满足）。
> 安装/验证步骤见 §7 第 7 项。历史 daed 安装/验证记录保留在 `docs/PORTING-PLAN.md`（工作日志，不重写）。

## 1. 唯一必需携带物

**项目仓库 `amlogic-s905x4-openwrt-script/`**（git，远端
`https://github.com/PC6live/amlogic-s905x4-openwrt-script.git`，私有）。它包含全部「我们的」工作：

| 路径 | 内容 |
|---|---|
| `patches-6.12.112/0001..0007` | SC2 clk/pinctrl/dts/mmc-907/openvfd 前向移植补丁（纯源码） |
| `config/sc2-board-overlay.config` | **板级启用片段（单一可信源）**：SC2 驱动+cpufreq+reset+PWM+串口+BTF+OPENVFD+ABI 约束 |
| `config/kernel-openwrt-6.12.112.config` | 完整 .config 快照（生成产物，精确复现用） |
| `scripts/apply-board-overlay.sh` | 官方 config + 片段 → olddefconfig → 逐项验证无丢弃 |
| `board/s905x4/` | ophub 板级支持：bootfs（bootscript/box-config）+ rootfs overlay（network/dhcp/openvfd/安装脚本 eMMC root 钉住） |
| `board/ophub-customization.patch` | 对 ophub 上游的定制 diff（meson-sc2 family、依赖复用、ImageBuilder 镜像） |
| `scripts/emmc-boot/` | eMMC 单独启动修复（devmfc multiboot 适配 + 只读探测） |
| `README.md` / `AGENTS.md` / `spec.md` | 构建方法、规则、降级方案 |

**其余全部可下载 / 可再生**，不必携带（见 §2）。旧 vanilla 内核树、lss717 源、旧 staging/备份均已移入工作区 `.trash/`（可逆）。

## 2. 依赖下载清单（新机器准备）

设工作区根 `W=~/s905x4-kernel`。

1. **项目仓库**：`git clone git@github.com:PC6live/amlogic-s905x4-openwrt-script.git "$W/amlogic-s905x4-openwrt-script"`
2. **OpenWrt 25.12.6 源码**（含内核树）：下载 OpenWrt 25.12.6 source（`openwrt-25.12.6-src.tar.gz` 或 git tag v25.12.6），解压到 `$W/openwrt-25.12.6-src`。
   - 内核树准备后位于 `build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-6.12.112`。
   - **准备内核树前**，把 `patches-6.12.112/0001..0007` 拷入 `target/linux/armsr/patches-6.12/900-0001..900-0007`，让 OpenWrt 在准备时应用。
3. **预编译 toolchain**（禁止自编 GCC）：
   `openwrt-toolchain-25.12.6-armsr-armv8_gcc-14.3.0_musl.Linux-x86_64.tar.zst`
   来自 <https://downloads.openwrt.org/releases/25.12.6/targets/armsr/armv8/>，解压到 `$W/toolchains/`。
   前缀 `aarch64-openwrt-linux-musl-`。
4. **ophub 打包**：`git clone https://github.com/ophub/amlogic-s9xxx-openwrt "$W/amlogic-s9xxx-openwrt"`，
   应用 `board/ophub-customization.patch`（meson-sc2 family + 本地依赖复用）。
5. **官方 OpenWrt rootfs**：`openwrt-25.12.6-armsr-armv8-generic-rootfs.tar.gz`（ophub release 或 OpenWrt 官方），
   放入 `$W/amlogic-s9xxx-openwrt/openwrt-armsr/`。

## 3. 复现构建步骤

### 一键脚本（推荐）

普通用户（非 root，需 NOPASSWD sudo）在仓库根目录执行：

```sh
./scripts/build-firmware.sh
```

脚本按 8 阶段自动跑完整链路（内核编译 → ABI 校验 → staging tarball → 板级 overlay 同步 →
imagebuilder 重建 rootfs → remake 打包 → 离线校验 → 交付 Downloads）。控制台只显示阶段与进度，
完整输出写入工作区 `build-firmware.log`（每次启动覆盖）；失败时打印日志末尾 25 行。
路径由脚本自身位置推导，无需手填。构建期默认走中科大镜像（`IB_MIRROR=https://mirrors.ustc.edu.cn/openwrt`，
可用同名环境变量覆盖，或设为 `https://downloads.openwrt.org` 直连）；代理不写死，透传调用者 shell 的
`http_proxy/https_proxy`；`BUILD_LOG` 可改日志路径。
增量：`--from N` 从第 N 阶段续跑（之前阶段须已有产物）、`--skip "1 2 3"` 跳过指定阶段；
例如只改了内核而 rootfs 不变用 `--skip 5`，失败修复后从某阶段续跑用 `--from 5`。

### 手动步骤（参考 / 排错用）

下面逐步命令与脚本等价，便于单独排查某一阶段：

```sh
W=~/s905x4-kernel
TC=$W/toolchains/openwrt-25.12.6-armsr-armv8/openwrt-toolchain-25.12.6-armsr-armv8_gcc-14.3.0_musl.Linux-x86_64/toolchain-aarch64_generic_gcc-14.3.0_musl
K=$W/openwrt-25.12.6-src/build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-6.12.112
R=$W/amlogic-s905x4-openwrt-script

# (1) 配置：官方基线 + 板级片段（推荐，跨版本可移植）
"$R/scripts/apply-board-overlay.sh" "$K" "$TC/bin"
#   或精确复现快照：cp "$R/config/kernel-openwrt-6.12.112.config" "$K/.config"

# (2) 编译内核（非 root；env -u LD_LIBRARY_PATH 防沙箱旧 liblzma）
cd "$K"
env -u LD_LIBRARY_PATH PATH="$TC/bin:$PATH" STAGING_DIR="$TC" \
  make ARCH=arm64 CROSS_COMPILE=aarch64-openwrt-linux-musl- LOCALVERSION= -j"$(nproc)" Image dtbs modules

# (3) 打包 ophub 三件套到 kernel/stable/6.12.112/（modules_install INSTALL_MOD_STRIP=1，
#     tar --owner=0 --group=0 --numeric-owner；boot=vmlinuz/config/System.map，dtb=3 个 SC2 dtb，modules=6.12.112/）

# (4) 生成固件
cd "$W/amlogic-s9xxx-openwrt"
sudo env http_proxy=http://172.20.32.1:7897 https_proxy=http://172.20.32.1:7897 \
  ./remake -b s905x4 -k 6.12.112 -a false   # -a false 必须，否则下载 ophub 上游内核

# (5) 离线校验镜像（内核版本/模块 ABI/dtb/rootfs 25.12.6/box-config 无 cmd_pre_boot9/UUID 匹配）
# (6) 交付：cp img.gz 到 /mnt/c/Users/Administrator/Downloads/，文件名加 _YYYYMMDD-HHMM，核对 md5
```

## 4. ABI 硬验收（每次构建后必查）

- vermagic `6.12.112 SMP mod_unload aarch64`；`.ko` 的 `__crc_*` 数为 0（无 MODVERSIONS）。
- `.gnu.linkonce.this_module` 段 = **640 字节 (0x280)**（PREEMPT_NONE；loader 拒绝尺寸不符的模块）。
- `# CONFIG_MODVERSIONS/MODULE_SIG/KALLSYMS/PERF_EVENTS/BPF_EVENTS/KPROBES is not set`；
  `CONFIG_PREEMPT_NONE=y`、`CONFIG_LIST_HARDENED=y`、`CONFIG_DEBUG_INFO_BTF=y`。
- 这些由官方基线保证；板级片段只加驱动，不动 ABI 核心。

## 5. eMMC 单独启动修复要点（已 bake 进固件）

1. **多启动 env**（用户亲自写，红线）：`scripts/emmc-boot/aml-multiboot-setup.sh` 持久化
   `bootcmd`（boot_order sd usb emmc org）、`boot_emmc_parts="1 2 1c 1b"`（含 super `1b`）。
2. **MPT 对齐**：安装脚本 `BLANK1=708`，boot FAT32 落在工厂 Amlogic MPT `super` 偏移
   （708MiB/扇区 1449984），U-Boot 经 `mmc 1:1b` 读到（它用 MPT 不用 DOS MBR）。
3. **root 钉住**：安装时往 **eMMC p1 的 box-config** 注入 `cmd_pre_boot9=setenv root /dev/mmcblk2p2`
   （本机 eMMC=mmcblk2：mmc0=SDIO WiFi、mmc1=SD 槽）。共享 box-config 不碰 root，USB 保持 `/dev/sda2`。
   （早期共享 `cmd_pre_boot0=test ${devtype}=mmc` 会在 USB 误触发，已弃用。）
4. 启动地址：`os_addr=0x01000000`、`dtb_addr=0x04000000`、`dtbo_addr=0x04040000`（更高 dtb_addr 会崩 vendor U-Boot）。
5. 串口 921600 8N1，内核 console=ttyS0；`SERIAL_8250_RUNTIME_UARTS=0` 让 meson_uart 独占 ttyS0。

## 6. 已知坑（换版本务必注意）

- **config 继承缺口**：官方 armsr 通用 config 关闭板级驱动。换版本重生成基线后，必须用板级片段补回
  并逐项验证（`apply-board-overlay.sh` 会报丢弃）。曾踩：cpufreq、RESET_MESON、PWM、AUXDISPLAY。
- **符号命名**：cpufreq 核心 `CPU_FREQ`（有下划线），DT 驱动 `CPUFREQ_DT`（无下划线）；写错被 olddefconfig 静默丢弃。
- **6.18→6.12 符号差异**：`RESET_MESON_COMMON/AUX`、`COMMON_CLK_MESON_PHASE/SCLK_DIV` 在 6.12 不存在/不 select，片段已剔除。
- **OPENVFD** 在 `AUXDISPLAY` 菜单下，须 `AUXDISPLAY=y`。
- **thermal**：SC2 的 trim_info **不在 ao-secure**，主线 g12a 驱动硬读 `sec_AO+0x128` 读错寄存器
  （CPU probe `ver=0x32` → `-EINVAL`）。**0007 补丁**（backport Heiner Kallweit，via minimyth2 1752）
  让驱动优先读 dtsi 第二段 reg（cpu_temp `0x10328`、ddr_temp `0x10370`）直取 trim_info，无第二段才回退
  ao-secure；dtsi 第二段 reg 已在，无需改 DT。**已实机验证（#6）**：cpu-thermal idle 40°C→负载 51°C→回落，
  ddr-thermal 换源后正常（42→53→46°C），dmesg 无 probe 报错。
- `kmod-sched-bpf` 在 6.12 feed 不存在（主线移除 sch_bpf）；honk/doona 所需 BTF 由内核内置提供（见 §7 第 7 项）。

## 7. 当前状态 / 待办

- 最新固件经一键脚本构建并交付 Downloads：含 thermal DT（已编译）、`ip-full`+`coreutils-stdbuf`、
  LED 网络图标事件驱动（`openvfd-linkd`）、apk 换源 USTC。早期固件 **USB 启动到 OpenWrt 已串口实证**（#5）；
  **#6 已上机：CPU/DDR thermal 负载测试通过、cpufreq 正常并实测达 2.004GHz**（0007 补丁修复 CPU trim 读取）。
- 构建已收敛为一键脚本 `scripts/build-firmware.sh`（见 §3，支持 `--from`/`--skip` 增量）。
- 项目仓库本地 commit；**push 暂停**，由用户决定。

### 上机验证清单（刷 USB 启动后逐项）

1. 启动到 OpenWrt：串口见 `procd: - init -` / `br-lan`，无 `Kernel panic`；`uname -a` 应为 `6.12.112`。
2. LED 网络图标：不插网线应灭；插拔网线看 eth 图标随 carrier 亮灭（`openvfd-linkd` 生效）。
3. thermal：**已验证（#6）** cpu-thermal + ddr-thermal 两 zone 读数合理且随负载变化（0007 修复 CPU trim）。
4. 官方 kmod ABI：`apk add kmod-<某官方模块>` 后 `modprobe` 成功（vermagic 匹配，无符号 CRC 报错）。
5. cpufreq：**已验证（#6）** `schedutil` 随负载升降；默认 `scaling_max_freq=1800000`（1.8GHz），
   硬件最高 `2004000`（2.004GHz）——临时设 performance+抬 max 后四核均达 2.004GHz，CPU 温度 45→55°C，测后已恢复。
6. eMMC 冷启动：由用户自行刷写/分区后断电冷启验证（助手不执行设备写入）。
7. **honk + doona**（透明代理 + 网页面板，**待上机**）：依官方 <https://daeuniverse.org/zh-CN/openwrt/>，apk 安装。
   要点（适配我们**自建原生 BTF** 内核）：
   - **BTF 关键差异**：官方 OpenWrt 内核无 BTF，需 `vmlinux-btf` 包 + daeuniverse **kmods** 源那行；
     **我们内核 `CONFIG_DEBUG_INFO_BTF=y`、`/sys/kernel/btf/vmlinux` 已存在** → **不加 kmods 那行源**、
     **不装 `vmlinux-btf`**（若装会报 `breaks: vmlinux-btf`；官方排障即「删 kmods 行 → `apk update` → 重装」）。
     仅加 **packages** 源那行即可。
   - 导入签名密钥：`wget -O /etc/apk/keys/daeuniverse.pem https://openwrt.daeuniverse.org/public-key.pem`。
   - 加源 `/etc/apk/repositories.d/daeuniverse.list`（`FEED=https://openwrt.daeuniverse.org/25.12`，
     `DISTRIB_ARCH=aarch64_generic`）：`@daeuniverse $FEED/packages/$DISTRIB_ARCH/packages.adb`（**只此一行**）→ `apk update`。
   - 安装：`apk add honk@daeuniverse luci-app-honk@daeuniverse luci-i18n-daeuniverse-zh-cn@daeuniverse`
     （`v2ray-geoip`/`v2ray-geosite` 来自 OpenWrt 官方 feed）。**dae 与 honk 不能同时运行**。
   - 启用：`/etc/init.d/honk enable && /etc/init.d/honk start`。默认 `/etc/honk/config.dae` LAN=`br-lan`（与本盒子一致），初始全直连。
   - **doona 面板**：`http://192.168.1.253:9527/`（必须用 IP，honk 拒绝主机名；首次访问建管理员账号；纯 HTTP 仅限 LAN）。
   - 验证：honk 进程起来、eBPF 加载成功（`/sys/fs/bpf/` pins）、doona 可登录、透明代理跑通。
   - 版本参考（官方页）：honk `0.1.0-beta.6`、doona `0.1.0-rc.6`。升级：`apk upgrade honk luci-app-honk …`。

## 8. 工作区清理说明（2026-11-17）

保留：`amlogic-s905x4-openwrt-script`、`openwrt-25.12.6-src`、`toolchains`、`amlogic-s9xxx-openwrt`、`AGENTS.md`/`spec.md`/`tasks.md`。
移入 `.trash/`（可逆，按功能归类）：旧 vanilla 内核树（linux-6.18.59、linux-6.12.112）、lss717-linux-6.6（补丁已在仓库）、
package/（旧 staging/备份）、firmware/（devmfc 参考）、旧固件镜像、参考克隆（luci-app-amlogic）、research/、
被取代文档（PORTING-PLAN.md、ophub-readme.md）、一次性移植脚本与杂项。详见 `.trash/` 内分组。