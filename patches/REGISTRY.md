# OHOS 补丁注册表

dbx-ohos 对上游 `t8y2/dbx` 的全部改动，都登记在这里。
迁移/升级时**只信这张表**，不信记忆。

---

## 维护规则（改补丁前先读）

1. **只钉接缝，不搬逻辑。** 对上游文件的改动 ≤3 行；逻辑一律放进新文件或新 crate。
   超了就是设计错了，重做。
2. **每个上游改动点必须带标记** `// OHOS-PATCH(<id>)`（Rust 用 `//`，Toml 用 `#`）。
   带标记的行数是唯一的漂移指标 —— `tools/check-seams.sh` 靠它审计。
3. **补丁数只允许减，不允许增。** 上游自己做了某件事，就把那条删掉并在本文档留一行
   「YYYY-MM-DD 由上游 vX.Y.Z 取代」。新增一条必须写明为什么不能外挂。
4. **不用 `git rebase`、不用 `subtree`。** 上游 43 天 2509 个提交且在做 crate 重构，
   rebase 会把冲突堆成一锅；补丁栈的唯一价值是**失效可精确定位到某一条**。
5. 每次换锚点后，更新下表「最后验证」列。

---

## 总表

| id | 名称 | 目的 | 上游接缝 | 上游改动行数 | 最后验证 | 失效条件 |
|---|---|---|---|---|---|---|
| 0001 | web-lib-target | 让 `dbx-web` 能被进程内调用（鸿蒙不能 execve，只能链进来） | `crates/dbx-web/Cargo.toml`、`src/main.rs:519` | 2 | **v0.6.61 ✓ 编译通过** | 上游自己提供 lib target 或把 `serve()` 变 pub |
| 0002 | ohos-ffi-crate | C ABI 桥：ArkTS → NAPI → `libdbx_ohos_ffi.so`，内嵌 JRE 环境与本机回环 MCP 开关（`DBX_OHOS_LOCAL_MCP=1`） | 根 `Cargo.toml` members 一行 | 1 | **v0.6.61 ✓ 编译 + dlopen PASS（1.3.5）** | 上游有了 ohos 官方支持 |
| 0004 | agent-ncp-entries | 每个 agent 加 NCP 入口：`ohos_ncp.go`（`//export dbxAgentRun`）+ `ohos_ncp_shim.c`（系统入口 `Main` 把 fd dup2 到 0/1），`main` 拆成 `main`+`runStdioAgent` | `agents/drivers/*/main.go` × 14 | 14 文件 / 每处 +9 行 | **v0.6.61 ✓ 全量 15 个 Go agent 编出 .so 并装机验证** | 上游把 agent 入口也参数化（像 oracle-go 的 `runOracleAgent(in,out,err)`） |
| 0008 | agent-ncp-runtime | Rust 侧：`AgentProcess(Child\|Ncp)` 抽象 + stdio 装箱 + `spawn` 改道 + `ncp_entry` + 内嵌 JVM（`libdbx_jvm.so`）启动与内置库探测 | `crates/dbx-driver-agent/{agent_driver,agent_ncp,agent_manager,agent_service,lib}.rs` | 4 个既有文件（Backend L3） | **v0.6.61 ✓ 编译 + 真机 DM8/Oracle/H2 验证通过（1.3.5）** | 上游支持 dlopen 或允许 exec |
| 0005 | jdbc-ohos-cfg | ~~JDBC 的 cfg 判断改 `target_env = "ohos"`~~ | — | **已删除 2026-10-31** | 0.6.61 无此接缝（详见 series 注释） |
| 0006 | duckdb-host-shortcircuit | DuckDB 在鸿蒙侧走 NCP `.so` 短路，不走外部 sidecar 子进程 | `crates/dbx-drivers/src/db/duckdb_worker_process.rs` | 2 处接缝 | **v0.6.61 ✓ 编译 + 重放通过（1.3.5）** | 上游 sidecar 可配置成 in-process |
| 0007 | ohos-policy-gate | ① 发行版路径闸门（`ohos_policy.rs`，`DBX_OHOS_POLICY=1`）；② 本机回环 HTTP MCP 放行（`app_settings.rs`）；③ 单路复用 SSE（`ohos_events.rs` → `GET /api/ohos/events`，缓解 ArkWeb HTTP/1.1 6 连接池耗尽） | `dbx-web/src/main.rs`、`routes/app_settings.rs` | 2 个既有文件 + 2 个新增文件 | **v0.6.61 ✓ 编译 + 真机实测通过（1.3.5）** | 上游提供等价裁剪、本地 MCP 与 SSE 多路复用 |
| 0011 | frontend-ohos-bridge | 前端鸿蒙桥接：`__DBX_FORCE_HTTP__` 访问层切换、手机形态能力裁剪与沉浸式避让（`harmonyPhone.ts`）、导出快照禁用、MCP Web 视图、`SshHostKeyPromptDialog` 接 `dbx-web` 网关与单路 SSE 复用（`ohosEventMux.ts`） | `apps/desktop/src/` 10 个既有文件 + 2 个新增文件 | 10 个既有文件（Frontend L3 ≤ 12） | **v0.6.61 ✓ `v91-self` 真机实测通过（1.3.5）** | 上游原生支持 HarmonyOS 宿主桥 |

