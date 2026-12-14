# 宿主桥：方案选型与实施计划（2026-09-18）

> 韩老师指令：「上桥。你来评估怎么样做最好 —— 考虑**可维护性**与**升级版本**。」
> 本文就是那份评估 + 定下来的做法。

---

## 0. 结论（单一建议）

**走「宿主注入 + 产物改写」，不走「fork 上游源码 + CI 建 dist」。**
但**必须**把它从"逐处打补丁"改造成**单点汇聚 + 语义锚**，否则不可持续。

关键实测发现：**产物里存在两个单点汇聚**，一个改动就能解锁一大类能力 ——
这让"产物改写"的可维护性从"每加一个能力改一次压缩产物"变成
**"加能力零前端改动"**，比 fork 源码那条路还省。

---

## 1. 两条路的对比

| 维度 | **产物改写**（本文选定） | **fork 源码 + CI 建 dist**（同业做法） |
|---|---|---|
| 前端改动落在哪 | 压缩产物，但**锚点是语义字符串**（见 §3） | TypeScript 源码，可读可 review |
| **加一个新能力** | **0 处前端改动**（宿主声明即可，见 §2） | 改 TS → push → 走一次 CI → 下 artifact |
| 类型检查 | 无 | 有（`vue-tsc`） |
| 上游升级 | 重跑 retarget + 断言（失效会**响**，见 §5） | `git merge`，实测冲突 1–2 处 + 一条必查清单 |
| **构建依赖** | **无** | GitHub Actions（**本机不可建**）+ 仓库要有 remote + `gh` 认证 |
| dist 与上游关系 | 与官方产物**逐字节同源**（+ 补丁）→ 出问题容易二分 | 自己构建 → **会漂移**（同业自己警告上游 release 包落后 main） |
| 仓库负担 | 无额外产物 | dist（695 文件 / 26MB）进 git |
| 主要风险 | 补丁锚点随上游失效 | 合并冲突 / 漏改（同业坑④：新增桌面功能只判宽语义就调 Tauri API，报错还会被 try/catch 吞成无关提示） |

**三条现实约束直接否定 fork+CI：**

1. **本机构建前端做不到**（不是"还没搭"）：`pnpm build` = `vite build`，vite 依赖
   **esbuild 的原生二进制**；`pnpm-workspace.yaml` 的 `allowBuilds` 里还有
   `better-sqlite3` / `keytar` 这类 `.node`。我们的平台**自己落盘的 ELF 一律 exec 不了**、
   `.node` 也 dlopen 不了。
2. **本机没有 `gh`**，且 `dbx/` 是**纯本地仓库**（`git remote -v` 为空，12 个提交）。
   走 CI 要先：装 gh + 建远端 fork + 认证 + 把 12 个提交推上去。
3. **dist 漂移是净负债**：fork 路线下我们的前端是自建产物，上游每次前端修复都得我们重建一次才拿到。

**一条技术理由**（比上面三条更重要，见 §2）：产物改写的重心可以放到**两个汇聚点**上，
而 fork 路线是"改调用点"，改完还是要跟着上游调用点走。

**什么时候该转向 fork+CI（tripwire）**：如果我们的前端改动从"**改写调用点**"变成
"**新增 UI / 新增一个面板 / 几百行新逻辑**"，产物改写就不合适了 —— 那种量级该上源码。
目前估计的前端改动量是 **~9 个改写点、语义锚**（见 §4），远没到那条线。

---

## 2. 为什么"产物改写"能摆上台面：两个**单点汇聚**（已实测）

### 汇聚点 ①：API 分派工厂 `$()`

```js
// api-yZXtSr_X.js
function $(e){return(async(...t)=>{let n=performance.now(),r=String(e);
  c(`debug`,`[DBX][api:start]`,r);            // ← 稳定锚
  let i=await pE();
  try{let a=await i[e](...t);
      return c(`debug`,`[DBX][api:success]`,{operation:r,elapsedMs:Math.round(performance.now()-n)}),a}
  catch(e){throw c(`error`,`[DBX][api:error]`,{operation:r,elapsedMs:…,error:e}),e}})}
var mE=$(`testConnection`), hE=$(`testSshTunnel`), …    // 784 个
```

- **784 个 API** 全部经由它；`e` 是**稳定的语义名**（`listSqlFilesInFolder`、
  `readExternalSqlFile`、`saveExternalSqlFile`、`inspectSqlFileTables`、`executeSqlFile` …）。
- 实测：SQL 文件相关 **22 个** API 全在其中。
- → **在这里插一次"宿主可覆盖"的判断，就同时接管全部 784 个 API。**
  以后加能力**不用再动前端**，只改宿主声明的名单。

### 汇聚点 ②：Tauri IPC 的 `invoke`

```js
// core-bZKCCQDm.js（全文 2032 字节）
var r = e({Channel:…, Resource:…, SERIALIZE_TO_IPC_FN:…, invoke:()=>f, transformCallback:()=>u});
function u(e,t=!1){return window.__TAURI_INTERNALS__.transformCallback(e,t)}
```

- 所有 `plugin:*` 调用（`dialog` / `shell` / `fs` / `clipboard-manager` / `process`）都走这一个
  `invoke`。→ 在这里插一次判断，就接管**所有原生对话框/打开外部程序**。
- 实测命令面：**35 个**（`fs` 24 / `clipboard-manager` 4 / `dialog` 3 / `process` 1 / `shell` 1）。
  我们只实现自己声明的那几个，其余保持**诚实的报错**。

### 但汇聚点解决不了"UI 门"

`SqlFilePanel` 的「打开文件夹」是这样：

```js
async function yt(){
  if(!_()){ I(F(`sqlFileTree.desktopOnly`),3e3); return }   // ← _ = isTauriRuntime，门在这
  … await import('./dist-js-*.js')({directory:!0,multiple:!1}) …
}
```

门在**调用之前**就 return 了，汇聚点够不着 → 这类门要**逐个放行**。
好在锚点是 **i18n key**（`sqlFileTree.desktopOnly` / `sqlLibrary.desktopOnly` /
`createDuckDbFileDesktopOnly` / `attachSqliteDatabaseDesktopOnly`），是**语义且稳定**的。

> ⛔ **绝不做的事：让 `isTauriRuntime()` 返回真。**
> 一为真，`pE()` 选 `tauri-*.js` → 要 35 个命令 + 还要补 `window.__TAURI__` 的 API 对象
> （`WebviewWindow` / 事件 `listen`/`emit`），且上游源码里 `isTauriRuntime` 有 **449 个调用点**，
> 全部会改走桌面分支。同业那条坑（`reading 'metadata'` 被吞成「加载已保存连接失败」）就是这条路。

---

## 3. 可维护性设计（让"产物改写"可持续的六条纪律）

这是本文档最重要的一节 —— 没有这些，产物改写就会退化成"每次升级都崩一下"。

1. **锚点只许用语义字符串**，禁止用压缩标识符。
   ✅ `[DBX][api:start]` / `sqlFileTree.desktopOnly` / `Listing SQL files in a folder is only available in the desktop app.`
   ❌ `disabled:!t.requiresJavaRuntime,onClick:r[2]||=e=>c('install')`（我们 v12–v14 一直在用这种，最脆）
   → **已有补丁逐步迁移到语义锚**；同时给 patch.mjs 加一条自检：锚点里出现
   `t\.\w+` / `r\[\d+\]` 这类压缩形态就报警。
2. **每个补丁点都必须能被断言证伪**：`repack.mjs` 的 `ck()` 里加
   "该补丁点的**前置锚**仍存在"与"改写后形态正确"两条断言（现在是 25 项，会增长）。
3. **升级后先跑 `retarget` 再装**：上游同步后第一件事是跑一遍锚点存活检查，
   失败**必须响**（拒绝打包），绝不能静默产出"补丁没生效"的 dist。
4. **宿主侧版本化**：注入对象带 `version`；宿主启动时把 `caps` 写进 `server.log`。
   注入物不可自检、不可版本化，出问题最难查 —— 落盘是最低成本的取证。
5. **能力声明与实现分离**：未声明的能力**继续回落"仅桌面端可用"**。
   让"暂不支持"和"坏了"可区分 —— 这是当初否掉"单一布尔"的理由，依然成立。
6. **单一来源**：能力名单只在一个文件里声明（宿主侧 `bridge/caps.ts`），
   前端注入与后端实现都从它生成，禁止两处各写一份。

---

## 4. 最小桥的形状（三块）

### 4.1 注入（ArkTS 侧，`hap/entry/src/main/ets/`）

API 已在本机 SDK 核实（`sdk/default/openharmony/ets/component/web.d.ts`，工程 `compileSdkVersion 6.0.2(22)`）：

