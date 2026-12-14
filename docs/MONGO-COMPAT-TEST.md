# MongoDB 真库兼容测试（ARM64 / openEuler）

> 目的：dbx-ohos 此前从未对真 MongoDB 库端到端验证过（只有「驱动存在 + TCP 可达」的证据）。
> 韩老师的 openEuler（aarch64）服务器可作为验证机。本文件记录**实测可下载的 ARM64 构建**与验证步骤。
> 2026-09-21 建立。官方包存在性用 `curl -r 0-1` 探测（206 = 存在，403 = 不存在）。

## 1. 应用侧的两条驱动路径（源码核实）

| 档位 | `driver_profile` | 实现 | 最低服务端版本 |
|---|---|---|---|
| 自动（默认） | `mongodb` | native Rust driver（`mongodb` crate 3.8，进程内） | **4.2**（MongoDB 官方兼容表：Rust driver 不支持 4.2 以下） |
| 旧版兼容 | `mongodb-legacy` | **agent**（设备上 `MongoDB (Legacy) 0.1.66`，2.4 MB，`requires_java_runtime=true`，需毕昇 JDK 17） | 由 agent 内置驱动决定，与 Rust 驱动无关 |

自动回退：`agent_connection.rs::should_retry_mongo_with_legacy_driver()` ——
报错含 `wire version`，或握手类 IO 错误（`unexpected end of file` / `connection reset by peer` /
`broken pipe` + `server selection timeout` / `no available servers`）时，会改用 legacy agent 重试。

判据：`mongo_uses_legacy_driver()` 认 `mongodb-legacy` / `mongodb_legacy` / `legacy` 三个写法。

## 2. 实测可用的 aarch64 构建（2026-09-21 探测）

| 版本 | 构建 | URL | 状态 |
|---|---|---|---|
| 3.4.0 | arm64-ubuntu1604 | `https://fastdl.mongodb.org/linux/mongodb-linux-arm64-ubuntu1604-3.4.0.tgz` | ✅ 206 |
| 3.4.24 | arm64-ubuntu1604 | 同上换版本号 | ✅ 206 |
| 3.6.23 | arm64-ubuntu1604 | 同上 | ✅ 206 |
| 4.0.0 | arm64-ubuntu1604 | 同上 | ✅ 206 |
| 4.2.25 | aarch64-ubuntu1804 | `.../mongodb-linux-aarch64-ubuntu1804-4.2.25.tgz` | ✅ 206 |
| 4.4.29 | aarch64-rhel82 / ubuntu2004 | `.../mongodb-linux-aarch64-rhel82-4.4.29.tgz` | ✅ 206 |
| 5.0.31 | aarch64-ubuntu2004 | `.../mongodb-linux-aarch64-ubuntu2004-5.0.31.tgz` | ✅ 206（rhel82 版 403） |
| 6.0.19 | aarch64-ubuntu2204 | 同上换版本/平台 | ✅ 206 |
| 7.0.14 | aarch64-ubuntu2204 / rhel8 | 同上 | ✅ 206 |

> ⚠️ **不存在** `arm64-rhel70-3.4.0`（403）；3.4/3.6/4.0 的 ARM64 只有 **ubuntu1604** 构建，
> 因此需要 **openssl 1.0.2 运行库**（soname `libssl.so.1.0.0` / `libcrypto.so.1.0.0`）。

## 3. 建议的测试矩阵（按优先级）

| 优先级 | 服务端 | DBX 档位 | 验证什么 |
|---|---|---|---|
| P0 | 4.4.29（rhel82 构建） | 自动 | native 主路径（首次真库验证），openEuler 开箱即用 |
| P1 | 3.4.0 / 4.0.0 | 自动 → 切旧版兼容 | 老库兼容性；自动档应报 `wire version`，切档后能否连上 |
| P2 | 4.2.25 | 自动 | 边界值（兼容表标 ⊛） |
| P3 | 4.4.29 + `--auth` | 自动 | 认证路径（认证库 admin 的提示是否准） |

## 4. 安装步骤（install 一个，逐条执行）

### 4.1 环境确认
```sh
uname -m                       # 期望 aarch64
cat /etc/openEuler-release
ldd --version | head -1        # glibc：≥2.28 才能跑 rhel82 构建
```

### 4.2 方案 A：4.4.29（rhel82 构建，推荐先装）
```sh
cd /opt
curl -LO https://fastdl.mongodb.org/linux/mongodb-linux-aarch64-rhel82-4.4.29.tgz
tar zxf mongodb-linux-aarch64-rhel82-4.4.29.tgz
ln -s /opt/mongodb-linux-aarch64-rhel82-4.4.29 /opt/mongodb
ldd /opt/mongodb/bin/mongod | grep -i "not found"   # 应无输出
/opt/mongodb/bin/mongod --version
```
缺少的库用 `dnf install -y <包名>` 补（常见：`libcurl`、`openssl`）。

