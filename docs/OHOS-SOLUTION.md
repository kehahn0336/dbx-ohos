# dbx 鸿蒙版 · 总体方案（设计 SSOT）

> **这篇回答「整套东西怎么搭起来的、为什么这么搭」**，是设计层的单一真源。
> 别处只查细节，不要在这里找操作步骤：
>
> | 你想知道 | 去哪 |
> |---|---|
> | 改了哪些文件、为什么改 | `OHOS-CHANGES.md`（改动台账） |
> | 某个报错怎么解、踩过什么坑 | `OHOS-ENV-NOTES.md`（按 § 编号） |
> | native 驱动（Go/Rust）怎么接 | `OHOS-NCP-NOTES.md` |
> | 某驱动到底能不能用 | `DRIVER-MATRIX.md`（有实测口径） |
> | 文档总入口 | `README.md` |
>
> 最后更新：2026-11-05（**运行时通道改为「全部走 NCP + 内嵌 JVM」，HNP 已废弃**）

---

## 0. 一页速览

鸿蒙版 = **上游 dbx（Rust 后端 + Vue 前端）原封不动** ＋ **补丁栈** ＋ **一层自有宿主（ArkTS）**
＋ **一层自有 FFI 桥（Rust）** ＋ **随包分发的运行时（agent `.so` + 内嵌 JRE）**。

| 层 | 是什么 | 谁的代码 | 升级时要不要改 |
|---|---|---|---|
| ① 上游 | dbx 的 Rust + Vue | 上游 | 换 tag 即可 |
| ② 补丁栈 | `patches/series` | 我们的 diff | 重放；冲突才动 |
| ③ FFI 桥 | `crates/dbx-ohos-ffi`（补丁 0002 生成） | 自有 | 不动 |
| ④ ArkTS 宿主 | `hap/entry/src/main/ets/**` | 自有 | 不动 |
| ⑤ 运行时资源 | agent `.so`、JRE 树（`libs/…/jre`）、`libdbx_jvm.so` | 自有打包 | 不常动 |

**三条不可变约束**（整个方案都是被它们逼出来的）：

1. **沙箱里的 ELF 一律 `execve` 不了**（BinSec 二进制管控，chmod 755 也没用）。
   而且**应用数据目录是 noexec**：`mmap(PROT_EXEC)` 直接 `EACCES 13`，连 `dlopen` 都不行。
   → 原生代码**只能**以「HAP `libs/` 里的 `.so` + NCP dlopen」的形式存在。
2. **上游代码不能大改**，只能打补丁。→ 所有适配集中在补丁栈 + 两个自有 crate。
3. **`work/` 每次同步上游都会被 `reset --hard`**。→ 只在 `work/` 里改 = 下次必丢，必须 `gen-patch.sh` 回写。

---

## 1. 为什么要这样一个结构

上游 dbx 是 **Tauri 桌面应用**：Rust 后端 + WebView 前端，靠 Tauri IPC 通信，靠 `Command::new()` 拉子进程跑驱动 agent。

鸿蒙上没有 Tauri，也不允许随便 `execve`。所以要做三次"翻译"：

| 上游形态 | 鸿蒙上怎么落地 | 落点 |
|---|---|---|
| Tauri IPC（`invoke`） | 全局注入 `window.__TAURI_INTERNALS__` + `__DBX_FORCE_HTTP__`，调用路由到宿主桥 | ArkTS `hostbridge.ets` |
| WebView 外壳 | ArkWeb 加载本地解包的 `webui.zip` | `backend.ets`（解包到 `dbx-webui/v<N>`） |
| `Command::new(agent)` 拉子进程 | 统一改道 **NCP**（见 §2） | `patches/0008` + `patches/0004` |

**关键取舍**：不去改上游的调用习惯，而是**在宿主侧把缺失的能力补齐**。这样上游升级时补丁重放即可。

---

## 2. 运行时通道：一条机制，四种载体

