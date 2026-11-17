#!/usr/bin/env bash
# 一键构建 S905X4 OpenWrt 固件（同源 6.12.112 内核 + ophub 打包）。
# 控制台只显示阶段与进度；完整输出写入日志（每次运行覆盖）。
# 用法：普通用户运行 ./scripts/build-firmware.sh   （内核编译禁止 root；
#       imagebuilder/remake 内部用免密 sudo）。日志默认 <仓库>/build-firmware.log。
# 增量：--from N 从第 N 阶段续跑（之前阶段须已有产物）；--skip "1 2 3" 跳过指定阶段。
#       亦可用环境变量 FROM_STAGE / SKIP_STAGES。例：只改了内核 → --skip 5（rootfs 不变，仍重打包）。
# 选源：--probe-mirror 只测速选源并缓存（/tmp/s905x4-ib-mirror），不构建；不加则由缓存复用或首次自动测速。
set -u -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
R="$(dirname "$SCRIPT_DIR")"          # 仓库根
D="$R/deps"                            # 依赖目录（git 忽略，可再生）

TC="$D/toolchains/openwrt-25.12.6-armsr-armv8/openwrt-toolchain-25.12.6-armsr-armv8_gcc-14.3.0_musl.Linux-x86_64/toolchain-aarch64_generic_gcc-14.3.0_musl"
SRC="$D/openwrt-25.12.6-src"
K="$SRC/build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-6.12.112"
A="$D/amlogic-s9xxx-openwrt"
KS="$A/make-openwrt/kernel/stable/6.12.112"
DF="$A/make-openwrt/openwrt-files/different-files/s905x4/rootfs"
LOG="${BUILD_LOG:-$R/build-firmware.log}"
STATE="${LOG}.deliver"   # deliver 在子 shell 跑，DEST/MD5 经此文件回传父 shell
# 不写死代理：透传调用者 shell 里已有的代理与 IB_MIRROR（sudo 默认会清空环境）。
SUDO_ENV=(--preserve-env=http_proxy,https_proxy,HTTP_PROXY,HTTPS_PROXY,IB_MIRROR)
KVER=6.12.112
die() { printf '\033[1;31m%s\033[0m\n' "$*" >&2; exit 1; }

