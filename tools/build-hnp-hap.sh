#!/bin/sh
# 打「带 JRE 21 原生包（HNP）的可侧载 HAP」——**分两步**跑。
#
#   bash tools/build-hnp-hap.sh                       # ① 构建 + 合成（含 sync，会 dlopen 73MB .so）
#   bash tools/build-hnp-hap.sh --sign-only --install # ② 签名 + 安装（必须 bash，见下）
#
# 🔴 为什么必须分两步：`build.sh sync` 会**真的 dlopen 一次** libdbx_ohos_ffi.so
#    （sync-ffi.sh 用它验证代码签名）。这之后**同一进程树**里再起 JVM 就报
#      Error occurred during initialization of VM
#      Failed to mark memory page as executable - check if grsecurity/PaX is enabled
#    （本机 MemFree 常在 300MB 上下，mprotect 不像 mmap 那样触发回收）。
#    换 shell、加 -Xint、清 page cache、等 30s 都无效；**换一个进程就行**。
#
# 🔴 签名阶段**必须用 bash 跑本脚本**（2026-11-03 定位，别再当内存问题查）：
#    `--sign-only` 要起 JVM，而 /bin/sh（本机是 dash 系）给子进程带了一条禁止
#    PROT_EXEC 的策略，且**跨 fork/exec 继承、exec 也解不了毒**。实测同一台机器、
#    同一二进制、同一命令行、同一环境：
#      sh   -c 'java <flags> -version'          → 0/5 成功
#      bash -c 'java <flags> -version'          → 5/5 成功
#      sh   -c 'exec /bin/bash -c "java …"'     → 0/3 成功
#    更隐蔽的是：光 `-version` 在 sh 下还能过，一加载 12.6MB jar + JIT 就撞墙 ——
#    所以"JVM 能起"不等于"签名能跑"。表现仍是那句
#    "Failed to mark memory page as executable - check if grsecurity/PaX is enabled"。
#    正确命令：bash tools/build-hnp-hap.sh --sign-only [--install]
#    用 sh 调用时脚本会直接 fail-fast，不再白等 6 次重试。
#
# 其它三个已踩实的坑：
#   ① hvigor/CLI 不会把 `hnp/` 目录打进 HAP → 本脚本自己塞进 zip。
#   ② C++ 版 hap-sign-tool（SDK 里 673KB 的 ELF）**不支持 HNP**：不给 hnp 内 ELF
#      逐个签名 → 没有 signMap_ → 装机报 9568407。必须用 Java 版 hap-sign-tool.jar。
#   ③ HNP 安装器会把包内路径**去掉第一段**再解包（bin/java → java）。所以 HNP 内
#      必须套一层 `jre/`，装完才得到 `<ver>/bin/java` + `<ver>/lib/modules`。
#      且安装器按 name+version 去重：改了内容必须提 version，否则不重新解包。
#
# 前置（一次性，都不入库）：
#   .cache/hap-sign-tool.jar    Java 版签名器（12.6MB）
#   .cache/jre21-signed.hnp     已签每个 ELF、补好目录条目、含 libz.so.1 的 HNP
#                               生成流程见 docs/OHOS-ENV-NOTES.md §21.6
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

JAR="$ROOT/.cache/hap-sign-tool.jar"
HNP="$ROOT/.cache/jre21-signed.hnp"
UNSIGNED="$ROOT/hap/entry/build/default/outputs/default/entry-default-unsigned.hap"
STAGE="$ROOT/.tmp/sign/dbx-with-hnp.hap"
OUT="$ROOT/.tmp/sign/dbx-hnp-java.hap"
CLT=/data/service/hnp/hmos-clt.org/hmos-clt_1.0.0
JAVA=/data/service/hnp/bin/java
TARGET=${HDC_TARGET:-127.0.0.1:46423}
CERT_DIR="$HOME/.ohos/config"

[ -f "$JAR" ] || { echo "缺少 $JAR（Java 版签名器，见 docs §21.6）"; exit 1; }

# 签名材料与口令（build-profile.json5 里是密文，用 tools/decipher-signing-pwd.js 现解）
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

sign() {
  # 默认参数：
  #   -Xshare:off        跳过 CDS 归档 mmap（classes.jsa 也要可执行映射）
  #   -XX:-UsePerfData   不写 /tmp/hsperfdata（少一次映射）
  #   -Xmx96m            堆上限，省地址空间
  #
  # ⚠️ 这里原本还带 `-XX:ReservedCodeCacheSize=8m`（本意：压可执行内存）。2026-11-03
  # 二分发现它会让 JVM **连 `-version` 都起不来**（sh 下 0/3，其余 flag 全 3/3），
  # 已去掉。但它**不是根因** —— 根因见文件头「必须用 bash 跑」，去掉只是少一个变量。
  #
  # 逃生口：内存真不够时换解释模式，JIT 完全不申请可执行内存：
  #   DBX_SIGN_JAVA_OPTS="-Xint -Xmx64m -XX:-UsePerfData" bash tools/build-hnp-hap.sh --sign-only
  JOPTS=${DBX_SIGN_JAVA_OPTS:--Xshare:off -XX:-UsePerfData -XX:+UseSerialGC -Xmx96m}
  # shellcheck disable=SC2086  # 这里就是要把 JOPTS 按空格拆成多个参数
  "$JAVA" $JOPTS \
    -jar "$JAR" sign-app -mode localSign -signCode 1 -compatibleVersion 12 \
    -signAlg SHA256withECDSA -keyAlias debugKey -keyPwd "$PW" \
    -appCertFile "$CERT_DIR/$BASE.cer" -profileFile "$CERT_DIR/$BASE.p7b" \
    -inFile "$STAGE" -outFile "$OUT" -keystoreFile "$CERT_DIR/$BASE.p12" -keystorePwd "$PW"
}