| API | since | 用途 |
|---|---|---|
| `javaScriptOnDocumentStart(scripts: Array<ScriptItem>)` | 11 | 注入能力表（注意：**按字典序执行**，且相同内容**静默去重**） |
| `runJavaScriptOnDocumentStart(scripts)` | 15 | 同上但**按数组顺序**（文档建议优先用这个） |
| `javaScriptProxy(javaScriptProxy: JavaScriptProxy)` | 20 | 挂 `__DBX_HARMONY__`；`JavaScriptProxy` 有
`object` / `name` / `methodList` / `controller` / **`asyncMethodList?`** |
| `ScriptItem.scriptRules: Array<string>` | 11 | 注入生效的 URL 规则 |

⚠️ **两个待探针确认的点**（不确认就先别写代码）：
- `asyncMethodList` 里的方法**是否真能给 JS 返回可 `await` 的 Promise**（决定桥能否 async 化）；
- `scriptRules` 的匹配语法能否覆盖 `http://127.0.0.1:<随机端口>/`（**我们的端口每次冷启动都变**，
  写死端口必失效）。若只支持固定二级域，则用 `"*"` 或干脆按 origin 前缀匹配 —— **要实测**。

### 4.2 注入的脚本内容

```js
window.__DBX_HARMONY__ = {
  version: 1,
  caps: ['api:*',                       // 汇聚点①：任意 API 由宿主接管
         'tauri:dialog|open', 'tauri:dialog|save', 'tauri:shell|open',
         'gate:sqlFileTree', 'gate:sqlLibrary', 'gate:sqliteFile', 'gate:duckdbFile'],
  call(name, argsJson) { /* → 代理 → ArkTS，Promise */ },
}
```

> 能力名用 `<类别>:<语义名>` 形式，与上游的 API 名/命令名**对齐**（`$` 的参数、`plugin:*` 的名字），
> 这样"上游加了新 API 我们想接管"时不需要两边各维护一套映射。

### 4.3 实现（ArkTS，数据面不下沉到 Rust）

**这是本项目最大的一个省事点**：这些能力**不需要 Rust**。

- 目录选择 → `DocumentViewPicker`
- 列目录 / 读 / 写 `.sql` → `@ohos.file.fs`（在**picker 授权过的 URI** 上操作）
- 「在文件管理器中显示」→ 系统文件管理器意图

→ **不改 Rust ⇒ 省掉一次 26 分钟的构建**（改 `dbx-core` 才是 26min；ArkTS + HAP 打包分钟级）。

### 4.4 产物侧要改的 ~9 个点

| # | 位置 | 改法 | 锚点 |
|---|---|---|---|
| 1 | `api-yZXtSr_X.js` `$()` | 进函数后先问宿主 | `[DBX][api:start]` |
| 2 | `core-bZKCCQDm.js` / dialog 垫片 | `plugin:dialog\|open` 先问宿主 | 垫片里的 `plugin:dialog\|open` 字符串 |
| 3–9 | 各 `.vue` chunk 的桌面门 | 门条件改为"宿主不支持才算门" | 各自 i18n key（`sqlFileTree.desktopOnly` …） |

---

## 5. 升级流程（上游同步后）

```sh
# 1) 锚点存活检查（先做，失败即停）
node spike/webpatch/repack.mjs --check-anchors      # 断言：9 个锚点都在
# 2) 重建 + 重打补丁（现有管线）
node spike/webpatch/rebuild.mjs && node spike/webpatch/patch.mjs
# 3) 打包自检（25 项 → 会增长）
node spike/webpatch/repack.mjs
# 4) bump backend.ets 的 WEB_VERSION
# 5) 装机后跑 verify-deployed（真机取证，别只读文件）
```

**新增能力时的流程（这才是可维护性的价值）**：
宿主 `caps` 加一项 + 实现一个 ArkTS 方法 → **重打 HAP（分钟级）**。
**前端零改动、不用重建 dist。**

---

## 6. 实施计划（阶段化，每阶段可独立验收）

| 阶段 | 内容 | 验收（能证伪） |
|---|---|---|
| **P0 探针**（先做，~1h） | ① `asyncMethodList` 是否给可 await 的 Promise；② `scriptRules` 能否覆盖随机端口；③ 注入是否真的在页面脚本前生效 | 三个"能/不能"结论 + 一段最小注入实验的真机日志 |
| **P1 骨架** | 注入 + 代理 + `caps` 落 `server.log`；前端**只改汇聚点①**，宿主先只实现一个 `echo` 能力 | 页面里 `await __DBX_HARMONY__.call('echo', ...)` 拿到回值；日志里有 caps |
| **P2 打通"打开文件夹"** | 汇聚点②（dialog）+ `gate:sqlFileTree` 两个门 + ArkTS `pickDirectory`/`listSqlFilesInFolder` | 面板点「打开文件夹」→ 起系统选择器 → 选目录 → **列出其中的 `.sql`** → 点开进编辑器 |
| **P3 扩面** | `sqlLibrary` 的导入/导出、`attachSqliteDatabase`、`createDuckDbFile` | 各自的最小闭环 |
| **P4 工程化** | 语义锚迁移（含 v12–v14 老补丁）、锚点自检断言、升级流程脚本化 | `repack.mjs --check-anchors` 可独立运行 |

**P2 的三种失败形态（判据必须能区分）**：

| 现象 | 含义 |
|---|---|
| 弹「此功能仅在桌面端可用」 | **门没放行**（补丁 3–9 没生效） |
| 起不了系统选择器 / 报 `is not a function` | **桥没挂上**（注入或代理没生效） |
| 选完目录面板空 / 报 `Invalid parameter` | **数据面问题**（URI 授权范围或 `@ohos.file.fs` 用法） |

---

## 7. 与同业做法的分工

- **不抄**：fork 上游源码 + CI 建 dist（§1 三条现实约束）。
- **抄**：`javaScriptOnDocumentStart` 作为注入 API 的选择（已验证可行）；
  2in1 窗口/工具栏那套；启动三件套；"上游新增桌面功能必须同时判严格判据"的同步扫描命令
  （见 `docs/OHOS-PEER-NOTES.md` §5）。
- **可反向输出**：本方案的两个汇聚点（他们没走这条，值得告诉他们 —— 能让他们的维护成本也降一档）。

---

## 8. P0 探针结果（2026-09-18 真机，全部通过）

代码：`hap/entry/src/main/ets/common/bridgeprobe.ets`（临时，结论落地后删）
+ `hap/entry/src/main/ets/pages/Index.ets` 的挂载点；验收：`spike/bridge/verify-bridge-p0.mjs`。
观测通道用**文件探针**（`<dataDir>/bridge-probe.log`）+ `onConsole` 落盘 —— 不用 hilog
（环形缓冲，启动噪音几秒能刷掉几千行，事后抓不到，见 `OHOS-ENV-NOTES.md` §7.4）。

### 8.1 Q1 ⚠️ `asyncMethodList` **不给 Promise** —— 桥必须换传输方式

第一次运行的原样读数（`echo` 是 ArkTS 侧的 `async echo(): Promise<string>`）：

```json
{"proxyType":"object","proxyMethods":["echo","log"],
 "echoType":"number","echoCtor":"","echoThenable":false,"echoValue":"0"}
```

同时 ArkTS 侧日志有 `[js] echo() 被调用，参数=hello` —— 说明**方法被调用到了**，
但 JS 侧拿到的是**数字 0**，既不是 thenable，返回值也**永远回不来**（没有 resolve/reject）。

> **结论：桥不能靠"代理方法返回 Promise"。** 必须走
> **「JS 侧传 id → ArkTS 用 `controller.runJavaScript` 回填」**。
> 这不是退让：它顺带摆脱了对 `asyncMethodList` 的依赖，在更老的 API 版本上也成立。

### 8.2 Q2 ✅ `scriptRules` 注入生效

声明了两条规则（`*` 与运行期算出的精确 origin），注入成功。
未区分是哪条匹配 —— **实践上不需要区分**：ArkTS 在 `boot()` 里已经拿到端口，
总能传精确 origin。所以"端口每次冷启动都变"这个问题**不构成障碍**。

（若要钉死 `*` 通配是否可用，下一轮只留 `*` 重跑一次即可；不急。）

### 8.3 Q3 ✅ 注入确实在页面脚本之前

```
13:40:31.302 [js] Q3_INJECT  readyState=loading  href=http://127.0.0.1:36561/  hasRoot 尚未出现
13:40:31.357 [console] [STARTUP] frontend bootstrap begin      ← dbx 自己的第一行日志
```

