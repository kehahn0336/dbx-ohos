#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 把一个 Rust agent 编成 OHOS native child process 用的 cdylib
#
#   sh tools/build_agent_rust.sh duckdb dbx_duckdb_driver libdbx_agent_duckdb.so
#        (crate 目录名) (cargo 产出的 .so 名，见 [lib].name) (落进 libs/ 的文件名)
#
# 与 Go 那套（build_agent_cshared.sh）的区别：
#   * 不需要 Go 运行时的两处 musl 补丁 —— Rust cdylib 没有自带运行时，
#     不存在 initial-exec TLS 与 _rt0_*_lib argc/argv 的问题；
#   * 需要的是 crate 侧两件小事：`[lib] crate-type = ["cdylib"]` +
#     一个 `#[no_mangle] extern "C" fn Main(NativeChildProcessArgs)`（见各 agent 的
#     src/ohos_ncp.rs 与 src/lib.rs，均以 `#[cfg(target_env = "ohos")]` 隔离）；
#   * 产物由本项目的 ohos-link-wrapper 链接（与后端同一套 env），它会顺手签名 ——
#     HAP 打包时 hvigor 会 strip 掉，不影响。
#
# 注意：crate 自带的 [profile.release] 是 lto=true + codegen-units=1（为发布体积
# 调的），首次构建（尤其 duckdb 要编 DuckDB C++ amalgamation）会比较久。
# ---------------------------------------------------------------------------
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/env-ohos.sh" >/dev/null 2>&1 || true

CRATE_DIR_NAME="${1:?用法: build_agent_rust.sh <crate目录名> <lib名> <libs内文件名>}"
LIB_STEM="${2:?缺少 cargo 产出的 .so 名（[lib].name）}"
OUT_NAME="${3:?缺少落进 libs/ 的文件名}"

SRC="${DBX_AGENT_SRC_ROOT:-$ROOT/dbx/agents/drivers}/$CRATE_DIR_NAME"
OUT="$ROOT/hap/entry/libs/arm64-v8a/$OUT_NAME"
TARGET=aarch64-unknown-linux-ohos

[ -f "$SRC/Cargo.toml" ] || { echo "找不到 crate：$SRC" >&2; exit 1; }

READELF="${OHOS_SDK_NATIVE:-/storage/Users/currentUser/deveco_tools/sdk/default/openharmony/native}/llvm/bin/llvm-readelf"

echo "编译 $CRATE_DIR_NAME（$TARGET, release, --lib）…"
(
  cd "$SRC"
  cargo build --release --target "$TARGET" --lib
)

BUILT="$SRC/target/$TARGET/release/lib$LIB_STEM.so"
[ -f "$BUILT" ] || { echo "没找到产物：$BUILT" >&2; exit 1; }

# 落到 libs/：那里的文件属主是 file_manager，就地覆盖会 EPERM → 先 unlink 再新建
node -e "
const fs=require('fs');
const dst='$OUT';
if (fs.existsSync(dst)) fs.unlinkSync(dst);
fs.writeFileSync(dst, fs.readFileSync('$BUILT'));
fs.chmodSync(dst, 0o770);
"

# ── 自检 ────────────────────────────────────────────────────────────────────
fail=0
if "$READELF" --dyn-syms "$OUT" 2>/dev/null | grep -q ' Main$'; then
  echo "✓ 导出 Main"
else
  echo "✗ 没有导出 Main —— appspawn 找不到入口（检查 [lib] crate-type 与 cfg(target_env=\"ohos\")）" >&2
  fail=1
fi
if [ -n "$("$READELF" -r "$OUT" 2>/dev/null | grep -i 'TLS_TPREL\|TLSDESC' || true)" ]; then
  echo "! 注意：产物里有 TLS 重定位（Rust 一般不会走到这里，除非依赖了 native-tls 之类）"
else
  echo "✓ 无 TLS 重定位"
fi
echo "DT_NEEDED：" "$("$READELF" -d "$OUT" 2>/dev/null | grep NEEDED | sed 's/.*\[//;s/\].*//' | tr '\n' ' ')"
[ "$fail" = 0 ] || exit 1

echo "built: $OUT"
ls -l "$OUT"
