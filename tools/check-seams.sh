#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 接缝审计
#
# 目的：让「我们改过上游哪些地方」变成一条命令的输出，而不是靠记忆。
#
#   1. 列出 work/ 里所有 OHOS-PATCH(...) 标记（= 改了上游文件的地方）
#   2. 与 patches/REGISTRY.md 登记的对账：登记了但代码里找不到 → 漂移
#   3. 带标记的行数超过阈值 → 报警（阈值存在的意义：防止有人偷偷把逻辑写进上游文件）
#
# 用法：sh tools/check-seams.sh [--quiet]
# ---------------------------------------------------------------------------
R=$(cd "$(dirname "$0")/.." && pwd)
WORK=$R/work
REG=$R/patches/REGISTRY.md
QUIET=0
[ "${1:-}" = "--quiet" ] && QUIET=1

# ---------------------------------------------------------------------------
# 接缝分级（2026-10-31 重定口径）
#
# 旧口径「被修改的上游文件数 ≤ 24」有两个毛病：
#   1. 24 = 当时实测 17 + 余量，是**拍出来的**，没有风险含义；
#   2. 17 里 14 个是 agent 的 main.go 模板（每个 +9 行，完全一样），
#      把「同一模式复制 15 次」和「改 serve() 一个函数体」当成同等风险。
#
# 新口径按**升级时会不会冲突**分级（git 视角，这个才是真成本）：
#
#   L1 新增文件   —— 全新文件 / 新 crate / 新 route 文件
#                    git 升级时**零冲突**，不设上限。外挂逻辑就该长这样。
#   L2 纯追加     —— 既有文件里只增不删（加 mod 声明、加 route 行、加 [lib] 段）
#                    改动区域独立，git 通常能自动合，不设上限，但必须带标记。
#   L3 删改既有行 —— 上游文件里有删除行 / 改函数体 / 改签名
#                    **升级时最可能冲突**，也是唯一需要盯的量。
#
# 现状（v0.6.61，2026-12-14）：
#   后端 L3 = 7（6 个 Rust 文件 + 14 个 agent main.go 模板族按 1 算，阈值 8）
#   前端 L3 = 9（apps/desktop/ 手机适配与桥接补丁 0011，阈值 12）
# ---------------------------------------------------------------------------
MAX_L3_BACKEND=8
MAX_L3_FRONTEND=12

[ -d "$WORK" ] || { echo "缺 $WORK（先跑 tools/sync-upstream.sh）"; exit 1; }

# .go / .c 也要扫：0004 的接缝全在 agents/ 里（NCP 入口），不是 Rust 文件
HITS=$(grep -rn "OHOS-PATCH(" "$WORK" \
        --include='*.rs' --include='*.toml' --include='*.go' --include='*.c' \
        --include='*.ts' --include='*.vue' 2>/dev/null \
       | grep -v '/target/' || true)
COUNT=$(printf '%s\n' "$HITS" | grep -c "OHOS-PATCH(" || true)

GIT="git -c safe.directory=* -C $WORK"
L1=$($GIT diff --name-only HEAD --diff-filter=A 2>/dev/null | wc -l | tr -d ' ')
MODIFIED=$($GIT diff --name-only HEAD --diff-filter=M 2>/dev/null | wc -l | tr -d ' ')
# L3：既有文件里出现删除行（numstat 第二列 > 0）。新增文件 numstat 是 "N 0 path"，不会误判。
L3_LIST=$($GIT diff --numstat HEAD 2>/dev/null | awk '$2 > 0 {print $3}')
# 折叠机械重复：15 个 agents/drivers/*/main.go 是**同一个重构**（把 main 的体抽成
# runStdioAgent）复制 15 遍，一次修法适用于全部 —— 风险不叠加，按 1 个风险单位算。
AGENT_MAINS=$(printf '%s\n' "$L3_LIST" | grep -c '^agents/drivers/[^/]*/main\.go$' || true)
L3_NON_AGENT=$(printf '%s\n' "$L3_LIST" | grep -v '^agents/drivers/[^/]*/main\.go$' || true)
L3_FRONTEND_LIST=$(printf '%s\n' "$L3_NON_AGENT" | grep '^apps/' || true)
L3_BACKEND_LIST=$(printf '%s\n' "$L3_NON_AGENT" | grep -v '^apps/' || true)
L3_FRONTEND=$(printf '%s\n' "$L3_FRONTEND_LIST" | grep -c . || true)
L3_BACKEND_OTHER=$(printf '%s\n' "$L3_BACKEND_LIST" | grep -c . || true)
L3_BACKEND=$L3_BACKEND_OTHER
[ "$AGENT_MAINS" -gt 0 ] && L3_BACKEND=$((L3_BACKEND_OTHER + 1))
L2=$((MODIFIED - L3_BACKEND_OTHER - L3_FRONTEND - AGENT_MAINS))
[ "$L2" -lt 0 ] && L2=0

