/*
 * 宿主桥：把「上游只有桌面端才有」的能力，按需桥给页面。
 *
 * 设计依据：docs/OHOS-HOST-BRIDGE.md。
 *
 * **形状（v23，按 demo 项目 GetZ110/dbx-ohos 的方式重做）**：
 *   · 通道 = 注入（javaScriptOnDocumentStart）+ 代理（javaScriptProxy）
 *   · **每个能力一个具名方法**，挂在 `methodList` 上，JS 同步调、同步拿结果。
 *     没有 `cap` 字符串分派，没有 id / pending / 超时 / 回填那一套 machinery
 *     （v22 的形状 —— 那套是为了迁就 asyncMethodList 不给 Promise，全量异步化是它的代价）。
 *   · 实测（R4，2026-09）：具名同步方法返回 4 MB 字符串 97ms 回到 JS，
 *     读 SQL 文件这个量级同步完全够 —— 所以"同步直返"不是妥协，是更简单的正解。
 *   · 三种形状：`sync`（同步返回信封）/ `void`（调用即忘）/ `async`（回填）。
 *     async 只有两个：`pickDirectory`（选目录）与 `saveExternalSqlFile`（另存为）
 *     —— 都不得不等用户，除此之外一律同步。
 *   · 能力用 `<类别>:<语义名>` 声明，**单一来源**是下面的 `BRIDGE_METHODS`
 *     （caps、`methodList`、JS 侧的调用形状全从它派生）
 *   · 未声明的能力回**诚实的拒绝** —— 让"暂不支持"与"坏了"可区分
 *   · 每次调用与回填都记日志 —— 注入物不可自检，日志是唯一取证手段
 *
 * 契约取自**权威实现**（我们 fork 里的 Rust 桌面命令，不是猜的）：
 *   dbx/src-tauri/src/commands/list_sql_files.rs
 *     · MAX_SCAN_DEPTH = 10；DEFAULT_FILE_FILTER = "*.sql"
 *     · PRUNED_DIRS 15 个（.git / node_modules / target / dist / build …）
 *     · entry = { name, path, is_dir, children[] }
 *     · 目录先于文件；同类按 name 小写排序；**只保留有内容的目录**
 *     · 过滤器：空 → "*.sql"；像 glob（含 * 或 ?、且不含正则元字符、
 *       且通配符不是紧跟在 '.' 之后）→ 转 glob；否则**当正则用**
 */

import { webview } from '@kit.ArkWeb';
import { image } from '@kit.ImageKit';
import { mediaquery, window, promptAction } from '@kit.ArkUI';
import display from '@ohos.display';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { fileUri, fileShare } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { common, ConfigurationConstant, Want, OpenLinkOptions } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { saveLastPageDark } from './backend';

const DOMAIN = 0xD0B0;
const TAG = 'DBX-OHOS-BRIDGE';
const BRIDGE_LOG = 'bridge-probe.log';

// 装饰按钮的**官方默认度量**（与 entryability/EntryAbility.ets 保持一致）：
// 高亮位 28vp（20–40）、间距 12vp（12–24）、关闭按钮右边距 20vp（8–22）。
const DECOR_BUTTON_SIZE_VP = 28;
const DECOR_BUTTON_SPACING_VP = 12;
const DECOR_BUTTON_RIGHT_MARGIN_VP = 20;

/**
 * 系统文件管理器的包名（设备实测：`bm dump -a | grep -i file`）。
 *
 * ⚠️ **只在兜底路径用**：主路径是 deep link `filemanager://openDirectory` + `openLink`
 * （文件管理器真正注册的 skill 就是那个 scheme）。显式 bundleName 的 `startAbility` 是第二选择
 * —— 单独用它曾报 `No matching ability is found`（action/uri 三元组对不上）。
 * 另一候选包名：`com.ohos.UserFile.ExternalFileManager`。
 */
const FILE_MANAGER_BUNDLE = 'com.huawei.hmos.filemanager';

/** 注入对象的版本号。桥的契约变了就 bump —— 排障时先看它。 */
export const BRIDGE_VERSION = 3;

/**
 * 能力表 —— **唯一来源**。
 * 页面拿到的 `caps` 与宿主的分发都从这里来，禁止两处各写一份。
 *
 * 命名规则：`<类别>:<语义名>`，其中数据面用 **`api:<上游 API 名>`** ——
 * 因为 P2 要打的 `$()` 分派汇聚点，其参数就是上游的 API 名，
 * 这样补丁可以写成通用的"宿主声明了就交给宿主"，**加能力不用再动前端**。
 */
export const BRIDGE_METHODS: Record<string, string> = {
  // ── 数据面：能力名 = `api:<上游 API 名>` ──
  //    `$()` 汇聚点交给宿主的参数就是上游 API 名，所以这里声明了就能接管，
  //    **加能力不用再动前端产物**（见 patch.mjs 的桥①）。
  'bridge:selftest': 'sync',                 // 自检：不依赖 UI，验证通道 + fs + 扫描算法
  'dialog:pickDirectory': 'async',           // 选目录 —— 要等用户的能力
  'dialog:pickFile': 'async',                // 选单个文件（自定义路径类配置用）
  'dialog:saveFile': 'async',                // 选保存路径（「新建 SQLite/DuckDB 文件」用）
  'api:listSqlFilesInFolder': 'sync',        // 递归列 .sql（契约同 Rust 桌面命令）
  'api:searchSqlFileContents': 'sync',       // 按内容搜索（2026-11-01 新增）
  'api:syncSavedSqlDirectory': 'sync',       // SQL 目录同步（2026-11-02 新增）
  'api:readExternalSqlFileSnapshot': 'sync', // 读文件 → {content, version}
  'api:readExternalSqlFile': 'sync',         // 读文件 → 只回内容字符串
  // 保存链路（v24）：`write` 是"保存回原文件"（带 SHA256 冲突检测），
  //   `inspect` 是"还在不在 / 多大 / 什么时候改的"（外部改动检测用），
  //   `save` 是"另存为" —— 要起系统保存选择器，因此是**第二个**异步能力。
  'api:inspectExternalSqlFile': 'sync',
  'api:writeExternalSqlFile': 'sync',
  'api:saveExternalSqlFile': 'async',
  'api:createSqlFileInFolder': 'sync',
  // OHOS 桥新增（2026-10-31）：文件夹级操作，上游是独立的 Tauri command
  'api:createSqlFolderInFolder': 'sync',
  'api:renameSqlFolderInFolder': 'sync',
  'api:deleteSqlFolderInFolder': 'sync',
  'api:renameSqlFileInFolder': 'sync',
  'api:deleteSqlFileInFolder': 'sync',
  'api:stageSqlFileForExecution': 'sync',    // 执行前把文件"上传"到后端允许的目录
  // ── Tauri 插件垫片：不透传上游 API 名，补的是 Tauri 运行时本身 ──
  //    SQL 库的「导出到文件夹」整条链（拼路径 → 建目录 → 写文件）建在这三条上，
  //    而 web 宿主里它们必然失败（无 Tauri IPC）。
  'path:join': 'sync',                       // 对齐 @tauri-apps/api/path 的 join
  'fs:mkdir': 'sync',
  'fs:writeTextFile': 'sync',
  // ── plugin-fs 补齐（2026-11-07）：把 Tauri fs 的 25 条命令补到 21 条 ──
  //    做不到的 4 条（read / read_text_file_lines* / watch）在注入脚本里显式拒绝，
  //    原因见 docs/OHOS-BRIDGE-STATUS.md §6.4。
  'fs:pathExists': 'sync',
  'fs:readDir': 'sync',
  'fs:remove': 'sync',
  'fs:rename': 'sync',
  'fs:copyFile': 'sync',
  'fs:size': 'sync',
  'fs:stat': 'sync',
  'fs:create': 'sync',
  'fs:open': 'sync',
  'fs:write': 'sync',
  'fs:seek': 'sync',
  'fs:fstat': 'sync',
  'fs:truncate': 'sync',
  'fs:ftruncate': 'sync',
  // ── 副作用型 ──
  // ⚠️ `void` 走的是「原始参数」调用：前端**直接** `exportDownload(url)`，不经过 call()。
  //    所以只有这一类能标 void；`api:*` 即使不需要结果也**必须标 sync** ——
  //    前端经 `$()` 分派是 `call(cap, [path])`，标 void 会让宿主收到裸字符串，
  //    JSON.parse 崩了还被 void 的 catch 吞掉 —— 静默失败，最难排的那种。
  'api:revealPathInFileManager': 'sync',     // 在文件管理器中显示（deep link，见方法注释）
  // ── 2026-11-01 第二批：背景图 4 件套 ──
  'api:saveBackgroundImage': 'async',   // HEIC/HEIF 要转码 → 必须异步（ImagePacker 只有 Promise/callback）
  'api:clearBackgroundImage': 'sync',
  'api:readBackgroundImage': 'sync',
  'api:checkBackgroundImage': 'sync',
  'api:isSqliteDatabaseFile': 'sync',
  'api:deleteDatabaseBackupFiles': 'sync',
  // 应用缩放：`plugin:webview|set_webview_zoom` 的落点（只记账，缩放由前端字号完成）。
  'api:setWebviewZoom': 'sync',
  // ⚠️ **导出落盘不在这张表里**：前端不经过 `$()` 分派，而是直接调
  //    `window.__dbxHost.exportDownload(url)` —— 名字硬编码在产物里。
  //    若登记成 `'export:download'`，派生出的名字是 `download`，而实现叫
  //    `exportDownload`：挂了没人调的 `download`、真正被调的 `exportDownload` 没挂
  //    → 守卫静默失败 → 回退 a 标签点击 → 导出文件永远留在 tmp（v23 的根因）。
  //    所以它是 methodList 里的**固定名**，由 verify-bridge-contract 钉死。
};

/** `BRIDGE_METHODS` 的键 —— 页面拿到的能力表。 */
export const BRIDGE_CAPS: Array<string> = Object.keys(BRIDGE_METHODS);

// ---------------------------------------------------------------------------
// 日志
// ---------------------------------------------------------------------------

export function traceBridge(dataDir: string, label: string): void {
  try {
    const path = `${dataDir}/${BRIDGE_LOG}`;
    const fd = fs.openSync(path,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND);
    try {
      fs.writeSync(fd.fd, `${new Date().toISOString()} ${label}\n`);
    } finally {
      fs.closeSync(fd);
    }
  } catch (error) {
    hilog.warn(DOMAIN, TAG, '写桥日志失败：%{public}s', String(error));
  }
}