**所有**执行类运行时都走同一条机制 —— `OH_Ability_StartNativeChildProcess`
（appspawn 起同身份子进程，`dlopen` HAP `libs/` 里的 `.so`，调用其导出的入口函数）。
区别只在「载的是什么」。

```
                          ┌─────────────────────────────────────────────┐
 上游 dbx 后端            │  AgentLaunchSpec                            │
 (libdbx_ohos_ffi.so)     │   ├─ ncp_entry = libdbx_agent_<k>.so:Main   │──┐
                          │   └─ ncp_entry = libdbx_jvm.so:Main        │──┤
                          └─────────────────────────────────────────────┘  │
                                                                          │
     OH_Ability_StartNativeChildProcess(entry, entryParams, fdList=[socketpair])
                                                                          │
                    ┌─────────────────────────────────────────────────────┘
                    ▼
        appspawn 子进程（与应用同身份）
          ├─ dlopen(<HAP>/libs/arm64/<name>.so)
          ├─ dlsym("Main")  ← 入口签名固定为 void Main(NativeChildProcess_Args)
          ├─ 把 fdList 里的 fd dup2 到 0/1（子进程不继承父进程 stdio）
          └─ 跑各自逻辑
```

### 载体一览（这张表是"当前架构"的全貌）

| # | 载体 | 进包位置 | 入口 | 干什么 | 实测 |
|---|---|---|---|---|---|
| A | `libdbx_agent_<k>.so`（16 个） | `libs/arm64-v8a/` | `Main` | 内置 Go agent，直连数据库 | ✅ zookeeper：`No reachable ZooKeeper server within 2000ms` |
| B | `libdbx_agent_duckdb.so` | 同上 | `Main` | DuckDB 本地分析 worker | ✅ duckdb：`Connection successful` |
| C | `libdbx_jvm.so` + `jre/` | `libs/arm64-v8a/`（`jre/` 是整棵树） | `Main` | **进程内嵌 JVM 21**，跑 JDBC agent jar | ✅ mongodb：`status=running protocol_mode=legacy` |
| D | 上游 Rust 代码（native） | — | — | MySQL/PostgreSQL/Redis 等直连 | ✅ mysql：`Connection refused (os error 111)` |
| E | 上游 Rust 代码（file） | — | — | SQLite 本地文件 | ✅ sqlite：`Connection successful` |

A/B/C **共用同一条 NCP 机制**，`entry_params` 也共用同一种文本协议（C 才真正解析它，
A/B 的 shim 只读 `fdList`、忽略 `entryParams`，所以统一传不会有副作用）。

### ⚠️ 设备形态决定能不能用：手机没有 NCP

**手机不允许三方应用创建子进程。** 官方 `faqs-ability-34`：

> 三方应用的 UIAbility 不支持多进程运行……**手机设备上的 UIAbility 均运行在单个进程中，不包含子进程。**

代码里的表现就是 `OH_Ability_StartNativeChildProcess` 返回
**`16010004 = NCP_ERR_MULTI_PROCESS_DISABLED`**（见 `native_child_process.h` 枚举）。

实测（SGT-AL10 / 7.0.0.111 SP12C00E111R3P3）：

| 载体 | 手机 | 平板 / 2in1 |
|---|---|---|
| D 原生直连（mysql） | ✅ `Connection refused (os error 111)` | ✅ |
| E 文件型（sqlite） | ✅ `Connection successful` | ✅ |
| B NCP worker（duckdb） | ❌ `16010004` | ✅ |
| A NCP Go agent（zookeeper） | ❌ `16010004` | ✅ |
| C NCP 内嵌 JVM（mongodb） | ❌ `16010004` | ✅ |

**结论**：手机上只有「进程内」的通道可用 —— 上游 Rust 的 native 直连（34 种）与 SQLite。
DuckDB、全部 Go agent、全部 JDBC 驱动在手机上都起不来，这是平台限制，**换打包方式救不了**。

