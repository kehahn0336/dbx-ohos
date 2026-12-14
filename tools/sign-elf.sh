#!/bin/sh
# dbx-ohos · 给一个 ELF 打鸿蒙代码签名（幂等）
#
# 用法：sh tools/sign-elf.sh <elf路径>
#
# 为什么必须「先剥再签」：
#   SDK 的 lld 在链接时【一定会】插一个 .codesign 占位段。不先剥掉，
#   binary-sign-tool 会报 ".codesign section already exists" 直接失败。
#
# 为什么必须补 chmod：
#   签名产物权限是 0660，没有执行位。dlopen 不需要，但 exec 需要。
set -e
. /storage/Users/currentUser/project/dbx-ohos/env-ohos.sh

LLVM=$OHOS_SDK_NATIVE/llvm/bin
f=$1

[ -n "$f" ] || { echo "用法：sh tools/sign-elf.sh <elf路径>" >&2; exit 2; }
[ -f "$f" ] || { echo "文件不存在：$f" >&2; exit 2; }

$LLVM/llvm-objcopy --remove-section=.codesign "$f" "$f.plain"
binary-sign-tool sign -inFile "$f.plain" -outFile "$f.signed" -selfSign "1" >/dev/null
cp "$f.signed" "$f"
chmod 0770 "$f"
rm -f "$f.plain" "$f.signed"
echo "已签名：$f"