> 0003（platform-ohos-paths）暂缺：探针一（`cargo check -p dbx-web --no-default-features`）
> 在 v0.6.61 上 0 error 通过，`dbx-platform` 的路径/进程抽象暂时不需要改。
> 若后续编译或运行暴露路径问题，再补一条，编号占 0003。

---

## 每条补丁的详情

### 0001 web-lib-target

**为什么必须改上游文件**：`dbx-web` 只有 `[[bin]]`，进程内调用拿不到入口。

**改动**
```
crates/dbx-web/Cargo.toml         + [lib] name = "dbx_web" path = "src/lib.rs"
crates/dbx-web/src/lib.rs         + 新文件（5 行，#[path = "main.rs"] mod imp; pub use imp::serve;）
crates/dbx-web/src/main.rs        - async fn serve()  →  + pub async fn serve()   // OHOS-PATCH(0001)
```

**关键**：新版 `main()` 只剩 13 行（建 tokio runtime + `block_on(serve())`），
配置全走环境变量（`DBX_DATA_DIR` / `DBX_STATIC_DIR` / `DBX_PORT` / `DBX_BIND_ADDR`）。
所以 **0.6.15 时的 HostConfig 结构体注入整个不需要了** —— FFI 只要 set_var 再调 `serve()`。

**验证**
```
cargo check -p dbx-web
cargo check -p dbx-web --features ...   # 实际 feature 集见下方「构建口径」
```

---

### 0002 ohos-ffi-crate

**改动**
```
Cargo.toml                        members 数组加 "crates/dbx-ohos-ffi"   # OHOS-PATCH(0002)
crates/dbx-ohos-ffi/Cargo.toml    + 新 crate，cdylib，依赖 dbx-web
crates/dbx-ohos-ffi/src/lib.rs    + 新文件，7 个 C ABI 函数（照搬 0.6.15 已验证版本）
```

**ABI 是契约，不能动**：ArkTS 侧 `hap/entry/src/main/cpp` 的 NAPI 桥按这 7 个符号调用，
换上游版本时这 7 个签名必须逐字保持 —— 这样鸿蒙壳完全不用改。

```
dbx_ohos_abi_version() -> i32
dbx_ohos_server_start(data_dir, web_dir, port, extra_env_json) -> i32
dbx_ohos_server_wait_ready(timeout_ms) -> i32
dbx_ohos_server_status() -> i32
dbx_ohos_server_port() -> u16
dbx_ohos_server_error(buf, len) -> i32
dbx_ohos_server_stop(timeout_ms) -> i32
```