export function resetBridgeTrace(dataDir: string): void {
  try {
    const path = `${dataDir}/${BRIDGE_LOG}`;
    const fd = fs.openSync(path,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.closeSync(fd);
  } catch (error) {
    hilog.warn(DOMAIN, TAG, '清桥日志失败：%{public}s', String(error));
  }
}

// ---------------------------------------------------------------------------
// 注入脚本
// ---------------------------------------------------------------------------

/**
 * 文档开始注入的脚本：定义 `window.__DBX_HARMONY__`。
 *
 * ⚠️ 字符串里不能出现 ArkTS 的 `${...}`（会被当插值）。
 * `__CAPS__` / `__VERSION__` 是我们自己的占位符，宿主侧替换。
 */
export function bridgeInjectScript(capsJson: string, shapesJson: string, version: number,
  appVersion: string, isPhone: boolean): string {
  // ⚠️ 用 split/join 而不是 replace：`__VERSION__` 在脚本里出现两次，
  //    而 String.replace 只换第一处（踩过）。
  const body = `(function(){
  // 🔴 探针（2026-12-05）：这行能打出来 = 整段注入脚本解析并执行成功。
  //    排查 Ctrl+滚轮 拦截是否生效时，先看 hilog 有没有 [zoom-guard]。
  try { console.info("[zoom-guard] 注入脚本已执行，缩放拦截已注册"); } catch (e0) {}
  var CAPS = __CAPS__;
  var SHAPES = __SHAPES__;
  var t0 = Date.now();
  var waiting = null;

  window.__DBX_HARMONY__ = {
    version: __VERSION__,
    /**
     * 本应用对外版本号（AppScope/app.json5 的 versionName，由宿主在注入时读出）。
     * 关于页显示的「本应用版本」直接读它 —— 别再往产物里写死字符串：
     * 之前写死成 1.0.0，一路发到 1.2.2 都没变过（2026-10-20 韩老师指出）。
     * ⚠️ 这段是模板字符串，注释里别再出现反引号或 \${ —— 会把模板截断（编译报 ',' expected）。
     */
    appVersion: "__APP_VERSION__",
    caps: CAPS,
    shapes: SHAPES,
    supports: function(cap){ return CAPS.indexOf(cap) >= 0; },

    unwrap: function(cap, raw){
      var env = null;
      try { env = JSON.parse(raw); } catch (e) {
        throw new Error("宿主返回的不是 JSON（" + cap + "）：" + String(raw).slice(0, 200));
      }
      if (!env || typeof env !== "object") { throw new Error("宿主返回的信封不是对象（" + cap + "）"); }
      if (env.ok !== true) { throw new Error(String(env.error || ("宿主返回失败信封：" + cap))); }
      return env.data;
    },

    call: function(cap, args){
      if (CAPS.indexOf(cap) < 0) {
        return Promise.reject(new Error("unsupported capability: " + cap));
      }
      var fn = cap.slice(cap.indexOf(":") + 1);
      var a = (args === undefined) ? [] : (Array.isArray(args) ? args : [args]);
      if (args !== undefined && !Array.isArray(args)) {
        try { console.warn("[bridge] cap=" + cap + " 的参数不是数组，已按单参数归一化"); } catch (e) {}
      }
      if (!window.__dbxHost || typeof window.__dbxHost[fn] !== "function") {
        return Promise.reject(new Error("宿主未挂载方法 " + fn + "（能力 " + cap + "）"));
      }
      var shape = SHAPES[cap];
      if (shape === "void") {
        try { window.__dbxHost[fn].apply(null, a); } catch (e) {
          try { console.warn("[bridge] " + cap + " 调用即忘时抛异常：" + String(e)); } catch (e2) {}
        }
        return Promise.resolve(null);
      }
      if (shape === "async") {
        var self = this;
        return new Promise(function(resolve, reject){
          if (waiting && waiting.cap === cap) {
            try { waiting.reject(new Error("被同一个能力的新调用取代")); } catch (e) {}
          }
          waiting = { cap: cap, resolve: resolve, reject: reject };
          try { window.__dbxHost[fn](JSON.stringify(a)); }
          catch (e) {
            noteThrow(cap, fn, e, 1);
            setTimeout(function(){
              try { window.__dbxHost[fn](JSON.stringify(a)); }
              catch (e2) {
                noteThrow(cap, fn, e2, 0);
                if (waiting && waiting.cap === cap) {
                  var w = waiting; waiting = null;
                  w.reject(new Error("宿主方法 " + fn + " 抛异常：" + String(e2)));
                }
              }
            }, 80);
          }
        });
      }
      var raw = null;
      var threw = null;
      try { raw = window.__dbxHost[fn](JSON.stringify(a)); } catch (e) { threw = e; }
      var self2 = this;
      if (threw !== null) {
        noteThrow(cap, fn, threw, 1);
        // 时序竞争兜底：代理可能刚要注入到（新的）文档 —— 等一拍再试一次。
        // 不是时序问题的话，第二次照样抛、照样记、照样 reject，不静默。
        return new Promise(function(resolve, reject){
          setTimeout(function(){
            var r2 = null;
            try { r2 = window.__dbxHost[fn](JSON.stringify(a)); }
            catch (e2) {
              noteThrow(cap, fn, e2, 0);
              reject(new Error("宿主方法 " + fn + " 抛异常：" + String(e2))); return;
            }
            try { resolve(self2.unwrap(cap, r2)); } catch (e3) { reject(e3); }
          }, 80);
        });
      }
      try { return this.unwrap(cap, raw); }
      catch (e) { return Promise.reject(e); }
    },

    deliver: function(cap, envelopeJson){
      var w = waiting;
      if (!w || w.cap !== cap) { return "no-waiting:" + cap; }
      waiting = null;
      try { w.resolve(this.unwrap(cap, envelopeJson)); return "ok"; }
      catch (e) { w.reject(e); return "rejected"; }
    },

    _stats: function(){ return { caps: CAPS.length, waiting: waiting ? waiting.cap : null }; }
  };

  // ===== OHOS-PATCH(0010) 伪装成 Tauri 运行时 =====
  //
  // 为什么在这里做、而不是继续用 spike/webpatch/patch.mjs 去改产物：
  //   前端所有「桌面功能门」的唯一判据是 lib/backend/tauriRuntime.ts 里那句
  //     return Boolean(globalObject.__TAURI_INTERNALS__ || globalObject.__TAURI__)
  //   产物级的字符串替换要去改每一个判断点（SQL 文件树、SQL 库、驱动店、插件、
  //   更新…），而 0.6.61 的压缩代码结构与 0.6.15 完全不同，近 30 条锚点全部失效。
  //   改成运行时注入：判据对象存在 → 门自动开 → invoke 走已有的 __DBX_HARMONY__.call。
  //   **上游换版本不需要重找锚点**（注入的是运行时对象，与产物内容无关）。
  (function(){
    var H = window.__DBX_HARMONY__;
    // 🔴 Tauri v2 的 invoke 参数是**嵌套**的：invoke("plugin:dialog|open", { options: {...} })
    //    —— 不是平铺。2026-10-31 实测日志抓到证据：
    //      [host] 选文件失败：用户取消了选择 ＋ 回填 dialog:pickFile
    //    说明前端要的「选文件夹」被当成「选文件」：a.directory 取的是外层对象，
    //    永远是 undefined → 一路走 pickFile。必须先解一层 options。
    // ⚠️ 本段在模板字符串里：注释中严禁反引号与 dollor-花括号（会把模板截断）。
    function tauriOptions(a){
      if (a && typeof a === "object" && a.options && typeof a.options === "object") { return a.options; }
      return a || {};
    }
    // 宿主回的是 PickResult 对象（{uri, display, readable, ...}），
    // 但 Tauri 的 dialog 契约是**纯字符串路径**（open 返回 string | string[] | null）。
    // 2026-10-31 实测证据：选完目录前端立刻报 TypeError: e.trim is not a function
    // —— 它拿到对象就调 .trim()，崩在后续列目录之前，表现为「文件不显示」。
    function toTauriPath(r, multiple){
      if (r === null || r === undefined) { return null; }
      if (typeof r === "string") { return multiple ? [r] : r; }
      var p = r.readable || r.path || r.display || r.uri || "";
      if (multiple) { return p ? [p] : null; }
      return p ? p : null;
    }
    // ---- Tauri 事件插件（plugin:event|*）------------------------------------
    // Tauri v2 的 listen() 第一步就是 invoke("plugin:event|listen", {event,target,handler})
    // 换一个事件 id。拿不到就 reject —— 而这条链在启动最前面，断在这里的表现是
    // 「加载已保存连接失败：ohos-tauri: unmapped plugin:event|listen」，随后界面停在
    // 自己的加载动画上（实测 2026-11-03：bridge-probe.log 里该 cmd 出现 20 次）。
    //
    // 宿主没有事件总线，这里发一个自增 id、把句柄记下来。将来真要往前端推事件，
    // 就按 Tauri 的约定调 window.__TAURI_INTERNALS__.callback(id, payload) —— 前端
    // 已注册的回调就在 EVT_HANDLERS[id].handler 上。
    var EVT_SEQ = 0;
    var EVT_HANDLERS = {};
    function eventListen(a){
      EVT_SEQ += 1;
      var id = EVT_SEQ;
      EVT_HANDLERS[id] = { event: (a && a.event) || "", handler: (a && a.handler) || null };
      return id;
    }
    // ---- plugin-fs 写文件的参数还原（2026-11-07）------------------------------
    // plugin-fs 的 writeTextFile/writeFile 传的是：
    //   载荷 = new TextEncoder().encode(text)（Uint8Array，不是对象）
    //   路径 = 第三个参数的 headers.path（encodeURIComponent 过）
    // 宿主 fs:writeTextFile 只认「裸路径 + 字符串」，所以要在这里拆开。
    function bytesToText(u8){
      if (typeof u8 === "string") { return u8; }
      if (!u8 || typeof u8.length !== "number") { return ""; }
      try { return new TextDecoder("utf-8").decode(u8); } catch (e) {}
      var s = "";
      for (var i = 0; i < u8.length; i++) { s += String.fromCharCode(u8[i]); }
      return s;
    }
    // 前端可能给 file:///x 也可能给裸路径；宿主只认裸路径
    function stripFileUrl(p){
      if (p.indexOf("file://") === 0) { p = p.slice("file://".length); }
      if (p.indexOf("localhost/") === 0) { p = p.slice("localhost".length); }
      return p;
    }
    function writeViaHeaders(payload, opt){
      var h = (opt && opt.headers) || {};
      var p = stripFileUrl(h.path ? decodeURIComponent(h.path) : "");
      if (!p) { return Promise.reject(new Error("ohos-tauri: write without path")); }
      return H.call("fs:writeTextFile", [p, bytesToText(payload)]);
    }
    // 文本 → 字节（plugin-fs 的读命令要求回字节，见上面 TAURI_CMD 里的说明）
    function textToBytes(text){
      var s = typeof text === "string" ? text : "";
      try { return new TextEncoder().encode(s); } catch (e) {}
      var a = [];
      for (var i = 0; i < s.length; i++) { a.push(s.charCodeAt(i) & 255); }
      return a;
    }
    // 统一的"调宿主 fs 能力"封装：路径清洗 + sync 兼容 + 参数归一
    function callFs(cap, args){
      var a = [];
      for (var i = 0; i < args.length; i++) {
        var v = args[i];
        a.push(typeof v === "string" ? stripFileUrl(v) : v);
      }
      try {
        return Promise.resolve(H.call(cap, a));
      } catch (e) {
        return Promise.reject(e);
      }
    }
    // 结构性不支持：明确说出为什么，别让上层看到 unmapped 这种没信息量的错误
    function notSupported(name, why){
      return Promise.reject(new Error("ohos-tauri: plugin:fs|" + name + " 不支持 —— " + why));
    }
    function readViaPath(a){
      var p = stripFileUrl((a && a.path) || "");
      if (!p) { return Promise.reject(new Error("ohos-tauri: read without path")); }
      // ⚠️ api:readExternalSqlFile 是 **sync** 能力，H.call 直接回值不是 Promise，
      //    不能直接 .then（否则报 "H.call(...).then is not a function"）。
      //    统一用 Promise.resolve 包一层，sync/async 两种都能接。
      try {
        return Promise.resolve(H.call("api:readExternalSqlFile", [p])).then(function(text){
          return textToBytes(text);
        });
      } catch (e) {
        return Promise.reject(e);
      }
    }

    // Tauri cmd → 本宿主能力。args 形状按 Tauri v2 插件契约转。
    var TAURI_CMD = {
      "plugin:dialog|open": function(a){
        var o = tauriOptions(a);
        var dir = o.directory === true;
        // 前端 filters 形如 [{ name: '图片', extensions: ['png','jpg',...] }]。
        // 带过滤 → 只列这些后缀；不带（驱动页选 JDK 的 java）→ 不过滤。
        var suffixes = [];
        try {
          if (!dir && o.filters && o.filters.length > 0 && o.filters[0] && o.filters[0].extensions) {
            suffixes = o.filters[0].extensions;
          }
        } catch (eF) {}
        return Promise.resolve(H.call(dir ? "dialog:pickDirectory" : "dialog:pickFile", dir ? [] : [suffixes])).then(function(r){
          return toTauriPath(r, o.multiple === true);
        });
      },
      // Tauri 的 save() 传 { options: { title, defaultPath, filters } }，
      // 而宿主 saveFile() 期望 args[0] 是**字符串默认文件名**。
      "plugin:dialog|save": function(a){
        var o = tauriOptions(a);
        var dp = (typeof o.defaultPath === "string") ? o.defaultPath : "";
        var name = dp.length > 0 ? dp.split("\\\\").pop().split("/").pop() : "";
        return Promise.resolve(H.call("dialog:saveFile", [name])).then(function(r){
          return toTauriPath(r, false);
        });
      },
      "plugin:path|join": function(a){ return H.call("path:join", (a && a.paths) || []); },
      // 🔴 plugin-path 是**纯字符串运算**，不需要任何系统能力 —— 但漏映射的代价很大：
      //    2026-12-08 用户点「导出」报错，日志里就是「未映射 cmd=plugin:path|dirname」，
      //    reject 一抛，导出流程在走到 <a download> 之前就断了（宿主零日志）。
      //    Tauri v2 签名：invoke("plugin:path|dirname", { path }) → "/a/b"（无分隔符时回 "."）
      "plugin:path|dirname": function(a){
        var p = (a && typeof a.path === "string") ? a.path : "";
        if (p.length === 0) { return "."; }
        var i = p.lastIndexOf("/");
        if (i < 0) { return "."; }
        if (i === 0) { return "/"; }
        return p.slice(0, i);
      },
      "plugin:fs|mkdir": function(a){
        a = a || {};
        return H.call("fs:mkdir", [a.path, a.recursive === true]);
      },
      // 🔴 Tauri v2 的 plugin-fs 写文件是「二进制载荷 + headers」：
      //      invoke("plugin:fs|write_text_file", Uint8Array, { headers: { path, options } })
      //    载荷**不是对象**，路径在**第三个参数**里。2026-11-07 实测：原实现按
      //    {path, contents} 读，两个字段全是 undefined，于是「导出配置」等所有走
      //    plugin-fs 的保存动作直接抛错（界面提示「导出配置失败：…」）。
      "plugin:fs|write_text_file": function(a, opt){ return writeViaHeaders(a, opt); },
      "plugin:fs|write_file": function(a, opt){ return writeViaHeaders(a, opt); },
      // 读文件有**两条**命令，参数平铺（{ path, options }），返回值都是**字节**：
      //   read_text_file —— 早期用法（_S）
      //   read_file      —— 二进制读；本版 readTextFile 实际走的是这条（2026-11-07 实测：
      //                     点「导入配置」报 unmapped plugin:fs|read_file）
      // 只映射其中一条就会漏，两条一起接。
      // 🔴 返回值必须转成字节：前端拿到后做
      //      r = n instanceof ArrayBuffer ? n : Uint8Array.from(n)
      //      new TextDecoder().decode(r)
      //    直接回字符串的话 Uint8Array.from("...") 会把每字符转成 0，内容变成 NUL，
      //    JSON.parse 立刻失败 —— 表现就是「导入配置报错」。
      "plugin:fs|read_text_file": function(a){ return readViaPath(a); },
      "plugin:fs|read_file": function(a){ return readViaPath(a); },
      // stat / lstat：直接走宿主 fs:stat（回完整 FileInfo）
      "plugin:fs|stat": function(a){ return callFs("fs:stat", [(a && a.path) || ""]); },
      "plugin:fs|lstat": function(a){ return callFs("fs:stat", [(a && a.path) || ""]); },
      // —— 2026-11-07 补齐：其余"给参数拿结果"的 fs 命令全部接上 ——
      "plugin:fs|exists": function(a){ return callFs("fs:pathExists", [(a && a.path) || ""]); },
      "plugin:fs|read_dir": function(a){ return callFs("fs:readDir", [(a && a.path) || ""]); },
      "plugin:fs|remove": function(a){ return callFs("fs:remove", [(a && a.path) || ""]); },
      "plugin:fs|rename": function(a){
        a = a || {};
        return callFs("fs:rename", [a.oldPath || "", a.newPath || ""]);
      },
      "plugin:fs|copy_file": function(a){
        a = a || {};
        return callFs("fs:copyFile", [a.fromPath || "", a.toPath || ""]);
      },
      "plugin:fs|size": function(a){ return callFs("fs:size", [(a && a.path) || ""]); },
      "plugin:fs|create": function(a){ return callFs("fs:create", [(a && a.path) || ""]); },
      "plugin:fs|open": function(a){ return callFs("fs:open", [(a && a.path) || ""]); },
      "plugin:fs|write": function(a){
        a = a || {};
        return callFs("fs:write", [a.rid, a.data]);
      },
      "plugin:fs|seek": function(a){
        a = a || {};
        return callFs("fs:seek", [a.rid, a.offset, a.whence]);
      },
      "plugin:fs|fstat": function(a){ return callFs("fs:fstat", [(a && a.rid)]); },
      "plugin:fs|truncate": function(a){
        a = a || {};
        return callFs("fs:truncate", [a.path || "", a.len]);
      },
      "plugin:fs|ftruncate": function(a){
        a = a || {};
        return callFs("fs:ftruncate", [a.rid, a.len]);
      },
      // —— 结构性做不到的 3 条：给出明确原因，而不是含糊的 unmapped ——
      "plugin:fs|read": function(){ return notSupported("read", "需要把字节回写进调用方传入的 Uint8Array"); },
      "plugin:fs|read_text_file_lines": function(){ return notSupported("read_text_file_lines", "依赖 read 的句柄读"); },
      "plugin:fs|read_text_file_lines_next": function(){ return notSupported("read_text_file_lines_next", "依赖 read 的句柄读"); },
      "plugin:fs|watch": function(){ return notSupported("watch", "需要长连事件流，同步信封桥没有推送通道"); },
      // macOS 的 security-scoped resource：鸿蒙没有这个概念，直接放行/忽略。
      // 不映射的话，任何走到"打开外部文件"的流程会先在 unmapped 上挂掉。
      "plugin:fs|start_accessing_security_scoped_resource": function(){ return Promise.resolve(true); },
      "plugin:fs|stop_accessing_security_scoped_resource": function(){ return Promise.resolve(null); },

      // 事件插件：见上面 eventListen 的说明。listen 必须回一个数字 id。
      "plugin:event|listen": eventListen,
      "plugin:event|unlisten": function(a){
        if (a && a.eventId !== undefined) { delete EVT_HANDLERS[a.eventId]; }
        return null;
      },
      "plugin:event|emit": function(){ return null; },
      "plugin:event|emit_to": function(){ return null; },

      // 窗口状态：鸿蒙的窗口由系统窗口管理器管，没有「最大化/全屏/置顶」这三个开关，
      // 恒回 false —— 对应按钮会显示为未激活，正是当前实际状态。
      "plugin:window|is_maximized": function(){ return false; },
      "plugin:window|is_fullscreen": function(){ return false; },
      "plugin:window|is_always_on_top": function(){ return false; },
      // set_theme：不接管。返回 null 让调用方按「已生效」继续，别 reject 打断链路。
      "plugin:window|set_theme": function(){ return null; },
      // 缩放：只管记账，不碰原生 pageZoom（Web 组件 zoomAccess=false，见 Index.ets）。
      // 🔴 不能只用 CSS zoom（documentElement.style.zoom）—— 它会把 fixed 定位和布局
      //    基准一起缩放，整个界面溢出错位（2026-11-11 实测，截图见 docs）。
      //    重排缩放由前端改 fontSize 完成。
      "plugin:webview|set_webview_zoom": function(a){
        try {
          var f = Number(a && a.value);
          if (f > 0 && window.__dbxHost && window.__dbxHost.setWebviewZoom) {
            window.__dbxHost.setWebviewZoom(JSON.stringify({ factor: f }));
          }
        } catch (e0) {}
        return null;
      },
      // 桌面端专用、鸿蒙没有对应概念的几个 app 命令：一律回 null/[]，别让它们 reject。
      // 这些在启动时各调一次，reject 只会往 console 里丢错误（本机实测 7 条噪声），
      // 其中 mark_frontend_ready 还挂在 listen 成功后的 .then 里 —— 它一 reject，
      // 那条链上后面的活就没人干了。
      "plugin:window|get_all_windows": function(){ return []; },
      "mark_frontend_ready": function(){ return null; },
      "set_app_locale": function(){ return null; },
      "load_app_appearance_settings": function(){ return null; },
      "update_app_appearance_settings": function(){ return null; },
      "prune_tab_runtime_cache": function(){ return {}; },
      "ssh_prompt_ready": function(){ return null; },
      // ── 安全迁移 4 条（2026-11-09）────────────────────────────────────
      // 前端这 4 条走的是 Tauri invoke（见 passwordViewer 里的 l('migrationStatus')），
      // **不是** fetch。宿主原先一条都没映射 → 每次启动 invoke 都 reject →
      // StartupGate 的 catch 把它钉成 statusFailed，直接弹「数据安全升级 /
      // 无法检查迁移状态」，连点「重试状态检查」也是同一条死路。
      // 页面 origin 就是 http://127.0.0.1:<port>（同源，实测 /api/version 200），
      // 所以在这里转成同源 fetch 即可，不必新增宿主 HTTP 能力。
      "migrationStatus": function(a){
        var q = (a && a.retry) ? "?retry=true" : "";
        return fetch("/api/migration/status" + q).then(function(r){ return r.json(); });
      },
      "migrationStart": function(){
        return fetch("/api/migration/start", {method:"POST"}).then(function(r){ return r.json(); });
      },
      "migrationRetry": function(){
        return fetch("/api/migration/retry", {method:"POST"}).then(function(r){ return r.json(); });
      },
      "migrationCleanupBackups": function(){
        return fetch("/api/migration/cleanup-backups", {method:"POST"}).then(function(r){
          return r.status === 204 ? null : r.json();
        });
      }
    };
    window.__TAURI_INTERNALS__ = {
      invoke: function(cmd, args, opt){
        var fn = TAURI_CMD[cmd];
        if (!fn) {
          // 没映射的 cmd 要吵：console 会被 onConsole 落到 bridge-trace 里，
          // 照着日志一条条补 TAURI_CMD 即可，不用猜。
          try { console.warn("[ohos-tauri] 未映射 cmd=" + cmd); } catch (e) {}
          return Promise.reject(new Error("ohos-tauri: unmapped " + cmd));
        }
        try { return Promise.resolve(fn(args, opt)); }
        catch (e) { return Promise.reject(e); }
      },
      transformCallback: function(cb){ return cb; },
      metadata: {
        currentWindow: { label: "main" },
        currentWebview: { windowLabel: "main", label: "main" }
      },
      version: "2.0.0"
    };
    window.__TAURI__ = window.__TAURI__ || {};
    window.__TAURI__.core = window.__TAURI__.core || {};
    window.__TAURI__.core.invoke = window.__TAURI_INTERNALS__.invoke;

    // 访问层必须留在 web 分支：lib/backend/tauri.ts 有 706 个 invoke("xxx")，
    // 鸿蒙侧没实现任何一个。配合 lib/backend/api.ts 的 OHOS-PATCH(0010) 判断，
    // __TAURI_INTERNALS__ 只用来放开「是不是桌面版」的语义门。
    // ⚠️ 本段在模板字符串里：注释中不得出现反引号或 dollor-花括号（会把模板截断）。
    // R8_FS：把"前端产物里出现的 plugin:fs|* 命令"逐条对照映射表，
    // 缺口写进日志 —— 以后哪个功能再撞 unmapped，先看这行就知道是不是已知缺口。
    try {
      var FS_KNOWN = ("copy_file create exists fstat ftruncate lstat mkdir open read read_dir " +
        "read_file read_text_file read_text_file_lines read_text_file_lines_next remove rename " +
        "seek size start_accessing_security_scoped_resource stat " +
        "stop_accessing_security_scoped_resource truncate watch write write_file write_text_file").split(" ");
      var fsMiss = [];
      for (var fi = 0; fi < FS_KNOWN.length; fi++) {
        if (!TAURI_CMD["plugin:fs|" + FS_KNOWN[fi]]) { fsMiss.push(FS_KNOWN[fi]); }
      }
      window.__dbxHost.log("R8_FS mapped=" + (FS_KNOWN.length - fsMiss.length) + "/" + FS_KNOWN.length
        + (fsMiss.length ? " MISSING=" + fsMiss.join(",") : " ALL_OK"));
    } catch (e8) { }

    window.__DBX_FORCE_HTTP__ = true;

    // 鸿蒙的系统三键由系统自绘，应用不再画第二套（含桌面窗口框和 Linux 调整把手）。
    // 判据见 apps/desktop/src/composables/useWindowControls.ts 的 OHOS-PATCH(0010)。
    window.__DBX_NO_WINDOW_DECOR__ = true;

    // 手机形态判据（2026-12-08 A 方案「轻量版」）。
    // 前端据此做两件事：
    //   1) 解除 760x600 的外壳最小尺寸下限 —— 直板机横屏 827x374vp，高度比 600
    //      少 226vp，不解除的话底部内容（查询结果表、设置页保存按钮）会被挤出
    //      屏幕且滚不到。这个下限是桌面防缩放裁切的历史包袱，手机上必须去掉。
    //   2) 裁掉手机上不可用的重操作入口（数据导入/库导出备份/Schema 对比/
    //      数据传输/驱动商店/插件中心/MCP/AI 面板）。
    // 判据由宿主在注入时按 deviceType 替换（见 buildInjectScript 的 __IS_PHONE__）。
    window.__DBX_IS_PHONE__ = __IS_PHONE__;
  })();

  var host = window.__dbxHost;
  var host0 = window.__dbxHost;

  // 调用宿主方法失败时把**现场**全记下来。
  // 真机反馈过一句：
  //   "Javascript bridge method can't be invoked on a non-injected object"
  // —— ArkWeb 说「这个代理不在当前 Web 组件上」。可能原因有几种（代理还没注入到
  //   新文档 / 页面导航后拿到的是旧引用 / 对象被换过），**光看异常文本分不出来**，
  //   所以每次都把这几个判据一起落盘：代理还在不在、方法还在不在、当前 url、
  //   readyState、以及「是不是注入那一刻拿到的那个对象」。
  var noteThrow = function(cap, fn, e, retryLeft){
    try { host.log("CALL_THROW cap=" + cap + " fn=" + fn
      + " err=" + String(e).slice(0, 160)
      + " | proxy=" + (typeof window.__dbxHost)
      + " method=" + (typeof window.__dbxHost[fn])
      + " | href=" + String(location.href)
      + " readyState=" + String(document.readyState)
      + " sameAsInjected=" + (window.__dbxHost === host0)
      + " retryLeft=" + retryLeft); } catch (e2) {}
  };

  var diag = { when: "document-start", readyState: document.readyState, href: String(location.href),
    proxyType: typeof host, caps: CAPS.length, version: __VERSION__,
    fileCtor: typeof File, blobCtor: typeof Blob };
  try { host.log("Q3_INJECT " + JSON.stringify(diag)); } catch (e) {}

  try {
    var v = window.__DBX_HARMONY__.call("bridge:selftest", { from: "document-start", base: location.origin });
    host.log("R1_SYNC_OK " + JSON.stringify(v));
  } catch (e) {
    try { host.log("R1_SYNC_FAIL " + String(e)); } catch (e2) {}
  }

  // ⚠️ call() 对 sync 能力**直接回值**、对 async/void/未声明才回 Promise。
  //    所以自检里一律 Promise.resolve 包一层，否则 startup 就抛
  //    "...call(...).then is not a function"，而且它是未捕获错误 → 直接弹红条。
  try {
    Promise.resolve(window.__DBX_HARMONY__.call("nope:not-declared", {})).then(
      function(){ try { host.log("R2_BAD 未声明能力竟然成功了"); } catch (e) {} },
      function(e){ try { host.log("R2_OK 已拒绝: " + String(e && e.message ? e.message : e)); } catch (e2) {} });
  } catch (e) { try { host.log("R2_OK 同步已拒绝: " + String(e)); } catch (e2) {} }

  (function(){
    var miss = [];
    for (var i = 0; i < CAPS.length; i++) {
      var f = CAPS[i].slice(CAPS[i].indexOf(":") + 1);
      if (!host || typeof host[f] !== "function") { miss.push(f); }
    }
    try { host.log("R3_METHODS " + (miss.length === 0 ? "ALL_OK" : "MISSING=" + miss.join(",")) + " total=" + CAPS.length); } catch (e) {}
    // R3B：**固定别名** —— 前端产物里硬编码的方法名，不参与 cap 派生。
    //      漏掉它不会有任何报错：守卫静默失败 → 回退到 a 标签点击 → 导出文件
    //      永远留在 tmp（v23 导出不出 app 的根因）。所以必须单独验，不能指望 R3。
    var FIXED = ["exportDownload", "exportBlob", "openExternal"];
    var missF = [];
    for (var fj = 0; fj < FIXED.length; fj++) {
      if (!host || typeof host[FIXED[fj]] !== "function") { missF.push(FIXED[fj]); }
    }
    try { host.log("R3B_FIXED " + (missF.length === 0 ? "ALL_OK" : "MISSING=" + missF.join(","))); } catch (eF2) {}
  })();

  try {
    Promise.resolve(window.__DBX_HARMONY__.call("api:readExternalSqlFile", ["/__bridge_no_such_file__.sql"])).then(
      function(){ try { host.log("R4_ERR_BAD 读不存在的文件竟然成功了"); } catch (e) {} },
      function(e){ try { host.log("R4_ERR_OK 错误已传到 JS: " + String(e && e.message ? e.message : e)); } catch (e2) {} });
  } catch (e) { try { host.log("R4_ERR_SYNC 同步抛错: " + String(e)); } catch (e2) {} }

  (function(){
    // ---- R7：A/B 实测（同步直返 vs 回填，各 100 次）----
    var AB_N = 100;
    var abPayload = JSON.stringify(['ab', 'cd']);
    try {
      var t1 = Date.now();
      var syncOk = 0, syncErr = '';
      for (var i1 = 0; i1 < AB_N; i1++) {
        try { var v1 = host.join(abPayload); if (typeof v1 === 'string' && v1.length > 0) { syncOk++; } }
        catch (e1) { if (syncErr === '') { syncErr = String(e1).slice(0, 90); } }
      }
      var tSync = Date.now() - t1;

      var abGot = 0, t2 = Date.now(), tAsync = -1;
      window.__DBX_HARMONY__.__ab = function(id) {
        abGot++;
        if (abGot >= AB_N) { tAsync = Date.now() - t2; }
      };
      for (var i2 = 0; i2 < AB_N; i2++) { try { host.echoPush(i2); } catch (e2) {} }

      setTimeout(function() {
        host.log('R7_AB sync=' + tSync + 'ms/' + AB_N + '次 ok=' + syncOk + ' (单次 '
          + (tSync / AB_N).toFixed(3) + 'ms 首错=' + syncErr + ')'
          + ' | push=' + tAsync + 'ms/' + AB_N + '次 ok=' + abGot + ' (单次 '
          + (tAsync / AB_N).toFixed(3) + 'ms)');
      }, 5000);
    } catch (eAB) {
      host.log('R7_AB 探针自身失败：' + String(eAB).slice(0, 120));
    }
    // ---- R8：低频存活探测（每 2s 真调一次，共 10 次 = 20s）----
    // ⚠️ 上一版用 typeof 查方法，全得 undefined —— 代理的方法是**动态派发**的，
    //    typeof 看不见但能调。所以这里必须用**真实调用**判死活。
    var r8p = JSON.stringify(['r8', 'probe']);
    var r8n = 0;
    var r8say = function(tag) {
      var res = 'OK';
      try { res = String(window.__dbxHost.join(r8p)).slice(0, 30); }
      catch (eR) { res = 'THROW: ' + String(eR).slice(0, 110); }
      var msg = 'R8_LIVE ' + tag + ' t=' + (Date.now() - t0) + 'ms ' + res;
      try { window.__dbxHost.log(msg); } catch (eL) { console.log(msg); }
    };
    r8say('base');
    var r8timer = setInterval(function() {
      r8n++;
      r8say('n' + r8n);
      if (r8n >= 10) { clearInterval(r8timer); }
    }, 2000);
    try { host.netProbe(String(location.origin)); host.log("R5_VOID netProbe 已调用"); }
    catch (e) { try { host.log("R5_VOID_FAIL " + String(e)); } catch (e2) {} }
  })();

  (function(){
    try {
      var H = window.__DBX_HARMONY__;
      var shape = H.shapes["dialog:pickDirectory"];
      var ok = (typeof H.deliver === "function") && shape === "async";
      host.log("R6_DELIVER " + (ok ? "OK" : "BAD") + " deliver=" + typeof H.deliver + " shape=" + shape);
    } catch (e) { try { host.log("R6_DELIVER_FAIL " + String(e)); } catch (e2) {} }
  })();

  setTimeout(function(){
    try { host.log("Q3_LATER readyState=" + document.readyState + " elapsedMs=" + (Date.now() - t0)); } catch (e) {}
  }, 0);

  // ---- 通用 Blob 下载拦截 -----------------------------------------------
  // 上游 web 分支有 7+ 处「new Blob → <a download> → click()」的前端下载
  // （表结构 SQL / 画布导出 / Nacos 配置 / 保存的 SQL / 诊断日志 / 单元格值 …），
  // 浏览器有下载管理器兜着，ArkWeb 没有：点了无声无息。逐个补丁是无底洞，
  // 所以在这里**通用拦截**：download 属性 + blob: URL 的 a.click() 一律转交
  // 宿主 exportBlob（保存框落盘）；其余点击（无 download / http URL）原样放行。
  // 注：http-DVUuPqNe.js 里那几处已单独补丁直调 exportDownload/exportBlob，
  //     不走这里；两套并存互不干扰。
  (function(){
    var blobMap = new Map();
    var origCreate = URL.createObjectURL;
    URL.createObjectURL = function(b){
      var u = origCreate.call(URL, b);
      try { if (b instanceof Blob) { blobMap.set(u, b); } } catch (e) {}
      return u;
    };
    var origRevoke = URL.revokeObjectURL;
    URL.revokeObjectURL = function(u){
      try { blobMap.delete(u); } catch (e) {}
      return origRevoke.call(URL, u);
    };
    var origClick = HTMLAnchorElement.prototype.click;
    HTMLAnchorElement.prototype.click = function(){
      var d = this.getAttribute("download") || "";
      var h = this.href || "";
      if (d && h.indexOf("blob:") === 0 && blobMap.has(h)) {
        var blob = blobMap.get(h);
        blobMap.delete(h);
        var anchor = this;
        var host2 = globalThis.__dbxHost;
        if (host2 && typeof host2.exportBlob === "function") {
          var fr = new FileReader();
          fr.onload = function(){
            var r = String(fr.result);
            var b64 = r.slice(r.indexOf(",") + 1);
            // 空内容（0 字节 Blob）也要交宿主 —— 弹保存框落空文件，
            // 不能静默吞掉（那样「导出空结果集」就完全没反应了）。
            if (b64 !== null) { host2.exportBlob(d, b64); }
          };
          fr.onerror = function(){ origClick.call(anchor); };
          fr.readAsDataURL(blob);
          return;
        }
      }
      return origClick.call(this);
    };
  })();

  // ---- 设置镜像：回灌 + 挂写 ---------------------------------------------
  // 浏览器存储按 origin（含端口）分区，端口一变设置就读不到。宿主把 localStorage
  // 全量镜像在 dataDir/prefs-mirror.json 里（与 origin 无关），这里：
  //   ① document-start 把镜像**回灌**进 localStorage（本 origin 没有的键才灌，
  //      避免覆盖掉当前 origin 里更新的值）；
  //   ② 给 setItem / removeItem 挂上镜像写入，之后每次改设置都会同步到宿主。
  // 前端代码零改动（不需要产物补丁）。这个脚本跑在页面脚本之前，所以页面读到的
  // 就是回灌后的值。
  (function(){
    var host3 = globalThis.__dbxHost;
    if (!host3 || typeof host3.prefsLoad !== "function") { return; }
    var restored = 0;
    var failed = 0;
    try {
      var mirror = JSON.parse(host3.prefsLoad() || "{}");
      var keys = Object.keys(mirror);
      for (var i = 0; i < keys.length; i++) {
        var k = keys[i];
        try {
          if (localStorage.getItem(k) === null) {
            localStorage.setItem(k, mirror[k]);
            restored++;
          }
        } catch (e1) { failed++; }
      }
      try {
        host.log("R9_PREFS 回灌 " + restored + "/" + keys.length + " 个键" +
          (failed ? " 失败 " + failed : "") + " value=" + (restored > 0 ? "YES" : "NO"));
      } catch (e2) {}
    } catch (e3) {
      try { host.log("R9_PREFS 镜像解析失败 " + String(e3)); } catch (e4) {}
      return;
    }
    // 播种：把**当前** localStorage 里已有的键也推进镜像 —— 否则首次升级时，
    // 老数据要等到"下一次被改写"才会进镜像，期间仍会随 origin 变化而丢。
    var seeded = 0;
    try {
      for (var j = 0; j < localStorage.length; j++) {
        var kj = localStorage.key(j);
        if (kj === null) { continue; }
        if (!Object.prototype.hasOwnProperty.call(mirror, kj)) {
          host3.prefsSave(String(kj), String(localStorage.getItem(kj)));
          seeded++;
        }
      }
      try { host.log("R9_PREFS 播种 " + seeded + " 个键（镜像现有 " + keys.length + "）"); } catch (e7) {}
    } catch (e8) {
      try { host.log("R9_PREFS 播种失败 " + String(e8)); } catch (e9) {}
    }
    // 挂写：只在镜像成功回灌后挂，避免把坏状态扩散出去
    var origSet = Storage.prototype.setItem;
    var origRemove = Storage.prototype.removeItem;
    Storage.prototype.setItem = function(key, value){
      var r = origSet.call(this, key, value);
      try {
        if (this === localStorage) { host3.prefsSave(String(key), String(value)); }
      } catch (e5) {}
      return r;
    };
    Storage.prototype.removeItem = function(key){
      var r = origRemove.call(this, key);
      try {
        if (this === localStorage) { host3.prefsRemove(String(key)); }
      } catch (e6) {}
      return r;
    };
  })();

  // ---- 启动诊断（2026-11-03）------------------------------------------------
  // 现象：启动门（[data-startup-loading]）一直转，前端日志停在
  // queryStore.initOpenTabs 之后，既没走完 initApp 也没抛 connection.loadFailed
  // —— 典型的「某个 await 永远不 settle」。这里把在途 fetch 记下来，8s / 20s
  // 各打一次：还能看到启动门就把「谁还没回来」写进 console（会被 onConsole 落盘）。
  // 定位完可以留着：正常启动 8s 时启动门早没了，不会输出。
  // ⚠️ 本段在模板字符串里，注释里不要出现反引号或美元花括号，会把模板截断。
  (function(){
    var INFLIGHT = {};
    var seq = 0;
    function probe(tag){
      var gate = document.querySelector("[data-startup-loading]");
      if (!gate) { return; }
      var keys = Object.keys(INFLIGHT);
      var lines = [];
      for (var i = 0; i < keys.length; i++) {
        lines.push(keys[i] + " (" + (Date.now() - INFLIGHT[keys[i]]) + "ms)");
      }
      try {
        console.warn("[startup-probe " + tag + "] 启动门仍在，在途 fetch=" + keys.length
          + (lines.length ? (" → " + lines.join(" | ")) : ""));
      } catch (e0) {}
      // 兜底：8 秒还挂着就先把遮罩撤掉，让用户能看见界面（此时连接/标签往往已经就绪，
      // 卡住的只是后面的外观/桌面设置这类收尾步骤）。留一条日志便于事后对账。
      // 只有当 #root 里除遮罩之外**还有节点**时才撤 —— 否则说明界面根本没挂上，
      // 撤了只会看到一片空白，还不如留着转圈。
      try {
        var root = document.getElementById("root");
        var siblings = root ? root.children.length : 0;
        if (siblings >= 2) {
          try { gate.parentNode.removeChild(gate); } catch (eR) { gate.style.display = "none"; }
          window.__DBX_GATE_GONE__ = 1;
          console.warn("[startup-probe " + tag + "] 已强制撤下启动遮罩（兜底，非正常路径）");
        } else {
          console.warn("[startup-probe " + tag + "] 未撤遮罩：#root 只有 " + siblings + " 个节点");
        }
      } catch (e2) {}
    }
    // 定时器先挂上：后面包 fetch 万一抛异常，也不能把诊断一起吞掉（第一版就是这么丢的）。
    setTimeout(function(){ probe("8s"); }, 8000);
    setTimeout(function(){ probe("20s"); }, 20000);
    setTimeout(function(){
      try { console.warn("[startup-probe] armed ok, readyState=" + document.readyState); } catch (e1) {}
    }, 3000);
    try {
      var origFetch = window.fetch;
      if (typeof origFetch === "function") {
        window.fetch = function(input){
          var url = (typeof input === "string") ? input : ((input && input.url) || "");
          seq += 1;
          var key = String(url).slice(0, 140) + " #" + seq;
          INFLIGHT[key] = Date.now();
          var p = origFetch.apply(this, arguments);
          try { p.then(function(){ delete INFLIGHT[key]; }, function(){ delete INFLIGHT[key]; }); } catch (e3) {}
          return p;
        };
      }
    } catch (e4) {
      try { console.warn("[startup-probe] 包 fetch 失败：" + String(e4)); } catch (e5) {}
    }
  })();

  // ---- 三键配色跟随页面深浅色 ---------------------------------------------
  // 页面把深浅色落在 document.documentElement 的 dark 类上（useTheme 里
  // classList.toggle('dark', isDark)），而 isDark 本身可能是算出来的（system 模式看
  // prefers-color-scheme、自定义配色看背景亮度）。所以这里**观察那个类**，
  // 把结果推给宿主去设 setDecorButtonStyle 的 colorMode —— 与页面所见一致。
  (function(){
    var host6 = globalThis.__dbxHost;
    if (!host6 || typeof host6.windowDecorDark !== "function") { return; }
    var last = null;
    function sync(){
      var isDark = false;
      try { isDark = document.documentElement.classList.contains("dark"); } catch (e) {}
      // document-start 阶段 Vue 尚未挂载、html.dark 还没加上：此时不抢报 light，
      // 避免深色主题冷启动时闪一下浅色遮罩。等 DOMContentLoaded 或 html.dark 出现再报。
      if (!isDark && document.readyState === "loading") { return; }
      if (isDark === last) { return; }
      last = isDark;
      try {
        host6.windowDecorDark(isDark);
        host6.log("R12_DECOR_DARK 页面深浅色=" + (isDark ? "dark" : "light"));
      } catch (e1) {}
    }
    sync();
    try { document.addEventListener("DOMContentLoaded", sync); } catch (e0) {}
    try {
      var mo = new MutationObserver(sync);
      mo.observe(document.documentElement, { attributes: true, attributeFilter: ["class"] });
    } catch (e2) {}
    // 兜底：页面挂载后才应用主题，前几秒再对齐几次
    var n = 0;
    var timer = setInterval(function(){
      n++; sync();
      if (n >= 10) { clearInterval(timer); }
    }, 500);
    window.__dbxSyncDecorDark = sync;
  })();

  // ---- 关于页重做（2026-11-03）---------------------------------------------
  // 来龙去脉：关于页的自定义原本由 spike/webpatch/patch.mjs 做「产物字符串替换」，
  // 11-01 废弃该脚本后（改成运行时注入），关于页就退回上游默认了 —— 支持信息卡、
  // 更新设置卡、更新日志面板、dbxio 外链宫格全回来了，而软件说明 / 版本信息 /
  // 用户群 / 开源许可全没了（实测产物里这几个词 0 命中）。
  //
  // 这里用 DOM 级重写补回来：按**文案**识别卡片（不依赖 Tailwind 类名，上游换皮也
  // 还能用），删掉不该有的，追加我们自己的四张卡。文案与旧补丁一致，只订正了一处：
  // 旧文案写「使用系统已安装的毕昇 JDK 17」，现在 Java 运行时是随包内置的 JRE 21。
  // 幂等：section 上打 data-dbx-about；Vue 重新挂载会换掉节点，所以用 MutationObserver
  // 监听 + 去抖反复补。
  (function(){
    var H4 = window.__DBX_HARMONY__;
    var appVersion = (H4 && H4.appVersion) ? String(H4.appVersion) : "";
    var DROP = ["支持信息", "更新日志", "检查更新", "dbxio.com"];
    // 友情链接（作者的其他鸿蒙应用）。与旧版 reco-inject.js 的清单一致。
    // 🔴 链接不要带 target="_blank"：ArkWeb 会走 onWindowNew，宿主没实现 = 点了没反应。
    //    同窗口导航会被宿主 onLoadIntercept 拦下交给系统浏览器。
    var FRIENDS = [
      ["NextEditor", "写代码、改配置、翻大日志", "https://appgallery.huawei.com/app/detail?id=com.typique.editor&channelId=SHARE&source=appshare"],
      ["RedisOhDesk", "运维 Redis 实例", "https://appgallery.huawei.com/app/detail?id=com.kehahn.redisohdesk&channelId=SHARE&source=appshare"],
      ["FreeBoard", "快速画草图、讲清楚想法", "https://appgallery.huawei.com/app/detail?id=com.kehahn.freeboard&channelId=SHARE&source=appshare"],
      ["NextDB", "管理多种数据库、写 SQL（DBX 移植）", "https://appgallery.huawei.com/app/detail?id=com.kehahn.dbx&channelId=SHARE&source=appshare"],
      ["Retriever", "调接口、测 API、写接口用例（bruno 移植）", "https://appgallery.huawei.com/app/detail?id=com.kehahn.bruno&channelId=SHARE&source=appshare"]
    ];

    function el(tag, cls, text){
      var n = document.createElement(tag);
      if (cls) { n.className = cls; }
      if (text !== undefined && text !== null) { n.textContent = text; }
      return n;
    }

    // 与页面其它设置卡同构：外层 rounded-lg border p-4，标题一行，正文若干段。
    function card(title, build){
      var box = el("div", "rounded-lg border p-4");
      var head = el("div", "min-w-0 space-y-1");
      head.appendChild(el("div", "text-sm font-semibold", title));
      box.appendChild(head);
      var body = el("div", "mt-3 space-y-2 text-sm leading-relaxed text-muted-foreground");
      build(body);
      box.appendChild(body);
      return box;
    }

    function para(body, text){ body.appendChild(el("p", "", text)); }

    function infoRow(body, label, valueNode){
      var row = el("div", "flex items-center justify-between gap-3");
      row.appendChild(el("span", "text-muted-foreground", label));
      row.appendChild(valueNode);
      body.appendChild(row);
    }

    function mono(text){ return el("span", "font-mono", text); }

    function buildSoftware(){
      return card("软件说明", function(body){
        para(body, "NextDB 是一款开源的多数据库客户端，支持 MySQL、PostgreSQL、Oracle、SQL Server、SQLite、Redis、MongoDB、ClickHouse、TDengine 等 80 余种数据库，提供 SQL 编辑与执行、对象浏览、表结构与数据管理、数据导入导出、SQL 库与连接管理、SSH 隧道等能力。");
        para(body, "本版本由社区从上游开源项目 DBX 移植到 OpenHarmony（鸿蒙 PC / 平板）：界面、窗口与数据访问均针对鸿蒙运行环境适配，非官方发布。上游支持的数据库类型均已适配，常用驱动（原生协议 + 内置 agent）随包内置、开箱即用，其余类型可在「驱动管理」中按需下载。");
        para(body, "依赖 JDBC 的数据库类型使用随包内置的 Java 运行时（JRE 21，无需另行安装或配置）；文件的打开与保存统一通过系统文件选择器完成。");
      });
    }

    function buildVersion(){
      return card("版本信息", function(body){
        infoRow(body, "软件名称", mono("NextDB(from dbx)"));
        infoRow(body, "本应用版本", mono(appVersion || "—"));
        infoRow(body, "适配的上游版本", mono("DBX 0.6.61"));
        var link = el("a", "font-mono text-primary underline underline-offset-2", "github.com/t8y2/dbx");
        link.setAttribute("href", "https://github.com/t8y2/dbx");
        link.setAttribute("rel", "noopener noreferrer");
        infoRow(body, "上游项目主页", link);
      });
    }

    function buildGroup(){
      var box = el("div", "rounded-lg border p-4");
      var head = el("div", "flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between");
      var left = el("div", "min-w-0 space-y-1");
      left.appendChild(el("div", "text-sm font-semibold", "用户交流群"));
      left.appendChild(el("p", "text-sm text-muted-foreground", "使用中遇到的适配问题与建议，欢迎加群反馈。"));
      head.appendChild(left);
      var right = el("div", "flex flex-col items-end gap-1");
      var qq = el("a", "select-text font-mono text-lg text-primary underline underline-offset-2", "344958243");
      qq.setAttribute("href", "https://qm.qq.com/q/2HdYdRsBC0");
      qq.setAttribute("rel", "noopener noreferrer");
      right.appendChild(qq);
      right.appendChild(el("span", "text-xs text-muted-foreground", "点击跳转加群"));
      head.appendChild(right);
      box.appendChild(head);
      return box;
    }

    function buildLicense(){
      return card("开源许可", function(body){
        para(body, "本软件基于开源项目 DBX 二次开发，遵循 Apache License 2.0 许可协议（完整许可文本见应用包内 LICENSE 文件）。");
        para(body, "本项目为社区维护的 OpenHarmony 适配版本，非官方发布，与原作者及 DBX 项目团队无隶属关系；上游的出色工作是本版本的基础，一并致谢。");
      });
    }

    // 友情链接：一行一个应用（左名字右用途），点一行跳应用市场。
    function buildFriends(){
      var box = el("div", "rounded-lg border p-4");
      var head = el("div", "min-w-0 space-y-1");
      head.appendChild(el("div", "text-sm font-semibold", "友情链接"));
      box.appendChild(head);
      box.appendChild(el("p", "mt-2 text-sm leading-relaxed text-muted-foreground",
        "作者的其他鸿蒙 PC / 平板生产力工具，均已在华为应用市场发布："));
      var list = el("div", "mt-3 flex flex-col");
      for (var i = 0; i < FRIENDS.length; i++){
        var row = el("a", "flex items-center justify-between gap-3 rounded px-2 py-1.5 hover:bg-muted");
        row.setAttribute("href", FRIENDS[i][2]);
        row.setAttribute("rel", "noopener noreferrer");
        row.appendChild(el("span", "font-mono text-primary", FRIENDS[i][0]));
        row.appendChild(el("span", "text-xs text-muted-foreground text-right", FRIENDS[i][1]));
        list.appendChild(row);
      }
      box.appendChild(list);
      return box;
    }

    function fixAbout(){
      var sec = document.querySelector('section[data-settings-search-id="about"]');
      if (!sec) { return; }
      // 用 busy 当重入锁，data-dbx-about 只在**重写完成后**才置位 ——
      // CSS 里 about 页靠这个标记控制显隐，未完成前保持隐藏，
      // 否则用户点进「关于」会先看到上游原版一闪再被替换。
      if (sec.getAttribute("data-dbx-about") === "1" || sec.getAttribute("data-dbx-about-busy") === "1") { return; }
      sec.setAttribute("data-dbx-about-busy", "1");
      var kids = Array.prototype.slice.call(sec.children);
      for (var i = 0; i < kids.length; i++){
        var t = kids[i].textContent || "";
        for (var j = 0; j < DROP.length; j++){
          if (t.indexOf(DROP[j]) >= 0){
            if (kids[i].parentNode) { kids[i].parentNode.removeChild(kids[i]); }
            break;
          }
        }
      }
      try {
        sec.appendChild(buildSoftware());
        sec.appendChild(buildVersion());
        sec.appendChild(buildGroup());
        sec.appendChild(buildFriends());
        sec.appendChild(buildLicense());
        // 可验证性：宿主日志里能查到这行，就不用靠肉眼判断补丁有没有生效。
        try {
          var host8 = globalThis.__dbxHost;
          if (host8 && typeof host8.log === "function") {
            host8.log("R13_ABOUT 关于页已重写 卡片数=" + sec.children.length);
          }
        } catch (e3) {}
      } catch (e) {
        try { console.error("[about] 重写失败：" + String(e)); } catch (e2) {}
      }
      // 无论成功失败都放行，避免「重写抛异常 → 关于页永久空白」
      sec.setAttribute("data-dbx-about", "1");
      sec.removeAttribute("data-dbx-about-busy");
    }

    // 「更新管理」页：去掉 DBX（本体自更新）与 JDBC（Java 驱动更新）两格。
    // 鸿蒙版这两条都不成立 —— 本体走应用市场分发、JDBC 驱动随包内置，
    // 留着只会永远显示「正在检查更新…」。只认那个 2x2 网格：格子文案以这两个词开头。
    function fixUpdates(){
      var sec = document.querySelector('section[data-settings-search-id="updates"]');
      if (!sec) { return; }
      if (sec.getAttribute("data-dbx-upd") === "1") { return; }
      var divs = sec.querySelectorAll("div");
      for (var i = 0; i < divs.length; i++){
        var kids = Array.prototype.slice.call(divs[i].children);
        if (kids.length < 2) { continue; }
        var withAuto = 0;
        for (var k = 0; k < kids.length; k++){
          if ((kids[k].textContent || "").indexOf("自动更新") >= 0) { withAuto++; }
        }
        if (withAuto < 2) { continue; }
        var removed = 0;
        for (var j = 0; j < kids.length; j++){
          var t = (kids[j].textContent || "").replace(/^\s+/, "");
          if (t.indexOf("DBX") === 0 || t.indexOf("JDBC") === 0){
            if (kids[j].parentNode) { kids[j].parentNode.removeChild(kids[j]); removed++; }
          }
        }
        if (removed > 0){
          sec.setAttribute("data-dbx-upd", "1");
          try {
            var h9 = globalThis.__dbxHost;
            if (h9 && typeof h9.log === "function") {
              h9.log("R14_UPDATES 更新管理已去掉 " + removed + " 项，原 " + kids.length + " 项");
            }
          } catch (e4) {}
        }
        return;
      }
    }

    // 驱动管理：内置驱动（随包分发的 libdbx_agent_*.so）不给「卸载」按钮。
    // 内置判定**不写死**：读 /api/agents/installed 里 bundled=true 的 label，
    // 再按「整行文本以此 label 开头」定位行。后端也加了同样的闸门（返回值里会说明
    // 「随应用分发，不支持卸载」），所以即使这里没匹配上，也不会真删掉内置驱动。
    var bundledLabels = null;
    function loadBundledLabels(){
      if (bundledLabels) { return Promise.resolve(bundledLabels); }
      return fetch("/api/agents/installed").then(function(r){ return r.json(); }).then(function(list){
        var out = [];
        for (var i = 0; i < list.length; i++){
          var a = list[i];
          if (a && a.bundled && a.label) { out.push(String(a.label).replace(/\s+/g, "")); }
        }
        bundledLabels = out;
        return out;
      })["catch"](function(){ bundledLabels = []; return bundledLabels; });
    }

    function hideBundledUninstall(labels){
      if (!labels || !labels.length) { return; }
      var btns = document.querySelectorAll('button[class*="hover:text-destructive"]');
      var hit = 0;
      for (var i = 0; i < btns.length; i++){
        var b = btns[i];
        if ((b.textContent || "").replace(/\s+/g, "") !== "卸载") { continue; }
        if (b.getAttribute("data-dbx-hide-uninstall") === "1") { continue; }
        var row = b.parentElement;
        var depth = 0;
        var matched = false;
        while (row && depth < 5){
          var t = (row.textContent || "").replace(/\s+/g, "");
          // 行文本要短（避免一路走到整个弹窗，拿第一行的名字误伤所有按钮）
          if (t.length > 0 && t.length < 160) {
            for (var j = 0; j < labels.length; j++){
              if (labels[j].length >= 3 && t.indexOf(labels[j]) === 0) { matched = true; break; }
            }
          }
          if (matched) { break; }
          row = row.parentElement;
          depth++;
        }
        if (matched){
          b.style.display = "none";
          b.setAttribute("data-dbx-hide-uninstall", "1");
          hit++;
        }
      }
      if (hit > 0){
        try {
          var h10 = globalThis.__dbxHost;
          if (h10 && typeof h10.log === "function") { h10.log("R15_DRIVERS 内置驱动隐藏卸载按钮 " + hit + " 个"); }
        } catch (e5) {}
      }
    }

    // 驱动管理 → 「Java 运行时」选择器与「JRE 21 运行时 / 安装」那一行：整块去掉。
    // 鸿蒙侧后端默认就用系统 java（包里的私有 HNP JDK 21，JAVA_HOME 由 0018 注入），
    // 不需要用户选，更不该引导他下载一份 36MB 的 managed JRE（那条路还要解压，
    // 会撞上 hmdfs 不支持符号链接的问题）。找的是「文字最少的那个 div」= 标签本身，
    // 再隐藏它的父节点（真正的一行）。
    var jreHidden = 0;
    function hideJavaRuntimeBlocks(){
      var nodes = document.querySelectorAll("div");
      var hit = 0;
      for (var i = 0; i < nodes.length; i++) {
        var el = nodes[i];
        if (el.getAttribute("data-dbx-hide-jre") === "1") { continue; }
        var text = (el.textContent || "").trim();
        if (text.length === 0 || text.length > 120) { continue; }
        if (text.indexOf("Java 运行时") !== 0 && text.indexOf("JRE 21 运行时") !== 0) { continue; }
        var row = el.parentElement || el;
        row.setAttribute("data-dbx-hide-jre", "1");
        row.style.display = "none";
        hit++;
      }
      if (hit > 0) {
        jreHidden += hit;
        try {
          var h12 = globalThis.__dbxHost;
          if (h12 && typeof h12.log === "function") {
            h12.log("R17_JRE 隐藏 Java 运行时设置 " + hit + " 块（累计 " + jreHidden + "）");
          }
        } catch (e7) {}
      }
    }
    function fixDrivers(){
      // 只在驱动管理弹窗出现时才去查（否则每个页面都会白跑一次请求）
      if (!document.querySelector('button[class*="hover:text-destructive"]')) { return; }
      hideJavaRuntimeBlocks();
      if (bundledLabels) { hideBundledUninstall(bundledLabels); return; }
      loadBundledLabels().then(hideBundledUninstall);
    }

    // 顶栏「App 更新」入口 + GitHub 入口 + 「更新管理」整页：鸿蒙版都不成立。
    //
    // · App 更新：有新版时按钮会从灰图标变成带文字的实心按钮，是启动时就停在顶栏的提醒；
    //   本体走应用市场分发，应用内自更新没有意义。
    // · GitHub：上游项目的仓库入口，鸿蒙版由本仓库分发，指过去是错的。
    //   ⚠️ 这个按钮没有任何 data 属性（dump 过：13 个按钮里它全空），只能靠 svg 的
    //   path d 前缀认 —— GitHub logo 的 path 以 "M12 0C5.37 0 0 5.37 0 12" 开头。
    // · 更新管理整页：只剩「JDBC 驱动」等一堆永远在检查中的格子，直接藏掉，
    //   连同设置左侧的导航项一起（导航项也没有 data 标识，按文案「更新管理」认）。
    //
    // 用 CSS 而不是删节点：Vue 重渲染会把节点加回来，删了会闪一下再回来。
    // 另外「关于」页要靠 data-dbx-about 这个标记来控制显隐（见 fixAbout），
    // 未重写完成前保持 hidden，避免先看到上游原版再被替换的闪屏。
    //
    // ⚠️ 本段整体处在一个模板字符串里：注释里**不能出现反引号**，否则会提前闭合。
    function hideUpdateEntry(){
      if (document.querySelector("style[data-dbx-update]")) { return; }
      try {
        var css = "[data-toolbar-update-trigger]{display:none!important}"
          + ".app-toolbar button:has(path[d^='M12 0C5.37 0 0 5.37 0 12']){display:none!important}"
          + "section[data-settings-search-id='updates']{display:none!important}"
          + "section[data-settings-search-id='about']:not([data-dbx-about='1']){visibility:hidden!important}";
        var st = document.createElement("style");
        st.setAttribute("data-dbx-update", "1");
        st.textContent = css;
        (document.head || document.documentElement).appendChild(st);
        var h13 = globalThis.__dbxHost;
        if (h13 && typeof h13.log === "function") {
          h13.log("R18_UPDATE 顶栏更新/GitHub 入口与更新管理页已隐藏");
        }
      } catch (e8) {}
    }

    // :has() 万一不被支持（老内核），用 JS 兜底；导航项也必须走 JS（按文案认）。
    function hideUpdateEntryFallback(){
      var btns = document.querySelectorAll(".app-toolbar button");
      for (var i = 0; i < btns.length; i++){
        var p = btns[i].querySelector("path[d^='M12 0C5.37 0 0 5.37 0 12']");
        if (p && btns[i].style.display !== "none") { btns[i].style.display = "none"; }
      }
      var all = document.querySelectorAll("button");
      for (var j = 0; j < all.length; j++){
        var t = String(all[j].textContent || "").replace(/\s+/g, "");
        if (t === "更新管理" && all[j].style.display !== "none") { all[j].style.display = "none"; }
      }
    }

    function fixAll(){ fixAbout(); fixUpdates(); fixDrivers(); fixBrandText(); hideUpdateEntry(); hideUpdateEntryFallback(); }

    // 品牌文案：迁移向导 / 启动门里写的是上游名 DBX，本应用叫 NextDB。
    // 只改这两个页面的文本节点，不碰别处（连接名、SQL 里出现 DBX 是用户数据）。
    // ⚠️ 环境变量名 DBX_SECRET_KEY / DBX_SECRET_KEY_FILE 必须保留 —— 后端读的就是这两个
    //    名字，改了用户照文档配置反而失效。所以用 DBX(?!_) 这个负向断言跳过。
    var brandFixed = 0;
    function replaceBrandIn(root){
      if (!root) { return 0; }
      var walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, null);
      var node = null;
      var hit = 0;
      while ((node = walker.nextNode())) {
        var s = node.nodeValue;
        if (!s || s.indexOf("DBX") < 0) { continue; }
        var r = s.replace(/DBX(?!_)/g, "NextDB");
        if (r !== s) { node.nodeValue = r; hit++; }
      }
      return hit;
    }
    function fixBrandText(){
      var n = 0;
      // ① 迁移向导：根是 <main>，用文案认（class 是压缩后的哈希，不可依赖）
      var mains = document.querySelectorAll("main");
      for (var i = 0; i < mains.length; i++) {
        var t = mains[i].textContent || "";
        if (t.indexOf("升级后的首次启动") >= 0 || t.indexOf("数据安全升级") >= 0) {
          n += replaceBrandIn(mains[i]);
          break;
        }
      }
      // ② 启动门（正在启动 DBX…）
      var gate = document.querySelector("[data-startup-loading]");
      if (gate) { n += replaceBrandIn(gate); }
      if (n > 0) {
        brandFixed += n;
        try {
          var h11 = globalThis.__dbxHost;
          if (h11 && typeof h11.log === "function") {
            h11.log("R16_BRAND 品牌文案替换 " + n + " 处（累计 " + brandFixed + "）");
          }
        } catch (e6) {}
      }
    }

    var pending = null;
    function schedule(){
      if (pending) { return; }
      pending = setTimeout(function(){ pending = null; fixAll(); }, 250);
    }

    function bootAbout(){
      fixAll();
      try {
        var mo = new MutationObserver(schedule);
        mo.observe(document.body, { childList: true, subtree: true });
      } catch (e) {}
      // 兜底：首屏挂载较慢，前 20 秒再补几次
      var n = 0;
      var timer = setInterval(function(){
        n++; fixAll();
        if (n >= 40) { clearInterval(timer); }
      }, 500);
    }

    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", bootAbout);
    } else {
      bootAbout();
    }
  })();

  // ---- 「跟随系统」主题：接管 prefers-color-scheme -------------------------
  // 前端 useTheme 在 system 模式下用 matchMedia('(prefers-color-scheme: dark)') 判断，
  // 而本 SDK 的 ArkWeb 没有 .darkMode() 可用（枚举没导出）→ 这段把该查询的结果
  // 换成宿主上报的**系统深浅色**，并在系统切换时派发 change 事件：
  //   系统切换 → 宿主推 __dbxSetSystemDark → 这里改值并通知监听者
  //   → useTheme 重算 isDark → html.dark 变化 → 三键配色观察器回推宿主（闭环）
  (function(){
    var host7 = globalThis.__dbxHost;
    if (!host7 || typeof host7.systemColorMode !== "function") { return; }
    var origMatch = window.matchMedia;
    if (typeof origMatch !== "function") { return; }
    var dark = false;
    try { dark = host7.systemColorMode() === "dark"; } catch (e) {}
    var listeners = [];

    function makeMql(query){
      var q = String(query);
      var isDark = q.indexOf("dark") >= 0;
      return {
        media: q,
        get matches(){ return isDark ? dark : !dark; },
        onchange: null,
        addEventListener: function(type, fn){ if (type === "change" && fn) { listeners.push(fn); } },
        removeEventListener: function(type, fn){
          var i = listeners.indexOf(fn);
          if (i >= 0) { listeners.splice(i, 1); }
        },
        addListener: function(fn){ if (fn) { listeners.push(fn); } },
        removeListener: function(fn){ var i = listeners.indexOf(fn); if (i >= 0) { listeners.splice(i, 1); } },
        dispatchEvent: function(){ return false; }
      };
    }

    window.matchMedia = function(query){
      if (String(query).indexOf("prefers-color-scheme") >= 0) { return makeMql(query); }
      return origMatch.call(window, query);
    };
    window.__dbxSetSystemDark = function(isDark){
      if (isDark === dark) { return; }
      dark = isDark;
      var ev = { matches: isDark, media: "(prefers-color-scheme: dark)" };
      for (var i = 0; i < listeners.length; i++) {
        try { listeners[i](ev); } catch (e) {}
      }
      try { host7.log("R13_SYSDARK 系统深浅色=" + (isDark ? "dark" : "light")); } catch (e2) {}
    };
    try { host7.log("R13_SYSDARK 已接管 prefers-color-scheme，初始=" + (dark ? "dark" : "light")); } catch (e3) {}
  })();

  // ---- 外链统一交给系统浏览器 ---------------------------------------------
  // ArkWeb 里点 http(s) 链接是**在 Web 组件内导航**（没有地址栏、回不到应用），
  // 带 target=_blank 的则触发 onCreateWindow —— 宿主不接就是"点了没反应"
  // （与 <input type=file> 是同一个坑）。统一在捕获阶段拦下，交宿主 openLink。
  (function(){
    var host8 = globalThis.__dbxHost;
    if (!host8 || typeof host8.openExternal !== "function") { return; }
    function isHttp(u){
      var s = String(u || "").toLowerCase();
      return s.indexOf("http://") === 0 || s.indexOf("https://") === 0;
    }
    document.addEventListener("click", function(e){
      var el = e.target;
      if (!el || !el.closest) { return; }
      var a = el.closest("a[href]");
      if (!a) { return; }
      var href = a.getAttribute("href");
      if (!isHttp(href)) { return; }
      e.preventDefault();
      e.stopPropagation();
      try { host8.openExternal(String(href)); host8.log("R14_EXTLINK " + href); } catch (e1) {}
    }, true);
    var origOpen = window.open;
    window.open = function(u){
      if (isHttp(u)) {
        try { host8.openExternal(String(u)); host8.log("R14_EXTLINK(open) " + u); } catch (e2) {}
        return null;
      }
      return origOpen.apply(window, arguments);
    };
  })();

  // ---- 沉浸式顶栏：三键避让 + 拖动/双击 -----------------------------------
  // 按同业的方案（GetZ110/dbx-ohos）：**保留系统原生三键**（官方样式，度量由
  // setDecorButtonStyle 控制），应用只做两件事 ——
  //   ① 按三键区实时 rect 给 Web 顶栏预留右侧空间；
  //   ② 工具栏空白区拖动窗口、双击最大化（隐形标题条的事件已被宿主让出）。
  // ⚠️ 最大化/全屏时系统上报的 rect 是 0（系统把装饰撤掉，实测），所以**保留上
  //    一次的非零值**，否则最大化时顶栏会塌回右侧、内容与三键重叠。
  // 🔴 拖动必须等**真位移**才 startMoving：系统对"拖动最大化的窗口"的语义是
  //    「先还原再拖」，在 pointerdown 就调会让"最大化时点一下工具栏"直接退出最大化。
  (function(){
    var host4 = globalThis.__dbxHost;
    if (!host4 || typeof host4.windowDecor !== "function") { return; }
    var lastReserve = 0;

    function applyReserve(){
      var rect = null;
      try { rect = JSON.parse(host4.windowDecor() || "{}"); } catch (e) {}
      if (rect && rect.width > 0) { lastReserve = Math.round(rect.width + 8); }
      if (lastReserve <= 0) { lastReserve = 148; }   // 兜底：本机系统三键区 140vp + 8
      try {
        document.documentElement.style.setProperty("--dbx-titlebar-reserve", lastReserve + "px");
      } catch (e1) {}
    }
    try {
      var st = document.createElement("style");
      st.setAttribute("data-dbx-titlebar", "1");
      st.textContent = ".app-toolbar{padding-right:var(--dbx-titlebar-reserve,148px)!important}";
      (document.head || document.documentElement).appendChild(st);
      host4.log("R10_DECOR 顶栏按系统三键区避让（保留系统原生三键）");
    } catch (e2) {}
    applyReserve();
    window.__dbxApplyTitlebarReserve = applyReserve;
    var tick = 0;
    var poll = setInterval(function(){
      tick++; applyReserve();
      if (tick >= 8) { clearInterval(poll); }
    }, 500);
    window.addEventListener("resize", function(){ setTimeout(applyReserve, 300); });

    var pressX = 0, pressY = 0, pressActive = false;
    var DRAG_THRESHOLD = 5;
    document.addEventListener("pointerdown", function(e){
      if (e.pointerType === "mouse" && e.button !== 0) { return; }
      var el = e.target;
      if (!el || !el.closest) { return; }
      if (!el.closest("[data-tauri-drag-region]")) { return; }
      if (el.closest("button,input,select,textarea,a,[role=button],[contenteditable=true]")) { return; }
      pressActive = true; pressX = e.clientX; pressY = e.clientY;
    }, true);
    document.addEventListener("pointermove", function(e){
      if (!pressActive) { return; }
      if ((e.buttons & 1) === 0) { pressActive = false; return; }
      if (Math.abs(e.clientX - pressX) < DRAG_THRESHOLD && Math.abs(e.clientY - pressY) < DRAG_THRESHOLD) { return; }
      pressActive = false;
      try { host4.windowMove(); } catch (e4) {}
    }, true);
    document.addEventListener("pointercancel", function(){ pressActive = false; }, true);
    // 🔴 双击手势自己检测（pointerup 两次落点），**不依赖 dblclick 事件**：
    //    实测（2026-09-19）鼠标注入能合成 dblclick，但真机触摸/触控板双击不会触发它，
    //    导致"模拟测试过、真人双击没反应"。
    var lastTapT = 0, lastTapX = 0, lastTapY = 0;
    document.addEventListener("pointerup", function(e){
      var wasActive = pressActive; pressActive = false;
      var el = e.target;
      if (!el || !el.closest) { return; }
      if (!el.closest("[data-tauri-drag-region]")) { return; }
      if (el.closest("button,input,select,textarea,a,[role=button],[contenteditable=true]")) { return; }
      // 按下后拖动过的（>阈值）不算双击，那是一次窗口拖动
      if (!wasActive || Math.abs(e.clientX - pressX) >= DRAG_THRESHOLD || Math.abs(e.clientY - pressY) >= DRAG_THRESHOLD) {
        lastTapT = 0; return;
      }
      var now = Date.now();
      if (now - lastTapT < 400 && Math.abs(e.clientX - lastTapX) < 40 && Math.abs(e.clientY - lastTapY) < 40) {
        lastTapT = 0;
        try { host4.windowToggleMaximize(); } catch (e6) {}
      } else {
        lastTapT = now; lastTapX = e.clientX; lastTapY = e.clientY;
      }
    }, true);

    // 🔴 落定结论（2026-12-05 实测）：正主是宿主侧的
    //    zoomAccess(false) + zoomControlAccess(false)（见 Index.ets）。
    //    这里只是兜底：设备 API 低于 22 时 zoomControlAccess 不生效，
    //    页面这层仍能 preventDefault 拦住。
    //    只吃 Ctrl/⌘ 组合：普通滚轮、页面自己监听的 wheel（画布缩放之类）照旧
    //    —— preventDefault 挡的是浏览器默认缩放，不影响页面逻辑收到事件。
    //    计数器保留（不打日志，免得滚一下刷一行）；排查时 runJavaScript 读它即可。
    window.__DBX_ZOOM_BLOCKED__ = 0;
    document.addEventListener("wheel", function(e){
      if (e.ctrlKey || e.metaKey) {
        e.preventDefault();
        window.__DBX_ZOOM_BLOCKED__ = (window.__DBX_ZOOM_BLOCKED__ || 0) + 1;
      }
    }, { capture: true, passive: false });
    // 键盘通路同样走 browser zoom：Ctrl + '=' / '+' / '-' / '0'
    document.addEventListener("keydown", function(e){
      if (!(e.ctrlKey || e.metaKey)) { return; }
      var k = e.key;
      if (k === "+" || k === "=" || k === "-" || k === "_" || k === "0") {
        e.preventDefault();
        window.__DBX_ZOOM_BLOCKED__ = (window.__DBX_ZOOM_BLOCKED__ || 0) + 1;
      }
    }, true);
    // 一次性诊断（不刷屏）：pageZoom/pinch 都会体现在这几个值上 ——
    // Ctrl+滚轮 缩放 → devicePixelRatio 同比变、innerWidth 反向变。
    setTimeout(function(){
      try {
        console.info("[zoom-guard] dpr=" + window.devicePixelRatio
          + " innerW=" + window.innerWidth
          + " vvScale=" + (window.visualViewport ? window.visualViewport.scale.toFixed(3) : "n/a"));
      } catch (e0) {}
    }, 1500);
    // ── 导出：接住页面里的 <a download> 点击（2026-12-08）────────────────
    // dbx 的结果导出统一是 createElement("a") + a.download + a.click()，
    // 那是浏览器下载管理器的语义，ArkWeb 没有 —— 不接就是"点了没反应"。
    // 这里按 href 分两路交给宿主，**不依赖** ArkWeb 的下载实现：
    //   · blob: / data:  → 读成 base64 → exportBlob（内容在页面内存里，宿主取不到）
    //   · 其他（/api/export/... 或 http）→ exportDownload（宿主拉取 + 保存框）
    // 注意：捕获阶段拦下并阻止默认，避免 ArkWeb 再走一遍导航/下载。
    document.addEventListener("click", function(e){
      var el = e.target;
      var a = (el && el.closest) ? el.closest("a[download]") : null;
      if (!a) { return; }
      var href = a.getAttribute("href") || "";
      if (href.length === 0) { return; }
      var host = window.__dbxHost;
      if (!host) { return; }
      e.preventDefault();
      e.stopPropagation();
      var name = a.getAttribute("download") || "export.bin";
      if (href.indexOf("blob:") === 0 || href.indexOf("data:") === 0) {
        try {
          fetch(href).then(function(r){ return r.blob(); }).then(function(b){
            var fr = new FileReader();
            fr.onload = function(){
              var s = String(fr.result);
              var i = s.indexOf(",");
              if (host.exportBlob) { host.exportBlob(name, i >= 0 ? s.slice(i + 1) : ""); }
            };
            fr.readAsDataURL(b);
          }).catch(function(err){
            console.warn("[export] blob 转存失败：" + String(err));
          });
        } catch (err2) {
          console.warn("[export] 拦截异常：" + String(err2));
        }
      } else if (host.exportDownload) {
        host.exportDownload(href);
      }
    }, true);
  })();
})()`;

  // ⚠️ 用 split/join 而不是 replace：`__VERSION__` 在脚本里出现多次，
  //    而 String.replace 只换第一处（踩过）。
  return body.split('__CAPS__').join(capsJson)
    .split('__SHAPES__').join(shapesJson)
    .split('__VERSION__').join(String(version))
    .split('__APP_VERSION__').join(appVersion)
    .split('__IS_PHONE__').join(isPhone ? 'true' : 'false');
}

// ---------------------------------------------------------------------------
// 契约类型（与 Rust 桌面命令逐字对齐）
// ---------------------------------------------------------------------------

/** `api:searchSqlFileContents` 的中间结构（对齐上游 SqlFileContentSearchResult）。 */
interface SearchSegment {
  text: string;
  matched: boolean;
}

interface SearchLineMatch {
  lineNumber: number;
  column: number;
  lineText: string;
  segments: Array<SearchSegment>;
}

interface SearchFileMatch {
  path: string;
  matches: Array<SearchLineMatch>;
  totalMatches: number;
}

interface SearchSkipped {
  path: string;
  reason: string;
}

/** `api:syncSavedSqlDirectory` 的参数结构（对齐 Tauri 的 SavedSqlSyncRequest）。 */
interface SyncSqlEntry {
  folderName?: string;
  fileName: string;
  sql: string;
}

interface SyncSqlRequest {
  targetDir: string;
  entries: Array<SyncSqlEntry>;
}

interface SearchCtx {
  needle: string;
  query: string;
  filter: RegExp;
  files: Array<SearchFileMatch>;
  skipped: Array<SearchSkipped>;
  fileLimit: number;
  matchLimit: number;
  byteLimit: number;
  truncated: boolean;
}

/**
 * 把一行文本按 query 切成「命中 / 未命中」片段（大小写不敏感，保留原大小写）。
 * 前端 SavedSqlLineMatch.segments 就是这个形状，用于高亮。
 */
function buildSearchSegments(lineText: string, query: string): Array<SearchSegment> {
  const out: Array<SearchSegment> = [];
  if (query.length === 0 || lineText.length === 0) {
    return out;
  }
  const lowerLine = lineText.toLowerCase();
  const lowerQuery = query.toLowerCase();
  let cursor = 0;
  while (cursor < lineText.length) {
    const hit = lowerLine.indexOf(lowerQuery, cursor);
    if (hit < 0) {
      out.push({ text: lineText.slice(cursor), matched: false });
      break;
    }
    if (hit > cursor) {
      out.push({ text: lineText.slice(cursor, hit), matched: false });
    }
    out.push({ text: lineText.slice(hit, hit + query.length), matched: true });
    cursor = hit + query.length;
  }
  return out;
}

export interface SqlFileEntry {
  name: string;
  path: string;
  is_dir: boolean;
  children: Array<SqlFileEntry>;
}

/**
 * `api:*` 能力的参数是**位置参数数组**，不是对象。
 *
 * 🔴 这是实测得来的，别改回去：前端调 API 是 `listSqlFilesInFolder(path, filter)`，
 *    而 `$()` 分派工厂把 `...t` 原样交给宿主 → 宿主收到的是 `["路径","*.sql"]`。
 *    一开始我按 `{folderPath, fileFilter}` 读，于是 `args.folderPath` 是 undefined，
 *    最终报出一句 `Cannot read property startsWith of undefined`（见文档 §11）。
 */
interface SelfTestArgs {
  from: string;
  /** 页面 origin（`http://127.0.0.1:<port>`）—— 让自检能打一条真实 HTTP 通路。 */
  base?: string;
}

/** 读文件快照的返回（对齐上游 `read_external_sql_file`）。 */
/** 导出下载的中间结果（HTTP 拉回来的二进制 + 从响应头解析出的文件名）。 */
interface ExportPayload {
  body: ArrayBuffer;
  fileName: string;
}

interface ReadSnapshot {
  content: string;
  version: ExternalSqlFileVersion;
}

/**
 * 外部 SQL 文件的版本（对齐 Rust `ExternalSqlFileVersion`）。
 *
 * 🔴 **形状必须是对象，不能是字符串**：保存时前端把 `version.contentHash` 原封不动
 *    回传当 `expectedContentHash`，宿主拿它和"文件当前内容的 SHA256"比 ——
 *    形状不对（比如早先的 `"8-1789742212"`）会让**每次保存都判定冲突**，
 *    表现为"点了保存没反应/报冲突"，而且看日志只会看到一句 conflict。
 */
export interface ExternalSqlFileVersion {
  sizeBytes: number;
  modifiedNs: string;
  contentHash: string;
}

/** `writeExternalSqlFile` 的第三个参数（前端传的是**对象**，不是两个位置参数）。 */
interface ExternalSqlWriteOptions {
  expectedContentHash?: string;
  expectedMissing?: boolean;
}

/**
 * inspect / write 的返回形状。
 *
 * 只在自检里用来**接住**返回值 —— 实现侧返回 `ESObject`（对象字面量形态随结果分支不同），
 * 而 ArkTS 既不允许 `as ESObject`（arkts-no-any-unknown）也不允许裸对象字面量进数组
 * （arkts-no-noninferrable-arr-literals），所以自检这边必须声明出具体接口。
 */
interface ExternalSqlInspectResult {
  kind: string;
  sizeBytes: number;
  modifiedNs: string;
}

interface ExternalSqlWriteResult {
  kind: string;
  version: ExternalSqlFileVersion;
  currentVersion: ExternalSqlFileVersion;
}

/** 扫描算法自检的结果。⚠️ 必须是对象，不能是 JSON 字符串（双重编码会让验收脚本静默拿不到字段）。 */
interface FixtureResult {
  root: string;
  top: Array<string>;
  flat: Array<string>;
  subChildren: Array<string>;
  checks: Array<string>;
  failed: number;
}

/** 选目录的结果。 */
interface PickResult {
  uri: string;
  raw: string;
  readable: string;
}

interface StagedPath {
  path: string;
  source: string;
}

const MAX_SCAN_DEPTH: number = 10;
const DEFAULT_FILE_FILTER: string = '*.sql';
const PRUNED_DIRS: Array<string> = [
  '.git', 'node_modules', 'target', '.venv', 'venv', '__pycache__',
  '.idea', '.vscode', 'dist', 'build', '.next', '.nuxt', '.gradle', '.m2', '.cache',
];

// ---------------------------------------------------------------------------
// SHA-256（同步）
//
// 为什么自己写：`@kit.CryptoArchitectureKit` 的 `createMd().update()/digest()`
// 是 **Promise**，而这座桥的地基是「同步直返」（asyncMethodList 不给 Promise 已实测证伪）。
// 让读文件这种高频能力为了算个哈希去绕异步回填，不划算。
//
// 契约对齐 Rust 侧 `format!("{:x}", Sha256::digest(bytes))` —— 小写十六进制，
// 哈希对象是**文件原始字节**（不是解码后的文本）：GBK 文件在这一点上两者不同，
// 上游 hash 的是字节，我们也一样。
// 正确性由 `spike/bridge/verify-sha256.mjs` 钉住（对随机输入与 Node crypto 逐一比对）。
// ---------------------------------------------------------------------------

const HEX_CHARS: string = '0123456789abcdef';

const SHA256_K: Int32Array = new Int32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);

