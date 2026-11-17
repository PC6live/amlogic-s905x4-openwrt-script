# S905X4 (Vontar X4 Gigabit) 内核移植方案

> 目标：为 Amlogic S905X4 (Meson SC2, 四核 Cortex-A55) 电视盒子构建一个**自带 BTF 的主线内核**，
> 以运行 OpenWrt + **daed** (dae eBPF 透明代理)，最终用 **ophub/amlogic-s9xxx-openwrt** 打包成固件。
> 本文档记录架构决策、技术依据、前向移植方案、已完成进度与待办步骤。
> 更新时间：2026-11-14。
>
> **目标变更（2026-11-17）**：代理目标由 `daed`（已归档停更）改为 **honk** + 网页面板 **doona**
> （官方 <https://daeuniverse.org/zh-CN/openwrt/>）。内核侧需求不变（原生 BTF + eBPF）。
> 本文以下 daed 安装/验证条目为**历史工作日志**（daed 确曾装好并跑通 eBPF），保留不改写；
> 现行 honk/doona 安装与待办见 `MIGRATION.md` §7 第 7 项。

---

## 1. 背景与核心需求

- 设备：Vontar X4 Gigabit，SoC = Amlogic S905X4 = Meson **SC2**，CPU = arm,cortex-a55。
- 真正的需求是 **daed**。daed/dae 基于 eBPF CO-RE，要求内核开启 `CONFIG_DEBUG_INFO_BTF=y`
  （cilium/ebpf 读取 `/sys/kernel/btf/vmlinux`），以及一组 BPF/网络选项。
- 因此**必须自行编译内核**（掌握内核源码），而不是依赖他人预编译产物。

## 2. 最终架构决策（已确认）

**放弃 LEDE 框架**，改为：

```
自行构建独立主线内核 (mainline 6.18.59 + SC2 前向移植 + 907 eMMC 修复 + 原生 BTF/BPF)
        │  产出 Image / dtb / modules
        ▼
ophub/amlogic-s9xxx-openwrt 打包
        │  提供 OpenWrt 官方 rootfs + Amlogic 启动打包
        ▼
S905X4 可刷写固件 → 安装 daed 验证
```

- 我们**只负责提供内核**。ophub 负责 rootfs 与固件打包。
- ophub 内核输入格式 = 三个 tarball：`boot-xxx.tar.gz` / `dtb-xxx.tar.gz` / `modules-xxx.tar.gz`，
  来自一个内核仓库（默认 ophub/kernel，可用 `-r owner/repo -k version -u tag -a` 指定）。
- 用户偏好：**内核掌握在自己手上 / 从源码原生构建**，拒绝脆弱的预编译二进制 hack
  （已否决 kenzok8 的 detached-BTF shadow 方案）。

> **术语约定（用户纠正，2026-11-14，必须遵守）**：本文「本内核」= **我们自己的主线 6.18.59 内核 + SC2 补丁**
> （SC2 源码来自 lss717 / sib0ndt 的 6.6 仓库前向移植；907 eMMC 修复方向来自 devmfc）。
> **devmfc 不是内核基础**，其完整固件仅作「启动脚本 / 板级配置 / eMMC 修复方向」的参考。
> 凡涉及内核本身，一律表述为「自有内核 + 他们的补丁」，不再以 devmfc 作为对比基线。

## 3. 关键事实（Ground Truth）

| 来源 | SC2 支持 | BTF | 源码可得 | 结论 |
|---|---|---|---|---|
| 主线 Linux 6.18.x | **无**（无 clk-sc2 / pinctrl-sc2 / meson-sc2.dtsi） | 可原生开启 | 是 | 需前向移植 SC2 |
| devmfc 6.18.59-meson64 | **有**（已验证可在本盒子启动） | **无**（config 缺 DEBUG_INFO_BTF/DEBUG_INFO） | **否**（作者无时间整理上传） | 不能直接跑 daed；仅作 config/DTB 参考 |
| lss717/linux-6.6 (6.6.157) | **有完整 SC2 源码** | 可开启 | 是（已克隆） | **前向移植的源** |

- devmfc 固件 deb 已解包到 `~/reference/extracted/{image,headers}`：
  - `image/boot/config-6.18.59-meson64`：SC2 驱动均 `=y`（PINCTRL_MESON_SC2、COMMON_CLK_SC2_PLL、
    COMMON_CLK_SC2_PERIPHERALS、MMC_MESON_GX、DWMAC_MESON、STMMAC_PLATFORM、MESON_EE_PM_DOMAINS），
    但**缺** DEBUG_INFO_BTF / DEBUG_INFO / BPF_STREAM_PARSER / XDP_SOCKETS。
  - `image/boot/dtb-6.18.59-meson64/amlogic/meson-sc2-vontarx4-gbit.dtb`：**精确板级 DTB**。
  - 已反编译为 `~/reference/extracted/meson-sc2-vontarx4-gbit.dts`（1326 行，round-trip 编译通过，
    compatible = "vontar,x4","amlogic,ah218","amlogic,sc2"，model = "Vontar X4 Gigabit"）。

## 4. 基线选择

- **主线 6.18.59**（对齐 devmfc 已验证的 SC2 内核版本，便于参考其 config 与 DTB）。
- 已下载 `linux-6.18.59.tar.xz`（154844772 字节），
  sha256 = `53a55ac9863a5547e292b8e381d4e4c2240dd1127d5428a7c44dbc550be23963`，**校验 OK**，
  解包到 `~/s905x4-kernel/linux-6.18.59`。
- 6.18.59 与 6.18.62 在 kernel.org 均可得；选 .59 是为贴近 devmfc 已验证基线。

## 5. 前向移植方案（6.6 → 6.18）

### 5.1 路线选择：保留 6.18 框架 + 最小 vendor delta（Path A）

对比过两条路线：
- **Path A（采用）**：保留主线 6.18 的 meson clk/pinctrl 框架，仅复制 SC2 新增文件 + 移植少量 vendor 改动。
- Path B（否决）：整体覆盖 lss717 的 6.6 框架。会使框架倒退、且需修复 6.6 框架对 6.18 核心 API 的不兼容。

**采用 Path A 的依据（已逐项核实）**：
- `sc2.c` **完全自包含**：`MESON_PCLK` 调用 = 0，`MESON_COMP_` = 0，`clk_regmap_init` = 0，
  `meson_clkc_{syscon,mmio}_probe` = 0。它显式定义所有 `struct clk_regmap` 时钟，并在自己的
  `meson_sc2_probe()` 中手动给 `->map` 赋值后用 `devm_clk_hw_register()` 注册。
- 6.18 新增的 `clk_regmap_init()` **显式尊重预设 map**（`if (clk->map) return 0;`），
  因此 sc2.c 的手动赋值方式在 6.18 下仍然成立 → **clk-regmap.c/h 保持 6.18 原样**。
- 6.18 把 `MESON_PCLK` 宏改为 5 参并移到 `meson-clkc-utils.h`，但 sc2.c 不用该宏 → **无冲突**。
- 6.18 对 pinctrl 数据做了 const 化（groups/funcs/banks/pmx_data/pmx_banks 加 const）；
  sc2 的非 const 数据赋给 const 字段是合法的（待编译验证）。

### 5.2 需要复制的 SC2 新增文件（已完成）

clk/meson：
- `sc2.c`（6176 行）、`sc2.h`（320 行）、`sc2_clk_regmap.c`（236 行，secure div/mux/dyndiv ops，走 arm-smccc）
- `clk-secure.h`（vendor SMC 命令字 0x8200009A / 0x8200009B 及子命令）

pinctrl/meson：
- `pinctrl-meson-sc2.c`（1357 行，依赖 pinctrl-meson.h + pinctrl-meson-axg-pmx.h）

dt-bindings：
- `include/dt-bindings/clock/amlogic,sc2-clkc.h`
- `include/dt-bindings/gpio/meson-sc2-gpio.h`
- `include/dt-bindings/reset/amlogic,meson-sc2-reset.h`

dts：
- `arch/arm64/boot/dts/amlogic/meson-sc2.dtsi`
- `meson-sc2-s905x4-gbit.dts` / `meson-sc2-s905x4-ah212.dts` / `meson-sc2-s905x4-hk1-rbox-x4.dts`

> **dtbs 验证时补充复制**（首轮完整编译在 DTC 阶段暴露的缺失依赖）：
> - `include/dt-bindings/pwm/meson.h`（sc2.dtsi 第 16 行 include，vendor PWM 绑定，主线无）。
> - `arch/arm64/boot/dts/amlogic/mesong12a-bifrost.dtsi`（sc2.dtsi 第 19 行 include 的 GPU 节点，自包含无下游 include）。
> - `dt-bindings/mailbox/amlogic,mbox.h` 在 sc2.dtsi 中是**注释行**（`// #include`），无需处理。
> 补齐后 `make dtbs` 通过：meson-sc2-s905x4-gbit.dtb（32801 B）/ ah212（31714 B）/ hk1-rbox-x4（32891 B），0 错误。

> dtsi 使用通用驱动：reset = "amlogic,meson-s4-reset"，gpio-intc 回退 "amlogic,meson-gpio-intc"，
> mmc = "amlogic,meson-axg-mmc"，ao-secure = "amlogic,meson-gx-ao-secure"。
> **无需** SC2 专用 reset/pwrc/gpio-intc 驱动。

### 5.3 需要移植的共享文件 vendor delta（已完成）

只有 **3 处**共享框架文件改动（其余共享文件保持 6.18 原样）：

