#!/bin/bash
# 用**发布证书**给 HAP / APP 签名（AGC 提审用），参数化 in/out。
#
#   bash tools/sign-release.sh <in.hap|in.app> <out.hap|out.app>
#
# 与 sign-hap.sh 的差别只在证书：
#   debug   → ~/.ohos/config/default_hap_*.{cer,p7b,p12}，alias debugKey
#   release → ~/Documents/.ohos/config/{release-chain.cer, release.p7b, release.p12}
#   （发布用的 p12 是当初建 key 时复用的文件名，与 cer 不同名，所以不能靠 BASE 推导，
#     一律从 build-profile.json5 的 release 配置里逐项读。）
#
# 🔴 必须用 bash：/bin/sh 下起 JVM 会 100% 撞 "Failed to mark memory page as executable"。
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

IN="$1"
OUT="$2"
[ -n "$IN" ] && [ -n "$OUT" ] || { echo "用法: bash tools/sign-release.sh <in> <out>"; exit 2; }
[ -f "$IN" ] || { echo "找不到 $IN"; exit 1; }

JAR="$ROOT/.cache/hap-sign-tool.jar"
# 优先用 PATH 里的可用 java（本机 harmonybrew openjdk 21 可正常分配 execmem），也支持 DBX_SIGN_JAVA 覆盖。
JAVA=${DBX_SIGN_JAVA:-$(command -v java 2>/dev/null || echo /data/service/hnp/bin/java)}
[ -f "$JAR" ] || { echo "缺少 $JAR"; exit 1; }

MAT=$(python3 - <<'PY'
import json, re
s = re.sub(r"//[^\n]*", "", open("hap/build-profile.json5", encoding="utf-8").read())
cfg = json.loads(s)
m = next(c["material"] for c in cfg["app"]["signingConfigs"] if c["name"] == "release")
for k in ("certpath", "profile", "storeFile", "keyAlias", "storePassword", "keyPassword"):
    print(m[k])
PY
)
CERT=$(echo "$MAT" | sed -n 1p)
PROFILE=$(echo "$MAT" | sed -n 2p)
STORE=$(echo "$MAT" | sed -n 3p)
ALIAS=$(echo "$MAT" | sed -n 4p)
ENC_STORE=$(echo "$MAT" | sed -n 5p)
ENC_KEY=$(echo "$MAT" | sed -n 6p)
CERT_DIR=$(dirname "$CERT")

for f in "$CERT" "$PROFILE" "$STORE"; do
  [ -f "$f" ] || { echo "缺少证书材料: $f"; exit 1; }
done

PW=$(node tools/decipher-signing-pwd.js "$CERT_DIR" "$ENC_STORE")
KEYPW=$(node tools/decipher-signing-pwd.js "$CERT_DIR" "$ENC_KEY")

echo "== 发布证书签名 $IN -> $OUT =="
echo "   alias=$ALIAS  cert=$(basename "$CERT")  profile=$(basename "$PROFILE")"

JOPTS=${DBX_SIGN_JAVA_OPTS:--Xshare:off -XX:-UsePerfData -XX:+UseSerialGC -Xmx96m}
python3 -c "import os,sys
p=sys.argv[1]
os.path.exists(p) and os.remove(p)" "$OUT" || true

ok=no
attempt=1
while [ "$attempt" -le 6 ]; do
  # shellcheck disable=SC2086
  if "$JAVA" $JOPTS -jar "$JAR" sign-app -mode localSign -signCode 1 -compatibleVersion 12 \
      -signAlg SHA256withECDSA -keyAlias "$ALIAS" -keyPwd "$KEYPW" \
      -appCertFile "$CERT" -profileFile "$PROFILE" \
      -inFile "$IN" -outFile "$OUT" -keystoreFile "$STORE" -keystorePwd "$PW" \
      > "$ROOT/.tmp/sign-release.log" 2>&1; then ok=yes; break; fi
  echo "   第 $attempt 次失败，20s 后重试…"
  grep -E "Failed|Error" "$ROOT/.tmp/sign-release.log" | head -2 | sed 's/^/     /'
  sleep 20
  attempt=$((attempt + 1))
done
[ "$ok" = yes ] || { echo "签名失败"; tail -8 "$ROOT/.tmp/sign-release.log"; exit 1; }
grep -E "Sign Hap success|sign-app success|Sign App success" "$ROOT/.tmp/sign-release.log" | tail -1 | sed 's/^/   /'
ls -l "$OUT"
