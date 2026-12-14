# 升级与维护手册

> 回答一个问题：**下次上游发新版，怎么用最少的力气判断「我们还能不能跟」**。
>
> 旧答案是一条阈值（"改过的上游文件 ≤ 24 个"）。那条阈值是我 10-23 拍的，
> 重看一遍发现口径错了 —— 它把「同一个模板复制 15 次」和「改 serve() 一个函数体」
> 算成同等风险。下面是重定的口径和配套工具。

---

## 1. 旧口径错在哪（有数据）

旧口径：`git diff` 里 **M（改过）的上游文件数 ≤ 24**。

v0.6.61 实测 23 个 M 文件，看起来"快撞线了"。但拆开看：

| 实际构成 | 数量 | 升级时会冲突吗 |
|---|---|---|
| 15 个 `agents/drivers/*/main.go` | 15 | 都是**同一个重构**（`func main()` 的体抽成 `runStdioAgent()`），一次修法适用于全部 → 风险不叠加 |
| `crates/dbx-driver-agent/*.rs` | 3 | 真改了逻辑，**这才是风险** |
| `crates/dbx-web/src/main.rs` + 根 `Cargo.toml` | 2 | 加路由 / 加 workspace member，纯追加 |
| 其余 | 3 | 加 `[lib]` 段、加 `mod` 声明 |

**结论：24 这个数字里，真正需要担心的只有 3–4 个。** 一条把机械重复算成风险的阈值，
只会逼出"为了不超阈值而扭曲设计"——这是负资产。

## 2. 新口径：按「升级时会不会冲突」分三级

| 级别 | 形态 | git 升级行为 | 阈值 |
|---|---|---|---|
| **L1 新增文件** | 全新文件 / 新 crate / 新 route 文件 | **零冲突** | 不限 |
| **L2 纯追加** | 既有文件里只增不删（加 `mod`、加 route 行、加 `[lib]` 段） | 区域独立，通常自动合 | 不限，但要带标记 |
| **L3 删改** | 上游文件里有删除行 / 改函数体 / 改签名 | **最可能冲突** | **≤ 8** |

v0.6.61 现状（`sh tools/check-seams.sh`）：

```
L1 新增文件 36 个（零冲突）｜L2 纯追加 5 个（可自动合）
L3 删改 5 个（阈值 8） ＝ 真实改动 4 个 + agent main.go 模板族 14 个（按 1 算）
  · Cargo.toml
  · crates/dbx-driver-agent/src/agent_driver.rs
  · crates/dbx-driver-agent/src/agent_service.rs
  · crates/dbx-web/src/main.rs
```

**从 23 变成 5，余量从 1 变成 3。** 而且这 4 个是真正的风险清单，升级时逐个看就行。

> 折叠规则写在 `tools/check-seams.sh` 里：`agents/drivers/*/main.go` 归为「模板族」，
> 不管有几个都按 1 个风险单位算。新增同类 agent 时不会假报警。

## 3. 真正的保障不是阈值，是锚点

阈值只管「我们改了多少」，管不了「我们踩的东西还在不在」。

升级时最阴的坏法：**补丁能打上、编译能过、跑起来行为却错了** —— 因为上游把某个函数
改名了，而我们的补丁恰好没覆盖到那处引用。

`tools/check-anchors.sh` 把这件事变成 23 条可执行断言：

```
=== 1. 后端入口（0001 / 0002 依赖）===
  PASS  serve() 可被外部调用（0001 加的 pub）
  PASS  lib 门面用 include!(main.rs)
  ...
=== 6. 数据契约（前端与后端共用）===
  PASS  manifest 字段名（dbType/label/runtimeMode + 至少一条带 agentKey）
结果：23 条锚点全部成立
```

覆盖六组：后端入口 / 驱动清单与映射 / agent 生命周期 / NCP 结构 / 路由与闸门 / 数据契约。
**每条都对应一条补丁**，FAIL 时直接告诉你去看哪条。

## 4. 一条命令升级

```sh
sh tools/upgrade.sh v0.6.62            # 四道门：重放 → 锚点 → 接缝 → 编译
sh tools/upgrade.sh v0.6.62 --build    # 顺带打 HAP
```

任何一道门 FAIL 就停 —— **不要带着错的锚点往下编译**。