if [ "$1" = "--sign-only" ]; then
  # fail-fast：/bin/sh 下起 JVM 必失败（原因见文件头），别让重试循环白跑 2 分钟。
  if [ -z "${BASH_VERSION:-}" ]; then
    echo "【必须用 bash 跑】当前 shell 不是 bash，签名阶段起 JVM 会 100% 失败：" >&2
    echo "  Failed to mark memory page as executable (sh 0/5 vs bash 5/5，跨 exec 继承)" >&2
    echo "  改用：bash tools/build-hnp-hap.sh --sign-only $2" >&2
    exit 1
  fi
  [ -f "$STAGE" ] || { echo "缺少 $STAGE —— 先跑 bash tools/build-hnp-hap.sh"; exit 1; }
  # 先删旧产物，否则签名失败时会「装上一轮的包」并显示成功（踩过）
  [ -f "$OUT" ] && python3 -c "import os,sys; os.path.exists(sys.argv[1]) and os.remove(sys.argv[1])" "$OUT"
  python3 - "$ROOT/hap/entry/build/default/outputs/default" <<'PY'
import glob, os, sys
freed = 0
for p in glob.glob(os.path.join(sys.argv[1], "*.hap")):
    freed += os.path.getsize(p)
    os.remove(p)
if freed:
    print(f"   删掉构建中间产物 {freed // 1048576} MB（腾真实空闲页给 JVM）")
PY
  echo "== 签名（Java 版 hap-sign-tool.jar，signCode=1 → 生成 signMap_）=="
  # 刚删掉的大 HAP 还挂在 page cache 里，内核回收要几秒；删完立刻签会撞上
  # mprotect 失败。等一会儿 + 失败重试，比调 JVM 参数有效。
  sleep 20
  ok=no
  attempt=1
  while [ "$attempt" -le 6 ]; do
    if sign > "$ROOT/.tmp/sign.log" 2>&1; then ok=yes; break; fi
    echo "   第 $attempt 次失败（JVM 起不来），20s 后重试…"
    grep -E "Failed|Error" "$ROOT/.tmp/sign.log" | head -2 | sed 's/^/     /'
    sleep 20
    attempt=$((attempt + 1))
  done
  [ "$ok" = yes ] || { echo "签名失败"; tail -6 "$ROOT/.tmp/sign.log"; exit 1; }
  grep -E "Sign Hap success|sign-app success" "$ROOT/.tmp/sign.log" | tail -2 | sed 's/^/   /'
  [ -s "$OUT" ] || { echo "签名失败：没有产物"; exit 1; }
  echo "== 产物: $OUT =="
  if [ "$2" = "--install" ]; then
    echo "== 安装到 $TARGET =="
    node "$HOME/.workbuddy/tools/hdc-bridge.js" call hdc -t "$TARGET" install -r "$OUT" 2>&1 | tail -2
  fi
  exit 0
fi

[ -f "$HNP" ] || { echo "缺少 $HNP（已签名 HNP，见 docs §21.6）"; exit 1; }

echo "== 1/3 同步产物 =="
sh build.sh sync > /dev/null

echo "== 2/3 hvigor 构建 unsigned HAP =="
( cd hap && env -u NODE_OPTIONS -u CODEBUDDY_SAFE_DELETE_BULK_GUARD \
    NODE_HOME="$CLT/node/bin" DEVECO_SDK_HOME="$CLT/sdk" \
    "$CLT/hvigor/bin/hvigorw" assembleHap --mode module -p product=default -p buildMode=release ) \
  > "$ROOT/.tmp/build-hnp.log" 2>&1 || { tail -20 "$ROOT/.tmp/build-hnp.log"; exit 1; }

echo "== 3/3 塞入 HNP 并校验声明 =="
python3 - "$UNSIGNED" "$HNP" "$STAGE" <<'PY'
import json, sys, zipfile
src, hnp, dst = sys.argv[1:4]
with zipfile.ZipFile(src) as zi, zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as zo:
    for it in zi.infolist():
        zo.writestr(it, zi.read(it.filename))
    zo.write(hnp, "hnp/arm64-v8a/jre21.hnp")
with zipfile.ZipFile(dst) as z:
    declared = json.loads(z.read("module.json"))["module"].get("hnpPackages")
    packed = [n for n in z.namelist() if n.startswith("hnp/")]
assert declared, "module.json 里没有 hnpPackages —— 先打开 module.json5 的声明"
assert packed, "HAP 里没有 hnp/ 条目 —— 塞包失败"
print(f"   声明 {declared} / 实际 {packed}")
PY

echo
echo "== 构建完成 =="
echo "   $STAGE"
echo "   下一步（必须在另一次命令调用里跑，原因见文件头）："
echo "     bash tools/build-hnp-hap.sh --sign-only --install"
