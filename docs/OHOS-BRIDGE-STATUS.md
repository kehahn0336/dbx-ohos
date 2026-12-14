# 宿主桥 · 阶段记录与改造方案

> 更新：2026-09-19 00:40 · webui **v21** · 提交 `5a87dd8`
> 细节在 `OHOS-HOST-BRIDGE.md`（逐轮实现与踩坑）；本文只放**现状 / 对照 / 方案**。

---

## 一、现状：已接能力与验收

### 1.1 能力表（17 项，`BRIDGE_CAPS`）

| 能力 | 契约来源 | 状态 |
|---|---|---|
| `bridge:selftest` | 自检（扫描算法 / 管理类 / 垫片 / 网络通路） | ✅ |
| `dialog:pickDirectory` | `DocumentViewPicker` + `DocumentSelectMode.FOLDER` | ✅ 真机验过 |
| `dialog:pickFile` | `DocumentViewPicker` + `DocumentSelectMode.FILE`（**带回真实路径**，无后缀过滤） | ✅ 设备侧断言 |
| `api:listSqlFilesInFolder` | `src-tauri/src/commands/list_sql_files.rs` | ✅ 自检 7 项 |
| `api:readExternalSqlFileSnapshot` | 同上 `external_sql.rs` | ✅ |
| `api:readExternalSqlFile` | 同上 | ✅ |
| `api:createSqlFileInFolder` | 同上（create_new 语义） | ✅ 自检 |
| `api:renameSqlFileInFolder` | 同上 | ✅ 自检 |
| `api:deleteSqlFileInFolder` | 同上 | ✅ 自检 |
| `api:stageSqlFileForExecution` | 后端闸门 `validated_uploaded_sql_path` 的补偿 | ✅ 过闸门实测 |
| `api:revealPathInFileManager` | 文件管理器 skill（`openLink`） | ⚠️ 待界面确认 |
| `path:join` / `fs:mkdir` / `fs:writeTextFile` | Tauri 插件垫片 | ✅ 自检 |
| `fs:write_text_file` / `fs:write_file`（写） | plugin-fs v2 | ✅ 2026-11-07 导出配置真机验过 |
| `fs:read_file` / `fs:read_text_file`（读） | plugin-fs v2 | ✅ 2026-11-07 导入配置真机验过 |
| `fs:stat` | plugin-fs v2（接 `api:inspectExternalSqlFile`） | ✅ |
| `export:download` | `<a>+click()` 的承接方 | ⚠️ 本轮改为 fire-and-forget |

### 1.2 前端补丁（`spike/webpatch/patch.mjs`，共 9 组）

| # | 文件 | 锚点 | 作用 |
|---|---|---|---|
| ① | `api-*.js` | `[DBX][api:start]` | `$()` 分派：宿主声明 `api:<名>` 就交给宿主（**通用，加能力零前端改动**） |
| ② | `dist-js-*.js`（dialog 垫片） | `plugin:dialog\|open` | 目录选择走宿主 |
| ③ | `SqlFilePanel-*.js` | i18n `sqlFileTree.desktopOnly` | 两处硬门放宽（expect 2） |
| ③b | 同上 | `async function jt(e){if(_())try{` | **无提示的静默门**（expect 1） |
| ④ | `http-*.js` | `plugin:fs\|mkdir` 等 | `Ks`/`Js`/`qs` 三处执行前 stage |
| ⑤ | `http-*.js` | `requires a File object` | `previewSqlFile` 现造 `File` |
| ⑥ | `SqlLibraryPanel-*.js` | i18n `sqlLibrary.desktopOnly` | 4 道**宽语义**门放宽（expect 4） |
| ⑦⑧ | `path-*.js` / `dist-js-*.js` | `async function n(...t)` / `mkdir` | 垫片三能力 |
| ⑨ | `http-*.js` | `createElement('a')` | 三处导出改走宿主 |
| ⑲ | `DriverStoreDialog-*.js` | i18n `driverStore.choose` | 驱动页「自定义路径 → **选择**」按钮**移除**（picker 到不了 HNP 装出来的 JDK，只保留输入框） |

