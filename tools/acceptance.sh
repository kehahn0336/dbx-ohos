#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 装机自检（升级后跑这个，别靠人点一遍）
#
# 检查的是「自动化能查的部分」：
#   1. 装的是哪个 versionCode / WEB_VERSION
#   2. 后端起没起、端口是多少
#   3. 包内 agent（libdbx_agent_*.so）是不是都 bundled=true
#   4. 迁移状态是否 not_required（否则首启会被向导挡住）
#   5. server.log / bridge-probe.log 里有没有错误
#
# 查不了的：agent 真连库、文件读写交互 —— 那些必须人点。
#
# 用法：sh tools/acceptance.sh
# 环境：DBX_DEVICE（默认 127.0.0.1:46423）、DBX_FPORT（默认 13821，本地转发端口）
# ---------------------------------------------------------------------------
set -u
R=$(cd "$(dirname "$0")/.." && pwd)
DEV=${DBX_DEVICE:-127.0.0.1:46423}
FPORT=${DBX_FPORT:-13821}
BRIDGE=$HOME/.workbuddy/tools/hdc-bridge.js
FILES=/data/app/el2/100/base/com.kehahn.dbx/haps/entry/files/dbx

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m  %s  ← %s\n' "$1" "$2"; }

hdc() { node "$BRIDGE" call hdc -t "$DEV" shell "$1" 2>/dev/null; }

[ -f "$BRIDGE" ] || { echo "缺 hdc-bridge（$BRIDGE）"; exit 1; }

# 应用没跑就别谈探针：先拉起来。
PID=$(hdc "pidof com.kehahn.dbx" | head -1)
if [ -z "$PID" ]; then
  echo "应用未运行，正在启动…"
  node "$BRIDGE" call hdc -t "$DEV" shell "aa start -a EntryAbility -b com.kehahn.dbx" >/dev/null 2>&1
  sleep 15
fi

echo "=== 1. 安装版本 ==="
VC=$(hdc "bm dump -n com.kehahn.dbx 2>/dev/null | grep '\"versionCode\": 100' | head -1" | grep -o '[0-9]\{7\}')
if [ -n "$VC" ]; then ok "versionCode = $VC"; else bad "读不到 versionCode" "应用可能没装"; fi

WV=$(hdc "grep -o 'dbx-webui/v[0-9]*-self' $FILES/server.log 2>/dev/null | tail -1" | tail -1)
if [ -n "$WV" ]; then ok "前端版本 = $WV"; else bad "读不到前端版本" "server.log 里没有 static_dir 记录"; fi

echo "=== 2. 后端与端口 ==="
PORT=$(hdc "grep -o 'ready on 127.0.0.1:[0-9]*' $FILES/server.log 2>/dev/null | tail -1" | grep -o '[0-9]\{4,5\}' | head -1)
if [ -n "$PORT" ]; then ok "后端端口 = $PORT"; else bad "读不到后端端口" "后端可能没起来"; fi
# 端口转发按需重建（应用重启后端口会变，旧转发会失效）
if [ -n "$PORT" ]; then
  node "$BRIDGE" call hdc -t "$DEV" fport tcp:$FPORT tcp:$PORT >/dev/null 2>&1 \
    && ok "端口转发 tcp:$FPORT → tcp:$PORT" || bad "建立端口转发失败" "手工跑 hdc fport tcp:$FPORT tcp:$PORT"
  # 转发生效有延迟（实测 1-2 秒），不等就会误报「连不上后端」
  sleep 2
fi

echo "=== 3. agent 清单（bundled 数应等于包内 libdbx_agent_*.so 个数）==="
# 期望值不再写死：2026-11-03 实测包内已有 17 个 agent（此前写死 16，多出来的那个
# 一直被误报成"有 agent 没打进包"）。改成按 libs 目录数文件，加/减 agent 时自动跟上。
EXPECT_AGENTS=$(ls "$R"/hap/entry/libs/arm64-v8a/libdbx_agent_*.so 2>/dev/null | wc -l | tr -d ' ')
NB=$(python3 - "$FPORT" <<'PY' 2>/dev/null
import sys, urllib.request, json
port = sys.argv[1]
try:
    d = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{port}/api/agents/installed", timeout=8).read())
    print(sum(1 for x in d if x.get("bundled")))
except Exception:
    print(-1)
PY
)
if [ "$NB" = "-1" ]; then
  bad "连不上后端" "确认 hdc fport tcp:$FPORT tcp:$PORT 已建立"
elif [ "$NB" = "$EXPECT_AGENTS" ]; then ok "bundled agent = $NB（与包内 .so 数一致）"
else bad "bundled agent = $NB（包内 .so 有 $EXPECT_AGENTS 个）" "有 agent 没打进包，或 libs 里有残留"; fi

echo "=== 4. 迁移状态（应为 not_required）==="
MS=$(python3 - "$FPORT" <<'PY' 2>/dev/null
import sys, urllib.request, json
try:
    d = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/api/migration/status", timeout=8).read())
    print(d.get("state", "?"))
except Exception:
    print("unreachable")
PY
)
case "$MS" in
  not_required|complete|completed) ok "migration.state = $MS" ;;
  *) bad "migration.state = $MS" "首启可能被升级向导挡住" ;;
esac

echo "=== 5. 日志里的错误 ==="
# server.log 是累积的，历史 ERROR 不代表这次有问题 → 只提示，不判失败。
E1=$(hdc "grep -c 'ERROR' $FILES/server.log 2>/dev/null" | head -1)
case "${E1:-0}" in
  0|'') ok "server.log 无 ERROR" ;;
  *) printf '  \033[33mWARN\033[0m  server.log 累计 %s 条 ERROR（含历史，需人工看是否本次产生）\n' "$E1" ;;
esac

# 排除两类「预期内的失败」：自检故意读不存在的文件、用户点取消。
E2=$(hdc "grep '失败' $FILES/bridge-probe.log 2>/dev/null | grep -v '__bridge_no_such_file__' | grep -v '用户取消' | wc -l" | head -1)
case "${E2:-0}" in
  0|'') ok "bridge-probe.log 无异常失败（已排除自检用例与用户取消）" ;;
  *) bad "bridge-probe.log 有 $E2 条异常失败" "grep '失败' 看能力名" ;;
esac

echo
if [ "$FAIL" -eq 0 ]; then
  echo "结果：$PASS 项通过 —— 后端/前端/agent 的自动化面都正常。"
  echo "剩下要人验：真连一个库（pg/oracle/kingbase）、SQL 文件树读写、导出落盘。"
  exit 0
else
  echo "结果：$PASS 项通过 / $FAIL 项失败。先按 ← 右侧提示查。"
  exit 1
fi
