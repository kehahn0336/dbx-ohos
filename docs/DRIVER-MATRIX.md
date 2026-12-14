# dbx 鸿蒙版 · 驱动可用性矩阵

> 实测日期 2026-09-17 首版 · **2026-09-18 §2 / §6 重写**（JVM 链路打通后，34 个驱动转可用）
> 复现：`sh spike/hosttest/run-driverprobe.sh`（内置驱动）
> 　　　`node spike/agent17/verify-install.mjs <dbType>`（另下驱动包 · 网络安装路径）
> 　　　`node spike/agent17/verify-align.mjs`（另下驱动包 · 本地导入路径）
> 原始数据：`spike/hosttest/out/driver-matrix.json`

## 0. 怎么得出这些结论的

**不要读前端清单当结论。** `crates/dbx-core/assets/database-drivers.manifest.json` 里的
81 个 `db_type` 是**选择器的 UI 清单**，跟运行时能力是两回事。

判据：让真后端去连一个**必然连不上**的地址，看报错形状——

| 报错形状 | 含义 |
|---|---|
| `Connection refused` / `I/O error` / `server selection timeout` | 驱动在，真的发起了连接 |
| `driver is not installed` / `not compiled in this build` | 产物里没有这个驱动 |
| `File does not exist` | 文件型驱动可用，只是路径没东西 |
| 参数校验（`Account ID contains invalid characters`） | 驱动在，只是我给的参数不全 |
| **`DBX-JDBC-2002` / `stage:execute`（约 30s）** | **agent 已握手并在执行 JDBC**（正常；目标地址没真库才会超时） |
| **`Permission denied (os error 13)`（0.05s，秒回）** | **产物是 native ELF，沙箱 exec 被拒** —— 结构性死路 |

两种错误的形状完全不同，不会误判。**别用"能不能连成功"当判据**——那需要有真库。

> 💡 **秒回 vs 超时**是最省事的分流判据：**0.05 秒返回 = 进程压根没拉起来**；
> **30 秒超时 = 起来了、在等网络**。

---

## 1. 可直接用（33 个）

全是原生 Rust 驱动，编在 61.6 MB 的 `.so` 里，无需任何额外组件。

### 关系型 SQL（14）
| db_type | 端口 | 能力档 |
|---|---|---|
| `mysql` | 3306 | operate |
| `postgres` | 5432 | operate |
| `sqlserver` | 1433 | operate |
| `clickhouse` | 8123 | operate |
| `doris` | 9030 | operate |
| `starrocks` | 9030 | operate |
| `manticoresearch` | 9306 | operate |
| `redshift` | 5439 | operate |
| `gaussdb` | 5432 | operate |
| `opengauss` | 5432 | operate |
| `kwdb` | 26257 | operate |
| `questdb` | 8812 | operate |
| `rqlite` | 4001 | operate |
| `turso` | 443 | operate |

### 缓存 / KV / 注册中心（3）
`redis` 6379（connect）· `nacos` 8848（connect）· `consul` 8500（connect）

### 搜索与文档（3）
`elasticsearch` 9200（connect）· `easysearch` 9200（connect）· `meilisearch` 7700（browse）

### 文档型 / 宽表（2）
`mongodb`（connect）· `hbase` 8080（operate）

### 向量库（4）
`qdrant` 6333 · `chromadb` 8000 · `milvus` 19530 · `weaviate` 8080（均 browse）

### 时序与监控（3）
`influxdb`（connect）· `influxdb3` 8181（connect）· `victoriametrics` 8428（browse）

### 文件型（1）
`sqlite`（operate）—— 本地文件走**进程内 rusqlite**（`db/sqlite.rs`，不是子进程）。
2026-09-19 之前只能读**应用沙箱内**的文件（根源是权限，不是驱动机制）；现已接上
picker 授权持久化：连接表单「选择数据库文件」走宿主 `dialog:pickFile`（前端补丁㉑，v39），
选中的文件会被 `persistPermission` + 落盘 `uri-grants.json`，启动时 `warmUp()` 激活
→ 外置 `.db` 跨重启可读（待真机确认，见 docs/OHOS-STORE-SUBMIT.md §5）

### 云托管服务（2）
`cloudflare-d1`（operate）—— 驱动在，但需要正确的 Account ID / API Token

`dynamodb`（operate）—— 纯 Rust（aws-sdk-dynamodb），走 HTTPS。
实测连无效端点时耗时 2018 ms 才超时，说明驱动确实在发请求。
根证书同样来自 `webpki-roots`，不依赖系统 CA store。

### 消息队列（2）
`mqtt`（connect）—— rumqttc，纯 Rust。支持 TCP / WebSocket、v3.1.1 与 v5、
密码与证书认证。配置存在 `external_config` 里（camelCase，`clientId` 必填）。

`mq`（connect）—— 外壳 db_type，实际走向看 `external_config.systemKind`：

| adapter | 实测 | 说明 |
|---|---|---|
| `rocketmq` | ✅ 纯 Rust 直连 NameServer | 不是 agent |
| `pulsar` | ✅ 内联 HTTP admin | 清单 `driverProfiles` 里没有它，UI 选不到 |
| `kafka` | ❌ `requires an agent launch spec` | 需外部下载的 agent 程序 |
| `rabbitmq` | ❌ 同上 | 需外部下载的 agent 程序 |


> **能力档的含义**（来自清单的 `supportLevel`）：
> `operate` 可增删改结构与数据 · `browse` 只能浏览 · `connect` 只能连接与查询 ·
> `understand` 仅元数据。**能连 ≠ 功能全**，比如 Redis / ES / Nacos 是 `connect` 档。

---

## 2. 要另下驱动包：**34 个可用 / 17 个不可用**（2026-09-18 重写）

> 本节旧版本写的是「43 个不可用」。**那个结论当时是对的、现在不对了** ——
> 断的是链路上 JVM 那一环，不是这些驱动本身。原因见 §2.1，修法见 §22（手工）与 §23（自动）。

### 2.0 先拿权威分类，别自己判

上游注册表里 `jar` 与 `native` **两个字段同时存在是常态**：17 个 native 驱动也带 `jar`，
但那是 0 字节的 `dbx-agent-xxx-legacy-placeholder.jar`。**唯一可信的是后端算出来的
`requires_java_runtime`** —— 它按**当前平台的实际产物形态**给答案，不需要人判断：