> ⑲ 是**两个原因叠在一起**的典型：① 门 `if(isWeb)return;`——`isWeb = !isTauriRuntime()`，
> 而 `isTauriRuntime()` 只认 `__TAURI__ / __TAURI_INTERNALS__`，宿主**故意不定义**它，
> 所以所有「桌面专属」门在 ArkWeb 上恒为 web 分支（点了没反应、控制台也没错）；
> ② 选择器走 dialog `open()` 的**文件**模式（无 `directory` 标志），而垫片②只接了目录那条。
> v33 曾把两处都补上（宿主能力 `dialog:pickFile`），**v36 复查后改为直接删按钮**：
> 系统 picker 只能浏览用户可见位置，而鸿蒙的 JDK 来自应用商店 HNP 包（`/data/service/hnp/...`），
> picker 根本到不了 —— 这条交互在本平台没有可用目标，留按钮只会让人点了没反应。
> `dialog:pickFile` 能力保留备用（已过 R3 自检）；文案同步从「选择」改为「填写」。
> `patch.mjs` 的 `rule.file` 现支持 `assets/Name-*.js` 通配（压缩 hash 每次上游构建都变，写死会导致升级后规则全红）。

> 🔴 **换装新产物后 webview 可能还在跑旧 JS**（2026-09-19 v33→v37 踩坑）：端口固定 ⇒ origin 固定
> ⇒ 资源 URL 逐字符相同，版本号 bump 只换**解包目录**、URL 不变 ⇒ webview 吃自己的缓存。
> 表现是「产物在设备上、服务端也是新的，但界面行为是旧的，且宿主零日志零报错」。
> **修法**：`Web(...).cacheMode(CacheMode.Online)` —— ⚠️ 枚举语义极易看错（SDK 原文）：
> `Default=0` 缓存未过期就用缓存；`None=1` **只要**有缓存就用缓存（cache-first，设它反而更糟 ——
> v34 就是这么误设的，导致 v36 删掉的按钮"改不掉"）；`Online=2` **走网络、不缓存** ← 要的是它。
> **验收纪律**：`curl` 到新产物只证明服务端新，**不证明页面在跑它**。

### 1.3 验收（三层，前两层不依赖人工点击）

```
spike/bridge/verify-bridge-p0.mjs    → 11/11   通道 + 能力表 + R1/R2
                                                  + 扫描算法 7 + 管理类 15 + 网络通路 2
spike/webpatch/repack.mjs            → 49/49   打包自检（锚点命中 + 结构断言）
spike/webpatch/verify-deployed.mjs   → 全过    真机取证（从应用自己的 HTTP 服务取产物）
```

**仍需人工的**：系统选择器 / 保存对话框（必须有真实用户手势）。

---

## 二、demo 项目的桥形状（`GetZ110/dbx-ohos`，读自源码）

### 2.1 装配（`pages/Index.ets`）

```ts
Web({ src: this.webSrc, controller: this.controller })
  .javaScriptProxy({ object: this.prefsBridge,  name: 'dbxNativePrefs',
                     methodList: ['getPref','savePref'], controller: this.controller })
  .javaScriptProxy({ object: this.windowBridge, name: 'dbxNativeWindow',
                     methodList: ['minimize','toggleMaximize','close','startMove','isMaximized',
                                  'getBottomNavHeight','getTitleButtonReserveWidth','setDarkMode',
                                  'setThemeModeFromWeb','setAppearanceFromWeb','syncSystemAppearance',
                                  'getEffectiveAppearance','openExternal'],
                     controller: this.controller })
  .javaScriptOnDocumentStart([ /* 7 条，全部 scriptRules:['*'] */ ])
```

### 2.2 桥方法（`services/WindowBridge.ets`）

