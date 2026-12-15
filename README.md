# dbx-ohos — NextDB (from dbx) for HarmonyOS / OpenHarmony

**中文** | [English](README.en.md)

将开源多数据库客户端 [t8y2/dbx](https://github.com/t8y2/dbx)（Rust + Vue 3，Apache-2.0）移植到 **HarmonyOS / OpenHarmony（PC、平板与手机横屏）** 的社区适配工程。应用商店发行名称为 **NextDB(from dbx)**，当前版本 **v1.3.5**（基于上游 `v0.6.61`）。

> 本仓库仅维护**补丁栈（`patches/`）、鸿蒙壳工程（`hap/`）与构建/校验工具链（`tools/`）**，不直接分叉拷贝上游全部源码；通过补丁栈可清晰审计每一处改动并在上游发版时低成本重放升级。

---

## 核心特性

- **80+ 种数据库支持**：完整保留上游 MySQL、PostgreSQL、SQLite、Redis、MongoDB、Oracle、达梦（DM8）、金仓、ClickHouse、TDengine、DuckDB、ZooKeeper、Kafka 等原生驱动与 Agent 驱动能力。
- **进程内 Rust 后端 + Native Child Process（NCP）**：
  - 鸿蒙沙箱禁止 `execve` 外来 ELF，后端 `dbx-web`（Axum）被编译为 `libdbx_ohos_ffi.so`，由 ArkTS 经 NAPI C++ 桥（`libdbxshell.so`）在进程内启动并绑定本机回环固定端口（`38920`–`38922`）。
  - 15 个 Go 驱动 + DuckDB/TDengine Rust 驱动以 NCP `.so` 方式运行；JDBC 驱动通过随包内嵌的 **JRE 21（69 模块全量）** 与 `libdbx_jvm.so` 启动器开箱即用。
- **多 SSH 隧道并发优化与完整交互**：通过单路复用 SSE（`GET /api/ohos/events`）解决 ArkWeb HTTP/1.1 同源 6 连接池耗尽问题，完整支持 SSH 首次主机指纹确认（TOFU）与 `keyboard-interactive` 二次验证。
- **本机回环 MCP（Streamable HTTP）**：支持在「设置 → MCP」按需开启本机 `/mcp` 服务（默认关闭，强制 64 位 Bearer Token 鉴权与 Host 白名单）。
- **鸿蒙多形态原生体验**：日/夜分层图标与冷启动明暗主题无缝衔接（跟随应用深浅色设置）、系统文件选择器集成、PC 自由窗口 + 手机横屏沉浸式适配。

---

## 整体架构

```text
┌─────────────────────── HAP 进程（NextDB / com.kehahn.dbx）───────────────────────┐
│                                                                                 │
│   ArkTS (Index.ets + hostbridge.ets)                                            │
│      │  1. 解包 rawfile/webui.zip → filesDir/dbx-webui/<WEB_VERSION>/           │
│      │  2. 经 NAPI 启动进程内后端（127.0.0.1:38920）                              │
│      ▼                                                                          │
│   libdbxshell.so (NAPI C++ 桥)  ──DT_NEEDED──▶  libdbx_ohos_ffi.so (Rust FFI)   │
│                                                       │                         │
│                                                       ▼                         │
│                                                 dbx_web::serve() (Axum)         │
│                                                  ├── /api/** + /api/ohos/events │
│                                                  ├── /mcp (可选本机 HTTP MCP)    │
│                                                  ├── NCP Agent (.so) / 内嵌 JRE  │
│                                                  └── ServeDir (静态 Vue 前端)    │
│                                                       ▲                         │
│   ArkWeb <Web src="http://127.0.0.1:<port>/"> ────────┘ (同源 + 宿主能力桥)      │
└─────────────────────────────────────────────────────────────────────────────────┘
```

---

## 目录结构

```text
dbx-ohos/
├── patches/                 # 对上游 t8y2/dbx 的 7 条结构化补丁 + series + REGISTRY.md
├── hap/                     # HarmonyOS / OpenHarmony 应用壳工程
│   ├── AppScope/            # 应用级配置、版本、日/夜分层图标与显示名
│   ├── build-profile.example.json5  # 签名配置模板（复制为 build-profile.json5 后填入自有证书）
│   └── entry/src/main/
│       ├── cpp/             # NAPI C++ 桥（dbx_bridge.cpp / dbx_ohos_ffi.h）
│       ├── ets/             # ArkTS 启动流程、宿主能力桥、明暗主题与安全区适配
│       └── resources/       # 图标资源与打包好的 rawfile/webui.zip
├── tools/                   # 上游同步、补丁回写、接缝审计、JRE 构建、签名与打包脚本
├── build.sh                 # 一键构建入口（ffi | sync | hap | jre | sign | install | all）
├── build-ffi.sh             # 编译 Rust FFI cdylib + dlopen 验签
├── sync-ffi.sh              # 同步 libdbx_ohos_ffi.so 进 hap/entry/libs/arm64-v8a/
├── env-ohos.sh              # OpenHarmony Rust / LLVM 交叉编译环境配置
├── MAINTENANCE.md           # 工程维护与上游升级手册
└── LICENSE                  # Apache-2.0（与上游一致）
```

---

## 快速构建指南

### 1. 环境准备

- **OpenHarmony / HarmonyOS SDK**（API 12+，含 `hvigorw` 与 native sysroot）
- **Rust 工具链**（`aarch64-unknown-linux-ohos` target，详见 `env-ohos.sh` 与 `cargo-home/config.toml`）
- **OpenJDK 21**（用于 `hap-sign-tool.jar` 签名与 JRE 模块校验）
- **签名配置**：将 `hap/build-profile.example.json5` 复制为 `hap/build-profile.json5`，并填入你自己的 HarmonyOS 调试/发布签名材料（该文件已被 `.gitignore` 忽略，不会被提交）。

### 2. 拉取上游并应用补丁栈

```sh
# 同步上游 t8y2/dbx 锚点（v0.6.61）并自动应用 patches/series 里的 7 条补丁
sh tools/sync-upstream.sh v0.6.61

# 审计补丁接缝（后端 L3 ≤ 8，前端 L3 ≤ 12）
sh tools/check-seams.sh
```

### 3. 编译后端、前端与打包

```sh
# 1) 编译 Rust 进程内后端并同步到 HAP
sh build.sh ffi
sh build.sh sync

# 2) 构建前端并打入 rawfile/webui.zip（如修改前端请同步递增 backend.ets 的 WEB_VERSION）
sh tools/build-frontend.sh
python3 tools/pack-webui.py dist-frontend hap/entry/src/main/resources/rawfile/webui.zip

# 3) 构建可侧载的 JRE 完整版 HAP 并装机
rm -rf hap/entry/build
bash tools/build-jre-hap.sh
hdc install -r .tmp/jre-hap/dbx-jre-signed.hap

# 4) 构建 AGC 发布签名 .app 包（需在 build-profile.json5 配置 release 证书）
rm -rf hap/entry/build hap/build
bash tools/build-release-app.sh
```

更多工程规则与上游升级步骤见 [MAINTENANCE.md](MAINTENANCE.md) 和 [patches/REGISTRY.md](patches/REGISTRY.md)。

---

## 致谢与开源协议

- 上游项目：[t8y2/dbx](https://github.com/t8y2/dbx) — 感谢上游作者与社区打造了优秀的开源多数据库客户端。
- 本项目遵循与上游一致的 **Apache License 2.0**（详见 [LICENSE](LICENSE)）。
