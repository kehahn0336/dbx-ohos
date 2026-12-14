# 全量驱动内置（离线化）

> ## ⛔ 2026-10-20：本方案已废弃，内置包已从产物中移除
>
> **现状**：`hap/entry/src/main/resources/resfile/agents-offline.zip` 已删除，
> `backend.ets` 的 `BUNDLED_AGENTS_ENABLED = false` 关闭了全量导入，
> 应用回到「驱动按需下载 / 手动导入」。HAP 从 **508 MB 回到 85 MB**。
>
> **为什么废弃**（比"包体太大"更硬的理由）：
> 全量导入这条路径的**字节码降级从来没生效**。35 个 jar 保持 Java 21（major 65），
> 毕昇 JDK 17 只认到 61，JDBC 类驱动全部起不来，前端兜底成
> 「该驱动需要 Java 17 或更高版本，当前 Java 运行时过旧」。
> 修复（dbx 仓库 `5aae67e`，在 `import_offline_zip` 尾部补 `align_installed_agent_jar`）
> 只提交了源码、**从未重编进 `libdbx_ohos_ffi.so`**，所以 1.2.1 上架版与 1.2.2
> 两个交付包都带着这个故障。实测证据：从 1.2.1 的 `.hap` 抽出二进制重打包、
> 清空 `agents/` 重新导入后，`mongodb/agent.jar` 仍是
> `majors {50:1576, 52:231, 65:121}`。
> 而**下载安装**路径（`import_tar_zstd_driver_package`）9 月就修好并一直有效 ——
> 移除内置同时消除了这个故障。
>
> **要恢复内置**：把 `BUNDLED_AGENTS_ENABLED` 改回 `true`，重新生成离线包，
> 且**必须先在构建期把 jar 降到 major ≤61**（`spike/lower-agent-jars.mjs <in> <out> 61`
> 逐个处理 `drivers/*.jar` 再打包），否则故障原样复发。
>
> 以下为历史记录，保留供查格式约束与踩坑。

## 为什么做

应用市场驳回「问题1」：

> 应用在不联网状态下无法使用，不属于单机，但勾选了「APP为单机APP」选项，
> 不符合监管部门关于开展APP核准（APP备案）工作的相关要求。

华为官方对单机应用的定义（`developer.huawei.com/consumer/cn/doc/50130`）：

> 未通过连接公共互联网提供互联网信息服务的移动应用程序。

而第三方实操经验是认定极严——版本更新检查、崩溃上报这类网络请求都可能被判非单机。
所以要保住「单机」这个勾选（从而免于 APP 备案：域名 + 境内服务器 + ICP 备案），
就必须把运行时的联网下载全部去掉。运行时联网只剩两块：**驱动 jar 下载** 与 **JDBC 插件下载**。

## 内置了什么

| 类别 | 数量 | 体积 | 说明 |
|---|---|---|---|
| JDBC 驱动 jar | 35 | 417.3 MB | 从 `agent-registry.json` 全量取，解压后的裸 jar |
| JDBC 插件 | 1 | 9.2 MB | `dbx-jdbc-plugin-latest.zip` |
| Maven bundle | 1 | 6.3 MB | `io.prestosql:presto-jdbc:350`，离线 JDBC payload 至少需要一个 bundle |
| **离线包合计** | | **394.4 MB** | `resources/resfile/agents-offline.zip` |

**不需要内置的部分**（别重复做）：

- MySQL / PostgreSQL / SQLite / ClickHouse / Redis 等主流库 —— dbx-core 的 Rust 原生实现，
  从来不下载，也不在 `agent-registry.json` 里。
- 17 个 native agent —— 已编译成 `.so` 放进 `entry/libs/arm64-v8a/`。
- JRE —— 鸿蒙侧走设备已装的毕昇 JDK 17（`/data/service/hnp/bin/java`），不打包。

## 包体代价

| | 之前 | 现在 |
|---|---|---|
| HAP | 89 MB | **479.6 MB** |

体积高度集中在少数几个云服务/大数据包，若将来要瘦身，先动这几个：

| 驱动 | 解压后体积 |
|---|---|
| snowflake | 77.4 MB |
| spanner | 61.1 MB |
| spark | 42.0 MB |
| databricks | 38.2 MB |
| kafka | 22.8 MB |
| kylin | 20.3 MB |

这 6 个合计 261.8 MB，占全部 jar 的 63%。

## 改动清单

| 文件 | 改动 |
|---|---|
| `tools/fetch-offline-agents.mjs` | 新。下载 35 个 tar.zst + JDBC 插件。走上游 CDN（`dl.dbxio.com`），GitHub 兜底 |
| `tools/unpack-offline-agents.mjs` | 新。fzstd 解压 + tar 提取 → `dbx-agent-{db_type}.jar` |
| `tools/build-offline-package.mjs` | 新。打离线 zip（registry + jar + jdbc payload） |
| `dbx/crates/dbx-web/src/routes/agents.rs` | 新增 `import_agents_from_path`（吃本机路径） |
| `dbx/crates/dbx-web/src/lib.rs` | 注册 `POST /agents/import-offline-path` |
| `hap/.../common/dbxapi.ets` | `call()` 加超时参数；新增 `importOfflinePackage()` |
| `hap/.../common/backend.ets` | 新增 `ensureBundledAgents()`，后端起后首次启动导入一次 |
| `hap/entry/src/main/resources/resfile/` | 新。放 `agents-offline.zip` |