要救只有一条路：**NCP 不可用时退化为「主进程内直接调 `Main`」**（JVM 与 Go agent 都能这么做，
探针已证明 JVM 在应用主进程里能起来）。代价是 agent 崩溃会带走整个应用。尚未实现。


### 载体 C：内嵌 JVM（2026-11-05 打通，取代 HNP）

```
FFI（Rust）解析驱动 → AgentLaunchSpec::java_jar_via_ncp()
   args 仍按桌面形态构造（`-XX… --add-opens… -jar <agent.jar>`）
   ↓ 序列化成 entry_params
       DBXJVM1
       CWD\t<工作目录>
       ENV\t<K=V>
       ARG\t<java 参数…>      ← 含 `-jar <jar>`，由启动器自己解释
   ↓ appspawn + dlopen
libdbx_jvm.so : Main()
   ├─ dup2 fds
   ├─ 解析 entry_params，setenv / chdir
   ├─ dlopen(<jre>/lib/libz.so, RTLD_GLOBAL)          ← 抢注 SONAME libz.so.1
   ├─ dlopen(<jre>/lib/server/libjvm.so, RTLD_GLOBAL)
   ├─ JNI_CreateJavaVM（-Djava.class.path=<jre>/lib/dbx-boot.jar）
   └─ 调 com.dbx.ohos.jvm.Boot.main(jar)
        └─ 读 jar 的 Main-Class → URLClassLoader → 反射调用
             └─ agent 的 JSON-RPC 跑在 socketpair 上（协议一字未改）
```

**三条硬约束**（都实测踩过，文档里别再写错）：

1. **`-Djava.home=` 会被 HotSpot 忽略**（java.home 属 VM 自管属性，libjvm.so 里该字符串
   只出现在「VM 设置的属性」表）。java.home 由 `libjvm.so` 的**实际路径**反推 →
   磁盘布局必须正好是 `<jre>/lib/server/libjvm.so` + `<jre>/lib/modules`，
   否则 `Failed setting boot class path.`。
2. **JRE 不能解压到沙箱**：应用数据目录 noexec，`dlopen` 必失败（签名也救不了）。
   → 整棵树随包进 `libs/`。
3. **`libz.so.1` 的 SONAME 与文件名不符**：libs 里只能叫 `libz.so`，启动器先
   `RTLD_GLOBAL` 抢注，后续 `NEEDED libz.so.1` 即命中。

### 载体对照（排查用）

| | A/B（Go agent） | C（内嵌 JVM） |
|---|---|---|
| 二进制形态 | `.so`（Go c-shared，~2.7MB/个） | `libdbx_jvm.so` + `jre/`（~40MB 一次） |
| 启动方式 | `dlopen` + `dlsym("Main")` | 同左，内部再 `dlopen libjvm` + `JNI_CreateJavaVM` |
| 需要执行位吗 | 不需要 | 不需要 |
| 需要逐 ELF 签名吗 | 不需要（HAP 签名背书） | 不需要（同上） |
| 失败特征 | `Permission denied (13)` = 没走 NCP | `JNI_CreateJavaVM 失败 rc=-3` / `Failed setting boot class path.` |

---

## 3. 运行时资源从哪来

| 资源 | 来源 | 打包方式 | 备注 |
|---|---|---|---|
| `libdbx_ohos_ffi.so` | `build-ffi.sh`（cargo aarch64-unknown-linux-ohos） | `sync-ffi.sh` 写进 `hap/entry/libs/arm64-v8a/` | 75MB；**release + LTO 全量约 38 分钟** |
| `libdbx_agent_*.so` | `tools/build_agent_cshared.sh <x>-go` | 直接落 `libs/` | Go c-shared，带 IE-TLS / argv 两处补丁 |
| `libdbx_jvm.so` | `tools/build-ohos-jre.sh`（clang） | `tools/build-jre-hap.sh` 注入 `libs/` | 源码 `tools/ohos-jvm/launcher.c` |
| JRE 21 树 | `.cache/jre21-signed.hnp` 展开 | 同上，注入 `libs/arm64-v8a/jre/` | 78 个文件 ~40MB；含 `dbx-boot.jar` |
| `agent.jar` | 驱动 registry 下载 / 手动导入 | 落 `<dataDir>/agents/drivers/<key>/` | 运行期下载，不打进包 |
| 前端 | 上游 `apps/desktop` 构建产物 | `webui.zip` 进 rawfile | 运行期解包到 `dbx-webui/v<N>` |