/** SHA-256，返回 64 位小写十六进制。 */
function sha256Hex(bytes: Uint8Array): string {
  const len: number = bytes.length;
  // 补位：1 字节 0x80 + 填 0 到 (56 mod 64) + 8 字节大端长度（位）
  const blocks: number = Math.floor((len + 9 + 63) / 64);
  const total: number = blocks * 64;
  const buf: Uint8Array = new Uint8Array(total);
  for (let i: number = 0; i < len; i++) {
    buf[i] = bytes[i];
  }
  buf[len] = 0x80;
  // 长度按 64 位大端写：高 32 位 = len / 2^29（len 位数的 1/2^32），低 32 位取模
  const hi: number = Math.floor(len / 536870912);
  const lo: number = (len * 8) >>> 0;
  const tail: number = total - 8;
  buf[tail] = (hi >>> 24) & 0xff;
  buf[tail + 1] = (hi >>> 16) & 0xff;
  buf[tail + 2] = (hi >>> 8) & 0xff;
  buf[tail + 3] = hi & 0xff;
  buf[tail + 4] = (lo >>> 24) & 0xff;
  buf[tail + 5] = (lo >>> 16) & 0xff;
  buf[tail + 6] = (lo >>> 8) & 0xff;
  buf[tail + 7] = lo & 0xff;

  let h0: number = 0x6a09e667;
  let h1: number = 0xbb67ae85;
  let h2: number = 0x3c6ef372;
  let h3: number = 0xa54ff53a;
  let h4: number = 0x510e527f;
  let h5: number = 0x9b05688c;
  let h6: number = 0x1f83d9ab;
  let h7: number = 0x5be0cd19;
  const w: Int32Array = new Int32Array(64);

  for (let b: number = 0; b < blocks; b++) {
    const base: number = b * 64;
    for (let i: number = 0; i < 16; i++) {
      const j: number = base + i * 4;
      w[i] = ((buf[j] << 24) | (buf[j + 1] << 16) | (buf[j + 2] << 8) | buf[j + 3]);
    }
    for (let i: number = 16; i < 64; i++) {
      const x: number = w[i - 15];
      const y: number = w[i - 2];
      const s0: number = (((x >>> 7) | (x << 25)) ^ ((x >>> 18) | (x << 14)) ^ (x >>> 3));
      const s1: number = (((y >>> 17) | (y << 15)) ^ ((y >>> 19) | (y << 13)) ^ (y >>> 10));
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) | 0;
    }
    let a: number = h0;
    let b1: number = h1;
    let c: number = h2;
    let d: number = h3;
    let e: number = h4;
    let f: number = h5;
    let g: number = h6;
    let hh: number = h7;
    for (let i: number = 0; i < 64; i++) {
      const t1: number = (hh
        + ((((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7))))
        + ((e & f) ^ ((~e) & g))
        + SHA256_K[i] + w[i]) | 0;
      const t2: number = (((((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10))))
        + ((a & b1) ^ (a & c) ^ (b1 & c))) | 0;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) | 0;
      d = c;
      c = b1;
      b1 = a;
      a = (t1 + t2) | 0;
    }
    h0 = (h0 + a) | 0;
    h1 = (h1 + b1) | 0;
    h2 = (h2 + c) | 0;
    h3 = (h3 + d) | 0;
    h4 = (h4 + e) | 0;
    h5 = (h5 + f) | 0;
    h6 = (h6 + g) | 0;
    h7 = (h7 + hh) | 0;
  }

  const words: Array<number> = [h0, h1, h2, h3, h4, h5, h6, h7];
  const out: Array<string> = [];
  for (let i: number = 0; i < 8; i++) {
    const v: number = words[i];
    for (let shift: number = 24; shift >= 0; shift -= 8) {
      const byte: number = (v >>> shift) & 0xff;
      out.push(HEX_CHARS.charAt((byte >>> 4) & 0x0f));
      out.push(HEX_CHARS.charAt(byte & 0x0f));
    }
  }
  return out.join('');
}

