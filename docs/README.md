# DBX 鸿蒙版 · 文档索引

> 🔴 **先读 `OHOS-SOLUTION.md`（总体方案，设计 SSOT）** —— 十分钟恢复全局认知：
> 分层结构、两条运行时通道、为什么这么搭、每层的验收判据。
> 下面是按任务查的细节索引。**每篇的 SSOT（单一真源）已在表中标出**。
> 最后更新：2026-11-02 23:50

## 一、我要做什么 → 看哪篇

| 我要…… | 看这篇 | 备注 |
|---|---|---|
| **弄清整体设计 / 半年后恢复记忆** | **`OHOS-SOLUTION.md`** | 设计 SSOT：分层、两条通道、取舍理由、判据 |
| 同步上游新版本 | `UPGRADE.md` + `OHOS-CHANGES.md` §9「工程流」 | 工程流 = 下次直接复刻的步骤 |
| 查"改了哪些文件、为什么" | **`OHOS-CHANGES.md`** | 改动台账，**SSOT**；每加能力加一节 |
| 让 JDBC / Java 驱动能跑 | **`OHOS-ENV-NOTES.md` §21.6** + `OHOS-CHANGES.md` §15 | 定稿配方（JRE 21 走私有 HNP） |
| 让 native 驱动（Go/Rust）能跑 | **`OHOS-NCP-NOTES.md`** | NCP（native child process），不经 execve |
| 查某个驱动的实现工艺/状态 | `DRIVER-MATRIX.md` | 17 个 native + 36 个 JDBC 的对照表 |
| 宿主桥有哪些能力 | `OHOS-HOST-BRIDGE.md`、`OHOS-BRIDGE-STATUS.md` | ArkTS 侧 `BRIDGE_METHODS` |
| 前端怎么接宿主 | `OHOS-WIRING.md`、`OHOS-CHANGES.md` §1 | 三个全局开关 + 23 项能力 |
| 上架 / 权限 / 合规 | `OHOS-STORE-SUBMIT.md`、`AGC-PERMISSION-APPLY.md`、`AI-SECURITY-ASSESSMENT.md` | ACL 是上架硬门槛 |
| 驱动 jar 怎么来 | `JDBC-DRIVER-DOWNLOAD.md`、`OFFLINE-DRIVERS.md` | 在线下载 / 离线导入 |
| 排查环境坑 | **`OHOS-ENV-NOTES.md`**（最大的一篇） | 按 §编号查，结论都带日期 |
| 同业怎么做的 | `OHOS-PEER-NOTES.md` | 别人的坑有时效，照抄前先验 |

## 二、常用命令（都要**分两次**跑，原因见 §三）

```sh
# ① 改 JRE 内容时才需要：重新生成 HNP（会打印新版本号）
sh tools/make-jre-hnp.sh

# ② 构建 + 塞 HNP（含 build.sh sync）
bash tools/build-hnp-hap.sh

# ③ 签名 + 装机（必须是另一次命令调用）
bash tools/build-hnp-hap.sh --sign-only --install
```

## 三、三条"会反复咬人"的硬约束

1. **构建与签名必须分开跑**：`build.sh sync` 会 dlopen 73MB 的 `libdbx_ohos_ffi.so`，
   之后同进程树里起 JVM 必报 `Failed to mark memory page as executable`。
2. **应用沙箱里的 ELF 一律 execve 不了**（BinSec）。要 exec 只能放 HNP（`/data/app` 私有
   或 `/data/service/hnp` 公共），放 `<dataDir>` 里 chmod 755 也没用。
3. **HNP 的六个约束缺一不可**：Java 版签名器 / 包内套 `jre/` 层 / 显式目录条目 /
   带 `libz.so.1` + `conf/` / 统一 0755 / 改内容必须提 version。详见 `OHOS-ENV-NOTES.md` §21.6。

## 四、⚠️ 已作废的旧结论（别照着做）

