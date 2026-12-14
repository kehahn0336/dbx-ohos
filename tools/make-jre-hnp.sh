#!/bin/sh
# 把 jlink 裁出来的 JRE 打成「能装上、能被应用 exec」的 HNP。
#
#   sh tools/make-jre-hnp.sh [版本号]
#   # 默认版本 21.0.13.<时分>，输出 .cache/jre21-signed.hnp
#
# 输入：.cache/jre-min.zip（jlink 裁出来的 headless JRE 21；**不入库**）
#       ⚠️ 这份 zip 以前放在 rawfile/ 里随包分发，2026-11-02 移除——运行时改用 HNP 后
#          包里不需要它了（否则同一个 JRE 会在包里躺三份）。
#
# 这个脚本固化了 2026-11-02 真机实测的六条硬约束，少一条都装不上/跑不起来：
#
#   ① **HNP 内必须套一层目录**（这里用 `jre/`）。安装器会去掉包内路径的第一段再解包，
#      所以 `jre/bin/java` 装完才是 `<…>/jre21_<ver>/bin/java`。不套层就变成
#      `<…>/java`，JAVA_HOME/bin/java 找不到，JVM 也推不出 java.home。
#   ② **必须补显式目录条目**（含 `jre/lib/security/`、`jre/lib/server/`）。
#      只打文件的话，安装器解到嵌套目录时失败：
#        hnp_zip.c … unzip open file: …/security/blocked.certs unsuccess
#   ③ **每个 ELF 都要用 binary-sign-tool 签**（用本应用证书 + profile + module.json），
#      否则安装器报 `CODE_SIGN: Libs signature not found: signMap_ size:0`。
#   ④ **必须带上 `libz.so.1`**。brew 的 openjdk 21 的 bin/java、libjli.so、libzip.so
#      都 NEEDED 它，而 HarmonyOS 只有 libzstd.z.so、没有 libz.so.1，缺了报
#        Error relocating libjli.so: inflateInit2_: symbol not found
#      找得到它靠的是应用侧设 `LD_LIBRARY_PATH=<jre>/lib:<jre>/lib/server`（OHOS-PATCH 0018），
#      **不要用 patchelf 改 rpath** —— 改完的 ELF 再走 binary-sign-tool 会
#      `WriteSecDataToFile error`，签不上。
#   ⑤ **必须带上 `conf/`**（`conf/logging.properties` 等）。jlink 出来的 JDK 9+ 结构，
#      缺了会在 `java.util.logging.LogManager.<clinit>` 里炸。
#   ⑥ **改动后必须提 version**。安装器按 `name+version` 去重，同版本直接跳过、
#      根本不重新解包（改了 hnp 却看不到变化，就是踩这个）。
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

VERSION=${1:-21.0.13.$(date +%m%d%H%M)}
# JRE 源：**不入库**（23MB）。原先是 rawfile/jre-min.zip 随包走，2026-11-02 移除
# （同一个 JRE 在包里躺了三份）。现在只留在 .cache，作为打 HNP 的输入。
# 重建方法（换机器时）见 docs/OHOS-ENV-NOTES.md §21.6.6。
ZIP=.cache/jre-min.zip
WORK=.tmp/jre-hnp-build
OUT=.cache/jre21-signed.hnp
MOD=hap/entry/build/default/outputs/default/entry-default-unsigned.hap
# module.json 只要一份就够（binary-sign-tool 要它来定 owner id）。
# unsigned HAP 会被 --sign-only 删掉，所以退而从已合成的 stage 里取。
MODSRC=$MOD
[ -f "$MODSRC" ] || MODSRC=.tmp/sign/dbx-with-hnp.hap
CLT_LIB=/data/service/hnp/ohos-sdk.org/ohos-sdk_26.0.0.18/ohos/toolchains/lib
LIBZ=/storage/Users/currentUser/.harmonybrew/lib/libz.so.1
CERT_DIR="$HOME/.ohos/config"

[ -f "$ZIP" ] || { echo "缺少 $ZIP（JRE 源，不入库；重建方法见 docs/OHOS-ENV-NOTES.md §21.6.6）"; exit 1; }
[ -f "$LIBZ" ] || { echo "缺少 $LIBZ"; exit 1; }
[ -f "$MODSRC" ] || { echo "缺少 module.json 来源（先跑一次 sh tools/build-hnp-hap.sh）"; exit 1; }
python3 -c "import sys,zipfile; open(sys.argv[1],'wb').write(zipfile.ZipFile(sys.argv[2]).read('module.json'))" .tmp/jre-hnp-module.json "$MODSRC"
MOD=.tmp/jre-hnp-module.json

BASE=$(python3 - <<'PY'
import json, os, re
s = re.sub(r"//[^\n]*", "", open("hap/build-profile.json5", encoding="utf-8").read())
cfg = json.loads(s)
m = next(c["material"] for c in cfg["app"]["signingConfigs"] if c["name"] == "default")
print(os.path.basename(m["storeFile"])[:-4])
PY
)
PW=$(node tools/decipher-signing-pwd.js "$CERT_DIR" "$(python3 - <<'PY'
import json, re
s = re.sub(r"//[^\n]*", "", open("hap/build-profile.json5", encoding="utf-8").read())
cfg = json.loads(s)
print(next(c["material"]["storePassword"] for c in cfg["app"]["signingConfigs"] if c["name"] == "default"))
PY
)")