注入时 `readyState=loading`，而 dbx 的 `[STARTUP] bootstrap begin` 在 **55ms 之后**才出现。
→ **注入早于页面任何脚本**，可以在里面定义 `window.__BRIDGE__` 供后续使用。

### 8.4 R1 ✅ 往返通道端到端打通（这是整座桥的地基）

```
13:40:31.303 [host] onCall id=1 cap=probe:echo args={"msg":"roundtrip","n":42}   ← JS→ArkTS 同步送达
13:40:31.605 [js]   R1_OK "{\"echo\":\"{\\\"msg\\\":\\\"roundtrip\\\",\\\"n\\\":42}\",\"hostMs\":300}"
13:40:31.606 [host] 回填 id=1 → 页面返回 "ok"                                     ← ret() 返回值回流
```

- 全程 **302ms**（含宿主侧刻意加的 300ms 延迟，用来证明回填走的是"稍后注入脚本"这条路、
  而不是靠返回值 —— 去掉延迟也能过，说明机制真的能异步）。
- 关键：这次往返发生在 **dbx 自己的 `[STARTUP] frontend modules loaded` 之前**
  （31.605 vs 33.200）—— 桥在页面还在初始化时就已经可用了。

验收输出：**6 项全过**

```
✅ Q3 注入时机 readyState=loading
✅ Q2 scriptRules 注入生效
✅ 代理对象 window.__dbxProbe=object
✅ R1-a JS→ArkTS 同步送达（id=1 cap=probe:echo）
✅ R1-b ArkTS→JS 回填兑现 promise
✅ R1-c 页面侧 ret() 的返回值回流到 ArkTS
```

### 8.5 通道的最终形状（P1 就用这个）

```js
// 注入（document-start）——页面侧
window.__BRIDGE__ = {
  version: 1,
  caps: [...],                                  // 未声明的能力前端回落"不支持"
  call(cap, args) {                             // → Promise
    const id = ++seq;
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      window.__dbxProbe.onCall(id, cap, JSON.stringify(args));   // 同步，只传 id
    });
  },
  ret(id, ok, payload) { /* ArkTS 用 runJavaScript 调这里 */ }
};
```

```ts
// 宿主（ArkTS）—— 委托侧
onCall(id: number, cap: string, argsJson: string): void {      // 同步接收
  // …实现…
  controller.runJavaScript(`window.__BRIDGE__.ret(${id}, ${ok}, ${JSON.stringify(payload)})`);
}
```

**三条纪律**（P1 必须带上）：
1. `caps` 里没有的能力 → 宿主回**诚实的拒绝**（不是静默成功），前端据此回落"仅桌面端可用"。
2. 每次 `ret` 都要记日志（`id` / 是否成功）—— 注入物不可自检，日志是唯一的取证手段。
3. `pending` 表要有超时兜底（宿主崩了/方法没实现时不能让 promise 永远悬着）。

### 8.6 P0 遗留（不阻塞 P1）

- `*` 通配是否单独可用 —— 未钉死（不必要，见 8.2）。
- R2（回填一个不存在的 id）只发了标记没真做 —— 该路径等 P1 的错误处理一起验。
- `echo` 作为 Q1 的**回归传感器**留在代码里：万一将来 `asyncMethodList` 开始给 Promise，
  日志里能看出来（那时可以简化传输层）。

---

## 9. P1 骨架已完成并真机验证（2026-09-18）

`hap/entry/src/main/ets/common/hostbridge.ets`（**真正的桥**，替换掉 P0 的临时探针模块，
`bridgeprobe.ets` 已删）。验收 `spike/bridge/verify-bridge-p0.mjs` → **8/8 全过**：

```
✅ Q3 注入时机 readyState=loading
✅ Q2 scriptRules 注入生效
✅ 代理对象 window.__dbxHost=object
✅ 能力表 4 项、含全部期望项
✅ R1-a JS→ArkTS 同步送达（cap=bridge:selftest）
✅ R1-b ArkTS→JS 回填兑现 promise
✅ R1-c 页面侧 ret() 的返回值回流到 ArkTS
✅ R2 未声明能力被诚实拒绝（"unsupported capability: nope:not-declared"）
```

### 9.1 自检能力带回来的实证（`bridge:selftest` 的返回值）

```json
{"host":"dbx-ohos","version":1,
 "caps":["bridge:selftest","dialog:pickDirectory","fs:listSqlFilesInFolder","fs:readExternalSqlFile"],
 "dataDir":"/data/storage/el2/base/haps/entry/files/dbx",
 "sandboxSample":["webui.zip","server.log","dbx.db","dbx.db-wal","dbx.db-shm","plugins","agents","boot-trace.log"],
 "sandboxError":"","hasController":true,"hasContext":true}
```

→ `fs.listFileSync` 在**自家沙箱目录**上可用（这条是后面选目录能不能列的前提之一）；
`controller` 与 `context` 都在宿主侧就绪。

### 9.2 四条纪律的落地位置

| 纪律 | 落在哪 |
|---|---|
| 未声明能力回诚实拒绝 | 页面侧 `call()` 先查 `caps`；宿主侧 `dispatch()` 的 `default` 也抛 —— **两道** |
| 每次回填都记日志 | `HostBridge.reply()` 记 `id` / `ok` / 页面返回值 |
| pending 表超时兜底 | 注入脚本里 `setTimeout(120000)`（选目录要等人，其余能力秒回） |
| 观测用文件探针 | `<dataDir>/bridge-probe.log`，`hdc shell cat` 可读 |

### 9.3 能力命名与 P2 的对齐（重要）

P2 要打的是 `$()` 分派汇聚点，那里的参数 `e` 就是**上游的 API 名**
（`listSqlFilesInFolder` / `readExternalSqlFile` / …）。所以数据面能力统一改成
**`api:<上游 API 名>`**：

```
api:listSqlFilesInFolder      ← 契约逐字对齐 dbx/src-tauri/src/commands/list_sql_files.rs
api:readExternalSqlFile
dialog:pickDirectory          ← 不是 API，所以独立命名（返回 URI，不是路径）
```

这样 `$` 的补丁可以**通用**地写成"宿主声明了 `api:<名>` 就交给宿主"，**加能力不用再动前端**。

### 9.4 契约来自权威实现，不是猜的

`dbx/src-tauri/src/commands/list_sql_files.rs`（我们 fork 里有）：

- `MAX_SCAN_DEPTH = 10`；`DEFAULT_FILE_FILTER = "*.sql"`
- `PRUNED_DIRS` 15 个（`.git` / `node_modules` / `target` / `dist` / `build` / `.cache` …）
- entry = `{ name, path, is_dir, children[] }`
- 目录先于文件；同类按 `name` **小写**排序；**只保留 children 非空的目录**
- 过滤器三态：空 → `*.sql`；像 glob（含 `*`/`?`、无正则元字符、且通配符不紧跟 `.`）→ 转 glob；
  **否则当正则用**（`.*sql` 是正则，`*.sql` 是 glob）

**两处刻意的平台差异**（写进代码注释了）：OHOS 的 `fs` **没有** `realpathSync`/`realpath`
（查过 SDK），所以符号链接环靠**深度上限**兜，不靠 canonicalize。

### 9.5 本阶段踩到的两个坑

1. **`fs` 的导入名是 `fileIo as fs`**；写成 `import { fs }` 会连带报 5 个
   `arkts-no-any-unknown` —— 根因只有一个。
2. 🔴 **装机用相对路径会静默装错包**：我们这台 shell 的 `getcwd` 是坏的，
   `$B install -r hap/entry/build/...` 会解析到 `$HOME` 下，报 `no such file or directory`，
   而 `aa start` 仍会成功 → 跑起来的是**旧包**，症状是"新功能没生效"。
   **装机一律用绝对路径。**（这条本项目之前就记过，这次又中了一次。）
3. ⚠️ **假红**：我把宿主日志格式从 `回填 id=1 → 页面返回` 改成
   `回填 id=1 ok=true → 页面返回`，验收脚本的 regex 没同步 → 明明功能是好的，
   脚本报"未过"。**改日志格式必须同步改断言**；`ok=` 已做成可选。

---

## 10. P2 前端补丁已落地并真机取证（2026-09-18，提交 `e6181f3`，webui **v15**）

### 10.1 只打三个点（都在汇聚点上）

| # | 文件 | 改法 | 锚点（**语义串**） | expect |
|---|---|---|---|---|
| ① | `assets/api-yZXtSr_X.js` | 分派工厂 `$()` 里插"宿主声明了就交给宿主" | `[DBX][api:start]` | 1 |
| ② | `assets/dist-js-D0bf773G.js` | dialog 垫片 `open()` 在 `directory:true` 时走宿主 | `plugin:dialog\|open` | 1 |
| ③ | `assets/SqlFilePanel-BHyR5C0v.js` | 两处桌面门放宽为"是 Tauri 或**有宿主桥**" | i18n key `sqlFileTree.desktopOnly` | 2 |