1. **`clk-pll.c`**：
   - 增加 `#include <linux/arm-smccc.h>` 与 `#include "clk-secure.h"`。
   - 追加 vendor secure PLL ops 代码块：`__meson_secure_clk_pll_set_rate` /
     `meson_secure_clk_pll_set_rate` / `meson_secure_clk_pll_round_rate` /
     `meson_secure_clk_pll_enable` / `meson_secure_clk_pll_disable` / `meson_secure_clk_pll_ops`。
   - 导出改为 `EXPORT_SYMBOL_NS_GPL(meson_secure_clk_pll_ops, "CLK_MESON")`（对齐 6.18 命名空间）。
   - 该块用到的 `meson_clk_pll_wait_lock`、`__pll_params_to_rate` 在 6.18 clk-pll.c 内均为 static，同文件可用。
   - **不**采纳 lss717 对 6.18 的倒退改动（frac_max 移除、NOINIT_ENABLED 移除、is_enabled 重排、pr_warn 文案）。
2. **`clk-mpll.h`**：增加 `#include <linux/spinlock.h>` 与 `meson_clk_mpll_data` 的 `spinlock_t *lock;` 字段。
3. **`clk-mpll.c`**：在 `mpll_set_rate()` 内加入 vendor 自旋锁保护
   （`spin_lock_irqsave` / `__acquire` … `spin_unlock_irqrestore` / `__release`）。保留 6.18 的 `mpll_init`。

### 5.4 命名空间适配（已完成）

- 6.18 将 meson clk 符号导出到 `CLK_MESON` 命名空间（`EXPORT_SYMBOL_NS_GPL(..., "CLK_MESON")`）。
- 已给 `sc2.c` 与 `sc2_clk_regmap.c` 追加 `MODULE_IMPORT_NS("CLK_MESON");`。

### 5.5 构建系统挂接（已完成）

- `drivers/clk/meson/Kconfig`：新增 `config COMMON_CLK_SC2`（default ARCH_MESON，select REGMAP/DUALDIV/MPLL/PLL/CPU_DYNDIV/VID_PLL_DIV）。
- `drivers/clk/meson/Makefile`：`obj-$(CONFIG_COMMON_CLK_SC2) += sc2.o sc2_clk_regmap.o`。
- `drivers/pinctrl/meson/Kconfig`：新增 `config PINCTRL_MESON_SC2`（select PINCTRL_MESON_AXG_PMX，default ARCH_MESON）。
- `drivers/pinctrl/meson/Makefile`：`obj-$(CONFIG_PINCTRL_MESON_SC2) += pinctrl-meson-sc2.o`。
- `arch/arm64/boot/dts/amlogic/Makefile`：新增 3 个 sc2 dtb 条目。

### 5.6 DTS 策略

- 暂用 **lss717 的 meson-sc2.dtsi + meson-sc2-s905x4-gbit.dts**（与 sc2.c 的时钟 ID 同源、保证一致）。
- 后续与 **devmfc 反编译 DTS**（精确 Vontar X4 板级）交叉核对 eMMC / 以太网 PHY / 蓝牙等板级差异，按需合并。

## 6. 907 eMMC 修复（已应用到 6.18）

- 历史缺陷：lss717 内核打包的固件 **eMMC 无法读取**。正确方向来自 devmfc。
- 修复参考：`~/s905x4-kernel/mmc-907.diff`（devmfc vs lss717 差异）+ `devmfc-meson-gx-mmc.c`。
- **已适配到 6.18 `drivers/mmc/host/meson-gx-mmc.c`**（6.18 该函数与 devmfc 几乎一致，干净套用）：
  1. **核心**：`meson_mmc_clk_init()` 的 mux-parent 循环内，`if (i == 0) ret = clk_set_rate(clk, 24000000);`
     （SC2/S4 需要 24MHz clkin0 初始化，源自 4.9.180）→ 第 453 行。
  2. `meson_mmc_start_cmd()`：`cmd_cfg |= CMD_CFG_ERROR;`（出错即停）→ 第 808 行。
  3. of_match 表（6.18 名为 `meson_mmc_of_match[]`）增加 `amlogic,meson-s4-mmc → meson_axg_data`（第 1336 行，与 devmfc 对齐；SC2 dtsi 实际用 `amlogic,meson-axg-mmc`，已匹配）。
- 应用脚本：`~/s905x4-kernel/mmc_fix.py`。**设备 eMMC 读取仍需运行时验证**。

## 7. 构建环境（已就绪）

- WSL2 Ubuntu 26.04，用户 `pclive`（**非 root**），HOME=/home/pclive，12 核，可用磁盘 ~944G。
- 交叉工具链：`aarch64-linux-gnu-gcc 15.2.0`（gcc-aarch64-linux-gnu）。
- BTF 工具：`pahole v1.31`（dwarves）。
- 依赖：bc / bison / flex / libssl-dev / libelf-dev / make / gcc 均已安装；sudo 免密。
- 代理：`export http_proxy=http://172.20.32.1:7897 https_proxy=http://172.20.32.1:7897`
  （172.20.32.1 = WSL 网关/Windows 主机，7897 = Clash mixed 端口；WSL2 NAT 不继承 Windows 代理，每个 heredoc 内需重新 export）。

## 8. 进度状态（严格区分阶段）

> 阶段定义：源码存在 ≠ config 生效 ≠ 编译成功 ≠ 离线检查 ≠ 设备启动。硬件结论需运行时日志。

- [x] 构建环境（工具链 + 依赖 + pahole）
- [x] 主线 6.18.59 源码下载 + sha256 校验 + 解包
- [x] SC2 新增文件复制（clk / pinctrl / dt-bindings / dts）
- [x] 共享文件 vendor delta 补丁（clk-pll.c / clk-mpll.h / clk-mpll.c）
- [x] 命名空间适配（sc2.c / sc2_clk_regmap.c）
- [x] Kconfig / Makefile / dts Makefile 挂接
- [x] **907 eMMC 修复应用到 6.18 meson-gx-mmc.c**
- [x] **内核 config（SC2 驱动 + 原生 BTF + dae BPF 选项）** — 以 devmfc config 为底叠加，olddefconfig 通过；
      `DEBUG_INFO_BTF=y`、`PAHOLE_VERSION=131`、BPF 核心选项均 `=y`（tproxy 为 `=m`，可加载）。
- [x] **meson clk/pinctrl 定向编译验证** — `make drivers/clk/meson/ drivers/pinctrl/meson/` **0 错误 0 警告**，
      sc2.o / sc2_clk_regmap.o / clk-pll.o / clk-mpll.o / pinctrl-meson-sc2.o 全部生成（前向移植源码层面验证通过）。
- [x] **完整编译产出 Image / dtb / modules + BTF** — `make Image dtbs modules` **0 错误 0 警告**：
      Image = 28411912 B；kernelrelease = 6.18.59；vmlinux 含 **.BTF 段（~5MB, 0x4cca85）+ .BTF_ids**（pahole 1.31 原生生成）；
      模块 1302 个（含模块 BTF）；SC2 clk/pinctrl 为 built-in。首轮失败仅在 DTC 阶段（缺 pwm/meson.h + bifrost dtsi，已补齐）。
      **离线证据充分；设备启动 / eMMC / daed 仍需运行时验证。**
- [x] 打包 ophub 格式 boot/dtb/modules tarball（btrfs built-in 重编译后；三 tarball 已注入 make-openwrt/kernel/stable/6.18.59/）
- [x] ophub SC2 板级支持 + devmfc bootfs 覆盖（ID 601/s905x4，静态校验通过；详见 §9d）
- [x] ophub 打包：自有内核 + ImmortalWrt rootfs → S905X4 固件（**已产出并离线校验**，详见 §9e）
- [x] 开机自动诊断收集脚本 boot-diag（写 boot FAT32，已 baked + 离线校验，详见 §9f）
- [ ] daed 安装与运行验证（BTF / eMMC / 网络）

## 9. 待办：内核 config 要点（任务 #23）

以 devmfc `config-6.18.59-meson64` 为参考底，叠加：
- SC2 驱动：`COMMON_CLK_SC2=y`、`PINCTRL_MESON_SC2=y`、`MMC_MESON_GX=y`、`DWMAC_MESON=y`、
  `STMMAC_PLATFORM=y`、`MESON_GXL_PHY`、`MESON_EE_PM_DOMAINS=y`、`ARCH_MESON=y`。
- **原生 BTF**：`DEBUG_INFO=y`、`DEBUG_INFO_BTF=y`（依赖 pahole）、`DEBUG_INFO_DWARF5`（按需）。
- **dae BPF/网络**：`BPF_SYSCALL=y`、`BPF_JIT=y`、`BPF_STREAM_PARSER=y`、`XDP_SOCKETS=y`、
  `NET_CLS_BPF=y`、`NET_ACT_BPF=y`、`NFT_TPROXY`（及 dae 文档要求的其余选项）。
- 交叉编译：`ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-`。

## 9b. ophub 打包流程与自定义内核注入（待执行 #25/#26）