---

## 4. 构建与发布链路

```
build-ffi.sh ──► work/target/.../libdbx_ohos_ffi.so        （~38 分钟，LTO 全量）
      │
      ├─ sync-ffi.sh ──────► hap/entry/libs/arm64-v8a/     （会 dlopen 验证签名）

tools/build-ohos-jre.sh ──► .cache/ohos-jre/{jre/,libdbx_jvm.so}
      │                        （展开 JRE + 编 Boot.java + 编 launcher.c）
      ▼
tools/build-jre-hap.sh ──► hvigor assembleHap ─► 注入 jre/ + libdbx_jvm.so ─► 签名
                                                     （断言包内无 hnpPackages / hnp/）
```

`build.sh` 的子命令：`ffi | sync | hap | sign | install | all`。

`tools/build-jre-hap.sh --no-build` 可复用已有 unsigned HAP，只做注入+签名（约 1 分钟）。

---

## 5. 同步上游（纪律比步骤重要）

```sh
sh tools/sync-upstream.sh v0.6.xx      # mirror fetch → work reset → 按 series apply -3
sh tools/gen-patch.sh <补丁名> <路径...>  # 冲突是"上游挪了位置"时：改 work → 回写
git -C work checkout -- . && sh tools/sync-upstream.sh v0.6.xx   # 验证能干净重放
```

**同步后必查**（漏了会静默退化）：

```sh
grep -c "OHOS_JVM_NCP_ENTRY" work/crates/dbx-driver-agent/src/agent_driver.rs   # 期望 ≥1
grep -c "java_jar_via_ncp"    work/crates/dbx-driver-agent/src/agent_manager.rs # 期望 ≥1
grep -c "OHOS-PATCH" work/crates/dbx-web/src/lib.rs                             # 期望 >0
```

---

## 6. 验证判据（每层"怎么算通"）

不看"装成功了"，只看**错误形状有没有前进一格**：

| 层 | 判据 | 反例（说明还没到这一层） |
|---|---|---|
| 安装 | `install bundle successfully` | `9568407` = 还在带 HNP |
| 应用起来 | `server.log` 出现 `ready on 127.0.0.1:<port>` | 进程闪退 / 无日志 |
| 前端 | `GET /` 返回 HTML | 白屏 / invoke 全挂 |
| native 载体（D） | `dial tcp … connection refused` | `Permission denied (13)` |
| file 载体（E） | `Connection successful` | `File does not exist`（sqlite 不会自动建文件） |
| Go agent（A/B） | agent 层错误，如 `No reachable ZooKeeper server` | `Failed to start native child process` |
| JVM（C） | `jvm-launcher.log` 出现 `JVM 已启动` + `/api/agents/runtime` 里 `status=running` | `JNI_CreateJavaVM 失败` / 无 launcher 日志 |

**口诀**：`connection refused` / `timeout` / `No reachable …` 是**好消息**（子进程活了、协议通了、真去连了）；
`Permission denied` / `not installed` / `Failed to start native child process` 才是**还没接上**。

---

## 7. 已知缺口与风险