/** 正则元字符转义（对齐 Rust 侧的 regex::escape 用法）。 */
function escapeRegex(ch: string): string {
  const meta = '.^$*+?()[]{}|\\';
  return meta.includes(ch) ? `\\${ch}` : ch;
}

/** glob → 正则，对齐 Rust 的 glob_to_regex（`(?i)^…$`）。 */
function globToRegex(glob: string): string {
  let pattern = '^';
  for (let i = 0; i < glob.length; i++) {
    const ch = glob[i];
    if (ch === '*') {
      pattern += '.*';
    } else if (ch === '?') {
      pattern += '.';
    } else {
      pattern += escapeRegex(ch);
    }
  }
  return `${pattern}$`;
}

/** 对齐 Rust 的 is_glob_filter。 */
function isGlobFilter(filter: string): boolean {
  if (!filter.includes('*') && !filter.includes('?')) {
    return false;
  }
  const banned = '\\()[]{}^$|+';
  for (let i = 0; i < filter.length; i++) {
    const ch = filter[i];
    if (banned.includes(ch)) {
      return false;
    }
    // 紧跟在 '.' 之后的是正则量词（.* / .?），不是 glob 通配
    if ((ch === '*' || ch === '?') && i > 0 && filter[i - 1] === '.') {
      return false;
    }
  }
  return true;
}

/** 编译过滤器：空 → 默认 glob；像 glob → 转 glob；否则当正则。 */
function compileFileFilter(raw: string | null): RegExp {
  let filter = raw === null ? '' : raw.trim();
  if (filter.length === 0) {
    return new RegExp(globToRegex(DEFAULT_FILE_FILTER), 'i');
  }
  // 🔴 上游（Rust 侧）传的过滤串是 **PCRE 风格**：`(?i)\.(sql|ddl)$`。
  //    JS 的 RegExp 不认内联标志 `(?i)`，直接 new 会抛
  //    `SyntaxError: Invalid regular expression: Invalid group`
  //    —— 前端把它显示成「加载 SQL 文件失败: Syntax Error」（2026-10-31 实测）。
  //    所以先把前导的 (?flags) 提炼成 RegExp 的 flags，再编译剩下的部分。
  let flags = 'i';
  const inline = /^\(\?([a-z]+)\)/.exec(filter);
  if (inline !== null) {
    const letters = inline[1];
    flags = '';
    if (letters.indexOf('i') >= 0) {
      flags += 'i';
    }
    if (letters.indexOf('m') >= 0) {
      flags += 'm';
    }
    if (letters.indexOf('s') >= 0) {
      flags += 's';
    }
    filter = filter.slice(inline[0].length);
  }
  if (isGlobFilter(filter)) {
    return new RegExp(globToRegex(filter), flags.length > 0 ? flags : 'i');
  }
  try {
    return new RegExp(filter, flags);
  } catch (error) {
    // 编译不了就退回默认过滤（.sql/.ddl），不要让整个列目录失败。
    return new RegExp(globToRegex(DEFAULT_FILE_FILTER), 'i');
  }
}

function isPrunedDir(name: string): boolean {
  const lower = name.toLowerCase();
  return PRUNED_DIRS.some((d: string) => d === lower);
}

/** 把目录 + 名字拼回路径，URI 与普通路径都按同一种方式处理。 */
function joinPath(dir: string, name: string): string {
  return dir.endsWith('/') ? `${dir}${name}` : `${dir}/${name}`;
}

// ---------------------------------------------------------------------------
// picker 授权持久化
// ---------------------------------------------------------------------------

/**
 * 「真实路径 → picker URI」的存档文件名（落在 dataDir 下）。
 *
 * 🔴 为什么必须落盘：picker 的授权是**进程级**的。选目录那一刻 `fs` 能读它，
 * 重启后同一个路径一律 `Operation not permitted`（实测
 * `/storage/Users/currentUser/测试/dbx你好`）。而系统只认 **URI** 的持久授权，
 * 前端存的却是真实路径（我们有意回真实路径给它显示），所以两边都要记住：
 * 路径用于显示与后续调用，URI 用于把授权恢复到系统里。
 */
const URI_GRANTS_FILE = 'uri-grants.json';

/** 授权存档的单条记录（ArkTS 不允许对象字面量当类型，所以用 class）。 */
class UriGrant {
  path: string = '';
  uri: string = '';
}

/** 注入页面的系统避让区（单位 vp，前端直接当 CSS px 用）。 */
class SafeAreaInsets {
  top: number = 0;
  bottom: number = 0;
  left: number = 0;
  right: number = 0;
}

// ---------------------------------------------------------------------------
// 桥本体
// ---------------------------------------------------------------------------

export class HostBridge {
  private dataDir: string = '';
  private controller: webview.WebviewController | undefined = undefined;
  private context: common.Context | undefined = undefined;
  /** 三键区变化只在窗口事件上订阅一次（见 watchDecor）。 */
  private decorWatched: boolean = false;
  /** 窗口状态（最大化/还原）变化也只订阅一次。 */
  private statusWatched: boolean = false;
  /** 上一次同步给系统三键的深浅色（幂等去重，见 windowDecorDark）。 */
  private lastDecorDark: boolean | undefined = undefined;
  /** 页面实际主题回调（供 Index.ets 在启动遮罩阶段同步页面强制深浅色）。 */
  private onThemeChange: ((isDark: boolean) => void) | undefined = undefined;
  /** 系统当前是否深色（由 environment 订阅维护，见 systemColorMode）。 */
  private systemDark: boolean = false;
  /** 系统深浅色只订阅一次。 */
  private envWatched: boolean = false;
  /** 主窗口（首次异步取到后缓存：同步方法 windowStatus 依赖它）。 */
  private cachedWin: window.Window | undefined = undefined;
  /**
   * 应用缩放的窗口基准（vp）。见 `syncWindowToZoom`：
   * 页面按 pageZoom 放大后 CSS 视口变小，固定大小的窗口装不下就会裁切/滚动，
   * 所以缩放时把窗口按同一比例放大（并以当前实际尺寸反推基准，
   * 用户手动拉过窗口也不会错位）。
   */
  private zoomBaseW: number = 0;
  private zoomBaseH: number = 0;
  private zoomApplied: number = 1;
  /** 选目录返回的是 URI；后续按同一个字符串调用时要能解析回可读的路径。 */
  private uriToPath: Map<string, string> = new Map<string, string>();
  /** 真实路径 → picker URI（pickDirectory 时写入并落盘，冷启动时读回来激活授权）。 */
  private pathToUri: Map<string, string> = new Map<string, string>();
  /** 持久授权的激活只做一次（启动早期，见 warmUp）。 */
  private grantsActivated: boolean = false;
  /**
   * 页面的 origin（`http://127.0.0.1:<port>`）。
   *
   * 为什么宿主需要它：前端给的后端路径是**相对**的（`d()` 的返回），浏览器 `fetch`
   * 会自动按 origin 解析，但宿主的 http 客户端不会 —— 必须自己拼。
   * 来源：注入脚本跑自检时带过来的 `location.origin`（那时端口已确定）。
   */
  private pageBase: string = '';

  setDataDir(dir: string): void {
    this.dataDir = dir;
  }

  setController(controller: webview.WebviewController): void {
    this.controller = controller;
  }

  setContext(context: common.Context): void {
    this.context = context;
  }

  /** 供 Index.ets 取注入脚本用（caps / shapes 只在这一处拼装）。 */
  capsJson(): string {
    return JSON.stringify(BRIDGE_CAPS);
  }

  shapesJson(): string {
    return JSON.stringify(BRIDGE_METHODS);
  }

  /**
   * 挂到 `javaScriptProxy` 上的方法名列表 —— 由能力表派生，不手写第二份。
   * 方法名 = 能力名去掉「域:」前缀，注入脚本按同一规则反推，两边对不上会在 R3 自检里红。
   */
  methodList(): Array<string> {
    // ⚠️ 两类名字，别混：
    //   ① 派生名 —— 由能力名去「域:」前缀得到（`export:download` → `download`）。
    //      前端经 `$()` 分派走 `call(cap)`，名字是**运行时算出来的**，单边改能力表即可。
    //   ② 固定名 —— 前端产物里**硬编码**的方法名（如 `exportDownload`），
    //      不参与派生。改能力表不会同步它，漏了就是**静默回退到 <a> click**（v23 踩过：
    //      `'export:download'` 派生成 `download`，产物却查 `_n.exportDownload` → undefined
    //      → 导出文件永远留在 tmp）。所以这里必须显式列出，并由 repack 的断言钉死。
    const out: Array<string> = ['log', 'netProbe', 'echoPush', 'exportDownload', 'exportBlob',
      'prefsLoad', 'prefsSave', 'prefsRemove',
      'windowDecor', 'windowMove', 'windowToggleMaximize',
      'windowStatus', 'windowMinimize', 'windowClose', 'windowDecorDark', 'systemColorMode',
      'openExternal'];
    const caps = Object.keys(BRIDGE_METHODS);
    for (let i = 0; i < caps.length; i++) {
      out.push(caps[i].substring(caps[i].indexOf(':') + 1));
    }
    return out;
  }

  /** 同步日志方法（也挂在代理上，方便页面直接报错）。 */
  log(message: string): void {
    traceBridge(this.dataDir, `[js] ${message}`);
  }

  // -------------------------------------------------------------------------
  // 桥的形状（v23：按 demo 项目的方式重做）
  //
  // 每个能力 = **一个具名方法**，直接挂在 `javaScriptProxy` 的 `methodList` 上，
  // JS 侧同步调用、同步拿到结果 —— 没有 `cap` 字符串分派、没有 id / pending /
  // 超时 / runJavaScript 回填那一整套 machinery（那是 v22 的形状）。
  //
  // 三条规则：
  //   1. **能同步算出来的，一律同步返回字符串**（fs 操作全是同步 API）。
  //      实测（R4）：4 MB 字符串 97ms 回到 JS，读 SQL 文件量级完全够。
  //   2. **算不出来的**（系统选择器打开到用户选完为止）才走异步，
  //      形状是**调用即忘**：方法返回 void，结果由宿主 `runJavaScript` 推回页面。
  //      全桥两个：`pickDirectory`、`saveExternalSqlFile`。
  //   3. **不需要结果的副作用**（拉文件存盘、打开文件管理器）也是 void，
  //      出错只落日志，不打断页面。
  //
  // 为什么参数是一个 `argsJson` 字符串而不是展开成具名形参：
  //   `javaScriptProxy` 的 `methodList` 只认固定签名，rest 参数（pathJoin 有
  //   2~N 段）不可靠；而"位置参数数组"本来就是上游 `$()` 分派点交给宿主的形态
  //   （`listSqlFilesInFolder(path, filter)` → `["路径","*.sql"]`），
  //   打包成 JSON 最省事，也和前端补丁的写法一致 —— **改桥不用动前端**。
  //
  // 返回值统一是**信封** `{ok:true,data}` / `{ok:false,error}`：
  //   v22 靠"返回值是不是合法 JSON 对象"猜测要不要 parse，于是
  //   `readExternalSqlFile` 读到一个内容恰好是 `42` 的文件时会被变成数字。
  //   信封化把这个歧义彻底消掉（注入脚本的 `call()` 负责拆信封）。
  // -------------------------------------------------------------------------

  /** 成功信封。data 可以是对象、数组、字符串或 null。 */
  private ok(data: ESObject): string {
    return JSON.stringify({ ok: true, data: data });
  }

  /**
   * 失败信封。
   *
   * 每个能力自己 try/catch 到这里 —— 不把异常抛过 JNI 边界：
   * 宿主同步方法抛异常时 ArkWeb 给 JS 的是什么（undefined？还是直接崩？）
   * 没验过也不该赌，信封里带 `ok:false` 是确定的。
   */
  private fail(error: ESObject): string {
    return JSON.stringify({ ok: false, error: String(error) });
  }

  /** 把一段能力体包成信封：正常走 ok，抛错走 fail。 */
  private guard(label: string, body: () => ESObject): string {
    try {
      return this.ok(body());
    } catch (error) {
      traceBridge(this.dataDir, `[host] 能力 ${label} 失败：${String(error)}`);
      return this.fail(error);
    }
  }

  // -------------------------------------------------------------------------
  // 具名同步方法（JS 代理入口）
  //
  // 方法名 = 能力名去掉「域:」前缀 —— 注入脚本据此从 cap 直接推出方法名，
  // **不需要映射表**，所以「加一个能力」= 能力表加一行 + 这里加一个方法，
  // 前端产物与注入脚本都不用动。
  // -------------------------------------------------------------------------

  /** `bridge:selftest` —— JS 侧 `window.__dbxHost.selftest(argsJson)`。 */
  selftest(argsJson: string): string {
    return this.guard('bridge:selftest', (): ESObject => this.selfTestImpl(argsJson));
  }

  /** `api:listSqlFilesInFolder` —— JS 侧 `window.__dbxHost.listSqlFilesInFolder(argsJson)`。 */
  listSqlFilesInFolder(argsJson: string): string {
    return this.guard('api:listSqlFilesInFolder', (): ESObject => this.listSqlFilesInFolderImpl(argsJson));
  }

  /** `api:searchSqlFileContents` —— 按文件内容搜索（roots, query, fileFilter）。 */
  searchSqlFileContents(argsJson: string): string {
    return this.guard('api:searchSqlFileContents', (): ESObject => this.searchSqlFileContentsImpl(argsJson));
  }

  /** `api:syncSavedSqlDirectory` —— 把 SQL 库条目按目录结构写到目标路径。 */
  syncSavedSqlDirectory(argsJson: string): string {
    return this.guard('api:syncSavedSqlDirectory', (): ESObject => this.syncSavedSqlDirectoryImpl(argsJson));
  }

  /** `api:readExternalSqlFileSnapshot` —— JS 侧 `window.__dbxHost.readExternalSqlFileSnapshot(argsJson)`。 */
  readExternalSqlFileSnapshot(argsJson: string): string {
    return this.guard('api:readExternalSqlFileSnapshot', (): ESObject => this.readExternalSqlFileSnapshotImpl(argsJson));
  }

  /** `api:readExternalSqlFile` —— JS 侧 `window.__dbxHost.readExternalSqlFile(argsJson)`。 */
  readExternalSqlFile(argsJson: string): string {
    return this.guard('api:readExternalSqlFile', (): ESObject => this.readExternalSqlFileImpl(argsJson));
  }

  /** `api:inspectExternalSqlFile` —— JS 侧 `window.__dbxHost.inspectExternalSqlFile(argsJson)`。 */
  inspectExternalSqlFile(argsJson: string): string {
    return this.guard('api:inspectExternalSqlFile', (): ESObject => this.inspectExternalSqlFileImpl(argsJson));
  }

  /** `api:writeExternalSqlFile` —— JS 侧 `window.__dbxHost.writeExternalSqlFile(argsJson)`。 */
  writeExternalSqlFile(argsJson: string): string {
    return this.guard('api:writeExternalSqlFile', (): ESObject => this.writeExternalSqlFileImpl(argsJson));
  }

  /**
   * `api:saveExternalSqlFile`（另存为）—— 全桥**第二个**异步能力。
   *
   * 形状同 `pickDirectory`：调用即忘，结果由 `push()` 走 runJavaScript 回填。
   * 返回的 `path` **优先给真实路径**（不给 URI）：前端会把它显示出来，
   * 也会拿它作为下一次保存的目标 —— URI 形态两次读写不一定对得上。
   */
  saveExternalSqlFile(argsJson: string): void {
    traceBridge(this.dataDir, '[host] 另存为：已收到调用');
    this.runSaveExternalSqlFile(argsJson).then((data: ESObject): void => {
      this.push('api:saveExternalSqlFile', this.ok(data));
    }).catch((error: Error): void => {
      traceBridge(this.dataDir, `[host] 另存为失败：${error.message}`);
      this.push('api:saveExternalSqlFile', this.fail(error));
    });
  }

  /** `api:createSqlFileInFolder` —— JS 侧 `window.__dbxHost.createSqlFileInFolder(argsJson)`。 */
  createSqlFileInFolder(argsJson: string): string {
    return this.guard('api:createSqlFileInFolder', (): ESObject => this.createSqlFileInFolderImpl(argsJson));
  }

  /** `api:createSqlFolderInFolder` —— 树里「新建文件夹」。 */
  createSqlFolderInFolder(argsJson: string): string {
    return this.guard('api:createSqlFolderInFolder', (): ESObject => this.createSqlFolderInFolderImpl(argsJson));
  }

  /** `api:renameSqlFolderInFolder` —— 重命名文件夹。 */
  renameSqlFolderInFolder(argsJson: string): string {
    return this.guard('api:renameSqlFolderInFolder', (): ESObject => this.renameSqlFolderInFolderImpl(argsJson));
  }

  /** `api:deleteSqlFolderInFolder` —— 删除文件夹（非空会失败，故意不递归）。 */
  deleteSqlFolderInFolder(argsJson: string): string {
    return this.guard('api:deleteSqlFolderInFolder', (): ESObject => this.deleteSqlFolderInFolderImpl(argsJson));
  }

  /** `api:renameSqlFileInFolder` —— JS 侧 `window.__dbxHost.renameSqlFileInFolder(argsJson)`。 */
  renameSqlFileInFolder(argsJson: string): string {
    return this.guard('api:renameSqlFileInFolder', (): ESObject => this.renameSqlFileInFolderImpl(argsJson));
  }

  /** `api:deleteSqlFileInFolder` —— JS 侧 `window.__dbxHost.deleteSqlFileInFolder(argsJson)`。 */
  deleteSqlFileInFolder(argsJson: string): string {
    return this.guard('api:deleteSqlFileInFolder', (): ESObject => this.deleteSqlFileInFolderImpl(argsJson));
  }

  /** `api:setWebviewZoom` —— JS 侧 `window.__dbxHost.setWebviewZoom(argsJson)`。
   *  设置 → 外观 → 界面缩放 的落点：前端 `getCurrentWebview().setZoom(scale)` 走
   *  Tauri invoke 到 `plugin:webview|set_webview_zoom`，再转到这里。
   *
   *  🔴 2026-12-13 修复回归：2026-11-11 为了禁 Ctrl+滚轮误触，把 Web 组件设成
   *  `zoomAccess(false)`，连带把 `zoom()` 也禁了（官方：zoomAccess 为 false 时
   *  zoom 类接口抛 17100004）。当时把这里改成「只记账」，注释假设「前端产物的
   *  setZoom 会改 documentElement.fontSize」—— **该假设是错的**：产物里 Tauri 的
   *  `setZoom` 只是 `invoke("plugin:webview|set_webview_zoom")`，不碰 fontSize；
   *  App chunk 里 `uiScale` 的 12 处使用全是红绿灯位置/侧栏缩进/存设置/toast，
   *  没有一处改 CSS。于是设置里的缩放从那天起**视觉上毫无变化**。
   *
   *  现在的分工（韩老师 2026-12-13 定）：**Ctrl+滚轮是防鼠标误触，设置里的缩放是
   *  应用级 uiScale，两者机制不同、本就该分开**。所以 Web 组件改回 `zoomAccess(true)`
   *  + 保留 `zoomControlAccess(false)`，这里把 `zoom()` 真正调起来。
   *
   *  ⚠️ 暂不调 `syncWindowToZoom()`：它用固定基准（screenW*0.68）算目标尺寸，会
   *  **覆盖用户自己拉过的窗口大小**。先只做界面缩放观察效果，需要窗口跟随再加。
   *  ⚠️ 也不碰 `documentElement.style.zoom`：CSS zoom 会把 fixed 定位与布局基准
   *  一起缩放，界面整体溢出错位（2026-11-11 实测）。 */
  setWebviewZoom(argsJson: string): string {
    return this.guard('api:setWebviewZoom', (): ESObject => this.setWebviewZoomImpl(argsJson));
  }

  private setWebviewZoomImpl(argsJson: string): ESObject {
    let factor = 1;
    try {
      const args = JSON.parse(argsJson) as Record<string, Object>;
      factor = Number(args.factor ?? 1);
    } catch (err) {
      this.toastZoom('缩放参数错误');
      throw new Error('invalid zoom args');
    }
    if (!Number.isFinite(factor) || factor <= 0 || factor > 100) {
      this.toastZoom(`缩放倍率非法：${factor}`);
      throw new Error('invalid zoom factor: ' + factor);
    }
    if (this.controller === undefined) {
      this.toastZoom('缩放失败：Web 未就绪');
      throw new Error('webview controller not ready');
    }
    // 🔴 2026-12-13 实测：`controller.zoom()` 在本环境**完全不生效**（不是异步）。
    //    探针三个时间点（t=0 / 300ms / 1000ms）显示页面侧判据一个都没变：
    //      factor=1    dpr=1.8999 innerW=1284 innerH=839 vvScale=1 docFontSize=16px
    //      factor=0.75 dpr=1.8999 innerW=1284 innerH=839 vvScale=1 docFontSize=16px
    //    SDK 注释只要求 `zoomAccess(true)`（已满足）、`@since 9` 非废弃版、调用不抛
    //    17100004 —— 条件都满足但视觉无变化。`zoomControlAccess` 也不是原因
    //    （改成 true 后同样无效）。
    //
    //    所以真正生效的缩放改由**改根 fontSize** 完成：Tailwind 默认用 rem 单位
    //    （`h-10` = 2.5rem、`text-sm` = 0.875rem），根字号从 16px 改成 16*factor
    //    就能让所有 rem 尺寸等比缩放 + 布局重排 —— 这才是「应用缩放」。
    //    🔴 不能用 `documentElement.style.zoom`（CSS zoom）：它会把 fixed 定位与
    //    布局基准一起缩放，界面整体溢出错位（2026-11-11 实测）。
    try {
      this.controller.runJavaScript(
        `document.documentElement.style.fontSize = (16 * ${factor}) + 'px';`
      );
    } catch (err) {
      this.toastZoom(`缩放失败：${String(err)}`);
      traceBridge(this.dataDir, `[host] 改根字号失败：${String(err)}`);
      throw new Error('fontSize scale failed');
    }
    // 保留 zoom() 调用（无害，且个别 WebView 版本可能支持）；失败不影响主路径。
    try {
      this.controller.zoom(factor);
    } catch (err) {
      const e = err as BusinessError;
      traceBridge(this.dataDir, `[host] zoom(${factor}) 未生效（已由根字号接管）：${e.code} ${e.message}`);
    }
    this.zoomApplied = factor;
    traceBridge(this.dataDir, `[host] 应用缩放 ${Math.round(factor * 100)}%（根字号 ${Math.round(16 * factor)}px）`);
    // 探针：验证根字号真的变了（docFontSize 是这轮的关键判据）。
    try {
      this.controller.runJavaScript(
        `console.info('[zoom-probe] factor=${factor} docFontSize=' + getComputedStyle(document.documentElement).fontSize` +
        ` + ' innerW=' + window.innerWidth + ' innerH=' + window.innerHeight);`
      );
    } catch (err) {
      traceBridge(this.dataDir, `[host] zoom 探针执行失败：${String(err)}`);
    }
    return null;
  }

  /**
   * 让窗口尺寸跟随应用缩放。
   *
   * 为什么需要：ArkWeb 的 `controller.zoom()` 是 pageZoom（和浏览器 Ctrl+/- 一样）——
   * 放大后 CSS 视口变小、布局按新宽度重排，窗口本身不动。窗口尺寸固定时就会裁切、
   * 需要滚动才能看到边缘。把窗口按同一比例放大，才谈得上「应用缩放」。
   *
   * 基准用「当前实际尺寸 / 上次缩放比例」反推，所以用户手动拉过窗口也不会算错。
   * 上限取屏幕的 96% / 92%，放不下时宁可留滚动条，也不要窗口超出屏幕。
   */
  private syncWindowToZoom(factor: number): void {
    this.mainWindow().then((win: window.Window): void => {
      try {
        const d: display.Display = display.getDefaultDisplaySync();
        const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
        const screenW: number = d.width / density;
        const screenH: number = d.height / density;
        // 🔴 基准**无状态**：直接取屏幕的固定比例，不从「当前窗口尺寸」反推。
        //    反推法有个致命问题：窗口一旦被放大过，记录下来的"基准"就是放大后的尺寸，
        //    再乘比例会继续变大，每重启/每调一次都长一截。
        //    固定基准 = 可预测 + 不会累积。
        const baseW: number = screenW * 0.68;
        const baseH: number = screenH * 0.62;
        const maxW: number = screenW * 0.96;
        const maxH: number = screenH * 0.92;
        const targetW: number = Math.round(Math.min(baseW * factor, maxW));
        const targetH: number = Math.round(Math.min(baseH * factor, maxH));
        if (targetW < 320 || targetH < 240) {
          return;
        }
        win.resize(targetW, targetH).then((): void => {
          this.zoomApplied = factor;
          traceBridge(this.dataDir, `[host] 窗口随缩放 ${targetW}x${targetH} (factor=${factor})`);
          this.toastZoom(`缩放 ${Math.round(factor * 100)}% → 窗口 ${targetW}x${targetH}`);
        }).catch((err: BusinessError): void => {
          traceBridge(this.dataDir, `[host] 窗口 resize 失败：${String(err)}`);
          this.toastZoom(`缩放 ${Math.round(factor * 100)}%，窗口调整失败 ${err?.code ?? ''}`);
        });
      } catch (err) {
        traceBridge(this.dataDir, `[host] 窗口 resize 异常：${String(err)}`);
      }
    }).catch((): void => {});
  }

  /** 100% 缩放下的窗口基准尺寸（vp），落盘一次后不再改。 */
  private zoomBasePath(): string {
    return `${this.dataDir}/zoom-base.txt`;
  }

  private loadZoomBaseW(): number {
    return this.readZoomBase(0);
  }

  private loadZoomBaseH(): number {
    return this.readZoomBase(1);
  }

  private readZoomBase(index: number): number {
    try {
      const p: string = this.zoomBasePath();
      if (!fs.accessSync(p)) {
        return 0;
      }
      const text: string = fs.readTextSync(p);
      const parts: string[] = text.trim().split('x');
      const v: number = Number(parts[index]);
      return Number.isFinite(v) && v > 0 ? v : 0;
    } catch (err) {
      return 0;
    }
  }

  private saveZoomBase(w: number, h: number): void {
    try {
      const p: string = this.zoomBasePath();
      const fd = fs.openSync(p, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(fd.fd, `${Math.round(w)}x${Math.round(h)}`);
      } finally {
        fs.closeSync(fd);
      }
      traceBridge(this.dataDir, `[host] 记录缩放基准 ${Math.round(w)}x${Math.round(h)}`);
    } catch (err) {
      traceBridge(this.dataDir, `[host] 写缩放基准失败：${String(err)}`);
    }
  }

  /** 临时诊断：把缩放结果直接弹出来，避免只能靠日志（应用私有目录读不到）。 */
  private toastZoom(message: string): void {
    try {
      promptAction.showToast({ message: message, duration: 2000 });
    } catch (err) {
      traceBridge(this.dataDir, `[host] toast 失败：${String(err)} / ${message}`);
    }
    traceBridge(this.dataDir, `[host] zoom: ${message}`);
  }

  /** `api:stageSqlFileForExecution` —— JS 侧 `window.__dbxHost.stageSqlFileForExecution(argsJson)`。 */
  stageSqlFileForExecution(argsJson: string): string {
    return this.guard('api:stageSqlFileForExecution', (): ESObject => this.stageSqlFileForExecutionImpl(argsJson));
  }

  /** `path:join` —— JS 侧 `window.__dbxHost.join(argsJson)`。 */
  join(argsJson: string): string {
    return this.guard('path:join', (): ESObject => this.joinPathsImpl(argsJson));
  }

  /** `fs:mkdir` —— JS 侧 `window.__dbxHost.mkdir(argsJson)`。 */
  mkdir(argsJson: string): string {
    return this.guard('fs:mkdir', (): ESObject => this.makeDirectoryImpl(argsJson));
  }

  /** `fs:writeTextFile` —— JS 侧 `window.__dbxHost.writeTextFile(argsJson)`。 */
  writeTextFile(argsJson: string): string {
    return this.guard('fs:writeTextFile', (): ESObject => this.writeTextFileImpl(argsJson));
  }

  // ── plugin-fs 补齐：每个能力一个具名方法（名字 = 能力名去前缀）──
  pathExists(argsJson: string): string {
    return this.guard('fs:pathExists', (): ESObject => this.pathExistsImpl(argsJson));
  }
  readDir(argsJson: string): string {
    return this.guard('fs:readDir', (): ESObject => this.readDirImpl(argsJson));
  }
  remove(argsJson: string): string {
    return this.guard('fs:remove', (): ESObject => this.removeImpl(argsJson));
  }
  rename(argsJson: string): string {
    return this.guard('fs:rename', (): ESObject => this.renameImpl(argsJson));
  }
  copyFile(argsJson: string): string {
    return this.guard('fs:copyFile', (): ESObject => this.copyFileImpl(argsJson));
  }
  size(argsJson: string): string {
    return this.guard('fs:size', (): ESObject => this.sizeImpl(argsJson));
  }
  stat(argsJson: string): string {
    return this.guard('fs:stat', (): ESObject => this.statImpl(argsJson));
  }
  create(argsJson: string): string {
    return this.guard('fs:create', (): ESObject => this.createImpl(argsJson));
  }
  open(argsJson: string): string {
    return this.guard('fs:open', (): ESObject => this.openImpl(argsJson));
  }
  write(argsJson: string): string {
    return this.guard('fs:write', (): ESObject => this.writeImpl(argsJson));
  }
  seek(argsJson: string): string {
    return this.guard('fs:seek', (): ESObject => this.seekImpl(argsJson));
  }
  fstat(argsJson: string): string {
    return this.guard('fs:fstat', (): ESObject => this.fstatImpl(argsJson));
  }
  truncate(argsJson: string): string {
    return this.guard('fs:truncate', (): ESObject => this.truncateImpl(argsJson));
  }
  ftruncate(argsJson: string): string {
    return this.guard('fs:ftruncate', (): ESObject => this.ftruncateImpl(argsJson));
  }

  // -------------------------------------------------------------------------
  // 能力实现
  // -------------------------------------------------------------------------