> **重大发现（2026-11-14，已核实）**：ophub/amlogic-s9xxx-openwrt 的板级数据库
> `model_database.conf` **不支持 S905X4 / SC2**。其 Amlogic 支持最高到 **SM1（s905x3/s905d3）**，
> FAMILY 仅 g12a/g12b/gxbb/gxl/gxm/sm1，**无 meson-sc2**。因此「只提供内核即可」的前提需补充：
> 必须 (1) 自行添加 s905x4 板级条目；(2) 解决 SC2 的 u-boot / 启动链。
>
> **本地注入内核（方案 B，原生支持，无需 GitHub）**：`remake` 的 `download_kernel()` 中，
> 若 `${kernel_path}/${key}/${kernel_var}/` 目录已存在则**跳过下载**（"Kernel already exists locally"），
> sha256 校验仅在该目录含 `sha256sums` 时才执行。`kernel_path = make-openwrt/kernel`。
> `replace_kernel()` 要求目录内含三个 tarball：
> - `boot-<ver>.tar.gz` → 解出 `vmlinuz-<ver>` + `uInitrd-<ver>`（amlogic 复制为 zImage / uInitrd）；
> - `dtb-amlogic-<ver>.tar.gz` → 解到 `bootfs/dtb/amlogic/`；
> - `modules-<ver>.tar.gz` → 解到 `rootfs/lib/modules/<ver>/`（标准 modules_install 布局，含 kernel/ 子目录）。
> `kernel_name` 由 boot tarball 文件名推导（去 `boot-` 前缀与 `.tar.gz` 后缀），三者须一致。
>
> **u-boot 现状**：ophub u-boot 来自 `ophub/u-boot` 仓库 `u-boot/amlogic/overload/`（板级 u-boot.ext），
> 无 SC2。`need_overload` 由 `get_textoffset()` 判定（主线未打 TEXT_OFFSET 补丁 → yes → 需 UBOOT_OVERLOAD）。
> 本地仅有 devmfc 的 image/headers deb，**无 devmfc 完整固件 img.xz / u-boot**。
> 盒子现有 u-boot 已能启动 devmfc 主线 6.18（已验证）→ 复用 devmfc 启动链是最稳妥方向。
>
> **启动链兼容性（2026-11-14，已核实）**：自有内核 `Image` 与 devmfc 参考固件 `vmlinuz-6.18.59-meson64`
> 的 `get_textoffset` 探针 **word7 均为 `0000`**（都是未打 TEXT_OFFSET 补丁的主线 Image）→ 启动加载方式一致。
> ⚠️ **本段早期「依赖 SC2 u-boot.ext / uEnv.txt/extlinux」的设想已被 §9c 解包核实推翻**：
> devmfc 完整固件实际**无 u-boot.ext、无 uInitrd、无 uEnv.txt/extlinux**，用的是 Armbian meson64「box-config」启动脚本方案。
> 正确结论以 §9c/§9d 为准：复用 devmfc 的**启动脚本**（aml_autoscript/bootscript/boot.config/box-config），内核为自有。
> devmfc 板级 dtb 命名为 `meson-sc2-vontarx4-gbit.dtb`（Vontar X4 千兆），本地参考已含该 dtb 及其反编译 dts；
> 本内核当前产出为 `meson-sc2-s905x4-{gbit,ah212,hk1-rbox-x4}.dtb`（来自 lss717）。**首刷用本内核自带 gbit dtb**（绑定匹配，见 §9c「DTB 绑定核实」）；devmfc dtb 为拆分 clkc 绑定，与本内核单一体 sc2.c 不兼容，仅作板级参考。
> devmfc config `CONFIG_DEBUG_INFO_BTF` 未开启（印证必须自编译内核）。
>
> **打包进度（#25，本地已产出，路由无关）**：`~/s905x4-kernel/package/` 下
> `modules-6.18.59.tar.gz`（22MB，1302 .ko，cross-strip，含 kernel/ 子目录）、
> `dtb-amlogic-6.18.59.tar.gz`（3 个 SC2 dtb）、`vmlinuz-6.18.59`（28MB Image）已就绪。
> 尚缺 `uInitrd-6.18.59`（需 mkimage/u-boot-tools + initramfs，属启动链决策的一部分）与 `boot-6.18.59.tar.gz` 封装。
> 本内核 `kernelrelease=6.18.59`（无 -meson64 后缀）。
>
> **打包路线（2026-11-14，用户已确认 = 路线 B）**：留在 ophub，自定义 s905x4 板级条目 +
> 从 **devmfc 完整固件 img.xz（用户提供）** 提取 SC2 u-boot.ext / 启动脚本导入。
> 注：原路线 A 设想的 `devmfc/amlogic-s9xxx-openwrt` 仓库**不存在**（用户纠正），已废弃。
>
> **ophub 注入点（已勘察， Route B 施工依据）**：
> - 板级条目：`make-openwrt/openwrt-files/common-files/etc/model_database.conf`，15 列
>   （ID:MODEL:SOC:FDTFILE:UBOOT_OVERLOAD:MAINLINE_UBOOT:BOOTLOADER_IMG:DESC:KERNEL_TAGS:PLATFORM:FAMILY:BOOT_CONF:CONTRIBUTORS:BOARD:BUILD）。
>   新增 s905x4 行：FAMILY=`meson-sc2`、FDTFILE=`meson-sc2-vontarx4-gbit.dtb`、UBOOT_OVERLOAD=`u-boot-<sc2>.bin`、
>   **MAINLINE_UBOOT=NA、BOOTLOADER_IMG=NA**（不写 eMMC/u-boot，仅 overload，符合约束）、BOARD=`s905x4`、BUILD=yes。
>   最近模板 = SM1/s905x3（X96-Max+，ID 501+）。
> - u-boot 数组：`remake` 第 107-112 行有 `uboot_meson_<family>` 数组；`family_rename="${FAMILY//-/_}"`（第 720 行）
>   → 需新增 `uboot_meson_sc2=( "<sc2>.bin" )`。overload 文件放 `make-openwrt/u-boot/amlogic/overload/u-boot-<sc2>.bin`
>   （ophub/u-boot 仓库无 SC2，须手动放 devmfc 提取件；u-boot 下载逻辑第 497-510 行）。
> - 启动脚本覆盖：`remake` 第 916-924 行支持 `platform-files/<plat>/bootfs` 与 **`different-files/<board>/bootfs`** 逐板覆盖。
>   amlogic 默认无 bootfs 模板（platform-files/amlogic 仅 rootfs/etc/inittab）→ 用 `different-files/s905x4/bootfs/`
>   放入 devmfc 已验证的 uEnv.txt / extlinux / aml_autoscript / u-boot.ext 等启动件，最稳妥。
> - 内核本地注入：`make-openwrt/kernel/stable/6.18.59/` 放 boot/dtb/modules 三个 tarball（download_kernel 见目录即跳过下载）。
>
> **Route B 施工步骤**：
> 1. 用户提供 devmfc SC2 完整固件 img.xz（其盒子已验证的 6.18.59-meson64 版本）→ 解包提取 boot 分区：
>    u-boot.ext（SC2 overload）、uEnv.txt/extlinux/aml_autoscript 启动脚本、uInitrd 结构、确认板级 dtb 名。
> 2. 扩展 ophub：加 s905x4 板级行 + `uboot_meson_sc2` 数组 + 放 devmfc u-boot.ext 到 overload 目录 +
>    `different-files/s905x4/bootfs/` 覆盖启动件。
> 3. 补齐内核 boot tarball：生成 uInitrd（mkimage/u-boot-tools + initramfs，参考 devmfc 结构）→ `boot-6.18.59.tar.gz`；
>    dtb tarball 改用/补充 devmfc 已验证的 `meson-sc2-vontarx4-gbit.dtb`（首刷优先）。
> 4. 本地注入三个 tarball 到 `make-openwrt/kernel/stable/6.18.59/`。
> 5. 准备 OpenWrt armsr rootfs tarball（官方 OpenWrt 或 ImmortalWrt，版本待用户确认）。
> 6. `sudo ./remake -b s905x4 -k 6.18.59 -a false` → `openwrt/out` 固件。
> 7. 刷写由**用户执行**（不碰 eMMC/u-boot）→ 安装 daed 验证 BTF/eMMC/网络。
>
> **待用户提供**：(1) devmfc SC2 完整固件 img.xz（建议放 `~/s905x4-kernel/incoming/`）；(2) OpenWrt rootfs 来源/版本确认。

**本地打包流程**（ophub/amlogic-s9xxx-openwrt）：
1. `git clone --depth 1 https://github.com/ophub/amlogic-s9xxx-openwrt.git`
2. 安装依赖：`sudo apt-get install -y $(cat make-openwrt/scripts/ubuntu2404-make-openwrt-depends)`
3. 根目录建 `openwrt-armsr/`，放入 OpenWrt rootfs：`openwrt-armsr-armv8-generic-rootfs.tar.gz`
   （Target = Arm SystemReady EFI / Subtarget = armv8 / Profile = Generic EFI Boot / Images = tar.gz；
   可用官方 OpenWrt 或 ImmortalWrt 25.12，后者默认开 BTF）。
4. `sudo ./remake -b s905x4 -k 6.18.59 -r <owner/repo> -u <tag> -a false`，产物在 `openwrt/out`。
   - `-b` 板级代号（见 `make-openwrt/openwrt-files/common-files/etc/model_database.conf` 的 BOARD；需确认 s905x4 条目及其 dtb 映射）。
   - `-r` 内核仓库（默认 ophub/kernel）；`-u` tag 后缀（stable/flippy/beta）；`-k` 内核版本；`-a false` 锁定指定版本不自动升级。

**自定义内核注入（关键决策点）**：ophub 默认从 GitHub kernel repo 的 releases 下载
`boot-<ver>.tar.gz` / `dtb-<ver>.tar.gz` / `modules-<ver>.tar.gz`。要用我们自编译的内核，两条路：
- **方案 A（标准）**：自建 GitHub repo + release，上传我们的三个 tarball，`remake -r 我们的/repo -k 6.18.59 -u <tag> -a false`。
  需要用户的 GitHub 账号与上传授权。
- **方案 B（本地注入）**：克隆 ophub 仓库后检查 `remake`/`build_openwrt` 脚本的内核下载/缓存逻辑，
  若支持本地 tarball 缓存目录则预放置我们的 tarball 以跳过下载（更离线、但需核对脚本，避免 hack）。
- **tarball 内部布局的权威参考**：`ophub/amlogic-s9xxx-armbian` 的 `compile-kernel` 目录
  （定义 boot/dtb/modules 三个 tarball 内的文件名与路径，如 `lib/modules/<ver>/`、`dtb/amlogic/*.dtb`、Image/config/System.map 等）。
  打包前必须先克隆该参考确认布局，再据此生成我们的 tarball。

## 9c. devmfc 启动链解析 + Route B 集成细化（2026-11-14，已解包核实）

固件 `~/reference/Devmfc_Debian-Trixie_6.18.59-meson64_Minimal-26.10.26.img.xz`（115MB）已解压到
`~/s905x4-kernel/firmware/devmfc.img`（1.02GiB）：p1=FAT32 boot（256MiB，offset 16MiB），p2=ext4 rootfs。
boot 分区已提取到 `~/s905x4-kernel/firmware/boot/`。