```ts
// ① 返回 void —— 异步操作 fire-and-forget，错误只写日志
minimize(): void {
  const win = WindowBridge.mainWindow;
  if (!win) { return; }                                    // 没就绪就静默返回
  win.minimize().catch((err: BusinessError) => {
    hilog.warn(DOMAIN, TAG, 'minimize failed: %{public}s', err.message);
  });
}

// ② 需要结果的，只有**纯内存读** —— 同步立即返回
isMaximized(): boolean { return WindowBridge.maximized; }
getBottomNavHeight(): number { return WindowBridge.bottomNavHeight; }

// ③ 系统交互用 openLink，不自己拼 Want
openExternal(url: string): void {
  const context = WindowBridge.appContext;
  if (!context) { hilog.warn(...); return; }
  try { context.openLink(url).then(...).catch(...); } catch (err) { hilog.warn(...); }
}
```

### 2.3 三条设计原则（这是真正值得抄的）

1. **方法名 = 能力名**，预先列进 `methodList`；**不用 `asyncMethodList`**（那个不给 Promise）。
2. **同步返回 / fire-and-forget，二选一** —— 没有 id、没有 pending 表、没有回填。
3. **错误不抛给 JS** —— 写日志 + 静默返回（或返回上一状态值）。

### 2.4 注入脚本的形态

- 注入**不推数据**，而是**页面自己轮询**：`setInterval(syncAppearance, 1000)`。
- `runJavaScript` 只在 `onPageEnd` 里做诊断探针，**不用于业务回填**。

---

## 三、我们的桥 vs demo（差异与代价）

| 维度 | demo | 我们（现状） | 代价 |
|---|---|---|---|
| 桥对象 | 2 个具名（`dbxNativePrefs` / `dbxNativeWindow`） | 1 个 `__dbxHost`（`log`/`echo`/`onCall`）+ 注入的 `__DBX_HARMONY__` | — |
| 能力暴露 | **具名方法**（methodList） | **动态 cap 字符串**（`api:<名>`）+ `call(cap,args)` | 需要 `call()` 入口归一化、参数形状校验 |
| 结果传递 | 同步返回 / fire-and-forget | **id + pending + `runJavaScript` 回填** | pending 表、120s 超时、`ret()` 的 JSON 解析、回填被吞风险 |
| 错误 | 写日志，静默 | reject → 前端 catch | 前端 toast 不进 console，排查靠截图 |
| 加能力 | 改 methodList 一行 | 改 `BRIDGE_CAPS` 一行（前端零改动）✅ | **这一点我们更好** |

**结论**：我们的 `$()` 汇聚点设计（加能力零前端改动）**比 demo 好**，但**传输层（id+回填）比 demo 差** ——
复杂度的绝大部分来自传输层，而它**只在"结果必须交给页面"时才必要**。

而我们 13 个能力里，真正必须回填的只有 **`dialog:pickDirectory` 一个**（等用户点）；
其余全是**同步可算**（`fs.*Sync`）或 **fire-and-forget**（导出落盘）。

---

## 四、改造方案：分层，能同步的同步，能 fire-and-forget 的就不回填

### 4.1 目标形状

```ts
// 具名同步方法（methodList），名字 = 上游 API 名 —— 前端仍可动态取：
//   window.__dbxHost.api_listSqlFilesInFolder(path, filter) -> JSON 字符串
//   或统一前缀 __dbxHost.fs_<apiName>(...)
```

前端补丁①改成：

```js
let _h = globalThis.__DBX_HARMONY__ && globalThis.__dbxHost;
if (_h && typeof _h[e] === 'function') {           // e = 上游 API 名，动态取
  let r = _h[e](...t);                             // 同步返回（或 void）
  if (r === null || r === undefined) return undefined;   // 回落原逻辑
  let o = JSON.parse(r);
  if (o && o.__err) throw new Error(o.__err);      // 错误变成前端能读的异常
  return o;
}
```

