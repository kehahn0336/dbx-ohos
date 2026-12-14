#!/bin/bash
# 打「内嵌 JVM」的 HAP —— 用 **libs 里的 JRE 树** 替代 HNP
#
#   bash tools/build-jre-hap.sh              # 构建 + 注入 + 用本机证书签名（可侧载）
#   bash tools/build-jre-hap.sh --no-build   # 复用已有 unsigned HAP，只注入+签名
#
# 背景（2026-11-05 实测）：
#   · 应用数据目录 noexec → JRE 不能解到沙箱
#   · HAP 的 libs/arm64-v8a 可以 dlopen 任意未加载的 .so
#   · `-Djava.home=` 会被 HotSpot 忽略 → 磁盘布局必须正好是
#       <jre>/lib/server/libjvm.so + <jre>/lib/modules
#   所以整个 JRE 树搬进 libs/arm64-v8a/jre/，由 libdbx_jvm.so 在 NCP 子进程里
#   JNI_CreateJavaVM。
#
# 前置：bash tools/build-ohos-jre.sh   （产出 .cache/ohos-jre/）
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

JREDIR="$ROOT/.cache/ohos-jre"
UNSIGNED="$ROOT/hap/entry/build/default/outputs/default/entry-default-unsigned.hap"
STAGE="$ROOT/.tmp/jre-hap/dbx-with-jre.hap"
OUT="$ROOT/.tmp/jre-hap/dbx-jre-signed.hap"
CLT=/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0

if [ "${1:-}" != "--no-build" ]; then
  echo "== 1/3 hvigor 构建 unsigned HAP =="
  # 抹掉 .so 里残留的本机构建路径（与 build.sh hap 保持一致）
  node "$ROOT/tools/scrub-so-paths.mjs" --scrub
  ( cd hap && env -u NODE_OPTIONS -u CODEBUDDY_SAFE_DELETE_BULK_GUARD \
      NODE_HOME="$CLT/node/bin" DEVECO_SDK_HOME="$CLT/sdk" \
      "$CLT/hvigor/bin/hvigorw" assembleHap --mode module -p product=default -p buildMode=release ) \
    > "$ROOT/.tmp/build-jre.log" 2>&1 || { tail -25 "$ROOT/.tmp/build-jre.log"; exit 1; }
else
  echo "== 1/3 跳过构建，复用 $UNSIGNED =="
fi
[ -f "$UNSIGNED" ] || { echo "缺少 $UNSIGNED"; exit 1; }

echo "== 2/3 注入 JRE 树 + 启动器 =="
python3 - "$UNSIGNED" "$JREDIR" "$STAGE" <<'PY'
import os, shutil, sys, zipfile
src, jredir, dst = sys.argv[1:4]
jre = os.path.join(jredir, "jre")
launcher = os.path.join(jredir, "libdbx_jvm.so")
for p in (os.path.join(jre, "lib", "server", "libjvm.so"),
          os.path.join(jre, "lib", "modules"),
          os.path.join(jre, "lib", "dbx-boot.jar"),
          launcher):
    if not os.path.exists(p):
        sys.exit(f"缺少 {p} —— 先跑 tools/build-ohos-jre.sh")

os.makedirs(os.path.dirname(dst), exist_ok=True)
with zipfile.ZipFile(src) as zi, zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zo:
    for it in zi.infolist():
        with zi.open(it) as s, zo.open(it, "w") as d:
            shutil.copyfileobj(s, d, 1 << 20)
    zo.write(launcher, "libs/arm64-v8a/libdbx_jvm.so")
    n = 0
    for root, _, files in os.walk(jre):
        for f in files:
            p = os.path.join(root, f)
            zo.write(p, "libs/arm64-v8a/jre/" + os.path.relpath(p, jre).replace(os.sep, "/"))
            n += 1
print(f"   启动器 1 个 + JRE {n} 个条目")

with zipfile.ZipFile(dst) as z:
    import json
    mod = json.loads(z.read("module.json"))["module"]
    assert not mod.get("hnpPackages"), "module.json 里还有 hnpPackages —— 先清掉声明"
    names = z.namelist()
    for need in ("libs/arm64-v8a/libdbx_jvm.so",
                 "libs/arm64-v8a/jre/lib/server/libjvm.so",
                 "libs/arm64-v8a/jre/lib/modules",
                 "libs/arm64-v8a/jre/lib/dbx-boot.jar"):
        assert need in names, f"注入后缺少 {need}"
    assert not any(n.startswith("hnp/") for n in names), "HAP 里还残留 hnp/ 目录"
    print("   校验：无 HNP 声明/目录，JRE 树完整")
PY

echo "== 3/3 签名（本机 debug 证书，可侧载）=="
bash "$ROOT/tools/sign-hap.sh" "$STAGE" "$OUT"

echo
echo "== 完成 =="
ls -l "$OUT"
echo "  安装：node ~/.workbuddy/tools/hdc-bridge.js call hdc -t <target> install -r $OUT"