**验证**：`sh build.sh ffi`（里面有真实的 dlopen + dlsym + 调 abi_version 校验）

**验证结果（2026-10-30）**：debug 构建 39m33s → `libdbx_ohos_ffi.so`（1.7GB，未 strip）
→ `tools/bin/dbx-so-check` 输出 `OK dlopen` / `OK dbx_ohos_abi_version() = 1` / `PASS`。

**踩过的坑（写死在 Cargo.toml 注释里）**：不显式开 `sqlite-bundled` 时，链接报
`ld.lld: error: unable to find library -lsqlite3` —— ohos sysroot 里没有这个库。
`dbx-web` 只转发 `sqlite-sqlcipher`，所以这条直接开在 `dbx-core` 上（cargo feature 是并集）。

---

### 0004 agent-native-child-proc

**背景**：华为沙箱禁止 `execve` 外来 ELF，官方的 agent 驱动全是 `Command::new(...).spawn()`。

**做法**：agent 产物编译成「带导出 Main 的 .so」，宿主 dlopen 后在独立线程里跑，
stdin/stdout 用内存管道对接 —— 对上层的协议字节流完全一致，上层无感知。

**接缝**（v0.6.61 实测）
```
crates/dbx-driver-agent/src/agent_driver.rs:4088   agent_command(launch).spawn()   → 条件分派
crates/dbx-driver-agent/src/agent_manager.rs:1763  JRE 启动点                       → 条件分派
```
比 0.6.15 时（散在 `dbx-core` 4 个文件）集中得多。

**新增文件**（不冲突）：`crates/dbx-driver-agent/src/agent_ncp.rs`

**验证**：装一台设备，连一个走 agent 的库（Mongo / Oracle / 达梦），能出结果

---

### 0005 jdbc-ohos-cfg —— **已删除（2026-10-31）**

原本的目标：把 JDBC 的 `#[cfg(target_os = "linux")]` 改成 `target_env = "ohos"`，
理由是鸿蒙的 `target_os` 也是 `linux`，用 os 判断会误判成桌面 Linux。

0.6.61 复核结论：**接缝已经不存在了**。全仓还剩 18 处 `target_os = "linux"`，但分布是：

| 位置 | 处数 | 性质 |
|---|---|---|
| `dbx-core/src/data/table_import.rs` | 3 | 全是 `#[test]` 与测试辅助（读 `/proc/<pid>/status` 算 RSS） |
| `dbx-core/src/persistence/secret_codec.rs` | 15 | 全部挂在 `all(feature = "os-keyring", target_os = "linux")` 下，**我们没开 os-keyring** |

测试代码不进 release 产物、os-keyring 未启用 → **运行时零影响**。
另外 JDBC 驱动在 0.6.61 已改走 agent 模式（0004 的 NCP），不再依赖 cfg 分支。

删掉后 series 剩 6 条（5 条已落地 + 0006 待决策）。
⚠️ 注意：**删 0005 不会降低 L3 计数** —— 它从未落地、没有代码，只是清理了 series。

---

### 0006 duckdb-host-shortcircuit

DuckDB 的 sidecar 是独立进程，鸿蒙跑不了。改成宿主侧直接调（`.so` 已在进程内）。

**验证**：设备上打开 DuckDB 连接，`select 42` 返回

---

### 0007 ohos-policy-gate

**不是阉割代码的堆砌**，而是复用上游 `dbx-web/src/demo.rs` 的中间件模式：
按 API 路径前缀拦截，不改任何业务逻辑。

```
环境变量：DBX_OHOS_POLICY=1  开启拦截；=0 或未设 → 全功能（内测版）
拦截前缀：plugins/  jdbc/  agents/  update/  cloud-sync/
```

**价值**：同一套代码能出两个形态，不用维护两个分支：

| 形态 | 开关 | 用途 |
|---|---|---|
| 上架精简版 | `DBX_OHOS_POLICY=1` | 商店分发：不能在线装驱动/插件，不能自更新 |
| 全功能内测版 | `DBX_OHOS_POLICY=0` | 自己用/给测试用户 |