  /**
   * 自检：不依赖任何 UI 交互，验证「通道 + fs + **扫描算法**」真的能用。
   *
   * 算法部分刻意造一个 fixture 目录，把 Rust 桌面实现的几条语义逐条验掉：
   *   · 过滤 `*.sql`（`b.txt` 必须不在）
   *   · 剪枝目录（`node_modules` / `.git` 必须不进树）
   *   · 只保留 children 非空的目录（空的 `empty/` 必须不进树）
   *   · 目录先于文件、同类按小写名排序
   * 这样"只有点系统选择器"那一步才需要人工验收 —— 其余都能自动判。
   */
  private selfTestImpl(argsJson: string): ESObject {
    // ⚠️ 两种形态都要接受：桥的约定是「位置参数数组」（注入脚本传对象时，
    //    `call()` 入口会归一化成 `[obj]`），而自检是内部能力、不对外，
    //    兼容比严格更重要 —— 否则 `args.base` 会静默读到 undefined（踩过）。
    const parsed = JSON.parse(argsJson) as Object;
    const asList = parsed as Array<Object>;
    const args: SelfTestArgs = Array.isArray(parsed)
      ? (asList[0] as SelfTestArgs)
      : (parsed as SelfTestArgs);
    // 🔴 必须在这里**记下来**：页面 origin 是注入脚本带过来的（`location.origin`），
    //    而导出落盘要把前端给的**相对路径**补成绝对 URL（前端的 `d()` 返回相对路径 ——
    //    它靠 `fetch` 按页面 origin 解析，宿主 http 客户端没有这个上下文）。
    //    上一版漏了这句，于是 `absoluteUrl()` 抛"宿主尚未拿到页面 origin"。
    if (args.base !== undefined && args.base.length > 0) {
      this.pageBase = args.base;
    }
    let sandboxSample: Array<string> = [];
    let sandboxError = '';
    try {
      sandboxSample = fs.listFileSync(this.dataDir).slice(0, 8);
    } catch (error) {
      sandboxError = String(error);
    }
    const fixture = this.fixtureTest();
    const manage = this.manageTest();
    return {
      from: args.from,
      host: 'dbx-ohos',
      version: BRIDGE_VERSION,
      caps: BRIDGE_CAPS,
      dataDir: this.dataDir,
      sandboxSample: sandboxSample,
      sandboxError: sandboxError,
      hasController: this.controller !== undefined,
      hasContext: this.context !== undefined,
      fixture: fixture,
      manage: manage,
    };
  }

  /**
   * 网络通路自检 —— **调用即忘**（void），结果只落日志。
   *
   * 为什么从 `selftest` 里拆出来：自检本身要能被 JS **同步**拿到结果，
   * 而 HTTP 拉取是异步的，塞进自检就会把整条链拖成异步
   * （v22 正是这么被迫给所有能力都上 id/pending/回填的）。
   * 拆开后：自检同步跑完立刻回，这条探针在后台自己跑完写日志。
   *
   * 验的是「宿主能不能把后端的东西拉下来」—— 导出落盘的前半段。
   * 后半段（写到用户选的位置）要人手点保存对话框，只能人工验。
   */
  netProbe(base: string): void {
    if (base === undefined || base === null || String(base).length === 0) {
      traceBridge(this.dataDir, '[selftest] netProbe 未提供 base，跳过');
      return;
    }
    this.fetchExport(`${base}/api/version`, 'version.json').then((got: ExportPayload) => {
      const okBytes = got.body.byteLength > 0;
      const okName = got.fileName.length > 0;
      traceBridge(this.dataDir, `[selftest] netProbe ${(okBytes && okName) ? 'PASS' : 'FAIL'}`
        + ` bytes=${got.body.byteLength} fileName=${got.fileName}`);
    }).catch((error: Error) => {
      traceBridge(this.dataDir, `[selftest] netProbe 失败：${String(error)}`);
    });
  }

  /**
   * 扫描算法的自检。造一个带"该被过滤/剪枝/保留"三类样本的目录树，跑 scan() 后逐条判。
   * 每轮用带时间戳的新目录，免得被上一轮的残留干扰（fs 的递归删除在平台间行为不一致，不赌它）。
   *
   * ⚠️ 返回**对象**而不是 JSON 字符串：调用方已经整体 JSON.stringify 一次，
   *    再套一层字符串会变成双重编码 —— 验收脚本按对象取字段时静默拿到 undefined（踩过）。
   */
  private fixtureTest(): FixtureResult {
    const root = `${this.dataDir}/bridge-selftest-${Date.now()}`;
    const checks: Array<string> = [];
    const mkdir = (p: string): void => {
      try {
        fs.mkdirSync(p);
      } catch (error) {
        checks.push(`mkdir 失败 ${p}: ${String(error)}`);
      }
    };
    const write = (p: string, content: string): void => {
      try {
        const f = fs.openSync(p,
          fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        try {
          fs.writeSync(f.fd, content);
        } finally {
          fs.closeSync(f);
        }
      } catch (error) {
        checks.push(`write 失败 ${p}: ${String(error)}`);
      }
    };

    mkdir(root);
    mkdir(`${root}/sub`);
    mkdir(`${root}/empty`);
    mkdir(`${root}/node_modules`);
    mkdir(`${root}/.git`);
    write(`${root}/a.sql`, 'select 1;');
    write(`${root}/b.txt`, 'not sql');
    write(`${root}/sub/c.sql`, 'select 2;');
    write(`${root}/node_modules/x.sql`, 'select 3;');
    write(`${root}/.git/y.sql`, 'select 4;');

    const tree = this.scan(root, 0, new Set<string>(), compileFileFilter(null), false);
    const top: Array<string> = tree.map((e: SqlFileEntry) => e.name);
    const flat: Array<string> = [];
    const subEntry = tree.find((e: SqlFileEntry) => e.name === 'sub');
    const subChildren: Array<string> = subEntry === undefined
      ? [] : subEntry.children.map((e: SqlFileEntry) => e.name);
    const collect = (list: Array<SqlFileEntry>): void => {
      for (let i = 0; i < list.length; i++) {
        flat.push(list[i].name);
        collect(list[i].children);
      }
    };
    collect(tree);

    const ck = (name: string, ok: boolean): void => {
      checks.push(`${ok ? 'PASS' : 'FAIL'} ${name}`);
    };
    ck('顶层只有 sub 与 a.sql（目录在前）', JSON.stringify(top) === JSON.stringify(['sub', 'a.sql']));
    ck('sub 下有 c.sql', JSON.stringify(subChildren) === JSON.stringify(['c.sql']));
    ck('非 .sql 被过滤（b.txt 不在）', !flat.includes('b.txt'));
    ck('node_modules 被剪枝', !flat.includes('node_modules'));
    ck('.git 被剪枝', !flat.includes('.git'));
    ck('空目录不进树（empty 不在）', !flat.includes('empty'));
    ck('is_dir 标记正确', subEntry !== undefined && subEntry.is_dir === true
      && tree.some((e: SqlFileEntry) => e.name === 'a.sql' && e.is_dir === false));

    const failed = checks.filter((c: string) => c.startsWith('FAIL')).length;
    return { root: root, top: top, flat: flat, subChildren: subChildren,
             checks: checks, failed: failed };
  }

  /**
   * 管理类能力（create / rename / delete）的自检 —— 同样**不依赖 UI**。
   *
   * 造一个自己的小目录，把三个能力挨个走一遍并验"落地结果"，包括几个必须失败的分支
   * （重名、越界、非 .sql）。这样"不能重命名"这类问题不用等用户点：
   * 进不去就是这里先红。
   *
   * ⚠️ 用**位置参数数组**构造入参（与前端调用形态一致），别改成对象 —— 见 argString 的注释。
   */
  private manageTest(): FixtureResult {
    const root = `${this.dataDir}/bridge-manage-${Date.now()}`;
    const checks: Array<string> = [];
    const ck = (name: string, ok: boolean): void => { checks.push(`${ok ? 'PASS' : 'FAIL'} ${name}`); };
    const args = (list: Array<string>): string => JSON.stringify(list);

    try {
      fs.mkdirSync(root);
    } catch (error) {
      checks.push(`mkdir 失败 ${root}: ${String(error)}`);
    }
    const seed = `${root}/seed.sql`;
    try {
      const f = fs.openSync(seed,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, 'select 1;');
      fs.closeSync(f);
    } catch (error) {
      checks.push(`写 seed 失败: ${String(error)}`);
    }

    // ① create
    let created = '';
    let createdOk = false;
    try {
      created = this.createSqlFileInFolderImpl(args([root, root, 'made.sql'])) as string;
      createdOk = created.endsWith('made.sql') && this.exists(created);
      traceBridge(this.dataDir, `[selftest] create → ${created} exists=${this.exists(created)}`);
      ck('create 返回路径且文件真的存在', createdOk);
    } catch (error) {
      traceBridge(this.dataDir, `[selftest] create 抛错：${String(error)}`);
      ck('create 返回路径且文件真的存在', false);
    }
    // ①b create 重名必须失败（对齐上游 create_new 语义）
    // ⚠️ 依赖上一步真的建出了文件 —— 前置没成立就跳过并**显式说明**，
    //    不能让"什么都没建出来"被当成"重名被正确拒绝"（假绿的经典形态）。
    if (!createdOk) {
      ck('create 重名被拒（前置未成立，跳过）', false);
    } else {
      try {
        this.createSqlFileInFolderImpl(args([root, root, 'made.sql']));
        ck('create 重名被拒', false);
      } catch (error) {
        ck('create 重名被拒', String(error).includes('已存在同名文件'));
      }
    }
    // ①c create 非 .sql 必须失败
    try {
      this.createSqlFileInFolderImpl(args([root, root, 'nope.txt']));
      ck('create 非 .sql 被拒', false);
    } catch (error) {
      ck('create 非 .sql 被拒', String(error).includes('.sql'));
    }

    // ② rename
    const renameTarget = `${root}/renamed.sql`;
    traceBridge(this.dataDir,
      `[selftest] rename 前：seed 存在=${this.exists(seed)} target(${renameTarget}) 存在=${this.exists(renameTarget)}`);
    try {
      const display = this.renameSqlFileInFolderImpl(args([root, seed, 'renamed.sql'])) as string;
      ck('rename 返回新路径且落盘生效',
        display.endsWith('renamed.sql') && this.exists(renameTarget) && !this.exists(seed));
    } catch (error) {
      traceBridge(this.dataDir, `[selftest] rename 抛错：${String(error)}`);
      ck(`rename 失败：${String(error)}`, false);
    }
    // ②b rename 含路径分隔符必须失败
    try {
      this.renameSqlFileInFolderImpl(args([root, `${root}/renamed.sql`, 'a/b.sql']));
      ck('rename 含路径分隔符被拒', false);
    } catch (error) {
      ck('rename 含路径分隔符被拒', String(error).includes('不能包含路径'));
    }
    // ②c 越界必须失败（把 root 指到子目录，文件在父目录）
    try {
      this.renameSqlFileInFolderImpl(args([`${root}/sub`, `${root}/renamed.sql`, 'x.sql']));
      ck('rename 越界（文件在 root 之外）被拒', false);
    } catch (error) {
      ck('rename 越界被拒', String(error).includes('之外') || String(error).includes('不可读'));
    }

    // ③ delete（同样挂前置：没建出来就没什么可删的）
    if (!createdOk) {
      ck('delete 落盘生效（前置未成立，跳过）', false);
    } else {
      try {
        this.deleteSqlFileInFolderImpl(args([root, created]));
        ck('delete 落盘生效', !this.exists(created));
      } catch (error) {
        traceBridge(this.dataDir, `[selftest] delete 抛错：${String(error)}`);
        ck(`delete 失败：${String(error)}`, false);
      }
    }
    // ③b delete 不存在的文件必须失败
    try {
      this.deleteSqlFileInFolderImpl(args([root, `${root}/ghost.sql`]));
      ck('delete 不存在的文件被拒', false);
    } catch (error) {
      ck('delete 不存在的文件被拒', true);
    }

    // ④ stage（执行前的"上传"）—— 后端闸门要求路径落在 <dataDir>/tmp/ 之下，这里验它真的落在那儿。
    //    不依赖 UI：只要 stage 出来的路径在后端允许的目录内，执行就能过闸门。
    if (!createdOk) {
      ck('stage 落在后端允许的目录下（前置未成立，跳过）', false);
    } else {
      try {
        const staged = this.stageSqlFileForExecutionImpl(args([renameTarget])) as StagedPath;
        ck('stage 落在 <dataDir>/tmp/ 之下（后端闸门要求）',
          staged.path.startsWith(`${this.dataDir}/tmp/`));
        ck('stage 出来的文件存在', staged.path.length > 0 && this.exists(staged.path));
      } catch (error) {
        traceBridge(this.dataDir, `[selftest] stage 抛错：${String(error)}`);
        ck(`stage 失败：${String(error)}`, false);
      }
    }

    // ⑤ Tauri 插件垫片（v20）—— 「导出 SQL 库」那条链 = join → mkdir → writeTextFile → 读回来。
    //    全部在自家沙箱里做，不碰用户目录。
    try {
      const base = `${this.dataDir}/bridge-fs-${Date.now()}`;
      const joined = this.joinPathsImpl(JSON.stringify([base, 'sub', 'a.sql'])) as string;
      ck('path:join 拼出 POSIX 路径', joined === `${base}/sub/a.sql`);
      this.makeDirectoryImpl(JSON.stringify([`${base}/sub`, '{"recursive":true}']));
      ck('fs:mkdir 递归建目录生效（父目录不存在也能建）', this.exists(`${base}/sub`));
      this.writeTextFileImpl(JSON.stringify([`${base}/sub/a.sql`, 'select 42;']));
      ck('fs:writeTextFile 落盘生效', this.exists(`${base}/sub/a.sql`));
      const back = this.readExternalSqlFileSnapshotImpl(
        JSON.stringify([`${base}/sub/a.sql`])) as ReadSnapshot;
      ck('写进去的内容能原样读回来', back.content === 'select 42;');
      // 重复 mkdir 必须幂等（上游导出时会按目录树反复 mkdir）
      this.makeDirectoryImpl(JSON.stringify([`${base}/sub`, '{"recursive":true}']));
      ck('fs:mkdir 重复调用幂等（导出时会反复调）', this.exists(`${base}/sub`));
    } catch (error) {
      traceBridge(this.dataDir, `[selftest] 垫片能力抛错：${String(error)}`);
      ck(`垫片能力失败：${String(error)}`, false);
    }

    // ⑥ 保存链路（v24）：SHA256 / 版本形状 / inspect / write 的四种结果。
    //    同样全在自家沙箱里做 —— 保存这条链过去只能靠人手点，现在能自动判。
    //    ⚠️ 哈希用**已知向量**钉：Node 侧同源码对拍（verify-sha256.mjs）之外，
    //       设备上再对一次常量，防止"平台差异 / 字节读取方式不同"这类只在真机上才暴露的错。
    try {
      const wbase = `${this.dataDir}/bridge-write-${Date.now()}`;
      fs.mkdirSync(wbase, true);
      const wfile = `${wbase}/w.sql`;
      const args1 = (list: Array<Object>): string => JSON.stringify(list);
      const HASH_1 = '354b7196c9ba5fb4b21cf615bb6ec4cd5c07503c34229feef033fc081a8c03f4'; // select 1;
      const HASH_2 = 'b1bd6d0bfa373a448021e0b2e8311b967e0e7ff45431b7105668662498cc2067'; // select 2;

      // ⚠️ 选项必须**先声明成类型化的常量**再进数组：ArkTS 不允许数组字面量里放
      //    裸对象字面量（arkts-no-noninferrable-arr-literals），也不允许用
      //    `as ESObject` 接返回值（arkts-no-any-unknown）。
      const optFresh: ExternalSqlWriteOptions = { expectedContentHash: HASH_1, expectedMissing: false };
      const optStale: ExternalSqlWriteOptions = { expectedContentHash: HASH_1, expectedMissing: false };
      const optHashOnly: ExternalSqlWriteOptions = { expectedContentHash: HASH_1 };
      const optMissing: ExternalSqlWriteOptions = { expectedMissing: true };

      this.writeTextFileImpl(args1([wfile, 'select 1;']));
      const st1 = fs.statSync(wfile);
      ck('sha256 与已知向量一致（select 1; → 9 字节）',
        this.fileVersionAt(wfile, st1.size, st1.mtime).contentHash === HASH_1);

      const snap = this.readExternalSqlFileSnapshotImpl(args1([wfile])) as ReadSnapshot;
      ck('snapshot 的 version 是对象 {sizeBytes,modifiedNs,contentHash}',
        snap.version.sizeBytes === 9 && snap.version.contentHash === HASH_1
        && snap.version.modifiedNs.endsWith('000000000'));

      const present = this.inspectExternalSqlFileImpl(args1([wfile])) as ExternalSqlInspectResult;
      ck('inspect 存在的文件 → present',
        present.kind === 'present' && present.sizeBytes === 9);
      const gone = this.inspectExternalSqlFileImpl(args1([`${wbase}/ghost.sql`])) as ExternalSqlInspectResult;
      ck('inspect 不存在的文件 → missing（不是报错）', gone.kind === 'missing');

      // ① 正常保存：带上读文件时拿到的哈希
      const w1 = this.writeExternalSqlFileImpl(
        args1([wfile, 'select 2;', optFresh])) as ExternalSqlWriteResult;
      ck('write 带正确哈希 → written', w1.kind === 'written');
      ck('write 真的落盘（内容变了）', fs.readTextSync(wfile) === 'select 2;');
      ck('write 回的新 version 是新内容的哈希', w1.version.contentHash === HASH_2);

      // ② 冲突：期望哈希与当前内容不符 → 不覆盖
      const w2 = this.writeExternalSqlFileImpl(
        args1([wfile, 'select 3;', optStale])) as ExternalSqlWriteResult;
      ck('write 哈希不符 → conflict（不静默覆盖）', w2.kind === 'conflict');
      ck('conflict 回的是当前版本（前端据此弹覆盖/载入）', w2.currentVersion.contentHash === HASH_2);
      ck('conflict 时文件没被改', fs.readTextSync(wfile) === 'select 2;');

      // ③ 文件没了 + 带着哈希 → missing（前端弹"重建"）
      const w3 = this.writeExternalSqlFileImpl(
        args1([`${wbase}/ghost.sql`, 'select 1;', optHashOnly])) as ExternalSqlWriteResult;
      ck('write 到不存在的文件 + 带哈希 → missing', w3.kind === 'missing');

      // ④ 文件没了 + expectedMissing → 重建
      const w4 = this.writeExternalSqlFileImpl(
        args1([`${wbase}/recreate.sql`, 'select 1;', optMissing])) as ExternalSqlWriteResult;
      ck('write expectedMissing → 重建成功',
        w4.kind === 'written' && this.exists(`${wbase}/recreate.sql`));
    } catch (error) {
      traceBridge(this.dataDir, `[selftest] 保存链路抛错：${String(error)}`);
      ck(`保存链路失败：${String(error)}`, false);
    }

    const failed = checks.filter((c: string) => c.startsWith('FAIL')).length;
    return { root: root, top: [], flat: [], subChildren: [], checks: checks, failed: failed };
  }

  /**
   * 选目录。
   *
   * ⚠️ 返回给前端的字符串**必须是可读的**：系统选择器给的是 **percent 编码**的 URI
   * （`file://docs/...%E6%B5%8B%E8%AF%95...`），而前端会把它**显示出来**（文件夹标题、tooltip），
   * 直接回原始 URI 用户看到的就是"中文乱码"（实测踩过，见文档 §11）。
   * 所以这里回**解码后的 URI**（保留 `file://` 形态，只是百分号解码）；
   * 真正能不能读由 probeReadableDir() 逐个形态去试，那段逻辑不依赖这个返回值。
   */
  /**
   * `dialog:pickDirectory` —— 全桥**唯一**的异步能力。
   *
   * 形状是**调用即忘**：`void` 返回，结果由宿主 `runJavaScript` 推回页面
   * （`window.__DBX_HARMONY__.deliver(...)`）。
   * 为什么不能同步：系统选择器要等用户选完，宿主这边没有"阻塞等待"这回事。
   */
  pickDirectory(): void {
    traceBridge(this.dataDir, `[host] 选目录：已收到调用（context=${this.context !== undefined} controller=${this.controller !== undefined}）`);
    this.pickDirectoryAsync().then((data: PickResult) => {
      this.push('dialog:pickDirectory', this.ok(data));
    }).catch((error: Error) => {
      traceBridge(this.dataDir, `[host] 选目录失败：${error.message}`);
      this.push('dialog:pickDirectory', this.fail(error));
    });
  }

  private async pickDirectoryAsync(): Promise<PickResult> {
    if (this.context === undefined) {
      throw new Error('host context 未就绪，无法起系统选择器');
    }
    const options = new picker.DocumentSelectOptions();
    options.selectMode = picker.DocumentSelectMode.FOLDER;
    options.maxSelectNumber = 1;
    // 诊断（2026-10-31）：韩老师反馈「选文件夹弹出只能选文件」。先把事实钉下来：
    //   · selectMode 到底是不是 1（FOLDER）
    //   · 设备是否声明 FolderSelection 能力
    //   · 选完回的 uri 是文件还是目录
    // 这三条一出来就能区分「参数没生效」还是「系统 UI 本身如此」，不用再猜。
    const folderCap = canIUse('SystemCapability.FileManagement.UserFileService.FolderSelection');
    traceBridge(this.dataDir,
      `[host] 起目录选择器 selectMode=${options.selectMode} folderCap=${folderCap} maxSelect=${options.maxSelectNumber}`);
    const viewPicker = new picker.DocumentViewPicker(this.context);
    const uris = await viewPicker.select(options);
    if (uris === undefined || uris.length === 0) {
      throw new Error('用户取消了选择');
    }
    traceBridge(this.dataDir, `[host] 目录选择返回 uris=${JSON.stringify(uris).slice(0, 300)}`);
    const rawUri = uris[0];
    return this.describePicked(rawUri, '已选目录');
  }

  /**
   * `dialog:pickFile` —— 选**单个文件**（自定义路径类配置用，例如驱动页的 Java 运行时路径）。
   *
   * 形状与 pickDirectory 完全一致（调用即忘 + deliver 回填），只有 selectMode 不同。
   * 🔴 必须回**真实路径**：消费方是后端 —— `custom_java_path` 由
   *    `dbx-core::resolve_custom_java_path()` 校验（必须是可执行文件，或含 bin/java 的 JDK 目录），
   *    `file://docs/...` 这种 URI 一定过不了。
   * 🔴 不加文件后缀过滤：JDK 的可执行文件就叫 `java`（无后缀），任何 filter 都会把它滤掉。
   */
  pickFile(argsJson: string): void {
    // 可选的后缀过滤：`plugin:dialog|open` 会把前端 `filters[0].extensions` 塞进 args[0]。
    // 背景图选择要它（只列图片）；驱动页的「Java 运行时路径」不传 —— 那边文件叫 `java`，
    // 任何过滤都会把它滤掉，所以**没传就一律不过滤**。
    let suffixes: string[] = [];
    try {
      const a = JSON.parse(argsJson || '[]') as Array<Object>;
      if (a.length > 0 && Array.isArray(a[0])) {
        const raw = a[0] as Array<string>;
        for (let i = 0; i < raw.length; i++) {
          const s = raw[i];
          if (typeof s === 'string' && s.length > 0) {
            suffixes.push(s);
          }
        }
      }
    } catch (err) {
      traceBridge(this.dataDir, `[host] 选文件：参数解析失败，按不过滤处理 ${String(err)}`);
    }
    traceBridge(this.dataDir,
      `[host] 选文件：已收到调用，后缀过滤=${suffixes.length > 0 ? suffixes.join(',') : '(无)'}`);
    this.pickFileAsync(suffixes).then((data: PickResult) => {
      this.push('dialog:pickFile', this.ok(data));
    }).catch((error: Error) => {
      traceBridge(this.dataDir, `[host] 选文件失败：${error.message}`);
      this.push('dialog:pickFile', this.fail(error));
    });
  }

  private async pickFileAsync(suffixes: string[]): Promise<PickResult> {
    if (this.context === undefined) {
      throw new Error('host context 未就绪，无法起系统选择器');
    }
    const options = new picker.DocumentSelectOptions();
    options.selectMode = picker.DocumentSelectMode.FILE;
    options.maxSelectNumber = 1;
    if (suffixes.length > 0) {
      const normalized: string[] = [];
      for (let i = 0; i < suffixes.length; i++) {
        const s = suffixes[i];
        normalized.push(s.startsWith('.') ? s : `.${s}`);
      }
      // 格式 `描述|后缀1,后缀2`；不认这个格式时系统会退化成不过滤，不会报错。
      options.fileSuffixFilters = [`文件|${normalized.join(',')}`];
    }
    const viewPicker = new picker.DocumentViewPicker(this.context);
    const uris = await viewPicker.select(options);
    if (uris === undefined || uris.length === 0) {
      throw new Error('用户取消了选择');
    }
    return this.describePicked(uris[0], '已选文件');
  }

  /**
   * `dialog:saveFile` —— 走系统**保存**选择器「选一个目标路径」（不负责写内容）。
   *
   * 服务「连接表单 → 新建 SQLite/DuckDB 文件」：上游用 `plugin-dialog` 的 `save()` 取路径，
   * 鸿蒙上那条路（Tauri invoke）不存在 → 改由宿主提供。形状与 `dialog:pickFile` 一致
   * （调用即忘 + deliver 回填），回**真实路径**并顺手持久化这次授权。
   *
   * 目标文件若还不存在，**就地建一个空文件** —— SQLite/DuckDB 打开空文件即视为新建库，
   * 用户随后连接就能直接建表；否则后端会报 "unable to open database file"。
   */
  saveFile(argsJson: string): void {
    let defaultName = 'database.db';
    try {
      const args = JSON.parse(argsJson) as Array<Object>;
      const given = this.argStringOrNull(args, 0);
      if (given !== null && given.trim().length > 0) {
        defaultName = given.trim();
      }
    } catch (error) {
      // 参数形状不对就用默认名，不要因此让整个能力失败
    }
    traceBridge(this.dataDir, `[host] 选保存路径：已收到调用 defaultName=${defaultName}`);
    this.saveFileAsync(defaultName).then((data: PickResult) => {
      this.push('dialog:saveFile', this.ok(data));
    }).catch((error: Error) => {
      traceBridge(this.dataDir, `[host] 选保存路径失败：${error.message}`);
      this.push('dialog:saveFile', this.fail(error));
    });
  }

  private async saveFileAsync(defaultName: string): Promise<PickResult> {
    if (this.context === undefined) {
      throw new Error('host context 未就绪，无法起保存选择器');
    }
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [defaultName];
    const uris = await new picker.DocumentViewPicker(this.context).save(options);
    if (uris === undefined || uris.length === 0) {
      throw new Error('用户取消了选择');
    }
    // kind 用「新建文件」而不是「文件」：open 与 save 两条链路在日志里必须能分开，
    // 否则出现「文件建没建出来 / 是选的还是新建的」这类问题时只能靠猜（2026-09-19 踩过）。
    const picked = this.describePicked(uris[0], '新建文件');
    const target = picked.readable.length > 0 ? picked.readable : picked.uri;
    try {
      const fd = fs.openSync(target, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
      fs.closeSync(fd);
      traceBridge(this.dataDir, `[host] 已确保目标文件存在：${target}`);
    } catch (error) {
      // 已存在时会走到这里（不是错误）；真失败也只是提示，不阻断
      traceBridge(this.dataDir, `[host] 目标文件无需新建或建失败：${String(error)}`);
    }
    return picked;
  }

  /**
   * 把系统选择器回的 URI 整理成「能给前端/后端用的形态」。
   *
   * 选目录与选文件共用（两条链路的坑完全一样，见下方注释）。
   */
  private describePicked(rawUri: string, kind: string): PickResult {
    const displayUri = this.decodePercent(rawUri);
    let readable = '';
    try {
      const parsed = new fileUri.FileUri(rawUri);
      // path 在 uri.URI 上声明为 string（非可选），只需判空
      if (parsed.path.length > 0) {
        readable = parsed.path;
      }
    } catch (error) {
      traceBridge(this.dataDir, `[host] ${kind} URI 转路径失败，按 URI 形态继续：${String(error)}`);
    }
    // 注册映射时两种写法都登记：前端回传的一定是下面返回的那个字符串
    if (readable.length > 0) {
      this.uriToPath.set(readable, readable);
      this.uriToPath.set(displayUri, readable);
    }
    this.uriToPath.set(rawUri, rawUri);
    const preferred = readable.length > 0 ? readable : displayUri;
    traceBridge(this.dataDir,
      `[host] ${kind} raw=${rawUri} display=${displayUri} readable=${readable} → 回给前端 ${preferred}`);
    // 🔴 顺手把这次的 picker 授权持久化（见 URI_GRANTS_FILE 的注释）——
    //    不持久化的话，重启后这个路径就再也读不了了。
    if (readable.length > 0) {
      this.persistPickedGrant(rawUri, readable);
    }
    return { uri: preferred, raw: rawUri, readable: readable };
  }

  // ── picker 授权的持久化与恢复 ───────────────────────────────────────────

  private grantsFile(): string {
    return `${this.dataDir}/${URI_GRANTS_FILE}`;
  }

  /**
   * 把 picker 授予的**临时** URI 权限写进系统授权库，并记下「路径 → URI」。
   *
   * 需要 `ohos.permission.FILE_ACCESS_PERSIST`（module.json5 里已声明；
   * 本机权限定义为 normal 级 + system_grant，声明即授予，不需要弹窗）。
   */
  private persistPickedGrant(rawUri: string, readablePath: string): void {
    if (!rawUri.startsWith('file://')) {
      return;
    }
    this.pathToUri.set(readablePath, rawUri);
    this.saveGrants();
    try {
      const policy: fileShare.PolicyInfo = {
        uri: rawUri,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
      };
      fileShare.persistPermission([policy]).then((): void => {
        traceBridge(this.dataDir, `[host] 已持久化授权 uri=${rawUri}（对应路径 ${readablePath}）`);
      }).catch((error: BusinessError): void => {
        traceBridge(this.dataDir,
          `[host] 持久化授权失败 uri=${rawUri}：${JSON.stringify(error)}`);
      });
    } catch (error) {
      traceBridge(this.dataDir, `[host] 持久化授权抛异常：${String(error)}`);
    }
  }

  private saveGrants(): void {
    try {
      const list: Array<UriGrant> = [];
      const paths: Array<string> = Array.from(this.pathToUri.keys());
      for (const p of paths) {
        const uri = this.pathToUri.get(p);
        if (uri === undefined) {
          continue;
        }
        const g = new UriGrant();
        g.path = p;
        g.uri = uri;
        list.push(g);
      }
      const fd = fs.openSync(this.grantsFile(),
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(fd.fd, JSON.stringify(list));
      fs.closeSync(fd);
    } catch (error) {
      traceBridge(this.dataDir, `[host] 授权存档写入失败：${String(error)}`);
    }
  }

  private loadGrants(): void {
    try {
      const text: string = fs.readTextSync(this.grantsFile());
      const list = JSON.parse(text) as Array<UriGrant>;
      if (!Array.isArray(list)) {
        return;
      }
      for (const g of list) {
        if (g !== null && typeof g.path === 'string' && typeof g.uri === 'string'
          && g.path.length > 0 && g.uri.length > 0) {
          this.pathToUri.set(g.path, g.uri);
        }
      }
    } catch (error) {
      // 首次启动还没有存档：不是错误
    }
  }

  /**
   * 启动早期调用一次：把历史持久化的 URI 授权**重新激活**。
   *
   * 🔴 为什么必须在启动时做、不能等读失败再补：
   *   ① 持久化的授权在新进程里处于「未激活」状态，不激活则路径与 URI 都读不了
   *      （typique 实测：一律 13900001 / Operation not permitted）；
   *   ② 激活是**异步**的，而桥上读目录（`listSqlFilesInFolder`）是**同步直返**的，
   *      等第一次读失败再激活已经来不及（那一次一定失败）。
   *   ③ 没有历史记录时不做任何 IO。
   */
  warmUp(): void {
    if (this.grantsActivated || this.dataDir.length === 0) {
      return;
    }
    this.grantsActivated = true;
    this.loadGrants();
    const paths: Array<string> = Array.from(this.pathToUri.keys());
    if (paths.length === 0) {
      traceBridge(this.dataDir, '[host] URI 授权：无历史记录（尚未用选择器选过目录/文件）');
      return;
    }
    const policies: Array<fileShare.PolicyInfo> = [];
    for (const p of paths) {
      const uri = this.pathToUri.get(p);
      if (uri === undefined) {
        continue;
      }
      const policy: fileShare.PolicyInfo = {
        uri: uri,
        operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
      };
      policies.push(policy);
      // 同时登记到 uriToPath：candidateForms 会把 URI 当兜底形态再试一次
      this.uriToPath.set(uri, p);
    }
    fileShare.activatePermission(policies).then((): void => {
      traceBridge(this.dataDir, `[host] URI 授权已激活 ${policies.length} 条（对应 ${paths.length} 个路径）`);
    }).catch((error: BusinessError): void => {
      traceBridge(this.dataDir, `[host] URI 授权激活失败：${JSON.stringify(error)}`);
    });
  }

  /**
   * 从**位置参数数组**里取第 i 个字符串。
   *
   * 🔴 别改成按对象取字段：前端是 `listSqlFilesInFolder(path, filter)` 这样调的，
   *    `$()` 把 `...t` 原样转给宿主 → 宿主收到 `["路径","*.sql"]`。
   *    一开始按 `{folderPath}` 读，`args.folderPath` 是 undefined，
   *    最后报出一句 `Cannot read property startsWith of undefined`（见文档 §11）。
   * 顺带做**形状校验**：缺参数时抛一句能看懂的话，而不是让 undefined 一路漏到深处。
   */
  private argString(args: Array<Object>, index: number, name: string): string {
    if (!Array.isArray(args)) {
      throw new Error(`能力参数应为数组，实际是 ${typeof args}（前端传参与宿主约定不符）`);
    }
    const value = args[index];
    if (typeof value !== 'string') {
      throw new Error(`缺少参数 ${name}（第 ${index} 个）：期望字符串，实际是 ${typeof value}`);
    }
    return value;
  }

  private argStringOrNull(args: Array<Object>, index: number): string | null {
    if (!Array.isArray(args)) {
      return null;
    }
    const value = args[index];
    return typeof value === 'string' ? value : null;
  }

  /** 取布尔参数（`includeEmptyDirectories` 这类）。非布尔按 null 处理，由调用方决定默认值。 */
  private argBoolOrNull(args: Array<Object>, index: number): boolean | null {
    if (!Array.isArray(args)) {
      return null;
    }
    const value = args[index];
    return typeof value === 'boolean' ? value : null;
  }

  /** 取字符串数组参数（`roots` 这种）。不是数组就返回空数组，由调用方决定要不要报错。 */
  private argStringArray(args: Array<Object>, index: number, name: string): Array<string> {
    if (!Array.isArray(args)) {
      throw new Error(`能力参数应为数组（缺 ${name}）`);
    }
    const value = args[index];
    if (!Array.isArray(value)) {
      return [];
    }
    const items = value as Array<Object>;
    const out: Array<string> = [];
    for (let i = 0; i < items.length; i++) {
      const item = items[i];
      if (typeof item === 'string') {
        out.push(item);
      }
    }
    return out;
  }

  /** 取数字参数（`maxSizeBytes` 这类）。ArkTS 的 typeof 判定后需要显式收窄。 */
  private argNumberOrNull(args: Array<Object>, index: number): number | null {
    if (!Array.isArray(args)) {
      return null;
    }
    const value = args[index];
    if (typeof value === 'number') {
      return value;
    }
    if (typeof value === 'string' && value.length > 0) {
      const parsed = Number(value);
      return isNaN(parsed) ? null : parsed;
    }
    return null;
  }

  /** 百分号解码；不是合法编码就原样返回。 */
  private decodePercent(raw: string): string {
    if (!raw.includes('%')) {
      return raw;
    }
    try {
      return decodeURIComponent(raw);
    } catch (error) {
      return raw;
    }
  }

  /**
   * 把前端交回来的字符串展开成**候选可读形式**，按"最可能是平台认可的形式"排序。
   *
   * 为什么要多形态：选目录拿到的是 `file://docs/...%E6%B5%8B%E8%AF%95...`（**percent 编码**），
   * 而 fs 到底认不解码的 URI、还是认真实路径，**没有文档保证** —— 所以不猜，
   * 逐个试并把结果写进日志（谁成功、谁失败、失败原因），下一轮就有证据可依。
   */
  private candidateForms(raw: string): Array<string> {
    const out: Array<string> = [];
    const push = (s: string): void => {
      if (typeof s === 'string' && s.length > 0 && !out.includes(s)) {
        out.push(s);
      }
    };
    const cached = this.uriToPath.get(raw);
    if (cached !== undefined) {
      push(cached);
    }
    push(raw);
    // 兜底多一条命：这个路径是 picker 授权过的，就把它的 URI 形态也试一次
    // （激活后真实路径一般已可用；URI 只在极端情况下才需要）
    const grantedUri = this.pathToUri.get(raw);
    if (grantedUri !== undefined) {
      push(grantedUri);
    }
    if (raw.startsWith('file://')) {
      const decoded = this.decodePercent(raw);
      push(decoded);
      try {
        push(new fileUri.FileUri(raw).path);
      } catch (error) { /* 不是合法 URI，忽略 */ }
      try {
        push(new fileUri.FileUri(decoded).path);
      } catch (error) { /* 同上 */ }
    }
    return out;
  }

  /**
   * 在候选形式里找出**真的能列出内容**的那一个，并把它记住 + 记日志。
   * 找不到就抛一句带全部候选与各自失败原因的错 —— 排障时一眼能看出是权限还是形式不对。
   */
  private probeReadableDir(raw: string): string {
    const forms = this.candidateForms(raw);
    const errors: Array<string> = [];
    for (let i = 0; i < forms.length; i++) {
      const form = forms[i];
      try {
        const names = fs.listFileSync(form);
        traceBridge(this.dataDir,
          `[host] 可读形式命中：索引 ${i} form=${form}（共 ${names.length} 项）`);
        this.uriToPath.set(raw, form);
        return form;
      } catch (error) {
        errors.push(`${i}:${form} → ${String(error)}`);
      }
    }
    traceBridge(this.dataDir, `[host] 所有候选形式都读不了：${errors.join(' | ')}`);
    // 错误文案要能指导下一步动作：权限类失败几乎都是「选择器授权没持久化」，
    // 报一句 EPERM 原文用户只会一脸茫然（2026-09-19 实际反馈）。
    let denied: boolean = false;
    for (const e of errors) {
      if (e.indexOf('not permitted') >= 0 || e.indexOf('13900001') >= 0) {
        denied = true;
      }
    }
    const hint = denied
      ? '沙箱拒绝了这次访问：请点「选择目录」重新选一次——选择器的授权会持久化，重启后依然可读；'
        + '若只把路径填进设置里，重启后必然失效。'
      : '目录可能已被移动或删除。';
    throw new Error(`目录不可读：${raw}（${hint}）｜详情：${errors.join(' | ')}`);
  }

  /** 递归列 .sql。契约逐字对齐 Rust 桌面命令（见文件头）。 */
  private listSqlFilesInFolderImpl(argsJson: string): ESObject {
    // 诊断（2026-10-31）：日志里出现 `能力 api:listSqlFilesInFolder 失败：SyntaxError`，
    // 只可能是下面这行 JSON.parse 挂了。把实际收到的东西钉下来，别再猜形状。
    traceBridge(this.dataDir, `[host] listSqlFiles argsJson=${String(argsJson).slice(0, 240)} typeof=${typeof argsJson}`);
    const args = JSON.parse(argsJson) as Array<Object>;
    const folderPath = this.argString(args, 0, 'folderPath');
    const fileFilter = this.argStringOrNull(args, 1);
    // 第三个参数对齐上游 list_sql_files_in_folder 的 include_empty_directories：
    // 0.6.61 的前端**传 true**（日志实测 ["...","(?i)\\.(sql|ddl)$",true]），
    // 但宿主原来忽略它、一律丢掉空目录 → 「新建文件夹成功但列表里不显示」。
    const includeEmpty = this.argBoolOrNull(args, 2) === true;
    const filter = compileFileFilter(fileFilter);
    const root = this.probeReadableDir(folderPath);
    traceBridge(this.dataDir, `[host] 列目录 root=${root} filter=${filter.source} includeEmpty=${includeEmpty}`);

    const visited = new Set<string>();
    const entries = this.scan(root, 0, visited, filter, includeEmpty);
    return entries;
  }

  // -------------------------------------------------------------------------
  // 内容搜索（2026-11-01 新增）
  //
  // 上游 `search_sql_file_contents(roots, query, fileFilter)` 返回
  // `{files:[{path,matches:[{lineNumber,column,lineText,segments}],totalMatches}],skippedFiles,truncated}`。
  // 关键点：`segments` 是**按 query 切好的片段**（前端直接拿去高亮），不是原始行文本。
  // 限额：200 个命中文件 / 每文件 50 行 / 单文件 4MB（超了记 skipped，不静默丢）。
  // -------------------------------------------------------------------------
  private searchSqlFileContentsImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const roots = this.argStringArray(args, 0, 'roots');
    const query = this.argString(args, 1, 'query');
    const fileFilter = this.argStringOrNull(args, 2);
    if (query.length === 0 || roots.length === 0) {
      return { files: [], skippedFiles: [], truncated: false };
    }
    const ctx: SearchCtx = {
      needle: query.toLowerCase(),
      query: query,
      filter: compileFileFilter(fileFilter),
      files: [],
      skipped: [],
      fileLimit: 200,
      matchLimit: 50,
      byteLimit: 4 * 1024 * 1024,
      truncated: false,
    };
    for (const root of roots) {
      let dir = root;
      try {
        dir = this.probeReadableDir(root);
      } catch (error) {
        ctx.skipped.push({ path: root, reason: '无法访问' });
        continue;
      }
      this.searchWalk(dir, 0, ctx);
    }
    traceBridge(this.dataDir,
      `[host] 内容搜索 query=${query} roots=${roots.length} 命中文件=${ctx.files.length} 跳过=${ctx.skipped.length} truncated=${ctx.truncated}`);
    return { files: ctx.files, skippedFiles: ctx.skipped, truncated: ctx.truncated };
  }

  private searchWalk(dir: string, depth: number, ctx: SearchCtx): void {
    if (depth > MAX_SCAN_DEPTH) {
      return;
    }
    if (ctx.files.length >= ctx.fileLimit) {
      ctx.truncated = true;
      return;
    }
    let names: Array<string> = [];
    try {
      names = fs.listFileSync(dir);
    } catch (error) {
      ctx.skipped.push({ path: dir, reason: '目录无法读取' });
      return;
    }
    for (const name of names) {
      if (ctx.files.length >= ctx.fileLimit) {
        ctx.truncated = true;
        return;
      }
      const full = joinPath(dir, name);
      let isDir = false;
      let size = 0;
      try {
        const st = fs.statSync(full);
        isDir = st.isDirectory();
        size = st.size;
      } catch (error) {
        continue;
      }
      if (isDir) {
        if (!isPrunedDir(name)) {
          this.searchWalk(full, depth + 1, ctx);
        }
        continue;
      }
      if (!ctx.filter.test(name)) {
        continue;
      }
      if (size > ctx.byteLimit) {
        ctx.skipped.push({ path: full, reason: '文件过大（>4MB）' });
        continue;
      }
      let content = '';
      try {
        content = fs.readTextSync(full);
      } catch (error) {
        ctx.skipped.push({ path: full, reason: '无法读取' });
        continue;
      }
      const lines = content.split('\n');
      const matches: Array<SearchLineMatch> = [];
      for (let i = 0; i < lines.length; i++) {
        const rawLine = lines[i];
        const hit = rawLine.toLowerCase().indexOf(ctx.needle);
        if (hit < 0) {
          continue;
        }
        if (matches.length >= ctx.matchLimit) {
          ctx.truncated = true;
          break;
        }
        const text = rawLine.length > 500 ? rawLine.slice(0, 500) : rawLine;
        matches.push({
          lineNumber: i + 1,
          column: hit + 1,
          lineText: text,
          segments: buildSearchSegments(text, ctx.query),
        });
      }
      if (matches.length > 0) {
        ctx.files.push({ path: full, matches: matches, totalMatches: matches.length });
      }
    }
  }

  /**
   * 扫描。与 Rust 版的两点差异（都是平台差异，不是随意简化）：
   *   1. **没有 canonicalize**：OHOS 的 `fs` 没有 `realpathSync`/`realpath`（查过 SDK），
   *      所以符号链接环靠**深度上限 10** 兜，不靠 visited 的规范化。visited 仍保留，
   *      能挡住"同一路径被两个入口扫到"的重复。
   *   2. 只保留 children 非空的目录（与 Rust 一致）。
   */
  private scan(dir: string, depth: number, visited: Set<string>,
               filter: RegExp, includeEmpty: boolean): Array<SqlFileEntry> {
    const out: Array<SqlFileEntry> = [];
    if (depth > MAX_SCAN_DEPTH) {
      return out;
    }
    if (visited.has(dir)) {
      return out;
    }
    visited.add(dir);

    let names: Array<string> = [];
    try {
      names = fs.listFileSync(dir);
    } catch (error) {
      traceBridge(this.dataDir, `[host] 读目录失败 ${dir}：${String(error)}`);
      return out;
    }

    for (let i = 0; i < names.length; i++) {
      const name = names[i];
      const full = joinPath(dir, name);
      let isDir = false;
      let isFile = false;
      try {
        const st = fs.statSync(full);
        isDir = st.isDirectory();
        isFile = st.isFile();
      } catch (error) {
        continue;
      }
      if (isDir) {
        if (isPrunedDir(name)) {
          continue;
        }
        const children = this.scan(full, depth + 1, visited, filter, includeEmpty);
        if (children.length > 0 || includeEmpty) {
          out.push({ name: name, path: full, is_dir: true, children: children });
        }
      } else if (isFile && filter.test(name)) {
        out.push({ name: name, path: full, is_dir: false, children: [] });
      }
    }

    // 目录在前；同类按小写名排序（对齐 Rust）
    out.sort((a: SqlFileEntry, b: SqlFileEntry) => {
      if (a.is_dir !== b.is_dir) {
        return a.is_dir ? -1 : 1;
      }
      const an = a.name.toLowerCase();
      const bn = b.name.toLowerCase();
      return an < bn ? -1 : (an > bn ? 1 : 0);
    });
    return out;
  }

  /** 读文件内容（前端"打开 .sql"用）。 */
  /**
   * 在候选形式里找出**真的能读**的那一个（文件版）。
   * 与目录版同理：不猜 fs 认哪种形式，逐个试并记日志。
   */
  private probeReadableFile(raw: string): string {
    const forms = this.candidateForms(raw);
    const errors: Array<string> = [];
    for (let i = 0; i < forms.length; i++) {
      const form = forms[i];
      try {
        const st = fs.statSync(form);
        if (st.isFile()) {
          traceBridge(this.dataDir,
            `[host] 可读文件命中：索引 ${i} form=${form}（${st.size} 字节）`);
          this.uriToPath.set(raw, form);
          return form;
        }
        errors.push(`${i}:${form} → 不是文件`);
      } catch (error) {
        errors.push(`${i}:${form} → ${String(error)}`);
      }
    }
    traceBridge(this.dataDir, `[host] 所有候选形式都读不了：${errors.join(' | ')}`);
    throw new Error(`文件不可读（试过 ${forms.length} 种形式）：${errors.join(' | ')}`);
  }

  /**
   * 读文件快照。契约对齐 Rust 桌面命令 `read_external_sql_file{path,maxSizeBytes}`：
   * 正常回 `{content, version}`；前端拿 `version` 做保存时的冲突检测。
   *
   * ⚠️ 已知差异：上游在"文件过大"时回 `{kind:'tooLarge',sizeBytes,maxSizeBytes}`，
   *    前端会识别成专门的错误并走「大文件执行」分支。我们这里改成**直接抛一句人话**，
   *    所以超大文件会显示 `sqlOpenFailed` 而不是那个专门分支 —— 记在 P3 待办里。
   */
  private readExternalSqlFileSnapshotImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const filePath = this.argString(args, 0, 'path');
    const maxBytes = this.argNumberOrNull(args, 1);
    const target = this.probeReadableFile(filePath);
    const st = fs.statSync(target);
    if (maxBytes !== null && maxBytes > 0 && st.size > maxBytes) {
      throw new Error(`文件过大（${st.size} 字节 > 上限 ${maxBytes}），鸿蒙端暂不支持打开超大 SQL 文件`);
    }
    const content = fs.readTextSync(target);
    const version = this.fileVersionAt(target, st.size, st.mtime);
    traceBridge(this.dataDir, `[host] 读文件 ${target} 长度=${content.length} `
      + `version=${JSON.stringify(version)}`);
    return { content: content, version: version };
  }

  /**
   * 读文件的**原始字节**。
   *
   * 为什么要字节而不是拿文本再编码：哈希的对象必须与上游一致（**文件字节**）。
   * GBK 文件解码成文本后再按 UTF-8 编码，字节就变了 —— 同一份内容两个哈希，
   * 冲突检测会"自己跟自己冲突"。
   */
  private readFileBytes(path: string): Uint8Array {
    const size: number = fs.statSync(path).size;
    if (size === 0) {
      return new Uint8Array(0);
    }
    const buffer: ArrayBuffer = new ArrayBuffer(size);
    const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      const got: number = fs.readSync(f.fd, buffer);
      return new Uint8Array(buffer, 0, got > 0 ? got : 0);
    } finally {
      fs.closeSync(f);
    }
  }

