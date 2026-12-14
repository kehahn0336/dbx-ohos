# OHOS native agent（NCP）落地笔记

> 目的：让 17 个「native 驱动」（oracle / kingbase / hive / cassandra / etcd / neo4j …）
> 在鸿蒙上真的能跑起来。
>
> 本文记录**本工程自己**的实现与验证方式。参考实现来自公开的
> [GetZ110/dbx-ohos](https://github.com/GetZ110/dbx-ohos)（`docs/ohos-oracle-driver-report.md`），
> 我们按自己的工程结构重写并做了补充验证。
>
> 2026-09-18 状态：**oracle 已在真机跑通**。连接测试从
> `Permission denied (os error 13)`（0.05 s）变为
> `dial tcp 127.0.0.1:1521: connect: connection refused`（0.23 s）= 子进程起来了、
> `{"ready":true}` 出来了、握手过了、go-ora 真的去 dial 了；子进程
> `com.kehahn.dbx:Native_libdbx_agent_oracle1` 以应用身份可见（uid 20020352）；
> restart/stop 正常、无残留；驱动页 v13 已同步（内置驱动不再被标「暂未支持」）。

## 1. 为什么 native 驱动跑不起来

报错形态（0.05 s 秒回）：

```
Failed to spawn agent process .../agents/drivers/oracle/agent: Permission denied (os error 13)
```

根因不是权限位，是 **HarmonyOS 6 的 BinSec（`code_protect`）在 `execve` 路径上校验二进制**：

| 情况 | 结果 |
|---|---|
| 未签名 ELF | `EACCES`（13） |
| `binary-sign-tool -selfSign 1` 自签名 | `EPERM`（1） |
| 用**本应用证书**签名 | 仍 `EPERM`（1） |

拒绝点是 BinSec 的二进制管控（`LoadBinCtrlAndManage`：`parent process cannot load this binary`），
要的是**应用身份**而不是证书，所以「自己签驱动」不成立。秒回 vs 30 s 超时的分流判据（见
`docs/DRIVER-MATRIX.md` §2.3）说的就是这件事。

**能 exec 的外来 ELF 只剩一条**：`/data/service/hnp/`（公共）与 `/data/app/`（私有）下的 —
即安装器签发位置。~~但自打 HNP 需要华为证书 `signMap`，装机报 `9568289`，此路不通~~
**（2026-11-02 更正：这条结论是错的，见 `docs/OHOS-ENV-NOTES.md` §21.6。）**

真正缺的不是「华为证书」，而是 **支持 HNP 的签名器**：SDK 里的 C++ 版 `hap-sign-tool`
（673KB 的 ELF）不会给 hnp 内的 ELF 逐个签名，所以 `signMap_` 是空的。换成 OpenHarmony 官方分发的
**Java 版 `hap-sign-tool.jar`**（含 `signNativeHnps`）后，用**我们自己 AGC 下发的 debug 证书**
就能签出可装的包 —— 本工程已用它把 JRE 21 打成私有 HNP 并真机跑通 JDBC。
细节与六个坑见 `OHOS-ENV-NOTES.md` §21.6；一键复现见 `tools/make-jre-hnp.sh` +
`tools/build-hnp-hap.sh`。

## 2. 平台正路：native child process（NCP）

```
应用主进程（libdbx_ohos_ffi.so, Rust）
 └─ OH_Ability_StartNativeChildProcess("libdbx_agent_oracle.so:Main", fdList=[socketpair])
      │
      └─ socketpair ─────────────────────────────┐
                                                 │
    appspawn 子进程（同一应用身份）                │
      io.github…:Native_libdbx_agent_oracle0      │
      ├─ dlopen(<HAP>/libs/arm64/libdbx_agent_oracle.so)   ← 不需要执行位、不需要签名身份
      ├─ dlsym("Main") → Main(args)
      └─ shim 把 fdList 的 fd dup2 到 0/1 → 跑原有 stdin/stdout JSON-RPC 循环
```

要点：

- **不经过 `execve`**，所以 BinSec 那两级拦截全绕开；库随 HAP 安装，由 HAP 签名背书。
- **传输层复用原协议**：agent 源码主体不动，只用 `//export` 加一个入口 + C shim 把 fd 接到 0/1。
- **进程隔离保留**：每个 agent 一个独立子进程（每个 Go c-shared 库自带一份 Go runtime，
  所以**不能**把多个 agent dlopen 进同一个进程）。
- 子进程是 appspawn 的孩子、不是我们的孩子 → 没有 `waitpid`；关 socket 让 agent 读到 EOF 自行退出。

## 3. 本工程的实现

### 3.1 Rust 侧

| 文件 | 改动 |
|---|---|
| `dbx/crates/dbx-core/src/db/agent_ncp.rs`（新增） | `#[link(name="child_process")]` 调 `OH_Ability_StartNativeChildProcess` / `OH_Ability_KillChildProcess`；建 `socketpair`、子端放进 `fdList`；`NcpChild` 实现 `id/kill/wait/try_wait`。非 ohos 目标编译成 stub，保证桌面 `cargo check` 能过 |
| `dbx/crates/dbx-core/src/db/mod.rs` | 注册 `pub mod agent_ncp;` |
| `dbx/crates/dbx-core/src/db/agent_driver.rs` | 新增 `AgentProcess`（`Child` / `Ncp`）与 `SpawnedAgent`；`stdin/stdout/stderr` 改成 `Box<dyn Write/Read + Send>`；新增 `spawn_agent_io()`（ohos 且有 NCP 入口 → NCP，否则原路）；`AgentLaunchSpec` 加 `ncp_entry` 与 `AgentLaunchSpec::ncp()`；三处 spawn 点（`AgentRuntimeClient::spawn`、`AgentDriverClient::spawn`、收尾诊断）统一走新抽象 |
| `dbx/crates/dbx-core/src/agent_manager.rs` | `ohos_bundled_agent_library(key)`：先查显式列表，未命中则**探测 HAP `libs/` 目录**（`dladdr()` 优先，`/proc/self/maps` 与沙箱路径兜底，`OnceLock` 缓存）；`is_driver_installed()` 把内置驱动算作已安装；launch spec 命中内置库时短路成 `AgentLaunchSpec::ncp("<lib>:Main")` |
| `dbx/crates/dbx-core/src/agent_service.rs` | 驱动列表上报 `installed=true`、`installed_version`（无远端版本时 `"bundled"`）、`bundled=true`、`update_available=false`；`uninstall_agent_driver()` 对内置驱动返回明确错误 |

全部 NCP 代码都在 `#[cfg(target_env = "ohos")]` 内，不影响其它平台。

> 🔑 **收益（要记住）**：因为 appspawn 是**按名字**去 HAP `libs/` 里找库的，
> **以后新增一个内置 agent 只要把 `.so` 丢进 `hap/entry/libs/arm64-v8a/` 重打 HAP（约 10 s），
> 不需要重编 60 MB 的 Rust `.so`**。

### 3.2 agent 侧（以 oracle-go 为例）

| 文件 | 改动 |
|---|---|
| `agents/drivers/<x>-go/main.go` | 把 `main()` 拆成 `main(){ runStdioAgent() }` + `runStdioAgent()`；**stdio 循环本身一字不改** |
| `agents/drivers/<x>-go/ohos_ncp.go`（新增） | `//go:build ohos_ncp` + `//export dbxAgentRun` → 调 `runStdioAgent()` |
| `agents/drivers/<x>-go/ohos_ncp_shim.c`（新增） | 导出 `Main(NativeChildProcess_Args)`：把 `fdList` 的 fd `dup2` 到 0/1；并提供 musl 用的 `dbxLoadG`/`dbxSaveG` |

### 3.3 构建工具

| 文件 | 作用 |
|---|---|
| `tools/build_agent_cshared.sh` | `sh tools/build_agent_cshared.sh oracle-go libdbx_agent_oracle.so` → 产物直接落 `hap/entry/libs/arm64-v8a/`；内含三条自检（无 IE TLS 重定位 / 导出 `Main` / NEEDED 只有 musl libc） |
| `tools/go_ohos_overlay.py` | 生成 Go 运行时补丁 overlay（不改全局 GOROOT，匹配次数≠1 就报错退出） |

## 4. Go c-shared 在 musl 上的两处运行时补丁（不打就起不来）

1. **initial-exec TLS**：linux/arm64 的 `runtime.load_g/save_g` 用 IE 模型访问 `runtime.tls_g`，
   而 musl 只给 dlopen 进来的模块分配**动态 TLS** → dlopen 直接失败
   （`Error relocating … initial-exec TLS resolves to dynamic definition`）。
   补丁改成调 C 侧 `static __thread void *dbx_go_g`（emutls，走 compiler-rt + pthread key）。
   ⚠️ 换 `-fno-emulated-tls` 或 `-linkmode=external` 都不行：OHOS 的 musl 不支持 TLSDESC，
   这正是 OHOS clang 默认 `-femulated-tls` 的原因。
2. **argc/argv 是垃圾**：`_rt0_arm64_lib` 假设加载器按 C ABI 把 argc/argv 放在 R0/R1，
   而 musl 调 `init_array` 时不传（实测 `x0=0x100000001`）→ `runtime.sysargs` 扫垃圾指针 SIGSEGV。
   补丁改成用 asm 自带骨架 `argv=["dbx-agent",NULL] envp=[NULL] auxv=[AT_NULL,0]`；
   auxv 为空时 Go 会自行回退读 `/proc/self/auxv`，真实页大小/HWCAP 不丢。

补丁点按**精确文本**匹配（当前验证于 **go1.27.1**）。Go 升级后匹配会失败并报错退出 —— 这是设计。

## 5. 本机 Go 工具链（设备 = 本机，aarch64）

```sh
# 1) 下载 aarch64 发行版（阿里云镜像可达）
curl -sL -o ~/tools/go1.27.1.linux-arm64.tar.gz \
  https://mirrors.aliyun.com/golang/go1.27.1.linux-arm64.tar.gz
python3 -c "import tarfile;tarfile.open('…tar.gz').extractall('~/tools/go1.27.1',filter='data')"

# 2) 鸿蒙上外来 ELF 必须自签名才能 exec —— 把整个工具链签一遍（68 个 ELF）
python3 spike/ncp-ref/sign_go_tree.py ~/tools/go1.27.1/go
```

其它坑：

- 🔴 **`go build` 必须带 `-buildvcs=false`**：本仓库 git 走 `git-dbx.sh` 包装
  （`GIT_CONFIG_GLOBAL` 指向工程内 gitconfig），go 的 VCS 探针直接调裸 git 会 `exit status 128`。
- 🔴 **`TMPDIR` 必须是沙箱 cache 目录**（`/data/storage/el2/base/cache`）：
  `/tmp` 只读 → cgo 写 `/tmp/cgo-gcc-input-*` 失败；指到工作区 `/storage/...` 又会让
  链接器 mmap 输出文件 `EACCES`。
- 模块下载走 `GOPROXY=https://mirrors.aliyun.com/goproxy/,direct`（实测可达）。
- `AbilityKit/native_child_process.h` **自身漏 include `<stdbool.h>`**，
  包含它之前必须先 `#include <stdbool.h>`，否则报 `unknown type name 'bool'`。

## 6. 装机前先在宿主验证（宿主就是 musl，秒级）

`spike/ncp-ref/probe/ncp_probe.c`：编译 → 签名 → 跑，验证三件事：

```
✓ dlopen 成功（IE TLS 补丁生效）
✓ 找到入口 Main
out: {"ready":true}
out: {"jsonrpc":"2.0","id":1,"result":{…capabilities…}}
```

🔴 **探针本身的设计陷阱**：`dlopen` 必须发生在 **fork 之后的子进程**里。
c-shared 库在 dlopen 时就启动 Go 运行时，fork 一个"Go 运行时已在跑"的进程会把线程/调度器
状态整份复制过去 → 子进程直接死锁（实测挂住 5 分钟不动）。appspawn 的模型正是"新进程里才 dlopen"。

## 6.1 签名工具的一个反直觉点（修正旧结论）

`binary-sign-tool` 报 `Failed to save 4K data to .codesign section` 或
`csOffset is not 4K alignment` 时，**先检查文件里是不是已经有 lld 插的 `.codesign` 占位段**：

```sh
llvm-objcopy --remove-section=.codesign <f> <f>.plain   # 先剥
binary-sign-tool sign -inFile <f>.plain -outFile <f>.signed -selfSign "1"
```

剥掉之后，**连 Go 产物（c-shared `.so`）也能签上**（`tools/sign-elf.sh` 做的就是这件事）。
此前"签名工具拒签 Go 静态 ELF"的结论不够准确——真正的障碍是那个占位段。

## 7. HAP 内 native 库压缩

`hap/hvigor/hvigor-config.json5` 里加：

```json5
"properties": { "ohos.pack.compressLevel": "standard" }   // fast|standard|ultimate
```

`.so` 在 zip 里默认是 `Stored`（完全不压缩），开这个后后端 `.so` 约 54%、每个 agent 约 75%。
⚠️ `MergeProfile` 的增量判定**没把这个属性算进输入**：改完必须清
`entry/build/default/intermediates/merge_profile`（或 `.hvigor`）再构建，否则 UP-TO-DATE 不重写
merged `module.json`，看起来"属性没生效"。

## 8. 新增一个内置驱动的配方

```sh
# 1) agent 侧：拆 main()、加 ohos_ncp.go + ohos_ncp_shim.c（照抄 oracle-go，复用同一个 shim）
# 2) 编译（产物名 = libdbx_agent_<db_type>.so）
sh tools/build_agent_cshared.sh <x>-go libdbx_agent_<key>.so
# 3) 重打 HAP（约 10 s，不用重编 Rust —— 通用探测会自动发现）
sh build.sh hap
# 4) 装机
node ~/.workbuddy/tools/hdc-bridge.js call hdc -t 127.0.0.1:44219 install -r \
  hap/entry/build/default/outputs/default/entry-default-signed.hap
```

**验收判据**（与旧判据对照）：

| | 修复前 | 修复后（期望） |
|---|---|---|
| `GET /api/agents/installed` | `oracle: installed=false` | `installed=true, bundled=true, update_available=false` |
| 连接测试 | `Permission denied (os error 13)`（0.05 s） | **驱动层的连接错误**，如 `dial tcp 127.0.0.1:1521: connect: connection refused` |

`connection refused` 是**好消息**：说明子进程起来了、`{"ready":true}` 出来了、握手过了、驱动真的去
dial 了 —— 除了"没有真库可连"，整条链路是通的。

### 8.0 先看清代价（2026-09-18 实测，以 kingbase 为样本）

| 步骤 | 命令 | 实测耗时 |
|---|---|---|
| 接 NCP 入口 | `python3 tools/add_ncp_entry.py <x>-go` | **<1s**（幂等） |
| 编 .so（含三条自检） | `sh tools/build_agent_cshared.sh <x>-go libdbx_agent_<key>.so` | **5.2s** |
| 重打 HAP | `sh build.sh hap` | **18.7s** |
| 装机 | `hdc install -r <hap>` | **1.2s** |
| 连接测试验证 | 见 §8.2 | ~5s |
| **合计** | | **≈30s／个** |

**没有 Rust 重编**（那才是 27 分钟的那一项）：`ohos_bundled_agent_library()` 是**按名字探测
HAP `libs/`** 的，加驱动只动 HAP。⚠️ 命令一律用**绝对路径** —— 本机 shell 的 `cd` 不生效，
相对路径会被解析到 `$HOME`（hdc 报 no such file）。

**真正的代价是体积**：每个 Go agent 进包约 **+2.7 MB**（kingbase 裸 .so 13.5 MB → strip+deflate
后 2.7 MB；oracle 是 28 MB → 5.2 MB）。14 个 Go agent 全铺约 **+40 MB**；而且沙箱不能 dlopen
下载来的 `.so`，**只能随包分发，没法按需下发**。

### 8.1 逐个接（oracle / kingbase 已示范）

```sh
# 1) agent 侧：脚本先验证形状（`func main() {` 唯一 + body 首行是 tab 缩进），不匹配就报错退出
python3 tools/add_ncp_entry.py <x>-go            # 也支持 --all-go
# 2) 编译（产物名 = libdbx_agent_<db_type>.so）
sh tools/build_agent_cshared.sh <x>-go libdbx_agent_<key>.so
# 3) 重打 HAP + 装机
sh build.sh hap
node /storage/Users/currentUser/.workbuddy/tools/hdc-bridge.js call hdc -t 127.0.0.1:44219 install -r \
  /storage/Users/currentUser/project/dbx-ohos/hap/entry/build/default/outputs/default/entry-default-signed.hap
```

> `ohos_ncp_shim.c` 对所有 agent **逐字节相同**（脚本直接拷贝）；`ohos_ncp.go` 也只差注释里的包名。
> 上游 14 个 Go agent 的 `main()` 首行各不相同（`configureRuntimeParallelism()` /
> `runtime := newRuntimeServer()` / `service := newServer()` …），所以脚本只"插一层包装 + 原 body 下移"，
> 不假设具体构造函数。别手工抄 —— 抄错一处就是一次 30 秒的往返。

### 8.2 验收判据

| | 修复前 | 修复后（期望） |
|---|---|---|
| `GET /api/agents/installed` | `kingbase: installed=?` | `installed=true, bundled=true, update_available=false` |
| 连接测试 | `Permission denied (os error 13)`（0.05 s） | **驱动层的连接错误**，如 `dial tcp 127.0.0.1:54321: connect: connection refused` |

`connection refused` 是**好消息**：说明子进程起来了、`{"ready":true}` 出来了、握手过了、驱动真的去
dial 了 —— 除了"没有真库可连"，整条链路是通的。

### 8.3 17 个 native 的源码形态（决定用什么工艺）

| 工艺 | 数量 | 驱动 | 备注 |
|---|---|---|---|
| **Go agent**（本配方） | **14** | **oracle ✅ kingbase ✅ hive ✅ vastbase ✅ neo4j ✅ cassandra ✅ etcd ✅ etcd2 ✅ argo ✅ xugu ✅ iotdb ✅ zookeeper ✅ rocketmq ✅ rabbitmq ✅（全部已内置）** | 机械复制，**≈30 s／个**；`tools/build_all_agents.mjs` 批量编、`tools/verify_bundled_agents.mjs` 批量验 |
| **Rust agent** | **3** | tdengine / duckdb / `sqlite-worker`（"SQLite SSH Worker"，`crates/dbx-sqlite-worker`） | 尚未接：需编 cdylib 并导出 `Main`；没有 Go 的 TLS/argv 两坑，但要自己写 fd→0/1 的 shim |

- 别名：`kyuubi` / `impala` → `libdbx_agent_hive.so`（一个产物覆盖多个连接类型，映射已在
  `ohos_bundled_agent_library()` 里）。
- 每个 Go agent 的**协议循环一字不改**：只拆入口 + 加导出。

### 8.4 批量接入的实测数据（2026-09-18 一次做完 12 个）

| 步骤 | 命令 | 实测 |
|---|---|---|
| 接入口（12 个） | `python3 tools/add_ncp_entry.py <12 个包名>` | 一秒级，全部「main() 已拆分 + 2 文件」 |
| 批量编译 | `node tools/build_all_agents.mjs` | **1m58s**（含首次模块下载），12/12 通过三条自检 |
| 重打 HAP | `sh build.sh hap` | 18.7s → **HAP 38.7 → 73.9 MB** |
| 装机 | `hdc install -r` | ~1s |
| 批量验收 | `node tools/verify_bundled_agents.mjs` | **14/14 通过**（每个都走到驱动层连接错误） |

**体积账**：14 个 agent 合计 +约 39 MB（进包后）。沙箱不能 dlopen 下载来的 `.so`，
所以**只能随包分发**——这是全量内置的硬成本，选型时要认这个数。

**两个判据坑（都踩过）**：

1. 🔴 **store key ≠ 连接用的 `db_type`**。`etcd2` 的 store key 是 `etcd2`，但连接要用
   `db_type=etcd` + `driver_profile=etcd-v2`；`rocketmq`/`rabbitmq` 归在 `db_type=mq` 下，
   靠 `driver_profile` + `externalConfig.systemKind` 区分（还要给 `extra.addresses` /
   `extra.namesrvAddr`）。直接拿 store key 当 `db_type` 会被**反序列化层**拒
   （`unknown variant`）—— 那次三个"通过"是假通过：测的根本不是驱动，是请求体。
2. ⚠️ **`rocketmq`/`rabbitmq` 的连接测试是进程内 Rust 做的**（实测测试期间没有 NCP 子进程），
   所以它们那两行**不构成"NCP agent 起来了"的证据**；真正走 agent 的 MQ 是 `kafka`
   （`mq/adapters/kafka.rs` 里 `AgentDriverClient::spawn`）。这两个 `.so` 留着是体积问题，不是功能问题。

### 8.5 Rust agent 路线（cdylib + 导出 `Main`）

Rust 比 Go 省事：**没有自带运行时**，所以不需要动 TLS 模型、也没有 `_rt0_*_lib` 拿不到
argc/argv 的问题。crate 侧只需三件小事：

1. `Cargo.toml`：`[lib] crate-type = ["cdylib", "rlib"]`（rlib 保留，桌面构建/测试不受影响）；
2. `src/ohos_ncp.rs`（各 agent 逐字节相同，等价于 Go 的 `ohos_ncp_shim.c`）：识别
   `in`/`stdin`、`out`/`stdout`（否则按顺序取前两个），先 `fcntl(F_DUPFD, 3)` 挪开再
   `dup2` 到 0/1，避免自覆盖；
3. `src/lib.rs` 里 `#[cfg(target_env = "ohos")] #[no_mangle] pub extern "C" fn Main(args)`：
   接线后 `tokio::runtime::Runtime::new()?.block_on(<原有 worker>)`。

编译：`sh tools/build_agent_rust.sh <crate目录名> <lib名> <libs内文件名>`
（内部 `cargo build --release --target aarch64-unknown-linux-ohos --lib`），自检与 Go 侧同款
（导出 `Main` / 无 TLS 重定位 / `DT_NEEDED` 合理）。

**实测**：duckdb **26m05s** —— 大头是 DuckDB 的 C++ amalgamation（clang++ 编 261+ 个 .o），
不是 Rust 本身。tdengine 也慢：纯 Rust + taos connector，但 crate 自带
`lto=true + codegen-units=1`。

> 想快可临时降级（agent 是子进程，性能不敏感）：
> `--config 'profile.release.lto="thin"' --config 'profile.release.codegen-units=16'`，
> 代价同样是该 crate 指纹作废、下次全量。

### 8.6 ⚠️ Rust agent 的**宿主侧**可能是另一条启动路径（编完 ≠ 生效）

14 个 Go agent 走通用 agent 路径（`AgentLaunchSpec` → `spawn_agent_io`），所以
**把 `.so` 丢进 `libs/` 就生效**。但 Rust 这几个不一定：

| 驱动 | 宿主侧路径 | 状态 |
|---|---|---|
| tdengine | 通用 agent 路径（`resolve_agent_launch_spec_*`） | ✅ 随包即生效（真机验证：`TDengine connection timed out after 5 seconds`） |
| **duckdb** | `db/duckdb_worker_process.rs` 的 `resolve_duckdb_driver_command()` + `new_unconnected_with_timeouts()` | ✅ **0.6.61 重做并真机打通**（补丁 0006，端到端 SQL 见 `OHOS-CHANGES.md` §15.12）。⚠️ 还要 `duckdb-sidecar` feature 是开的，否则整个文件被 cfg 裁空。0.6.15 那轮改的是 `spawn_worker_process()`，接缝在升级时整体挪走、代码全丢；2026-11-03 按下方"第二个坑"重做。判据：报错文案的来源从**宿主侧** (`DuckDB driver is not installed`) 变成**worker 内 DuckDB 引擎** (`DuckDb connection failed: IO Error: ...`) —— 后者经 JSON-RPC 回传，证明跑在子进程里 |
| **sqlite-worker** | `db/sqlite_worker.rs` 的 `WorkerIo` | ✅ **不需要接**：本 fork 里 `WorkerIo::Process` 已是**死代码**（`#[allow(dead_code)]`，只有 `WorkerIo::Ssh` 会被构造）—— SQLite worker 走 **SSH 远端执行**，本地根本不 spawn 进程，沙箱的 execve 限制不适用 |

**教训**：判定"这个 agent 能不能靠丢 `.so` 生效"之前，先确认宿主侧是否走
`resolve_agent_launch_spec_*`。判据：`grep -rn "<driver_key>" crates/dbx-core/src/db/*.rs`
—— 有专属模块就是另一条路径（要么按 duckdb 那样改道，要么像 sqlite-worker 一样
根本不是本地进程）。**别拿"编出来了"当"能用了"。**

**改道的第二个坑（duckdb 实测踩到，代价是一次 26 分钟重编）**：短路要放在**这条路径的
第一个闸门**上，不是 spawn 那一刻。duckdb 的调用链是

```
DuckDbWorkerClient::open()
  └─ resolve_duckdb_driver_command()?      ← 在这里就 Err("DuckDB driver is not installed")
       └─ (成功才) open_with_command_and_process_limit()
            └─ ensure_started_locked() → spawn_worker_process()   ← 我第一次只改了这里
```

结果：只改 spawn 完全不生效（请求在更前面就被拒了，worker 根本没机会起）。**正确做法**是
先按报错文案定位产出它的函数（`grep -rn "<那句错误>" crates/`），在那个函数里加 OHOS 短路，
并让它返回一个占位 executable（`"<lib>.so:Main"`）把控制权交给后面的 NCP 分支。

**补记（2026-11-03，0.6.61 重做时才发现）—— 第一闸门有个旁路**：

```
create_duckdb_pool()                                    dbx-core/src/connection/mod.rs:2257
  ├─ agent_manager.driver_native_path("duckdb").is_file() 且无 env 覆盖
  │     └─ open_with_executable_and_process_limit()      ← **不经过** resolve_duckdb_driver_command()
  └─ 否则 open_with_process_limit()
        └─ resolve_duckdb_driver_command()               ← 第一闸门
```

也就是说，只改第一闸门会漏掉「用户在驱动管理器里装过 duckdb」的机器 ——
`is_file()` 为真，直接把下载来的二进制交给 spawn，而它在鸿蒙上依然 execve 不了。
所以第二处改在 `new_unconnected_with_timeouts()`：**任何不以 `:Main` 结尾的路径一律归一化成
NCP 入口**。这是 `open` / `open_with_executable` / `open_with_process_limit` 四个入口的
唯一汇合点，改这里等于一次覆盖全部。

代价：`WorkerProcessState` 的两个字段类型得改（`Option<Child>` / `Option<ChildStdin>` →
`WorkerChild` 枚举 + `Box<dyn AsyncWrite>`），`spawn_stdout_reader` 要泛型化。
这一步**没法做到纯追加**，`duckdb_worker_process.rs` 因此进了 L3 删改清单（阈值 8 刚好占满）。

## 9. 与我们 JDBC 栈的关系（别误伤）

参考实现里写「JDBC/JRE 不可行」，那只适用于其环境（官方 JRE 是 glibc、沙箱 `.so` 不能 dlopen）。
**本工程的 JDBC 路线是活的**：毕昇 JDK 17（应用商店签发的 HNP）+ `align_installed_agent_jar`
自动降级，34 个 JDBC 驱动可用且已用真库验到最后一公里（`spike/diag/verify-live.mjs` 5/5）。
落地 NCP 时不要动这条路径 —— `spawn_agent_io()` 只在**有 NCP 入口**时改道，其余原样。

## 10. 待办

- **驱动页 UI（层 B）语义要跟进**：v12 的补丁把 `requires_java_runtime === false` 的行一律显示
  「驱动暂未支持」并禁用安装 —— 内置驱动恰好也是 `requires_java_runtime === false`，会**被误标**。
  判据要细化为「非 JDBC **且 未安装**」才标灰；已内置（`bundled=true`）的行走"已安装（内置）、
  禁用卸载/升级"的呈现。→ 前端产物 patch + `WEB_VERSION` bump（v13）。
- ~~按需内置更多 agent（kingbase / hive / cassandra / etcd / neo4j / vastbase / argo …）~~
  **已完成**：这 7 个都在 `libs/` 里了，当前共 17 个 native 驱动。
- ~~**duckdb 真机验证**~~ **已完成**：补丁 0006 + `libdbx_agent_duckdb.so` + `duckdb-sidecar`
  feature，端到端 SQL 通过，见 `OHOS-CHANGES.md` §15.12。
- **`kafka` / `pulsar` 仍缺 agent**：`kafka` 报 `requires an agent launch spec`，
  `pulsar` 在清单 `driverProfiles` 里根本没有（见 `DRIVER-MATRIX.md` §3）。
