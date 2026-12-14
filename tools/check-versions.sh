#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 版本一致性检查
#
# 为什么需要它：2026-11-01 发现 HAP 里跑了很久的其实是「前端 0.6.61 + 后端 0.6.15」——
# 因为 build-ffi.sh 指向了 dbx/（0.6.15 旧快照）而不是 work/（0.6.61）。
# 这种错配不会报错，只会表现为各种莫名其妙的「API 404 / 参数对不上」。
#
# 检查四项，任一不一致就退出码非 0：
#   1. work/ 的 dbx-web 版本（后端编译源）
#   2. work/ 的 tauri.conf.json 版本（上游整体版本）
#   3. hap 里 WEB_VERSION（前端产物档位）
#   4. hap/entry/libs 里 .so 的 mtime 是否晚于 work 的源码 mtime（粗略判「编过没」）
#
# 用法：sh tools/check-versions.sh
# ---------------------------------------------------------------------------
set -u
R=$(cd "$(dirname "$0")/.." && pwd)
FAIL=0

say() { printf '  %-34s %s\n' "$1" "$2"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31m%-34s %s\033[0m\n' "$1" "$2"; }

echo "=== 1. 后端编译源版本（work/crates/dbx-web）==="
if [ -f "$R/work/crates/dbx-web/Cargo.toml" ]; then
  BE=$(grep -m1 '^version' "$R/work/crates/dbx-web/Cargo.toml" | sed 's/.*"\(.*\)".*/\1/')
  say "work/dbx-web" "$BE"
else
  bad "work/dbx-web" "缺失（work/ 没同步？）"
  BE=""
fi

echo "=== 2. 上游整体版本（work/src-tauri/tauri.conf.json）==="
if [ -f "$R/work/src-tauri/tauri.conf.json" ]; then
  UP=$(grep -m1 '"version"' "$R/work/src-tauri/tauri.conf.json" | sed 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/')
  say "tauri.conf version" "$UP"
  if [ -n "$BE" ] && [ "$UP" != "$BE" ]; then
    bad "版本不一致" "tauri.conf=$UP ≠ dbx-web=$BE"
  fi
else
  bad "tauri.conf.json" "缺失"
fi

echo "=== 3. 前端产物档位（hap/.../backend.ets）==="
WV=$(grep -o "WEB_VERSION = 'v[0-9]*-self'" "$R/hap/entry/src/main/ets/common/backend.ets" 2>/dev/null | head -1 | sed "s/.*'\(v[0-9]*\)-self'/\1/")
if [ -n "$WV" ]; then say "WEB_VERSION" "$WV（与上游版本号无强绑定，但要跟 webui.zip 同步）"; else bad "WEB_VERSION" "读不到"; fi

echo "=== 4. 后端 .so 是否比源码新 ==="
SO="$R/hap/entry/libs/arm64-v8a/libdbx_ohos_ffi.so"
if [ -f "$SO" ]; then
  SO_T=$(stat -c %Y "$SO" 2>/dev/null || echo 0)
  SRC_T=$(find "$R/work/crates/dbx-web/src" -name '*.rs' -newer "$SO" 2>/dev/null | head -1)
  if [ -n "$SRC_T" ]; then
    bad ".so 落后于源码" "改了 Rust 没重编（build-ffi.sh）"
  else
    say ".so 是否最新" "是"
  fi
else
  bad "libdbx_ohos_ffi.so" "不在 hap/entry/libs/arm64-v8a/"
fi

echo "=== 5. 废弃树检查 ==="
if [ -d "$R/dbx" ]; then
  DBXV=$(grep -m1 '^version' "$R/dbx/crates/dbx-web/Cargo.toml" 2>/dev/null | sed 's/.*"\(.*\)".*/\1/')
  printf '  \033[33m注意\033[0m  dbx/ 仍存在（version=%s），它已废弃，build-ffi.sh 不应指向它\n' "${DBXV:-?}"
  grep -q 'manifest-path \$R/dbx/Cargo.toml' "$R/build-ffi.sh" 2>/dev/null \
    && bad "build-ffi.sh" "又指回 dbx/ 了！" \
    || say "build-ffi.sh 指向" "work/ ✓"
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "✓ 版本一致，可以打 HAP"
  exit 0
else
  echo "✗ 有 $FAIL 项不一致 —— 先修完再打包，否则装上去就是错配"
  exit 1
fi