**devmfc 启动方案（Armbian meson64 "box-config" 方案，与 ophub 不同）**：
- 启动件：`aml_autoscript`/`s905_autoscript`/`emmc_autoscript`/`cfgload`/`boot.scr`/`bootscript`（均为 mkimage 封装的 u-boot 脚本）+ `boot.config`（文本）+ `box-config/`（逐盒配置）+ `boxguess.scr`（自动识别）。
- **无 u-boot.ext，无 uInitrd，无 uEnv.txt/extlinux**。`boot.config` 明言 `rd_img=`（"Our kernels don't need initramfs by default"）。
- 流程：盒子出厂 u-boot → `aml_autoscript` → `bootscript`：读 `boot.config` → boxguess 选盒 → 依次加载
  `kernel-6.x.y` / `kernel-6.18.y` / `kernel-<release>` / `box-<box>` 配置累加 bootargs → 载 dtb →（可选 overlay/initrd）→ 载 vmlinuz → `booti`。
- 关键地址：`os_addr=0x02000000`、`dtb_addr=0x04000000`、`rd_addr=0x13000000`；`booti ${os_addr} ${rd_addr} ${dtb_addr}`（无 initrd 时 rd_addr="-"）。
- root 默认 `/dev/sda2`（USB）或 `/dev/mmcblk${devnum}p2`（SD/eMMC）。
- 本盒配置 `box-config/box-vontarx4_gigabit.config`：`dtb_img=dtb-${release}/amlogic/meson-sc2-vontarx4-gbit.dtb`，
  加载 `s4-default-mainline.config`（SC2 与 S4 共用：bootargs `watchdog.stop_on_reboot=0 pd_ignore_unused clk_ignore_unused`）。
- `kernel-6.x.y.config`：`rootfstype=ext4`（Debian），bootargs `root=${root} rootfstype=${rootfstype} rootwait rw console=tty0 coherent_pool=2M net.ifnames=0 ...`。
- **结论**：自有内核（主线 6.18 + SC2 补丁）与 devmfc 参考固件同为未打 TEXT_OFFSET 补丁的主线 Image，`booti @0x02000000` 启动方式一致 → 复用此**启动脚本方案**最稳妥，**无需 u-boot.ext / 无需自研 SC2 u-boot**。（复用的是 devmfc 的启动脚本，内核仍是自有的。）

**官方 README 交叉核实（devmfc/debian-on-amlogic「Boot process」，2026-11-14）**：
- 启动脚本使用盒子**出厂 vendor bootloader**，镜像内**不含 bootloader**；**不 chain-load** 任何 bootloader。
- **不安装 multiboot、不修改 bootloader 环境**（与 aml_autoscript 中 `saveenv` 被注释一致）→ 几乎不可能 brick；
  代价是每次需用**复位键（牙签法）**触发从 SD/USB 启动。
- 如需常驻 multiboot，须进 Linux 后手动跑 `/root/aml-multiboot-setup.sh`（**会**改 u-boot 环境，有小概率 brick）。
  **本项目不执行该脚本**（遵守「不碰 eMMC/u-boot」约束），首刷用复位键即可。
- 以上与 §9c 解包脚本分析完全吻合；README 为高层说明，加载地址等细节以解包脚本为准。

**关键修复（已应用，重编译中）**：ophub rootfs 用 **btrfs+zstd**（`mkfs.btrfs`、`rootfstype=btrfs compress=zstd:6`），
而 devmfc 方案**无 initrd** → 根文件系统驱动必须 built-in。原 config `CONFIG_BTRFS_FS=m` 会导致无法挂载根 → 启动失败。
已改 `CONFIG_BTRFS_FS=y`（+`BTRFS_FS_POSIX_ACL=y`，自动选入 `ZSTD_COMPRESS/DECOMPRESS=y`），BTF 仍 `=y`，增量重编译 Image/modules/dtb。
其余无 initrd 启动所需均已 built-in：MMC_MESON_GX/MMC_BLOCK/EXT4/VFAT/FAT/USB_SUPPORT/XHCI/DWC3/DWC3_MESON_G12A/SCSI/BLK_DEV_SD/USB_STORAGE/DEVTMPFS(_MOUNT)=y。

**Route B 集成方案（B-devmfc：在 ophub 内复用 devmfc 启动方案）**：
- ophub 负责：rootfs 安装、磁盘镜像分区（p1 fat32 boot + p2 btrfs rootfs）、UUID、modules 注入。
- boot 分区用 `different-files/s905x4/bootfs/` 逐板覆盖为 devmfc 方案（aml_autoscript/bootscript/boot.scr/boot.config/box-config/boxguess 等），
  vmlinuz 换本内核 Image。**DTB 必须用本内核自带的 `meson-sc2-s905x4-gbit.dtb`**（见下「DTB 绑定核实」），
  `boot.config` 的 `dtb_img` 指向它；devmfc 的 dtb 仅作板级参考。
  `boot.config` 设 `release=6.18.59`、`box=vontarx4_gigabit`、`rd_img=`（空）；rootfstype 改 btrfs、root 用 devmfc 默认设备路径（/dev/sda2 或 /dev/mmcblkXp2，SD/USB 首刷够用）。
- 需对 ophub 做**少量板级适配**（属"扩展 ophub"的正当工作，非 hack）：
  1. s905x4 板级行 `UBOOT_OVERLOAD=NA`；让 `refactor_bootfs` 对本板**跳过 u-boot.ext 强制要求**（devmfc 方案不用 overload）。
  2. `replace_kernel` 默认要求 boot tarball 含 `uInitrd-<ver>`（第 962/964 行）→ 对本板放宽（无 initrd），或放占位 uInitrd（bootscript 因 rd_img 空而忽略）。
  3. 确保 devmfc 启动脚本覆盖不被 ophub 默认 bootfs 覆盖（different-files 在 platform-files 之后拷贝，胜出）。
- 风险：ophub 默认 amlogic bootfs 来源尚未完全确认（platform-files/amlogic 仅 rootfs/etc/inittab）；集成时核对拷贝顺序与 root=UUID 注入。

**DTB 绑定核实（2026-11-14，关键，纠正先前「用 devmfc dtb」设想）**：
- devmfc 板级 dts 的时钟控制器是**拆分绑定**：`clock-controller@0` = `amlogic,sc2-peripherals-clkc`（另有独立 PLL/AO clkc），
  reset = `amlogic,meson-sc2-reset`。这是 devmfc 自家 SC2 驱动（源码不可得）的绑定。
- 本内核前向移植自 lss717 的 `sc2.c` 是**单一体**时钟控制器：`compatible = "amlogic,sc2-clkc"`（sc2.c:6161），
  dtsi 用 `amlogic,sc2-clkc` + reset `amlogic,meson-s4-reset` + mmc `amlogic,meson-axg-mmc` + eth `amlogic,meson-g12a-dwmac`。
- **两者绑定不兼容**：用 devmfc dtb 启动本内核会因 clkc 无匹配驱动而失败。故**首刷必须用本内核自带 dtb**。
- 本内核 `meson-sc2-s905x4-gbit.dtb`（model "Amlogic S905X4"，sibondt）与所有本内核驱动匹配，且 WiFi 同为 **BCM4339**
  （与 devmfc Vontar X4 一致），mmc 别名 mmc0=SDIO WiFi / mmc1=SD / mmc2=eMMC。是合适的首刷 dtb。
- devmfc `meson-sc2-vontarx4-gbit.dtb`/dts 仅作**板级差异参考**（eMMC 时序/PHY/LED 等），后续按需合并进本内核 dts，不可直接套用。
- pinctrl 绑定一致（双方均 `amlogic,meson-sc2-periphs-pinctrl`）。

## 9d. Route B 施工完成（2026-11-14，已静态校验，待 remake 运行验证）

**已完成（ophub 仓库 `~/s905x4-kernel/amlogic-s9xxx-openwrt`）**：
1. 板级条目：`model_database.conf` 新增 SC2 Family 块，ID **601** `Vontar-X4-Gigabit`，SOC=s905x4，
   FDTFILE=`meson-sc2-s905x4-gbit.dtb`，UBOOT_OVERLOAD/MAINLINE_UBOOT/BOOTLOADER_IMG=**NA**，FAMILY=`meson-sc2`，
   BOOT_CONF=`boot.config`，BOARD=`s905x4`，BUILD=yes。`clean_model_conf` 解析校验通过（NA→空）。
2. `remake` 适配（`bash -n` 通过）：
   - 第 114 行 `uboot_meson_sc2=()`（空数组 → overload 拷贝循环跳过）。
   - 第 964/966 行：amlogic 且 meson-sc2 时**不拷 uInitrd**（devmfc 无 initrd），仅 vmlinuz→zImage。
   - 第 992 行：`refactor_bootfs` 对 meson-sc2 **跳过 u-boot.ext 强制要求**。
   - BOOTLOADER_IMG 空 → 所有 bootloader 写镜像分支（837-876）跳过，`write_board_file=no` → **不向镜像写 bootloader**。
3. bootfs 覆盖：`make-openwrt/openwrt-files/different-files/s905x4/bootfs/` 已组装：
   devmfc 启动件（aml_autoscript/s905_autoscript/emmc_autoscript/cfgload/boot.scr/bootscript）+ `box-config/`（含 boxguess、
   box-vontarx4_gigabit、kernel-6.x.y、s4-default-mainline 等）+ 自定义 `boot.config`（box=vontarx4_gigabit、release=6.18.59、
   variant=mainline、rd_img=空）+ `dtb-6.18.59/amlogic/meson-sc2-s905x4-gbit.dtb`（本内核 dtb）+ `vmlinuz-6.18.59`（本内核 Image）。
   已改 `box-config/kernel-6.x.y.config` rootfstype=**btrfs**；`box-vontarx4_gigabit.config` dtb_img 指向本内核 dtb。
   aml_autoscript 核实：boot_script_order 首选 bootscript；boot_order=sd usb emmc org；**saveenv 注释掉 → 不改盒子 u-boot 环境**。