```sh
curl -s http://127.0.0.1:<port>/api/agents/installed | node -e '
let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const j=JSON.parse(s);
for(const g of [true,false])console.log(g?"== 要 Java（JDBC）":"== 不要 Java（native）",
j.filter(x=>x.requires_java_runtime===g).map(x=>x.db_type).join(" "));})'
```

实测本机返回 **34 + 17 = 51** 条（注册表随上游更新，条目数会变，别把 51/52 当常量）。

### 2.1 为什么旧结论是「43 个全不可用」

链路里 **JVM 那一环是断的**，断了两层：

1. `DBX 托管 JRE` 装不上 —— tar 符号链接 / glibc / exec 校验三重阻碍（§17）；
2. 改指 HNP 里的毕昇 17 之后，又撞上 **agent jar 是 Java 21 字节码（major 65），
   而毕昇 17 的 JVM 只认到 61** → `UnsupportedClassVersionError` → agent 起不来。

两层都修掉之后，这条路上 **34 个驱动一次性全部转可用**。

> ⚠️ 旧报错 `xxx driver is not installed. Please install it from the Driver Manager.`
> **完全不指向真相**。看到它别再怀疑「驱动没下到」—— 先确认 agent 进程能不能起来。

### 2.2 可用（36 个 · JDBC 路线）

> **2026-11-03 校正：原写 34 个，漏了 `gbase8c` 与 `transwarp`。** 源码
> `agents/drivers/*/build.gradle` 共 37 个目录，减掉 `h2-legacy`（h2 的字节码变体，
> 不产出独立 `db_type`）= **36**；与 registry 的 55 个 `db_type` 减去 19 个 native 一致。
>
> 交付形态也一并确认了：**不需要随包捆 jar**。`/api/agents/install` 在鸿蒙上是通的
> （`DBX_OHOS_POLICY` 默认 `0`），h2 实测「下载 → 解包 → class 降级 → 写盘 → JVM 拉起
> → 建表/插入/查询」全自动跑通，见 `OHOS-CHANGES.md` §15.13。

产物是 `*tar.zst` 里包的 `agent.jar`；运行时由**私有 HNP 里的 JRE 21** 拉起
（`/data/app/jre21.org/jre21_21.0.13.11022252/bin/java`，实测 `argv[0]`）。
> 早期用系统 `毕昇 17`，2026-11 起已换成自带的 JRE 21 —— 旧文档里凡是写"毕昇 17"的地方
> 都按这句理解，见 `OHOS-CHANGES.md` §15.10。
安装落盘时后端会**自动把 class 的 major 降到本机 JDK 的等级**（§23），所以上游发的是
Java 21 字节码也不影响。

| 分类 | db_type |
|---|---|
| 商业与大数据（12） | `db2` `informix` `teradata` `vertica` `exasol` `firebird` `saphana` `snowflake` `databricks` `spanner` `sqlserver-legacy` `bigquery`\* |
| 国产信创（13） | `dameng` `highgo` `uxdb` `goldendb` `gbase8a` `gbase8c` `gbase8s` `yashandb` `oscar` `iris` `oceanbase-oracle` `transwarp` `sundb`\* |
| 查询引擎 / 联邦（4） | `trino` `spark` `kylin` `databend` |
| 文档 / 缓存 / 其他（7） | `mongodb` `access` `h2` `ignite` `ignite3` `kafka` `cache` |

> \* `bigquery` / `sundb` 标 `external_driver_required`，除 agent 外还需自备 JDBC 驱动包。

✅ **`spark` 有自己的 JDBC agent**（不再共用 Hive 驱动）—— 对「HiveSQL 平台加 SparkSQL
执行能力」这条线是好消息：驱动层通了。但**通不代表能连**，还要有真实可达的
Spark ThriftServer，且 agent 的能力档（`connect` / `understand` / `query`）另行确认。

### 2.3 不可用（17 个 · native 路线）

> ⚠️ **本节已作废（2026-09-20）**：这 17 个后来全部经 NCP（c-shared .so +
> StartNativeChildProcess）救回 —— 16 个 agent .so 已内置（`verify_bundled_agents.mjs`
> 14/14 通过，oracle 真机跑通），sqlite-worker 走 SSH 远端路线。见 docs/OHOS-NCP-NOTES.md。
> 现行可用总数 ≈ **82**（native 33 + NCP 16 + JDBC 36，去重）。以下为历史记录。

这 17 个在注册表里只有 `native` 产物，且**没有 `ohos` 目标**。dbx 按
`AgentManager::current_platform()` 取包，而我们的 target `aarch64-unknown-linux-ohos`
其 `target_os == "linux"` → 拿到的是**桌面 Linux 的 ELF**，落盘后 exec 被内核拒。

| 分类 | db_type |
|---|---|
| 商业 / 信创（4） | `oracle` `kingbase` `vastbase` `xugu` |
| 图 / 时序 / 协调（7） | `neo4j` `cassandra` `tdengine` `iotdb` `etcd` `etcd2` `zookeeper` |
| 消息队列（2） | `rocketmq` `rabbitmq` |
| Hadoop / 本地文件（3） | `hive` `duckdb` `sqlite-worker` |
| 其他（1） | `argo` |

决定性实测（`node spike/agent17/verify-install.mjs kingbase`）：

| 项 | 值 | 判读 |
|---|---|---|
| 产物 | 4,718,592 B，`7f454c46` → **aarch64 静态 ELF**（Go 程序，无 `PT_INTERP`） | 不是 jar |
| 权限位 | `-rwxr-xr-x`（**可执行位是有的**） | 排除权限位问题 |
| 连接测试 | `Failed to spawn agent process …/kingbase/agent: Permission denied (os error 13)`，**0.05 s** | 进程根本没被拉起来 |
| 对照：JDBC 路线 | `DBX-JDBC-2002 / stage:execute`，**30.4 s** | 真的起来了、在跑 JDBC |

0.05 s vs 30 s 是最省事的判据：**秒回 = 进程没起来；超时 = 起来了在等网络**。

> ⚠️ 用户在商店点「安装」时 **native 驱动也能装成功**（下载 + 落盘都不报错），
> 只有到连接测试才失败。若要让用户少踩坑，应在商店里把这 17 个标灰。
> 唯一出路是 HNP 原生包（见 §17 / `ohos-hnp-native-package` 技能）。