①是**唯一**需要为"以后加能力"操心的点：`$()` 的参数就是上游 API 名，
所以宿主在 `BRIDGE_CAPS` 里声明 `api:<名>` 即可接管 —— **前端零改动**。

### 10.2 三层验收，全过

```
spike/bridge/verify-bridge-p0.mjs      →  9/9   （通道 + 能力表 + R1/R2 + **扫描算法 7 项**）
spike/webpatch/repack.mjs              → 31/31  （新增 6 条 v15 补丁点断言）
spike/webpatch/verify-deployed.mjs     → 全部通过（9 条 v15 断言；**从应用自己的 HTTP 服务取产物**）
```

`verify-deployed` 那一路是**真机取证**：不是看我本地改没改文件，而是把设备上正在服务的那份
JS 取回来验 —— 证明补丁真的上线了。

### 10.3 顺手还清的债：`verify-deployed.mjs` 挂了 6 条 v12/v13 旧期望

v14 撤掉「驱动暂未支持」徽章时**没同步这个脚本**，于是它报 6 项失败而**功能是好的**（假红）：
「native 行徽章标注为驱动暂未支持」「恰好 1 个内置驱动（oracle）」「其余 16 个 native 走暂未支持」…

已改成 v14/v15 的正向断言（34 JDBC 徽章 / **16 内置无徽章** / 其余只剩 sqlite-worker），
并在注释里写死"别再改回去"。

> 教训与 §6.15.1 ⑩ 那条同源：**改被测物必须同步改断言**。
> 这次是"上轮改了 v14、这轮才发现另一个脚本没跟" —— 说明**改行为时要 grep 一遍所有自检脚本**，
> 而不是只改手上正在跑的那个。共三个：`repack.mjs` / `verify-deployed.mjs` / `verify-bridge-p0.mjs`。

### 10.4 四个坑（都是自己的）

1. 🔴 **注入脚本是模板字符串**：里面的注释**不能出现反引号**，也不能出现「美元 + 大括号」。
   我在注释里写了个反引号 → 模板提前闭合 → 报出来是一堆
   `Cannot use keyword 'await' outside an async function` 之类的怪错，看错误完全猜不到原因。
   **自查命令**（加进习惯）：
   ```sh
   node -e "const s=require('fs').readFileSync('hap/entry/src/main/ets/common/hostbridge.ets','utf8');
     const a=s.indexOf('const body = \`')+15, b=s.indexOf('})();\`;');
     const t=s.slice(a,b);
     console.log('反引号',(t.match(/\`/g)||[]).length,' 美元大括号',(t.match(/\$\{/g)||[]).length,'（都应为 0）')"
   ```
2. `ret()` 改成解析 JSON 后，页面的 `String(v)` 会变成 `[object Object]` → R1 日志全空。改 `JSON.stringify`。
3. `fixtureTest()` 返回 JSON **字符串**，被外层 `JSON.stringify` 二次编码 → 验收脚本按对象取字段
   **静默拿到 undefined**，报"0 过 0 败"（不是报错，是最难查的那种）。改成返回对象 + interface。
4. **装机前先 `aa force-stop`**：`aa start` 对已在运行的实例只前置、**不重启**，
   装完直接 start 会跑着旧代码（本轮中了一次，表现为"新字段不存在"）。

### 10.5 剩下一步要人工

在「SQL 文件」面板点「打开文件夹」→ 应起**系统目录选择器** → 选一个含 `.sql` 的目录 → 面板列出文件。

三种失败形态（判据必须能区分）：
| 现象 | 含义 |
|---|---|
| 弹「此功能仅在桌面端可用」 | 补丁③没生效（门没放宽） |
| 卡片无反应 / 报 `is not a function` | 补丁②没生效（垫片没接宿主） |
| 选完目录面板空白 | 数据面问题（权限/URI 解析），看 `bridge-probe.log` 里 `[host] 列目录` 那一行 |

---

## 11. 首次真机联调：三个宿主侧 bug（2026-09-18，韩老师点出来的）

韩老师在「SQL 文件 → 打开文件夹」上点了一次，报两个现象。**这次点击本身就证明了**
补丁 ②③ **都是有效的** —— 日志里有：

```
[host] onCall id=2 cap=dialog:pickDirectory args={}
[host] 已选目录 uri=file://docs/storage/Users/currentUser/%E6%B5%8B%E8%AF%95/dbx%E4%BD%A0%E5%A5%BD
```

即：桌面门放行了（补丁③）、dialog 垫片接到了宿主（补丁②）、**系统选择器真的弹出来并且选了目录**。
后面全部是宿主侧自己的问题。

### 11.1 🔴 参数形状错了：`api:*` 收的是**位置参数数组**，不是对象

```
[host] onCall id=3 cap=api:listSqlFilesInFolder args=["file://docs/...","*.sql"]
[host] 能力 api:listSqlFilesInFolder 失败：Cannot read property startsWith of undefined
```

前端是 `listSqlFilesInFolder(path, filter)` 这样调的，而 `$()` 把 `...t` 原样转给宿主
→ 宿主收到 `["路径","*.sql"]`。我按 `{folderPath, fileFilter}` 读，`args.folderPath` 是 `undefined`，
一路漏到 `undefined.startsWith(...)` —— **报错文案完全指不到真正的原因**（追了两步才定位）。

修法：`argString(args, i, name)` 按**位置**取，并做**形状校验** ——
缺参数时抛一句能看懂的话（`缺少参数 folderPath（第 0 个）：期望字符串，实际是 undefined`），
不再让 `undefined` 往深处漏。**以后加 `api:*` 能力都按位置参数写。**

### 11.2 目录中文乱码：选择器给的是 **percent 编码** 的 URI，而前端会**显示**它

`file://docs/storage/Users/currentUser/%E6%B5%8B%E8%AF%95/dbx%E4%BD%A0%E5%A5%BD`
—— 前端把返回的字符串当**文件夹标题**显示（`Nt(path)` 取 basename），
用户看到的就是 `%E6%B5%8B%E8%AF%95` 这种"乱码"。

修法：`pickDirectory` 返回**解码后的 URI**（`decodeURIComponent`，工程里 `importer.ets` 已在用；
仍保留 `file://` 形态），所以显示正常；**能不能读由 11.3 的探测决定，不依赖这个返回值**。

### 11.3 fs 到底认哪种形式？—— 不猜，**逐个探测 + 记日志**

实测事实：`fileUri.FileUri(uri).path` 能把 URI **正确解码**成真实路径
（`/storage/Users/currentUser/测试/dbx你好`）。但"fs 认不解码的 URI / 解码后的 URI / 真实路径"
**没有文档保证**，而且这正是权限模型的关键。

所以 `candidateForms()` 把候选按可能性排序（缓存命中的可读形式 → 原串 → 解码串 → 两种 URI 的 `.path`），
`probeReadableDir()` / `probeReadableFile()` **逐个试**，命中就记住并写日志：

```
[host] 可读形式命中：索引 0 form=... （共 N 项）
[host] 所有候选形式都读不了：0:... → ... | 1:... → ...
```

全部失败时把**每个候选各自的报错**一起抛出 —— 一眼能分辨是"形式不对"还是"权限不够"。

### 11.4 补上"打开文件"：契约同样取自权威实现

从 `src-tauri/src/commands/external_sql.rs` 与产物里的实现读到：

```js
// 上游 tauri 实现
async function z(e,t){ let n=await L(`read_external_sql_file`,{path:e,maxSizeBytes:t});
  if(n.kind===`tooLarge`) throw new c(n.sizeBytes,n.maxSizeBytes); return {content:n.content,version:n.version} }
function Pr(e,t){ return (await z(e,t)).content }
```

→ 新增两个能力（前端 `jt()` 用的是快照那支，两个都声明上，日志会告诉我是哪个）：
| 能力 | 返回 |
|---|---|
| `api:readExternalSqlFileSnapshot` | `{content, version}`（`version` = `size-mtime`，供保存时冲突检测） |
| `api:readExternalSqlFile` | 只回内容字符串（对齐 `Pr`） |

⚠️ **已知差异**：上游"文件过大"回 `{kind:'tooLarge',...}`，前端会认成专门错误并走「大文件执行」分支；
我们改成直接抛一句人话 → 超大文件显示 `sqlOpenFailed` 而不是那个专门分支。**记入 P3 待办。**

