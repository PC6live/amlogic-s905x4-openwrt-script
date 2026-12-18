#!/usr/bin/env bash
# 一键构建 S905X4 OpenWrt 固件（同源 6.12.112 内核 + ophub 打包）。
# 控制台只显示阶段与进度；完整输出写入日志（每次运行覆盖）；
# 阶段耗时汇总写入 build-firmware-summary.txt，失败时生成精简 build-firmware-error.txt。
# 用法：普通用户运行 ./scripts/build-firmware.sh   （内核编译禁止 root；
#       imagebuilder/remake 内部用免密 sudo）。日志默认 <仓库>/build-firmware.log。
# 流程：机器环境校验/补装 -> 仓库依赖校验/下载 -> 应用脚本补丁 -> 编译/校验/输出。
# 交付：默认只输出本地 out 路径与 md5；加 --deliver 才移动到宿主机 Downloads（WSL）
#       或本机 ~/Downloads，并移除 out 源文件（只占一处空间）。out 与下载目录各保留最近 5 份。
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
STATE="${LOG}.deliver"   # deliver 在子 shell 跑，LOCAL/DEST/MD5 经此文件回传父 shell
SUMMARY="${BUILD_SUMMARY:-$R/build-firmware-summary.txt}"
ERROR_SUMMARY="${BUILD_ERROR_SUMMARY:-$R/build-firmware-error.txt}"
TIMING_HISTORY="${BUILD_TIMING_HISTORY:-$R/build-firmware-timing.tsv}"
# 持久化 ImageBuilder 下载/外部包缓存（位于仓库 .cache/，跨构建复用；可用环境变量覆盖）。
export IB_DL_CACHE="${IB_DL_CACHE:-$R/.cache/imagebuilder-dl}"
export IB_PKG_CACHE="${IB_PKG_CACHE:-$R/.cache/imagebuilder-packages}"
export IB_ASSET_CACHE="${IB_ASSET_CACHE:-$R/.cache/imagebuilder-assets}"
# 不写死代理：透传调用者 shell 里已有的代理与 IB_MIRROR（sudo 默认会清空环境）。
SUDO_ENV=(--preserve-env=http_proxy,https_proxy,HTTP_PROXY,HTTPS_PROXY,IB_MIRROR,IB_DL_CACHE,IB_PKG_CACHE,IB_ASSET_CACHE)
KVER=6.12.112
OPENWRT_REPO="${OPENWRT_SRC_REPO:-https://github.com/openwrt/openwrt.git}"
OPHUB_REPO="${OPHUB_REPO:-https://github.com/ophub/amlogic-s9xxx-openwrt.git}"
# ophub 固定提交：保证补丁上下文稳定、任意干净机器得到同一输入（升级时手工改这里并重生补丁）
OPHUB_COMMIT="137f880c980fd53bb9a3cc8c43a5b59f28d6235c"
HOST_TOOLS=(bash git curl wget tar gzip md5sum sha256sum make gcc g++ ld flex bison awk sed grep find xargs file bc cpio patch rsync python3 perl zstd flock stat unzip)
HOST_PKGS=(build-essential git curl wget tar gzip unzip patch rsync file bc cpio python3 perl flex bison zstd util-linux libncurses-dev zlib1g-dev libssl-dev libelf-dev)
MIN_FREE_GB="${MIN_FREE_GB:-15}"
DELIVER_HOST=0
FAILED_MESSAGE=""
die() { FAILED_MESSAGE="$*"; printf '\033[1;31m%s\033[0m\n' "$*" >&2; exit 1; }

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
TOTAL=9; STAGE=0; DEST=""; LOCAL=""; MD5=""; SECONDS=0
KEEP_IMAGES=5
OUT_DIR="$A/openwrt/out"
HOST_DOWNLOAD_DIR="${HOST_DOWNLOAD_DIR:-/mnt/c/Users/Administrator/Downloads}"
LOCAL_DOWNLOAD_DIR="${LOCAL_DOWNLOAD_DIR:-${HOME:-$R}/Downloads}"
BUILD_START_TS="$(date '+%F %T')"
BUILD_START_EPOCH=$(date +%s)
BUILD_TOTAL_SECONDS=0
TIMING_ROWS=()
ACTIVE_PHASE=""
ACTIVE_START_TS=""
ACTIVE_START_EPOCH=0
FAILED_PHASE=""
FAILED_RC=0
FAILED_TS=""
FAILED_DURATION=0
FAILED_LOG_START=0
FAILED_LOG_END=0
SUMMARY_FINALIZED=0

# ---- 增量开关：--from N 续跑 / --skip "a b c" 跳过（亦支持同名环境变量）----
FROM_STAGE="${FROM_STAGE:-1}"
SKIP_STAGES="${SKIP_STAGES:-}"
PROBE_MIRROR=0
while [ $# -gt 0 ]; do
  case "$1" in
    --from) FROM_STAGE="${2:-}"; shift 2;;
    --skip) SKIP_STAGES="${2:-}"; shift 2;;
    --probe-mirror) PROBE_MIRROR=1; shift;;
    --deliver) DELIVER_HOST=1; shift;;
    -h|--help) sed -n '2,10p' "$0"; exit 0;;
    *) die "未知参数：$1（支持 --from N / --skip \"1 2 3\" / --probe-mirror / --deliver）";;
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
  command -v curl >/dev/null 2>&1 || die "缺少 curl，无法测源。"
  select_mirror force
  exit 0
fi

