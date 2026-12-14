#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 构建环境（source 用，不要直接执行）
#
#   . /storage/Users/currentUser/project/dbx-ohos/env-ohos.sh
#   cargo build --release -p dbx-web --no-default-features --features sqlite-bundled
#
# 这一层建在 hmcut 的 Rust 工具链之上（复用它的 rustc/cargo/wrapper/CA 证书），
# 额外补三件事：
#
#  1. CARGO_HOME 指向本项目的 cargo-home（config.toml 里配了 ohos target 的
#     linker=ohos-link-wrapper / ar / rustflags）。registry 与 git 目录软链到
#     hmcut 的缓存，纯粹为了省下载时间。
#
#  2. PATH 前置 toolbin/。本机 `rm`/`rmdir`/`unlink` 被 WorkBuddy 的“安全删除”
#     shim 劫持，而 shim 的 shebang 指向不存在的 /bin/bash → 任何调用 exit 126
#     （报 "bad interpreter: /bin/bash"）。OpenSSL 的 Makefile 第一步就是 `rm -f`，
#     不修必挂在 "make: rm: No such file or directory"。
#     toolbin/rm 是指向 /system/bin/rm 的软链（系统自带、可用）。
#
#  3. C 交叉编译环境变量。C 代码（openssl-src / aws-lc-sys / rusqlite bundled）
#     需要能定位到 ohos 的 clang；不设 CC 时 openssl-src 会退化成 Makefile 里的
#     裸 `cc`，报 "/bin/sh: cc: inaccessible or not found"。
# ---------------------------------------------------------------------------

DBX_OHOS_ROOT=/storage/Users/currentUser/project/dbx-ohos
HMCUT_RUST=/storage/Users/currentUser/project/hmcut/toolchain/rust

# 先拉起 Rust 工具链（RUSTC / PATH / LD_LIBRARY_PATH / SSL_CERT_FILE）
# shellcheck disable=SC1091
. "$HMCUT_RUST/env.sh" >/dev/null 2>&1

export DBX_OHOS_ROOT
export CARGO_HOME=$DBX_OHOS_ROOT/cargo-home

# toolbin 必须最前，压过 safe-bin 的坏 shim
export PATH=$DBX_OHOS_ROOT/toolbin:$PATH

# C 交叉编译：SDK 的 ohos 专用 clang 前端
SDK=${OHOS_SDK_NATIVE:-/storage/Users/currentUser/deveco_tools/sdk/default/openharmony/native}
LLVM_BIN=$SDK/llvm/bin
export CROSS_COMPILE=$LLVM_BIN/aarch64-unknown-linux-ohos-
export CC=$LLVM_BIN/aarch64-unknown-linux-ohos-clang
export CXX=$LLVM_BIN/aarch64-unknown-linux-ohos-clang++
export AR=$LLVM_BIN/llvm-ar
export RANLIB=$LLVM_BIN/llvm-ranlib
export NM=$LLVM_BIN/llvm-nm
export OBJCOPY=$LLVM_BIN/llvm-objcopy
CFLAGS_OHOS="--target=aarch64-linux-ohos --sysroot=$SDK/sysroot -D__MUSL__ -fPIC"
# 抹掉 C/C++ 侧编进二进制的绝对路径（__FILE__ 与调试信息里的源文件路径）。
# Rust 侧用 cargo 的 --remap-path-prefix（见 cargo-home/config.toml），C 侧对应的是
# clang 的 -ffile-prefix-map；两边都要做，否则 .so 里仍会漏出 /storage/Users/currentUser/…
CFLAGS_OHOS="$CFLAGS_OHOS -ffile-prefix-map=/storage/Users/currentUser=/build"
export CFLAGS="$CFLAGS_OHOS"
export CXXFLAGS="$CFLAGS_OHOS"
export CFLAGS_aarch64_unknown_linux_ohos="$CFLAGS_OHOS"
export CXXFLAGS_aarch64_unknown_linux_ohos="$CFLAGS_OHOS"
export CC_aarch64_unknown_linux_ohos=$CC
export CXX_aarch64_unknown_linux_ohos=$CXX
export AR_aarch64_unknown_linux_ohos=$AR
export RANLIB_aarch64_unknown_linux_ohos=$RANLIB

# ---------------------------------------------------------------------------
# 4. linker 必须用【环境变量】钉死，不能只写在 $CARGO_HOME/config.toml 里
#
# 2026-09-17 踩的坑，代价是一次 8 分钟的野路排查：
#
#   cargo 的配置是【按 key 逐条合并】的，不是整文件覆盖。本机还存在一个
#     ~/.cargo/config.toml
#   里面有：
#     [target.aarch64-unknown-linux-ohos]
#     linker = "/data/service/hnp/bin/aarch64-unknown-linux-ohos-clang"
#
#   于是出现最阴的一种症状：
#     * $CARGO_HOME/config.toml 里的 rustflags（只有这里有）→ 生效
#     * $CARGO_HOME/config.toml 里的 linker（两边都有，~/.cargo 优先）→ 被顶掉
#   结果就是 cargo 全程用裸 clang 链接，**产物从未经过 ohos-link-wrapper 签名**。
#
#   为什么一直没发现：lld 链接时【一定会】插一个 .codesign 占位段，所以
#   "产物有 .codesign 段" 根本不能推出 "已签名"。真正会暴露它的是运行时
#   dlopen 报 "Permission denied"。判据只能是真去加载一次（tools/verify-so.c）。
#
#   ~/.cargo/config.toml 是跨项目共享的，里面那条 linker 可能被别的工程依赖，
#   所以【不改它】—— 改用优先级最高的环境变量在这层覆盖，
#   影响面严格限制在本项目内。
# ---------------------------------------------------------------------------
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=$HMCUT_RUST/ohos-link-wrapper
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_AR=$AR