### 2.4 驱动包里面装的是什么（「版本」有三层）

问「驱动是哪个版本」时要先分清问的是哪一层 —— 一个 `agent.jar` 里同时存在三个版本号：

| 层 | 是什么 | 从哪儿读 |
|---|---|---|
| ① **驱动包版本** | dbx 自己的 agent 发布号（`0.1.70` 这种） | `GET /api/agents/installed` 的 `version` |
| ② **JDBC 驱动本体版本** | 真正去连库的那个驱动 | jar 里的版本常量（`strings` 或字段） |
| ③ **字节码版本** | 决定要不要降级 | class 头 offset 6..7 |

实测（2026-09-18，两个 jar 都从设备回读）：

| | 达梦 `dameng` | Teradata |
|---|---|---|
| ① 驱动包 | `0.1.70`（registry 网络下载） | `0.1.0-local`（本地导入；registry 上是 `0.1.55`） |
| ② **JDBC 驱动本体** | **V8.1.5.45** · Build `2026.03.17` · r48105 · 实现 JDBC 4.0 | **20.00.00.56** |
| ③ dbx 桥接层 | 120 个 class · Java 17 | 118 个 class · Java 17 |
| ③ 第三方驱动 | `dm/jdbc/**` 474 个 · **全 Java 8** | `com/teradata/**` 488 个 · **全 Java 8** |

🔑 **需要降级的只有 dbx 自己那约 120 个 class**：第三方 JDBC 驱动本来就是 Java 8
（HikariCP 是 Java 11），全都在 17 以下 —— **换 JDK 也不影响它们**。
所以降级是精确外科手术，不是把整个 jar 重编。这也是为什么它足够安全。

两个包共用的基础依赖（同一批 34 个驱动包一致）：
`gson 2.12.1` · `HikariCP 7.0.2` · `slf4j-api 2.0.17` · `slf4j-nop 2.0.17` · `error_prone_annotations 2.36.0`

复现（`spike/agent17/`）：

```sh
node jar-versions.mjs <jar>                 # 三层总览：MANIFEST / maven 构件 / 按包的 class 版本
node classinfo.mjs <jar> <类名> [--strings]  # 单类：字段常量值（MAJOR/MINOR/…）与字符串常量
```

> 🔴 **`.class` 是大端，`.zip/.jar` 是小端。** 写解析器时混用**不会报错** ——
> 只会把 `constant_pool_count` 从 `16` 读成 `4096`，然后整段偏移漂移（已踩过一次）。

---

### 2.5 真实库验证：agent 路线到底能不能连上库（2026-09-18）

§2.2 证明的是「agent 起来了、执行到 JDBC」—— 但那时目标是 `127.0.0.1:1025`，**那里没有真库**，
超时是必然的，所以**证明不了"连上了"**。这一节补最后一公里。

复现：
```sh
node spike/diag/local-lab.mjs up      # 起本机 H2(9092) + Redis(6379)，灌演示数据
node spike/diag/verify-live.mjs       # 五个目标一起体检
```

#### 两组靶子

| 目标 | 地址 | 路线 | 结果 |
|---|---|---|---|
| MySQL 8.0.45 | `sql.loltek.net:3306` | native | ✓ `Connection successful` 4.8s |
| PostgreSQL | `sql.loltek.net:5432` | native | ✓ 3.5s（TLS） |
| ClickHouse | `play.clickhouse.com:443` | native | ✓ 0.67s |
| **H2 2.4.240** | `127.0.0.1:9092` | **agent ★** | ✓ 0.13s + **5/5 SQL 断言** |
| Redis 8.4.0 | `127.0.0.1:6379` | native | ✓ 6ms |

前三个是**公网免注册**公开库（`sql.loltek.net` 的账号/密码/库名全是 `test`，官方明说给实验用、
数据随时清空）。它们走**内置 native 驱动**，验证的是「设备出站 + 真库」这条链路 ——
有价值，但**不是我们修的 agent 路线**。

#### 为什么 H2 才是关键

`h2` 在 manifest 里 `runtimeMode=agent` —— 走 JVM + JDBC，正是我们修的那条。而且 H2 三个特性
让它成为理想靶子：

1. **自带服务端**：H2 的 jar 是「引擎 + 驱动」一体，含 `org.h2.tools.Server`
2. **jar 就在手边**：dbx 的 h2 agent 包里打包了三个版本
   （`drivers/h2-{1.4.200,2.1.214,2.4.240}.jar`），抽出来即可 —— 且就是 dbx 自己会用的那份
3. **纯 Java**：毕昇 17 直接跑

H2 上跑的 5 项断言（**只有读出正确数据才算通**）：

| 断言 | 结果 |
|---|---|
| 全表读取 | `[[1,"Han Laoshi","Beijing"],[2,"Alice","Shanghai"],[3,"Bob","Shenzhen"]]` |
| 分组聚合 | `COUNT(*) = 3` |
| 两表 JOIN | `199.5 / 88 / 520` 逐个对上 |
| 元数据 | `information_schema.tables` → 2 张表 |
| 服务端版本 | `H2VERSION() = 2.4.240`（与 jar 版本一致） |

**这把 agent 路线钉死了**：dbx → 毕昇 java 17 → 降级后的 agent jar（124 个 class 65→61）
→ H2 JDBC 驱动 → TCP → H2 引擎 → 返回正确结果。不是"执行到 JDBC 就超时"。

#### 一个关键前提：本机就是设备

hdc 走 `127.0.0.1:44219` —— **这台鸿蒙 PC 就是那台设备**。所以本机起的服务，
设备上的 dbx 连 `127.0.0.1` 就到了，不需要公网、不需要端口转发。
`local-lab.mjs` 里 H2 只监听本地（不传 `-tcpAllowOthers`）就够。

顺带：**沙箱进程能 exec HNP 里的 java**（`/data/service/hnp/bin/java` = 毕昇 17.0.13），
也能跑 HNP 里的 `redis-server`（8.4.0）。沙箱里自己落盘的 ELF 一律被拒，但 HNP 目录是
「安装器签发过的位置」，可以 —— 这就给了我们在本机起任意 Java 服务的能力。

#### 三个会骗人的点