### 11.5 顺带修：`ret()` 不能无条件 `JSON.parse`

`api:readExternalSqlFile` 的返回值**本身就是文件内容**，内容可能恰好是合法 JSON
（比如一个只写了一个数字的 `.sql`）→ 无条件 parse 会把它变成数字传回前端。
改成**只把"对象/数组"当 JSON**，其余保留原字符串。

### 11.6 又踩了一次模板字符串（自查命令拦住了）

改 `ret()` 时注释里又写了反引号 → 模板提前闭合。这次**自查命令先报了出来**
（模板内反引号: 2），直接定位到，没再花时间猜。命令见 §10.4。

### 11.7 第三轮联调：又两个宿主 bug，都是**自检抓出来的**（2026-09-18，webui **v16**）

韩老师接着反馈：「无法重命名」「无法打开 … 路径上多了 `file://docs`」。查下来是三类问题：

**① 还有第三道门，而且它没有提示文案**

「打开文件」的判据是 `async function jt(e){if(_())try{…}` —— **没有 else、没有 toast**，
所以非桌面端点上去就是"什么都没发生"。前两轮我只找了**带提示文案**的门
（`sqlFileTree.desktopOnly`），而这道门的特征只是"整个文件里 `_()` 的第 3 个调用点"。

> **教训**：找门不能只按提示文案搜。`grep -o 'if(_())' assets/<组件>.js`
> 这种**只按判据形态**扫一遍，才能把"静默失效"那种门也捞出来。

**② `file://docs` 那截是"回给前端的字符串"选得不好**

上一轮我把 percent 编码的 URI 解码后回给前端，解决了中文乱码；但解码后的 **URI**
仍然带着 `file://docs` 前缀，而前端会把它当**路径**显示（标题 + 副行 + tooltip）
→ 用户看到"路径上多了 file://docs"。

正解：回**真实路径**（`/storage/Users/currentUser/测试/dbx你好`）。
理由有两条，都是实测的：
1. 日志早就证明 `fs` 吃真实路径（`可读形式命中：索引 0`）—— 不需要 URI 形态；
2. 树里子节点的 `path` 本来就是用真实路径拼的 → 全程形态一致，不再来回转换。

**③ 🔴 `fs.accessSync` **返回 boolean，不抛错** —— 我写成"能调用就 true"，于是 `exists()` 恒为真**

```
[selftest] create 抛错：Error: 已存在同名文件：made.sql
[selftest] rename 前：target(.../bridge-manage-1789741922880/renamed.sql) 存在=true
```

**在一个刚建出来的空目录里报"已存在"** —— 这就是线索。根因是 SDK 签名：

```ts
declare function accessSync(path: string, mode?: AccessModeType): boolean;   // 不存在时返回 false，不抛
```

我写的是：
```ts
try { fs.accessSync(p); return true; } catch { return false; }   // ← 恒为 true
```
正确写法：`return fs.accessSync(p);`（仍在 try 里，防其它 BusinessError）。

**修好后**：create 重名、rename 目标已存在这两个分支立刻正常。

### 11.8 自检本身也补了两条纪律

- **数步骤自检要带日志**：manageTest 每步都写 `[selftest] …`，
  所以"空目录里报已存在"这种荒谬现象**一眼可见**，不用推理。
- **数步骤断言必须挂前置条件**：`create 重名被拒` 依赖"上一步真的建出了文件"；
  前置没成立时**显式说明并判失败**，不能让"什么都没建出来"看起来像"重名被正确拒绝"。
  这正是 §6.15.1 ⑩ 那条假绿形态，这次在自己的自检里又遇到一次。

最终：`verify-bridge-p0.mjs` **10/10**（通道 8 项 + 扫描算法 7 项 + 管理类 8 项）。

---

## 12. 「执行 SQL 文件」为什么必失败：web 后端的「已上传」闸门（2026-09-18，webui **v17**）

韩老师报：「执行 sql 文件报错」「在文件浏览器显示也报错」。查下来是**两个完全不同的问题**。

### 12.1 「执行 SQL 文件」= 后端路径闸门，**跟桥无关**

这条**根本不经过宿主桥**：`executeSqlFile` 在 web 分支是 `POST /api/sql-file/execute`（不是桩）。

后端 `crates/dbx-web/src/routes/sql_file.rs`：

```rust
fn validated_uploaded_sql_path(data_dir: &Path, file_path: &str) -> Result<PathBuf, AppError> {
    let tmp_dir = data_dir.join("tmp").canonicalize()?;
    let canonical_path = path.canonicalize()?;
    if !canonical_path.starts_with(&tmp_dir) {
        return Err(AppError::from("File path must be inside the uploaded SQL directory".to_string()));
    }
    Ok(canonical_path)
}
```

**只接受 `<dataDir>/tmp/` 之下的文件。** 实测（一次性探针，`spike/bridge/`）：

| 传什么 | 结果 |
|---|---|
| 应用外真实路径 `/storage/Users/currentUser/测试/dbx你好/23.sql` | **500 / 23ms**，detail = `File path must be inside the uploaded SQL directory` |
| 不存在的路径 | **500 / 7ms**，detail = `No such file or directory (os error 2)` |

**为什么桌面端没这个问题**：两边走的不是同一条路 ——

```js
// tauri-qUUuo0uR.js（桌面）
function yp(e){ return L(`execute_sql_file`,{request:e}) }              // Tauri 命令，Rust 直读真实路径
async function bp(e,t){ return L(`execute_sql_files`,{request:e,filePaths:t}) }

// http-DVUuPqNe.js（我们）
async function Ks(e){ return A(`/api/sql-file/execute`,{request:e}) }   // HTTP，撞闸门
```

Tauri 命令没有这道闸（它假定本机用户本来就能访问自己的文件）；web 后端有闸（它假定请求来自远端，
不能让任意路径被读）。**同一份前端，桌面能用、我们必失败。**

同一个闸门还守着 `/api/sql-file/tables`（`inspect_sql_file_tables`，后端 line 75）——
所以"看这个文件里有哪些表"同样会 500。

### 12.2 修法：补上上游语义里的「上传」这一步

**不改 Rust**（省 26min），走宿主桥：

| 层 | 改动 |
|---|---|
| 宿主 | 新增 **`api:stageSqlFileForExecution(path)`** → 把文件复制到 `<dataDir>/tmp/harmony-sql/<ts>-<name>` 并返回新路径；顺手清掉超过 1 小时的残留（`pruneStaging`） |
| 前端 | `patch.mjs` 规则④：`Ks` / `Js` / `qs` 三处在调后端前把路径换成 stage 后的（`_hStage` 助手；宿主**没声明**该能力时原样传，行为与打补丁前一致） |

语义上这不是 hack —— 上游流程本来就是"**先把文件交给后端，再执行**"，
桌面端由用户手动选/传文件完成，这里由系统选择器授权后自动完成。

### 12.3 决定性验证：**不依赖人工点击**

自检（`bridge:selftest`）里新增一步 stage，验两条：路径落在 `<dataDir>/tmp/` 之下、文件真的存在。

再拿自检刚 stage 出来的那个文件**直接打后端接口**（`spike/bridge/verify-stage-gate.mjs`）：

```
端口: 39701
stage 目录内容: 1789743092973-renamed.sql
[staged 路径（宿主视角）] → 200 138ms  {"executionId":"probe-staged"}
  ✅ 过了闸门（已进到业务层）
```

修复前同一条路径是 `500 / 23ms` 被拒 —— **对照成立**。

### 12.4 「在文件管理器中显示」= 桩，做了探针式第一版

这条**是**桥的事，而且门已经被 v15/v16 的补丁放行了，所以直接撞上 http 桩：

```js
async function Nr(e){ throw Error(`Reveal in file manager is only available in the desktop app.`) }
```

补丁③把 `if(!_()){…desktopOnly…}` 放宽之后，`X(path)` 就会去调 `Ee(path)` = 上面这个桩，
于是用户看到一句**英文**（桩文案是硬编码英文，跟界面语言无关）。

新增 `api:revealPathInFileManager`，**探针式第一版**：用 `startAbility` 请系统文件管理器
打开**所在目录**（`file://docs<dir>`）。与桌面端的语义差异写在注释里：桌面会**高亮选中**该文件，
鸿蒙未必接受"定位到文件"的意图，所以先退一步只求"打开到那个目录"。

成败都写进 `bridge-probe.log`（`[host] reveal 已发起` / `[host] reveal 失败`），下一轮据此定形态。

### 12.5 复现 / 回归工具（上游升级后可重跑）

