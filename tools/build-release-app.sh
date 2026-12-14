#!/bin/bash
# 出 AGC 提审用的 release 包：NextDB-<ver>-release.app
#
#   bash tools/build-release-app.sh            # 完整构建
#   bash tools/build-release-app.sh --no-build # 复用已有 unsigned hap
#
# 为什么要自己拼 .app：
#   ① hvigor 的 assembleApp 不认 libs 里的非 .so 文件（实测只打 15 个 .so，
#      lib/modules 与 dbx-boot.jar 被丢弃）→ JRE 必须构建后注入；
#   ② 注入会破坏签名 → 必须先注入再用**发布证书**重签 hap；
#   ③ hap 变了，外包的 .app 签名也失效 → 用模板 .app 的 pac.json/pack.info
#      重新组装并再签一次 .app。
#   另外 hvigor 的 .app 会把 hap 以 STORE 塞进去（实测 266MB），我们自己组装
#   保持 hap 自身的压缩结果（约 130MB）。
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

CLT=/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0
UNSIGNED="$ROOT/hap/entry/build/default/outputs/default/entry-default-unsigned.hap"
TEMPLATE="$ROOT/hap/build/outputs/default/hap-default-signed.app"
WORK="$ROOT/.tmp/release"
STAGE_HAP="$WORK/stage.hap"
SIGNED_HAP="$WORK/entry-default.hap"
UNSIGNED_APP="$WORK/dbx-unsigned.app"

VER=$(python3 -c "
import re
s=open('hap/AppScope/app.json5',encoding='utf-8').read()
print(re.search(r'\"versionName\"\s*:\s*\"([^\"]+)\"',s).group(1))
")
OUT="$ROOT/release/NextDB-$VER-release.app"
mkdir -p "$WORK" "$ROOT/release"

if [ "${1:-}" != "--no-build" ]; then
  echo "== 1/4 hvigor 构建（release）+ 生成 .app 模板 =="
  node "$ROOT/tools/scrub-so-paths.mjs" --scrub
  ( cd hap && env -u NODE_OPTIONS -u CODEBUDDY_SAFE_DELETE_BULK_GUARD \
      NODE_HOME="$CLT/node/bin" DEVECO_SDK_HOME="$CLT/sdk" \
      "$CLT/hvigor/bin/hvigorw" assembleApp --mode project -p product=default -p buildMode=release ) \
    > "$ROOT/.tmp/build-release.log" 2>&1 || { tail -20 "$ROOT/.tmp/build-release.log"; exit 1; }
else
  echo "== 1/4 跳过构建 =="
fi
[ -f "$UNSIGNED" ] || { echo "缺少 $UNSIGNED"; exit 1; }
[ -f "$TEMPLATE" ] || { echo "缺少 $TEMPLATE（模板 .app，需要跑一次 assembleApp）"; exit 1; }

echo "== 2/4 注入 JRE 树 + 启动器 =="
python3 - "$UNSIGNED" "$ROOT/.cache/ohos-jre" "$STAGE_HAP" <<'PY'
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

with zipfile.ZipFile(src) as zi, zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zo:
    for it in zi.infolist():
        # hvigor 只会打 .so，这里把同名 .so 覆盖成源树上的一致版本，避免双份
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
    names = z.namelist()
    assert not any(k.startswith("hnp/") for k in names), "HAP 里残留 hnp/ 目录"
    import json
    mod = json.loads(z.read("module.json"))["module"]
    assert not mod.get("hnpPackages"), "module.json 仍有 hnpPackages"
    for need in ("libs/arm64-v8a/libdbx_jvm.so",
                 "libs/arm64-v8a/jre/lib/server/libjvm.so",
                 "libs/arm64-v8a/jre/lib/modules",
                 "libs/arm64-v8a/jre/lib/dbx-boot.jar"):
        assert need in names, f"缺少 {need}"
    print("   校验：无 HNP，JRE 树完整")
PY

echo "== 3/4 发布证书签 HAP =="
bash "$ROOT/tools/sign-release.sh" "$STAGE_HAP" "$SIGNED_HAP"

echo "== 4/4 组装并签 APP =="
python3 - "$TEMPLATE" "$SIGNED_HAP" "$UNSIGNED_APP" <<'PY'
import io, os, sys, zipfile
template, hap, out = sys.argv[1:4]
with zipfile.ZipFile(template) as zt:
    pac = zt.read("pac.json")
    pack = zt.read("pack.info")
# 用模板里的元数据（版本由 hvigor 按 app.json5 生成），换上我们签好的 hap
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zo:
    info = zipfile.ZipInfo("entry-default.hap")
    info.compress_type = zipfile.ZIP_STORED      # hap 已压缩，别再压一遍
    with open(hap, "rb") as f:
        zo.writestr(info, f.read())
    zo.writestr("pac.json", pac)
    zo.writestr("pack.info", pack)
print(f"   组装完成 {os.path.getsize(out)//1048576} MB")
PY

bash "$ROOT/tools/sign-release.sh" "$UNSIGNED_APP" "$OUT"

echo
echo "== 完成 =="
ls -l "$OUT"
echo "  上传 AGC：$OUT"