  /**
   * 文件版本（对齐 Rust `external_sql_file_version`）。
   *
   * `modifiedNs` 是**纳秒字符串**：`statSync().mtime` 给的是**秒**，
   * 而上游是 `duration.as_nanos()`。⚠️ 不能直接 `mtime * 1e9` ——
   * 1.7e18 已经超出 double 的精确整数范围，乘出来是个"看着像"的错值。
   * 先取整秒再补 9 个零，精确且不丢位。
   */
  private fileVersionAt(path: string, sizeBytes: number, mtimeSeconds: number): ExternalSqlFileVersion {
    const bytes: Uint8Array = this.readFileBytes(path);
    return {
      sizeBytes: sizeBytes,
      modifiedNs: `${Math.round(mtimeSeconds)}000000000`,
      contentHash: sha256Hex(bytes),
    };
  }

  /**
   * 把前端交回来的路径解析成可用的本地路径。
   *
   * 与 `probeReadableFile` 的区别：后者要求**文件存在**（读的时候成立），
   * 而保存要处理"文件被删了要重建"、另存为要处理"目标还不存在"，
   * 所以这里只做**形态归一**（URI → 路径 / 已登记映射），存在性交给调用方判。
   */
  private resolvePath(raw: string): string {
    const mapped: string | undefined = this.uriToPath.get(raw);
    if (mapped !== undefined && mapped.length > 0) {
      return mapped;
    }
    return this.toLocalPath(raw);
  }

  /** `readExternalSqlFile` 的语义是**只回内容字符串**（对齐上游 `Pr`）。 */
  private readExternalSqlFileImpl(argsJson: string): ESObject {
    const snapshot = this.readExternalSqlFileSnapshotImpl(argsJson) as ReadSnapshot;
    return snapshot.content;
  }

  // -------------------------------------------------------------------------
  // 保存链路（v24）
  //
  // 契约逐条对齐 `dbx/src-tauri/src/commands/external_sql.rs`：
  //   · inspect  → Present{sizeBytes,modifiedNs} / Missing
  //   · write    → Written{version} / Conflict{currentVersion} / Missing
  //   · save     → null（用户取消）/ {path, version}
  //
  // 冲突检测是这条链的**重点**：保存时前端把读文件时拿到的 `version.contentHash`
  // 原样回传，宿主拿它和"文件现在的 SHA256"比 —— 不一致说明期间被别人改过，
  // 回 Conflict 让前端弹"覆盖 / 载入最新"，**绝不静默覆盖**。
  // -------------------------------------------------------------------------