- 🔴 **本机沙箱出站受限，别拿本机 curl 当判据**：PG / ClickHouse / MQTT 在本机全部 timeout，
  而设备侧 `telnet` 全部 `Connected`。判据只在**设备侧**成立。
- 🔴 **ClickHouse playground 要 443，不是 9440**：dbx 的 clickhouse 驱动走 HTTP 协议，
  连 9440 会回一句很明确的错：`Port 9440 is for clickhouse-client program / You must use port 443 for HTTP`。
- 🔴 **扫 `/proc` 杀进程会杀掉自己**：判据字符串（如 `h2.tools.Server`）会出现在执行这条命令的
  shell 自己的 cmdline 里 → 匹配到自己 → SIGTERM 自杀。判据里要排除 `$$`。

---

## 3. 编译期裁剪：三个已打开，实测结果（2026-09-17 晚）

> 🔴 **2026-11-03 复核：本节结论对当前 0.6.61 产物不成立。**
> 0.6.61 移植时 `dbx-ohos-ffi/Cargo.toml` 只剩 `features = ["sqlite-bundled"]`，
> 三个默认 feature 被静默裁掉，真机实测逐个确认：
>
> | db_type | 真机原话（2026-11-03，装的是 258.6MB 那版） |
> |---|---|
> | `duckdb` | `DuckDB support is not compiled in this build.` |
> | `dynamodb` | `DynamoDB support is not included in this DBX build` |
> | `mq` / `mqtt` | `Message queue admin support is not compiled in this build. Rebuild with the 'mq-admin' feat…` |
>
> 处置（2026-11-03 晚已收敛，见 `OHOS-CHANGES.md` §15.13 / §15.14）：
>
> | feature | 现状 |
> |---|---|
> | `duckdb-sidecar` | ✅ 已补回（整链空 feature，零依赖零体积），真机端到端打通 |
> | `mq-admin` | ✅ 已补回，`.so` +1.67 MB（70.5 → 72.1 MB），真机验到 CONNACK 阶段 |
> | `dynamodb` | ⏸ **可开但不开**：编译探针已通过（aws-lc-sys 本来就在图里，是误会）；不开纯属产品取舍（AWS 专有服务） |
>
> 下面的实测记录保留作历史，**读的时候先看这张表**。

原先把 `duckdb-sidecar` / `dynamodb` / `mq-admin` 关着，这几个 db_type 一律报
`not compiled in this build`。现已在 `crates/dbx-ohos-ffi/Cargo.toml` 全部打开并重编
（`.so` 从 55 MB 涨到 **61.6 MB**，全量构建 25m15s）。

**打开之后才知道：这四个的字面归类和实际可用性完全不是一回事。**

| db_type | 打开后的实测原话 | 结论 |
|---|---|---|
| `dynamodb` | `DynamoDB connection timed out (2s)`（耗时 2018 ms） | ✅ **真可用**，纯 Rust（aws-sdk），走 HTTPS |
| `mqtt` | `MQTT 连接失败（未收到 CONNACK）: I/O: Connection refused (os error 111)` | ✅ **真可用**（rumqttc，纯 Rust） |
| `mq` · `rocketmq` | `Cannot reach RocketMQ NameServer 127.0.0.1:1: Connection refused` | ✅ **真可用**，纯 Rust 直连 namesrv（**不是** agent） |
| `mq` · `pulsar` | `Pulsar admin request to /admin/v2/clusters failed: error sending request for url` | ✅ 可用（内联 HTTP）；但清单 `driverProfiles` 里没有 pulsar，UI 选不到 |
| `mq` · `kafka` | `Kafka adapter requires an agent launch spec. The Kafka agent driver is not installed or not configured.` | ❌ **需外部 agent**，与 Oracle 同类 |
| `mq` · `rabbitmq` | `RabbitMQ adapter requires an agent launch spec. …` | ❌ 同上 |
| `duckdb` | `DuckDB driver is not installed. Please install it from the Driver Manager or set DBX_DUCKDB_DRIVER_PATH.`（9-17 那版；11-03 的产物报的是 `DuckDB support is not compiled in this build`） | ⚠️ **DuckDB 不是 feature 能解决的**（见 3.1）→ 2026-11-03 改走 NCP（随包 cdylib + 宿主改道 + 补回 feature），**真机端到端通过** |

> 方法论：`mq` 是个"外壳" db_type，只探它本身只能得到一句笼统的
> `external_config is empty`。**必须拆到 `externalConfig.systemKind` 逐个探**，
> 才能把「缺驱动 / 缺 agent / 缺参数 / 真能连」四种分开。
> 同理 MQTT 的配置在 `external_config` 里（camelCase），不给就只报配置缺失。

### 3.1 DuckDB 为什么不是"打开开关"能解决的

`duckdb-sidecar` 在 `dbx-core` 里是**空 feature**（`duckdb-sidecar = []`，不拉任何依赖），
它只负责把一条"去找外部 worker 进程"的代码路径编译进来。真正的 DuckDB 在
`agents/drivers/duckdb/` —— 一个**独立的可执行文件**（`dbx-duckdb-driver`），
由 `resolve_duckdb_driver_command()` 按 `DBX_DUCKDB_DRIVER_PATH` 找到后 **spawn**。

要让它真能用，得连着做四件事：

1. **编一个 `aarch64-unknown-linux-ohos` 的 worker**。它依赖
   `duckdb = { features = ["bundled", "parquet"] }`，bundled 源码包里是 **3728 个 C++ 文件**
   （含 libpg_query 语法分析器单文件 1.7 MB、brotli、zstd、yyjson、utf8proc）。
   `libduckdb-sys/build.rs`（505 行）对目标平台**零特判**，全靠 `cc` crate 默认行为；
   而 `aarch64-unknown-linux-ohos` 不是 cc 认识的三元组，必须手工给
   `CXX_aarch64_unknown_linux_ohos` 等变量。这是**独立的一次交叉编译工程**，不是改 feature。
2. 产物必须**签名**（鸿蒙 ELF 强制代码签名，与 .so 同理），并补执行位。
3. 必须能 **exec**。实测应用数据目录挂载为
   `rw,nosuid,nodev,noatime,...`（`/proc/mounts`）—— **没有 `noexec`**，文件系统层允许；
   但 SELinux 标签与应用沙箱策略这一层**尚未实测**。
   注意：`dlopen` 数据目录里的 .so 会失败（filesDir ENOENT / cacheDir EACCES）是
   linker namespace 的限制，**exec 走内核 execve，两条路径不同，不能用前者推断后者**。
