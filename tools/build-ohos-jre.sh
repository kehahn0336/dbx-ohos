#!/bin/bash
# 准备鸿蒙上「嵌入式 JVM」所需的全部产物，输出到 .cache/ohos-jre/
#
#   bash tools/build-ohos-jre.sh
#
# 产物：
#   .cache/ohos-jre/jre/                 ← 整个 JRE 树（放进 HAP 的 libs/arm64-v8a/jre/）
#     ├── lib/server/libjvm.so           ← 布局是硬约束，见下方说明
#     ├── lib/modules
#     ├── lib/dbx-boot.jar               ← 替代 `java -jar` 的引导类
#     └── ...
#   .cache/ohos-jre/libdbx_jvm.so        ← NCP 入口（放进 libs/arm64-v8a/）
#
# 🔴 为什么布局不能拍平：
#    `-Djava.home=` 会被 HotSpot **忽略**（java.home 属于 VM 自管属性，见 libjvm.so 里的
#    字符串表），java.home 由 libjvm.so 的**实际路径**反推。所以磁盘上必须正好是
#    <jre>/lib/server/libjvm.so + <jre>/lib/modules，否则报
#    "Error occurred during initialization of VM / Failed setting boot class path."
#
# 依赖（都不入库）：
#   .cache/jre21-signed.hnp   已逐 ELF 签名的 JRE21 HNP（见 docs/OHOS-ENV-NOTES.md §21.6）
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

HNP="$ROOT/.cache/jre21-signed.hnp"
OUT="$ROOT/.cache/ohos-jre"
JRE="$OUT/jre"
CLT=/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0
SYSROOT="$CLT/sdk/default/openharmony/native/sysroot"
CC=/data/service/hnp/bin/aarch64-unknown-linux-ohos-clang
JDK=${OHOS_JRE_JDK:-$HOME/.harmonybrew/Cellar/openjdk@21/21.0.13.0.3}

[ -f "$HNP" ] || { echo "缺少 $HNP"; exit 1; }
[ -x "$JDK/bin/javac" ] || { echo "缺少 javac：$JDK/bin/javac"; exit 1; }

echo "== 1/4 展开 JRE 树 =="
python3 - "$HNP" "$JRE" <<'PY'
import os, shutil, sys, zipfile
hnp, out = sys.argv[1], sys.argv[2]
if os.path.exists(out):
    shutil.rmtree(out)
os.makedirs(out, exist_ok=True)
SKIP = {"bin/java", "lib/jexec", "lib/jspawnhelper"}   # 嵌入式不需要这三个入口
n = 0
with zipfile.ZipFile(hnp) as z:
    for i in z.infolist():
        if i.filename.endswith('/'):
            continue
        rel = i.filename[len("jre/"):] if i.filename.startswith("jre/") else i.filename
        if rel in SKIP or rel == "hnp.json":
            continue
        dst = os.path.join(out, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        with z.open(i) as s, open(dst, "wb") as d:
            shutil.copyfileobj(s, d)
        n += 1
# libz 的 SONAME 是 libz.so.1；额外放一份 libz.so，启动器会先 RTLD_GLOBAL 抢注
src = os.path.join(out, "lib", "libz.so.1")
if os.path.exists(src):
    shutil.copyfile(src, os.path.join(out, "lib", "libz.so"))
    n += 1
print(f"   {n} 个文件")
PY

echo "== 2/4 编译引导类 dbx-boot.jar =="
BOOT_SRC="$ROOT/tools/ohos-jvm/boot/Boot.java"
BOOT_TMP="$OUT/boot-classes"
rm -rf "$BOOT_TMP" && mkdir -p "$BOOT_TMP"
"$JDK/bin/javac" --release 21 -d "$BOOT_TMP" "$BOOT_SRC"
"$JDK/bin/jar" --create --file "$JRE/lib/dbx-boot.jar" \
  --main-class com.dbx.ohos.jvm.Boot -C "$BOOT_TMP" .
ls -l "$JRE/lib/dbx-boot.jar" | sed 's/^/   /'

echo "== 3/4 编译 NCP 启动器 libdbx_jvm.so =="
"$CC" --target=aarch64-linux-ohos --sysroot="$SYSROOT" \
  -shared -fPIC -O2 -Wall \
  -I"$JDK/include" \
  -o "$OUT/libdbx_jvm.so" "$ROOT/tools/ohos-jvm/launcher.c" \
  -lhilog_ndk.z
ls -l "$OUT/libdbx_jvm.so" | sed 's/^/   /'

echo "== 4/5 校验布局（硬约束）=="
python3 - "$JRE" <<'PY'
import os, sys
jre = sys.argv[1]
need = ["lib/server/libjvm.so", "lib/modules", "lib/dbx-boot.jar"]
bad = [p for p in need if not os.path.exists(os.path.join(jre, p))]
if bad:
    print("  ✗ 缺少:", bad); sys.exit(1)
so = [f for f in os.listdir(os.path.join(jre, "lib")) if f.endswith(".so")]
print(f"  ✓ lib/server/libjvm.so / lib/modules / dbx-boot.jar 均在")
print(f"  ✓ lib/ 下 .so: {len(so)} 个")
PY

# 模块覆盖校验：这一步存在的唯一目的，是让「JRE 少模块」不可能被带进生产。
# 2026-11-07 的达梦事故就是这么发生的：手写 9 模块，缺 14 个，只在运行时炸，
# 表现为「连不上 + 零 TCP + 卡满 30 秒」，被误查成网络/驱动问题。详见 docs/OHOS-ENV-NOTES.md §21.6.8。
echo "== 5/5 校验模块覆盖（缺一个就失败）=="
AGENT_JARS="${DBX_AGENT_JARS:-$ROOT/spike/offline-agents/jars}"
if [ -d "$AGENT_JARS" ]; then
  OHOS_JRE_JDK="$JDK" python3 "$ROOT/tools/check-jre-modules.py" \
      --jars "$AGENT_JARS" --jre "$JRE" --probe \
    || { echo; echo "  ✗ 模块覆盖不全，拒绝继续。修法见 docs/OHOS-ENV-NOTES.md §21.6.6"; exit 1; }
else
  echo "  ⚠ 找不到 agent jar 目录 $AGENT_JARS，跳过模块校验"
  echo "    （用 DBX_AGENT_JARS=<dir> 指定；不要习以为常地跳过这一步）"
fi

echo
echo "== 完成 =="
echo "   $JRE"
echo "   $OUT/libdbx_jvm.so"
echo "   下一步：bash tools/build-jre-hap.sh  （注入 libs 并签名）"