### 4.3 方案 B：3.4.0（需要补 openssl 1.0.2）

> ⚠️ **目录名别硬编码**：实测下载的 arm64 包，解出来目录名是 `mongodb-linux-aarch64-ubuntu1604-3.4.0`
> （包名里的 `arm64` 与目录名里的 `aarch64` 不一致）。一律用 `ls -d /opt/mongodb-linux-*` 取真实名字再建软链。
```sh
cd /opt
curl -LO https://fastdl.mongodb.org/linux/mongodb-linux-arm64-ubuntu1604-3.4.0.tgz
tar zxf mongodb-linux-arm64-ubuntu1604-3.4.0.tgz
ln -sfn "$(ls -d /opt/mongodb-linux-*-3.4.0)" /opt/mongodb34   # 目录名以 ls 为准

# openssl 1.0.2 运行库：从 Ubuntu 16.04 arm64 的 deb 里取（openEuler 的 compat-openssl10 是 .so.10，不匹配）
mkdir -p /opt/openssl10 && cd /opt/openssl10
curl -LO http://ports.ubuntu.com/pool/main/o/openssl/libssl1.0.0_1.0.2g-1ubuntu4.20_arm64.deb
ar x libssl1.0.0_1.0.2g-1ubuntu4.20_arm64.deb && tar xf data.tar.*
# 产物：/opt/openssl10/usr/lib/aarch64-linux-gnu/libssl.so.1.0.0 + libcrypto.so.1.0.0

LD_LIBRARY_PATH=/opt/openssl10/usr/lib/aarch64-linux-gnu \
  ldd /opt/mongodb34/bin/mongod | grep -i "not found"   # 应无输出
```
> 若 `ar` 不可用：`rpm` 系系统可用 `bsdtar xf` 或先装 `binutils`。

### 4.4 启动 + 放行端口
```sh
mkdir -p /data/mongodb/{data,log}

# 4.4（方式一）
/opt/mongodb/bin/mongod --dbpath /data/mongodb/data \
  --logpath /data/mongodb/log/mongod.log --bind_ip 0.0.0.0 --port 27017 --fork

# 3.4（需带 openssl1.0 库路径）
LD_LIBRARY_PATH=/opt/openssl10/usr/lib/aarch64-linux-gnu \
/opt/mongodb34/bin/mongod --dbpath /data/mongodb34/data \
  --logpath /data/mongodb34/log/mongod.log --bind_ip 0.0.0.0 --port 27017 --fork

firewall-cmd --add-port=27017/tcp --permanent && firewall-cmd --reload
ss -ltnp | grep 27017        # 确认监听在 0.0.0.0
```

### 4.5 造测试数据
```sh
# 4.4 用 mongo（4.4 自带；5.0+ 需 mongosh）
/opt/mongodb/bin/mongo --host 127.0.0.1 --port 27017
# 3.4 用同目录 bin/mongo（加 LD_LIBRARY_PATH）
> use testdb
> db.users.insertMany([{name:"a",age:1},{name:"b",age:2},{name:"c",age:3}])
> db.users.count()      # 期望 3
```

### 4.6 开认证（P3，第二轮）
```sh
> use admin
> db.createUser({user:"dbx",pwd:"dbx123456",roles:[{role:"readWriteAnyDatabase",role:"dbAdminAnyDatabase"}]})
# 重启 mongod 加 --auth；DBX 中填账号 dbx、认证库 admin
```

## 5. DBX 侧验证顺序（要记录的证据）

1. 新建连接 → 地址 `服务器IP:27017` → **自动**档 → 测试连接
   → **记下原始报错**（预期 3.4/4.0 命中 `wire version`；4.4 应成功）
2. 同一连接切 **旧版兼容** → 再测
   → 成功 = 我们支持该老版本；失败 = agent 内置驱动的边界（同样是有效结论）
3. 若报认证类错误，按表单提示把认证库设为 `admin`
4. 收集：DBX 报错原文 + `/data/mongodb/log/mongod.log` 同时段日志

## 6. 已知待办（测试后可能要做）

- 连接错误提示中文化：`wire version` / `Connection refused` / JDK 未安装（旧版兼容档依赖毕昇 JDK）
  这几类现在是英文原始报错，普通用户看不懂。
- 旧版兼容档在**未装 JDK** 的机器上会报什么，需要实测后决定提示文案。

## 7. 本机对照实验（2026-09-21，已跑通，可复现）

症状：`Failed to read startup line from agent: end of stream. agent process exited with exit status: 1`

