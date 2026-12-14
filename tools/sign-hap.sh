#!/bin/bash
# 给**任意** HAP 用 debug 证书签名（本地侧载用），参数化 in/out。
#
#   bash tools/sign-hap.sh <in.hap> <out.hap>
#
# 与 build-hnp-hap.sh 的 --sign-only 完全相同的签名参数（-signCode 1 → 生成
# signMap_，HNP 内 ELF 才能通过 BinSec 校验），只是不写死文件名。
#
# 🔴 必须用 bash（不是 sh）：/bin/sh 下起 JVM 会 100% 撞
#    "Failed to mark memory page as executable"，且跨 fork/exec 继承。
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

IN="$1"
OUT="$2"
[ -n "$IN" ] && [ -n "$OUT" ] || { echo "用法: bash tools/sign-hap.sh <in.hap> <out.hap>"; exit 2; }
[ -f "$IN" ] || { echo "找不到 $IN"; exit 1; }

JAR="$ROOT/.cache/hap-sign-tool.jar"
# 优先用 PATH 里的可用 java（本机 harmonybrew openjdk 21 可正常分配 execmem；
# /data/service/hnp/bin/java 的 bishengjdk17 在部分 shell 下会撞 execmem 失败），也支持 DBX_SIGN_JAVA 覆盖。
JAVA=${DBX_SIGN_JAVA:-$(command -v java 2>/dev/null || echo /data/service/hnp/bin/java)}
CERT_DIR="$HOME/.ohos/config"

[ -f "$JAR" ] || { echo "缺少 $JAR"; exit 1; }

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

JOPTS=${DBX_SIGN_JAVA_OPTS:--Xshare:off -XX:-UsePerfData -XX:+UseSerialGC -Xmx96m}

python3 -c "import os,sys; os.path.exists(sys.argv[1]) and os.remove(sys.argv[1])" "$OUT" || true

echo "== 签名 $IN -> $OUT =="
ok=no
attempt=1
while [ "$attempt" -le 6 ]; do
  # shellcheck disable=SC2086
  if "$JAVA" $JOPTS -jar "$JAR" sign-app -mode localSign -signCode 1 -compatibleVersion 12 \
      -signAlg SHA256withECDSA -keyAlias debugKey -keyPwd "$PW" \
      -appCertFile "$CERT_DIR/$BASE.cer" -profileFile "$CERT_DIR/$BASE.p7b" \
      -inFile "$IN" -outFile "$OUT" -keystoreFile "$CERT_DIR/$BASE.p12" -keystorePwd "$PW" \
      > "$ROOT/.tmp/sign2.log" 2>&1; then ok=yes; break; fi
  echo "   第 $attempt 次失败，20s 后重试…"
  grep -E "Failed|Error|Error:" "$ROOT/.tmp/sign2.log" | head -2 | sed 's/^/     /'
  sleep 20
  attempt=$((attempt + 1))
done
[ "$ok" = yes ] || { echo "签名失败"; tail -6 "$ROOT/.tmp/sign2.log"; exit 1; }
grep -E "Sign Hap success|sign-app success" "$ROOT/.tmp/sign2.log" | tail -1 | sed 's/^/   /'
ls -l "$OUT"