4. 内核本地注入：`make-openwrt/kernel/stable/6.18.59/` 已放 `boot-6.18.59.tar.gz`（vmlinuz+config+System.map，无假 initrd）、
   `dtb-amlogic-6.18.59.tar.gz`（3 SC2 dtb）、`modules-6.18.59.tar.gz`（1298 .ko，btrfs built-in）。download_kernel 见目录即跳过下载。

**待执行（#26，需用户输入）**：
- rootfs：`openwrt-armsr/*rootfs.tar.gz`（aarch64 armsr/armv8 generic）。来源待用户定（LEDE 自编译 / ImmortalWrt / 官方 OpenWrt）。
- 依赖：`sudo apt-get install -y $(cat make-openwrt/scripts/ubuntu2404-make-openwrt-depends)`（含 btrfs-progs/dosfstools/parted 等）。
- 运行：`sudo ./remake -b s905x4 -k 6.18.59 -a false`（需代理；会下载 ophub/u-boot 仓库，本板不用其 overload）。产物在 `openwrt/out`。
- **运行验证尚未做**：bootfs 覆盖与 ophub 默认 bootfs 的拷贝顺序、root= 设备路径（devmfc 默认 /dev/sda2 或 /dev/mmcblkXp2，首刷 SD/USB 够用；必要时改 UUID）、
  btrfs 根挂载、SC2 时钟/pinctrl/mmc 实际 probe 均需 remake 出固件 + 设备启动后以运行时日志确认。

## 9e. 固件产出 + 离线校验（2026-11-14，remake 成功）

**rootfs（用户确认 = 官方 ImmortalWrt）**：`immortalwrt-25.12.2-armsr-armv8-generic-targz-rootfs.tar.gz`
（9484390 B，sha256 `45b99a5a…c806` 校验 OK），放入 `openwrt-armsr/`（该目录需新建）。
选 generic profile（匹配 ophub `armsr-armv8-generic-rootfs` 约定，功能更全）。

**依赖坑（已修复）**：`ubuntu2604-make-openwrt-depends` **漏列 `parted` 与 `dosfstools`**。
首跑 remake 时 `parted` 静默失败（2>/dev/null）→ 镜像无分区表 → `losetup -P` 无分区可注册 →
`/dev/loop0p1` 不存在 → bootfs 挂载 10 次失败（dmesg `Can't lookup blockdev`）。
**非网络/非 WSL 内核限制**（内核 CONFIG_MSDOS_PARTITION=y、partscan=1 均正常）。
补装 `sudo apt-get install -y parted dosfstools` 后第二跑成功。`uuidgen` 缺亦无碍（remake 先用 /proc/sys/kernel/random/uuid）。

**网络注意**：首跑 `luci-app-amlogic` 克隆曾报 `GnuTLS recv error (-110)`（代理 TLS 抖动），**非致命**，脚本重试后继续；第二跑全部依赖已缓存跳过。

**产物**：`openwrt/out/openwrt_amlogic_s905x4_k6.18.59_2026.11.14.img.gz`（152176125 B，解压后 1.6 GiB）。
`sudo ./remake -b s905x4 -k 6.18.59 -a false`，REMAKE_RC=0。

**离线校验（解压→losetup -P→挂载 p1/p2 逐项核实，已通过）**：
- 分区表 msdos：p1 fat32 383MiB（boot）/ p2 btrfs 1280MiB（ROOTFS，label ROOTFS）。
- bootfs：**自有内核** `vmlinuz-6.18.59`=29874184 B（= 本内核 Image）+ `zImage` 同尺寸；
  `dtb-6.18.59/amlogic/meson-sc2-s905x4-gbit.dtb`=32801 B（= 本内核 dtb）；另 ophub 标准路径 `dtb/amlogic/` 亦含 3 dtb。
  `boot.config`：box=vontarx4_gigabit / release=6.18.59 / variant=mainline / **rd_img=空**；
  `box-vontarx4_gigabit.config` dtb_img 指向本内核 dtb；`kernel-6.x.y.config` **rootfstype=btrfs**。
  启动件 aml_autoscript/bootscript/boot.scr/cfgload/box-config 均为 devmfc 方案（本内核复用其启动脚本）。
- rootfs：**ImmortalWrt 25.12.2 r38135**（armsr/armv8，aarch64_generic）；`lib/modules/6.18.59/` 含 1298 真实 .ko + 1298 扁平符号链接（ophub remake:979 标准行为，故 find 计 2596，**非异常**）。
- tar 报 `Cannot change ownership … Operation not permitted` 为 **FAT32 无 Unix 属主**所致，文件已正常写入，**良性**。

**已知非阻塞观察**：bootfs 残留 ophub 默认 amlogic 启动件（uEnv.txt/extlinux/boot.ini/u-boot.sd/u-boot.usb/boot-emmc.* 等），
未被本板覆盖；因出厂 u-boot 加载的是**本板 aml_autoscript（devmfc）→ bootscript → boot.config**，这些默认件不被引用，属惰性冗余，首刷无碍（后续可清理）。

**阶段界定**：以上为**打包成功 + 离线校验**。**设备启动 / SC2 clk·pinctrl·mmc probe / btrfs 根挂载 / eMMC 读取 / daed·BTF 运行仍待刷写后运行时日志确认**（#27）。
刷写由**用户执行**（复位键触发 SD/USB 启动；不碰 eMMC/u-boot，不跑 multiboot 安装脚本）。

## 9f. 开机自动诊断收集脚本 boot-diag（2026-11-14，已 baked + 离线校验）

**目的**：固件「能进用户态但启动不成功 / 功能异常」时，**无需网络**即可取诊断日志。
用户有 USB-TTL 自行抓早期串口；本脚本覆盖用户态阶段（真正的早期 panic / 挂根失败仍靠串口）。

**设计**：收集器 `/usr/sbin/boot-diag`（POSIX sh / BusyBox，外部命令均带 timeout 守护，绝不阻塞启动）+ 两个 init 触发器：
- `boot-diag-early`（START=13，fstab/log 之后、网络之前）→ **早快照**：即使后续服务卡住也能拿到 kernel log + 设备 probe。
- `boot-diag-late`（START=99，网络/服务之后）→ **晚快照**：补全网络 / daed / BPF。
- 启用符号链接 `/etc/rc.d/S13boot-diag-early`、`S99boot-diag-late`（rc.common 经典格式，boot()→start()）。亦可手动 `boot-diag manual`。