```sh
node spike/bridge/verify-bridge-p0.mjs      # 通道 + 能力表 + 扫描算法 + 管理类 + stage
node spike/bridge/verify-stage-gate.mjs     # 用 stage 出来的文件打后端，验闸门放行
node spike/webpatch/repack.mjs              # 打包自检 36 项
node spike/webpatch/verify-deployed.mjs     # 真机取证（从应用自己的 HTTP 服务取产物）
```

⚠️ `verify-stage-gate.mjs` 依赖"自检刚跑过、`<dataDir>/tmp/harmony-sql/` 里有文件"，
所以要在应用**刚启动完**（或点过自检）之后跑。

### 12.6 一处断言被真机取证纠正

`repack.mjs` 里写的是 `_h.supports(\`api:stageSqlFileForExecution\`)`（唯一），
`verify-deployed.mjs` 里图省事写成 `` `api:stageSqlFileForExecution` `` —— 而它在代码里出现 **2 次**
（`supports` 与 `call` 各一次），于是 `=== 1` 失败、报假红。

**同一件事在两个脚本里用不同强度的断言 → 弱的那条先炸。** 已统一成与 repack 一致的写法。

### 12.7 「在文件管理器中显示」第一版翻车：`viewData` 会弹「打开文件方式」

第一版的 want 是：

```ts
{ action: 'ohos.want.action.viewData', uri: 'file://docs<dir>', entities: ['entity.system.browsable'] }
```

`startAbility` **没报错**，日志也写了"reveal 已发起" —— 但韩老师看到的是**「打开文件方式」选择器**。

**根因**：`viewData` 的语义是"查看这段数据"，系统会找**所有**能处理它的应用让用户挑；
`entities: ['entity.system.browsable']` 更是明说"可浏览的"，等于主动邀请 chooser。

**修法**：**显式指定 `bundleName`**，系统把 intent 直接投给它。包名实测自设备：

```sh
hdc shell "bm dump -a | grep -i file"
#   com.huawei.file_assistant / com.huawei.fileencryptionmanage
#   com.huawei.hmos.filemanager            ← 用它
#   com.ohos.UserFile.ExternalFileManager
```

顺带把第一版那处笨拙写法也修了：原来拿 `probeReadableDir()` 去试**文件**，会刷出
`所有候选形式都读不了：… → Error: Not a directory` 这种**吓人但无害**的日志。
现在先 `statSync().isDirectory()` 判类型，判不出才按文件取父目录。

**教训（比 bug 本身重要）**：

> **`startAbility` 不报错 ≠ 功能做对了。**
> 第一版日志写着"已发起"，看起来一切正常，实际用户看到的是完全无关的界面。
> 凡是"把意图投递给系统、由别的应用呈现"的能力，**必须由人在界面上确认**——
> 日志只能证明"我发了"，证明不了"它对了"。
> 本版日志文案已改成 `已投递给 xxx（startAbility 未报错；**是否定位到目录需界面确认**）`。

### 12.8 「执行 SQL 文件」的第二轮：日志证明**前端根本没发请求**

韩老师反馈"执行 SQL 文件也不对，下面报错、上面也没显示本文件"。查日志（`bridge-probe.log`）：

```
14:59:23 / 14:59:28  onCall cap=api:revealPathInFileManager      ← 点了"在文件管理器中显示"
14:59:27 / 15:00:05  onCall cap=api:readExternalSqlFileSnapshot   ← 读文件（打开文件用）
```

**没有 `executeSqlFile`、没有 `stageSqlFileForExecution`、没有 `sql-file/tables`**；
而且 `[console]` 一行都没有（前端**没有未捕获异常**）。→ **请求根本没发出去**，
报错是前端自己捕获后弹的 toast/对话框内联错误。

**已查明的机理**（供下一轮用）——

1. 右键「执行 SQL 文件」= `Mt(path)`，它**只设置状态**：
   ```js
   function Mt(e){ let t=de(e, e=>!!dt.getConfig(e), ue()); dt.sqlFileSource={connectionId:t.connectionId, database:t.database, filePath:e} }
   ```
   → 由 `useDialogSources` 的 watcher 打开 `SqlFileExecutionDialog`
   （props：`prefillConnectionId` / `prefillDatabase` / `prefillFilePath`）。
2. **连接是空的，而且这是设计如此**：`de(path, pred, fallback)` 从
   `localStorage['dbx-external-sql-file-targets-v1']` 查"这个文件属于哪个连接"，
   查不到就返回 fallback —— 而那个 fallback（`ue()`）是**常量空对象** `{connectionId:'',database:''}`。
3. 对话框的连接预填逻辑也是"有 `prefillFilePath` 就留空"：
   ```js
   function Fr(){ return x.prefillConnectionId&&q.some(e=>e.id===x.prefillConnectionId) ? x.prefillConnectionId
                      : x.prefillFilePath ? '' : q[0]?.id ?? '' }
   ```
   → **必须由用户手动选连接**。
4. 🔑 `SqlFilePanel` 只 import 了 `externalSqlFileTarget` 的**读**（`i`=`de`），
   **没 import 写**（`r`）；写入口只在 App / SqlLibraryPanel / index 里 ——
   也就是说**"从外部文件夹打开"这条路上，目标表本来就没人写**。
   桌面端同样如此（用户得手动选连接），不是鸿蒙特有的问题。

**待韩老师确认**：报错文案 / 对话框里「连接」下拉是否有可选项 / "上面没显示本文件"指的是对话
框上方的「文件」字段，还是打开文件后的编辑器内容区。

---

## 13. 「执行 SQL 文件」的真正第一道坎：previewSqlFile 只认 File 对象（webui **v18**）

§12.8 只查到"前端没发请求"，缺的是**那行报错文案**。韩老师给了截图，一句话定位：

```
previewSqlFile in web mode requires a File object, not a file path
```

### 13.1 它是什么

`http-DVUuPqNe.js`（web 分支）：

```js
async function Gs(e){
  if (typeof e === 'string') throw Error('previewSqlFile in web mode requires a File object, not a file path');
  let t = new FormData; t.append('file', e);
  let n = await fetch('/api/sql-file/preview', {method:'POST', body:t});
  if (!n.ok) throw await N(n);
  return n.json();
}
```

**web 版是「浏览器上传」模型**：只认 `<input type=file>` 给的 `File` 对象，不认路径 ——
跟后端 `validated_uploaded_sql_path` 是**同一个设计前提**（文件必须由浏览器传上来）。

我们的文件在应用外（系统选择器授权的真实路径），**没有 File 对象** →
对话框一打开就报这句。于是「上面没显示本文件」（预览失败）+「下面报错」是**同一件事**。

> 这也解释了 §12.8 的日志为什么"一条 console 报错都没有"：错误被前端捕获后
> 只当了 toast / 对话框内联文案，**没走 console**（所以 `onConsole` 落盘抓不到）。
> **以后遇到"用户说报错、日志却干净"，第一件事就是请他给文案或截图。**

### 13.2 修法：用宿主读的内容**现造一个 File**，调用方一行不改

```js
if (_h && typeof e === 'string' && _h.supports('api:readExternalSqlFile')) {
  let _c = await _h.call('api:readExternalSqlFile', e);          // 宿主读内容
  let _n = String(e).split('/').filter(Boolean).pop() || 'script.sql';
  e = new File([_c], _n, {type:'text/plain'});                    // 现造
}
```

保留原来那句 `typeof e === 'string'` 的判断作兜底 —— **宿主没这个能力时行为与打补丁前一致**。

### 13.3 这一步通了之后，整条链就顺了（两半证据都有）

```
前端补丁⑤ 造 File
  → 上游原生 multipart 上传
  → 后端写进 <dataDir>/tmp/sql_file/ 并返回该路径
  → 执行时用这个路径 → 天然过闸门
```

`spike/bridge/verify-preview-upload.mjs`（新增，可重跑）实测：

```
POST /api/sql-file/preview → 200 / 66ms
  {"fileName":"probe-preview.sql",
   "filePath":"…/dbx/tmp/sql_file/probe-preview-0581c933….sql",
   "preview":"select 1;\n","sizeBytes":10}
  ✅ filePath 在 <dataDir>/tmp/ 下
```

→ 所以 §12 的规则④（stage）**退化成兜底**，正常不会再被触发。

### 13.4 顺手做的两件小事

- **注入脚本自证构造器可用**（`diag` 里加 `fileCtor` / `blobCtor`）—— 真机日志实测
  `fileCtor = function, blobCtor = function`，`new File(...)` 这个前提**不用再靠猜**。
- 宿主 `stageSqlFileForExecution` 遇到源**已在 `<dataDir>/tmp/` 下**时直接返回原路径（少一次拷贝）。

---