# ---- 机器环境校验 / 依赖校验下载 / 补丁应用 ----
cleanup_path() {
  local src="$1" name="$2"
  [ -e "$src" ] || return 0
  case "$src" in "$D"/*) ;; *) die "拒绝清理非 deps 路径：$src" ;; esac
  echo "  [env] 清理异常/不完整的 $name：$src"
  rm -rf -- "$src" || die "无法清理：$src"
}

check_host_env() {
  [ "$(id -u)" -eq 0 ] && die "请用普通用户运行（内核编译禁止 root）。"
  command -v sudo >/dev/null 2>&1 || die "缺少 sudo。"
  sudo -n true 2>/dev/null || die "需要免密 sudo（镜像/打包/挂载校验用）。"

  local -a need_pkgs=() missing_cmds=()
  local p c
  if command -v dpkg >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
    for p in "${HOST_PKGS[@]}"; do
      dpkg -s "$p" >/dev/null 2>&1 || need_pkgs+=("$p")
    done
  fi
  for c in "${HOST_TOOLS[@]}"; do
    command -v "$c" >/dev/null 2>&1 || missing_cmds+=("$c")
  done
  if [ "${#need_pkgs[@]}" -gt 0 ] || [ "${#missing_cmds[@]}" -gt 0 ]; then
    if command -v apt-get >/dev/null 2>&1; then
      [ "${#need_pkgs[@]}" -gt 0 ] || die "缺少命令但无法映射到 apt 包：${missing_cmds[*]}"
      echo "  [env] 缺少主机依赖：包(${need_pkgs[*]}) 命令(${missing_cmds[*]:-无})，自动 apt 安装…"
      sudo -n env DEBIAN_FRONTEND=noninteractive apt-get update -qq || die "apt-get update 失败"
      sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need_pkgs[@]}" \
        || die "主机依赖安装失败：${need_pkgs[*]}"
    else
      die "缺少主机依赖：命令(${missing_cmds[*]:-无}) 包(${need_pkgs[*]:-无})，请手工安装后重试。"
    fi
  fi

  missing_cmds=()
  for c in "${HOST_TOOLS[@]}"; do
    command -v "$c" >/dev/null 2>&1 || missing_cmds+=("$c")
  done
  [ "${#missing_cmds[@]}" -eq 0 ] || die "仍缺少主机工具：${missing_cmds[*]}"

  local avail_kb
  avail_kb=$(df -Pk "$R" | awk 'NR==2{print $4}')
  if [ "${avail_kb:-0}" -lt $((MIN_FREE_GB * 1024 * 1024)) ]; then
    die "工作区可用磁盘不足 ${MIN_FREE_GB}GB（当前 $(awk -v k="${avail_kb:-0}" 'BEGIN{printf "%.1f", k/1048576}')GB）"
  fi
  echo "  [env] 主机工具/权限/磁盘校验 OK"
}

toolchain_ok() {
  [ -x "$TC/bin/aarch64-openwrt-linux-musl-gcc" ] && [ -x "$TC/bin/aarch64-openwrt-linux-musl-objdump" ] \
    && env -u LD_LIBRARY_PATH "$TC/bin/aarch64-openwrt-linux-musl-gcc" --version >/dev/null 2>&1
}
owrt_src_ok() {
  [ -f "$SRC/Makefile" ] && [ -f "$SRC/include/version.mk" ] \
    && grep -qE '^VERSION_NUMBER:=.*25\.12\.6' "$SRC/include/version.mk"
}
kernel_tree_ok() {
  [ -f "$K/Makefile" ] && ls "$K"/.prepared_* >/dev/null 2>&1 \
    && grep -q '^VERSION = 6$' "$K/Makefile" \
    && grep -q '^PATCHLEVEL = 12$' "$K/Makefile" \
    && grep -q '^SUBLEVEL = 112$' "$K/Makefile"
}

# 仓库依赖校验/下载：toolchain / OpenWrt 源码 / ophub 固定提交
ensure_deps() {
  local tcdir="$D/toolchains/openwrt-25.12.6-armsr-armv8"
  local tctar="openwrt-toolchain-$IB_VER-armsr-armv8_gcc-14.3.0_musl.Linux-x86_64.tar.zst"

  if ! toolchain_ok; then
    [ -e "$tcdir" ] && cleanup_path "$tcdir" "toolchain"
    mkdir -p "$tcdir"
    echo "  [deps] 下载 toolchain：$IB_MIRROR/releases/$IB_VER/targets/armsr/armv8/$tctar"
    curl -fL --connect-timeout 15 --retry 3 -o "$tcdir/$tctar" \
      "$IB_MIRROR/releases/$IB_VER/targets/armsr/armv8/$tctar" || die "toolchain 下载失败"
    if tar --help 2>/dev/null | grep -q -- --zstd; then
      tar -xf "$tcdir/$tctar" -C "$tcdir" --zstd || die "toolchain 解压失败"
    else
      zstd -dc "$tcdir/$tctar" | tar -xf - -C "$tcdir" || die "toolchain 解压失败"
    fi
    toolchain_ok || die "toolchain 校验失败（编译器不可执行）"
    echo "  [deps] toolchain 下载并校验 OK"
  else
    echo "  [deps] toolchain 校验 OK"
  fi

  if ! owrt_src_ok; then
    [ -e "$SRC" ] && cleanup_path "$SRC" "openwrt-src"
    echo "  [deps] 克隆 OpenWrt v$IB_VER（浅克隆）：$OPENWRT_REPO"
    git clone --depth 1 --branch "v$IB_VER" "$OPENWRT_REPO" "$SRC" || die "OpenWrt 源码克隆失败"
    owrt_src_ok || die "OpenWrt 源码校验失败（不是 v$IB_VER）"
    echo "  [deps] OpenWrt v$IB_VER 下载并校验 OK"
  else
    echo "  [deps] OpenWrt v$IB_VER 校验 OK"
  fi

  if [ ! -f "$A/remake" ] || ! git -C "$A" rev-parse --git-dir >/dev/null 2>&1; then
    [ -e "$A" ] && cleanup_path "$A" "ophub"
    echo "  [deps] 克隆 ophub：$OPHUB_REPO"
    git clone --depth 1 "$OPHUB_REPO" "$A" || die "ophub 克隆失败"
  fi
  local cur
  cur=$(git -C "$A" rev-parse HEAD 2>/dev/null || true)
  if [ "$cur" != "$OPHUB_COMMIT" ]; then
    echo "  [deps] ophub 切到固定提交 ${OPHUB_COMMIT:0:12}…"
    git -C "$A" fetch --depth 1 origin "$OPHUB_COMMIT" 2>/dev/null \
      || git -C "$A" fetch origin \
      || die "ophub 固定提交拉取失败：$OPHUB_COMMIT"
    git -C "$A" checkout -q --detach "$OPHUB_COMMIT" \
      || die "ophub 无法切到固定提交 $OPHUB_COMMIT（工作区可能被修改）"
  fi
  [ "$(git -C "$A" rev-parse HEAD)" = "$OPHUB_COMMIT" ] || die "ophub 提交校验失败"
  echo "  [deps] ophub 校验 OK（${OPHUB_COMMIT:0:12}）"

  mkdir -p "$D/toolchains" "$A/openwrt-armsr" "$A/output" "$DF" "$(dirname "$KS")"
}

stage_patches() {
  local pd="$SRC/target/linux/armsr/patches-6.12" f t changed=0
  mkdir -p "$pd"
  for f in "$R"/patches-6.12.112/*.patch; do
    t="$pd/900-$(basename "$f")"
    cmp -s "$f" "$t" && continue
    cp -f "$f" "$t"; changed=1; echo "  [patch] 更新 $(basename "$t")"
  done
  KERNEL_PATCHES_CHANGED="$changed"
  [ "$changed" -eq 0 ] && echo "  [patch] 内核补丁已是最新"
}

apply_ophub_patch() {
  local p="$R/board/ophub-customization.patch"
  [ -f "$p" ] || die "缺少 $p"
  if git -C "$A" apply --reverse --check --whitespace=nowarn "$p" 2>/dev/null; then
    echo "  [patch] ophub 定制补丁已是应用状态"
  elif git -C "$A" apply --check --whitespace=nowarn "$p" 2>/dev/null; then
    git -C "$A" apply --whitespace=nowarn "$p" || die "ophub 定制补丁应用失败"
    echo "  [patch] ophub 定制补丁已应用"
  else
    die "ophub 定制补丁无法应用（工作区冲突或上游不匹配）：$p"
  fi
  chmod +x "$A/remake" "$A/config/imagebuilder/imagebuilder.sh" 2>/dev/null || true
}

prepare_openwrt_tree() {
  echo "  [deps] 准备内核树（defconfig + tools/install + target/linux/prepare，约 5-15 分钟）"
  cp -f "$R/config/openwrt-$IB_VER-armsr-armv8.config" "$SRC/.config"
  ( cd "$SRC" && make -j"$(nproc)" defconfig ) || die "OpenWrt defconfig 失败"
  ( cd "$SRC" && make -j"$(nproc)" tools/install ) || die "make tools/install 失败"
  ( cd "$SRC" && make -j"$(nproc)" target/linux/prepare ) || die "target/linux/prepare 失败"
  kernel_tree_ok || die "内核树校验失败：$K"
  echo "  [deps] 内核树就绪：$K"
}

prepare_kernel_tree_only() {
  echo "  [deps] 重新准备内核树（复用现有 OpenWrt 配置与主机工具，仅 target/linux/prepare）"
  ( cd "$SRC" && env TOPDIR="$SRC" OPENWRT_BUILD=1 LC_ALL=C LANG=C TZ=UTC \
      make -C target/linux -r -j"$(nproc)" prepare ) || die "target/linux/prepare 失败"
  kernel_tree_ok || die "内核树校验失败：$K"
  echo "  [deps] 内核树就绪：$K"
}

apply_patches() {
  apply_ophub_patch
  stage_patches
  if [ "${KERNEL_PATCHES_CHANGED:-0}" -eq 1 ] && [ -d "$K" ]; then
    echo "  [patch] 内核补丁有更新，重新 prepare 内核树以应用补丁"
    cleanup_path "$K" "kernel-patch-update"
  fi
  if kernel_tree_ok; then
    echo "  [deps] 内核树校验 OK（补丁已生效于已准备的树）"
  elif [ -f "$SRC/.config" ] && [ -x "$SRC/staging_dir/host/bin/tar" ]; then
    prepare_kernel_tree_only
  else
    [ -e "$K" ] && cleanup_path "$K" "kernel-partial"
    prepare_openwrt_tree
  fi
}

# ---- 计时与摘要工具 ----
now_ts() { date '+%F %T'; }
timing_record() {
  # $1=阶段 $2=状态(OK/SKIP/FAIL) $3=开始时间 $4=结束时间 $5=耗时秒数
  TIMING_ROWS+=("${1}"$'\t'"${2}"$'\t'"${3}"$'\t'"${4}"$'\t'"${5}")
}
clear_active_phase() {
  ACTIVE_PHASE=""; ACTIVE_START_TS=""; ACTIVE_START_EPOCH=0
}
phase_begin() {
  ACTIVE_PHASE="$1"
  ACTIVE_START_TS="$(now_ts)"
  ACTIVE_START_EPOCH=$(date +%s)
}
phase_end() {
  local status="${1:-OK}" end_ts dur
  [ -n "${ACTIVE_PHASE:-}" ] || return 0
  end_ts="$(now_ts)"
  dur=$(( $(date +%s) - ACTIVE_START_EPOCH ))
  timing_record "$ACTIVE_PHASE" "$status" "$ACTIVE_START_TS" "$end_ts" "$dur"
  clear_active_phase
}

write_error_summary() {
  local phase="${FAILED_PHASE:-准备阶段/未分类}" rc="${FAILED_RC:-1}" dur="${FAILED_DURATION:-0}"
  local start="${FAILED_LOG_START:-1}" end="${FAILED_LOG_END:-0}" raw clean key
  raw=$(mktemp 2>/dev/null || echo "/tmp/s905x4-error-raw.$$")
  clean=$(mktemp 2>/dev/null || echo "/tmp/s905x4-error-clean.$$")
  : > "$raw"
  if [ -n "${LOG:-}" ] && [ -f "$LOG" ]; then
    if [ "$end" -gt 0 ] && [ "$end" -ge "$start" ]; then
      sed -n "${start},${end}p" "$LOG" > "$raw" 2>/dev/null || true
    else
      tail -n 120 "$LOG" > "$raw" 2>/dev/null || true
    fi
  fi
  tr '\r' '\n' < "$raw" | sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g' \
    | grep -avE '^[[:space:]]*\[[|/\\-]\] ' > "$clean" 2>/dev/null || true
  {
    echo "构建错误摘要"
    echo "生成时间: $(now_ts)"
    echo "构建开始: ${BUILD_START_TS:-未知}"
    echo "失败阶段: ${phase}"
    echo "退出码: ${rc}"
    echo "阶段耗时(s): ${dur}"
    echo "失败时间: ${FAILED_TS:-$(now_ts)}"
    [ -n "${FAILED_MESSAGE:-}" ] && echo "错误信息: ${FAILED_MESSAGE}"
    echo "日志范围: ${start}-${end} 行（完整日志: ${LOG:-无}）"
    echo
    echo "## 错误关键字命中（最多 30 行）"
    key=$(grep -aiE 'error|fail|✗|失败|错误|unexpected end|No such file|cannot|unable|undefined reference|not found|conflict|fatal|panic|abort|denied|timeout|校验失败|异常' \
      "$clean" 2>/dev/null | tail -n 30 | awk '{print substr($0,1,400)}' || true)
    if [ -n "$key" ]; then printf '%s\n' "$key"; else echo "（无关键字命中）"; fi
    echo
    echo "## 失败阶段末尾有效输出（最多 20 行）"
    tail -n 20 "$clean" 2>/dev/null | awk '{print substr($0,1,400)}' || true
  } > "$ERROR_SUMMARY"
  rm -f -- "$raw" "$clean" 2>/dev/null || true
}

write_build_summary() {
  local status="$1" end_ts row phase st s e d need_header exit_code
  end_ts="$(now_ts)"
  BUILD_TOTAL_SECONDS=$(( $(date +%s) - BUILD_START_EPOCH ))
  [ "$BUILD_TOTAL_SECONDS" -ge 0 ] || BUILD_TOTAL_SECONDS=0
  exit_code=0
  [ "$status" = "SUCCESS" ] || exit_code="${FAILED_RC:-1}"
  {
    echo "S905X4 固件构建摘要"
    echo "结果: $status"
    echo "开始: ${BUILD_START_TS:-未知}"
    echo "结束: $end_ts"
    echo "总耗时(s): ${BUILD_TOTAL_SECONDS}"
    echo "完整日志: ${LOG:-无}"
    if [ "$status" != "SUCCESS" ]; then
      echo "错误摘要: ${ERROR_SUMMARY:-无}"
      echo "失败阶段: ${FAILED_PHASE:-准备阶段/未分类}"
      echo "退出码: ${FAILED_RC:-1}"
      [ -n "${FAILED_MESSAGE:-}" ] && echo "错误信息: ${FAILED_MESSAGE}"
    elif [ -n "${STATE:-}" ] && [ -s "$STATE" ]; then
      . "$STATE" 2>/dev/null || true
      echo "固件: ${DEST:-${LOCAL:-未知}}"
      echo "MD5: ${MD5:-未知}"
    fi
    echo
    echo "阶段耗时:"
    printf '阶段\t状态\t开始时间\t结束时间\t耗时(s)\n'
    if [ "${#TIMING_ROWS[@]}" -gt 0 ]; then
      for row in "${TIMING_ROWS[@]}"; do
        IFS=$'\t' read -r phase st s e d <<< "$row"
        printf '%s\t%s\t%s\t%s\t%s\n' "$phase" "$st" "$s" "$e" "$d"
      done
    else
      echo "（无阶段记录）"
    fi
  } > "$SUMMARY"
  [ -s "$TIMING_HISTORY" ] && need_header=0 || need_header=1
  {
    [ "$need_header" -eq 1 ] && printf 'build_started_at\tbuild_duration_s\tphase\tstatus\tphase_started_at\tphase_ended_at\tphase_duration_s\texit_code\n'
    if [ "${#TIMING_ROWS[@]}" -gt 0 ]; then
      for row in "${TIMING_ROWS[@]}"; do
        IFS=$'\t' read -r phase st s e d <<< "$row"
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "${BUILD_START_TS:-unknown}" "$BUILD_TOTAL_SECONDS" "$phase" "$st" "$s" "$e" "$d" "$exit_code"
      done
    else
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "${BUILD_START_TS:-unknown}" "$BUILD_TOTAL_SECONDS" "-" "$status" "$end_ts" "$end_ts" 0 "$exit_code"
    fi
  } >> "$TIMING_HISTORY"
}

finalize_build() {
  local rc="${1:-0}" status="SUCCESS" end_ts dur
  [ "${SUMMARY_FINALIZED:-0}" -eq 1 ] && return 0
  SUMMARY_FINALIZED=1
  if [ "$rc" -ne 0 ]; then
    status="FAILED"
    if [ -n "${ACTIVE_PHASE:-}" ]; then
      end_ts="$(now_ts)"
      dur=$(( $(date +%s) - ${ACTIVE_START_EPOCH:-$(date +%s)} ))
      timing_record "$ACTIVE_PHASE" "FAIL" "$ACTIVE_START_TS" "$end_ts" "$dur"
      [ -n "${FAILED_PHASE:-}" ] || FAILED_PHASE="$ACTIVE_PHASE"
      [ "${FAILED_RC:-0}" -ne 0 ] || FAILED_RC="$rc"
      [ -n "${FAILED_TS:-}" ] || FAILED_TS="$end_ts"
      [ "${FAILED_DURATION:-0}" -ne 0 ] || FAILED_DURATION="$dur"
      clear_active_phase
    fi
    [ -n "${FAILED_PHASE:-}" ] || FAILED_PHASE="准备阶段/未分类"
    [ "${FAILED_RC:-0}" -ne 0 ] || FAILED_RC="$rc"
    [ -n "${FAILED_TS:-}" ] || FAILED_TS="$(now_ts)"
    if [ "${FAILED_LOG_START:-0}" -eq 0 ]; then
      FAILED_LOG_START=1
      FAILED_LOG_END=$(wc -l < "$LOG" 2>/dev/null || echo 0)
    fi
    write_error_summary
  fi
  write_build_summary "$status"
  if [ "$status" != "SUCCESS" ]; then
    printf '\n错误摘要: %s\n构建摘要: %s\n完整日志: %s\n' "$ERROR_SUMMARY" "$SUMMARY" "$LOG" >&2
  fi
}
on_exit() {
  local rc=$?
  finalize_build "$rc"
}

# ---- 主流程：环境校验 -> 依赖校验/下载 -> 应用补丁 -> 编译/输出 ----
: > "$LOG"
: > "$STATE"
rm -f -- "$ERROR_SUMMARY" 2>/dev/null || true
{
  echo "==== build-firmware $(date '+%F %T') ===="
  echo "R=$R" echo "D=$D" echo "K=$K" echo "LOG=$LOG"
} >> "$LOG"
trap 'on_exit' EXIT
printf '\033[1mS905X4 固件一键构建\033[0m  内核 %s（含 thermal）+ ip-full\n' "$KVER"
printf '完整日志: %s\n摘要: %s\n' "$LOG" "$SUMMARY"

echo '==== 阶段 1/4：机器工作环境校验 ===='
phase_begin "准备: 机器工作环境校验"
check_host_env
phase_end OK

LOCK_FILE="${TMPDIR:-/tmp}/s905x4-build-firmware.lock"
exec 9>"$LOCK_FILE"
flock -n 9 || die "已有 build-firmware.sh 在运行（锁：$LOCK_FILE），请等待其完成。"

echo '==== 阶段 2/4：仓库工作依赖校验与下载 ===='
phase_begin "准备: 仓库依赖校验与下载"
select_mirror
STAGE_DEPS_START=$SECONDS
ensure_deps
phase_end OK

echo '==== 阶段 3/4：应用脚本补丁 ===='
phase_begin "准备: 应用脚本补丁"
apply_patches
phase_end OK
[ $((SECONDS - STAGE_DEPS_START)) -ge 3 ] && printf '依赖/补丁准备完成（%ds）\n' $((SECONDS - STAGE_DEPS_START))

[ -x "$TC/bin/aarch64-openwrt-linux-musl-gcc" ] || die "toolchain 不存在：$TC"
kernel_tree_ok || die "内核树未就绪：$K"
[ -f "$A/remake" ] || die "ophub 未就绪：$A"

echo '==== 阶段 4/4：编译并输出结果 ===='
[ "$FROM_STAGE" != 1 ] && printf '续跑: 从阶段 %s 开始（之前阶段须已有产物）\n' "$FROM_STAGE"
[ -n "$SKIP_STAGES" ] && printf '跳过阶段: %s\n' "$SKIP_STAGES"

# ---- 阶段执行器：后台跑函数，输出进日志，控制台单行进度 ----
run_step() {
  local name="$1" fn="$2" kind="${3:-}" t0=$SECONDS rc ts_now log_start end_ts dur label
  STAGE=$((STAGE+1))
  label="[$STAGE/$TOTAL] $name"
  if [ "$STAGE" -lt "$FROM_STAGE" ] || printf ' %s ' "$SKIP_STAGES" | grep -q " $STAGE "; then
    ts_now="$(now_ts)"
    printf '\n\033[1;33m[%d/%d] %s — ⊘ 跳过\033[0m\n' "$STAGE" "$TOTAL" "$name" | tee -a "$LOG"
    timing_record "$label" "SKIP" "$ts_now" "$ts_now" 0
    return 0
  fi
  printf '\n\033[1;36m[%d/%d] %s\033[0m\n' "$STAGE" "$TOTAL" "$name" | tee -a "$LOG"
  log_start=$(( $(wc -l < "$LOG" 2>/dev/null || echo 0) + 1 ))
  phase_begin "$label"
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
  end_ts="$(now_ts)"
  dur=$(( $(date +%s) - ACTIVE_START_EPOCH ))
  if [ "$rc" -ne 0 ]; then
    timing_record "$label" "FAIL" "$ACTIVE_START_TS" "$end_ts" "$dur"
    FAILED_PHASE="$label"
    FAILED_RC="$rc"
    FAILED_TS="$end_ts"
    FAILED_DURATION="$dur"
    FAILED_LOG_START="$log_start"
    FAILED_LOG_END=$(wc -l < "$LOG" 2>/dev/null || echo 0)
    clear_active_phase
    printf '  \033[1;31m✗ 失败\033[0m (rc=%s, %ds) — 错误摘要: %s\n' "$rc" "$dur" "$ERROR_SUMMARY" | tee -a "$LOG"
    finalize_build "$rc"
    exit "$rc"
  fi
  timing_record "$label" "OK" "$ACTIVE_START_TS" "$end_ts" "$dur"
  clear_active_phase
  printf '  \033[1;32m✓ 完成\033[0m (%ds)\n' "$dur" | tee -a "$LOG"
}

# ---- 各阶段 ----
# 把仓库 patches-6.12.112 同步成 OpenWrt 的 900-*.patch；OpenWrt 只在 prepare 时应用，
# 所以补丁有更新必须重新 prepare 内核树，否则改动不生效（这里只报警，不擅自清理内核树）。
build_kernel() {
  cp "$R/config/kernel-openwrt-$KVER.config" "$K/.config"
  cd "$K"
  local -a cc_arg=()
  if command -v ccache >/dev/null 2>&1; then
    local ccache_dir="${CCACHE_DIR:-${XDG_CACHE_HOME:-${HOME:-$R}/.cache}/s905x4-ccache}"
    mkdir -p "$ccache_dir" || die "无法创建 ccache 目录：$ccache_dir"
    export CCACHE_DIR="$ccache_dir"
    # 避免 /run/user/... tmpfs（常见仅数百 MB）被并发临时文件占满导致 ccache 回退为不可缓存。
    # 注意：ccache 的环境变量名是 CCACHE_TEMPDIR（不是 CCACHE_TEMPORARY_DIR）。
    export CCACHE_TEMPDIR="${CCACHE_TEMPDIR:-$ccache_dir/tmp}"
    mkdir -p "$CCACHE_TEMPDIR" || die "无法创建 ccache 临时目录：$CCACHE_TEMPDIR"
    cc_arg=(CC="ccache aarch64-openwrt-linux-musl-gcc")
    echo "ccache 已启用：$CCACHE_DIR（临时目录：$CCACHE_TEMPDIR）"
  else
    echo "未找到 ccache，使用直接编译（建议安装 ccache 以加速后续内核重建）"
  fi
  if [ "${#cc_arg[@]}" -gt 0 ]; then
    env -u LD_LIBRARY_PATH PATH="$TC/bin:$PATH" STAGING_DIR="$TC" \
      make ARCH=arm64 CROSS_COMPILE=aarch64-openwrt-linux-musl- LOCALVERSION= \
      "${cc_arg[@]}" -j"$(nproc)" Image dtbs modules
  else
    env -u LD_LIBRARY_PATH PATH="$TC/bin:$PATH" STAGING_DIR="$TC" \
      make ARCH=arm64 CROSS_COMPILE=aarch64-openwrt-linux-musl- LOCALVERSION= \
      -j"$(nproc)" Image dtbs modules
  fi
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

VERIFY_WORK=""; VERIFY_LOOP=""
verify_cleanup() {
  if [ -n "${VERIFY_LOOP:-}" ]; then
    sudo -n umount "$VERIFY_WORK/p2" 2>/dev/null || true
    sudo -n umount "$VERIFY_WORK/p1" 2>/dev/null || true
    sudo -n losetup -d "$VERIFY_LOOP" 2>/dev/null || true
  fi
  if [ -n "${VERIFY_WORK:-}" ]; then
    rm -rf -- "$VERIFY_WORK"
  fi
  VERIFY_WORK=""; VERIFY_LOOP=""
}

verify() {
  # ---- 既有 5 项 ----
  tar tzf "$A/openwrt-armsr/"*rootfs.tar.gz | grep -E 'usr/sbin/ip$|libstdbuf' \
    || { echo "校验失败：rootfs 缺 ip-full/stdbuf"; return 1; }
  local n; n=$(grep -c 'echo eth > /sys/class/leds/openvfd/led_on' "$DF/etc/init.d/openvfd" || true)
  [ "$n" = 0 ] || { echo "校验失败：init 仍有无条件点亮"; return 1; }
  [ -f "$DF/usr/sbin/openvfd-linkd" ] || { echo "校验失败：缺 openvfd-linkd"; return 1; }
  grep -qE '^https://[^/[:space:]]+/openwrt/releases/' "$DF/etc/apk/repositories.d/distfeeds.list" \
    || { echo "校验失败：distfeeds.list 缺失或格式异常"; return 1; }
  grep -qE 'BLANK1="708"' "$A/make-openwrt/openwrt-files/common-files/usr/sbin/openwrt-install-amlogic" \
    || { echo "校验失败：eMMC BLANK1 修复丢失"; return 1; }

  # ---- 覆盖层 / 补丁漂移检查 ----
  # distfeeds.list 会被 sync_overlay 按本次实测可用源重写，不参与逐字节比对。
  diff -rq --exclude=distfeeds.list "$R/board/s905x4/rootfs" "$DF" >/dev/null 2>&1 \
    || { echo "校验失败：board/s905x4/rootfs 与 different-files overlay 有漂移"; \
         diff -rq --exclude=distfeeds.list "$R/board/s905x4/rootfs" "$DF" | head -5; return 1; }
  diff -rq "$R/board/s905x4/bootfs" "${DF%/rootfs}/bootfs" >/dev/null 2>&1 \
    || { echo "校验失败：board/s905x4/bootfs 与 different-files bootfs 有漂移"; return 1; }
  local pf
  for pf in "$R"/patches-6.12.112/*.patch; do
    cmp -s "$pf" "$SRC/target/linux/armsr/patches-6.12/900-$(basename "$pf")" \
      || { echo "校验失败：内核补丁漂移 $(basename "$pf")"; return 1; }
  done
  for pf in "$R"/board/s905x4/rootfs/usr/sbin/openwrt-*; do
    bash -n "$pf" || { echo "校验失败：脚本语法错误 $(basename "$pf")"; return 1; }
  done

  # ---- 最终 .img.gz 离线校验 ----
  local IMG
  IMG=$(find "$A" -name "*.img.gz" -printf '%T@ %p\n' | sort -rn | head -1 | cut -d' ' -f2-)
  [ -n "$IMG" ] && [ -s "$IMG" ] || { echo "校验失败：未找到最终 .img.gz"; return 1; }
  echo "  镜像：$IMG ($(du -h "$IMG" | cut -f1))"
  gzip -t "$IMG" || { echo "校验失败：.img.gz 损坏（gzip -t）"; return 1; }

  VERIFY_WORK="$(mktemp -d "$D/.verify-XXXXXX")" || { echo "校验失败：无法创建临时目录"; return 1; }
  VERIFY_LOOP=""
  trap verify_cleanup EXIT
  mkdir -p "$VERIFY_WORK/p1" "$VERIFY_WORK/p2"
  gzip -dc "$IMG" > "$VERIFY_WORK/img" || { echo "校验失败：解压 .img.gz 失败"; return 1; }
  VERIFY_LOOP=$(sudo -n losetup -fP --read-only --show "$VERIFY_WORK/img") \
    || { echo "校验失败：losetup 挂载镜像失败"; return 1; }
  local i=0
  while [ ! -b "${VERIFY_LOOP}p1" ] || [ ! -b "${VERIFY_LOOP}p2" ]; do
    i=$((i + 1))
    [ "$i" -le 15 ] || { echo "校验失败：镜像缺少 p1/p2 分区节点"; return 1; }
    sleep 1
  done
  sudo -n mount -t vfat -o ro "${VERIFY_LOOP}p1" "$VERIFY_WORK/p1" \
    || { echo "校验失败：镜像 p1(vfat) 无法挂载"; return 1; }
  sudo -n mount -t btrfs -o ro "${VERIFY_LOOP}p2" "$VERIFY_WORK/p2" \
    || { echo "校验失败：镜像 p2(btrfs) 无法挂载"; return 1; }
  local BOOT="$VERIFY_WORK/p1" ROOTFS="$VERIFY_WORK/p2"

  # bootfs：boot.config / box-config / bootscript / 内核与 DTB md5 / zImage 副本
  [ -f "$BOOT/boot.config" ] || { echo "校验失败：bootfs 缺 boot.config"; return 1; }
  grep -q '^box=vontarx4_gigabit$' "$BOOT/boot.config" \
    || { echo "校验失败：boot.config box 不是 vontarx4_gigabit"; return 1; }
  grep -q "^release=${KVER}$" "$BOOT/boot.config" \
    || { echo "校验失败：boot.config release 不是 ${KVER}"; return 1; }
  [ -f "$BOOT/box-config/box-vontarx4_gigabit.config" ] \
    || { echo "校验失败：bootfs 缺 box-vontarx4_gigabit.config"; return 1; }
  if grep -qE '^(cmd_pre_boot[0-9]+|root_part|root_partuuid|fallback_root)=' "$BOOT/box-config/box-vontarx4_gigabit.config"; then
    echo "校验失败：镜像 box-config 不应预置 root 注入键（安装/升级时才写入）"; return 1
  fi
  [ -f "$BOOT/bootscript" ] || { echo "校验失败：bootfs 缺 bootscript"; return 1; }
  [ "$(md5sum "$BOOT/bootscript" | cut -d' ' -f1)" = "$(md5sum "$R/board/s905x4/bootfs/bootscript" | cut -d' ' -f1)" ] \
    || { echo "校验失败：bootscript 与 board 版本不一致"; return 1; }
  grep -aq 'part uuid' "$BOOT/bootscript" && grep -aq 'root_part' "$BOOT/bootscript" \
    && grep -aq 'root_partuuid' "$BOOT/bootscript" \
    || { echo "校验失败：bootscript 缺 PARTUUID 根分区解析逻辑"; return 1; }
  grep -aq 'mmcblk${devnum}p2' "$BOOT/bootscript" \
    && { echo "校验失败：bootscript 仍用 U-Boot devnum 推导 Linux mmcblk"; return 1; }
  [ "$(stat -c%s "$BOOT/bootscript")" -le 4096 ] \
    || { echo "校验失败：bootscript 超过 4K 限制"; return 1; }
  [ -f "$BOOT/vmlinuz-${KVER}" ] || { echo "校验失败：bootfs 缺 vmlinuz-${KVER}"; return 1; }
  [ "$(md5sum "$BOOT/vmlinuz-${KVER}" | cut -d' ' -f1)" = "$(md5sum "$K/arch/arm64/boot/Image" | cut -d' ' -f1)" ] \
    || { echo "校验失败：vmlinuz-${KVER} 与编译产物 Image md5 不一致"; return 1; }
  [ -f "$BOOT/zImage" ] && \
  [ "$(md5sum "$BOOT/zImage" | cut -d' ' -f1)" = "$(md5sum "$BOOT/vmlinuz-${KVER}" | cut -d' ' -f1)" ] \
    || { echo "校验失败：zImage 与 vmlinuz-${KVER} 不一致"; return 1; }
  local dtb
  for dtb in meson-sc2-s905x4-gbit.dtb meson-sc2-s905x4-ah212.dtb meson-sc2-s905x4-hk1-rbox-x4.dtb; do
    [ -f "$BOOT/dtb/amlogic/$dtb" ] || { echo "校验失败：bootfs 缺 dtb $dtb"; return 1; }
    [ "$(md5sum "$BOOT/dtb/amlogic/$dtb" | cut -d' ' -f1)" = "$(md5sum "$K/arch/arm64/boot/dts/amlogic/$dtb" | cut -d' ' -f1)" ] \
      || { echo "校验失败：dtb $dtb 与编译产物 md5 不一致"; return 1; }
    grep -aq 'arm,mali-bifrost' "$BOOT/dtb/amlogic/$dtb" \
      || { echo "校验失败：dtb $dtb 缺 arm,mali-bifrost 兼容字符串"; return 1; }
  done
  grep -q '^CONFIG_DRM_PANFROST=y$' "$K/.config" \
    || { echo "校验失败：内核配置未启用 CONFIG_DRM_PANFROST"; return 1; }
  grep -q '^# CONFIG_DEVFREQ_THERMAL is not set$' "$K/.config" \
    || { echo "校验失败：内核配置未关闭 CONFIG_DEVFREQ_THERMAL"; return 1; }

  # rootfs：flake release / modules / ABI / luci-app-amlogic / 板级覆盖文件 / inittab / 源
  local rel="$ROOTFS/etc/flippy-openwrt-release"
  [ -f "$rel" ] || { echo "校验失败：rootfs 缺 /etc/flippy-openwrt-release"; return 1; }
  grep -q "^KERNEL_VERSION='${KVER}'$" "$rel" \
    || { echo "校验失败：rootfs KERNEL_VERSION 不是 ${KVER}"; return 1; }
  grep -q "^BOARD='s905x4'$" "$rel" || { echo "校验失败：rootfs BOARD 不是 s905x4"; return 1; }
  grep -q "^FAMILY='meson-sc2'$" "$rel" || { echo "校验失败：rootfs FAMILY 不是 meson-sc2"; return 1; }
  grep -q "^PLATFORM='amlogic'$" "$rel" || { echo "校验失败：rootfs PLATFORM 不是 amlogic"; return 1; }
  [ -s "$ROOTFS/lib/modules/${KVER}/modules.dep" ] \
    || { echo "校验失败：rootfs 缺 /lib/modules/${KVER}/modules.dep"; return 1; }
  local ko sz vm m
  for m in openvfd tun veth nf_conntrack act_bpf brcmfmac brcmutil; do
    ko=$(find "$ROOTFS/lib/modules/${KVER}" -name "${m}.ko" | head -n1)
    [ -n "$ko" ] || { echo "校验失败：rootfs 缺 ${m}.ko"; return 1; }
    sz=$(env -u LD_LIBRARY_PATH PATH="$TC/bin:$PATH" \
         aarch64-openwrt-linux-musl-objdump -h "$ko" | awk '/this_module/{print $3}')
    [ "$sz" = "000004c0" ] || { echo "校验失败：${m}.ko this_module=$sz != 000004c0"; return 1; }
    vm=$(strings "$ko" | sed -n 's/^vermagic=//p' | head -1)
    [ "$vm" = "$KVER SMP mod_unload aarch64" ] \
      || { echo "校验失败：${m}.ko vermagic=[$vm] 不符"; return 1; }
  done
  [ -f "$ROOTFS/lib/apk/packages/luci-app-amlogic.list" ] \
    || { echo "校验失败：rootfs 缺 luci-app-amlogic"; return 1; }
  [ -f "$ROOTFS/lib/apk/packages/libmesa-panfrost.list" ] \
    || { echo "校验失败：rootfs 缺 libmesa-panfrost（Panfrost Mesa 驱动）"; return 1; }
  [ -f "$ROOTFS/lib/apk/packages/libdrm.list" ] \
    || { echo "校验失败：rootfs 缺 libdrm"; return 1; }
  grep -q '^CONFIG_DEBUG_INFO_BTF=y$' "$K/.config" \
    || { echo "校验失败：内核配置未启用 CONFIG_DEBUG_INFO_BTF（honk 需要自带 BTF）"; return 1; }
  grep -q '^CONFIG_COMMON_CLK_PWM=y$' "$K/.config" \
    || { echo "校验失败：内核配置未启用 CONFIG_COMMON_CLK_PWM（wifi32k PWM 时钟）"; return 1; }
  grep -q '^CONFIG_WLAN_VENDOR_BROADCOM=y$' "$K/.config" \
    || { echo "校验失败：内核配置未启用 CONFIG_WLAN_VENDOR_BROADCOM"; return 1; }
  grep -q '^CONFIG_BRCMUTIL=m$' "$K/.config" \
    || { echo "校验失败：内核配置未启用 CONFIG_BRCMUTIL=m"; return 1; }
  grep -q '^CONFIG_BRCMFMAC=m$' "$K/.config" \
    || { echo "校验失败：内核配置未启用 CONFIG_BRCMFMAC=m"; return 1; }
  grep -q '^CONFIG_BRCMFMAC_SDIO=y$' "$K/.config" \
    || { echo "校验失败：内核配置未启用 CONFIG_BRCMFMAC_SDIO=y"; return 1; }
  [ -s "$ROOTFS/lib/firmware/brcm/brcmfmac4339-sdio.bin" ] \
    || { echo "校验失败：rootfs 缺 BCM4339 固件 brcmfmac4339-sdio.bin"; return 1; }
  local nvram="$ROOTFS/lib/firmware/brcm/brcmfmac4339-sdio.amlogic,sc2.txt"
  [ -s "$nvram" ] && grep -qE '^macaddr=9E:62:' "$nvram" \
    || { echo "校验失败：rootfs 缺 amlogic,sc2 NVRAM 或随机 MAC"; return 1; }
  local pkg
  for pkg in honk luci-app-honk luci-lib-daeuniverse luci-i18n-daeuniverse-zh-cn \
             vmlinux-btf-builtin easytier luci-app-easytier luci-i18n-easytier-zh-cn; do
    [ -f "$ROOTFS/lib/apk/packages/${pkg}.list" ] \
      || { echo "校验失败：rootfs 缺软件包 $pkg"; return 1; }
  done
  if [ -e "$ROOTFS/lib/apk/packages/vmlinux-btf.list" ]; then
    echo "校验失败：不应安装 daeuniverse/官方 vmlinux-btf 数据包（只允许 vmlinux-btf-builtin）"; return 1
  fi
  [ -x "$ROOTFS/usr/bin/honk-core" ] && [ -f "$ROOTFS/etc/init.d/honk" ] \
    && [ -f "$ROOTFS/etc/config/honk" ] \
    || { echo "校验失败：rootfs 缺 honk 程序或服务配置"; return 1; }
  if [ -e "$ROOTFS/usr/bin/dae" ] || [ -e "$ROOTFS/lib/apk/packages/dae.list" ] \
      || [ -e "$ROOTFS/lib/apk/packages/luci-app-dae.list" ]; then
    echo "校验失败：只要求 honk，rootfs 不应包含 dae"; return 1
  fi
  [ -x "$ROOTFS/usr/bin/easytier-core" ] && [ -x "$ROOTFS/usr/bin/easytier-cli" ] \
    && [ -f "$ROOTFS/etc/init.d/easytier" ] && [ -f "$ROOTFS/etc/config/easytier" ] \
    && [ -f "$ROOTFS/usr/lib/lua/luci/controller/easytier.lua" ] \
    || { echo "校验失败：rootfs 缺 EasyTier 核心或 LuCI 资源"; return 1; }
  [ -f "$ROOTFS/etc/apk/keys/daeuniverse.pem" ] \
    && [ "$(md5sum "$R/board/s905x4/rootfs/etc/apk/keys/daeuniverse.pem" | cut -d' ' -f1)" = \
         "$(md5sum "$ROOTFS/etc/apk/keys/daeuniverse.pem" | cut -d' ' -f1)" ] \
    || { echo "校验失败：rootfs daeuniverse 公钥缺失或不一致"; return 1; }
  local dae_feed="$ROOTFS/etc/apk/repositories.d/daeuniverse.list"
  [ -f "$dae_feed" ] \
    && grep -qxF '@daeuniverse https://openwrt.daeuniverse.org/25.12/packages/aarch64_generic/packages.adb' "$dae_feed" \
    || { echo "校验失败：rootfs daeuniverse 源配置不正确"; return 1; }
  if grep -q 'kmods' "$dae_feed"; then
    echo "校验失败：daeuniverse 源不应包含 kmods 行"; return 1
  fi
  if [ -e "$ROOTFS/usr/bin/frpc" ] || [ -e "$ROOTFS/usr/bin/frps" ] \
      || [ -e "$ROOTFS/etc/init.d/frpc" ] || [ -e "$ROOTFS/etc/init.d/frps" ]; then
    echo "校验失败：frp 已默认禁用，rootfs 不应包含 frpc/frps"; return 1
  fi
  [ -d "$ROOTFS/www/luci-static/argon" ] && [ -f "$ROOTFS/etc/config/argon" ] \
    && [ -f "$ROOTFS/lib/apk/packages/luci-theme-argon.list" ] \
    || { echo "校验失败：rootfs 缺 argon 主题资源或包记录"; return 1; }
  [ -x "$ROOTFS/etc/uci-defaults/98-argon-theme" ] \
    || { echo "校验失败：rootfs 缺可执行 /etc/uci-defaults/98-argon-theme"; return 1; }
  [ "$(md5sum "$R/board/s905x4/rootfs/etc/uci-defaults/98-argon-theme" | cut -d' ' -f1)" = \
    "$(md5sum "$ROOTFS/etc/uci-defaults/98-argon-theme" | cut -d' ' -f1)" ] \
    || { echo "校验失败：98-argon-theme 与 board 版本不一致"; return 1; }
  sh -n "$ROOTFS/etc/uci-defaults/98-argon-theme" \
    || { echo "校验失败：98-argon-theme 语法错误"; return 1; }
  [ -x "$ROOTFS/etc/uci-defaults/97-wifi-config" ] \
    && [ "$(md5sum "$R/board/s905x4/rootfs/etc/uci-defaults/97-wifi-config" | cut -d' ' -f1)" = \
         "$(md5sum "$ROOTFS/etc/uci-defaults/97-wifi-config" | cut -d' ' -f1)" ] \
    || { echo "校验失败：rootfs 缺可执行 /etc/uci-defaults/97-wifi-config 或与 board 版本不一致"; return 1; }
  sh -n "$ROOTFS/etc/uci-defaults/97-wifi-config" \
    || { echo "校验失败：97-wifi-config 语法错误"; return 1; }
  local f b
  for f in "$R"/board/s905x4/rootfs/usr/sbin/openwrt-*; do
    b=$(basename "$f")
    [ -f "$ROOTFS/usr/sbin/$b" ] && [ -x "$ROOTFS/usr/sbin/$b" ] \
      || { echo "校验失败：rootfs 缺可执行脚本 /usr/sbin/$b"; return 1; }
    [ "$(md5sum "$f" | cut -d' ' -f1)" = "$(md5sum "$ROOTFS/usr/sbin/$b" | cut -d' ' -f1)" ] \
      || { echo "校验失败：rootfs /usr/sbin/$b 与 board 版本不一致"; return 1; }
    bash -n "$ROOTFS/usr/sbin/$b" || { echo "校验失败：rootfs /usr/sbin/$b 语法错误"; return 1; }
  done
  if grep -qE 'setenv root /dev/mmcblk[0-9]' \
      "$ROOTFS/usr/sbin/openwrt-install-amlogic" "$ROOTFS/usr/sbin/openwrt-update-amlogic"; then
    echo "校验失败：安装/升级脚本仍硬编码 root 注入设备名"; return 1
  fi
  grep -q 'pin_emmc_root' "$ROOTFS/usr/sbin/openwrt-install-amlogic" \
    && grep -q 'pin_emmc_root' "$ROOTFS/usr/sbin/openwrt-update-amlogic" \
    && grep -q 'root_part=' "$ROOTFS/usr/sbin/openwrt-install-amlogic" \
    && grep -q 'root_part=' "$ROOTFS/usr/sbin/openwrt-update-amlogic" \
    && grep -q 'root_partuuid=' "$ROOTFS/usr/sbin/openwrt-install-amlogic" \
    && grep -q 'root_partuuid=' "$ROOTFS/usr/sbin/openwrt-update-amlogic" \
    || { echo "校验失败：安装/升级脚本缺动态 root_part/PARTUUID 注入逻辑"; return 1; }
  [ "$(md5sum "$R/board/s905x4/rootfs/usr/sbin/openvfd-linkd" | cut -d' ' -f1)" = \
    "$(md5sum "$ROOTFS/usr/sbin/openvfd-linkd" | cut -d' ' -f1)" ] \
    || { echo "校验失败：rootfs /usr/sbin/openvfd-linkd 与 board 版本不一致"; return 1; }
  [ "$(md5sum "$R/board/s905x4/rootfs/etc/inittab" | cut -d' ' -f1)" = \
    "$(md5sum "$ROOTFS/etc/inittab" | cut -d' ' -f1)" ] \
    || { echo "校验失败：rootfs /etc/inittab 与 board 版本不一致"; return 1; }
  grep -q '^ttyS0::' "$ROOTFS/etc/inittab" || { echo "校验失败：inittab 缺 ttyS0 串口登录"; return 1; }
  grep -q '^ttyAML0::' "$ROOTFS/etc/inittab" || { echo "校验失败：inittab 缺 ttyAML0"; return 1; }
  grep -q '^tty0::' "$ROOTFS/etc/inittab" || { echo "校验失败：inittab 缺 tty0"; return 1; }
  [ "$(md5sum "$R/board/s905x4/rootfs/etc/amlogic_backup_list.conf" | cut -d' ' -f1)" = \
    "$(md5sum "$ROOTFS/etc/amlogic_backup_list.conf" | cut -d' ' -f1)" ] \
    || { echo "校验失败：rootfs /etc/amlogic_backup_list.conf 与 board 版本不一致"; return 1; }
  local upjs="$ROOTFS/www/luci-static/resources/view/amlogic/upload.js"
  [ -f "$upjs" ] || { echo "校验失败：rootfs 缺 amlogic upload.js"; return 1; }
  [ "$(md5sum "$R/board/s905x4/rootfs/www/luci-static/resources/view/amlogic/upload.js" | cut -d' ' -f1)" = \
    "$(md5sum "$upjs" | cut -d' ' -f1)" ] \
    || { echo "校验失败：rootfs amlogic upload.js 与 board 版本不一致"; return 1; }
  grep -q 'cgi-upload' "$upjs" && ! grep -q 'upload_chunk' "$upjs" \
    || { echo "校验失败：amlogic upload.js 未切换到 cgi-upload 流式上传"; return 1; }
  [ -e "$ROOTFS/www/cgi-bin/cgi-upload" ] || { echo "校验失败：rootfs 缺 cgi-upload"; return 1; }
  for b in './etc/easytier/' './etc/honk/config.dae' './etc/honk/data/state/'; do
    grep -qxF "$b" "$ROOTFS/etc/amlogic_backup_list.conf" \
      || { echo "校验失败：备份清单缺 $b"; return 1; }
  done
  local feeds="$ROOTFS/etc/apk/repositories.d/distfeeds.list"
  [ -s "$feeds" ] || { echo "校验失败：rootfs 缺 distfeeds.list"; return 1; }
  if grep -vqE '^https://[^/[:space:]]+/openwrt/releases/[0-9]' "$feeds"; then
    echo "校验失败：rootfs distfeeds.list 含无效镜像行"; return 1
  fi

  verify_cleanup
  trap - EXIT
  echo "校验 OK（overlay/补丁无漂移；image：bootfs 内核/DTB md5、box-config 注入点、rootfs 版本/模块 ABI、板级脚本/备份表/inittab/Argon 主题/Panfrost+Mesa/honk+EasyTier/BRCM4339 WiFi/镜像源/流式上传）"
}

# 只维护本项目的规范命名固件，每个目录只保留最近 KEEP_IMAGES 份
prune_firmware_dir() {
  local dir="${1:-}" keep="$KEEP_IMAGES" name ts idx=0 target
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  while IFS=$'\t' read -r ts name; do
    [ -n "$name" ] || continue
    idx=$((idx + 1))
    [ "$idx" -le "$keep" ] && continue
    target="$dir/$name"
    if ! rm -f -- "$target" 2>/dev/null; then
      sudo -n rm -f -- "$target" || echo "  警告：无法清理旧固件 $target" >&2
    fi
    echo "  [保留${keep}份] 已清理旧固件：$target"
  done < <(
    find "$dir" -maxdepth 1 -type f -name '*.img.gz' -printf '%f\n' 2>/dev/null |
    while IFS= read -r name; do
      [[ "$name" =~ ^openwrt_(official_)?amlogic_s905x4_k[0-9.]+_[0-9]{8}-[0-9]{4}\.img\.gz$ ]] || continue
      ts="${name%.img.gz}"; ts="${ts##*_}"
      printf '%s\t%s\n' "$ts" "$name"
    done | sort -r
  )
}

deliver() {
  local IMG NAME DL_DIR SRC_MD5 DST_MD5
  IMG=$(find "$A" -name "*.img.gz" -printf '%T@ %p\n' | sort -rn | head -1 | cut -d' ' -f2-)
  [ -n "$IMG" ] || { echo "未找到 img.gz"; return 1; }
  NAME="$(basename "$IMG")"
  # 镜像名由 remake 打包时一次性生成单一时间戳 _YYYYMMDD-HHMM；交付只原样移动，不追加时间戳、不改名
  if ! [[ "$NAME" =~ ^openwrt_(official_)?amlogic_s905x4_k[0-9.]+_[0-9]{8}-[0-9]{4}\.img\.gz$ ]]; then
    echo "镜像名不符合单一时间戳规范：$NAME（需重跑打包阶段生成规范文件名，禁止交付阶段改名）" >&2
    return 1
  fi
  LOCAL="$IMG"
  DEST="$IMG"
  MD5=$(md5sum "$LOCAL" | cut -d' ' -f1)
  if [ "$DELIVER_HOST" -eq 1 ]; then
    if [ -n "${DOWNLOAD_DIR:-}" ]; then
      DL_DIR="$DOWNLOAD_DIR"
    elif [ -d "$HOST_DOWNLOAD_DIR" ]; then
      DL_DIR="$HOST_DOWNLOAD_DIR"
    else
      DL_DIR="$LOCAL_DOWNLOAD_DIR"
    fi
    mkdir -p -- "$DL_DIR" 2>/dev/null || sudo -n mkdir -p -- "$DL_DIR"
    [ -d "$DL_DIR" ] || { echo "无法创建下载目录：$DL_DIR" >&2; return 1; }
    DEST="${DL_DIR}/${NAME}"
    SRC_MD5="$MD5"
    cp "$IMG" "$DEST" 2>/dev/null || { sudo -n cp "$IMG" "$DEST"; sudo -n chown "$(id -un)" "$DEST"; }
    DST_MD5=$(md5sum "$DEST" 2>/dev/null | cut -d' ' -f1)
    if [ "$DST_MD5" != "$SRC_MD5" ]; then
      echo "交付校验失败：$DEST md5 不一致，保留 out 源文件" >&2; return 1
    fi
    MD5="$DST_MD5"
    if ! rm -f -- "$IMG" 2>/dev/null; then
      sudo -n rm -f -- "$IMG" || { echo "无法移除 out 源文件：$IMG" >&2; return 1; }
    fi
    echo "已移动到下载目录（out 已移除）：$DEST"
  else
    echo "未指定 --deliver，固件保留在 out：$LOCAL"
  fi
  prune_firmware_dir "$OUT_DIR"
  prune_firmware_dir "$HOST_DOWNLOAD_DIR"
  [ "$LOCAL_DOWNLOAD_DIR" != "$HOST_DOWNLOAD_DIR" ] && prune_firmware_dir "$LOCAL_DOWNLOAD_DIR"
  [ -n "${DOWNLOAD_DIR:-}" ] && [ "$DOWNLOAD_DIR" != "$HOST_DOWNLOAD_DIR" ] && [ "$DOWNLOAD_DIR" != "$LOCAL_DOWNLOAD_DIR" ] && prune_firmware_dir "$DOWNLOAD_DIR"
  printf 'LOCAL=%q\nDEST=%q\nMD5=%q\n' "$LOCAL" "$DEST" "$MD5" > "$STATE"
  echo "IMG=$IMG"; echo "LOCAL=$LOCAL"; echo "DEST=$DEST"; echo "MD5=$MD5"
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
run_step "输出产物（保留 out / 移动到下载）" deliver

finalize_build 0
printf '\n\033[1;32m==== 全部完成（总耗时 %ds）====\033[0m\n' "${BUILD_TOTAL_SECONDS:-$SECONDS}"
[ -s "$STATE" ] && . "$STATE"
if [ -z "${DEST:-}" ] && [ -n "${LOCAL:-}" ]; then DEST="$LOCAL"; fi
if [ -z "${DEST:-}" ]; then
  DEST=$(find "$A" -name "*.img.gz" -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)
  [ -n "$DEST" ] && MD5=$(md5sum "$DEST" | cut -d' ' -f1)
fi
printf '固件: %s\nMD5 : %s\n日志: %s\n摘要: %s\n' "${DEST:-（未找到产物，见日志）}" "${MD5:-—}" "$LOG" "$SUMMARY"
printf '上机验证清单见 PROJECT.md §7。\n'