echo "== 1/4 解出 jre-min.zip 到 $WORK =="
python3 - "$ZIP" "$WORK" "$LIBZ" <<'PY'
import os, shutil, sys, zipfile
zip_path, work, libz = sys.argv[1:4]
if os.path.isdir(work):
    shutil.rmtree(work)
os.makedirs(work)
with zipfile.ZipFile(zip_path) as z:
    z.extractall(work)
shutil.copy2(libz, os.path.join(work, "lib", "libz.so.1"))
print("   jre 顶层:", sorted(os.listdir(work)))
PY

echo "== 2/4 逐个 ELF 签名（用本应用证书 + module.json）=="
python3 - "$WORK" "$MOD" "$CERT_DIR" "$BASE" "$PW" "$CLT_LIB" <<'PY'
import os, subprocess, sys
work, mod, cert_dir, base, pw, lib = sys.argv[1:7]
pricefix = os.path.join(work, "lib", "libz.so.1")
aligned = [pricefix]  # libz 已在 .cache 里签过；这里统一重签，保证 owner id 一致
elifs = []
for root, _dirs, files in os.walk(work):
    for f in files:
        p = os.path.join(root, f)
        try:
            if open(p, "rb").read(4) == b"\x7fELF":
                elifs.append(p)
        except OSError:
            pass
ok = 0
for p in sorted(elifs):
    out = p + ".signed"
    cmd = [f"{lib}/binary-sign-tool", "sign", "-keyAlias", "debugKey", "-keyPwd", pw,
           "-appCertFile", f"{cert_dir}/{base}.cer", "-profileFile", f"{cert_dir}/{base}.p7b",
           "-inFile", p, "-outFile", out, "-signAlg", "SHA256withECDSA",
           "-keystoreFile", f"{cert_dir}/{base}.p12", "-keystorePwd", pw, "-moduleFile", mod]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if os.path.exists(out) and os.path.getsize(out) > os.path.getsize(p):
        os.replace(out, p)
        ok += 1
    else:
        print("   【失败】", p, (r.stdout or r.stderr)[-120:])
print(f"   已签 {ok}/{len(elifs)} 个 ELF")
PY

echo "== 3/4 打 HNP（套 jre/ 层 + 目录条目 + hnp.json）=="
python3 - "$WORK" "$OUT" "$VERSION" <<'PY'
import json, os, sys, zipfile
work, out, version = sys.argv[1:4]
DIR_TIMESTAMP = (2026, 1, 1, 0, 0, 0)
added = set()

with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zo:
    def add_dir(name):
        if name in added:
            return
        info = zipfile.ZipInfo(name)
        info.external_attr = (0o040755 << 16) | 0x10
        info.date_time = DIR_TIMESTAMP
        zo.writestr(info, b"")
        added.add(name)

    cfg = {"type": "hnp-config", "name": "jre21", "version": version, "install": {"links": []}}
    hnp_json = zipfile.ZipInfo("hnp.json")
    hnp_json.external_attr = (0o100600 << 16)
    hnp_json.date_time = DIR_TIMESTAMP
    zo.writestr(hnp_json, json.dumps(cfg, ensure_ascii=False, indent=4).encode())

    for root, dirs, files in os.walk(work):
        rel_dir = os.path.relpath(root, work)
        target_dir = "jre" if rel_dir == "." else "jre/" + rel_dir.replace(os.sep, "/")
        add_dir(target_dir + "/")
        for f in sorted(files):
            src = os.path.join(root, f)
            # 🔴 统一给 0755：HNP 会**继承包内权限位**，而 jre-min.zip 里很多条目是 0644。
            #    不补执行位的话，装完 exec 报 `Permission denied (os error 13)`（EACCES）。
            info = zipfile.ZipInfo(target_dir + "/" + f, DIR_TIMESTAMP)
            info.external_attr = (0o100755 << 16)
            info.compress_type = zipfile.ZIP_DEFLATED
            zo.writestr(info, open(src, "rb").read())

z = zipfile.ZipFile(out)
names = z.namelist()
must = ["jre/bin/java", "jre/lib/modules", "jre/lib/libz.so.1",
        "jre/lib/server/libjvm.so", "jre/conf/logging.properties"]
missing = [m for m in must if m not in names]
print("   关键条目缺失:", missing or "无")
print("   版本:", version, "| 大小 MB:", round(os.path.getsize(out) / 1048576, 1))
assert not missing, "HNP 缺关键条目"
PY

echo
echo "== 完成 =="
echo "   $OUT （version=$VERSION）"
echo "   下一步：sh tools/build-hnp-hap.sh && sh tools/build-hnp-hap.sh --sign-only --install"