## 14. 方法修正：清单驱动，而不是报错驱动（2026-09-19 凌晨）

韩老师一句话点到根子上：**「这样一个一个修也不是回事啊，上次我给你的案例项目怎么做的」**。

回头看这一轮联调，确实是"撞一个修一个"：
`listSqlFilesInFolder` → `create/rename/delete` → 第三道门 → `executeSqlFile`（闸门）→
`previewSqlFile`（File 对象）→ 调用约定（漏方括号）→ 下一个本该是 `writeExternalSqlFile`……

### 14.1 案例项目怎么做的（详见 `docs/OHOS-PEER-NOTES.md`）

| # | 他们 | 为什么有效 |
|---|---|---|
| ① | **改源码，按「判据」接，不按 API 接** | 判据一转，所有依赖它的调用点一次性生效 |
| ② | **判据拆两层**（真 Tauri 能力 / 宽桌面语义） | 避免"桌面模式为真 ⇒ 可调 @tauri-apps/*"到处抛 |
| ③ | **有「同步必查清单」** | 上游升级后不回归 |

**他们也不是银弹** —— 他们踩的是"上游同步后被覆盖"，所以才需要那份清单。

### 14.2 我们的路线同构，但漏了一环

`$()` 汇聚点就是我们的"判据层"（一次覆盖 784 个 API、加能力零前端改动）。
**但"要接管哪些 API"必须先列全** —— 早先只声明了"撞到过的"，于是汇聚点的威力没发挥，
退化成事实上的逐个补。**这不是"改产物"路线的锅，是没做清单这一步。**

**另一处更弱的是错误可见性**：前端 toast / 对话框内联报错**不走 console** →
`onConsole` 落盘抓不到 → 只能靠用户截图（本轮两次定位都是靠截图才拿到的）。

### 14.3 清单工具：`spike/webpatch/list-api-gaps.mjs`（可复跑）

```sh
node spike/webpatch/list-api-gaps.mjs ExternalSql
```

```
=== 名字含「ExternalSql」的 API：5 个（|$()| 包装总数 784）===
  ❌ 桩（不接必炸）  inspectExternalSqlFile
  ✅ 已接           readExternalSqlFile
  ✅ 已接           readExternalSqlFileSnapshot
  ❌ 桩（不接必炸）  saveExternalSqlFile
  ❌ 桩（不接必炸）  writeExternalSqlFile

缺口 3 个：inspectExternalSqlFile, saveExternalSqlFile, writeExternalSqlFile
```

它从**能力表源码**（`BRIDGE_CAPS`）与**未打补丁的原始产物**两边读，所以不会自我欺骗。
⚠️ **关键词要选准**：`Sql` 会匹配 84 个（大量 `buildXxxSql` 是进程内 SQL 生成，不需要桥）；
`ExternalSql` / `SqlFile` 才是"文件链"。

### 14.4 下一批（按清单一次做完，不再等用户撞）

契约已读齐（`src-tauri/src/commands/external_sql.rs`）：

```js
inspect_external_sql_file {path}                    → ExternalSqlFileStatus::Present{sizeBytes,modifiedNs} | Missing
write_external_sql_file   {path, content, expectedContentHash, expectedMissing}   ← 保存**回原文件**
save_external_sql_file    {defaultFileName, content, filterExtension}             ← **另存为**（弹保存框）
```

| 缺口 | 实现要点 | 新依赖 |
|---|---|---|
| **`writeExternalSqlFile`** | 带**冲突检测**：要 `SHA256(当前内容)` 与 `expectedContentHash` 比对，不符返回 `Conflict{currentVersion}` | 🔴 **SHA256**（`@kit.CryptoArchitectureKit` 的 `cryptoFramework.createMd('SHA256')`，异步） |
| `inspectExternalSqlFile` | `statSync` → present/missing（注意 `modifiedNs` 是**纳秒**，`statSync().mtime` 是秒） | 无 |
| `saveExternalSqlFile` | 另存为 → 要**保存对话框** `DocumentViewPicker.save()` | 要查 SDK |

**并且发现一处已实现的契约不符**（同一个根因 —— 当初没把契约列全）：

```rust
// write_external_sql_file 的冲突检测要的是 SHA256：
expected_content_hash.as_deref().is_some_and(|expected| expected != current_version.content_hash)

// 而 ExternalSqlFileVersion 是**对象**：
struct ExternalSqlFileVersion { size_bytes, modified_ns, content_hash }
```

我们 `readExternalSqlFileSnapshot` 的 `version` 实现成了字符串 `"8-1789742212"`（size-mtime）。
**形状不对 → 保存时会拿它当 `expectedContentHash` 去比 → 语义错**。

→ 下一批要把 `version` 改成 `{sizeBytes, modifiedNs, contentHash}`（先确认前端只是不透明传递它）。

### 14.5 新增两条纪律

1. **改/加能力前先跑 `list-api-gaps.mjs`**，把这条链的 API 列全 —— **别让用户当报错发现器**。
2. **每次改注入脚本后立刻跑转义自查命令**（§10.4）。本轮又踩了一次"注释里写反引号"
   （`` `$()` ``），报出来是一堆 `Rollup Error: Unexpected token`；
   **构建前跑过自查就不会发生** —— 这次是忘了跑。

### 12.9 reveal 第三版：必须按文件管理器**注册的 skill** 来（v20）

前两版翻在同一处，日志给的是硬证据：

```
v17 一版：viewData + file://docs/...（**不带** bundleName）
  → 实际弹「打开文件方式」选择器（韩老师："打开后是显示打开文件方式 完全不对"）

v19 二版：同上但**显式** bundleName
  → [host] reveal 失败 bundle=com.huawei.hmos.filemanager uri=file://docs/...
           ：Error: No matching ability is found.
```

**为什么**：want 的匹配是 **action + entities + uri 三元组**，而文件管理器的 `viewData`
skill 绑在**它自己的 scheme** 上 —— 设备实测：

```sh
hdc shell "bm dump -n com.huawei.hmos.filemanager"
```
```json
"skills": [
  { "actions": ["ohos.want.action.viewData"], "entities": [],
    "uris": [{ "scheme": "filemanager", "host": "openDirectory" }] },   // ★ 就是它
  { "actions": ["action.system.home"], "entities": ["entity.system.home"] }
]
// abilities 里有 MainAbility / FilePickerAbility / DetailsAbility / …
```

我们的 `file://` scheme **不匹配** → "No matching ability is found"。

**正解（华为开发者联盟 + 开源实践一致的写法）**：

```ts
const uri = fileUri.getUriFromPath(dir);              // 官方 API 生成，别手拼（会做 percent 编码）
const want: Want = {
  bundleName: 'com.huawei.hmos.filemanager',
  abilityName: 'MainAbility',
  parameters: { 'fileUri': uri },                     // ← 目标放在 parameters 里
};
await abilityContext.startAbility(want);
```

效果 = "弹出资源管理器 → 定位到文件所在目录并选中该文件"（**正好就是桌面端 reveal 的语义**）。

**方法论收获（已写进技能）—— 别猜 want，去读 bundle 自己声明的 skill：**

```sh
bm dump -a | grep -i file                      # ① 先找 bundle 名
bm dump -n <bundle> | grep -A 20 '"skills"'    # ② 再读它的 actions / entities / uris
```

比翻文档快、比猜准。**凡是"拉起某个系统应用并带参数"的能力，都该先做这一步**——
这一步做了，前两版那两次来回就都不需要。

---

## 15. reveal 第四版：走 deep link（`openLink`），不是 Want

韩老师一句「我说我提供的 demo 项目是怎么做的」，逼我去读案例项目的**源码** ——
之前只读了它的 `AGENTS.md`（那只是摘要，明确写着"如需确认实际实现应去源码检索"）。
收获比预期大得多。

### 15.1 他们怎么做"离开应用"：`openLink`，不是 startAbility

`harmony/dbxohos/entry/src/main/ets/services/WindowBridge.ets`：

```ts
/** Open an external URL in the system default browser. HarmonyOS HAP cannot
 *  install/custom-install downloads from inside the WebView, so links that must
 *  leave the app are handed to the OS browser. */
openExternal(url: string): void {
  const context = WindowBridge.appContext;
  if (!context) { hilog.warn(DOMAIN, TAG, 'openExternal ignored: app context unavailable'); return; }
  try {
    context.openLink(url).then(...).catch(...);      // ← openLink
  } catch (err) { ... }
}
```

**全程没有 Want / startAbility / bundleName / action** —— 只有一个 `openLink(url)`。

而文件管理器注册的正是 **deep link**（设备实测 skill：
`uris:[{scheme:'filemanager', host:'openDirectory'}]`）→ **所以 reveal 该走 `openLink`**：