**收集内容**：00 系统/cmdline/release · 01 完整 dmesg · 02 内核 config(/proc/config.gz) ·
03 **BTF**(/sys/kernel/btf/vmlinux 字节数 + DEBUG_INFO_BTF/BPF 选项) · 04 实际加载 DTB(model/compatible) ·
05 存储/mmc/**eMMC** · 06 btrfs 根挂载 · 07 clk/pinctrl · 08 网络/PHY · 09 daed/dae/bpffs · 10 模块+错误摘要 · 11 logread。

**落盘（主路径，不依赖网络）**：从根设备推导 boot 分区（p1），挂载 FAT32（候选回退 + 校验含 boot.config/vmlinuz 才认），
写到 **`/boot/boot-diag/<phase>-<时间戳>/`** + 同名 tar.gz，sync。PC 插 SD/USB 读 boot 分区即取。
挂载失败则保留 /tmp tar.gz 并告警；关键项同时镜像到 /dev/console。

**集成**：`different-files/s905x4/rootfs/{usr/sbin/boot-diag, etc/init.d/boot-diag-*, etc/rc.d/S*}`，
remake:927 叠加进 rootfs（/etc 为 btrfs 子卷）。重跑 remake 成功（RC=0，产物 +5KB）。

**离线校验（已通过）**：镜像 rootfs 内 boot-diag=5935B 可执行/LF；两 init 脚本可执行；
rc.d 符号链接完好且指向正确；内核 vmlinuz(29874184)/dtb(32801) 仍在 bootfs。

**串口注意**：本板控制台 = uart_B（AO uart，dtsi 推算物理 0xfe07a000，115200n8，stdout-path=serial0）。
当前 bootargs `console=tty0` 走 HDMI → 内核日志默认不上串口，脚本的 console 镜像亦然。
若要串口看内核日志，需改 bootargs 加 `earlycon` + `console=ttyAML0,115200n8`（**用户未选此项，可按需补**）。
u-boot 阶段输出仍走串口。**FAT32 落盘不受 console 路由影响，是可靠主路径**。

**阶段界定**：脚本已 baked + 离线校验；实际触发与落盘需设备启动后验证（#27）。

## 10. 关键路径清单

```
~/s905x4-kernel/
├── linux-6.18.59/                 # 主线源码（已移植 SC2，待编译）
├── lss717-linux-6.6/              # SC2 源（6.6.157, HEAD 416baab55）
├── devmfc-meson-gx-mmc.c          # 907 eMMC 修复参考
├── mmc-907.diff                   # 重建的 eMMC 修复 diff
├── ophub-readme.md                # ophub 打包说明（内核输入格式 / 参数）
├── forward_port.py / forward_port2.py  # 本次移植脚本（可复查）
└── PORTING-PLAN.md                # 本文档（WSL 副本）
~/reference/extracted/
├── image/boot/config-6.18.59-meson64        # devmfc config 参考
├── image/boot/dtb-.../amlogic/meson-sc2-vontarx4-gbit.dtb  # 精确板级 DTB
└── meson-sc2-vontarx4-gbit.dts              # 反编译 DTS（round-trip 通过）
```

## 11. 约束与注意事项（必须遵守）

- **不要用 root 编译**（当前 pclive 正确）。
- 源码/构建在 **WSL 内**（~/s905x4-kernel），不在 /mnt/c。
- 下载/网络/TLS/镜像错误：**停下并询问用户**，不自动换源、不手动下载、不循环重试。
- 大仓库克隆用 shallow + HTTP/1.1；必要时 gitee 镜像（需用户同意）。
- 不需要的文件**移入 .trash，绝不删除**；不做破坏性 WSL 操作（--unregister/reset）。
- 不修改设备 eMMC/U-Boot/当前启动配置；不跑备份/安装/刷机脚本；不自动格式化 USB 或重启盒子。
- SSH root@192.168.1.10:22 用既有私钥；**绝不**把密码/私钥写入项目。
- 工具节流：WSL 环境探测每任务一次，合并只读检查，不重复相同调用，不后台轮询。
- 硬件结论必须有运行时日志支撑；区分源码存在/config 生效/编译成功/离线检查/设备启动。

## 12. 风险与待验证项

- secure PLL ops 与 6.18 `__pll_params_to_rate`/`meson_clk_pll_wait_lock` 的签名兼容性 → **编译验证**。
- pinctrl const 化与 sc2 数据兼容性 → **编译验证**。
- gcc 15.2 较新，6.18 支持，但可能有新警告 → 编译观察。
- 6.18 `meson-gx-mmc.c` 已演进，907 修复需按上下文适配 → 应用后编译 + 设备 eMMC 验证。
- lss717 DTS 与 devmfc 精确板级 DTS 的差异（eMMC/以太网/蓝牙）→ 交叉核对，必要时合并。
- daed 所需 BPF 选项完整性 → 以 dae 官方文档为准逐项核对。
```
## 9g. 网络修复：主路由 → 旁路由 DHCP（2026-11-14，固件已重做+离线核验+交付，待运行时确认）

**运行时验证（用户首次启动成功，boot-diag early/late 日志）**：
- 内核 6.18.59 #2 SMP PREEMPT aarch64 启动；**BTF /sys/kernel/btf/vmlinux = 5235979 B（daed 前置满足）**。
- **eMMC mmcblk2（HBG4e 29.1GiB HS200）识别 + p1/p2 挂载 → 907 eMMC 修复运行时生效**。
- btrfs 根 /dev/sda2 挂为 / 与 /rom；bpffs /sys/fs/bpf 已挂载；DTB model "Amlogic S905X4"/compatible "amlogic,sc2"。
- 以太网 RTL8211F PHY Link Up 1Gbps/Full；WiFi BCM4339/2 固件已加载。

**网络不通根因（非硬件）**：盒子默认主路由模式。`99-default_network` 首启动把 eth0 设为
静态 LAN `192.168.1.1/24`（无 eth1 故无 WAN），与光猫网关 192.168.1.1 **冲突**；盒子未持有光猫
列表里的 .10（那是光猫给盒子 MAC 02:ad:32:01:01:c2 的租约记录，盒子静态配置从未 DHCP 领取）；
无默认路由。eth0 在 16s 快照 NO-CARRIER 为 netifd 套桥接时的瞬时重协商（光猫侧 1000M 已连接）。

**修复（旁路由 side-router，daed 标准形态）**：
- `different-files/s905x4/rootfs/etc/config/network`：lan（br-lan 桥接 eth0）`proto dhcp`（向光猫领 IP）。
- `different-files/s905x4/rootfs/etc/config/dhcp`：`dhcp lan/wan ignore 1` + odhcpd ignore（关盒子 DHCP 服务，光猫继续做 DHCP）。
- 防火墙保持默认（lan zone input ACCEPT → SSH/web 可达）；无需 NAT。
- 关键机制：`99-default_network` 有 `json_is_a network object && exit 0`，预置 network 配置即跳过自动生成 → 覆盖稳定生效。
- remake 的 `-p openwrt_ip` 默认 192.168.1.1，不传 -p 时其 sed 跳过，不冲突。

**重做+核验+交付**：`sudo ./remake -b s905x4 -k 6.18.59 -a false`（Kernel already exists locally，6 步全过，EXIT=0；
仅 FAT32 tar 属主良性警告）。离线挂载镜像核验：network.lan proto dhcp ✓、dhcp lan/wan ignore 1 ✓、boot-diag 仍启用 ✓。
新镜像 `openwrt_amlogic_s905x4_k6.18.59_2026.11.14.img.gz`（152191764 B，
sha256 4fefb45fe2da4a2deef8ad5e34d007b9246ccfaa5c17db8cac13e804642a0ce8）已交付
C:\Users\Administrator\Downloads（旧主路由版移入 Downloads/.trash 保留）。

**应用方式（二选一，用户执行）**：
1. 串口即时修复（USB-TTL，ttyAML0 login 已启用，无需重刷）：
   `uci set network.lan.proto='dhcp'; uci -q delete network.lan.ipaddr; uci -q delete network.lan.netmask; uci commit network;`
   `uci set dhcp.lan.ignore='1'; uci commit dhcp; /etc/init.d/network restart; /etc/init.d/dnsmasq restart`
2. 用新镜像重刷 USB（方法同上次）。
修复后盒子向光猫领 IP（大概率 .10），ping/ssh/web 该 IP 即可。daed 安装为下一步。

**最终状态（2026-11-14，网络可达性运行时已验证）**：用户选定静态旁路由 IP **192.168.1.253**。
- 发现 README 的 `-p` 选项在当前重打包流程**无效**：remake:1069 依赖 `bin/config_generate`（仓库不存在该文件），
  且 armsr 默认网络走 `board.d/99-default_network`，不走 config_generate。改用 different-files network 覆盖才真正生效。
- 配置：`network.lan proto static + ipaddr 192.168.1.253 + netmask 255.255.255.0 + gateway/dns 192.168.1.1`；dhcp lan/wan ignore 1。
- SSH 在线生效要点：`nohup ... &` 会随 dropbear 会话关闭被杀（首次失败，盒子仍 .4）；改用
  `start-stop-daemon -S -b -x /bin/sh -- /tmp/apply-net.sh`（sleep 2 后 network restart）真正守护化 → 成功切到 .253。
- 运行时验证：br-lan=192.168.1.253/24 UP；默认路由 via 192.168.1.1；公网 ping 223.5.5.5=8.7ms；
  DNS 解析 www.baidu.com OK（上游 192.168.1.1）；SSH 监听 192.168.1.253:22、Web 0.0.0.0:80。
- 镜像重做 EXIT=0，离线核验 static .253，交付 Downloads（152178265 B，
  sha256 4d27ea6e07dc2918b8361e87befd1718eb59ea6ee5b7a2c1e138007f9641ad25；旧 DHCP 版入 .trash）。
- **下一步：daed 安装与运行验证（ImmortalWrt 25.12 用 apk 包管理）。**

## 9h. apk 源切换 USTC + 固件同步 + daed 安装（2026-11-14）

**apk v3 无 --no-deps**：ImmortalWrt 25.12 用 apk-tools 3.0.5，`apk add` 没有 `--no-deps`
（首次安装因此报 `unrecognized option 'no-deps'` 退出）。改为**带依赖安装**：daed 用户态 7 包
+ 4 个错版 kmod（kmod-sched-bpf/sched-core/veth/xdp-sockets-diag，对应内核 6.12.103）。
这 4 个 kmod 装入 /lib/modules/6.12.103…/ 仅为惰性死文件，modprobe 只找我们的 6.18.59，不会加载；
daed 所需特性我们内核已全部具备（=y 或 =m 且 .ko 在位）。simulate 确认解析为 11 包 / 89.2 MiB。

**镜像源切换 USTC（用户指定）**：官方 downloads.immortalwrt.org 慢 → 改用中科大
`https://mirrors.ustc.edu.cn/immortalwrt/releases/25.12.2/…`（7 条索引 URL 全 200，盒子直连 OK）。
- 盒子：/etc/apk/repositories.d/distfeeds.list 换 USTC；官方源备份 distfeeds.list.official-backup（不删除）。
- **固件同步**：新建 different-files/s905x4/rootfs/etc/apk/repositories.d/distfeeds.list（USTC 7 条），
  ophub remake 末段覆盖 rootfs → 后续固件默认即 USTC 源。
- apk update（USTC）OK：11598 包，国内源速度快。

**残留进程教训**：后台 SSH 安装停掉 WSL 包装进程后，盒子端 apk 仍孤儿运行并占 DB 锁
（`Unable to lock database`）；需 kill 盒子端 apk+wget 释放锁后再装。

**下一步**：USTC 装完 daed → 加载自有内核模块（veth/nft_tproxy/nft_socket/xt_socket/inet_diag/udp_diag）
→ 启动 daed → 运行时验证（进程/eBPF/BTF/LuCI）。

## 9i. daed eBPF 加载失败根因 + CONFIG_BPF_EVENTS 修复（2026-11-14，重编中）

**运行时错误**：daed 1.27.0 启动监听 :2023 后 fatal：
`program local_tcp_sockops ... cannot use helper bpf_get_current_task#35`（procd respawn 循环）。

**根因（三方证实）**：dae 维护者 [issue #993](https://github.com/daeuniverse/dae/issues/993)：
内核 `CONFIG_BPF_EVENTS=n` 时不编译 `bpf_trace.o`（`kernel/trace/Makefile:91
obj-$(CONFIG_BPF_EVENTS) += bpf_trace.o`），而 `bpf_get_current_task` 助手在其中实现
（helpers.c 里 `bpf_get_current_task_proto __weak`，强定义在 bpf_trace.c）。
我们内核 `# CONFIG_KPROBES is not set` → KPROBE_EVENTS 开不了 → BPF_EVENTS=n。
`BPF_EVENTS depends on BPF_SYSCALL && (KPROBE_EVENTS||UPROBE_EVENTS) && PERF_EVENTS`（kernel/trace/Kconfig:810）。

**关键坑（实证）**：只开 KPROBES+KPROBE_EVENTS 时，olddefconfig 会**静默丢弃** KPROBE_EVENTS
（无告警）；必须同时开 **FTRACE=y**（KPROBE_EVENTS select TRACING，trace 子系统需 FTRACE），
KPROBE_EVENTS/BPF_EVENTS 才真正生效。

**配置变更**（.config.pre-bpf-events 备份原配置；.config.with-bpf-events 备份新配置）：
`KPROBES=y KPROBE_EVENTS=y UPROBES=y UPROBE_EVENTS=y FTRACE=y TRACING=y PERF_EVENTS=y(原有)`
→ olddefconfig 后 `BPF_EVENTS=y`。BTF=y / SC2 驱动=y / kernelrelease 6.18.59 均不变。

**修复路径**：重编 Image/dtbs/modules（build-bpf-events.log）→ 重打包 ophub tarball →
remake 固件 → 交付 Downloads → **用户重刷 USB** → 验证 daed eBPF 加载。
内建助手缺失无法运行时绕过，必须重编+重刷。

**重编核验（离线证据，2026-11-14 13:32）**：BUILD_EXIT=0，0 错误 0 警告；
`kernel/trace/bpf_trace.o` 已生成；auto.conf `BPF_EVENTS=y/KPROBE_EVENTS=y`；
`aarch64-linux-gnu-nm vmlinux` 含 `bpf_get_current_task`(T) + `bpf_get_current_task_proto`(D)；
.BTF/.BTF_ids 段仍在；新 Image=34056200 B（FTRACE/KPROBES 增大）。

**重打包两个坑（已解决）**：
1. `make modules_install` 产物带完整 DWARF5 调试段 → modules tarball 达 495MB。
   原打包做过 **strip-debug**：`find kernel -name '*.ko' -exec aarch64-linux-gnu-strip --strip-debug {} +`
   （保留 .BTF，剥离 .debug_*）→ 回到 22.6MB（nft_tproxy.ko 11696B 含 .BTF）。
2. modules_install 生成 `build`/`source` 符号链接（指向内核源码树），原 tarball 不含 →
   tar 前 `rm -f staging/lib/modules/6.18.59/{build,source}`。
- boot tarball=新 vmlinuz(Image)+config(含 BPF_EVENTS=y)+System.map；dtb 复用（配置修复不影响 dtb）。
- 三 tarball 注入 make-openwrt/kernel/stable/6.18.59/ → remake（remake-bpf-events.log）。

**remake + 交付（2026-11-14 13:39，离线核验通过）**：首次 remake 克隆 ophub/amlogic-s9xxx-armbian
遇 GnuTLS TLS 握手失败（Clash 代理瞬时干扰，git_pull_dir 自带 10×60s 重试）；停下询问用户，
curl/git ls-remote 复测代理恢复后重跑 → REMAKE_EXIT=0。
离线挂载核验：boot config `BPF_EVENTS=y/KPROBE_EVENTS=y/FTRACE=y/DEBUG_INFO_BTF=y` ✓；
boot vmlinuz=34056200B（新内核）✓；USTC distfeeds ✓；network static .253 ✓；dhcp ignore 1 ✓；boot-diag S13/S99 ✓。
新固件 `openwrt_amlogic_s905x4_k6.18.59_2026.11.14.img.gz`（155804130 B，
sha256 751a88da0a6afacb3475eb8313cc963d07991af31aaece4a5be1267fa0847cd2）已交付 Downloads（旧版入 .trash）。
**下一步：用户重刷 USB → 启动 → 验证 daed eBPF 加载（bpf_get_current_task 已具备）。**

## 9j. 重刷后启动失败根因 + dtb_addr 修复（2026-11-14，已重做固件+离线核验+交付，待重刷）

**现象**：用户重刷 BPF_EVENTS 固件后未启动、回落 eMMC；USB boot 分区无日志（属正常——devmfc 日志走串口 ttyAML0，不写 boot 分区文件）。

**根因（离线算术可证，非猜测）**：devmfc bootscript 默认 `os_addr=0x02000000`、`dtb_addr=0x04000000`，间隙恰 **32MB**；加载顺序=**先载 DTB 到 0x04000000，再载内核到 0x02000000**。
- 旧 Image `29874184B`(28.49MB) → 末端 `0x03c7d808`，距 DTB 余量 3680248B → 能启动。
- 新 Image(BPF_EVENTS 后)`34056200B`(32.48MB) → 末端 `0x0407a808`，**越过 dtb_addr 501768B**。内核后载入，把先载入的 DTB(`0x04000000..0x04008021`,32801B)**整段覆盖** → booti 读坏 DTB → 回落 eMMC。
- 新旧固件唯一启动相关变化=Image 尺寸(FTRACE/KPROBES 增大 4.18MB)。SC2 配置链(s4-default-mainline)不覆盖地址；仅 box-h96proplus/gx-default 有覆盖(非本盒)→ 实际用 bootscript 默认地址。

**修复（devmfc 现成 env import 机制，参照 box-h96proplus.config）**：在 `different-files/s905x4/bootfs/box-config/box-vontarx4_gigabit.config` 增加 `dtb_addr=0x08000000`、`dtbo_addr=0x08040000`（纯文本覆盖，无需改 bootscript/重生成 mkimage 头）。新间隙 96MB，内核末端 `0x0407a808` 距 DTB `0x08000000` 余量 ~63MB，未来内核增长也安全。**只改自有固件 boot 分区，不碰盒子 eMMC/u-boot。**

**重做 + 交付（2026-11-14 14:06，离线核验通过）**：预检 `git ls-remote` 两仓库 OK → remake `REMAKE_EXIT=0`（tar chown uid1000 告警=FAT32 不支持属主，良性；构建残留 loop 挂载已清理）。挂载核验：box config `dtb_addr=0x08000000` ✓；vmlinuz=34056200B ✓；`BPF_EVENTS/DEBUG_INFO_BTF=y` ✓；DTB 在 ✓；rootfs USTC ✓ / static .253 ✓ / boot-diag S13,S99 ✓。新固件 **155815495B**，sha256 `3c2ff632c8c2351d0f471b0eec2e475870e9552f3aa398dda8745fe7af55930c`，已交付 Downloads（boot-buggy 旧版入 `.trash/.pre-dtbfix`；repo out/ 备份 `.pre-dtbfix`）。
**下一步：用户重刷 USB → 启动 → 验证 daed eBPF 加载。**
**[2026-11-14 运行时纠正 → 见 §9k]**：串口实证表明实际阻塞于 **u-boot xHCI USB 崩溃循环**，读 DTB 时即 `abort_td()` BUG 复位，**从未走到“内核覆盖 DTB”那一步**。dtb_addr=0x08000000 离线仍成立，但不是当前运行时拦路虎。

## 9k. 串口波特率真相 + 运行时启动失败真因（2026-11-14，串口已可读；启动仍阻塞于厂方 u-boot xHCI）

**A. 串口乱码根因（已解决，运行时确认可读）**：S905X4 的 bootrom/u-boot 控制台波特率是 **921600**，不是 115200。
- 证据三重一致：① 自有 bootfs `box-config/s4-debug-mainline-y.config:11` = `earlycon=meson,0xfe07a000 console=${serial},921600n8`（devmfc 给 SC2 单独设 921600，正因为 bootloader 跑在此速率）；② LibreELEC《HK1 X4S (S905X4) hangs in u-boot》"Using a serial console (speed 921600)"；③ CoreELEC《Report about Amlogic S905X4 HK1 RBOX X4》"soldered UART (baudrate is 921600...)"。
- 之前 115200/9600 全乱码：921600÷115200=**8 倍欠采样**→结构化乱码；÷9600=96 倍→随机乱码。原始字节自相关 lag=8 周期即此比值（先前误判为字节重复，已纠正）。
- 注意区分：DTB `stdout-path=serial0:115200n8` 是**内核阶段**控制台；**bootloader 阶段=921600**。抓启动日志用 **921600, 8N1, 无流控**。
- 接线（社区另一常见坑，LibreELEC《Unreadable UART output on S905》=接错焊盘）：GND 必接、TX↔RX 交叉、3.3V 逻辑、**不接 VCC**、接真正控制台 UART 焊盘。
- 用户改 921600 后已抓到可读日志：`C:\Users\Administrator\Downloads\serial-boot.log`（15:28:59，100658B / 2880 行）。

**B. 运行时启动失败真因（串口日志实证，纠正 §9j 推断）**：盒子陷入 **u-boot xHCI USB 崩溃循环**，从未走到加载内核。
- 每循环：bootrom(`SC2:BL:635f8f...`) → u-boot 初始化 USB（`USB XHCI 1.10`、`2 USB Device(s) found`、`1 Storage Device(s) found`，**U 盘可识别**）→ autoboot 执行 bootscript（`## Executing script at 00020000`）→ 依次读取各 config 成功（kernel-6.x.y / box-vontarx4_gigabit / s4-default-mainline / boot.config；kernel-6.x.y-mainline-.config 等因 debug 为空不存在，属正常）→ **读完 boot.config(349B) 后下一个 USB 操作（`fatload` 读 DTB）立即 `BUG at ../drivers/usb/host/xhci-ring.c:496/abort_td()!` → `BUG!` → `resetting ...`** → bootrom 重来。
- 统计：**8 个 reset 循环、16 条 BUG、9 次 bootrom 启动**；`Starting linux`=0、`Using devicetree`=0（DTB 从未加载成功，更未到 `booti`）。
- **纠正 §9j**：dtb_addr 覆盖在离线算术上成立，但**不是运行时拦路虎**——u-boot 读 DTB 时就崩溃，到不了“内核覆盖 DTB”步骤。dtb_addr=0x08000000 修复仍有效（越过 u-boot 后会用到），当前阻塞在更前面。
- 根因定性：**厂方 u-boot 的 xHCI 错误处理缺陷**。u-boot 邮件列表《[PATCH v2 0/8] USB fixes: xHCI error handling》："abort_td() tries to stop the endpoint, but since it is already halted, this results in a context state error"；与具体 U 盘/传输相关（NXP LS1043ARDB 同类：FAT32 U 盘 `usb start` 即复位）。**属厂方 u-boot，按约束不碰 eMMC/u-boot，只能外部绕过。**

**C. 下一步（外部绕过，用户执行/决策）**：
1. **换 U 盘**（不同主控）或插 **USB 2.0 口**（避开 USB3.0 super-speed 的 abort_td 路径）/ 经 **USB2.0 hub** 强制 high-speed——社区最常见有效绕过。
2. 串口已可读且 `Hit any key to stop autoboot` 可中断 → 可在 u-boot 命令行手动 `usb start` / `fatload usb 0:1 ...` / `booti` 交互式定位（velvet-os x96 mini 有 `usb start` 时序绕过先例）。
3. 越过 u-boot USB 崩溃后，才轮到验证 dtb_addr 修复 → 内核启动 → daed eBPF（BPF_EVENTS 已具备）。

**状态区分**：串口可读=**运行时已确认**；启动成功=**仍未达成**（阻塞于厂方 u-boot xHCI，非自有固件问题）。

> 注：§9k 的"xHCI 崩溃循环"结论后续被纠正——真因是 34MB 内核 image_size 在 os_addr=0x02000000 处覆盖 DTB@0x04000000。见 §9l。

## 9l. 启动成功：os_addr 修复 + 进入 userspace + daed 验证（2026-11-14，运行时已确认）

- **真因（纠正 §9j/§9k）**：新 34MB 内核 image_size=0x20F0000，os_addr=0x02000000 时末端 0x040F0000 **覆盖 DTB@0x04000000**；旧 29MB 内核末端 0x03CF0000 在 DTB 之下故能启动。厂方 u-boot 把干净 DTB 膨胀到 0x13a000，重定位拷贝越界 → booti Synchronous Abort。
- **修复（运行时实证）**：`os_addr=0x01000000`（内核末端 0x030F0000，距 DTB ~15MB）+ `dtb_addr=0x04000000`（0x05000000/0x08000000 会崩厂方 u-boot DTB 重定位）+ `dtbo_addr=0x04040000`，baked 进 `box-vontarx4_gigabit.config`。
- 串口：DTB reloc OK → Starting kernel → boot 64bit kernel → **进入 userspace**。SSH 实证：uname 6.18.59、原生 BTF ~6MB、btrfs root、br-lan .253。工作串口控制台 = **ttyS0**（非 ttyAML0），earlycon=meson,0xfe07a000。
- **daed 1.27.0** 安装（apk/USTC）并 eBPF 加载成功（/sys/fs/bpf/daed pins，dashboard :2023）；dae 官方内核需求全满足（XDP_SOCKETS_DIAG 可选）。
- 网络定型：旁路由 br-lan=192.168.1.253/24，网关/DNS=192.168.1.1，DHCP 关闭。

## 9m. openvfd 前面板 LED（2026-11-14，运行时已确认 + 已集成固件）

- Vontar X4 前面板 = **FD6551**（FD650 家族，SW I2C 两线；非 TM1628/FD628，ophub fix-power-on-tm1628.config 是通用红鲱鱼）。
- openvfd 驱动（lss717 drivers/auxdisplay/openvfd V1.4.2）前向移植到 6.18.59，`CONFIG_OPENVFD=m`；运行时探测 OK（periphs-banks base 512，clk=pin1/dat=pin0）。补丁 = `patches/0005`（41 文件，~6.9k 行）。
- 显示 = **时间 + 网络图标，无温度**（用户要求）。POSIX-sh `/etc/init.d/openvfd`（rc.d K10/S95）+ `diy.conf`（FD6551）+ zoneinfo/Asia/Shanghai baked 进板级 overlay；开机自启运行时已验证。
- 打包要点：modules tarball 需 `INSTALL_MOD_STRIP=1`（--strip-debug 保留 .BTF）+ 完整 `make modules`（非 M=）使 openvfd 进 modules.order；rootfs 为 btrfs → loop-mount 校验。

## 9n. rootfs 切换 ophub 官方 OpenWrt + overlay 精简（2026-11-15，已交付）

- 用户为**省维护**改用 ophub 自编译 rootfs（消除手维护的 48 包 overlay）。下载实际 release `OpenWrt_openwrt_main_save_2026.11` 的 `openwrt-armsr-armv8-generic-rootfs.tar.gz`（117268214 B）核实：**官方 OpenWrt SNAPSHOT R2026.11.14**（非 ImmortalWrt）、**apk-mbedtls**、aarch64_generic、**749 包**。
- 含 luci-app-amlogic 26.11.0801-r2（完整 GUI）、btrfs-progs 6.11-r4、cypress-firmware-4339-sdio（BCM4339）、zoneinfo、parted/bash/perl/curl/jq/losetup/dosfstools/e2fsprogs；无 daed/dae/proxy/docker。**daed 不内置**（用户选择，保持固件整洁，boot 后自装）。
- rootfs kmods 为 6.18.60-r1，remake 用我们的 6.18.59 替换 /lib/modules → 无影响。
- **板级 overlay 830→11 文件**：仅留 etc/config/network(.253)+dhcp(lan ignore 1)、openvfd init+rc.d K10/S95+diy.conf、boot-diag early/late+rc.d S13/S99+usr/sbin/boot-diag。移除所有包文件 + ImmortalWrt apk db/world/distfeeds（ophub 提供）。
- 旧 overlay + ImmortalWrt rootfs 保留在 .trash。remake EXIT=0，离线校验通过，交付 Downloads。

## 9o. cpufreq 内置（=y）+ 设备验证 + cpustat 表象（2026-11-15，运行时已确认）

- **空 banner 根因**：`CONFIG_CPUFREQ_DT=m` + ophub /etc/modules.d 无 cpufreq 项 → 不自动加载 → /sys/.../cpufreq 缺失 → 30-sysinfo.sh `cpustat` 空。DTB/OPP/regulator 完整。
- **用户选内核内置修复**：`CONFIG_CPUFREQ_DT=y`（+PLATDEV=y，olddefconfig）→ 重编（非 root，BTF=y）→ remake → 离线校验 → 交付 `openwrt_official_amlogic_s905x4_k6.18.59_cpufreq-builtin_2026.11.15.img.gz`（252944393 B，sha256 19086e66…）。
- **设备验证**：内核 6.18.59 #4，cpufreq **开机自动注册**（dmesg cpufreq_policy_online ~1.1s，无需 modprobe），driver=cpufreq-dt，governor=**schedutil**，min 1.0GHz/max 1.8GHz（ophub armcpu 服务按 /etc/config/amlogic 施加），13 OPPs 100000–2004000。
- **残留 "24 Mhz" banner = 表象，非 cpufreq 故障**：/usr/bin/cpustat（Perl）读 cpuinfo_cur_freq 时 open→usleep(50000)→read，50ms 空闲期 SC2 时钟回读返回 24MHz xtal 父时钟。负载下 cpustat="1800 Mhz" 正确；scaling_cur_freq 从不掉到 24000。**用户选保持现状**（不补丁/不重编）。真实调频完全正常。

## 9p. eMMC 单独启动失败根因 + devmfc 适配（2026-11-15，已诊断；脚本离线备好，待只读探测）

- **根因（串口 serial-boot.log + 脚本实证）**：出厂 U-Boot 2019.01(Aug2023) 为 Android A/B：GPT 签名无效 → 用厂方 **Amlogic MPT**（25 Android 分区）→ active slot=0 → `imgread dtb boot_a` 期望 multi-dtb fmt **0x3** → 失败 → 升级扫描 USB/MMC 空 → `sc2_ah212#`。
- **纠正**：我们的 s905x4 `aml_autoscript` 是**完整 devmfc 版**（非 truncated），`# saveenv` 注释属设计。真因 = 出厂 env **无持久化 multiboot bootcmd**（ophub 安装从不跑 aml-multiboot-setup.sh）→ 上电走 Android A/B 默认 bootcmd。
- ophub eMMC 安装用**自有方案**（btrfs 4 分区 + emmc_autoscript/uEnv.txt/zImage），与 devmfc `cmd_bootsript_load` 找的 bootscript/cfgload/s905_autoscript/boot.scr 不一致。
- **devmfc 方案（用户最初即用此方案，确认可启动）**：aml-multiboot-setup.sh 用 fw_setenv 持久化 boot_order（sd usb emmc org）+ cmd_boot_emmc（mmc 1，parts 1 2 1c 1b）；aml-part.sh 解析 MPT；aml-install-to-emmc.sh 把 boot FAT32 放在厂方 super 边界（~708MiB，保住低区 env），保留厂方 u-boot。
- **env 覆盖风险**：S905X4 env finder 试 0x7400000(116MiB)→0x4f400000(1268MiB)；ophub boot@4MiB 可能覆盖 116MiB 的 env → 必须只读探测确认。
- **用户选「适配 devmfc 脚本到 OpenWrt」**。已离线备好（bash -n 通过）`scripts/emmc-boot/`：aml-find-uboot-env.sh（busybox 安全只读 CRC 探测）、probe-emmc-boot.sh（只读总探测，apk 装 uboot-envtools）、aml-multiboot-setup.sh（apk/opkg 适配，fw_setenv 逻辑同 devmfc，**用户运行**）、aml-part.sh + README。rootfs 缺 uboot-envtools+rsync，有 parted/btrfs-progs/dosfstools。
- **下一步**：用户 USB 启动 → 助手 SSH 只读探测（env 位置/eMMC p1 引导文件）→ 定方案（最小 env 修复+补 devmfc 引导文件 vs MPT 对齐重装 btrfs）→ **用户运行写脚本（红线：u-boot env/eMMC 由用户驱动）**。
- **状态区分**：根因=串口+脚本已确认；适配脚本=离线备好（bash -n）；eMMC 单独启动=**仍未达成**（待探测+用户执行）。