## 关键格式约束

改动前务必先读这几处源码，格式错了不会报"格式错"，只会静默少装几个驱动：

- `agent_offline_export.rs:347` — 包内 jar 名固定 `dbx-agent-{db_type}.jar`（**不带版本号**）
- 🔴 `agent_service.rs:3293` — **jar 必须放在 zip 的 `drivers/` 子目录下**。平铺在根目录会被
  `collect_offline_entries` 整包忽略，报错却是极具误导性的
  `"Offline package contains no drivers compatible with platform"`——跟平台毫无关系。
  （`agent_service.rs:3515` 匹配时取 `rsplit('/')` 的文件名，加子目录不影响对应关系）
- `jdbc.rs:716` — `plugin_entry` 必须等于 `jdbc/plugin.zip`
- `jdbc.rs:719` — `bundles` 不能为空，否则整个 JDBC payload 报错
- `jdbc.rs:728` — `bundle.id` 必须等于 `maven_bundle_id(coordinate)`（`:` → `_`）
- `agent_service.rs:3028` — tar.zst 内是 `agent-registry.json` + `drivers/<jar名>`，且只含 1 个 driver

## 🔴 唯一的验收判据（别信编译日志、别信 hilog）

```
GET http://127.0.0.1:38920/api/agents/installed
```

看每条的 `installed` / `bundled` / `requires_java_runtime` 字段。**设备与沙箱共享网络栈**，
所以用 `node http` 直连即可。

注意两条会让 HTTP 探针骗人的坑：

- **必须带 `/api` 前缀**：`/api/agents/installed` = 200，而 `/agents/installed` = 404。
  对不存在的 API 路径发 POST 会拿到 `405 + allow:GET,HEAD`（请求落到了静态文件服务），
  极易误读成"路由注册成了 GET"。
- 沙箱内 `hilog` / `hilog -x` / `hilog -D 0xD0B0` **恒空**，抓不到任何日志，别指望它。

### 二进制自查（比 HTTP 更早发现问题）

```sh
strings dbx/target/aarch64-unknown-linux-ohos/release/libdbx_ohos_ffi.so | grep -c '<新路由串或错误文案>'
```

务必带**阳性对照**（如 `/agents/installed` 应为 1），否则 0 可能是 strings 本身失效。

## 踩过的三个坑（都曾导致"看起来完成了，实际一个没装"）

1. **编译错包**。最终 cdylib 是 `-p dbx-ohos-ffi`（`sh build-ffi.sh`）。手写 `-p dbx-web`
   只会产出被依赖的中间库，**不会链接出 `libdbx_ohos_ffi.so`**，sync-ffi 于是照旧复制旧的。
   判据是新 .so 大小与旧的分毫不差。
2. HTTP 探针的 `/api` 前缀陷阱（见上）。
3. 离线包 jar 平铺在根目录（见「关键格式约束」）。

## 实测结果

修复前后：`/api/agents/installed` 从 **16 装 / 51 总** → **50 装 / 51 总**（JDBC 34/35 + native 16）。

## 待验证

- [ ] 断网状态下新建 JDBC 连接（如 H2）能否直接连通，不再触发下载
- [ ] 驱动页首屏不应再有 registry 拉取的 1~2s 等待
- [ ] 安装按钮在已装驱动上不再可点

## 唯一没内置的：`sqlite-worker`（SQLite SSH Worker）

native 驱动（`native.linux-aarch64`，1.2 MB 包 / 2.8 MB 可执行文件），不在那 35 个 JDBC 里。

**（2026-11-02 更正）** 早前认为"鸿蒙沙箱禁止 execve 原生可执行体"，**这个结论是错的** ——
当时测的是沙箱外路径（`/tmp`）或未签名的 ELF。**沙箱内 + 有效签名后 execve 是放行的**，
JRE 已实测跑通（见 `docs/OHOS-CHANGES.md` 第十二章）。

**离线塞进去要额外做一件事**：加进 HAP 的 ELF **必须重新签名**
（`binary-sign-tool sign -selfSign 1`），否则 `Permission denied`。
现有 16 个 native agent 全都是改造成
NCP c-shared `.so` 才能跑，见 `docs/OHOS-NCP-NOTES.md`）。要支持需走
`add_ncp_entry.py` + `build_all_agents.mjs` 那条通道。

影响面很小：**只有「SQLite over SSH」会用到**。本地 SQLite 是 dbx-core 的 Rust 原生实现，
不经任何 agent。

## 未决

**上架版本**：AI 版（1.1.2）的 AI 功能必须调用大模型 API，即使驱动全部内置，
「单机」依然不成立。若坚持免备案，应上架非 AI 版 1.1.1。