if [ $QUIET = 0 ]; then
  echo "--- 上游改动点 ---"
  if [ "$COUNT" -eq 0 ]; then
    echo "  （无：工作树是干净的上游，或补丁没应用）"
  else
    printf '%s\n' "$HITS" | sed "s#$WORK/##" | sed 's/^/  /'
  fi
  echo "  标记 $COUNT 处"
  echo "  L1 新增文件 $L1 个（零冲突）｜L2 纯追加 $L2 个（可自动合）"
  echo "  后端 L3 删改 $L3_BACKEND 个（阈值 $MAX_L3_BACKEND）" \
       "＝ 真实改动 $L3_BACKEND_OTHER 个 + agent main.go 模板族 $AGENT_MAINS 个（按 1 算）"
  if [ "$L3_BACKEND_OTHER" -gt 0 ]; then
    echo "  后端 L3 真实改动清单（升级时逐个复核）："
    printf '%s\n' "$L3_BACKEND_LIST" | grep . | sed 's/^/    · /'
  fi
  echo "  前端 L3 删改 $L3_FRONTEND 个（阈值 $MAX_L3_FRONTEND，来自 apps/ 补丁 0011）"
  if [ "$L3_FRONTEND" -gt 0 ]; then
    echo "  前端 L3 改动清单（升级时逐个复核）："
    printf '%s\n' "$L3_FRONTEND_LIST" | grep . | sed 's/^/    · /'
  fi
fi

RC=0
# 只有 L3 会真正制造升级冲突。L1/L2 多不是问题 —— 外挂得越多越安全。
if [ "$L3_BACKEND" -gt "$MAX_L3_BACKEND" ]; then
  echo "  ⚠ 后端 L3（删改上游既有行）$L3_BACKEND 个，超过阈值 $MAX_L3_BACKEND。"
  echo "    改不动上游函数的就别改：把逻辑挪进新文件，用「新增调用点」代替「改写分支」。"
  RC=1
fi
if [ "$L3_FRONTEND" -gt "$MAX_L3_FRONTEND" ]; then
  echo "  ⚠ 前端 L3（删改上游既有行）$L3_FRONTEND 个，超过阈值 $MAX_L3_FRONTEND。"
  echo "    手机适配/桥接改动尽量收口到 harmonyPhone.ts 等新增文件。"
  RC=1
fi

# 对账：只核对**补丁文件已存在**的条目（series 里列了但还没实现的，不参与对账）。
# 每条补丁至少要在上游文件里留一处标记，否则将来无从判断它还在不在。
if [ -f "$R/patches/series" ]; then
  IDS=""
  while IFS= read -r name; do
    case "$name" in ''|'#'*) continue ;; esac
    [ -f "$R/patches/$name.patch" ] || continue
    IDS="$IDS ${name%%-*}"
  done < "$R/patches/series"
  MISSING=""
  for id in $IDS; do
    if ! printf '%s\n' "$HITS" | grep -q "OHOS-PATCH($id)"; then
      MISSING="$MISSING $id"
    fi
  done
  if [ -n "$MISSING" ]; then
    echo "  ⚠ 补丁已存在但代码里找不到标记：$MISSING"
    echo "    （要么补丁刚被上游取代、该删；要么标记漏加）"
    RC=1
  elif [ $QUIET = 0 ]; then
    N=$(echo $IDS | wc -w | tr -d ' ')
    echo "  对账通过：已落地 $N 条补丁，代码里都能找到标记"
  fi
fi

exit $RC