4. **分发**：把 worker 放进 HAP → 首启解到沙箱 → 设 `DBX_DUCKDB_DRIVER_PATH`（现在由 FFI 侧 `set_var`）。

**结论**：这四项里只有 DuckDB 是"打开了 feature 也不产生可用能力"的。
它跟"连外部数据库"的主线无关，要不要投入取决于是否真需要本地分析型查询。

#### 3.1.1 结论更新（2026-11-03）：不再是"可执行文件"，是 cdylib

上面四步的第 2、3 步（签名 + 补执行位 + 争取 exec）**整条作废**——那是在"必须 execve"
的前提下才需要的。现在 DuckDB worker 与其余 16 个 agent 一样走 **NCP**：
编成 `cdylib`，由 appspawn 起同身份子进程 `dlopen` 并调它导出的 `Main`，
**全程不经过 `execve`**，因此既不需要执行位，也不需要华为签名材料。
通道用一对 socketpair 顶 fd 0/1，worker 的 JSON-RPC 协议一字不改。

实际落地的东西：

| 项 | 内容 |
|---|---|
| 产物 | `libdbx_agent_duckdb.so`（29.7 MB，导出 `Main`，无 TLS 重定位） |
| 构建 | `sh tools/build_agent_rust.sh duckdb dbx_duckdb_driver libdbx_agent_duckdb.so`（冷编 26 分钟） |
| 宿主改道 | 补丁 0006：`resolve_duckdb_driver_command()` + `new_unconnected_with_timeouts()`，见 `OHOS-NCP-NOTES.md` §8.6 |
| 代价 | HAP 解压体积 +29.7 MB |

✅ **真机已验（2026-11-03 晚）**：`Connection successful` + `SELECT` 返回真实数据，文件头是 `DUCK` 魔数。
判据见 `OHOS-CHANGES.md` §15.11 末段。

### 3.2 仍然关着的一项

`sqlite-sqlcipher` —— `rusqlite/bundled-sqlcipher-vendored-openssl` 会拉一整条
vendored OpenSSL 编译链。**注意 sqlite 一旦填了密码就走加密分支**，
所以鸿蒙版目前**不支持加密的 SQLite 库**，明文库不受影响。

---

## 4. 机制类（3 个，不是独立数据库）

`jdbc` · `prestosql` · `plugin` —— 报 `Plugin driver 'jdbc' is not installed`，
属于「插件机制」而非某种数据库，依赖外部插件包，本版不可用。

---

## 5. 平台能力（这几条决定云端库能不能用）

| 探针 | 做法 | 结果 |
|---|---|---|
| **DNS 解析** | postgres → `www.baidu.com:1` | ✅ 解析成功（报的是连接超时，不是 lookup 失败）→ 可以填域名，不必只填 IP |
| **HTTPS / TLS** | elasticsearch → `https://www.baidu.com:443` | ✅ **`Connection successful`** —— TLS 握手与证书校验全通 |
| **Redis over TLS** | redis → `www.baidu.com:443` | ✅ 握手成功、收到字节（报的是 `Parse error`，即协议不匹配） |
| **出站 TCP** | 直接连外部真库 | ✅ 已由 PostgreSQL 真库直连验证通过 |
| **SSH 隧道（跳板机）** | `/api/connection/test-ssh-tunnel`，真机内网实测 | ✅ **完整可用**：认证 + 转发 + 穿透全通 → §5.1 |
| **远端 SQLite over SSH** | `sqlite-worker` 驱动（闸门已开 + 真机闭环） | ✅ **可用**：连远端 `.db` 并读出真实数据 → §5.2 |

**结论：云端数据库没有障碍。** 阿里云 RDS / MongoDB Atlas / Redis Cloud / Neon /
Supabase 这类要 TLS 的库都能连。根证书来自 `webpki-roots`（编进二进制），
**不依赖系统 CA store**，所以鸿蒙上没有 `/etc/ssl` 也不影响。

`INTERNET` 权限已在 `module.json5` 声明（normal 级，安装即授予，无需运行时申请）。

---

## 5.1 SSH 隧道：已可用（2026-09-18 实测）

**意义**：生产库一般不暴露公网，必须穿跳板机才能连。这条路之前**从没测过**（此前
34 个 JDBC 全是直连公网库），现在确认可用 —— 它作用在**传输层**，所以对全部
db_type 生效，不只是某一个驱动。

**怎么确认「SSH 栈真的在包里」**（三条独立证据）：

```sh
# ① 代码在交付的 .so 里（russh 是 dbx-core 的非可选依赖）
grep -c -a "russh" hap/entry/libs/arm64-v8a/libdbx_ohos_ffi.so          # → 54
grep -c -a "sqlite-worker-consent" hap/entry/libs/arm64-v8a/libdbx_ohos_ffi.so  # → 1

# ② 宿主装了提示网关（dbx-web 就是鸿蒙宿主，src/lib.rs:472）
grep -rn "install_web_ssh_prompt_bridge" dbx/crates/dbx-web/src/lib.rs

# ③ 运行中服务真在听（实测 HTTP 200 + `[]`）
curl http://127.0.0.1:<port>/api/ssh/prompts/pending
```

**端到端实测**（`spike/ssh-probe/verify-ssh-tunnel.mjs`，不需要真主机、不需要凭据）：
拿 `github.com:22` 当目标跑 `/api/connection/test-ssh-tunnel`，走完整握手 → 未知主机密钥
→ 提示挂进 hub → 我们从 `/api/ssh/prompts/pending` 取出并用 `/api/ssh/prompts/resolve`
回答 `accept` → 连接继续到认证层、因无凭据而失败。实测输出：

```
[提示 1] 2.668s  {"kind":"HostKeyVerify","host":"github.com","port":22,
                  "key_type":"ssh-ed25519",
                  "fingerprint":"SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU"}
           → accept 应答 HTTP 200
[结果] 3.679s  HTTP 500
  detail: SSH layer 1 failed: SSH authentication failed: "none" was rejected and
          no password, key, or ssh-agent is configured
```