  /**
   * 文件还在不在 / 多大 / 什么时候改的。
   *
   * ⚠️ **只有"不存在"才算 missing**。其它读不出元数据的原因（权限等）必须报错：
   *    报成 missing 会让前端弹"文件被删了，是否重建"，把权限问题伪装成删除。
   */
  private inspectExternalSqlFileImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const target = this.resolvePath(this.argString(args, 0, 'path'));
    try {
      const st = fs.statSync(target);
      if (!st.isFile()) {
        throw new Error('只能检查文件（这个路径是目录）');
      }
      return { kind: 'present', sizeBytes: st.size, modifiedNs: `${Math.round(st.mtime)}000000000` };
    } catch (error) {
      if (!this.exists(target)) {
        return { kind: 'missing' };
      }
      throw new Error(String(error));
    }
  }

  /**
   * 保存回原文件（带冲突检测）。
   *
   * 参数形态：前端是 `writeExternalSqlFile(path, content, {expectedContentHash, expectedMissing})`
   * —— 第三个是**对象**不是两个位置参数（见 tauri.ts 的签名）。
   * 这里两种形态都收（对象 / 裸字符串哈希），免得上游改一次签名就静默失效。
   */
  private writeExternalSqlFileImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const filePath = this.argString(args, 0, 'path');
    const content = this.argString(args, 1, 'content');
    let expectedHash: string | null = null;
    let expectedMissing: boolean = false;
    const raw = args[2];
    if (typeof raw === 'string') {
      expectedHash = raw.length > 0 ? raw : null;
    } else if (raw !== null && raw !== undefined && typeof raw === 'object') {
      const opts = raw as ExternalSqlWriteOptions;
      expectedHash = (opts.expectedContentHash !== undefined && opts.expectedContentHash.length > 0)
        ? opts.expectedContentHash : null;
      expectedMissing = opts.expectedMissing === true;
    }

    const target = this.resolvePath(filePath);
    if (this.exists(target)) {
      const st = fs.statSync(target);
      const current = this.fileVersionAt(target, st.size, st.mtime);
      if (expectedMissing || (expectedHash !== null && expectedHash !== current.contentHash)) {
        traceBridge(this.dataDir,
          `[host] 保存冲突 ${target}：期望 ${expectedHash} 实际 ${current.contentHash}`);
        return { kind: 'conflict', currentVersion: current };
      }
    } else if (expectedHash !== null) {
      // 上游语义：带着"我读的时候它长这样"来保存，而文件已经不在了 → Missing
      return { kind: 'missing' };
    }

    const f = fs.openSync(target, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, content);
    } finally {
      fs.closeSync(f);
    }
    const saved = fs.statSync(target);
    const version = this.fileVersionAt(target, saved.size, saved.mtime);
    traceBridge(this.dataDir, `[host] 保存 ${target}（${saved.size} 字节，hash=${version.contentHash}）`);
    return { kind: 'written', version: version };
  }

  /** 另存为：保存选择器 → 写 → 回 `{path, version}`（取消则 null）。 */
  private async runSaveExternalSqlFile(argsJson: string): Promise<ESObject> {
    const args = JSON.parse(argsJson) as Array<Object>;
    const defaultName = this.argString(args, 0, 'defaultFileName');
    const content = this.argString(args, 1, 'content');
    const filterExt = this.argStringOrNull(args, 2);
    if (this.context === undefined) {
      throw new Error('宿主 context 未就绪，无法起保存选择器');
    }
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [defaultName];
    if (filterExt !== null && filterExt.trim().length > 0) {
      options.fileSuffixChoices = [filterExt.trim()];
    }
    const uris = await new picker.DocumentViewPicker(this.context).save(options);
    if (uris === undefined || uris.length === 0) {
      // 取消不是错误 —— 上游回 None，前端据此什么都不做
      traceBridge(this.dataDir, '[host] 另存为：用户取消');
      return null;
    }
    const uri = uris[0];
    const f = fs.openSync(uri, fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, content);
    } finally {
      fs.closeSync(f);
    }

    // 回给前端的**优先是真实路径**：它会显示出来，也会作为下一次保存的目标。
    let readable = '';
    try {
      const parsed = new fileUri.FileUri(uri);
      if (parsed.path.length > 0) {
        readable = parsed.path;
      }
    } catch (error) {
      traceBridge(this.dataDir, `[host] 另存为：URI 转路径失败，按 URI 返回：${String(error)}`);
    }
    const path = readable.length > 0 ? readable : uri;
    this.uriToPath.set(path, path);

    let version: ExternalSqlFileVersion;
    try {
      const st = fs.statSync(uri);
      version = this.fileVersionAt(uri, st.size, st.mtime);
    } catch (error) {
      const st2 = fs.statSync(path);
      version = this.fileVersionAt(path, st2.size, st2.mtime);
    }
    traceBridge(this.dataDir, `[host] 另存为落盘 ${path}（${version.sizeBytes} 字节）`);
    return { path: path, version: version };
  }

  // -------------------------------------------------------------------------
  // 管理类能力：create / rename / delete
  //
  // 语义逐条对齐 `dbx/src-tauri/src/commands/list_sql_files.rs`：
  //   · 文件名校验：非空、不是 . / ..、不含路径分隔符；create 还要求以小写 `.sql` 结尾且长度 > 4
  //   · create：**create_new**（已存在就报错，不覆盖）
  //   · rename：目标已存在且不是同一个文件 → 报错；返回"原父目录 + 新名"（保持前端树里的路径形态）
  //   · delete：只删文件
  //   · 三者都要求目标在**已打开的根目录之内**（上游用 canonicalize 比对；
  //     我们没有 realpath，改用字符串前缀比对 —— 路径本来就是我们自己拼的，够用且能挡住越界）
  // -------------------------------------------------------------------------

  /** 校验文件名（对齐上游 validate_file_name / validate_sql_file_name）。 */
  private validateFileName(raw: string, requireSql: boolean): string {
    const name = raw.trim();
    if (name.length === 0 || name === '.' || name === '..'
      || name.includes('/') || name.includes('\\')) {
      throw new Error('文件名不能包含路径');
    }
    if (requireSql) {
      if (!name.toLowerCase().endsWith('.sql') || name.length <= 4) {
        throw new Error('这里只能管理 .sql 文件');
      }
    }
    return name;
  }

  /**
   * 目标必须在已打开的根目录之内。
   *
   * ⚠️ **相等也算通过** —— 对齐 Rust 的 `Path::starts_with`（它对相等返回 true）。
   *    create 时"目录就是根目录"是完全合法的用法，写成 `startsWith(root + '/')` 会把它误判越界
   *    （实测踩过：自检里 `create(root, root, 'made.sql')` 报「目标在已打开的根目录之外」）。
   */
  private ensureInsideRoot(rootPath: string, target: string): void {
    const root = rootPath.endsWith('/') && rootPath.length > 1
      ? rootPath.slice(0, rootPath.length - 1) : rootPath;
    const normalized = target.endsWith('/') && target.length > 1
      ? target.slice(0, target.length - 1) : target;
    if (normalized !== root && !normalized.startsWith(`${root}/`)) {
      throw new Error('目标在已打开的根目录之外');
    }
  }

  private parentOf(p: string): string {
    const index = p.lastIndexOf('/');
    return index <= 0 ? '' : p.substring(0, index);
  }

  /**
   * 存在性判断。
   *
   * ⚠️ **必须读 `accessSync` 的返回值**：它的签名是 `accessSync(path): boolean` ——
   *    路径不存在时**返回 false，不抛错**。我一开始写成"能调用就 return true"，
   *    于是 exists() 恒为真：create 报"已存在同名文件"、rename 报"目标已存在"，
   *    而且是在一个刚建出来的空目录里报的 —— 正是靠自检的数步骤日志才定位到
   *    （见文档 §11.7）。
   */
  private exists(p: string): boolean {
    try {
      return fs.accessSync(p);
    } catch (error) {
      return false;
    }
  }

  // -------------------------------------------------------------------------
  // 文件夹级操作（2026-10-31 新增）
  //
  // 为什么补这三个：上游把「SQL 文件树里的新建/重命名/删除文件夹」做成了独立的
  // Tauri command（createSqlFolderInFolder / rename / delete），而宿主桥之前只有
  // **文件**级的三件套，于是前端撞到
  // 「新建文件夹失败：Managing SQL folders is only available in the desktop app」。
  // 路径校验与文件级完全一致（probeReadableDir + ensureInsideRoot + validateFileName），
  // 只是最后一步把 openSync 换成 mkdirSync / renameSync / rmdirSync。
  // -------------------------------------------------------------------------
  private createSqlFolderInFolderImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const rootPath = this.argString(args, 0, 'rootPath');
    const directoryPath = this.argString(args, 1, 'directoryPath');
    const folderName = this.validateFileName(this.argString(args, 2, 'folderName'), false);
    const root = this.probeReadableDir(rootPath);
    const dir = this.probeReadableDir(directoryPath);
    this.ensureInsideRoot(root, dir);
    const target = joinPath(dir, folderName);
    if (this.exists(target)) {
      throw new Error(`已存在同名文件夹：${folderName}`);
    }
    fs.mkdirSync(target);
    traceBridge(this.dataDir, `[host] 新建 SQL 文件夹 ${target}`);
    return target;
  }

  private renameSqlFolderInFolderImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const rootPath = this.argString(args, 0, 'rootPath');
    const folderPath = this.argString(args, 1, 'folderPath');
    const folderName = this.validateFileName(this.argString(args, 2, 'folderName'), false);
    const root = this.probeReadableDir(rootPath);
    const folder = this.probeReadableDir(folderPath);
    this.ensureInsideRoot(root, folder);
    const parent = folder.slice(0, folder.lastIndexOf('/'));
    const target = joinPath(parent.length > 0 ? parent : root, folderName);
    if (this.exists(target)) {
      throw new Error(`已存在同名文件夹：${folderName}`);
    }
    fs.renameSync(folder, target);
    traceBridge(this.dataDir, `[host] 重命名 SQL 文件夹 ${folder} -> ${target}`);
    return target;
  }

  private deleteSqlFolderInFolderImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const rootPath = this.argString(args, 0, 'rootPath');
    const folderPath = this.argString(args, 1, 'folderPath');
    const root = this.probeReadableDir(rootPath);
    const folder = this.probeReadableDir(folderPath);
    this.ensureInsideRoot(root, folder);
    if (folder === root) {
      throw new Error('不能删除根目录');
    }
    // 用 rmdirSync 而不是递归删除：非空目录会失败，这比"手滑删掉一堆 .sql"安全。
    fs.rmdirSync(folder);
    traceBridge(this.dataDir, `[host] 删除 SQL 文件夹 ${folder}`);
    return null;
  }

  // -------------------------------------------------------------------------
  // 背景图 4 件套 + SQLite 判断 + 备份文件删除（2026-11-01 新增）
  //
  // 对齐 src-tauri/src/commands/background_image.rs 与 fs_open.rs 的语义：
  //   · 背景图只落在 <dataDir>/background-image.<ext>，stored_path 必须命中这一族
  //     （上游 is_background_image_path 的守卫，防"损坏的配置删掉任意文件"）
  //   · read 返回 **base64 字符串**（不是 data URL），前端自己拼 mime
  //   · isSqliteDatabaseFile 读头部 16 字节，比对 "SQLite format 3"
  //   · deleteDatabaseBackupFiles 的每个路径必须落在 allowedRoots 之内，否则**跳过**
  //     （上游语义：一个失效目标不能挡住其余清理）
  // -------------------------------------------------------------------------
  private assertBackgroundImagePath(storedPath: string): string {
    const p = storedPath.trim();
    if (p.length === 0) {
      throw new Error('背景图路径为空');
    }
    const slash = p.lastIndexOf('/');
    const name = slash >= 0 ? p.slice(slash + 1) : p;
    if (!name.startsWith('background-image.')) {
      throw new Error('拒绝操作非背景图路径');
    }
    return p;
  }

  private async saveBackgroundImageAsync(argsJson: string): Promise<ESObject> {
    const args = JSON.parse(argsJson) as Array<Object>;
    const sourcePath = this.argString(args, 0, 'sourcePath');
    const dot = sourcePath.lastIndexOf('.');
    const ext = dot >= 0 ? sourcePath.slice(dot + 1).toLowerCase() : '';
    const slash = sourcePath.lastIndexOf('/');
    const fileName = slash >= 0 ? sourcePath.slice(slash + 1) : sourcePath;

    // HEIC / HEIF（iPhone 默认格式、鸿蒙相册常见）：必须先转成 PNG。
    // ArkWeb 是 Chromium 内核，不解 HEIF —— 原样存进去页面只会显示白块。
    if (ext === 'heic' || ext === 'heif') {
      const pngTarget = `${this.dataDir}/background-image.png`;
      const source = image.createImageSource(sourcePath);
      if (source === undefined) {
        throw new Error(`无法读取 ${ext.toUpperCase()} 图片`);
      }
      try {
        const pixelMap = source.createPixelMapSync();
        try {
          const packer = image.createImagePacker();
          const buf = await packer.packing(pixelMap, { format: 'image/png', quality: 100 });
          const fd = fs.openSync(pngTarget,
            fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          try {
            fs.writeSync(fd.fd, buf);
          } finally {
            fs.closeSync(fd);
          }
        } finally {
          pixelMap.release();
        }
      } finally {
        source.release();
      }
      traceBridge(this.dataDir, `[host] ${ext.toUpperCase()} 转 PNG 存为背景图 ${pngTarget}`);
      return { storedPath: pngTarget, fileName: fileName };
    }

    const allowed = ext === 'png' || ext === 'jpg' || ext === 'jpeg'
      || ext === 'webp' || ext === 'gif' || ext === 'bmp';
    if (!allowed) {
      throw new Error(`不支持的图片格式：${ext.length > 0 ? ext : '(无扩展名)'}`);
    }
    const target = `${this.dataDir}/background-image.${ext}`;
    fs.copyFileSync(sourcePath, target);
    traceBridge(this.dataDir, `[host] 保存背景图 ${target}`);
    // 🔴 键名必须是 **camelCase**：前端 `BackgroundImageInfo` 是 `{ storedPath, fileName }`
    //    （http.ts:2752），读的是 `info.storedPath`。这里原先返回 `stored_path` /
    //    `file_name`，前端取到 undefined → 文件其实复制成功了、界面却毫无反应
    //    （2026-11-11 用户报「选择后没反应」）。
    return { storedPath: target, fileName: fileName };
  }

  private clearBackgroundImageImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const target = this.assertBackgroundImagePath(this.argString(args, 0, 'storedPath'));
    if (fs.accessSync(target)) {
      fs.unlinkSync(target);
    }
    traceBridge(this.dataDir, `[host] 清除背景图 ${target}`);
    return null;
  }

  private readBackgroundImageImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const target = this.assertBackgroundImagePath(this.argString(args, 0, 'storedPath'));
    const stat = fs.statSync(target);
    const buffer = new ArrayBuffer(stat.size);
    const file = fs.openSync(target, fs.OpenMode.READ_ONLY);
    try {
      fs.readSync(file.fd, buffer);
    } finally {
      fs.closeSync(file);
    }
    const helper = new util.Base64Helper();
    return helper.encodeToStringSync(new Uint8Array(buffer));
  }

  private checkBackgroundImageImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const raw = this.argString(args, 0, 'storedPath');
    try {
      const target = this.assertBackgroundImagePath(raw);
      return fs.accessSync(target);
    } catch (error) {
      return false;
    }
  }

  private isSqliteDatabaseFileImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const path = this.argString(args, 0, 'path');
    try {
      const stat = fs.statSync(path);
      if (stat.size < 16) {
        return false;
      }
      const buffer = new ArrayBuffer(16);
      const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        fs.readSync(file.fd, buffer);
      } finally {
        fs.closeSync(file);
      }
      const bytes = new Uint8Array(buffer);
      const magic = 'SQLite format 3';
      for (let i = 0; i < magic.length; i++) {
        if (bytes[i] !== magic.charCodeAt(i)) {
          return false;
        }
      }
      return true;
    } catch (error) {
      return false;
    }
  }

  private deleteDatabaseBackupFilesImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const paths = this.argStringArray(args, 0, 'paths');
    const roots = this.argStringArray(args, 1, 'allowedRoots');
    let deleted = 0;
    for (let i = 0; i < paths.length; i++) {
      const trimmed = paths[i].trim();
      if (trimmed.length === 0) {
        continue;
      }
      let allowed = false;
      for (let j = 0; j < roots.length; j++) {
        const root = roots[j].trim();
        if (root.length === 0) {
          continue;
        }
        const prefix = root.endsWith('/') ? root : `${root}/`;
        if (trimmed === root || trimmed.startsWith(prefix)) {
          allowed = true;
          break;
        }
      }
      if (!allowed) {
        continue;
      }
      try {
        if (fs.accessSync(trimmed)) {
          fs.unlinkSync(trimmed);
          deleted += 1;
        }
      } catch (error) {
        traceBridge(this.dataDir, `[host] 删除备份失败 ${trimmed}：${String(error)}`);
      }
    }
    traceBridge(this.dataDir, `[host] 删除备份文件 ${deleted}/${paths.length}`);
    return deleted;
  }

  // -------------------------------------------------------------------------
  // SQL 目录同步（2026-11-02 新增，对应 Tauri 的 sync_saved_sql_directory）
  //
  // 纯文件写入：把 entries 按 folderName 分组写到 targetDir 下。
  // 上游签名：
  //   SavedSqlSyncRequest { target_dir: String, entries: Vec<SavedSqlSyncEntry> }
  //   SavedSqlSyncEntry   { folder_name: Option<String>, file_name: String, sql: String }
  // 前端传的是 camelCase（targetDir / folderName / fileName / sql）。
  // -------------------------------------------------------------------------
  private syncSavedSqlDirectoryImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const request = args[0] as SyncSqlRequest;
    if (request === undefined || request === null) {
      throw new Error('缺少 request 参数');
    }
    const targetDir = request.targetDir.trim();
    if (targetDir.length === 0) {
      throw new Error('目标目录为空');
    }
    const entries = request.entries;
    if (entries === undefined || entries === null) {
      throw new Error('缺少 entries');
    }
    fs.mkdirSync(targetDir, true);
    let written = 0;
    for (let i = 0; i < entries.length; i++) {
      const e = entries[i];
      const fileName = e.fileName;
      const folder = e.folderName === undefined ? '' : e.folderName;
      const dir = folder.length > 0 ? `${targetDir}/${folder}` : targetDir;
      if (folder.length > 0) {
        fs.mkdirSync(dir, true);
      }
      const target = `${dir}/${fileName}`;
      const file = fs.openSync(target,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, e.sql);
      } finally {
        fs.closeSync(file);
      }
      written += 1;
    }
    traceBridge(this.dataDir, `[host] SQL 目录同步 target=${targetDir} 写入=${written}/${entries.length}`);
    return null;
  }

  private createSqlFileInFolderImpl(argsJson: string): ESObject {    const args = JSON.parse(argsJson) as Array<Object>;
    const rootPath = this.argString(args, 0, 'rootPath');
    const directoryPath = this.argString(args, 1, 'directoryPath');
    const fileName = this.validateFileName(this.argString(args, 2, 'fileName'), true);
    const root = this.probeReadableDir(rootPath);
    const dir = this.probeReadableDir(directoryPath);
    this.ensureInsideRoot(root, dir);
    const target = joinPath(dir, fileName);
    // 对齐上游的 create_new 语义：已存在就报错，**不覆盖**
    if (this.exists(target)) {
      throw new Error(`已存在同名文件：${fileName}`);
    }
    const f = fs.openSync(target,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.closeSync(f);
    traceBridge(this.dataDir, `[host] 新建 SQL 文件 ${target}`);
    return target;
  }

  private renameSqlFileInFolderImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const rootPath = this.argString(args, 0, 'rootPath');
    const filePath = this.argString(args, 1, 'filePath');
    const fileName = this.validateFileName(this.argString(args, 2, 'fileName'), false);
    const root = this.probeReadableDir(rootPath);
    const file = this.probeReadableFile(filePath);
    this.ensureInsideRoot(root, file);
    const target = joinPath(this.parentOf(file), fileName);
    if (target !== file && this.exists(target)) {
      throw new Error(`已存在同名文件：${fileName}`);
    }
    fs.renameSync(file, target);
    // 返回"原路径形态的父目录 + 新名"，与上游一致（前端拿它当新的 tree 身份）
    const display = joinPath(this.parentOf(filePath), fileName);
    traceBridge(this.dataDir, `[host] 重命名 ${file} → ${target}（回给前端 ${display}）`);
    return display;
  }

  // ---------------------------------------------------------------------------
  // Tauri 插件垫片（path / fs）
  //
  // 为什么不透传上游 API 名：这三条不是 DBX 自己的 API，而是 **Tauri 插件**的能力
  // （`plugin:path|join` / `plugin:fs|mkdir` / `plugin:fs|write_text_file`）。
  // 前端产物里的 `path-*.js` 与 `dist-js-*.js` 只是它们的薄包装 —— 在 web 宿主里
  // 每个方法都会走 core 的 invoke 然后失败。SQL 库的「导出到文件夹」整条链
  // （拼路径 → 建目录 → 写文件）就建在这三条之上，所以必须补上。
  //
  // 只补了这两个 fs 方法：fs 插件里其余 20 多个走 FileHandle/rid 那套
  // （open 拿句柄再 read/write），宿主侧要模拟句柄，复杂度高一个量级。
  // ---------------------------------------------------------------------------

  /**
   * 路径拼接，对齐 `@tauri-apps/api/path` 的 `join`（POSIX 语义）。
   *
   * 实测确认它**不是纯 JS** —— 垫片里是 `e('plugin:path|join', {paths})`，
   * 也一样要过 Tauri IPC。语义：跳过空串；首段保留其绝对性并去掉尾部多余斜杠；
   * 其余段去掉两侧斜杠。
   */
  private joinPathsImpl(argsJson: string): ESObject {
    const parts = JSON.parse(argsJson) as Array<Object>;
    const kept: Array<string> = [];
    for (let i = 0; i < parts.length; i++) {
      const v = parts[i];
      if (typeof v !== 'string' || v.length === 0) {
        continue;
      }
      const seg = kept.length === 0
        ? v.replace(/\/+$/, '')
        : v.replace(/^\/+/, '').replace(/\/+$/, '');
      if (seg.length > 0) {
        kept.push(seg);
      }
    }
    if (kept.length === 0) {
      return '';
    }
    let out = kept[0];
    for (let i = 1; i < kept.length; i++) {
      out = `${out}/${kept[i]}`;
    }
    return out;
  }

  /** 建目录。前端传 `{recursive:true}`（JSON 文本）时递归创建；已存在不算失败。 */
  private makeDirectoryImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const target = this.toLocalPath(this.argString(args, 0, 'path'));
    const optsJson = this.argStringOrNull(args, 1);
    // 前端用的是 JSON.stringify({recursive:true})（无空格）；为一个字段不值得引入 Record
    const recursive = optsJson !== null && optsJson.indexOf('"recursive":true') >= 0;
    try {
      if (recursive) {
        fs.mkdirSync(target, true);
      } else {
        fs.mkdirSync(target);
      }
      traceBridge(this.dataDir, `[host] 建目录 ${target}（recursive=${recursive}）`);
    } catch (error) {
      // 已存在不算错（Tauri 的 mkdir 在 recursive 下同样幂等）
      if (!this.exists(target)) {
        throw error as Error;
      }
    }
    return null;
  }

  /** 写文本文件（Tauri 的 `writeTextFile`）。父目录不在时补建 —— 别赌上游调用顺序。 */
  // ---------------------------------------------------------------------
  // plugin-fs 补齐的实现（2026-11-07）
  //
  // 为什么有些做不到：Tauri 的 open() 拿到 rid 后，read(rid, buf) 是**把数据写进
  // 调用方传的 Uint8Array**。本桥是「同步调用 + JSON 信封」，没法回写 JS 侧对象，
  // 所以 read / read_text_file_lines* 结构性不支持；watch 需要长连事件流，同理。
  // 其余命令都是「给参数、拿结果」，全部可实现。
  // ---------------------------------------------------------------------
  private fsFds: Map<number, number> = new Map();
  private fsPaths: Map<number, string> = new Map();
  private fsOffsets: Map<number, number> = new Map();
  private fsNextRid: number = 1;

  private fsLocal(args: Array<Object>, i: number, name: string): string {
    return this.toLocalPath(this.argString(args, i, name));
  }

  private fsInfo(st: fs.Stat): ESObject {
    return {
      size: st.size,
      mtime: Math.round(st.mtime) * 1000,
      atime: Math.round(st.atime) * 1000,
      birthtime: Math.round(st.mtime) * 1000,
      isFile: st.isFile(),
      isDirectory: st.isDirectory(),
      isSymlink: false,
      readonly: false
    };
  }

  private fsBuffer(data: ESObject): ArrayBuffer {
    if (typeof data === 'string') {
      const str = data as string;
      const b0 = new ArrayBuffer(str.length);
      const u0 = new Uint8Array(b0);
      for (let i = 0; i < str.length; i++) { u0[i] = str.charCodeAt(i) & 0xff; }
      return b0;
    }
    const arr = data as Array<number>;
    const n = (arr === null || arr === undefined) ? 0 : arr.length;
    const b = new ArrayBuffer(n);
    const u = new Uint8Array(b);
    for (let i = 0; i < n; i++) { u[i] = arr[i] & 0xff; }
    return b;
  }

  private fsRid(args: Array<Object>, i: number): number {
    const v = this.argNumberOrNull(args, i);
    if (v === null) { throw new Error('缺少 rid'); }
    return v;
  }

  private fsFd(rid: number): number {
    const fd = this.fsFds.get(rid);
    if (fd === undefined) { throw new Error('无效的文件句柄 rid=' + rid); }
    return fd;
  }

  private fsPathOf(rid: number): string {
    const pth = this.fsPaths.get(rid);
    if (pth === undefined) { throw new Error('无效的文件句柄 rid=' + rid); }
    return pth;
  }

  private pathExistsImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    return this.exists(this.fsLocal(args, 0, 'path'));
  }

  private readDirImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const dir = this.fsLocal(args, 0, 'path');
    const names = fs.listFileSync(dir);
    const out: Array<ESObject> = [];
    for (let i = 0; i < names.length; i++) {
      const name = names[i];
      let isDir = false;
      let isFile = false;
      try {
        const st = fs.statSync(dir + '/' + name);
        isDir = st.isDirectory();
        isFile = st.isFile();
      } catch (e) {
        // 读不到元数据就按"都不是"报，别让一个坏条目拖垮整个目录
      }
      out.push({ name: name, isFile: isFile, isDirectory: isDir, isSymlink: false });
    }
    return out;
  }

  private removeImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const target = this.fsLocal(args, 0, 'path');
    const st = fs.statSync(target);
    if (st.isDirectory()) {
      fs.rmdirSync(target);
    } else {
      fs.unlinkSync(target);
    }
    return null;
  }

  private renameImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    fs.renameSync(this.fsLocal(args, 0, 'oldPath'), this.fsLocal(args, 1, 'newPath'));
    return null;
  }

  private copyFileImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    fs.copyFileSync(this.fsLocal(args, 0, 'fromPath'), this.fsLocal(args, 1, 'toPath'));
    return null;
  }

  private sizeImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    return fs.statSync(this.fsLocal(args, 0, 'path')).size;
  }

  private statImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    return this.fsInfo(fs.statSync(this.fsLocal(args, 0, 'path')));
  }

  private createImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const target = this.fsLocal(args, 0, 'path');
    const parent = this.parentOf(target);
    if (parent.length > 0 && !this.exists(parent)) {
      try { fs.mkdirSync(parent, true); } catch (e) { }
    }
    const f = fs.openSync(target,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    const rid = this.fsNextRid++;
    this.fsFds.set(rid, f.fd);
    this.fsPaths.set(rid, target);
    this.fsOffsets.set(rid, 0);
    return rid;
  }

  private openImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const target = this.fsLocal(args, 0, 'path');
    const f = fs.openSync(target, fs.OpenMode.READ_WRITE);
    const rid = this.fsNextRid++;
    this.fsFds.set(rid, f.fd);
    this.fsPaths.set(rid, target);
    this.fsOffsets.set(rid, 0);
    return rid;
  }

  private writeImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const fd = this.fsFd(this.fsRid(args, 0));
    return fs.writeSync(fd, this.fsBuffer(args[1]));
  }

  private seekImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const rid = this.fsRid(args, 0);
    this.fsFd(rid);
    const raw = this.argNumberOrNull(args, 1);
    const offset = (raw === null) ? 0 : raw;
    this.fsOffsets.set(rid, offset);
    return offset;
  }

  private fstatImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    // ArkTS 的 fileIo 没有 fstatSync，句柄对应的路径我们记着，直接 stat
    return this.fsInfo(fs.statSync(this.fsPathOf(this.fsRid(args, 0))));
  }

  private truncateImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const target = this.fsLocal(args, 0, 'path');
    const raw = this.argNumberOrNull(args, 1);
    fs.truncateSync(target, (raw === null) ? 0 : raw);
    return null;
  }

  private ftruncateImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    // 同理：没有 ftruncateSync，按路径截断
    const target = this.fsPathOf(this.fsRid(args, 0));
    const raw = this.argNumberOrNull(args, 1);
    fs.truncateSync(target, (raw === null) ? 0 : raw);
    return null;
  }

  private writeTextFileImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const target = this.toLocalPath(this.argString(args, 0, 'path'));
    const content = this.argString(args, 1, 'contents');
    const parent = this.parentOf(target);
    if (parent.length > 0 && !this.exists(parent)) {
      try {
        fs.mkdirSync(parent, true);
      } catch (error) {
        // 建不出来就交给下面写文件时报错（那里会给出真正的 errno）
      }
    }
    const f = fs.openSync(target,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, content);
    } finally {
      fs.closeSync(f);
    }
    traceBridge(this.dataDir, `[host] 写文件 ${target} 长度=${content.length}`);
    return null;
  }

  /** 把前端交回来的路径归一化成可用的本地路径（`file://` 形态 → 真实路径）。 */
  private toLocalPath(raw: string): string {
    if (!raw.startsWith('file://')) {
      return raw;
    }
    try {
      const parsed = new fileUri.FileUri(raw);
      if (parsed.path.length > 0) {
        return parsed.path;
      }
    } catch (error) {
      traceBridge(this.dataDir, `[host] 路径归一化失败，按原串处理：${String(error)}`);
    }
    return raw;
  }

  /**
   * 把后端生成的导出文件下载到用户选定的位置。
   *
   * 为什么需要它：Tauri 版导出完成后的落盘是
   *   `let a=document.createElement('a'); a.href=d('/api/export/table/download/'+id); a.click()`
   * —— **依赖浏览器下载**（后端回 `Content-Disposition: attachment`）。
   * 而 ArkWeb 不处理 `onDownloadStart` 的话，这次点击**什么都不会发生**：
   * 现象就是"导出进度跑完了，文件却没出现"。
   *
   * 所以这一公里由宿主接管：HTTP 拉取 → 系统保存选择器选位置 → 写盘。
   * 文件名**不让前端猜**：后端回了 Content-Disposition，从那里取
   * （导出格式有 csv/xlsx/json/markdown/sql/txt 多种，前端推不出来）。
   */
  /**
   * A/B 探针（临时）：收到 id 立刻用 runJavaScript 回填。
   * 用来量「回填那一趟」的单价 —— 这正是 v22 每次调用都比 v23 多出来的成本。
   * 刻意不记日志：日志落盘本身会成为测量的一部分，污染结果。
   */
  echoPush(id: number): void {
    const controller = this.controller;
    if (controller === undefined) {
      return;
    }
    const script = `window.__DBX_HARMONY__.__ab(${id})`;
    try {
      controller.runJavaScript(script).then((): void => {
        // 空实现
      }).catch((): void => {
        // 空实现
      });
    } catch (error) {
      // 空实现
    }
  }

  /**
   * 页面发起下载时的承接方（`Web().onDownloadStart`，见 Index.ets）。
   *
   * 🔴 为什么必须有：dbx 产物里的导出是 `createElement('a') + a.download + a.click()`，
   *    那是**浏览器下载管理器**的语义。ArkWeb 没有下载管理器 —— 不接这个回调，
   *    下载被静默丢弃：用户点「导出」没反应、控制台也不报错。
   *    2026-12-08 用户反馈「无法导出任何内容」就是这条通路断着（桥里 exportDownload
   *    一直在，但**没有人调用它**：产物早已不再硬编码这个名字，patch.mjs 那套
   *    「把 <a> 点击改成宿主调用」的产物补丁 2026-11-01 已废弃）。
   *
   * 两类来源分开走：
   *   · http(s) / 相对路径（后端 `/api/export/...` 生成的文件）→ 这里直接拉取 + 保存框写盘
   *   · blob: / data:（前端内存里拼的 CSV/JSON/XLSX）→ 宿主进程取不到页面内的 blob，
   *     交给注入脚本的 `<a download>` 拦截转 base64，走 exportBlob
   */
  handleDownloadStart(url: string): void {
    if (url === undefined || url.length === 0) {
      return;
    }
    // hilog 同步打一份：trace 文件在应用沙箱里，排查时取不到（导出类问题只能靠这个）
    hilog.info(0x0000, 'dbx-export', '下载回调 url=%{public}s', url.slice(0, 120));
    if (url.startsWith('blob:') || url.startsWith('data:')) {
      // 只在页面侧处理；这里留痕，避免「两个入口都做一半」时无从判断
      traceBridge(this.dataDir, `[host] 下载回调 ${url.slice(0, 16)}…（页面侧转存）`);
      return;
    }
    if (this.context === undefined) {
      traceBridge(this.dataDir, '[host] 下载回调忽略：宿主 context 未就绪');
      return;
    }
    traceBridge(this.dataDir, `[host] 下载回调 → 走导出落盘：${url}`);
    this.runExportDownload(url).then((): void => {
      // 落盘路径与字节数在 savePayload 里记
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 下载落盘失败：${String(error)}`);
    });
  }

  exportDownload(rawUrl: string): void {
    if (rawUrl === undefined || rawUrl.length === 0) {
      // 空 url 直接拒 —— 顺带让注入脚本能**无副作用地**验证"这个具名方法真的挂上了"
      //（不然只能靠真点一次导出，而那要弹保存框）。
      traceBridge(this.dataDir, '[host] exportDownload 收到空 url，已忽略（可达性探针）');
      return;
    }
    if (this.context === undefined) {
      traceBridge(this.dataDir, '[host] exportDownload 忽略：宿主 context 未就绪');
      return;
    }
    this.runExportDownload(rawUrl).then((): void => {
      // 正常路径的日志在 runExportDownload 里（含落盘路径与字节数）
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 导出落盘失败：${String(error)}`);
    });
  }

  /**
   * 导出的真实流程：HTTP 拉取 → 保存选择器 → 写盘。
   *
   * 拆出来是为了让两个入口共用：同步 fire-and-forget 的 `exportDownload`，
   * 以及回填通道的 `downloadExport`（保留作兜底）。
   */
  private async runExportDownload(rawUrl: string): Promise<string> {
    const url = rawUrl.startsWith('http') ? rawUrl : this.absoluteUrl(rawUrl);
    const got = await this.fetchExport(url, null);
    return this.savePayload(got.fileName, got.body);
  }

  /**
   * 「保存选择器 → 写盘」公共段：`exportDownload`（http 拉取）与
   * `exportBlob`（前端 Blob 转 base64 送来）共用。
   */
  private async savePayload(fileName: string, body: ArrayBuffer): Promise<string> {
    if (this.context === undefined) {
      throw new Error('宿主 context 未就绪，无法起保存选择器');
    }
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [fileName];
    traceBridge(this.dataDir,
      `[host] 请求 save() fileName=${fileName} bytes=${body.byteLength}`);
    const viewPicker = new picker.DocumentViewPicker(this.context);
    let uris: Array<string> = [];
    try {
      uris = await viewPicker.save(options);
    } catch (pickerError) {
      // save() 自己报错（如 1400001）和 resolve 空数组是两种病，分开记
      const pe = pickerError as BusinessError;
      traceBridge(this.dataDir,
        `[host] save() 抛错 code=${pe.code} message=${pe.message}`);
      // ArkTS 不允许 throw 任意类型，转成 Error 保留现场
      throw new Error(`保存选择器报错 code=${pe.code} ${pe.message}`);
    }
    traceBridge(this.dataDir,
      `[host] save() 返回 ${uris === undefined ? 'undefined' : `length=${uris.length}`}`);
    if (uris === undefined || uris.length === 0) {
      throw new Error('用户取消了保存');
    }
    const target = uris[0];
    // picker 返回的 uri 带临时授权，可直接写
    const f = fs.openSync(target, fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    let bytes = 0;
    try {
      bytes = fs.writeSync(f.fd, body);
    } finally {
      fs.closeSync(f);
    }
    traceBridge(this.dataDir,
      `[host] 导出落盘 ${target}（${fileName}，${bytes} B）`);
    hilog.info(0x0000, 'dbx-export', '落盘成功 %{public}s（%{public}s，%{public}d B）',
      target, fileName, bytes);
    return JSON.stringify({ path: target, fileName: fileName, bytes: bytes });
  }

  /**
   * 前端**内存生成**的导出内容（查询结果 JSON/Markdown/CSV/XLSX 走
   * `Blob + <a download>`，浏览器有下载管理器兜着，ArkWeb 没有 —— 点了无声无息）。
   * 前端补丁把这类 Blob 拦下来转 base64 送到这里，落盘走与 exportDownload
   * 同一条 savePayload（保存选择器 + 写盘）。
   */
  exportBlob(fileName: string, base64: string): void {
    if (fileName === undefined || fileName.length === 0) {
      // 两个都空 = 可达性探针（注入脚本用它无副作用地验方法已挂载）
      traceBridge(this.dataDir, '[host] exportBlob 收到空文件名，已忽略（可达性探针）');
      return;
    }
    if (this.context === undefined) {
      traceBridge(this.dataDir, '[host] exportBlob 忽略：宿主 context 未就绪');
      return;
    }
    try {
      // 文件名在、内容空 = 合法的**空导出一份**（0 字节）——也要弹保存框，
      // 不能当探针吞掉（空表/空结果集就是这个形状）。
      const b64 = (base64 === undefined) ? '' : base64;
      const bytes = b64.length === 0
        ? new Uint8Array(0)
        : new util.Base64Helper().decodeSync(b64);
      const body = bytes.buffer.slice(bytes.byteOffset,
        bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
      this.savePayload(fileName, body).then((): void => {
        // 落盘路径在 savePayload 里记
      }).catch((error: Object): void => {
        traceBridge(this.dataDir, `[host] Blob 导出落盘失败：${String(error)}`);
      });
    } catch (error) {
      traceBridge(this.dataDir, `[host] exportBlob base64 解码失败：${String(error)}`);
    }
  }

  // ── 设置镜像（对应同业 demo 的「原生 Preferences + document-start 注入恢复」）──
  //
  // 为什么需要第二道保险：前端设置存在浏览器存储（localStorage/IndexedDB），而
  // 浏览器存储**按 origin（含端口）分区** —— 端口一变就等于换了用户。我们已用
  // 固定端口（PINNED_PORTS）解决主路径，但三种情况仍会退化：
  //   ① 三个固定端口都被占 → 退回系统随机端口；
  //   ② 将来调整 PINNED_PORTS；
  //   ③ 多实例并存。
  // 镜像与 origin 无关：注入脚本在 document-start **把镜像回灌进 localStorage**，
  // 并给 setItem/removeItem 挂上镜像写入 —— 前端代码零改动（不用改产物）。
  //
  // 存成 `<dataDir>/prefs-mirror.json` 而不是 Preferences：量小、好排查（能直接 cat），
  // 且与前端"文件即真相"的排障习惯一致。

  /** 镜像文件路径。 */
  private prefsMirrorPath(): string {
    return `${this.dataDir}/prefs-mirror.json`;
  }

  private readPrefsMirror(): Record<string, string> {
    const path = this.prefsMirrorPath();
    try {
      if (!fs.accessSync(path)) {
        return {};
      }
      const text = fs.readTextSync(path);
      const parsed = JSON.parse(text) as Record<string, string>;
      return parsed !== null && parsed !== undefined ? parsed : {};
    } catch (error) {
      traceBridge(this.dataDir, `[host] 读设置镜像失败：${String(error)}`);
      return {};
    }
  }

  private writePrefsMirror(map: Record<string, string>): void {
    try {
      // 没有 fs.writeTextSync；用 open(TRUNC)+write，与 traceBridge 同一套路。
      const f = fs.openSync(this.prefsMirrorPath(),
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, JSON.stringify(map));
      } finally {
        fs.closeSync(f);
      }
    } catch (error) {
      traceBridge(this.dataDir, `[host] 写设置镜像失败：${String(error)}`);
    }
  }

  /** 同步返回全量镜像 JSON（注入脚本 document-start 时调，用于回灌 localStorage）。 */
  prefsLoad(): string {
    const map = this.readPrefsMirror();
    const keys = Object.keys(map);
    traceBridge(this.dataDir, `[host] prefsLoad → ${keys.length} 个键`);
    return JSON.stringify(map);
  }

  /** 同步写入一个键（注入脚本每次 setItem 调一次；fire-and-forget，不回结果）。 */
  prefsSave(key: string, value: string): void {
    if (key === undefined || key.length === 0) {
      return;
    }
    const map = this.readPrefsMirror();
    map[key] = value === undefined ? '' : value;
    this.writePrefsMirror(map);
  }

  /** 同步删除一个键（removeItem 时调）。ArkTS 不支持 `delete` → 重建对象。 */
  prefsRemove(key: string): void {
    if (key === undefined || key.length === 0) {
      return;
    }
    const map = this.readPrefsMirror();
    const next: Record<string, string> = {};
    const keys = Object.keys(map);
    for (let i = 0; i < keys.length; i++) {
      if (keys[i] !== key) {
        next[keys[i]] = map[keys[i]];
      }
    }
    this.writePrefsMirror(next);
  }

  // ── 沉浸式三键区（窗口侧）─────────────────────────────────────────────────
  //
  // 三键由**系统自绘**（官方样式），应用只做两件事：把三键区尺寸给页面做避让、
  // 把工具栏空白区的拖动/双击最大化桥接成窗口动作（隐形标题栏已被
  // setWindowTitleMoveEnabled(false) 让出事件，不桥接就拖不动窗口）。
  //
  // rect 由 EntryAbility 写进 `<filesDir>/dbx/window-decor.json`（AppStorage 只有
  // ArkUI 侧读得到，桥拿不到），这里直接读文件。

  /** 同步返回三键区 rect（JSON）。注入脚本 document-start 时调，用来算避让宽度。 */
  windowDecor(): string {
    // 首次被问到时顺带订阅窗口的 rect 变化事件：rect 在**布局之后**才有效
    // （首帧是 0x0），页面 document-start 读到的可能是空的 —— 变化时由宿主
    // 主动推一次，页面才知道要重新避让。
    this.watchDecor();
    const path = `${this.dataDir}/window-decor.json`;
    try {
      if (!fs.accessSync(path)) {
        return '{}';
      }
      return fs.readTextSync(path);
    } catch (error) {
      traceBridge(this.dataDir, `[host] 读三键区 rect 失败：${String(error)}`);
      return '{}';
    }
  }

  /** 订阅一次三键区变化，变化时推给页面（幂等）。 */
  private watchDecor(): void {
    if (this.decorWatched || this.context === undefined) {
      return;
    }
    this.decorWatched = true;
    this.mainWindow().then((win: window.Window): void => {
      win.on('windowTitleButtonRectChange', (rect: window.TitleButtonRect): void => {
        this.pushDecor(rect);
      });
      traceBridge(this.dataDir, '[host] 已订阅三键区变化');
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 订阅三键区失败：${String(error)}`);
    });
  }

  /** 把三键区变化推给页面（页面里由注入脚本定义 __dbxApplyTitlebarReserve）。 */
  private pushDecor(rect: window.TitleButtonRect): void {
    if (this.controller === undefined) {
      return;
    }
    try {
      this.controller.runJavaScript(
        'window.__dbxApplyTitlebarReserve && window.__dbxApplyTitlebarReserve();');
      traceBridge(this.dataDir,
        `[host] 推三键区变化 width=${rect.width}vp center=${rect.top + rect.height / 2}vp`);
    } catch (error) {
      traceBridge(this.dataDir, `[host] 推三键区失败：${String(error)}`);
    }
  }

  /** 惰性拿主窗口（首次取到后缓存：同步方法 windowStatus 需要它）。 */
  private mainWindow(): Promise<window.Window> {
    if (this.cachedWin !== undefined) {
      return Promise.resolve(this.cachedWin);
    }
    return window.getLastWindow(this.context as common.Context).then((win: window.Window): window.Window => {
      this.cachedWin = win;
      return win;
    });
  }

  /**
   * 把系统避让区注入页面（2026-12-13 方案 A：手机进全屏后内容自己避让）。
   *
   * 页面侧消费：`window.__DBX_SAFE_AREA__ = { top, bottom, left, right }`（单位
   * **vp**，前端直接当 CSS px 用），变化时派发 `dbx:safe-area-changed` 事件。
   *
   * 🔴 底部导航条**必须**用 `TYPE_NAVIGATION_INDICATOR`：
   *    官方 FAQ faqs-arkui-824「如何解决获取导航栏高度失败的问题」—— `TYPE_SYSTEM`
   *    表示系统默认区域，**不包括底部导航栏**，实测 `bottomRect.height` 返回 0。
   *    换成 TYPE_NAVIGATION_INDICATOR 才是 98px / 28vp。
   *    顶部状态栏仍用 TYPE_SYSTEM 的 topRect。
   *
   * 监听 `avoidAreaChange`：锁定横屏后左右互转时避让区会变，不更新会错位。
   * 只在 phone 生效 —— 桌面/平板没有"底部白条"这个问题。
   */
  applySafeArea(): void {
    if (deviceInfo.deviceType !== 'phone') {
      return;
    }
    this.mainWindow().then((win: window.Window): void => {
      const push = (): void => {
        try {
          const sys: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
          const nav: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
          const ui: UIContext = win.getUIContext();
          // ArkTS 禁无类型对象字面量（arkts-no-untyped-obj-literals），用 class 声明。
          const area: SafeAreaInsets = new SafeAreaInsets();
          area.top = ui.px2vp(sys.topRect.height);
          area.bottom = ui.px2vp(nav.bottomRect.height);
          area.left = 0;
          area.right = 0;
          const json: string = JSON.stringify(area);
          traceBridge(this.dataDir,
            `[host] 避让区 top=${area.top} bottom=${area.bottom} vp（sys.bottom=${ui.px2vp(sys.bottomRect.height)} 应为 0）`);
          if (this.controller !== undefined) {
            this.controller.runJavaScript(
              `window.__DBX_SAFE_AREA__ = ${json};` +
              `window.dispatchEvent(new Event("dbx:safe-area-changed"));`);
          }
        } catch (error) {
          traceBridge(this.dataDir, `[host] 取避让区失败：${String(error)}`);
        }
      };
      push();
      try {
        win.on('avoidAreaChange', (): void => {
          traceBridge(this.dataDir, '[host] avoidAreaChange → 重推避让区');
          push();
        });
      } catch (error) {
        traceBridge(this.dataDir, `[host] 订阅 avoidAreaChange 失败：${String(error)}`);
      }
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 取主窗口失败（避让区）：${String(error)}`);
    });
  }

  /**
   * 开始拖动窗口。必须由前端的 pointerdown/touchdown 触发（系统要求按下态），
   * 所以我们把这个语义保留成桥方法，由注入脚本挂到 `[data-tauri-drag-region]` 上。
   */
  windowMove(): void {
    if (this.context === undefined) {
      return;
    }
    this.mainWindow().then((win: window.Window): void => {
      win.startMoving().then((): void => {
        traceBridge(this.dataDir, '[host] 开始拖动窗口');
      }).catch((error: Object): void => {
        traceBridge(this.dataDir, `[host] 拖动窗口失败：${String(error)}`);
      });
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 取主窗口失败：${String(error)}`);
    });
  }

  /**
   * 几何法判断"是否最大化"：窗口矩形覆盖 ≥95% 屏幕即视为最大化/全屏。
   * 🔴 不能用 getWindowStatus() 枚举判断 —— 实测（2026-09-19，API 26 PC）：
   *    浮动态返回 4，而枚举 MAXIMIZE=2、FULL_SCREEN=1，最大化态也拿不到 2，
   *    枚举比对恒 false → 双击永远只最大化、不还原（与系统三键行为不一致的根因）。
   */
  private isMaximizedByRect(win: window.Window): boolean {
    try {
      const rect: window.Rect = win.getWindowProperties().windowRect;
      const d: display.Display = display.getDefaultDisplaySync();
      return rect.width >= d.width * 0.95 && rect.height >= d.height * 0.95;
    } catch (error) {
      const msg: string = String(error);
      traceBridge(this.dataDir, `[host] 几何法判最大化失败：${msg}`);
      return false;
    }
  }

  /** 双击工具栏空白区 → 最大化/还原（等价系统标题栏双击行为）。 */
  windowToggleMaximize(): void {
    if (this.context === undefined) {
      return;
    }
    this.mainWindow().then((win: window.Window): void => {
      const maximized: boolean = this.isMaximizedByRect(win);
      // 🔴 maximize() 默认 FOLLOW_APP_IMMERSIVE_SETTING：本应用是沉浸式 → 最大化时系统三键被藏掉，
      //    与原生三键按钮的最大化行为不一致（韩老师实测：双击最大化后右上三键消失）。
      //    修法：① 用 EXIT_IMMERSIVE 表现形式；② 最大化后显式把三个标题键设回可见。
      const action: Promise<void> = maximized
        ? win.recover()
        : win.maximize(window.MaximizePresentation.EXIT_IMMERSIVE);
      action.then((): void => {
        if (!maximized) {
          try {
            win.setWindowTitleButtonVisible(true, true, true);
          } catch (e7) {
            // 801 不支持等场景忽略：几何法切换不受影响
          }
        }
        traceBridge(this.dataDir, `[host] 双击切换最大化：${maximized ? '还原' : '最大化'}`);
      }).catch((error: Object): void => {
        traceBridge(this.dataDir, `[host] 切换最大化失败：${String(error)}`);
      });
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 取主窗口失败：${String(error)}`);
    });
  }

  /** 同步返回窗口状态（自绘三键据此切换"最大化/还原"图标）。 */
  windowStatus(): string {
    // 没有 getLastWindowSync，所以缓存首次异步取到的主窗口：
    // 页面会轮询/在事件后调用，第一次可能拿到兜底值，之后就是真值。
    if (this.cachedWin === undefined) {
      this.mainWindow().then((): void => {
        // 取到即缓存（见 mainWindow）
      }).catch((): void => {});
      return '{"maximized":false}';
    }
    try {
      const maximized: boolean = this.isMaximizedByRect(this.cachedWin);
      return JSON.stringify({ maximized: maximized });
    } catch (error) {
      traceBridge(this.dataDir, `[host] 取窗口状态失败：${String(error)}`);
      return '{"maximized":false}';
    }
  }

  /** 最小化窗口（自绘三键）。 */
  windowMinimize(): void {
    if (this.context === undefined) {
      return;
    }
    this.mainWindow().then((win: window.Window): void => {
      win.minimize().then((): void => {
        traceBridge(this.dataDir, '[host] 窗口已最小化');
      }).catch((error: Object): void => {
        traceBridge(this.dataDir, `[host] 最小化失败：${String(error)}`);
      });
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 取主窗口失败：${String(error)}`);
    });
  }

  /** 关闭主窗口（自绘三键）。 */
  windowClose(): void {
    if (this.context === undefined) {
      return;
    }
    this.mainWindow().then((win: window.Window): void => {
      win.destroyWindow().then((): void => {
        traceBridge(this.dataDir, '[host] 主窗口已关闭');
      }).catch((error: Object): void => {
        traceBridge(this.dataDir, `[host] 关闭窗口失败：${String(error)}`);
      });
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 取主窗口失败：${String(error)}`);
    });
  }

  /**
   * 用系统浏览器打开外链（当前用途：「关于 → 开源许可」里的上游项目主页）。
   *
   * 为什么必须走宿主：ArkWeb 里点 `<a href="http…">` 是**在 Web 组件内导航**——
   * 没有地址栏、也回不到应用；带 `target=_blank` 的则触发 `onCreateWindow` 事件，
   * 宿主不接就是**点了没反应**（与 `<input type=file>` 是同一个坑）。所以注入脚本
   * 统一拦截 http(s) 链接，交到这里 `openLink` 拉系统浏览器 —— 与
   * `revealPathInFileManager` 用的是同一个 API（同业案例的 `openExternal` 亦如此）。
   */
  openExternal(url: string): void {
    if (url === undefined || url.length === 0) {
      return;
    }
    // 只放 http(s)：注入脚本属于页面侧，白名单化避免被页面拿来拉起任意 scheme
    const lower: string = url.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      traceBridge(this.dataDir, `[host] openExternal 拒绝非 http(s)：${url.slice(0, 80)}`);
      return;
    }
    if (this.context === undefined) {
      traceBridge(this.dataDir, '[host] openExternal 忽略：宿主 context 未就绪');
      return;
    }
    const abilityContext = this.context as common.UIAbilityContext;
    const options: OpenLinkOptions = { appLinkingOnly: false };
    abilityContext.openLink(url, options).then((): void => {
      traceBridge(this.dataDir, `[host] openExternal 已投递系统浏览器：${url}`);
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] openExternal 失败：${String(error)} url=${url}`);
    });
  }

  /**
   * 系统深浅色（sync）。前端「跟随系统」主题用 `prefers-color-scheme` 判断，而
   * 本 SDK 的 ArkWeb 没有 `.darkMode()` 可用 → 由注入脚本用这个值接管那段查询。
   */
  systemColorMode(): string {
    this.watchEnvironment();
    return this.systemDark ? 'dark' : 'light';
  }

  /** 订阅系统深浅色变化（幂等）：变化时推给页面，页面再走一遍主题应用 → html.dark
   *  变化 → 注入脚本观察器把结果回推给宿主设三键配色（闭环）。 */
  private watchEnvironment(): void {
    if (this.envWatched || this.context === undefined) {
      return;
    }
    this.envWatched = true;
    try {
      // 用 ArkUI 的 mediaquery 读系统深色：`(dark-mode: true)`，系统切换会回调。
      // （ApplicationContext 没有 getColorMode，能力上下文也没有 config 可读。）
      const mq: mediaquery.MediaQueryListener = mediaquery.matchMediaSync('(dark-mode: true)');
      this.systemDark = mq.matches === true;
      mq.on('change', (result: mediaquery.MediaQueryResult): void => {
        if (result.matches === this.systemDark) {
          return;
        }
        this.systemDark = result.matches;
        traceBridge(this.dataDir, `[host] 系统深浅色变化：${result.matches ? 'dark' : 'light'}`);
        this.pushSystemDark(result.matches);
      });
      traceBridge(this.dataDir,
        `[host] 已订阅系统深浅色（mediaquery），初始=${this.systemDark ? 'dark' : 'light'}`);
    } catch (error) {
      traceBridge(this.dataDir, `[host] 订阅系统深浅色失败：${String(error)}`);
    }
  }

  private pushSystemDark(isDark: boolean): void {
    if (this.controller === undefined) {
      return;
    }
    try {
      this.controller.runJavaScript(
        `window.__dbxSetSystemDark && window.__dbxSetSystemDark(${isDark ? 'true' : 'false'});`);
    } catch (error) {
      traceBridge(this.dataDir, `[host] 推系统深浅色失败：${String(error)}`);
    }
  }

  /**
   * 让系统三键的深浅色跟随**页面实际**的深浅色（自绘按钮已弃用，这里只管系统三键）。
   *
   * 为什么由页面告诉宿主，而不是宿主自己读设置：页面的 isDark 是算出来的
   * （`themeMode==='system'` 时看 `prefers-color-scheme`，自定义配色还看背景亮度），
   * 宿主照抄 `dbx-theme` 会漏掉这两种情形。注入脚本监听 `html.dark` 的变化后调这里，
   * 与页面所见完全一致。官方语义：深色模式把按钮适配成浅色，反之亦然。
   */
  setOnThemeChange(cb: ((isDark: boolean) => void) | undefined): void {
    this.onThemeChange = cb;
  }

  windowDecorDark(isDark: boolean): void {
    if (isDark === this.lastDecorDark) {
      return;   // 幂等：class 观察器可能连着报几次同值
    }
    this.lastDecorDark = isDark;
    saveLastPageDark(this.dataDir, isDark);
    if (this.onThemeChange !== undefined) {
      this.onThemeChange(isDark);
    }
    this.applyWindowBgColor(isDark);
    this.applyDecorButtonStyle(isDark);
    this.applyNavBarColor(isDark);
  }

  private applyWindowBgColor(isDark: boolean): void {
    const bgColor: string = isDark ? '#131416' : '#FFFFFF';
    this.mainWindow().then((win: window.Window): void => {
      try {
        win.setWindowBackgroundColor(bgColor);
      } catch (error) {
        traceBridge(this.dataDir, `[host] 设置窗口底色失败：${String(error)}`);
      }
    }).catch((): void => {
    });
  }

  /**
   * 手机导航条（小白条）区域配色跟随**页面实际主题**。
   *
   * 🔴 为什么不能跟系统深浅色（2026-12-13 实测踩过）：
   *    第一版在 EntryAbility 里按 `mediaquery '(dark-mode: true)'` 设，结果探针打出
   *    「导航条配色已设 #FFFFFF（浅色）」而界面是深色 —— 系统浅色 + 应用强制深色时
   *    白条依旧。页面的 isDark 是算出来的（themeMode==='system' 看 prefers-color-scheme，
   *    自定义配色还看背景亮度），只有页面自己知道。
   *    所以复用 `windowDecorDark` 这条**页面 → 宿主**的回推通道，与三键配色同源。
   *
   * 颜色取自前端 index.html 的应用背景色：深 #131416 / 浅 #FFFFFF。
   * 🔴 只设 `isNavigationBarLightIcon`，**不设** `navigationBarContentColor` ——
   *    官方 FAQ faqs-arkui-195：设了内容颜色后 isNavigationBarLightIcon 就不生效。
   *
   * 只在 phone 生效：PC/平板没有"底部白条"这个问题，且韩老师要求不干扰桌面形态。
   */
  private applyNavBarColor(isDark: boolean): void {
    if (deviceInfo.deviceType !== 'phone') {
      return;
    }
    const barColor: string = isDark ? '#131416' : '#FFFFFF';
    this.mainWindow().then((win: window.Window): void => {
      win.setWindowSystemBarProperties({
        navigationBarColor: barColor,
        isNavigationBarLightIcon: isDark
      }).then((): void => {
        traceBridge(this.dataDir, `[host] 导航条配色跟随页面：${barColor}（${isDark ? '深色' : '浅色'}）`);
      }).catch((error: BusinessError): void => {
        traceBridge(this.dataDir, `[host] 导航条配色失败：${error.code} ${error.message}`);
      });
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 取主窗口失败（导航条配色）：${String(error)}`);
    });
  }

  /** 按当前深浅色重设装饰按钮样式（度量固定取官方默认值）。 */
  private applyDecorButtonStyle(isDark: boolean): void {
    if (this.context === undefined) {
      return;
    }
    const mode: ConfigurationConstant.ColorMode = isDark
      ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
      : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
    this.mainWindow().then((win: window.Window): void => {
      win.setDecorButtonStyle({
        colorMode: mode,
        buttonBackgroundSize: DECOR_BUTTON_SIZE_VP,
        spacingBetweenButtons: DECOR_BUTTON_SPACING_VP,
        closeButtonRightMargin: DECOR_BUTTON_RIGHT_MARGIN_VP,
      });
      traceBridge(this.dataDir, `[host] 三键配色跟随页面：${isDark ? '深色' : '浅色'}`);
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 设置三键配色失败：${String(error)}`);
    });
  }

  /** 订阅窗口状态变化（最大化/还原），变化时推给页面刷新三键图标（幂等）。 */
  private watchWindowStatus(): void {
    if (this.statusWatched || this.context === undefined) {
      return;
    }
    this.statusWatched = true;
    this.mainWindow().then((win: window.Window): void => {
      win.on('windowStatusChange', (status: window.WindowStatusType): void => {
        traceBridge(this.dataDir, `[host] 窗口状态变化：${status}`);
        if (this.controller === undefined) {
          return;
        }
        try {
          this.controller.runJavaScript(
            'window.__dbxSyncWindowStatus && window.__dbxSyncWindowStatus();');
        } catch (error) {
          traceBridge(this.dataDir, `[host] 推窗口状态失败：${String(error)}`);
        }
      });
      traceBridge(this.dataDir, '[host] 已订阅窗口状态变化');
    }).catch((error: Object): void => {
      traceBridge(this.dataDir, `[host] 订阅窗口状态失败：${String(error)}`);
    });
  }

  /**
   * 拉取导出内容 + 解析文件名。
   *
   * 拆出来是为了**可自检**：自检里拿 `/api/version` 打一遍这条通路
   * （不需要真的做一次导出，也就不需要连数据库）。
   */
  private async fetchExport(url: string, fallback: string | null): Promise<ExportPayload> {
    const client = http.createHttp();
    try {
      const resp = await client.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 15000,
        readTimeout: 120000,
      });
      if (resp.responseCode !== 200) {
        throw new Error(`下载失败：HTTP ${resp.responseCode}`);
      }
      const raw = resp.result;
      // 🔑 空响应（0 字节）在 ARRAY_BUFFER 模式下拿到的是 **undefined**，不是
      //    ArrayBuffer(0) —— 实测：导出**空表**（INSERT 0 行 / CSV 只有表头）时
      //    后端回 0 字节，这里若当异常抛出 → 保存框不弹、用户看到「没反应」。
      //    空内容也是合法导出，交给保存框落一个空文件（前端另有导出完成提示）。
      if (raw === undefined || raw === null) {
        traceBridge(this.dataDir, `[host] 导出内容为空（0 字节）：${url}`);
        return { body: new ArrayBuffer(0), fileName: this.fileNameFromDisposition(resp.header, fallback) };
      }
      if (!(raw instanceof ArrayBuffer)) {
        throw new Error(`下载返回了非二进制内容（${typeof raw}）`);
      }
      return { body: raw, fileName: this.fileNameFromDisposition(resp.header, fallback) };
    } finally {
      client.destroy();
    }
  }

  /**
   * 把前端给的路径补成**绝对** URL。
   *
   * ⚠️ 前端那个 `d()` 返回的是**相对路径**（`fetch` 会自己按页面 origin 解析，
   *    所以前端侧一直没问题），而宿主的 http 客户端**必须**要绝对 URL ——
   *    第一版直接把它丢给 `request()`，得到的是
   *    `Invalid URL format or missing URL`（而且错误被 promise 吞掉，看不出原因）。
   *    origin 由注入脚本在自检时带过来（`location.origin`）。
   */
  private absoluteUrl(p: string): string {
    if (this.pageBase.length === 0) {
      throw new Error(`宿主尚未拿到页面 origin，无法访问 ${p}（注入脚本应先跑一次自检）`);
    }
    return `${this.pageBase}${p}`;
  }

  /**
   * 从响应头里取文件名。
   *
   * header 的键大小写不固定，而且 ArkTS 里对 `Object` 做索引访问很别扭 ——
   * 直接 stringify 后用正则抓，最省事也最稳。
   * 支持 `filename="x.csv"` 与 `filename*=UTF-8''x.csv` 两种形态。
   */
  private fileNameFromDisposition(header: Object, fallback: string | null): string {
    let name = '';
    try {
      const text = JSON.stringify(header);
      // 🔑 后端是双段式：`filename="____.sql"; filename*=UTF-8''中文名.sql` ——
      //    非 ASCII 名在第一段（RFC 2616 位置）被替换成下划线，真名在
      //    filename*（RFC 5987）里。浏览器优先取 filename*，我们也一样：
      //    只取第一段会把保存框默认名变成 `____.sql`。
      const star = text.match(/filename\*=(?:UTF-8|utf8)''([^";\\]+)/i);
      if (star !== null && star.length > 1) {
        try {
          name = decodeURIComponent(star[1]);
        } catch (e2) {
          name = star[1]; // percent 解码失败就用原样值
        }
      }
      if (name.length === 0) {
        // 纯 filename= —— 不能匹配到 filename*=（"filename" 后面紧跟的是 `*` 不是 `=`）
        const plain = text.match(/filename="?([^";\\]+)"?/i);
        if (plain !== null && plain.length > 1) {
          name = decodeURIComponent(plain[1]);
        }
      }
    } catch (error) {
      traceBridge(this.dataDir, `[host] 解析 Content-Disposition 失败：${String(error)}`);
    }
    if (name.length === 0) {
      name = (fallback !== null && fallback.length > 0) ? fallback : 'export.dat';
    }
    return name;
  }

  private deleteSqlFileInFolderImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const rootPath = this.argString(args, 0, 'rootPath');
    const filePath = this.argString(args, 1, 'filePath');
    const root = this.probeReadableDir(rootPath);
    const file = this.probeReadableFile(filePath);
    this.ensureInsideRoot(root, file);
    fs.unlinkSync(file);
    traceBridge(this.dataDir, `[host] 删除 ${file}`);
    return null;
  }

  /**
   * 把前端选中的 .sql **复制到后端允许的目录**下，返回新路径。
   *
   * 为什么必须有这一步（2026-09-18 实测）：web 后端的 `/api/sql-file/execute` 有一道闸门
   * `validated_uploaded_sql_path()`，只接受位于 `<dataDir>/tmp/` 之下的文件：
   *
   *     let tmp_dir = data_dir.join("tmp").canonicalize()?;
   *     if !canonical_path.starts_with(&tmp_dir) {
   *         Err("File path must be inside the uploaded SQL directory")
   *     }
   *
   * 实测：传应用外的真实路径 → **500 / 23ms 秒拒**，detail 就是上面那句。
   * 而桌面端走的是 Tauri 命令 `execute_sql_file`（Rust 直读真实路径）**没有这道闸** ——
   * 所以同一份前端在桌面上能用、在 web 宿主上必失败。
   *
   * 这一步就是补上上游的"上传"：语义本来就是"先把文件交给后端，再执行"，
   * 桌面端由用户手动选文件完成，这里由系统选择器授权后自动完成。
   *
   * 文件名加时间戳前缀：同名文件反复执行时不互相覆盖；旧残留由 pruneStaging 顺手清掉。
   */
  private stageSqlFileForExecutionImpl(argsJson: string): ESObject {
    const args = JSON.parse(argsJson) as Array<Object>;
    const raw = this.argString(args, 0, 'filePath');
    const source = this.probeReadableFile(raw);
    // 已经落在后端允许的目录里就**不用再复制**——`previewSqlFile` 上传后的路径就是这种
    // （`<dataDir>/tmp/sql_file/...`）。省一次拷贝，也避免同名文件堆两份。
    if (source.startsWith(`${this.dataDir}/tmp/`)) {
      traceBridge(this.dataDir, `[host] stage 跳过（已在 tmp 下）：${source}`);
      return { path: source, source: source };
    }
    const dir = `${this.dataDir}/tmp/harmony-sql`;
    try {
      fs.mkdirSync(dir, true);
    } catch (error) {
      // 目录已存在就会抛，属正常路径；真出错会在下面的 copyFileSync 暴露出来
      traceBridge(this.dataDir, `[host] staging 目录 ${dir}：${String(error)}`);
    }
    this.pruneStaging(dir);
    const base = source.substring(source.lastIndexOf('/') + 1);
    const dest = `${dir}/${Date.now()}-${base}`;
    fs.copyFileSync(source, dest);
    traceBridge(this.dataDir, `[host] stage 执行文件 ${source} → ${dest}`);
    return { path: dest, source: source };
  }

  /** 清掉 staging 目录里超过 1 小时的残留（后端执行完也会清，这里兜底）。 */
  private pruneStaging(dir: string): void {
    let names: Array<string> = [];
    try {
      names = fs.listFileSync(dir);
    } catch (error) {
      return;
    }
    const cutoff = (Date.now() - 3600 * 1000) / 1000;
    for (let i = 0; i < names.length; i++) {
      const full = `${dir}/${names[i]}`;
      try {
        const stat = fs.statSync(full);
        if (stat.mtime < cutoff) {
          fs.unlinkSync(full);
        }
      } catch (error) {
        // 单个文件清理失败不该影响主流程
      }
    }
  }

  /**
   * 「在文件管理器中显示」。
   *
   * ⚠️ **第三版**。前两版都翻在这一个点上，结论是"必须按文件管理器注册的 skill 来"：
   *
   * | 版本 | want | 实测结果 |
   * |---|---|---|
   * | 一版 | `viewData` + `file://docs/...`（**不带 bundleName**） | 弹**「打开文件方式」选择器** |
   * | 二版 | 同上但**显式 bundleName** | `Error: No matching ability is found` |
   * | 三版 | 显式 `MainAbility` + `parameters.fileUri` | 未验证（意识到整条思路不对） |
   * | **本版** | **`openLink('filemanager://openDirectory')`** | 对着它注册的 **deep link** 去 —— 语义正确的那个 |
   *
   * 前几版把这件事当"**意图匹配**"（action + entities + uri 三元组），而文件管理器注册的是
   * **deep link**：`{scheme:'filemanager', host:'openDirectory'}`。打开 deep link 的官方 API 是
   * `context.openLink(link, { appLinkingOnly: false, parameters })`。
   *
   * 这个用法与同业案例项目一致 —— 他们「离开应用」的口子 `openExternal` 用的也是
   * `context.openLink(url)`（源码见 `docs/OHOS-PEER-NOTES.md`），**全程没有 Want / startAbility**。
   *
   * 依据（设备实测 + 官方）：
   *   · `bm dump -n com.huawei.hmos.filemanager` 的 skills 里有
   *     `{actions:['ohos.want.action.viewData'], uris:[{scheme:'filemanager', host:'openDirectory'}]}`
   *     以及 `{actions:['action.system.home'], entities:['entity.system.home']}`（主入口），
   *     ability 列表含 **`MainAbility`**。
   *   · 华为开发者联盟/开源实践的一致写法：显式 `bundleName + abilityName:'MainAbility'`，
   *     目标放 `parameters` 的 **`fileUri`**（`fileUri.getUriFromPath(path)` 生成，别手拼）。
   *
   * 与桌面端的语义差异：鸿蒙这边是"打开所在目录并选中该文件"（正好也是桌面的行为）。
   * 🔴 `startAbility` 不报错 **不等于** 界面对了（前两版就是这么误判的）——
   * 日志只陈述"已投递给谁"，**是否真打开到那个目录必须人工确认**。
   */
  /**
   * `api:revealPathInFileManager` —— 形状 **sync**，语义**调用即忘**。
   *
   * 为什么形状必须是 sync：它是 `api:*` 能力，前端经 `$()` 分派 → `call(cap, [path])`，
   * 参数得是 JSON 数组字符串。标 void 会让宿主收到裸路径，JSON.parse 崩了还被吞掉。
   * 所以：同步回一个成功信封，真正的跳转在后台跑 —— 失败只落日志，页面不会因它挂掉。
   */
  /** `api:saveBackgroundImage` —— 把选中的图片复制到 <dataDir>/background-image.<ext>。
   *  HEIC/HEIF 例外：ArkWeb（Chromium）不解码 HEIF，存原图也是白块，所以转码成 PNG。
   *  转码用 ImagePacker，只有 Promise/callback 形态 → 本能力从 sync 改为 async 回填。 */
  saveBackgroundImage(argsJson: string): void {
    this.saveBackgroundImageAsync(argsJson).then((data: ESObject): void => {
      this.push('api:saveBackgroundImage', this.ok(data));
    }).catch((error: Error): void => {
      traceBridge(this.dataDir, `[host] 保存背景图失败：${error.message}`);
      this.push('api:saveBackgroundImage', this.fail(error));
    });
  }

  /** `api:clearBackgroundImage` —— 删除已存的背景图（路径守卫见 Impl）。 */
  clearBackgroundImage(argsJson: string): string {
    return this.guard('api:clearBackgroundImage', (): ESObject => this.clearBackgroundImageImpl(argsJson));
  }

  /** `api:readBackgroundImage` —— 读背景图字节，回 **base64**（不是 data URL）。 */
  readBackgroundImage(argsJson: string): string {
    return this.guard('api:readBackgroundImage', (): ESObject => this.readBackgroundImageImpl(argsJson));
  }

  /** `api:checkBackgroundImage` —— 存在性探针（设置页的"文件已失效"提示用）。 */
  checkBackgroundImage(argsJson: string): string {
    return this.guard('api:checkBackgroundImage', (): ESObject => this.checkBackgroundImageImpl(argsJson));
  }

  /** `api:isSqliteDatabaseFile` —— 读文件头判断是不是 SQLite 库。 */
  isSqliteDatabaseFile(argsJson: string): string {
    return this.guard('api:isSqliteDatabaseFile', (): ESObject => this.isSqliteDatabaseFileImpl(argsJson));
  }

  /** `api:deleteDatabaseBackupFiles` —— 按授权根批量删除备份，回删除条数。 */
  deleteDatabaseBackupFiles(argsJson: string): string {
    return this.guard('api:deleteDatabaseBackupFiles', (): ESObject => this.deleteDatabaseBackupFilesImpl(argsJson));
  }

  revealPathInFileManager(argsJson: string): string {
    try {
      this.revealAsync(argsJson).then((msg: string): void => {
        traceBridge(this.dataDir, `[host] reveal: ${msg}`);
      }).catch((error: Error): void => {
        traceBridge(this.dataDir, `[host] reveal 失败：${error.message}`);
      });
    } catch (error) {
      return this.fail(error);
    }
    return this.ok(null);
  }

  private async revealAsync(argsJson: string): Promise<string> {
    const args = JSON.parse(argsJson) as Array<Object>;
    const raw = this.argString(args, 0, 'path');
    // 目标可能是文件也可能是目录；我们要的是"它所在的目录"：
    //   · 判得出是目录 → 它自己
    //   · 判不出（stat 失败）→ 按文件处理，取父目录
    let dir = raw;
    try {
      if (!fs.statSync(raw).isDirectory()) {
        dir = this.parentOf(raw);
      }
    } catch (error) {
      dir = this.parentOf(raw);
    }
    if (this.context === undefined) {
      throw new Error('宿主 context 未就绪，无法打开文件管理器');
    }
    const abilityContext = this.context as common.UIAbilityContext;
    // URI 用官方 API 生成（`file://docs/...` 形态、含 percent 编码）；拿不到再手拼兜底
    let uri = '';
    try {
      uri = fileUri.getUriFromPath(dir);
    } catch (error) {
      traceBridge(this.dataDir, `[host] getUriFromPath 失败，改手拼：${String(error)}`);
      uri = `file://docs${dir}`;
    }
    // ---- 主路径：deep link（语义正确的那条）----
    try {
      const options: OpenLinkOptions = {
        appLinkingOnly: false,           // 不限 App Linking，普通 deep link 也跳
        parameters: { 'fileUri': uri },  // 目标文件/目录
      };
      await abilityContext.openLink('filemanager://openDirectory', options);
      traceBridge(this.dataDir,
        `[host] reveal 已 openLink('filemanager://openDirectory')（未报错；**是否定位到目录需界面确认**）fileUri=${uri}`);
      return `openLink('filemanager://openDirectory') 已投递 uri=${uri}`;
    } catch (error) {
      traceBridge(this.dataDir, `[host] reveal openLink 失败，改试 startAbility：${String(error)}`);
    }
    // ---- 兜底：显式拉起 MainAbility ----
    const want: Want = {
      bundleName: FILE_MANAGER_BUNDLE,
      abilityName: 'MainAbility',
      parameters: { 'fileUri': uri },
    };
    try {
      await abilityContext.startAbility(want);
      traceBridge(this.dataDir,
        `[host] reveal 已 startAbility ${FILE_MANAGER_BUNDLE}/MainAbility（**需界面确认**）fileUri=${uri}`);
      return `startAbility ${FILE_MANAGER_BUNDLE}/MainAbility 已投递 uri=${uri}`;
    } catch (error) {
      traceBridge(this.dataDir, `[host] reveal 两条路都失败 fileUri=${uri}：${String(error)}`);
      throw new Error(`鸿蒙上暂不能打开文件管理器，可手动打开目录：${dir}`);
    }
  }

  // -------------------------------------------------------------------------
  // 回填 —— 只服务「调用即忘」的异步能力（目前只有选目录）
  // -------------------------------------------------------------------------

  /**
   * 把结果推回页面。
   *
   * v22 是**所有**能力都走这条路（`id` + pending + 超时 + 回填）；
   * v23 里只有 `pickDirectory` 一个用得上 —— 其余全是同步直返。
   * 所以这里也就不需要 id 了：按能力名投递即可（同一时刻只有一个选择器）。
   */
  private push(cap: string, envelopeJson: string): void {
    const controller = this.controller;
    if (controller === undefined) {
      traceBridge(this.dataDir, `[host] 回填 ${cap} 失败：controller 未就绪`);
      return;
    }
    const script = `window.__DBX_HARMONY__.deliver(${JSON.stringify(cap)}, ${JSON.stringify(envelopeJson)})`;
    try {
      controller.runJavaScript(script)
        .then((result: string) => {
          traceBridge(this.dataDir, `[host] 回填 ${cap} → 页面返回 ${result}`);
        })
        .catch((error: Error) => {
          traceBridge(this.dataDir, `[host] 回填 ${cap} 注入失败：${error.message}`);
        });
    } catch (error) {
      traceBridge(this.dataDir, `[host] 回填 ${cap} 抛异常：${String(error)}`);
    }
  }
}