# ImageBuilder 源：默认自动探测（速度优先）。可用 IB_MIRROR=... 显式指定跳过。
IB_VER=25.12.6
IB_MIRROR_CANDIDATES=(
  https://mirror.sjtu.edu.cn/openwrt
  https://mirrors.sjtug.sjtu.edu.cn/openwrt
  https://mirrors.nju.edu.cn/openwrt
  https://mirrors.tuna.tsinghua.edu.cn/openwrt
  https://mirrors.bfsu.edu.cn/openwrt
  https://mirrors.hit.edu.cn/openwrt
  https://mirrors.zju.edu.cn/openwrt
  https://mirrors.cloud.tencent.com/openwrt
  https://downloads.openwrt.org
  https://mirrors.ustc.edu.cn/openwrt
  https://mirrors.cernet.edu.cn/openwrt
  https://mirrors.aliyun.com/openwrt
  https://mirror.iscas.ac.cn/openwrt
  https://mirror.nyist.edu.cn/openwrt
  https://mirrors.cqu.edu.cn/openwrt
)
# 15MB 取样：1KB 只能探通断，速度排序需要足够数据量。
IB_PROBE_BYTES=15728640
# 第一阶段并行测可用性（只取 1KB，互不抢带宽）；
# 第二阶段顺序测速——并行下载会共享带宽，结果会趋同而失真。
pick_mirror() {
  local ib="releases/${IB_VER}/targets/armsr/armv8/openwrt-imagebuilder-${IB_VER}-armsr-armv8.Linux-x86_64.tar.zst"
  local m out code spd best="" bestspd=0 tmp avail=()
  tmp="$(mktemp -d)"
  for m in "${IB_MIRROR_CANDIDATES[@]}"; do
    (
      code=$(curl -sSL -o /dev/null -w '%{http_code}' --connect-timeout 4 --max-time 10 \
             -r 0-1023 "$m/$ib" 2>/dev/null || echo ERR)
      printf '%s %s\n' "$code" "$m" >"$tmp/${m//[^a-zA-Z0-9]/_}"
    ) &
  done
  wait
  while read -r code m; do
    case "$code" in 200|206) avail+=("$m");; esac
  done < <(cat "$tmp"/* 2>/dev/null)
  rm -rf "$tmp"
  [ "${#avail[@]}" -gt 0 ] || return 1
  echo "  可用源 ${#avail[@]} 个，逐个测速（15MB 取样）：" >&2
  for m in "${avail[@]}"; do
    # 该源还必须带 apk 包索引，否则换了也没法下载包。
    code=$(curl -sSL -o /dev/null -w '%{http_code}' --connect-timeout 4 --max-time 8 \
           -r 0-1023 "$m/releases/${IB_VER}/targets/armsr/armv8/packages/packages.adb" 2>/dev/null)
    case "$code" in 200|206) ;; *)
      printf '    %-38s 无 apk 包索引，跳过\n' "${m#https://}" >&2; continue;; esac
    out=$(curl -sSL -o /dev/null -w '%{http_code} %{speed_download}' --connect-timeout 6 --max-time 15 \
          -r 0-$((IB_PROBE_BYTES-1)) "$m/$ib" 2>/dev/null) || continue
    code=${out%% *}; spd=${out##* }
    case "$code" in 200|206) ;; *) continue;; esac
    printf '    %-38s %6.2f MB/s\n' "${m#https://}" "$(awk -v s="$spd" 'BEGIN{print s/1048576}')" >&2
    awk -v a="$spd" -v b="$bestspd" 'BEGIN{exit !(a>b)}' && { best="$m"; bestspd="$spd"; }
  done
  [ -n "$best" ] || return 1
  echo "$best"
}
TOTAL=9; STAGE=0; DEST=""; MD5=""; SECONDS=0

# ---- 增量开关：--from N 续跑 / --skip "a b c" 跳过（亦支持同名环境变量）----
FROM_STAGE="${FROM_STAGE:-1}"
SKIP_STAGES="${SKIP_STAGES:-}"
PROBE_MIRROR=0
while [ $# -gt 0 ]; do
  case "$1" in
    --from) FROM_STAGE="${2:-}"; shift 2;;
    --skip) SKIP_STAGES="${2:-}"; shift 2;;
    --probe-mirror) PROBE_MIRROR=1; shift;;
    -h|--help) sed -n '2,8p' "$0"; exit 0;;
    *) die "未知参数：$1（支持 --from N / --skip \"1 2 3\" / --probe-mirror）";;
  esac
done
case "$FROM_STAGE" in ''|*[!0-9]*) die "--from 需为 1..$TOTAL 的整数";; esac
[ "$FROM_STAGE" -ge 1 ] && [ "$FROM_STAGE" -le "$TOTAL" ] || die "--from 超出范围 1..$TOTAL"

# 选源结果缓存：测速只做一次，后续构建直接复用；--probe-mirror 强制重测。
IB_MIRROR_CACHE="${TMPDIR:-/tmp}/s905x4-ib-mirror"
select_mirror() {
  local force="${1:-}"
  if [ -n "${IB_MIRROR:-}" ]; then
    printf 'ImageBuilder 源: %s（IB_MIRROR 指定）\n' "$IB_MIRROR"
    export IB_MIRROR; return 0
  fi
  if [ "$force" != force ] && [ -s "$IB_MIRROR_CACHE" ]; then
    IB_MIRROR="$(cat "$IB_MIRROR_CACHE")"
    printf 'ImageBuilder 源: %s（缓存 %s，--probe-mirror 可重测）\n' \
      "$IB_MIRROR" "$(date -r "$IB_MIRROR_CACHE" '+%m-%d %H:%M' 2>/dev/null)"
    export IB_MIRROR; return 0
  fi
  IB_MIRROR="$(pick_mirror)" || die "所有 ImageBuilder 源均不可用，请用 IB_MIRROR=... 指定。"
  printf '%s\n' "$IB_MIRROR" >"$IB_MIRROR_CACHE"
  printf 'ImageBuilder 源: %s（已缓存到 %s）\n' "$IB_MIRROR" "$IB_MIRROR_CACHE"
  export IB_MIRROR
}
if [ "$PROBE_MIRROR" -eq 1 ]; then
  select_mirror force
  exit 0
fi
select_mirror

# ---- 依赖自举函数（需在被调用前定义）----
stage_patches() {
  local pd="$SRC/target/linux/armsr/patches-6.12" f t changed=0
  mkdir -p "$pd"
  for f in "$R"/patches-6.12.112/*.patch; do
    t="$pd/900-$(basename "$f")"
    cmp -s "$f" "$t" && continue
    cp -f "$f" "$t"; changed=1; echo "  更新 $(basename "$t")"
  done
  if [ "$changed" -eq 1 ] && [ -d "$K" ]; then
    echo "  ⚠ 补丁已更新但内核树已 prepare；需先 make -C \$K target/linux/clean 再重编才生效"
  fi
  [ "$changed" -eq 0 ] && echo "  补丁已是最新"
}

# 依赖自举：toolchain / OpenWrt 源码 + 内核树 / ophub 克隆，缺什么补什么
ensure_deps() {
  local tcdir="$D/toolchains/openwrt-25.12.6-armsr-armv8"
  local tctar="openwrt-toolchain-$IB_VER-armsr-armv8_gcc-14.3.0_musl.Linux-x86_64.tar.zst"

  if [ ! -x "$TC/bin/aarch64-openwrt-linux-musl-gcc" ]; then
    echo "  [deps] 下载 toolchain：$IB_MIRROR/releases/$IB_VER/targets/armsr/armv8/$tctar"
    mkdir -p "$tcdir"
    curl -fL --connect-timeout 15 --retry 3 -o "$tcdir/$tctar" \
      "$IB_MIRROR/releases/$IB_VER/targets/armsr/armv8/$tctar" || die "toolchain 下载失败"
    if tar --help 2>/dev/null | grep -q -- --zstd; then
      tar -xf "$tcdir/$tctar" -C "$tcdir" --zstd
    else
      zstd -dc "$tcdir/$tctar" | tar -xf - -C "$tcdir"
    fi
    echo "  [deps] toolchain 就绪"
  fi

  if [ ! -f "$SRC/Makefile" ]; then
    echo "  [deps] 克隆 OpenWrt v$IB_VER（浅克隆）"
    git clone --depth 1 --branch "v$IB_VER" https://github.com/openwrt/openwrt.git "$SRC" \
      || die "OpenWrt 源码克隆失败"
  fi

  if [ ! -d "$K" ]; then
    echo "  [deps] 首次准备内核树（defconfig + tools/install + target/linux/prepare，约 5-15 分钟）"
    cp -f "$R/config/openwrt-$IB_VER-armsr-armv8.config" "$SRC/.config"
    ( cd "$SRC" && make -j"$(nproc)" defconfig ) || die "defconfig 失败"
    stage_patches
    ( cd "$SRC" && make -j"$(nproc)" tools/install ) || die "make tools/install 失败"
    ( cd "$SRC" && make -j"$(nproc)" target/linux/prepare ) || die "target/linux/prepare 失败"
    echo "  [deps] 内核树就绪：$K"
  fi

  if [ ! -d "$A/.git" ]; then
    echo "  [deps] 克隆 ophub/amlogic-s9xxx-openwrt 并应用 board/ophub-customization.patch"
    git clone --depth 1 https://github.com/ophub/amlogic-s9xxx-openwrt.git "$A" \
      || die "ophub 克隆失败"
    git -C "$A" apply --whitespace=nowarn "$R/board/ophub-customization.patch" \
      || die "ophub 定制补丁应用失败"
    chmod +x "$A/remake" 2>/dev/null || true
  fi
  mkdir -p "$DF" "$(dirname "$KS")"
}

# ---- 预检 ----
[ "$(id -u)" -eq 0 ] && die "请用普通用户运行（内核编译禁止 root）。"
sudo -n true 2>/dev/null || die "需要免密 sudo（imagebuilder/remake 阶段用）。"

# 依赖自举：缺 toolchain / 源码树 / 内核树 / ophub 克隆时自动补齐（仅首次耗时）
STAGE_DEPS_START=$SECONDS
echo '依赖检查…'
ensure_deps
[ $((SECONDS - STAGE_DEPS_START)) -ge 3 ] && printf '依赖检查完成（%ds）\n' $((SECONDS - STAGE_DEPS_START))

for d in "$TC/bin" "$K" "$A"; do
  [ -d "$d" ] || die "缺少目录：$d（依赖准备失败，见 MIGRATION.md §1）"
done

: > "$LOG"
: > "$STATE"
{
  echo "==== build-firmware $(date '+%F %T') ===="
  echo "R=$R" echo "D=$D" echo "K=$K" echo "LOG=$LOG"
} >> "$LOG"
printf '\033[1mS905X4 固件一键构建\033[0m  内核 %s（含 thermal）+ ip-full\n' "$KVER"
printf '完整日志: %s\n' "$LOG"
[ "$FROM_STAGE" != 1 ] && printf '续跑: 从阶段 %s 开始（之前阶段须已有产物）\n' "$FROM_STAGE"
[ -n "$SKIP_STAGES" ] && printf '跳过阶段: %s\n' "$SKIP_STAGES"

# ---- 阶段执行器：后台跑函数，输出进日志，控制台单行进度 ----
run_step() {
  local name="$1" fn="$2" kind="${3:-}" t0=$SECONDS rc
  STAGE=$((STAGE+1))
  if [ "$STAGE" -lt "$FROM_STAGE" ] || printf ' %s ' "$SKIP_STAGES" | grep -q " $STAGE "; then
    printf '\n\033[1;33m[%d/%d] %s — ⊘ 跳过\033[0m\n' "$STAGE" "$TOTAL" "$name" | tee -a "$LOG"
    return 0
  fi
  printf '\n\033[1;36m[%d/%d] %s\033[0m\n' "$STAGE" "$TOTAL" "$name" | tee -a "$LOG"
  ( set -e; "$fn" ) >> "$LOG" 2>&1 &
  local pid=$! fr='|/-\' i=0 idx n extra
  while kill -0 "$pid" 2>/dev/null; do
    idx=$((i % 4)); n=$(wc -l < "$LOG" 2>/dev/null || echo 0); extra=""
    case "$kind" in
      pkg)  # rootfs 装包：apk 自带 (N/总数) 计数
        extra=$(grep -oE '\([0-9]+/[0-9]+\) Installing [^ ]+' "$LOG" 2>/dev/null | tail -1 |
                sed -E 's#^\(([0-9]+)/([0-9]+)\) Installing (.*)$# | 包 \1/\2 \3#') ;;
      cc)   # 内核编译：显示当前编译单元
        extra=$(grep -oE '^  (CC|LD|AR|AS|BTF|VDSOSYM) .*' "$LOG" 2>/dev/null | tail -1 |
                sed -E 's/^  [A-Z]+ (\[M\] )? */ | /;s/ *$//' ) ;;
    esac
    printf '\r\033[K  [%s] %s … %ds%s (log %s 行)   ' "${fr:$idx:1}" "$name" "$((SECONDS-t0))" "$extra" "$n"
    i=$((i+1)); sleep 1
  done
  wait "$pid"; rc=$?
  printf '\r\033[K'
  if [ "$rc" -ne 0 ]; then
    printf '  \033[1;31m✗ 失败\033[0m (rc=%s, %ds) — 日志末尾 25 行:\n' "$rc" "$((SECONDS-t0))" | tee -a "$LOG"
    tail -n 25 "$LOG"
    printf '\n完整日志: %s\n' "$LOG"
    exit "$rc"
  fi
  printf '  \033[1;32m✓ 完成\033[0m (%ds)\n' "$((SECONDS-t0))" | tee -a "$LOG"
}