这一次请求同时证明了 5 件事：**DNS 解析 ✓ / TCP 出站到 22 ✓ / SSH 版本交换与密钥协商 ✓ /
TOFU 信任提示链路（含 HTTP 应答）✓ / 失败点精确落在认证层 ✓**。
而且拿到的指纹 `SHA256:+DiY3wvv…COqU` **与 GitHub 官方公示的 Ed25519 指纹完全一致**
（已核对 docs.github.com），说明 russh 的加密实现是**真的算对了**，不是"链路通但算错"。

**判据**：认证失败（`no password, key, or ssh-agent`）＝ 前面全通；
若报 host key 相关的 `not trusted` 说明提示链路断了；若报 lookup/timeout/refused 才是网络问题。
`enable_sqlite_ssh_runtime()` **不影响**这条路径（它只关 sqlite-worker，见 §5.2）。

### 真机验证：内网 Linux 完整打通（2026-09-18）

上面那轮是"无凭据"探针，只能证明到认证层。随后拿一台真实机器（内网 `172.16.105.2`，
密码认证）做了四轮，**全部通过**：

| 轮次 | 做法 | 结果 | 证明了什么 |
|---|---|---|---|
| ① | `github.com:22`，不给凭据 | 2.668s 握手完 → 认证失败 | 加密协商正确（指纹与官方一致） |
| ② | `172.16.105.2:22`，密码认证 | **1.149s → HTTP 200 `SSH tunnel connection successful`** | 认证 + 端口转发全通 |
| ③ | 同上再跑一次 | **0.648s 成功，且不再弹主机密钥提示** | `remember` 生效、known_hosts 已落盘 |
| ④ | 经隧道连远端 `127.0.0.1:22`（用 mysql 驱动） | 0.594s → `MySQL connection failed: Input/output error: Packet is larger than max_allowed_packet` | **流量真穿过隧道到了远端服务** |

**④ 是这组里最关键的一条**——SSH 的端口转发是懒建立的，"隧道建成"不等于字节真的送到了
目标。这里 MySQL 驱动收到了远端 sshd 的 banner（`SSH-2.0-OpenSSH_…`）并拿它当 MySQL 包解析，
长度字段巨大于是报 `larger than max_allowed_packet`。**判据**：

```
转发没成功 / 目标不可达 → connection refused、channel open failure、"failed to connect"
收到「非本协议字节」   → Packet is larger than max_allowed_packet  ← 本轮的形态 = 真穿透
```

### 真库级闭环：经隧道连远端 PG 并读出数据（2026-09-18）

④ 之后又拿那台机器上真实在用的 PG 做了 A/B/C 对照（`spike/ssh-probe/verify-ssh-pg.mjs`）。
靶子就是应用里那条已保存的连接：`172.16.105.2:5432` / 用户 `hq` / 库 `testdb` / 无 TLS
（它本身是**直连、无隧道**，因为设备与它同在内网）。

| 轮次 | 连接方式 | 结果 |
|---|---|---|
| A（对照） | 直连 `127.0.0.1:5432`，**不给隧道** | ⛔ `Connection refused (os error 111)` —— 本机确实没有 PG |
| B | 同一地址 `127.0.0.1:5432`，**加一层 SSH 隧道**到 `172.16.105.2` | ✅ **0.394s `Connection successful`** |
| C | 在 B 的连接上真跑 SQL | ✅ 3/3，见下 |

```
服务端版本 → PostgreSQL 17.6 on aarch64-unknown-linux-gnu,
             compiled by gcc (GCC) 12.3.1 (openEuler 12.3.1-62.oe2403sp1), 64-bit
当前库/用户 → ["testdb", "hq"]
可见表数量 → 192
```

**A 是这组的关键**：只证明"经隧道能连"是不够的 —— 万一本机恰好也有个 PG，就成了假通过。
故意用 `127.0.0.1` 当靶子（本机只监听 6379 / 9092，没有 5432），直连必败、经隧道必成，
才能把"**字节确实走隧道**"钉死。顺带认出了远端环境：**openEuler 24.03 / aarch64**，
库里 192 张表（是真在用的库，不是空壳）。

> 也就说：这台机器的 PG 与应用里那条连接是**同一台**，设备与它同在内网，直连本来就通。
> 隧道在这里不是"能不能连"的必要条件 —— 它的价值在于**库不暴露给设备时（生产环境常态）仍能连**。

> 凭据一律不留档：本仓库只记 IP / 端口与结论，**不写账号密码**；
> 探针也是从环境变量读密码（`SSH_PROBE_PASSWORD`），不进命令行与日志。

---

## 5.2 远端 SQLite over SSH：**已打开**（2026-09-18 晚）

`sqlite-worker` 不是独立 db_type，是 `sqlite`（`runtimeMode:file`）下的托管驱动：
SQLite 是文件没有端口，要读**远端 Linux 上的 .db**，只能把一个小 worker 二进制用 SSH
送过去跑，双方走 SSH 通道的 stdin/stdout 行 JSON-RPC（`Open`/`Query`/`Backup`/`Restore`）。

### 之前为什么用不了：只有一个 `AtomicBool`

```rust
// db/sqlite_worker.rs:299
if !sqlite_ssh_runtime_enabled() {
    return Err("Remote SQLite over SSH is only available in the DBX Desktop app".to_string());
}
```

全仓只有一处调 `enable_sqlite_ssh_runtime()`：`src-tauri/src/lib.rs:1637`（桌面端），
`dbx-ohos-ffi` 从不调 → 鸿蒙上被主动关掉。**代码本身一直在包里**（consent 字符串都在 .so 里）。

🔴 **关键认知：这条路径跟 NCP / BinSec / 签名全无关系。** 那个 `exec` 发生在**远端主机**上
（`channel.exec("exec <path>")`），worker 二进制对鸿蒙来说只是**被当数据上传的字节**
（`resolve_local_worker` 把它读成 `Vec<u8>` 再 `cat` 进 SSH 通道）——
不需要本地 exec、不需要 dlopen、不需要签名。所以它**不该按 NCP 那一套去解**。

### 打开方式（已落地，子模块 `4b96d63`）

1. `crates/dbx-ohos-ffi/Cargo.toml` 加直接依赖 `dbx-core`（default-features=false；
   dbx-web 本就依赖它 → 不改 feature 并集、不额外编译任何 crate）；
