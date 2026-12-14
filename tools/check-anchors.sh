#!/bin/sh
# ---------------------------------------------------------------------------
# dbx-ohos · 升级锚点检查
#
# 为什么要有这个：升级上游时，「补丁能不能重放」只是第一关。真正会静默坏掉的是
# **我们依赖的上游契约变了**——比如某个函数改名、某个字段消失、某个路由挪了位置。
# 补丁照样能打上（因为上下文够），编译也可能过，但运行时行为已经错了。
#
# 这个脚本把「我们踩在上游哪些东西上」变成 20 来条可执行断言。升级后跑一次，
# 哪条 FAIL 就去看对应补丁，不用逐条 diff 三千里。
#
# 用法：sh tools/check-anchors.sh
# ---------------------------------------------------------------------------
R=$(cd "$(dirname "$0")/.." && pwd)
W=$R/work
FAIL=0
N=0

ok()   { N=$((N+1)); printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
bad()  { N=$((N+1)); FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m  %s  ← %s\n' "$1" "$2"; }

# grep 断言：check <说明> <文件> <正则> [依赖的补丁]
check() {
  if [ ! -f "$W/$2" ]; then bad "$1" "缺文件 $2"; return; fi
  if grep -qE "$3" "$W/$2" 2>/dev/null; then ok "$1"; else bad "$1" "$2 里找不到 /$3/"; fi
}

[ -d "$W" ] || { echo "缺 $W（先跑 tools/sync-upstream.sh）"; exit 1; }

echo "=== 1. 后端入口（0001 / 0002 依赖）==="
check "serve() 可被外部调用（0001 加的 pub）" \
      crates/dbx-web/src/main.rs 'pub async fn serve\('
check "lib 门面用 include!(main.rs)（上游改 main.rs 时 lib.rs 不用动）" \
      crates/dbx-web/src/lib.rs 'include!\("main\.rs"\)'
check "dbx-web 有 lib target 声明" \
      crates/dbx-web/Cargo.toml '^\[lib\]'
check "dbx-web 的日志订阅器走 try_init（否则嵌入后 panic）" \
      crates/dbx-web/src/main.rs 'try_init\('
check "FFI 的 abi 常量" \
      crates/dbx-ohos-ffi/src/lib.rs 'ABI_VERSION'

echo "=== 2. 驱动清单与映射（0004 / 0008 依赖）==="
check "manifest 条目遍历" \
      crates/dbx-types/src/database_manifest.rs 'pub fn entries\(\)'
check "manifest 单条查询" \
      crates/dbx-types/src/database_manifest.rs 'pub fn entry\(db_type: &DatabaseType\)'
check "manifest → agentKey" \
      crates/dbx-types/src/database_manifest.rs 'pub fn agent_key\(db_type: &DatabaseType\)'
check "驱动商店条目（key 即 agentKey）" \
      crates/dbx-driver-agent/src/agent_catalog.rs 'pub fn driver_store_entries\(\)'
check "agentKey 支持 driver_profile 变体" \
      crates/dbx-driver-agent/src/agent_catalog.rs 'pub fn agent_key\(db_type: &DatabaseType, driver_profile'
check "DatabaseType → agentKey" \
      crates/dbx-driver-agent/src/agent_manager.rs 'fn db_type_to_agent_key\('

echo "=== 3. agent 生命周期（0008 依赖）==="
check "AgentManager::spawn 入口" \
      crates/dbx-driver-agent/src/agent_manager.rs 'pub async fn spawn\('
check "agent 驱动客户端类型" \
      crates/dbx-driver-agent/src/agent_driver.rs 'pub struct AgentDriverClient'
check "agent 进程抽象（NCP spawn 挂在它上面）" \
      crates/dbx-driver-agent/src/agent_driver.rs 'struct AgentProcess'

echo "=== 4. NCP 侧结构（0004 依赖，删了入口就编不过）==="
check "NativeChildProcess 参数结构" \
      agents/drivers/tdengine/src/ohos_ncp.rs 'NativeChildProcessArgs'
check "fdList 字段名（appspawn 契约）" \
      agents/drivers/tdengine/src/ohos_ncp.rs 'fdList'
check "tdengine 导出 Main" \
      agents/drivers/tdengine/src/lib.rs 'pub extern "C" fn Main'
check "Go agent 的 NCP shim 存在" \
      agents/drivers/oracle-go/ohos_ncp_shim.c 'OHOS-PATCH\(0004\)'

echo "=== 5. 路由与闸门（0007 依赖）==="
check "cloud-sync/webdav 路由还在（闸门放行名单依赖它）" \
      crates/dbx-web/src/main.rs 'cloud-sync/webdav'
check "agents 安装路由还在（闸门拦截名单依赖它）" \
      crates/dbx-web/src/main.rs 'agents/install'
check "闸门挂载点" \
      crates/dbx-web/src/main.rs 'ohos_policy'

echo "=== 6. 数据契约（前端与后端共用）==="
if python3 -c "
import json,sys
d=json.load(open('$W/crates/dbx-core/assets/database-drivers.manifest.json'))
drv=d['drivers']
# 只看第一条会误判：内置驱动（mysql/pg）没有 agentKey，agent 驱动才有。
need_entry={'dbType','label','runtimeMode'}
need_agent={'agentKey'}
if need_entry-set(drv[0].keys()): sys.exit(1)
if not any(need_agent <= set(e.keys()) for e in drv): sys.exit(1)
" 2>/dev/null; then ok "manifest 字段名（dbType/label/runtimeMode + 至少一条带 agentKey）"; else
  bad "manifest 字段名" "字段改名了，0008 的探测与前端清单都会失配"; fi

if python3 -c "
import json,sys
d=json.load(open('$W/crates/dbx-core/assets/database-drivers.manifest.json'))
sys.exit(0 if len(d.get('drivers',[]))>50 else 1)
" 2>/dev/null; then ok "manifest 驱动数量合理（>50）"; else
  bad "manifest 驱动数量" "条目数异常，可能 manifest 结构变了"; fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "结果：$N 条锚点全部成立 —— 补丁栈踩的上游契约没变。"
  exit 0
else
  echo "结果：$N 条里有 $FAIL 条失效。按上面 ← 后面的提示去看对应补丁，别硬编。"
  exit 1
fi