## 5. 每条补丁的"保鲜"三问

每个上游版本，对每条补丁问三句：

1. **上游自己做了吗？** → 做了就删（最省事的结局）
2. **能上推上游吗？** → 能就提 PR（彻底摆脱维护，比如 0001 "让 lib target 导出 serve" 对谁都有用）
3. **能降级成 L1/L2 吗？** → 能就重构（把改函数体换成新增调用点）

## 6. 当前补丁栈的分级建议

| 补丁 | 现状 | 保鲜动作 |
|---|---|---|
| 0001 web-lib-target | L3（改 `main.rs` 两行：加 `pub`、`init→try_init`） | **可以上推上游**（通用需求） |
| 0002 ohos-ffi-crate | L1（全新 crate） | 无需动作 |
| 0004 agent-ncp-entries | L2（15 个 main.go 模板 + 3 个 tdengine 文件） | 新增 agent 时照模板抄，不用改阈值 |
| 0005 jdbc-ohos-cfg | **无文件** | **删掉**（0.6.61 已无此接缝） |
| 0006 duckdb | L3（`duckdb_worker_process.rs`：改 `WorkerProcessState` 两个字段类型 + spawn 分支） | 2026-11-03 归位。升级时**优先复核两处**：`resolve_duckdb_driver_command()`（第一闸门）与 `new_unconnected_with_timeouts()`（旁路汇合点），见 `OHOS-CHANGES.md` §15.11 |
| 0007 ohos-policy-gate | L2（新文件 + 挂载一行） | 无需动作 |
| 0008 agent-ncp-runtime | L3（`agent_driver.rs` 是唯一 -29 行的文件） | 风险最高，升级时优先复核 |

## 7. 别再犯的错

- **改了 `work/` 里的文件，必须立刻 `gen-patch` 回写**，否则下次 `sync` 会静默回滚
  （2026-10-30 踩了两次：`try_init` 和 `probe_exec` 桩）。
- **看到数字差异先别下结论**。我拿 manifest 的 47 个 agentKey 去比白名单 17 个，
  喊「漏了 34 个」，实际那 34 个是 Java agent，根本编不出来
  （15 Go + 2 Rust = 17 才是天花板）。
- **`pkill -f "go build"` 会杀掉自己**（自己那条命令行里含这串字）。用
  `ps | grep "[g]o build"` 取 pid。


---

## 9. 2026-11-01 更新：`patch.mjs` 已废弃，前端构建不再依赖产物替换

**原方案的问题**：`spike/webpatch/patch.mjs` 靠「对构建产物做成对字符串替换」实现界面裁剪，
锚点是压缩代码片段，上游一改结构就全失效（0.6.61 实测 29 条只命中 9 条）。
这是「每次升级都要重新摸一遍」的根源。

**现在由两条路替代**：

| 原来 patch.mjs 干的 | 现在谁干 |
|---|---|
| `$()` 分派接宿主、fs/path 垫片、dialog 垫片 | **宿主注入**（`__TAURI_INTERNALS__` + `__TAURI__.core.invoke`） |
| 放宽 `desktopOnly` 门（SQL 文件树 / SQL 库） | **同上**（注入后 `isTauriRuntime()` 为真，门自然开） |
| 隐藏 AI / MCP / 自更新 / 驱动店按钮 | **产品决定功能全都要**（36 项清单），不需要藏 |
| 窗口装饰（三键）、Linux 浮动框 | **注入 `__DBX_NO_WINDOW_DECOR__`** |
| i18n 文案微调（JRE 相关） | 少数仍需人工，但不影响功能 |

**收益**：升级时**不需要迁移任何产物锚点**。前端只要 `pnpm build` 出产物即可，
注入脚本在 ArkTS 侧、与产物内容无关。

**前端构建**：用 `sh tools/build-frontend.sh`（VM 里构建 → 回灌 webui.zip → bump WEB_VERSION）。
改完 `WEB_VERSION` 必须清 `hap/entry/build` 再打 HAP，否则 hvigor 用缓存。

**升级序列（现在）**：

```sh
sh tools/upgrade.sh v0.6.6X --build   # 补丁栈 + 锚点 + 接缝 + 编译
sh tools/build-frontend.sh            # 前端构建（不需要 patch.mjs）
sh build.sh hap release               # 打 HAP
```