**注意**：AI 不在此列 —— 1.2.3 AI 版已上架通过，AI 是产品主线，永远保留。
但 AI 的「插件工具调用」（`ai/plugin-tools/*`）依赖插件平台，开关打开后该能力自动消失，
属于预期行为。

**验证**：`curl -X POST /api/plugins/install` 应返回 403；`/api/ai/chat` 正常

---

### 0008 agent-ncp-runtime

**解决了什么**：`agent_driver.rs` 里 `Child` 深度嵌在 6 个结构中，还带 `Deref<Target=Child>`
和 `BufWriter<ChildStdin>` / `BufReader<ChildStdout>` 的具体类型 —— 鸿蒙上要换成
appspawn 子进程 + socketpair，就绕不过这些类型。

**做法（关键是不让上层感知差异）**

```rust
pub struct AgentProcess {
    pub stdin:  Option<Box<dyn Write + Send>>,
    pub stdout: Option<Box<dyn Read + Send>>,
    pub stderr: Option<Box<dyn Read + Send>>,
    inner: AgentProcessInner,   // Child(Child) | Ncp(NcpChild)  #[cfg(ohos)]
}
```

stdio 在构造时就取出来装箱，于是 `BufWriter<Box<dyn Write + Send>>` 与
`BufWriter<ChildStdin>` 的上层用法完全一致 —— 26 处类型替换，没有一处逻辑重写。

`spawn_agent_process` 里加一道改道：`launch.ncp_entry` 有值就 `AgentProcess::spawn_ncp(entry)`。

**当前状态**：探测逻辑已补齐 —— `ohos_bundled_agent_library()`（白名单 17 个驱动 + 文件探测双保险）、
`ohos_bundle_libs_dirs()`（dladdr → /proc/self/maps → 沙箱固定路径，OnceLock 缓存）、
`resolve_agent_launch_spec_with_launch_env` 里短路成 `AgentLaunchSpec::ncp("<lib>:Main")`、
`is_driver_installed()` 把内置驱动算已安装。

**还差的一处已补齐（2026-10-30 晚）**：`agent_service::build_agent_list` 现在会上报
`bundled` 字段（`AgentDriverInfo` 加 `#[serde(default)] bundled: bool`），并且
`installed` 把内置驱动算已安装、`installed_version` 回落到 `"bundled"`、
`update_available` 对 bundled 恒 `false`。
**卸载拦截没有单独做** —— `0007` 的 policy gate 已经挡掉 `agents/` 的非 GET，
卸载请求在鸿蒙上直接 403，属于双保险里已经有一道了。

**验证**：`cargo check -p dbx-driver-agent`（ohos target，NCP 分支真被编译）9.39s；
`cargo build -p dbx-ohos-ffi` 全链 24m02s **EXIT=0**；dlopen PASS。

---

## 构建口径（feature 集）

上游 `dbx-web` 默认 feature：`duckdb-sidecar, dynamodb, mq-admin, sqlite-sqlcipher, system-fonts`。

鸿蒙侧取哪个集合，由探针二（默认全开）的结果决定，结论记在这里：

| feature | 取/舍 | 原因 |
|---|---|---|
| sqlite-bundled（dbx-core） | **必取** | ohos sysroot 无 libsqlite3，不 bundled 就链接失败（2026-10-30 实测） |
| sqlite-sqlcipher | 舍 | 拖 vendored OpenSSL，鸿蒙上风险大；1.2.x 线上也是不加密形态 |
| system-fonts | 待定 | 界面字体；探针二未跑完 |
| duckdb-sidecar | 舍（改宿主侧） | sidecar 是子进程，鸿蒙跑不了 |
| dynamodb | 待定 | 体积 vs 需求 |
| mq-admin | 待定 | 同上 |

---

## 变更日志

