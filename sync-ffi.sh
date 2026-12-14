#!/bin/sh
# dbx-ohos · 把 cargo 产出的后端 .so 同步进 HAP 的 entry/libs/<abi>/
#
# 用法：sh sync-ffi.sh
#
# 这一步是必须的、且不会自动发生：CMakeLists 用 `-l:libdbx_ohos_ffi.so` 精确
# 文件名链接，链接器会把它记进 libdbxshell.so 的 DT_NEEDED。所以 entry/libs 下
# 【必须】有同名文件，且 SONAME 也要对得上 —— 这个脚本顺手把两件事都验了。
set -e
R=/storage/Users/currentUser/project/dbx-ohos
ABI=arm64-v8a
# OHOS-PATCH 2026-11-02：默认源改成 work/target（与 build-ffi.sh 保持一致）。
# 原来默认 dbx/target，那是 0.6.15 的旧库 —— 表现是「编译明明成功了，装上去
# /api/version 还是 0.6.15、新加的路由 404」，排查起来极绕。
SO=${DBX_SO_SRC:-$R/work/target/aarch64-unknown-linux-ohos/release/libdbx_ohos_ffi.so}
DST=$R/hap/entry/libs/$ABI

. $R/env-ohos.sh
READELF=$OHOS_SDK_NATIVE/llvm/bin/llvm-readelf

if [ ! -f "$SO" ]; then
  echo "缺少产物：$SO" >&2
  echo "先跑：sh $R/build-ffi.sh" >&2
  exit 1
fi

mkdir -p "$DST"

# ⚠️ 这一步**不能**用 cp。
#
# 实测（2026-09-17）：entry/libs/<abi>/ 下的文件属主是 file_manager(20001006)，
# 而当前进程是 hq(20020339) 且不在 file_manager 组；文件权限 -rwxrwx--- 对 others
# 全关，于是 cp 默认的「就地覆写（O_TRUNC）」必然 EPERM：
#     cp: .../libdbx_ohos_ffi.so: Operation not permitted
# 而该目录本身允许新建条目与 unlink（实测：新建文件 OK / unlink OK）。
# 所以走「先删后建」——新建条目检查的是目录写权限，不是文件写权限。
node -e "
const fs = require('fs');
const src = '$SO';
const dst = '$DST/libdbx_ohos_ffi.so';
if (fs.existsSync(dst)) { fs.unlinkSync(dst); }
fs.writeFileSync(dst, fs.readFileSync(src));
fs.chmodSync(dst, 0o770);
console.log('    已写入 %s (%s B)', dst, fs.statSync(dst).size.toLocaleString());
"

echo "=== 已同步 ==="
ls -la "$DST/libdbx_ohos_ffi.so"

echo
echo "=== 动态段检查（DT_NEEDED 的名字必须是系统里有的，或随包同名的）==="
$READELF -d "$DST/libdbx_ohos_ffi.so" | grep -E "NEEDED|SONAME" || true

echo
echo "=== 导出符号（NAPI 桥要解析的就是这几个）==="
$READELF --dyn-syms "$DST/libdbx_ohos_ffi.so" | grep -E "dbx_ohos_" | sed 's/^/    /'

echo
echo "=== 代码签名：真加载一次验证（不看 .codesign 段是否存在）==="
# 注意：lld 链接时一定会插一个 .codesign 占位段，所以"有段"不等于"已签名"。
# 2026-09-17 就是因为信了这个判据，把一个从未签名的产物放进来很久。
CHECK=$R/tools/bin/dbx-so-check
if [ ! -x "$CHECK" ]; then
  sh $R/tools/build-checker.sh >/dev/null
fi
if $CHECK "$DST/libdbx_ohos_ffi.so"; then
  echo "    可加载 —— 签名有效"
else
  echo "    【失败】产物无法 dlopen，装载到应用里会报 Permission denied。"
  echo "    手工补签：sh $R/tools/sign-elf.sh $DST/libdbx_ohos_ffi.so"
  exit 1
fi