# ---- 各阶段 ----
# 把仓库 patches-6.12.112 同步成 OpenWrt 的 900-*.patch；OpenWrt 只在 prepare 时应用，
# 所以补丁有更新必须重新 prepare 内核树，否则改动不生效（这里只报警，不擅自清理内核树）。
build_kernel() {
  stage_patches
  cp "$R/config/kernel-openwrt-$KVER.config" "$K/.config"
  cd "$K"
  env -u LD_LIBRARY_PATH PATH="$TC/bin:$PATH" STAGING_DIR="$TC" \
    make ARCH=arm64 CROSS_COMPILE=aarch64-openwrt-linux-musl- LOCALVERSION= \
    -j"$(nproc)" Image dtbs modules
}

abi_check() {
  local ko="$K/drivers/auxdisplay/openvfd/openvfd.ko" sz vm
  sz=$(env -u LD_LIBRARY_PATH PATH="$TC/bin:$PATH" \
       aarch64-openwrt-linux-musl-objdump -h "$ko" | awk '/this_module/{print $3}')
  echo "this_module size=$sz (期望 000004c0)"
  [ "$sz" = "000004c0" ] || { echo "ABI 失败：this_module != 0x4c0"; return 1; }
  vm=$(strings "$ko" | sed -n 's/^vermagic=//p' | head -1)
  echo "vermagic=$vm"
  [ "$vm" = "$KVER SMP mod_unload aarch64" ] || { echo "ABI 失败：vermagic 不符"; return 1; }
  echo "ABI OK"
}

