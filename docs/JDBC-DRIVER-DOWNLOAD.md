# JDBC 驱动的获取方式（审核说明）

> 目的：把「从 Maven 下载 JDBC 驱动」这条链路的**每一步、每个外部域名、发送了什么**讲清楚，
> 供应用市场上架审核答复使用。
> 依据：`dbx/crates/dbx-core/src/jdbc.rs`、`dbx/crates/dbx-core/src/update.rs`、
> `dbx/crates/dbx-core/src/lib.rs`、`dbx/crates/dbx-web/src/routes/jdbc.rs`（均为上游代码，本适配版未修改）。

---

## 0. 一句话结论（可直接用于答复）

> 本应用**不接入任何第三方账号体系、业务接口或统计服务，不向任何第三方传输、也不收集用户数据**。
> 仅在用户**主动**安装数据库驱动（JDBC）时，从**公共构件仓库（Maven Central）**及**上游开源项目的
> 官方发布渠道**下载公开的驱动文件（标准 HTTP GET 静态文件，无账号、无凭据、无用户标识）。
> 该下载**非必需**：应用已内置 16 个常用驱动，且支持完全离线的驱动包导入。

---

## 1. 触发时机：全部由用户操作触发，无后台轮询

| 行为 | 是否发生网络请求 |
|---|---|
| 应用冷启动 / 常驻运行 | ❌ 不发起任何 JDBC 相关请求 |
| 打开「驱动管理」页查看插件状态（`GET /jdbc/plugin/status`） | ⚠️ **会**查一次最新版本号（见 §3.1） |
| 点「安装 JDBC 插件」 | ✅ 下载插件包（§3.2） |
| 点某个驱动的「安装」（给 Maven 坐标） | ✅ 由插件内的 resolver 去 Maven 取 jar（§3.3） |
| 卸载 / 导入本地包 / 查看已装驱动列表 | ❌ 纯本地，无网络 |

> 说明：唯一「非点击触发」的是**查看插件状态时会带一次版本检查**（为了显示"有新版本"提示）。
> 该请求只取一个版本号 JSON，不带任何参数与用户信息。

---

## 2. 宏观：驱动分两类，一半根本不需要联网

| | 来源 | 数量 | 联网 |
|---|---|---|---|
| **A. 内置驱动** | 以 c-shared `.so` 随安装包分发（`libs/arm64-v8a/libdbx_agent_*.so`） | 16 个 | ❌ 不需要 |
| **B. 按需驱动（JDBC 等）** | 运行时从公共构件仓库拉取 | 其余 | ✅ 需要 |

**内置的 16 个**：oracle、kingbase、hive、vastbase、xugu、neo4j、cassandra、etcd、etcd2、
argo、iotdb、zookeeper、rocketmq、rabbitmq、tdengine、duckdb。

其中 **oracle / hive / kingbase / vastbase / xugu 属于 JDBC 类型**，已随包内置，
**用户不联网也能直接连这些库**——这是审核时最能说明"下载非必需"的证据。

---

## 3. 详细链路（B 类驱动）

### 3.1 查最新插件版本号（可选步骤，仅用于显示"是否有新版本"）

```
GET https://dl.dbxio.com/releases/latest/latest.json          ← 首选（上游项目自建 CDN）
GET https://github.com/t8y2/dbx/releases/latest/download/latest.json   ← 失败时兜底
User-Agent: dbx-update-checker
Accept-Encoding: identity
```
- 两个地址**顺序尝试**，第一个成功即止。
- 成功后再取一次 `https://api.github.com/repos/t8y2/dbx/releases/tags/v<版本>` 用于显示更新说明。
- **发送内容**：URL + 固定 User-Agent。**不发送**：设备标识、账号、连接信息、任何用户数据。
- 代码：`update.rs:51 fetch_latest_release` / `jdbc.rs:555 latest_jdbc_plugin`。

### 3.2 下载 JDBC 插件包

```
GET https://dl.dbxio.com/releases/latest/dbx-jdbc-plugin-latest.zip
GET https://github.com/t8y2/dbx/releases/latest/download/dbx-jdbc-plugin-latest.zip
User-Agent: dbx-jdbc-plugin-installer
```
- 两个地址**并发竞速**，谁先返回用谁（`lib.rs:168 race_download` → `race_download_urls`）。
- 该包内含**一个 Maven 解析器可执行文件**（`bin/dbx-maven-resolver`）和 `manifest.json`。
- 代码：`jdbc.rs:560 download_jdbc_plugin_zip_with_progress`。

### 3.3 取真正的驱动 jar（这一步才碰 Maven）

插件里那个解析器以**子进程**方式被调用，参数为 Maven 坐标与仓库地址：

```
dbx-maven-resolver resolve \
  --coordinate <group:artifact:version> \
  --local-repo <应用私有目录>/plugins/jdbc/maven-cache \
  --repo https://repo.maven.apache.org/maven2/            ← 默认仓库（Maven Central）
  [--repo <用户/调用方指定的其它仓库>]                      ← 可被覆盖，可填国内镜像
```
- **默认仓库 = `https://repo.maven.apache.org/maven2/`**（Maven Central，Apache 软件基金会运营）。
- 接口层支持通过 `repositories` 字段**替换**默认仓库（例如换成国内镜像）；
  ⚠️ 但**当前界面未暴露该输入项**，所以实际运行时用的就是默认的 Maven Central。
