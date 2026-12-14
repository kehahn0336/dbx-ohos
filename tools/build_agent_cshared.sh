#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 把一个原生 agent 编成 OHOS native child process 用的 c-shared .so
#
#   sh tools/build_agent_cshared.sh [oracle-go] [libdbx_agent_oracle.so]
#
# 为什么是这个形态：鸿蒙 6 的 BinSec 不允许应用沙箱 execve 一个"下载来的、不含
# 应用身份的 ELF"（驱动管理器下载的 agent 一律 Permission denied）。平台正路是
# native child process —— appspawn 起同身份子进程、dlopen HAP libs/ 里的 .so、
# 调用导出的 Main(NativeChildProcess_Args)。所以 agent 必须以 .so 形态随 HAP 安装。
#
# 产物直接落到 hap/entry/libs/arm64-v8a/，打包 HAP 时会一并带走。
#
# 三个必备条件（缺一不可）：
#   1. agent 侧带 `ohos_ncp` build tag（入口 Main + fd→0/1 复用 stdio 协议）；
#   2. Go 运行时补丁 overlay（tools/go_ohos_overlay.py）—— musl 上 dlopen 的 Go
#      库会撞 initial-exec TLS 与 argc/argv 两堵墙，不打补丁连 dlopen 都过不去；
#   3. TMPDIR 必须是沙箱 cache 目录（见下方注释）。
# ---------------------------------------------------------------------------
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
. "$ROOT/env-ohos.sh" >/dev/null 2>&1 || true
[ -n "${OHOS_SDK_NATIVE:-}" ] || {
  # env-ohos.sh 里没定义时兜底
  OHOS_SDK_NATIVE=/storage/Users/currentUser/deveco_tools/sdk/default/openharmony/native
  export OHOS_SDK_NATIVE
}

CC="$OHOS_SDK_NATIVE/llvm/bin/aarch64-unknown-linux-ohos-clang"
SYSROOT="$OHOS_SDK_NATIVE/sysroot"
READELF="$OHOS_SDK_NATIVE/llvm/bin/llvm-readelf"

PKG="${1:-oracle-go}"
OUT_NAME="${2:-libdbx_agent_oracle.so}"
# 源码根可覆盖：默认编旧树 dbx/（线上 1.2.3 的构建源），
# 迁移期验证新锚点时传 DBX_AGENT_SRC_ROOT=$PWD/work/agents/drivers。
AGENT_SRC_ROOT="${DBX_AGENT_SRC_ROOT:-$ROOT/dbx/agents/drivers}"
SRC="$AGENT_SRC_ROOT/$PKG"
OUT="$ROOT/hap/entry/libs/arm64-v8a/$OUT_NAME"

[ -x "$CC" ] || { echo "找不到可执行的 OHOS clang: $CC" >&2; exit 1; }
[ -d "$SRC" ] || { echo "找不到 agent 源码目录: $SRC" >&2; exit 1; }

# ── Go 工具链 ────────────────────────────────────────────────────────────────
# 本机 Go 是自装的 linux/arm64 发行版（鸿蒙上外来 ELF 必须自签名才能 exec，
# 装法见 docs/OHOS-NCP-NOTES.md）。GOROOT 已设就用现成的。
export GOROOT="${GOROOT:-/storage/Users/currentUser/tools/go1.27.1/go}"
export PATH="$GOROOT/bin:$PATH"

export GOOS=linux
export GOARCH=arm64
export CGO_ENABLED=1
export CC
export CGO_CFLAGS="--sysroot=$SYSROOT -I$SYSROOT/usr/include"
export CGO_LDFLAGS="--sysroot=$SYSROOT -L$SYSROOT/usr/lib/aarch64-linux-ohos"
export GOFLAGS="${GOFLAGS:-} -mod=mod"

# TMPDIR 必须是沙箱 cache 目录：
#   - /tmp 在本机只读 → cgo 写 /tmp/cgo-gcc-input-* 直接失败；
#   - 指到工作区 /storage/... 反而会让链接器 mmap 输出文件失败（EACCES）。
export TMPDIR="${DBX_GO_TMPDIR:-/data/storage/el2/base/cache}"
mkdir -p "$TMPDIR" 2>/dev/null || true

# ── Go 运行时补丁（musl 上 dlopen 必需）────────────────────────────────────────
OVERLAY_DIR="${DBX_GO_OVERLAY_DIR:-$ROOT/.tmp/go-ohos-overlay}"
python3 "$ROOT/tools/go_ohos_overlay.py" --out "$OVERLAY_DIR" --goroot "$GOROOT" >/dev/null
OVERLAY="$OVERLAY_DIR/overlay.json"
[ -f "$OVERLAY" ] || { echo "overlay 生成失败: $OVERLAY" >&2; exit 1; }

# ── 编译 ────────────────────────────────────────────────────────────────────
(
  cd "$SRC"
  # -buildvcs=false：本仓库的 git 走 git-dbx.sh 包装（GIT_CONFIG_GLOBAL 指向工程内
  # gitconfig），go 的 VCS 探针直接调裸 git 会 exit 128；agent .so 也不需要 VCS 戳。
  go build -buildmode=c-shared -tags ohos_ncp -overlay="$OVERLAY" -trimpath -buildvcs=false -o "$OUT" .
)
# c-shared 会在 .so 旁边生成同名 .h（cgo 导出头）；HAP 只需要 .so，清掉免得污染 libs/
rm -f "${OUT%.so}.h" 2>/dev/null || true

# ── 自检（三条，缺一条到设备上才炸）────────────────────────────────────────────
fail=0
if [ -n "$("$READELF" -r "$OUT" 2>/dev/null | grep -i 'TLS_TPREL\|TLS_TPOFF' || true)" ]; then
  echo "✗ 产物里仍有 initial-exec TLS 重定位 —— overlay 没生效，dlopen 会失败" >&2
  fail=1
else
  echo "✓ 无 IE TLS 重定位"
fi
if "$READELF" --dyn-syms "$OUT" 2>/dev/null | grep -q ' Main$'; then
  echo "✓ 导出 Main"
else
  echo "✗ 没有导出 Main —— appspawn 找不到入口" >&2
  fail=1
fi
if "$READELF" -d "$OUT" 2>/dev/null | grep -q 'NEEDED.*libc\.so'; then
  echo "✓ NEEDED 只有 musl libc 一族"
else
  echo "! 注意：DT_NEEDED 里没有 libc.so，确认一下链接形态"
fi
[ "$fail" = 0 ] || exit 1

echo "built: $OUT"
ls -l "$OUT"
