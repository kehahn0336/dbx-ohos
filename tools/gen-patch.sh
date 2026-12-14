#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 把 work/ 里的改动回写成补丁
#
# 典型工作流：
#   1. sh tools/sync-upstream.sh v0.6.70     → work/ 已经是「上游 + 全部补丁」
#   2. 在 work/ 里手工改（比如上游挪了 serve() 的位置）
#   3. sh tools/gen-patch.sh 0001-web-lib-target \
#        crates/dbx-web/Cargo.toml crates/dbx-web/src/lib.rs crates/dbx-web/src/main.rs
#      → 用**指定路径**的 diff 覆盖 patches/0001-web-lib-target.patch
#   4. git -C work checkout -- . && sh tools/sync-upstream.sh v0.6.70   → 验证能干净重放
#
# 为什么要传路径：work/ 里是所有补丁叠加后的状态，不传路径就分不清哪段属于哪条。
#
# 注意：Cargo.lock 不进补丁。它每次加 crate 都会变，塞进补丁只会让 apply 天天冲突；
#      构建时让 cargo 自己生成即可（别加 --locked）。
# ---------------------------------------------------------------------------
set -e

R=$(cd "$(dirname "$0")/.." && pwd)
WORK=$R/work
PATCHES=$R/patches
GIT="git -c safe.directory=*"

MODE=plain
if [ "${1:-}" = "--hunks" ]; then
  MODE=hunks
  shift
fi

NAME=${1:-}
shift 2>/dev/null || true
[ -n "$NAME" ] || { echo "用法：sh tools/gen-patch.sh [--hunks] <补丁名> <路径...>"; exit 1; }
[ $# -gt 0 ] || { echo "至少给一个路径（否则分不清哪段改动属于这条补丁）"; exit 1; }

OUT=$PATCHES/$NAME.patch

# -N：把新文件登记成 intent-to-add，否则 git diff 看不到未跟踪文件
$GIT -C "$WORK" add -N -- "$@" >/dev/null 2>&1 || true

if [ $MODE = hunks ]; then
  # 按 hunk 切：多条补丁改同一个文件时（main.rs 同时被 0001 和 0007 碰），
  # 只能靠 ohos_policy 标记归属。标记缺失的 hunk 会被丢掉并在这里报出来。
  ID=${NAME%%-*}
  if $GIT -C "$WORK" diff --binary HEAD -- "$@" | python3 "$R/tools/split-hunks.py" /dev/stdin "$ID" > "$OUT.tmp"; then
    :
  else
    echo "提示：这些路径里没有 OHOS-PATCH($ID) 标记的 hunk；检查标记是否漏加。"
  fi
  $GIT -C "$WORK" reset -q -- "$@" 2>/dev/null || true
  if [ -s "$OUT.tmp" ]; then
    python3 - "$OUT.tmp" "$OUT" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
body = open(src, encoding='utf-8', errors='surrogateescape').read()
if not body.endswith('\n'):
    body += '\n'
open(dst, 'w', encoding='utf-8', errors='surrogateescape').write(body)
PY
    rm -f "$OUT.tmp"
    LINES=$(wc -l < "$OUT" | tr -d ' ')
    echo "已写入 $OUT（$LINES 行，按 hunk 切分）"
    echo "  · 验证：git -C work checkout -- . && sh tools/sync-upstream.sh <tag>"
    exit 0
  fi
  echo "这些路径没有改动属于 OHOS-PATCH($ID)，补丁未更新。"
  exit 1
fi

if $GIT -C "$WORK" diff --binary HEAD -- "$@" > "$OUT.tmp"; then
  if [ -s "$OUT.tmp" ]; then
    mv "$OUT.tmp" "$OUT"
    # 撤掉 add -N 留下的 intent-to-add：不清掉的话，下次 `git checkout -- .` 不会删新文件，
    # 重放补丁时会撞 "does not match index"。工作区内容不受影响。
    $GIT -C "$WORK" reset -q -- "$@" 2>/dev/null || true
    LINES=$(wc -l < "$OUT" | tr -d ' ')
    echo "已写入 $OUT（$LINES 行）"
    echo "  · 记得在改动点加 // OHOS-PATCH(${NAME%%-*}) 标记，再跑 tools/check-seams.sh"
    echo "  · 验证：git -C work checkout -- . && sh tools/sync-upstream.sh <tag>"
  else
    rm -f "$OUT.tmp"
    echo "这些路径没有改动，补丁未更新：$*"
    exit 1
  fi
else
  rm -f "$OUT.tmp"
  echo "生成失败"
  exit 1
fi