staging() {
  local BOOT MOD; BOOT=$(mktemp -d); MOD=$(mktemp -d)
  cp "$K/arch/arm64/boot/Image" "$BOOT/vmlinuz-$KVER"
  cp "$K/.config"               "$BOOT/config-$KVER"
  cp "$K/System.map"            "$BOOT/System.map-$KVER"
  tar --owner=0 --group=0 --numeric-owner -czf "$KS/boot-$KVER.tar.gz" \
    -C "$BOOT" "vmlinuz-$KVER" "config-$KVER" "System.map-$KVER"
  tar --owner=0 --group=0 --numeric-owner -czf "$KS/dtb-amlogic-$KVER.tar.gz" \
    -C "$K/arch/arm64/boot/dts/amlogic" \
    meson-sc2-s905x4-gbit.dtb meson-sc2-s905x4-ah212.dtb meson-sc2-s905x4-hk1-rbox-x4.dtb
  cd "$K"
  env -u LD_LIBRARY_PATH PATH="$TC/bin:$PATH" STAGING_DIR="$TC" \
    make ARCH=arm64 CROSS_COMPILE=aarch64-openwrt-linux-musl- LOCALVERSION= \
    INSTALL_MOD_STRIP=1 INSTALL_MOD_PATH="$MOD" modules_install
  tar --owner=0 --group=0 --numeric-owner -czf "$KS/modules-$KVER.tar.gz" -C "$MOD/lib/modules" "$KVER"
  rm -rf "$BOOT" "$MOD"
  ls -la "$KS"
}