2. `crates/dbx-ohos-ffi/src/lib.rs` 在 spawn 服务线程前调一次
   `enable_sqlite_ssh_runtime(env!("CARGO_PKG_VERSION"))`；
3. **构建实测只要 20 秒** —— 改动落在 `dbx-ohos-ffi` 这个小 crate 上（源码 10:56:44 →
   产物 10:57:24，验签 PASS）。26 分钟是改 `dbx-core` 的代价（lto=true +
   codegen-units=1），别把两者混为一谈、更别拿 26 分钟当所有后端改动的估算。

### 真机验证（2026-09-18 晚，远端 = openEuler aarch64）

| 探针 | 结果 | 这证明了什么 |
|---|---|---|
| 闸门开关 | `File does not exist: /tmp/test.db`（6.6s） | 该文案来自**远端 `test -f` 的输出解析**（`remote_sqlite_exists_from_output`）→ 闸门开了 + SSH 通了 + 远端命令真在执行。若报 `only available in the DBX Desktop app` 才是没生效 |
| 第二条路径 | `File does not exist: /home/user/test.db`（1.2s） | 后续尝试明显更快（商店下载只发生一次） |
| 产物落盘 | `agents/drivers/sqlite-worker/{linux-aarch64 2805304B, linux-x64 3156928B}` | 商店按**远端主机**架构供货 —— `ensure_sqlite_worker_driver_ready` 的注释写明了「selected by the remote SSH host's architecture rather than by the desktop application's platform」 |
| 上报状态 | `/api/agents/installed` 里 sqlite-worker `installed=true` | 此前是 false（`driver_native_installed` 要求两个 Linux 产物都在） |
| **读到真实数据** | ✅ 见下 | **端到端闭环** |

**最后一段（真读出远端 `.db` 的数据）已完成** —— 远端 `/tmp/dbx-probe.db`：

```
[2] 路径探测  ✅ 连通 /tmp/dbx-probe.db [2.6s] "Connection successful"
    过程中弹了一次 [提示 WorkerUploadConsent]
      dest=/home/user/.cache/dbx/sqlite-worker/session-<connId>-e5539ea3...
[3] 连接 + SQL
    连接: HTTP 200 2.1s
    ✓ sqlite 版本 → [["3.46.0"]]
    ✓ 表数量     → [[1]]
    ✓ 表清单     → [["t"]]
    ✓ SELECT * FROM t → [[1,"han"],[2,"mo"]]      ← 远端文件里的真实行
```

这一次请求把整条链路全串起来了：**SSH 认证 → 远端 `test -f` 确认文件 → 弹「上传同意」→
把 worker 二进制上传到远端 `~/.cache/dbx/sqlite-worker/` → `channel.exec` 在远端把它跑起来
→ 行 JSON-RPC 握手（`Open`）→ 执行 SQL 并回传真实数据**。
全程**本机没有 exec 任何东西**（`Permission denied (os error 13)` 一次都没出现），
正是 §5.2 开头那条"跟 NCP / BinSec 无关"的实证。

复现：`SSH_PROBE_PASSWORD=xxx node spike/ssh-probe/verify-ssh-sqlite.mjs <host> 22 <user> <远端.db路径>`
⚠️ 两个接口的成功形态不同：`/connection/test` 返回字面量 `Connection successful`，
`/connection/connect` 返回的是 **connectionId**（跑 SQL 必须用后者，否则
`/query/execute` 找不到会话）。`/query/execute` 的 `database` 字段**必填**，远程 SQLite 传空串即可。

### 设计细节备忘

- 放置模式：`dbx_sqlite_worker=session`（默认，连接完即删）/ `persist`（复用）/
  `preplaced`（远端已有则不上传）。
- 上传二进制**必须用户显式同意**（提示 kind = `WorkerUploadConsent`，同意后记进
  `sqlite-worker-consent.json`，记的是 `identity|sha256`）。
- v1 限制：不支持 SQLCipher（`password` 非空直接拒）/ loadable extensions / attached databases。
- 驱动页（webui v14）：v12 挂上去的灰底「驱动暂未支持」徽章已撤，安装按钮从
  「非 JDBC 一律禁装」改为只禁内置 → sqlite-worker 现在**能装也能卸**。

### 卸载 / 重新安装是可逆的（2026-09-18 实测）

放开按钮之后必须回答一个问题：卸载会不会误伤、装得回来吗？用
`spike/ssh-probe/verify-driver-reinstall.mjs` 跑了完整回归（连跑两轮，10 项全过）：

| 步骤 | 实测 |
|---|---|
| 卸载 | `POST /api/agents/uninstall {"dbType":"sqlite-worker"}` → 30ms `{"ok":true}`；`agents/drivers/sqlite-worker/` 整目录消失；`installed=false` |
| 未误伤 | 同级的 dameng / h2 / kingbase / teradata **一个没少** |
| 重装 | `POST /api/agents/install {"dbType":"sqlite-worker"}` → 5.2s `{"ok":true}`；两个 Linux 产物立刻回来；`installed=true` |
| 目录清单 | 与卸载前**逐字一致** |
| 功能 | 重装后再跑远端探测，仍能走到远端文件系统（`File does not exist: …`） |

原理：`uninstall_agent_driver` 先撞「内置驱动不许单独卸载」的闸
（`ohos_bundled_agent_library(db_type)` 命中就报错），sqlite-worker 不是内置 → 放行；
随后只删 `driver_jar_path` 的**父目录**（= `agents/drivers/sqlite-worker/`），
`remove_dir_all` 精确停在这一层，所以天然不会误伤别的驱动
（每个驱动一个独立子目录，见 `driver_dir()`）。

⚠️ 两个操作细节：
- 请求体字段是 **camelCase `dbType`**（用 `db_type` 会得 422 `missing field dbType`）。
- 回归脚本里第 1 步若没真的卸载成功，第 2 步的"产物回来了"会**假绿**（什么都没变
  看起来也像"装回来了"）→ 脚本已把第 2 步全部断言挂在 `uninstallHappened` 前提上。
- 观察记录：第一次跑时安装返回 200 后我立刻读到**空目录**，之后两轮都正常
  （文件在响应返回时已就位）。无法复现，暂记为"检查与写盘抢跑"，若界面操作再遇到
  "点了安装却没装上"再深挖。

---

## 5.3 驱动页「版本/大小」要等 1-2s：**上游原生行为，与鸿蒙移植无关**

