#!/bin/sh
# dbx-ohos · 构建鸿蒙后端 cdylib
#
# 产物：dbx/target/aarch64-unknown-linux-ohos/release/libdbx_ohos_ffi.so
#
# 用法：sh build-ffi.sh
#
# 耗时提示：release profile 是 lto=true + codegen-units=1，全量构建约 20 分钟，
# 只改 dbx_ohos_ffi 时增量重链较快。改了 linker / rustflags / C 依赖参数
# 会让 cargo 作废全部指纹，退回全量。
#
# 【签名】鸿蒙要求 ELF 带代码签名才能 dlopen。签名由 linker
#   $HMCUT_RUST/ohos-link-wrapper 在每次链接后自动完成。
#   但这个链条有两个已知的断点，所以脚本末尾【必须】真验一次：
#     - linker 被更高优先级的 cargo 配置顶掉（见 env-ohos.sh 第 4 节）
#     - lld 插的 .codesign 占位段会让人误以为已签名
#   判据只有「真 dlopen 一次」（tools/verify-so.c），不看段表。
set -e
R=/storage/Users/currentUser/project/dbx-ohos
. $R/env-ohos.sh

# OHOS-PATCH 2026-11-01：编译源改成 work/（sync-upstream 的目标树）。
# 原来指向 dbx/，那棵树停在 0.6.15、且没有任何 OHOS-PATCH 标记，
# 于是「前端 0.6.61 + 后端 0.6.15」跑了好几天，work/ 里的改动全没被编译。
SO=$R/work/target/aarch64-unknown-linux-ohos/release/libdbx_ohos_ffi.so

cargo build --release -p dbx-ohos-ffi \
  --target aarch64-unknown-linux-ohos \
  --manifest-path $R/work/Cargo.toml

echo
echo "=== 验签（真加载，不看段表）==="
sh $R/tools/build-checker.sh >/dev/null
if ! $R/tools/bin/dbx-so-check "$SO"; then
  echo "!! 链接产物没有有效签名，说明 linker 没走 ohos-link-wrapper。"
  echo "   就地补签以恢复可用性，但请回头查 env-ohos.sh 第 4 节。"
  sh $R/tools/sign-elf.sh "$SO"
  $R/tools/bin/dbx-so-check "$SO"
fi

echo
echo "=== 产物 ==="
ls -l "$SO"