- 下载的 jar 缓存在应用私有目录 `maven-cache/`，并记录 sha256；重复安装不再重复下载。
- 另有 Presto 一条专用路径，直接从 Maven Central 取 `presto-jdbc-350.jar`
  （UA：`dbx-prestosql-driver-installer`）。
- 代码：`jdbc.rs:189 install_jdbc_driver_from_maven` / `jdbc.rs:255 resolve_maven_artifacts` /
  `jdbc.rs:277 install_prestosql_jdbc_driver`。

### 3.4 落盘后就地适配（纯本地）

驱动 jar 安装到应用私有目录后，会把 class 字节码的主版本号对齐到设备上可用的 JDK
（HarmonyOS 侧使用系统提供的毕昇 JDK 17 运行时），**这一步不产生任何网络请求**。

---

## 4. 外部域名清单（审核关心的关键表）

| # | 域名 | 归谁 | 用途 | 携带用户数据 |
|---|---|---|---|---|
| 1 | `repo.maven.apache.org` | **Maven Central / Apache 软件基金会**（公共构件仓库） | 下载公开的驱动 jar | ❌ |
| 2 | `dl.dbxio.com` | **上游开源项目 DBX 的官方发布 CDN** | 版本号 JSON、插件包 | ❌ |
| 3 | `github.com` | GitHub（上游项目的发布托管） | 兜底下载 | ❌ |
| 4 | `api.github.com` | GitHub | 取更新说明文本（随版本号查询） | ❌ |

> 上表中 2–4 均为**上游开源项目自有的分发渠道**，本适配版未新增任何服务，
> 也未接入任何统计、推送、登录、支付类第三方 SDK。
>
> 备注：上游代码另有 `cnb.cool/dbxio.com/dbx` 国内镜像，但**只在「检查应用更新」那条独立
> 路径上作为可选源**，调用方需显式传入 source 参数；**JDBC 驱动下载流程不使用它**
> （`jdbc.rs:557` 固定传 `DownloadSource::Official`）。

---

## 5. 传了什么 / 没传什么

**发送了**：目标 URL、固定 User-Agent 字符串（形如 `dbx-*-installer`）、`Accept-Encoding: identity`。

**没有发送**（逐项已核对）：
- 设备标识、机型、系统版本、安装 ID
- 用户账号、手机号、邮箱等任何身份信息
- 数据库连接配置、主机名、用户名、密码、查询内容、表结构、SQL 文本
- 使用行为、崩溃日志、性能数据

**没有做的事情**：
- 无埋点/统计 SDK（已检索 umeng / bugly / sentry / firebase / analytics 等，**零命中**）
- 无第三方登录、无第三方支付、无广告 SDK
- 无自动上报、无后台上传

---

## 6. 完全离线的兜底方案（三条）

1. **内置驱动**：16 个常用驱动随包分发，含 oracle / hive / kingbase / vastbase / xugu 等 JDBC 类型，**开箱即用**。
2. **本地安装插件**：`POST /jdbc/plugin/install-local` 支持从用户本机选择插件包安装，
   该路径**刻意不发起任何网络请求**（代码注释明确：`must stay fully offline`）。
3. **离线驱动包导入**：支持导入「离线包」（含 `jdbc/offline-manifest.json` + `jdbc/plugin.zip`），
   把插件与全部 jar 一次性带入，**完全不联网**即可安装驱动
   （`jdbc.rs:324 import_offline_jdbc_payload`）。

---

## 7. 审核可能追问的问题 · 备答

**Q：是否调用第三方服务/接口？**
A：不接入任何第三方业务服务。仅在用户主动安装驱动时，从**公共构件仓库 Maven Central**
（等同于 apt / npm / pip 的公开软件仓库）与**上游开源项目的官方发布渠道**下载公开的驱动文件。
这是标准 HTTP 静态文件下载，无账号、无凭据、无用户标识，不涉及任何用户数据传输。

**Q：为什么不把驱动全部内置，非要联网下载？**
A：数据库驱动数量多、体积大、各驱动对应的数据库版本各异，全量内置会使安装包体积数倍增长。
因此采用「常用驱动内置 + 其余按需安装」的业界通行做法（同类数据库客户端工具如 DBeaver、DataGrip 亦然）。
且已提供**完全离线**的安装方式（见 §6）。

**Q：应用是否在不使用时也联网？**
A：不会。JDBC 相关的网络请求全部由用户操作触发，应用不上报、不轮询、不在后台传输数据。

**Q：下载的驱动文件是否安全？**
A：全部来自公开构件仓库与上游开源项目官方渠道，安装时校验并记录 sha256 校验值。

---

## 8. 可选的加固项（尚未实施，待定）

| 项 | 收益 | 代价 |
|---|---|---|
| 给 §3.3 的默认 Maven 仓库**追加国内镜像** | 国内网络下不再依赖 `repo.maven.apache.org` | 需改 `dbx-core` 并重编（约 26 分钟） |
| 把 JDBC 插件 + 常用驱动 jar **离线包化随包分发** | 彻底不依赖任何网络 | 安装包体积增大 |

---

*本文档由代码逐行核对生成，行号对应当前仓库 HEAD。若上游代码变更，请同步复核 §3 的常量定义。*