```sh
# 1) 取官方 agent 包（sha256 与注册表一致）
curl -sL https://ghfast.top/https://github.com/t8y2/dbx/releases/download/agents-v0.2.115/dbx-agent-mongodb-0.1.66.tar.zst -o mongo-agent.tar.zst
# 2) Node 24 自带 zstd：zlib.zstdDecompressSync → 解开 tar → 取出 drivers/dbx-agent-mongodb-0.1.66.jar
# 3) 字节码降级（65→61）
node spike/agent17/vpatch-exp.mjs <绝对路径>/mongo-raw.jar <绝对路径>/mongo-patched.jar
#    → 改写 122 个 class，产物 major 分布 {"50":1576,"52":231,"61":122}
# 4) 同一 JVM 下对照运行（必须用 node spawn，不能 `timeout` 包裹 —— 见技能 ohos-java-runtime §4）
node spike/run-jar-probe.mjs mongo-raw.jar
node spike/run-jar-probe.mjs mongo-patched.jar
```

| jar | 结果 |
|---|---|
| 原始 major 65 | `UnsupportedClassVersionError: class file version 65.0 … only recognizes up to 61.0` → **exit 1** |
| 降级后 major 61 | stdout 打印 **`{"ready":true}`**（应用等的 startup line），进程持续存活 ✅ |

**结论**：这条报错的唯一含义就是「jar 字节码高于本机 JVM 能加载的版本」，与应用逻辑无关。
后端的对齐钩子 `align_installed_agent_jar()` 挂在三处安装路径（`agent_service.rs:449 / 1655 / 2965`，
提交 `d97179e` 2026-09-18），**凡在包含该提交的版本上安装的 agent 都会自动降级**；
`exit status: 1` 出现在设备上 = 那份 jar 是**该提交之前安装的**，需要「卸载→重装」触发一次对齐。

## 8. 🔴 2026-09-21 新发现：**所有 Java agent 在应用进程内都起不来**（不止 MongoDB）

现象（用户反馈起点）：MongoDB「旧版兼容」档连接报
`Failed to read startup line from agent: end of stream. agent process exited with exit status: 1`

### 8.1 已排除

| 假设 | 证据 | 结论 |
|---|---|---|
| 驱动版本太新（major 65 vs 毕昇 17=61） | 本地对照：原始 jar → `UnsupportedClassVersionError` exit 1；降级后 → `{"ready":true}` | 事实成立，但… |
| 设备上 jar 没被降级 | 设备 `agent_driver_bytes = 2,676,371`；本地用 **同款 zip 4.6.1 复刻** `write_lowered_jar` 产出 **2,676,371**（字节数完全一致） | ❌ 排除：**降级已生效** |
| 降级产物本身坏了 | 本地 `java -jar` 该产物 → `{"ready":true}` 且持续存活 | ❌ 排除 |
| mongodb 特有 | **db2 / h2 agent 同样失败**，且 h2 在 **78ms** 内即失败 | ❌ 排除：是**通用**问题 |

### 8.2 关键对照：这是**回归**

- `spike/diag/verify-live.mjs` 走的是**应用自己的 HTTP API**（`/api/connection/test`），
  它在 **2026-09-18/19 跑通过 h2 的真实数据断言**（见 DRIVER-MATRIX §23）。
- 2026-09-21 重跑：`node spike/diag/local-lab.mjs up` + `DBX_PORT=38920 node spike/diag/verify-live.mjs h2`
  → **连接失败，0.078s**。
- 期间源码未变（dbx 仓库最后提交 `260cbda` 2026-09-19），但应用**改过包名并重装**（→ com.kehahn.dbx）。
- 线索：`libdbx_ohos_ffi.so` 里**本来就有** stderr 透传与 `UnsupportedClassVersionError` 专门提示，
  但实际报错里**没有任何 stderr 内容** → JVM 是「零输出即死」。

### 8.3 头号嫌疑

应用进程域内 JVM 起不来（`execmem` / JIT 的 `mprotect(PROT_EXEC)` 被拒，或 exec 被 BinSec 拒）。
注意：**同一个 JVM 在 WorkBuddy 沙箱域里能跑**（`local-lab.mjs` 起 H2 一切正常），
说明不是 JVM 本身的问题，而是**进程域/启动方式**的差别。
历史记录（OHOS-ENV-NOTES §22.5）已证明「调用方式」能把 JVM 打进没有 `execmem` 的域。

### 8.4 下一步（已实施）

1. 加了**应用内 JVM 探针**：`POST /api/agents/java-probe` →
   在应用进程里分别跑 `java -version`、`java -XshowSettings:properties -version`、
   `/data/service/hnp/bin/java -version`，把 **stdout / stderr / 退出码 / 耗时 / PATH** 原样返回。
   一次就能区分：exec 被拒（spawn_error）/ JVM 初始化被拒（stderr 有 grsecurity 字样）/ 正常。
2. 编译后端（`sh build-ffi.sh`）→ 出新包 → 装机（需 hdc）→ 调该接口取证。