（2026-09-18 归因，探针 `spike/diag/verify-registry-latency.mjs`）

**现象**：打开驱动页，Java（JDBC）驱动的版本与大小信息晚 1–2 秒才出现；
列表本身是立刻出来的。

**结论**：上游把「取 driver registry」放在了列表渲染的关键路径上 ——
`GET /api/agents/installed` 比 `installed-local` 多一句 `fetch_registry().await.ok()`，
而版本与大小**只**来自那份 registry。

**证据一：这三行在基线提交里逐字存在**（`a30bd10` = 上游 tarball 原样导入）

```sh
git show a30bd10:crates/dbx-web/src/routes/agents.rs | grep -A3 "fn list_installed_agents"
#  70  pub async fn list_installed_agents(..) {
#  71      let registry = fetch_registry().await.ok();      ← 就这一句
#  72      Ok(Json(build_agent_list(&state.app.agent_manager, registry.as_ref())))
git show a30bd10:crates/dbx-core/src/agent_service.rs | grep -n "from_secs(300)"
#  505      if ts.elapsed() < std::time::Duration::from_secs(300)   ← 内存缓存 TTL，无磁盘兜底
```

**证据二：字段来源对照**（同样 51 条）

| 字段 | `installed-local` | `installed` |
|---|---|---|
| `version` | **51/51 为空字符串** | 51/51 有值 |
| `size` | **51/51 为 0** | 51/51 有值 |
| `requires_java_runtime` / `jre_installed` | 31 条不同 | — |

`build_agent_list` 里就是 `version: remote.map(..).unwrap_or_default()`、
`size: remote.map(..).unwrap_or(0)` —— 拿不到 registry 就只有空值。
（所以首屏不但缺版本/大小，**未安装驱动的 JDK 徽标**也晚一步。）

**证据三：前端两段式加载也是上游原生的**

`DriverStoreDialog` 的 onMounted 先 `Ta(await Ke())`（快、无版本大小），
再后台 `Ua()` → `Re()` → `K()` → `Ta(await Ze())`（registry 版、慢）。
这段在**未打补丁的上游产物**里逐字一致：
`spike/webpatch/.devcheck/orig-verify/assets/DriverStoreDialog-BR2CZvOK.js`。

**我们对这条路径的改动为零**

- `crates/dbx-web/src/routes/agents.rs`：+22 行全在 `java-runtime` 模式迁移；
  `list_installed_agents` 与基线**行号一致**（70/71/72）。
- `crates/dbx-core/src/agent_service.rs`：+289 行，`registry` / `fetch_registry` /
  `REGISTRY_CACHE` **一处都没碰**。

**量化**（强制冷启动用 `POST /api/agents/invalidate-registry-cache`）

| 请求 | 冷 | 热 |
|---|---|---|
| `/api/agents/installed` | **1912 ms**（2088/1840/1807，3/3） | 105 ms |
| `/api/agents/installed-local` | 20 ms | 20 ms |

1.9s 花在 `github.com` → 302 → `release-assets.githubusercontent.com` 的
**两次 DNS + 两次 TLS** 上：registry 资产只有 **54624 B**，直取签名 URL 仅 580 ms。
**与数据量无关。**

### 与鸿蒙唯一有关的一点：触发频率，不是机制

registry 缓存**只在内存**，所以每次冷启动都必然重付这 1.9s。
桌面形态一个会话通常开很久；鸿蒙这边进程会被反复回收 / 被杀（装机、切后台、系统 reclaim），
`server.log` 里两天记到 **49 次启动**（含开发期我们自己的频繁重启）。

> 一句话：**代码问题是上游的；「在这个环境里经常撞上」是平台行为。**
> 修法（磁盘缓存 stale-while-revalidate，或宿主侧后台保活）见后续提交按需落地 —— 
> 因为与平台无关，磁盘缓存那个方案也适合直接推回上游。

---

## 6. 一句话总结

**81 个 db_type 里，33 个开箱可用**（原生 Rust，编在 `.so` 里），覆盖
MySQL / PG / SQLServer / ClickHouse / Redis / MongoDB / ES / **DynamoDB** / **MQTT** /
向量库 / 时序库 —— **日常和云上主流库都在这 33 个里**；
另有 `mq` 属"部分可用"（rocketmq / pulsar 能连，kafka / rabbitmq 要外部 agent）。

**「要另下驱动包」那条路现在也通了**：51 个里 **34 个可用（JDBC 路线）**，
包括 DB2 / Informix / Teradata / SAP HANA / Snowflake / Databricks / Trino / **Spark** /
达梦 / 瀚高 / 优炫 / 瀚高 / 人大金仓系之外的 `goldendb` `gbase8a` `gbase8s` `yashandb`
`oscar` `iris` `oceanbase-oracle` 等国产库。

**已经用真库验到最后一公里了**（见 §2.5）：agent 路线（H2 2.4.240，`runtimeMode=agent`）
跑通「毕昇 java 17 → 降级后的 agent jar → JDBC → 真库 → 读出**正确数据**」，
5/5 SQL 断言通过；公网免注册库（MySQL / PostgreSQL / ClickHouse）与本机 Redis 也全部
`Connection successful`。所以「能用」不再只是"agent 起来了"，而是**真的连上过库**。

失败的那 **17 个**成因只有一个，**是产物形态问题、不是鸿蒙的限制**：
它们的产物是**没有 `ohos` 目标的 native ELF**，dbx 按 `target_os == "linux"`
取了桌面 Linux 包 → 沙箱里 exec 被拒。JDBC 路线（jar）则完全不受影响。

所以真正要记住的平台约束只剩**两条**：

1. **沙箱** —— 本地文件型驱动（`sqlite` / `duckdb`）要落在应用沙箱里（见 §13）；
2. **可执行体** —— 沙箱里自己落盘的 ELF 一律 exec 不了，
   唯一出路是 **HNP 原生包**（见 §17）。

至于 `jdbc` / `prestosql` / `plugin` 这 3 个，是插件机制，本来就不是某种数据库。

> ⚠️ JDBC 路线有一个**前置条件**：用户得先从应用商店装一个 JDK（如 BiSheng JDK 17）。
> 鸿蒙版已去掉「DBX 托管 JRE」选项（装不上，见 §23），Java 运行时只支持
> `system` / `custom` 两种模式。