| 位置 | 旧结论 | 现状 |
|---|---|---|
| `OHOS-ENV-NOTES.md` §21.2~21.5 | 「HNP 三条路全撞墙，JDBC 不可用」 | **已作废**，以 §21.6 为准（HNP 通了） |
| `OHOS-NCP-NOTES.md` §1 | 「自打 HNP 需要华为证书 signMap，此路不通」 | 已更正：缺的是 **Java 版签名器**，证书用我们自己的 debug 证书即可 |
| `OHOS-PEER-NOTES.md` §A2 | 「自签 HNP 装机报 9568289」 | 已更正：9568289 源于签名器不支持 HNP + ACL 不匹配 |
| `OHOS-CHANGES.md` §12 | 「内置 JRE 已解锁 JDBC」 | 只解决了"找得到 java"，**exec 不了**；§15 才是定稿，§12 的落位逻辑退为兜底 |

## 五、一条容易混的边界

**侧载跑通 ≠ 上架可用。** debug profile 的 `allowed-acls` 已含
`ALLOW_WRITABLE_CODE_MEMORY`（JVM 能 JIT）；`app_gallery` 的 release profile 默认**不含**，
须走 `AGC-PERMISSION-APPLY.md` 单独申请。上架前务必确认 ACL 已批，
且审批期间不要提前在 `module.json5` 里声明该权限。

## 六、同步上游版本（照这个顺序）

```sh
sh tools/sync-upstream.sh v0.6.xx          # mirror fetch → work reset 到该 tag → 按 series apply -3
#   看输出：每条补丁 OK/FAIL；FAIL 会打印冲突文号
sh tools/gen-patch.sh <补丁名> <改过的路径...>   # 若冲突是"上游挪了位置"：改 work 里那几行再回写
git -C work checkout -- . && sh tools/sync-upstream.sh v0.6.xx   # 验证能干净重放
```

**三条铁律**（都是踩出来的）：

1. `work/` 每次同步会被 `reset --hard` + `clean -fd`，**只在 work/ 里改 = 下次必丢**。
   改完必须 `gen-patch.sh` 回写，否则下轮同步白做。
2. 补丁数**只许减不许增**；新增一条要在 `patches/REGISTRY.md` 说明为什么不能外挂。
3. 回写补丁时**只传这个补丁负责的路径**（`work/` 是所有补丁叠加后的状态，不传路径就分不清归属）；
   `Cargo.lock` 不进补丁。

**同步后必查**（漏了会静默退化）：

```sh
grep -c "find_hnp_java_home" work/crates/dbx-ohos-ffi/src/lib.rs   # 期望 ≥1（JRE HNP 逻辑在）
grep -c "OHOS-PATCH" work/crates/dbx-web/src/lib.rs                # 期望 >0（前端桥补丁在）
```

## 七、已知缺口（会挡同步或功能）

| 缺口 | 状态 | 说明 |
|---|---|---|
| `0006-duckdb-host-shortcircuit` | **已归位 + 真机打通（2026-11-03）** | 补丁同时改两处：第一闸门 `resolve_duckdb_driver_command()` + 旁路汇合点 `new_unconnected_with_timeouts()`；另外把 0.6.61 丢掉 `duckdb-sidecar` feature 补回（不开它整个文件被 cfg 裁空）。真机验到端到端 SQL（`SELECT` 返回真实数据），见 `OHOS-CHANGES.md` §15.12 |
| `mq-admin` feature | ✅ **已补回**（2026-11-03） | `.so` +1.67 MB（70.5 → 72.1 MB），真机验到 CONNACK 阶段，见 `OHOS-CHANGES.md` §15.14 |
| `dynamodb` feature | ⏸ 可开但不开 | 编译探针**已通过**（"aws-lc-sys 要 cmake"是误会，它本来就在图里）；不开纯属产品取舍，见 §15.14 |
| 36 个 JDBC 驱动 | 只实测 dameng（2026-11-03 复测通过：`source: jdbcAgent` + `stage: execute` 超时） | 机制相同（同一个 `agent.jar` 通路），其余未逐个验 |
| API 26 的 kernelpermission | 未触发 | HNP bin 进程不再继承 ACL 时，JVM 的 JIT 可能失败，见 `OHOS-ENV-NOTES.md` §21.6.5 |