```ts
await abilityContext.openLink('filemanager://openDirectory', {
  appLinkingOnly: false,
  parameters: { 'fileUri': uri },          // uri = fileUri.getUriFromPath(dir)
});
```
（`startAbility` + `MainAbility` 保留为兜底，日志会记是哪条路成功的。）

### 15.2 这个功能翻了四版，对照表

| 版本 | 做法 | 结果 |
|---|---|---|
| 一版 | `viewData` + `file://`（**无** bundle） | 弹**「打开文件方式」选择器** |
| 二版 | 同上 + **显式 bundleName** | `Error: No matching ability is found` |
| 三版 | 显式 `MainAbility` + `parameters.fileUri` | 未验证（思路就错了） |
| **四版** | **`openLink('filemanager://openDirectory')`** | 待确认 |

**方法论**：skill 里声明的是 **`scheme` / `host`**，那就该用 **`openLink`** 去打开 deep link,
而不是拿 action/entities/uri 硬凑 `Want` 的三元组。

### 15.3 顺带学到的：案例项目的桥模型

| 维度 | 案例项目 | 我们 |
|---|---|---|
| 桥对象 | `dbxNativePrefs`(2 方法) + `dbxNativeWindow`(13 方法)，**都不用 `asyncMethodList`** | 1 个 `__dbxHost`，id + `runJavaScript` 回填 |
| 方法返回 | **多为 `void`**（内部 `promise.then().catch()` fire-and-forget）；只有纯内存读才 `return`（`isMaximized(): boolean`、`getBottomNavHeight(): number`） | 全部走回填 —— 因为我们的能力都是"**异步 + 需要结果**" |
| 能力表 | 就是 `methodList` | `BRIDGE_CAPS` |
| 注入 | `javaScriptOnDocumentStart` × 7 条，全部 `scriptRules: ['*']` | 1 条，`['*', 精确 origin]` |
| 就绪判定 | `#root.childElementCount>0` + 15s 超时 + 4s code cache 预热 | 有 boot-trace，但那套没抄 |
| 外部跳转 | `context.openLink(url)` | 现在也改成 openLink |

**两点结论**：
1. **回填机制对我们仍是必要的** —— 他们的桥方法要么是 fire-and-forget，要么是纯内存读；
   我们的能力（列目录/读文件/选目录）是"异步 + 必须把结果交给页面"，同步返回值给不了。
2. **但学到一条**：**能用 `openLink` 的地方，别去凑 `Want`**。

**仍待抄**（§12.5 列过）：2in1 窗口工具栏那套、启动三件套、`inject_modulepreload.py`、CI 建 dist。

---

## 16. SQL 库的「导入本地文件夹 / 导出 SQL 库」（2026-09-19 凌晨，webui **v20**）

韩老师报：「SQL 库里面也有没适配的 —— 导入本地文件夹、导出 SQL 库」。

### 16.1 先跑清单：这条链只有 3 个桩

```sh
node spike/webpatch/list-api-gaps.mjs SavedSql     # 12 个，其中 9 个是走服务端的真接口
```

真正的桩只有 `loadSavedSqlFilesForSync` / `openSavedSqlStorageDir` / `syncSavedSqlDirectory`。
**用户看到的那两句提示，来自 `SqlLibraryPanel` 里的 4 道门，不是桩本身。**

### 16.2 🔴 判据是**宽语义**，跟 SQL 文件面板不是同一个

```js
// SqlFilePanel（v15/v16 处理过）：_() = isTauriRuntime（严格）
// SqlLibraryPanel（本次）：      se() = isDesktopRuntime（宽语义 = tauri ∨ harmony）
if(!se()){T(w(`sqlLibrary.desktopOnly`),4e3);return}
```

`se()` 在这个文件里出现 **11 次**，只有这 4 次是门：
导出库/目录(`tn`) · 从本地文件夹导入(`on`) · 选同步目录(`sn`) · 打开同步目录(`ln`)。

> **绝不能为了放开它们去注入 `__HARMONY_DESKTOP__`** —— 那会让另外 7 处宽语义判据
> （以及其他文件里的）一起为真，正是**同业踩过的坑**：
> 「上游新增桌面功能只判宽语义就去调 `@tauri-apps/*`，在鸿蒙上必抛，还会被 `App.vue`
> 启动期的 try/catch 吞成一句完全无关的提示」。
> → 做法是**逐处放宽**（锚点 `sqlLibrary.desktopOnly`，expect 4），与 v15/v16 对
> `SqlFilePanel` 的处理一致。

### 16.3 「导入」几乎现成，「导出」需要 3 个插件能力

反查确认导入用的两个 API **我们都已经有了**：

| 前端符号 | 真身 | 状态 |
|---|---|---|
| `Me`（枚举目录，返回 `{name,path,is_dir,children}`） | `listSqlFilesInFolder` 的形状 | ✅ 已接 |
| `ke` = `jM` | **`$('readExternalSqlFile')`**（barrel 里直接读到） | ✅ 已接 |

**所以「导入本地文件夹」只差放开那道门。**

「导出」则整条链建在 Tauri 插件上：

```
plugin:path|join → plugin:fs|mkdir → plugin:fs|write_text_file
```

⚠️ **一个容易看错的点**：`@tauri-apps/api/path` 的 `join` **也走 invoke**
（`path-DWNhiY0S.js` 里是 `e('plugin:path|join',{paths})`），**不是纯 JS 拼接** ——
我是读产物才确认的，一开始以为它不用管。

→ 新增三个垫片能力（命名为 `<域>:<语义>`，沿用 `dialog:pickDirectory` 的先例）：

| 能力 | 宿主实现 |
|---|---|
| `path:join` | POSIX 拼接（跳空串、首段保留绝对性、其余段去两侧斜杠） |
| `fs:mkdir` | `fs.mkdirSync(p, recursive)`；已存在不算失败（幂等） |
| `fs:writeTextFile` | 父目录缺失时补建 → `openSync` + `writeSync` |

**只补这两个 fs 方法**：fs 插件里其余 20 多个走 `FileHandle/rid` 那套
（`open` 拿句柄再 `read`/`write`），宿主侧要模拟句柄，复杂度高一个量级。
等"真需要它的功能"凑够了再做（那才是 §14 里说的"乙方案"）。

### 16.4 验收：三层，都不依赖人工点击

```
spike/bridge/verify-bridge-p0.mjs   → 10/10（管理类自检 **15 过 / 0 败**，含垫片五项）
spike/webpatch/repack.mjs           → 47/47（新增 8 条 v20 断言）
spike/webpatch/verify-deployed.mjs  → 全部通过（从设备 HTTP 服务取产物验，含 v20 八条）
```

管理类自检里新增的一段是**真做一遍导出链**（在自家沙箱，不碰用户目录）：

```
path:join 拼出 POSIX 路径 → fs:mkdir 递归建目录（父目录不存在也能建）
→ fs:writeTextFile 落盘 → 读回来内容一致 → 重复 mkdir 幂等
```

### 16.5 踩到的一个补丁坑（语法检查拦住的）

`fs:mkdir` 那条补丁，我第一版把 old 锚点写成**从反引号开始**
（`` `plugin:fs|mkdir`,{path:…})} ``），而 new 里又包含了 `await e(` ——
两个叠加就变成了 `await e(let _h=…)` 这种语法错误。
**`patch.mjs` 的语法检查直接拒了写盘**（`!! 语法检查失败，跳过写盘`），没让它进包。

> 教训：**old 与 new 必须覆盖同一段边界**。原函数是语句式的（没有 `return`）时，
> 只换参数段会把前面的 `await e(` 留在外面 —— 锚点要连同它一起写。

### 16.6 剩一步要人工

右键 SQL 库面板空白处 → 试这两个菜单项：

| 菜单 | 预期 |
|---|---|
| **导出 SQL 库** | 起目录选择器 → 选空目录 → 目录里出现按库结构建的 `*.sql` 树 |
| **从本地文件夹导入** | 起目录选择器 → 选一个含 `.sql` 的目录 → 库面板里出现这些文件 |

失败形态（可区分）：
- 弹「此功能仅在桌面端可用」→ 补丁⑥没生效（门没放宽）
- 选完目录没反应/报 `is not a function` → 补丁⑦⑧没生效（垫片没接上宿主）
- 选完报权限错 → 看 `bridge-probe.log` 的 `[host] 建目录 / 写文件` 那两行

**未做**：`sn`/`ln`（选择/打开同步目录）—— 还要 `desktopSettings.saved_sql_sync_dir`
的读写 + 整库同步逻辑，比前两个重，韩老师也没报。