| 缺口 | 影响 | 处置 |
|---|---|---|
| 平板上的 JDBC 未实跑 | 平板是独立设备，开发机连不到它的 localhost | 2in1 已证同一条链路；需人工在平板点一次连接 |
| 33 种 JVM 载体驱动只实测 1 个（mongodb） | 其余可能各有差异 | 机制相同，逐个连真库验证 |
| 内嵌 JVM 在主进程侧无 ACL 也跑通了 JIT | **意外之喜**：`ALLOW_WRITABLE_CODE_MEMORY` 暂不需要 | 若后续版本 JIT 失败，再走 `AGC-PERMISSION-APPLY.md` |
| **手机无 NCP**（`16010004`） | 手机上 DuckDB / Go agent / JDBC 全部不可用，只剩 native 直连与 SQLite | 平台限制，见 §2「设备形态决定能不能用」；要救需做「主进程内退路」 |
| 只支持 aarch64 | — | 包内是 `arm64-v8a`，没有 x86 包 |
| `build-ffi.sh` 全量 38 分钟 | 排期风险 | 改动集中在 agent 侧会更久，预留时间 |

---

## 8. 名词表

| 词 | 含义 |
|---|---|
| **NCP** | Native Child Process。`OH_Ability_StartNativeChildProcess` 拉 appspawn 子进程，靠 `dlopen` 跑库（**唯一**允许的原生执行方式） |
| **noexec** | 应用数据目录的挂载/安全属性：可写可读，但 `mmap(PROT_EXEC)` 被拒 |
| **entry_params** | `NativeChildProcess_Args.entryParams`，字符串，走 IPC 传给子进程入口 |
| **JVM 启动器** | `libdbx_jvm.so`，NCP 入口，进程内 `JNI_CreateJavaVM` |
| **dbx-boot.jar** | `com.dbx.ohos.jvm.Boot`，读 jar 的 `Main-Class` 并反射调用，替代 `java -jar` |
| **补丁栈** | `patches/series`；`work/` 是"上游 + 全部补丁"的可重建状态 |
| **debug profile / release profile** | 前者能侧载（绑 UDID、带 ACL）；后者是 `app_gallery` 分发，hdc 装不上 |

---

## 9. 走过的死路（**不要再走**）

按代价排序，每条都是实测结论：

| 死路 | 为什么不行 | 证据 |
|---|---|---|
| **HNP 随包分发 JRE** | 平板（MLR-AL10 / 7.0.0.111 SP8）上 hnp 系统服务（SA 66426）没起来，**任何**带 HNP 的包都装不上 | 423 字节的 HNP 同样 `9568407`；2in1 同包却能装 |
| **JRE 解压到应用数据目录再 dlopen** | 数据目录 noexec，`mmap(PROT_EXEC)` → `EACCES 13` | 探针实测，见 `OHOS-CHANGES.md` §15.25 |
| **给沙箱里的 .so 做二进制签名** | 签名不是拦点；`binary-sign-tool` 配应用证书签好后**同样** `Permission denied` | 同上 |
| **`-Djava.home=` 指定 JRE 位置** | HotSpot 忽略该属性，java.home 由 libjvm.so 路径反推 | `Failed setting boot class path.` |
| **把 libjvm.so 拍平放 libs/ 根目录** | 同上，布局不对就走不到 `lib/modules` | 实测失败；改成 `<jre>/lib/server/libjvm.so` 才通 |
| **走 rawfile + 自己解压 JRE** | 能跑通但完全没必要：`libs/` 里放整棵树更简单，且省掉 18MB 解压与 ArkTS 参与 | 已回退该方案 |
| **exec `java -jar`** | 沙箱禁止 execve 外来 ELF | `Operation not permitted (1)` |
| **用系统公共 HNP 的毕昇 17** | agent jar 是 Java 21 字节码（major 65） | `UnsupportedClassVersionError` |

---

## 10. 一句话记住整个方案

> **原生代码只有一条路：进 HAP 的 `libs/`，靠 NCP `dlopen` 跑。**
> Go agent 直接编成 `.so`；Java agent 则编一个「内嵌 JVM 的启动器」`.so`，把 JRE 当普通库一起塞进 `libs/`。
> 上游一行不动，适配全在补丁栈 + FFI 桥 + ArkTS 宿主里；`work/` 里改完必须回写补丁。
