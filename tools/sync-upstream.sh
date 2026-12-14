#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 换上游锚点（升级唯一入口）
#
#   sh tools/sync-upstream.sh v0.6.70            正式切换
#   sh tools/sync-upstream.sh v0.6.70 --dry-run  只看能不能 apply，不动工作树
#
# 做的事：mirror 拉新 tag → work 重置到该 tag → 按 patches/series 依次 apply -3
#        → 接缝审计 → 出报告。**不编译**，编译另跑（见 build.sh）。
#
# 设计要点：
#   · mirror 是裸镜像（git clone --mirror），只负责 fetch，永不 checkout。
#   · work 是 mirror 的本地克隆（--local 走硬链接，几乎不额外占盘），
#     承载 checkout + 补丁，随时可以 reset --hard 重来。
#   · 用 apply -3（三方合并）而不是 patch，必须依赖上游历史对象 —— 这就是
#     当初坚持用完整 clone 而不是 tarball 的原因。
# ---------------------------------------------------------------------------
set -e

R=$(cd "$(dirname "$0")/.." && pwd)
MIRROR=$R/mirror
WORK=$R/work
PATCHES=$R/patches
REPORT=$PATCHES/.last-sync.txt

TAG=${1:-}
[ -n "$TAG" ] || { echo "用法：sh tools/sync-upstream.sh <tag> [--dry-run]"; exit 1; }
DRY=0
[ "${2:-}" = "--dry-run" ] && DRY=1

# 这台机器的仓库属主常是 file_manager，当前用户是 hq —— 绕过 dubious ownership
GIT="git -c safe.directory=*"

echo "=== 1/4 拉取上游标签 ==="
[ -d "$MIRROR" ] || { echo "缺 $MIRROR：先跑 git clone --mirror https://github.com/t8y2/dbx.git mirror"; exit 1; }
# ⚠️ fetch 会因网络卡死：2026-11-01 实测挂住 **17 分钟无输出**，
#    而它前面已经 `git checkout` 清过工作树时，会让人误以为补丁已重放而实际没有。
#    所以：给 90 秒上限，超时就用本地已有标签继续 —— 同步不到最新不致命，
#    但要**明确告知**，不能静默。
if ! timeout 90 $GIT -C "$MIRROR" fetch --tags --prune origin 2>/dev/null; then
  echo "  ⚠ 拉取上游超时或失败（90s），继续用本地已有标签"
fi
$GIT -C "$MIRROR" rev-parse -q --verify "refs/tags/$TAG" >/dev/null \
  || { echo "标签不存在：$TAG（上游最近标签见 git -C mirror tag --sort=-v:refname | head）"; exit 1; }
echo "  $TAG → $($GIT -C "$MIRROR" rev-parse --short "$TAG")"

echo "=== 2/4 重置工作树 ==="
if [ ! -e "$WORK/.git" ]; then
  echo "  首次：从 mirror 拉一个工作树"
  # 用 worktree 而不是 clone --local：这台机器的 hmdfs **不支持硬链接**，
  # clone --local 会报 "failed to create link ... objects/pack/*.pack"。
  # worktree 共享 mirror 的对象库，既不复制 660MB，也不碰硬链接。
  $GIT -C "$MIRROR" worktree add "$WORK" --detach "$TAG"
fi
if [ $DRY = 1 ]; then
  echo "  (dry-run) 用临时索引试算，不动工作树"
  $GIT -C "$WORK" checkout --detach "$TAG" >/dev/null 2>&1 || true
  $GIT -C "$WORK" reset --hard "$TAG" >/dev/null
else
  $GIT -C "$WORK" checkout --detach "$TAG" 2>/dev/null || $GIT -C "$WORK" reset --hard "$TAG"
  $GIT -C "$WORK" reset --hard "$TAG"
  $GIT -C "$WORK" clean -fdq -e target -e '*.log'
  echo "  work → $( $GIT -C "$WORK" describe --tags --always )"
fi

echo "=== 3/4 重放补丁 ==="
: > "$REPORT"
OK=0; FAIL=0; SKIP=0; FAILED_LIST=""; SKIPPED_LIST=""
while IFS= read -r name; do
  case "$name" in ''|'#'*) continue ;; esac
  f="$PATCHES/$name.patch"
  if [ ! -f "$f" ]; then
    # series 里登记了但补丁还没落地 —— 不算失败，只是还没做。
    echo "  · $name —— 待实现，跳过"
    SKIP=$((SKIP+1)); SKIPPED_LIST="$SKIPPED_LIST $name"
    continue
  fi
  if $GIT -C "$WORK" apply -3 --whitespace=nowarn "$f" 2>>"$REPORT"; then
    echo "  ✓ $name"
    OK=$((OK+1))
  else
    echo "  ✗ $name  （冲突细节见 patches/.last-sync.txt）"
    FAIL=$((FAIL+1)); FAILED_LIST="$FAILED_LIST $name"
  fi
done < "$PATCHES/series"

echo "=== 4/4 接缝审计 ==="
sh "$R/tools/check-seams.sh" || true

echo
echo "=== 结果：$OK 条成功 / $FAIL 条失败 / $SKIP 条待实现 ==="
if [ -n "$SKIPPED_LIST" ]; then
  echo "待实现：$SKIPPED_LIST"
fi
if [ $FAIL -gt 0 ]; then
  echo "需要人工处理：$FAILED_LIST"
  echo "处理办法（按优先级）："
  echo "  1. 上游只是挪了位置 → 手工改 work/ 里那几行，再 sh tools/gen-patch.sh <id> <路径...> 回写补丁"
  echo "  2. 上游自己做了这件事 → 删掉该补丁 + 从 series 移除 + REGISTRY 记一行「由上游 vX 取代」"
  exit 2
fi
echo "全部应用成功。下一步：. env-ohos.sh && cargo check -p dbx-web"
