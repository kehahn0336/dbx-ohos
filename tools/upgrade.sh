#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 升级上游到新 tag（一条命令走完四道门）
#
#   1. 重放补丁   —— 补丁能不能干净打上新版本
#   2. 锚点检查   —— 我们踩着的上游契约还在不在（比编译更能发现静默坏掉）
#   3. 接缝分级   —— L3（删改既有行）有没有越界
#   4. 编译       —— 真能出产物
#
# 用法：
#   sh tools/upgrade.sh v0.6.62              # 跑完四道门，不出包
#   sh tools/upgrade.sh v0.6.62 --build      # 顺带打 HAP
#   sh tools/upgrade.sh v0.6.62 --skip-sync  # 已手动 sync 过，只跑后面三道
#
# 设计原则：**任何一道门 FAIL 就停**，不要带着错的锚点往下编译 ——
# 编译通过但契约变了，是最难查的那种坏。
# ---------------------------------------------------------------------------
set -u
R=$(cd "$(dirname "$0")/.." && pwd)
TAG="${1:?用法: upgrade.sh <tag> [--build] [--skip-sync]}"
shift
DO_BUILD=0
SKIP_SYNC=0
for a in "$@"; do
  case "$a" in
    --build) DO_BUILD=1 ;;
    --skip-sync) SKIP_SYNC=1 ;;
  esac
done

step() { printf '\n\033[1m== %s ==\033[0m\n' "$1"; }
die()  { printf '\n\033[31m✗ %s\033[0m\n' "$1"; exit 1; }

if [ "$SKIP_SYNC" = 0 ]; then
  step "1/4 重放补丁到 $TAG"
  sh "$R/tools/sync-upstream.sh" "$TAG" || die "补丁重放失败 —— 看上面哪条 ✗，改冲突后再来"
else
  step "1/4 重放补丁（跳过）"
fi

step "2/4 锚点检查（补丁踩的上游契约）"
sh "$R/tools/check-anchors.sh" || die "锚点失效 —— 按 FAIL 后面的提示去看对应补丁。
  常见修法：上游改名了就跟进重命名；上游自己实现了就删我们的补丁。"

step "3/4 接缝分级（L3 是否越界）"
sh "$R/tools/check-seams.sh" --quiet
if [ $? -ne 0 ]; then
  die "L3（删改上游既有行）越界 —— 别调阈值，先做减法：删无效补丁 / 把逻辑挪进新文件。"
fi

step "4/4 编译后端 cdylib（release，约 30–45 分钟）"
cd "$R/work" || die "缺 work/"
. ../env-ohos.sh >/dev/null 2>&1
export CARGO_TARGET_DIR="$R/.tmp/upgrade-target"
cargo build --release -p dbx-ohos-ffi --target aarch64-unknown-linux-ohos \
  || die "编译失败 —— 上游 API 变了，看 rustc 报错定位到哪条补丁"
SO="$CARGO_TARGET_DIR/aarch64-unknown-linux-ohos/release/libdbx_ohos_ffi.so"
[ -f "$SO" ] || die "没产出 $SO"
printf '  产物 %s\n' "$(ls -lh "$SO" | awk '{print $5}')"

if [ "$DO_BUILD" = 1 ]; then
  step "5/5 打 HAP"
  cd "$R" || die "回不到工程根"
  DBX_SO_SRC="$SO" sh sync-ffi.sh || die "sync-ffi 失败"
  sh build.sh hap release || die "打 HAP 失败"
  echo
  echo "下一步：hdc install release/*.hap，然后连一次 agent 驱动看 server.log 有没有"
  echo "        [agent:ncp] bundled agent libs probe（这条日志=探测链路真跑起来了）。"
fi

printf '\n\033[32m✓ 升级到 %s 完成\033[0m\n' "$TAG"