**好处**：删掉 pending 表 / 超时兜底 / 回填 / `ret()` 解析 / 归一化 —— 复杂度砍掉一大半，
且**没有时序问题**（同步返回，不存在"回填被吞"）。

### 4.2 分工（按能力性质）

| 性质 | 能力 | 形状 |
|---|---|---|
| **同步可算** | `listSqlFilesInFolder` / `readExternalSqlFile*` / `inspectExternalSqlFile` / `create` / `rename` / `delete` / `path:join` / `fs:mkdir` / `fs:writeTextFile` | 具名同步方法，直接返回 JSON |
| **fire-and-forget** | `export:download` / `revealPathInFileManager` / `stageSqlFileForExecution`（副作用型） | 具名同步方法，返回 void，内部 `.then().catch()` |
| **必须回填** | `dialog:pickDirectory`（等用户操作） | 保留 id + 回填（唯一一处） |

### 4.3 分步（每步都可独立验收、可回退）

| 步 | 内容 | 验收 | 状态 |
|---|---|---|---|
| **S1** | 导出改 fire-and-forget（具名同步方法 `exportDownload`） | `verify-bridge-p0` **13/13**（含 R3 可达性探针） | ✅ 完成（v22，`29d7e14`） |
| **S2** | 宿主加 `__dbxHost` 的具名同步方法（其余能力；先不动前端） | 自检通过 `__dbxHost.<name>()` 调通 | 待做 |
| **S3** | 补丁①改成优先调具名方法、回落 `call()` | repack + verify-deployed | 待做 |
| **S4** | picker 保留回填；删掉其余能力的回填路径 | 自检 + 真机 | 待做 |
| **S5** | 错误可见性：宿主失败 → 日志 +（可选）页面提示 | 手工制造一次失败看现象 | 待做 |

### 4.4 S1 实际做了什么（可作 S2 的模板）

```ts
// 宿主：同步签名 + 返回 void + 内部 fire-and-forget + 错误只写日志
exportDownload(rawUrl: string): void {
  if (rawUrl === undefined || rawUrl.length === 0) {
    traceBridge(this.dataDir, '[host] exportDownload 收到空 url，已忽略（可达性探针）');
    return;                                    // ← 让注入脚本能无副作用地验"方法可达"
  }
  if (this.context === undefined) { traceBridge(...); return; }
  this.runExportDownload(rawUrl)
    .then((): void => { /* 成功的日志在 runExportDownload 里 */ })
    .catch((error: Object): void => { traceBridge(this.dataDir, `[host] 导出落盘失败：${String(error)}`); });
}
```

```js
// 前端补丁：直调具名方法，不再走 id + 回填
function Rc(e){
  let _u=`/api/export/table/download/${e}`,_n=globalThis.__dbxHost;
  if(_n&&globalThis.__DBX_HARMONY__&&_n.exportDownload)return void _n.exportDownload(d(_u));
  let t=document.createElement(`a`);t.href=d(_u),t.click()      // ← 原样兜底
}
```

**验收探针（R3）**：注入脚本里 `typeof __dbxHost.exportDownload === 'function'` 且**空 url 调一次**
→ 宿主拒绝并记日志 → 证明"挂上了 + 能调"，**不需要弹保存框**。


### 4.4 不抄 demo 的地方

- **不注入 `__HARMONY_DESKTOP__`**：它会让 `isDesktopRuntime()` 类的**宽语义判据整体为真**
  （`SqlLibraryPanel` 里 `se()` 共用 11 次），等于把没适配的路径一起打开 —— 正是 demo 自己
  在 `AGENTS.md` 里警告的坑。我们继续用 `$()` + 逐处放宽门。
- **不 fork 上游源码**：本机构建不了前端（esbuild 原生二进制被禁），只能走 CI —— 这条路我们评估过，
  收益不抵成本（见 `OHOS-HOST-BRIDGE.md` §3）。