- 2026-10-29 立表。锚点 v0.6.61。探针一（no-default-features）0 error / 27m46s 通过。
- 2026-10-29 0001 的方案从「拆 1564 行 lib.rs」缩到「2 行」——
  因为上游已把 `serve()` 独立成函数且配置全走环境变量。
- 2026-10-30 **0001 / 0002 / 0007 落地并验证**：`sync-upstream.sh` 3 成功 0 失败，
  接缝 8 处（阈值 12）；`libdbx_ohos_ffi.so` 编译通过 + `dbx-so-check` dlopen PASS，
  导出符号正好 7 个（`nm -D | grep -c dbx_ohos_`）。
- 2026-10-30 新增 `tools/split-hunks.py` + `gen-patch.sh --hunks`：`main.rs` 同时被
  0001 和 0007 碰，按文件路径切不干净，改为按 `OHOS-PATCH(<id>)` 标记切 hunk。
  **这也是「每个上游改动点必须带标记」的第二个理由 —— 不只是审计，还是切分依据。**
- 2026-10-30 **0004 拆成 0004（agents 侧）+ 0008（Rust 侧）**。0004 已落地：15 个 Go agent
  铺上 NCP 入口（44 个文件、2736 行补丁），重放通过。编译验证 oracle-go + argo-go 两个样本：
  ✓ 无 IE TLS 重定位 / ✓ 导出 Main / ✓ NEEDED 只有 musl libc / ✓ **签名后 dlopen PASS**。
  其余 13 个构建路径完全相同（同一 shim + 同一模板 + 同一 Go overlay），只在最终出包时全量重编。
- 2026-10-30 审计口径修正：判据从「标记总数」改为「**改动的上游既有文件数**」。
  新文件里堆标记是正常的（外挂），真正该盯的是动了多少个上游文件。
  v0.6.61 实测 17 个（14 个是 agent 的 main.go 模板改动），阈值 24。
- 2026-10-30 晚 **0008 收尾**：补齐 `bundled` 上报（`AgentDriverInfo` 加字段 + 三项逻辑），
  补丁 780 行，全链 24m02s EXIT=0、dlopen PASS。
  ⚠️ **改动面已到 21 个上游文件 / 阈值 24** —— 只剩 3 个余量。再加补丁前必须先审视设计，
  不能靠调阈值糊过去。0005/0006 若各自还要动多个文件，就得先合并或重构。

---

## 2026-10-31 11:45 补丁完整度核查（0.6.61 已装机版本）

| id | 文件 | 行数 | 重放 | 编译 | 真机运行 |
|---|---|---|---|---|---|
| 0001 web-lib-target | ✓ | 66 | ✓ | ✓ | **✓** `.so` 可 dlopen，abi=1 |
| 0002 ohos-ffi-crate | ✓ | 536 | ✓ | ✓ | **✓** 导出 8 符号，server 起来 |
| 0004 agent-ncp-entries | ✓ | 2911 | ✓ | ⚠️ 仅 2 个样本 | **⚠️ HAP 内 16 个 .so（15 Go + tdengine）** |
| 0007 ohos-policy-gate | ✓ | 142 | ✓ | ✓ | **✓** 实测 agents/plugins→403、cloud-sync→422 |
| 0008 agent-ncp-runtime | ✓ | 780 | ✓ | ✓ | **⚠️ 探测逻辑从未被触发** |
| 0005 jdbc-ohos-cfg | ✗ 无文件 | — | 跳过 | — | —（0.6.61 已无此接缝，**建议删除**） |
| 0006 duckdb | ✗ 无文件 | — | 跳过 | — | —（未决策） |

重放：5 成功 / 0 失败 / 2 待实现；标记 67 处；**改上游既有文件 23 个（阈值 24）**；新增 36 个。对账通过。

⚠️ **阈值告警：23/24，只剩 1 个余量。** 再加任何改动到上游既有文件之前必须先做减法
（删 0005、合并补丁、或把改动挪进新文件）。

