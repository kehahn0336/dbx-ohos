#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 给 Go agent 铺上 OHOS native child process 的入口（幂等）
#
#   sh tools/setup-agent-ncp.sh            # 处理 <源码根> 下所有带 go.mod 的 agent
#   sh tools/setup-agent-ncp.sh hive-go    # 只处理一个
#
# 每个 agent 做三件事：
#   1. main.go：把函数体拆进 runStdioAgent()，main 变成它的调用者
#      （tools/split-agent-main.py，幂等）
#   2. 新增 ohos_ncp.go：//go:build ohos_ncp + //export dbxAgentRun → runStdioAgent()
#   3. 新增 ohos_ncp_shim.c：系统入口 Main()，把 fdList 里的 fd dup2 到 0/1 再调
#      dbxAgentRun（内容对所有 agent 相同，统一从 oracle-go 取）
#
# 为什么必须拆 main：Go 规定 main 函数不可被引用，而 appspawn 加载 .so 后调的是
# 我们导出的 Main —— 它只能调到普通函数。
#
# 源码根默认是旧树 dbx/（线上 1.2.3 的构建源），迁移验证时传：
#   DBX_AGENT_SRC_ROOT=$PWD/work/agents/drivers
# ---------------------------------------------------------------------------
set -eu

R=$(cd "$(dirname "$0")/.." && pwd)
AGENT_ROOT="${DBX_AGENT_SRC_ROOT:-$R/dbx/agents/drivers}"
SHIM_SRC="$R/dbx/agents/drivers/oracle-go/ohos_ncp_shim.c"

[ -d "$AGENT_ROOT" ] || { echo "找不到 agent 源码根：$AGENT_ROOT" >&2; exit 1; }
[ -f "$SHIM_SRC" ] || { echo "找不到 shim 模板：$SHIM_SRC" >&2; exit 1; }

write_ncp_go() {
  dir=$1
  [ -f "$dir/ohos_ncp.go" ] && { echo "  = ohos_ncp.go 已存在"; return 0; }
  cat > "$dir/ohos_ncp.go" <<'EOF'
//go:build ohos_ncp

// OHOS native child process 版的入口（只在 -tags ohos_ncp 时参与编译）。
//
// 鸿蒙沙箱不允许 execve 外来 ELF，agent 只能编成 c-shared .so 随 HAP 分发，
// 由 appspawn 起同身份子进程 dlopen 后调用导出的 Main()。入口 Main 在
// ohos_ncp_shim.c 里：它把父进程经 fdList 传进来的 fd dup2 到 0/1，再调这里。
//
// 构建方式见 tools/build_agent_cshared.sh。
package main

/*
#include <stdbool.h>
#include <AbilityKit/native_child_process.h>
#include <unistd.h>

// 由本文件导出，供 shim 调用。
void dbxAgentRun(void);
*/
import "C"

//export dbxAgentRun
func dbxAgentRun() {
	runStdioAgent()
}
EOF
  echo "  + ohos_ncp.go"
}

one() {
  name=$1
  dir="$AGENT_ROOT/$name"
  printf '%s\n' "--- $name"
  python3 "$R/tools/split-agent-main.py" "$dir/main.go"
  write_ncp_go "$dir"
  if [ -f "$dir/ohos_ncp_shim.c" ]; then
    echo "  = ohos_ncp_shim.c 已存在"
  else
    cp "$SHIM_SRC" "$dir/ohos_ncp_shim.c"
    echo "  + ohos_ncp_shim.c"
  fi
}

if [ $# -gt 0 ]; then
  for n in "$@"; do one "$n"; done
  exit 0
fi

for mod in "$AGENT_ROOT"/*/go.mod; do
  [ -f "$mod" ] || continue
  one "$(basename "$(dirname "$mod")")"
done