sync_overlay() {
  local bfs="${DF%/rootfs}/bootfs"
  mkdir -p "$DF" "$bfs"
  # board/s905x4 是唯一真源，全量覆盖 remake 从上游仓库下载的资源（含 eMMC 定制的
  # openwrt-install-amlogic、bootfs 的 box-config/boot.scr），避免新机器上丢定制。
  ( cd "$R/board/s905x4/rootfs" && tar -cf - . ) | ( cd "$DF" && tar -xf - )
  ( cd "$R/board/s905x4/bootfs" && tar -cf - . ) | ( cd "$bfs" && tar -xf - )
  # 设备上的 apk feed 也指向本次实测可用的镜像，避免固件钉死失效源（如 USTC 403/断流）。
  local feeds="$DF/etc/apk/repositories.d/distfeeds.list"
  if [ -f "$feeds" ] && [ -n "${IB_MIRROR:-}" ]; then
    sed -i -E "s#https://[^/[:space:]]+/openwrt#${IB_MIRROR}#g" "$feeds"
    echo "  设备 feed → ${IB_MIRROR}（$(grep -c '' "$feeds") 条）"
  fi
  echo "已同步板级 overlay -> $DF + $bfs（distfeeds 换源、dhcp/network、openvfd、diy.conf、eMMC 安装脚本、bootfs）"
}

rebuild_rootfs() {
  cd "$A"
  # 定制补丁会把 imagebuilder.sh 模式降为 644，而其内部有 [[ -x $0 ]] 自检，先恢复可执行位。
  chmod +x ./config/imagebuilder/imagebuilder.sh
  sudo -n "${SUDO_ENV[@]}" ./config/imagebuilder/imagebuilder.sh openwrt:25.12.6
  sudo -n cp -f "$A/output/openwrt-25.12.6-armsr-armv8-generic-rootfs.tar.gz" "$A/openwrt-armsr/"
}

package() {
  cd "$A"
  chmod +x ./remake
  sudo -n "${SUDO_ENV[@]}" ./remake -b s905x4 -k "$KVER" -a false
}