---

## 五、还剩什么（按性质分级）

| 类别 | 数量 | 内容 | 处置 |
|---|---|---|---|
| **A. 只差一根线** | 3 | `inspect` / `write` / `saveExternalSqlFile` | 接（S2 一起做） |
| **B. 要写功能** | ~12 | 导出表数据/库、备份+恢复、手工事务、SQL 库同步、表注释 | **需要产品决策** |
| **C. 鸿蒙不该做** | ~18 | MCP(4) / 应用内更新(2) / 背景图(4) / store 目录(4) / 离线 agent(2) / AI 后台(2) | 排除 |

复跑清单：`node spike/webpatch/list-api-gaps.mjs ExternalSql`


---

## 六、Tauri plugin 契约对齐（2026-11-07，一次踩了三个坑）

**一句话结论**：导入/导出连着报了三次错，本质是**同一个根因**——手写的兼容层在
「参数形状 / 返回值类型 / 同步语义」三个维度上和真实 plugin 契约不一致，
而且是**撞到才补**。三次报错只是它的三张脸。

| 维度 | 真实契约（读自产物 bundle） | 桥原来的写法 | 用户看到的报错 |
|---|---|---|---|
| **参数形状** | 写：`invoke("plugin:fs|write_text_file", <Uint8Array>, {headers:{path,options}})`<br>路径在**第三个参数**里，载荷是**裸字节** | 按 `{path, contents}` 读对象 → 两个字段全 undefined | 「导出配置失败：…」 |
| **返回值类型** | 读：`invoke("plugin:fs|read_file", {path})` 必须回**字节**<br>前端拿去做 `Uint8Array.from(n)` 再 `TextDecoder` | 直接回字符串 → `Uint8Array.from("…")` 每字符变 `0`，内容成 NUL | `JSON.parse` 失败 |
| **同步语义** | `__DBX_HARMONY__.call()` 对 **sync** 能力**直接回值**，只有 async/void/未声明才回 Promise | 一律 `.then(...)` | `H.call(...).then is not a function` |

### 6.1 改动清单

1. **写**：`plugin:fs|write_text_file` / `plugin:fs|write_file` → `writeViaHeaders()`
   —— 从 `opt.headers.path` 取路径（`decodeURIComponent` + 去 `file://`/`localhost/`），
   载荷 `Uint8Array` → UTF-8 文本，调 `fs:writeTextFile([裸路径, 文本])`。
2. **读**：`plugin:fs|read_file` **和** `plugin:fs|read_text_file` 两条都要接
   （本版 `readTextFile` 底层走的是 `read_file`，只接 `read_text_file` 会撞 unmapped），
   共用 `readViaPath()`：宿主回字符串 → `textToBytes()` 转字节返回。
3. **stat**：`plugin:fs|stat` → `api:inspectExternalSqlFile`，
   把 `{kind,sizeBytes,modifiedNs}` 转成 `{size, isFile, isDirectory, …}`。
4. **语义**：所有 `H.call(...)` 一律 `Promise.resolve(...)` 包一层，并 try/catch 兜同步抛错。
   启动自检里 R2/R4 两处裸 `.then` 也修了 —— 那两处**每次打开 App 都跑**，
   是「刚进界面就弹红条」的来源。

### 6.2 硬规矩（写代码前先看这三条）

```js
// ① 写文件：路径在第三个参数的 headers 里，载荷是字节
invoke("plugin:fs|write_text_file", bytes, { headers: { path } })

// ② 读文件：平铺参数，返回值必须是字节
invoke("plugin:fs|read_file", { path })  // → 必须回 ArrayBuffer / Uint8Array

// ③ 调 H.call 一律当成"可能同步"，不要假设有 .then
Promise.resolve(H.call(cap, args)).then(...)
```

### 6.3 覆盖状态：26 条命令 → 22 条可用 + 4 条明确不支持（2026-11-07 补齐）

