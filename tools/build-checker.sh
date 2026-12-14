#!/bin/sh
# dbx-ohos · 编译并签名 ELF 校验器 dbx-so-check
#
# 用法：sh tools/build-checker.sh
#
# 产物：tools/bin/dbx-so-check —— 真去 dlopen 后端 .so 并调 ABI 版本函数。
# 这是判断「交付产物能不能装进应用里跑」的唯一可信手段：
# 有 .codesign 段 ≠ 已签名（lld 会插占位段），只有真加载才知道。
set -e
R=/storage/Users/currentUser/project/dbx-ohos
. $R/env-ohos.sh

LLVM=$OHOS_SDK_NATIVE/llvm/bin
OUT=$R/tools/bin
mkdir -p "$OUT"

$LLVM/aarch64-unknown-linux-ohos-clang --target=aarch64-linux-ohos \
  --sysroot=$OHOS_SDK_NATIVE/sysroot -D__MUSL__ -fPIC -O1 -Wall \
  -o "$OUT/dbx-so-check" $R/tools/verify-so.c -ldl

sh $R/tools/sign-elf.sh "$OUT/dbx-so-check"
ls -l "$OUT/dbx-so-check"