verify() {
  tar tzf "$A/openwrt-armsr/"*rootfs.tar.gz | grep -E 'usr/sbin/ip$|libstdbuf' \
    || { echo "校验失败：rootfs 缺 ip-full/stdbuf"; return 1; }
  local n; n=$(grep -c 'echo eth > /sys/class/leds/openvfd/led_on' "$DF/etc/init.d/openvfd" || true)
  [ "$n" = 0 ] || { echo "校验失败：init 仍有无条件点亮"; return 1; }
  [ -f "$DF/usr/sbin/openvfd-linkd" ] || { echo "校验失败：缺 openvfd-linkd"; return 1; }
  grep -qE '^https://[^/[:space:]]+/openwrt/releases/' "$DF/etc/apk/repositories.d/distfeeds.list" \
    || { echo "校验失败：distfeeds.list 缺失或格式异常"; return 1; }
  grep -qE 'BLANK1="708"' "$A/make-openwrt/openwrt-files/common-files/usr/sbin/openwrt-install-amlogic" \
    || { echo "校验失败：eMMC BLANK1 修复丢失"; return 1; }
  echo "校验 OK（ip-full/stdbuf、linkd、无无条件点亮、换源镜像、eMMC 修复均在）"
}

deliver() {
  local IMG TS; IMG=$(find "$A" -name "*.img.gz" -printf '%T@ %p\n' | sort -rn | head -1 | cut -d' ' -f2-)
  [ -n "$IMG" ] || { echo "未找到 img.gz"; return 1; }
  TS=$(date +%Y%m%d-%H%M)
  DEST="/mnt/c/Users/Administrator/Downloads/$(basename "$IMG" .img.gz)_${TS}.img.gz"
  cp "$IMG" "$DEST" 2>/dev/null || { sudo -n cp "$IMG" "$DEST"; sudo -n chown "$(id -un)" "$DEST"; }
  MD5=$(md5sum "$DEST" | cut -d' ' -f1)
  printf 'DEST=%q\nMD5=%q\n' "$DEST" "$MD5" > "$STATE"
  echo "IMG=$IMG"; echo "DEST=$DEST"; echo "MD5=$MD5"
}

# 日志审计：命中关键错误模式或缺少关键包即判定产物不可信，拒绝交付
log_audit() {
  local p n bad=0
  local pats=('unexpected end of file' 'failed to extract' 'failed to write database' 'package_install Error')
  for p in "${pats[@]}"; do
    n=$(grep -cF -- "$p" "$LOG" || true)
    if [ "${n:-0}" -gt 0 ]; then
      bad=1; echo "  ✗ [$p] ×$n，样例："
      grep -m2 -F -- "$p" "$LOG" | sed 's/^/      /'
    fi
  done
  # 关键包检查看 rootfs 实体（apk 会为每个包写 lib/apk/packages/<name>.list），
  # 这样跳过阶段 5 时也不会误判。
  # 注意：不能用 `grep -q`——它命中即退出会让 tar 收到 SIGPIPE，pipefail 下整条管道判失败。
  tar tzf "$A/openwrt-armsr/"*rootfs.tar.gz 2>/dev/null | grep 'lib/apk/packages/luci-app-amlogic\.list' >/dev/null \
    || { bad=1; echo "  ✗ rootfs 缺 luci-app-amlogic（GitHub 下载失败或包未安装）"; }
  if [ "$bad" -eq 0 ]; then
    echo "  ✓ 日志审计通过：无包截断/解包失败，luci-app-amlogic 已安装"
    return 0
  fi
  echo "  ✗ 日志审计失败：本轮固件请勿刷入"
  return 1
}

run_step "内核编译（含 thermal DT）" build_kernel cc
run_step "ABI 自检"                  abi_check
run_step "staging 三件套"            staging
run_step "同步板级 overlay"          sync_overlay
run_step "重建 rootfs（ip-full）"    rebuild_rootfs pkg
run_step "remake 打包固件"           package
run_step "离线校验"                  verify
run_step "日志审计"                  log_audit
run_step "交付 Downloads"            deliver

printf '\n\033[1;32m==== 全部完成（总耗时 %ds）====\033[0m\n' "$SECONDS"
[ -s "$STATE" ] && . "$STATE"
printf '固件: %s\nMD5 : %s\n日志: %s\n' "${DEST:-（本次未交付，见日志）}" "${MD5:-—}" "$LOG"
printf '上机验证清单见 MIGRATION.md §7（USB 启动 / eth 图标插拔 / thermal 温度 / 官方 kmod ABI / eMMC 冷启动）。\n'