### 核查暴露的两个问题

**① `update/` 前缀在 0.6.61 上是空转。**
后端只有 `GET /update/check`（`main.rs:1486`），**没有任何自更新写接口** → 0007 里这条规则拦不到东西。
实测 `POST /api/update/apply` 返回 405（路径不存在/方法不符），不是 403。
留着无害（防御上游将来加），但要清楚它现在没起作用。

**② 0008 的库探测从未在运行时触发过。**
`server.log` 里没有 `[agent:ncp] bundled agent libs probe` 这条日志 —— 说明装机后**还没连过任何
agent 驱动**。也就是说 `ohos_bundled_agent_library()` 的探测链路**只在编译层面验证过，
没有真机实证**。要验它，得实际连一次 Oracle（或 Argo），然后看 server.log 是否出现该日志
+ 是否走 `AgentProcess::spawn_ncp`。

**③ 0008 的 `OHOS_BUNDLED_AGENTS` 白名单 —— 我最初的判断错了，必须纠正。**

我先按 manifest 的 `agentKey`（47 个）对比白名单（17 个），结论是「漏了 34 个」。**这个结论是错的。**

真实情况：`work/agents/drivers/` 下 54 个目录按技术形态分布：

| 形态 | 数量 | 能否编成 OHOS c-shared `.so` |
|---|---|---|
| **Go**（有 go.mod） | **15** | ✅ 能 |
| **Java**（build.gradle + src + libs） | **37** | ❌ 需要 JRE，鸿蒙上没有 |
| **Rust**（Cargo.toml：duckdb / tdengine） | **2** | ✅ 能 |

**15 + 2 = 17 —— 正好等于白名单的数量。** 所以旧白名单不是「漏了」，而是
「只列了能编的」。达梦、DB2、H2、GBase 8a… 那 37 个全是 Java agent，天生依赖 JRE。

**真正的结论**：鸿蒙上 agent 驱动天花板是 **17 个**（Go 15 + Rust 2），不是 47 个。
要突破这个天花板，只有两条路：内置 JRE（体积 +80~120MB），或者等上游出 native 版。

**改动仍然保留**（2026-10-31 已落地并验证）：删掉手写白名单，改成「按 key 拼库名 + 文件探测」。
理由不是修 bug，而是**免维护**：以后新增 Go agent 不用回来改白名单，把 .so 丢进 libs/ 就生效。

验证证据（`GET /api/agents/installed`，装的是新后端）：
```json
{"db_type":"oracle","installed":true,"bundled":true,"installed_version":"0.1.78"}
{"db_type":"argo",  "installed":true,"bundled":true,"installed_version":"0.1.5"}
```
其余 52 个 `bundled:false` —— 只有这两个 `.so` 在包里，探测如实反映。

---

## 2026-12-14 补丁完整度核查（1.3.5 / v0.6.61 当前基线）

- `tools/check-seams.sh` 拆分阈值并全部通过：**后端 L3 = `8/8`**，**前端 L3 = `10/12`**，7 条补丁全部通过 `git apply --check --reverse`。
- **0006 & 0008**：已完成内嵌 JVM（69 模块 JRE 21 + `libdbx_jvm.so`）与 NCP 全量集成并回写，37 个 Java JDBC agent 已打破此前「无 JRE」天花板。
- **0002 & 0007**：新增本机回环 Streamable HTTP MCP 托管放行（`DBX_OHOS_LOCAL_MCP=1`，默认关闭）与单路复用 SSE 端点 `GET /api/ohos/events`（`crates/dbx-web/src/ohos_events.rs`）。
- **0011（`frontend-ohos-bridge`）**：正式取代历史 `spike/webpatch/`，统一收口前端 HTTP 强制切换、手机形态适配、导出快照禁用、MCP Web 视图、`SshHostKeyPromptDialog` 网关修复与 `ohosEventMux.ts` 单路 SSE 复用（`WEB_VERSION = v91-self`）。