前端产物里一共出现 **26 条** `plugin:fs|*`。现在**没有一条是"未映射"**：

| 状态 | 命令 |
|---|---|
| ✅ 已实现（22） | `mkdir` `write_text_file` `write_file` `read_file` `read_text_file` `stat` `lstat` `exists` `read_dir` `remove` `rename` `copy_file` `size` `create` `open` `write` `seek` `fstat` `truncate` `ftruncate` `start_accessing_security_scoped_resource` `stop_accessing_security_scoped_resource` |
| ⛔ 明确不支持（4） | `read` `read_text_file_lines` `read_text_file_lines_next` `watch` |

宿主侧新增能力（`BRIDGE_METHODS`，全部 `sync`）：
`fs:pathExists` `fs:readDir` `fs:remove` `fs:rename` `fs:copyFile` `fs:size` `fs:stat`
`fs:create` `fs:open` `fs:write` `fs:seek` `fs:fstat` `fs:truncate` `fs:ftruncate`

> ⚠️ 两个实现细节，改的时候别踩：
> 1. **能力名不能叫 `fs:exists`** —— 类里已有 `private exists(p: string): boolean`，
>    派生方法名会撞成「Duplicate function implementation」。所以叫 `fs:pathExists`
>    （JS 侧 `plugin:fs|exists` 显式映射到它）。加新能力前先 grep 查重派生名。
> 2. **ArkTS 的 `fileIo` 没有 `fstatSync` / `ftruncateSync`**。句柄表里除了 fd 还要记 path，
>    `fstat`/`ftruncate` 走 `statSync(path)` / `truncateSync(path, len)`。

### 6.4 为什么这 4 条做不到（不是偷懒，是结构冲突）

Tauri 的句柄读法是把数据**回写进调用方传入的 `Uint8Array`**：

```js
const buf = new Uint8Array(1024)
await file.read(buf)          // ← 数据写进 buf，返回值是字节数
```

本桥是「JS 同步调用 → 宿主返回 JSON 字符串 → 注入脚本拆信封」，**没有任何通道能回写
JS 侧的数组对象**。真要支持 `read`，得先把桥改成"带回调 / 共享内存"的形态 ——
那是另一个量级的改造，而收益只有"大文件逐行读"这一处。

`read_text_file_lines*` 建立在 `read` 之上，`watch` 需要长连事件推送，同因不支。

**当前处置**：这 4 条在 `TAURI_CMD` 里显式返回
`ohos-tauri: plugin:fs|read 不支持 —— 需要把字节回写进调用方传入的 Uint8Array`，
比 `unmapped` 有信息量得多，一眼能看出是「已知不支持」而不是「漏了」。

### 6.5 防遗漏：启动自检 R8_FS

注入脚本里加了一条启动自检，把 26 条命令逐条对照 `TAURI_CMD`：

```
R8_FS mapped=26/26 ALL_OK
```

有缺口时变成 `R8_FS mapped=22/26 MISSING=read,watch,...`。配合 R2/R3/R3B/R4 一组，
落到 `bridge-trace` —— **不用等用户点到才发现**。

> 复跑对照：`grep -o "plugin:fs|[a-z_]*" <产物 bundle> | sort -u`，与 `TAURI_CMD` 的键比差集。

### 6.6 加一条新 fs 命令的固定动作

1. grep 查重派生名（类里已有同名私有方法会让构建报 Duplicate function implementation）
2. `BRIDGE_METHODS` 加 `'fs:<名字>': 'sync'`
3. 类里加公开方法 `xxx(argsJson): string { return this.guard(...) }` + `private xxxImpl`
4. `TAURI_CMD` 加 `"plugin:fs|<命令>": function(a){ return callFs("fs:<名字>", [...]); }`
5. `callFs` 已统一处理「路径清洗 + sync/async 兼容」，**不要直接写 `H.call(...).then`**
6. 构建后看 `R8_FS` 那行是否 `ALL_OK`
