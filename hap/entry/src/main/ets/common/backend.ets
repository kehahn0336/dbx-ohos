/*
 * 后端生命周期与前端资源准备的公共层。
 *
 * 页面只关心三件事：现在什么状态、能不能加载 Web、失败原因是什么。启动流程、
 * rawfile 解包、日志读取全部收在这里。
 *
 * 两个必须讲清楚的设计点：
 *
 * 1) 前端资源为什么要解包到文件系统
 *    dbx 的 Web 形态没有配 CORS，前端全部走相对路径 /api/...，所以 ArkWeb 必须从
 *    `http://127.0.0.1:<port>/` 这个源加载 —— 而那个目录由 axum 的 ServeDir 提供，
 *    只能吃文件系统路径。rawfile 是包内资源，给不了它。于是：随包带一个 zip，
 *    首次启动解到 filesDir 下按版本号分目录的位置。
 *
 * 2) 为什么按版本号分目录，而不是覆盖同一个目录
 *    覆盖就得先递归删旧文件，而"删一半失败"会留下一个半新半旧的前端 —— 那种
 *    现场极难排查。按版本号分目录时，新版本解到新目录，解完才算数，旧目录留着
 *    不碍事（应用卸载时一起清掉）。
 */

import dbxshell from 'libdbxshell.so';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { socket } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { importOfflinePackage } from './dbxapi';

const DOMAIN = 0xD0B0;
const TAG = 'DBX-OHOS';

/**
 * 🔴 固定端口 —— 这**不是**洁癖，是「设置持久化」的前提。
 *
 * 前端把编辑器设置、打开标签、界面偏好存在 localStorage + IndexedDB
 * （`browserAppStateStorage` / `safeStorage`），而浏览器存储**按 origin 分区**，
 * origin 含端口。端口每次随机 → 每次冷启动都是全新 origin → 设置看着像"没保存"。
 * （后端自己的库 dbx.db 不受影响，所以连接配置一直是好的 —— 容易误判。）
 *
 * 代价与兜底：
 *   · 端口被占（上一次实例没退干净 / 多个实例）→ 后端起不来，比丢设置更糟。
 *     所以**先探测再启动**：下面的 isPortFree() 逐个试，全被占才退回系统分配
 *     （此时日志会明说"本次设置不会持久化"，别让用户以为设置被吃了）。
 *   · ⚠️ 端口必须在**第一次** startServer 之前定好：Rust 侧
 *     `dbx_web::set_host_config` 用的是 `OnceLock`（只有第一次生效），
 *     起失败后再换个端口重试**不会生效**。
 */
const PINNED_PORTS: Array<number> = [38920, 38921, 38922];

/** 与 libdbxshell 的 status() 返回值一致。 */
export enum BackendStatus {
  Idle = 0,
  Starting = 1,
  Ready = 2,
  Failed = 3,
  Stopped = 4,
}

/**
 * 随包前端产物的版本号。
 *
 * 换前端产物时必须同步改这个值 —— 它是"要不要重新解包"的唯一依据。
 * 同时它会成为 filesDir 下的目录名，所以只允许出现文件名安全字符。
 *
 * 产物来源（rawfile/webui.zip，由 tools/pack-webui.py 打包）：
 *   v1  占位页（手工写的一行 HTML，仅用于打通链路）
 *   v2  DBX_0.6.15_arm64-browser-static.tar.gz 里的 dist/，即上游官方 web 构建
 *       https://github.com/t8y2/dbx/releases/download/v0.6.15/
 *       717 个条目 / 26 MB 解包后 / zip 6.51 MB
 *       sha256 cf7bb17f5ea4900b9c7eb9842c37c343bd548cba205e6e0be6eeee4a2cef9cf8
 *       之所以直接取上游产物而不本地 `vite build`：ohos 是 musl，esbuild /
 *       rollup 的原生二进制在设备上跑不起来，且上游这个包与后端同为 v0.6.15，
 *       版本天然对齐。
 *
 *   v3  在 v2 上打补丁（可重跑：spike/webpatch/patch.mjs 改字节，
 *       再用 spike/webpatch/repack.mjs 重打包 —— 打包这一步用
 *       `zip -r -q -9 -X -D`，`-D` 表示不写目录条目，与上游产物结构一致）：
 *         - 驱动管理器移除「DBX 托管 JRE」选项，Java 运行时只留 系统 java / 自定义路径
 *         - 文案改为引导用户去应用商店装 JDK（毕昇 JDK 17）
 *         - agentJavaTooOld 错误正则去掉硬编码版本号；后端措辞同步为 Java 17
 *       717 个条目 / zip 6.51 MB
 *       sha256 4fc504a8ed4ed6d4450eee2e8e2ce5c8563b611c1e652d80ee0a8260ea16a344
 *
 *       ⚠️ v3 首版有缺陷：改写错误映射表那一项时切片区间吃掉了表格项之间的
 *       逗号，产物成了 [/^…\d+…\./`connection.agentJavaTooOld`] —— `/正则/` 被
 *       当作**标签模板的 tag**，`node --check` 照样通过，直到运行时才炸成
 *       “is not a function”，导致整个前端启动失败。patch.mjs 已加 `mustContain`
 *       结构断言挡住这类回归。
 *
 *   v4  = v3 + 修掉上面那个逗号（内容与 v3 一致，只是重打了一次包）。
 *       必须 bump：Web 组件按 WEB_VERSION 决定要不要重新解包，不 bump 就会继续
 *       用设备上那份坏的 v3。
 *       717 个条目 / zip 6.51 MB
 *       sha256 d196b210247a395f3a16c3c295faa53820e2192921d29bd282a18f1d74a6bddb
 *
 *   v5  在 v4 上补一处 v3/v4 都漏掉的改动：只删下拉项不够，编辑草稿的**初始值**
 *       仍是 {mode:`managed`}，要等 GET /api/agents/java-runtime 回来才被覆盖；
 *       GET 慢/失败时对话框会带着一个后端已不再接受的模式去提交（下拉里没这一项，
 *       表现为空选中 + 保存报错）。改成 {mode:`system`} 与后端默认值对齐。
 *       717 个条目 / zip 6.51 MB
 *       sha256 57dc0c0c2470b9571e617a812165195fe163a817ebf7b132088b24ff7aa19007
 *
 *   v6  驱动页适配第一批（全部是前端产物改动，未动 Rust）：
 *         - **隐藏 17 个 native 驱动**。它们装得成功、不报错，只有连接测试才炸
 *           `Permission denied (os error 13)`（0.05s 秒回 = 进程根本没起来）。
 *           落点是驱动列表的**唯一写入点** Ta()：判据复用上游自己的
 *           `ja(e) = e.requires_java_runtime ?? !!e.jre`，不硬编码 db_type 名单。
 *           改这一处，列表 / 分类导航 / 搜索 / tab 计数 / 更新角标全部一致收敛。
 *         - 隐藏「JRE 21 运行时 · 未安装 · [安装]」整块（v-if 条件置恒假）。它的
 *           [安装] 走后端无 mode 守卫的路径，会先下完 36MB 的 glibc 版 JRE 再失败。
 *         - 驱动行徽章 `JRE 21` → `JDK 17`（灰底改蓝底）：host 侧已把所有 agent jar
 *           的字节码对齐到用户真实 JDK（毕昇 17），"21" 是错的。
 *         - 运行时提示补一句「本应用已在 JDK 17 上验证稳定，更高版本未经验证」。
 *       补丁工具同步加固：新增 spike/webpatch/rebuild.mjs（从 orig.zip 回到原始态，
 *       因为 applyPairs 是断言式的，不能在已打补丁的 dist 上叠）+ 写盘前对产物做
 *       `node --check` 语法闸门（直接针对 v3 那类"语法合法、运行时崩"的事故）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 26f094b053f9de8e2102d27d2a5a7ccdb7ad2cac39657a91493b398815813dea
 *
 *   v7  只改一条文案（Java 运行时卡片那句提示），定为：
 *         「使用系统环境中的 java。若尚未安装，请前往应用商店搜索「JDK」下载安装。
 *           受限于鸿蒙环境，当前只支持 JDK 17。」
 *       替换 v6 里的「推荐 BiSheng JDK 17（本应用已在 JDK 17 上验证稳定，更高版本未
 *       经验证）」—— 把"软推荐 + 已验证"换成**硬约束**表述：只支持 17 不是建议，
 *       是鸿蒙环境与 agent jar 字节码对齐共同决定的限制。
 *       必须 bump：v6 已装机并解包过，不换版本号设备会继续用 v6 那份。
 *       717 个条目 / zip 6.51 MB
 *       sha256 7208a1449c97630081d024da9d6d311e0efa71aeebff23a2fbc707adf1f1df76
 *
 *   v8  只改一条占位符 —— 「Java 运行时 · 自定义路径」输入框里的示例路径。
 *       上游给的是跨平台通用示意 `/path/to/java 或 /path/to/jdk`，在鸿蒙上等于
 *       没有信息量：用户不知道该填什么。设备上 JDK 只可能来自应用商店的 HNP 包，
 *       装完统一软链到 **`/data/service/hnp/bin/java`**（实测 → bishengjdk17.0.13），
 *       把示例换成它，用户从"不知道填什么"变成"照抄即可"。
 *       10 个语言包各一处（es/it/pt-BR 用的是本地语言版本，如
 *       `/ruta/a/java o /ruta/a/jdk`，一并覆盖）。
 *       ⚠️ 只改**提示文本**：custom_java_path 仍然为空，真正生效要用户自己选/填。
 *          verify-deployed.mjs 里加了一条守卫断言盯着这件事。
 *       717 个条目 / zip 6.51 MB
 *       sha256 c82725ca3cb39d2873d5e0ee14215acb4410911a7f4c57180d6710d8b591d8b8
 *
 *   v9  精炼「Java 运行时」那句常驻提示（韩老师定稿改口）。
 *       v7 写的是 48 字：「使用系统环境中的 java。若尚未安装，请前往应用商店搜索
 *       「JDK」下载安装。受限于鸿蒙环境，当前只支持 JDK 17。」在运行时卡片里偏长。
 *       定稿砍成 25 字：**「如未安装，应用商店搜索「JDK」安装，仅支持 JDK 17。」**
 *       砍掉「使用系统环境中的 java。」的理由：这一项本身不需要用户做任何事
 *       （设备上 `which java` 已指向 /data/service/hnp/bin/java = 毕昇 17.0.13），
 *       这句话只对**还没装 JDK 的人**有意义，先让用户自判"装没装"是多一道负担。
 *       留下的是动作（去哪装）+ 约束（只支持 17）。
 *       三语同步：zh-CN「如未安装，应用商店搜索「JDK」安装，仅支持 JDK 17。」
 *                zh-TW「如未安裝，應用程式商店搜尋「JDK」安裝，僅支援 JDK 17。」
 *                en   「If not installed, install a JDK from the AppGallery
 *                      (search "JDK"). Only JDK 17 is supported.」
 *       717 个条目 / zip 6.51 MB
 *       sha256 167488e712227d1773b297fd060255be673277e30ab68d70d9e9ed8fd4cd1675
 *
 *   v10 native 驱动方向反转：v6 的「藏起来」→ 「展示 + 标注 + 禁下载」。
 *       藏起来的问题：用户搜 oracle / kingbase 搜不到，会以为软件缺功能、或怀疑
 *       商城/网络出问题 —— 这是最难排查的一类"看起来像 bug"。展示出来并明确标注
 *       才是诚实的状态表达（"正在做" ≠ "不存在"）。
 *       两处行级改动（都在 DriverStoreAgentRow 内）：
 *         ① 徽章位补 else 分支 —— 非 JDBC 行渲染灰底「待内置驱动」
 *            （新增分支 key 必须从 0 换到 5：三元两支是同一 block 的兄弟 vnode，
 *              key 撞车会让 diff 原地复用成蓝底 JDK 17）
 *         ② 「安装」按钮 disabled: f.value → !t.requiresJavaRuntime
 *            （三处调用点全走 _o()，requiresJavaRuntime 恒为 ja(e) 的布尔值，
 *              不存在 undefined，不会误禁 34 个 JDBC 行）
 *       仍不动 Ta()：列表恢复上游原样，17 个 native 与 34 个 JDBC 一起展示。
 *       「导入本地 JAR」按钮有意保留 —— 那是用户自带 jar 的旁路，不是商店下载。
 *       717 个条目 / zip 6.51 MB
 *       sha256 56b461f58bfb2d4d146b9a33a707831003904e9709d32e5b387748985db78a84
 *
 *   v11（2026-09-18）：native 行收敛最后一刀 ——
 *         ① 徽章文案「待内置驱动」→「驱动暂未支持」（韩老师定稿）
 *         ② native 行「导入本地 JAR」按钮隐藏：key:4 的 v-if 条件追加
 *            &&t.requiresJavaRuntime（jar 导入走 JDBC 管线，native 行导入了也救不活，
 *            留着只会让用户误以为有旁路）。v10 那句「导入按钮有意保留」就此作废。
 *       717 个条目 / zip 6.51 MB
 *       sha256 7970a51b9753a55d165a0b2a64eb21cc11c7aec053f1400c85b8af8a47e90a2b
 *
 *   v12（2026-09-18）：native 行「导入」按钮从隐藏改为**禁用占位**。
 *         v11 隐藏后安装按钮被 flex 推到最右，与 JDBC 行安装列错位 ~68px
 *         （韩老师截图指出「安装这块跟上面的拉齐一下」）。disabled 灰态
 *         既不可点（jar 导入救不活 native）又占住位置，安装列恢复对齐。
 *       717 个条目 / zip 6.51 MB
 *       sha256 3d77a38736984993f928291f24eefc21483d8406b09ffe173afab62f0e9380ca
 *
 *   v13（2026-09-18）：配合后端 NCP 落地，修「内置驱动被误标」。
 *         v12 的判据是 requires_java_runtime===false → 标灰「驱动暂未支持」，
 *         而随 HAP 分发、以 native child process 运行的 agent（oracle …）也恰好
 *         是 false（它们是 Go 原生库，不需要 JRE）→ 被误标。后端新增 `bundled`
 *         字段后，这里插一支中间分支：bundled 的行不渲染徽章；同时把行内「卸载」
 *         按钮对 bundled 置灰（随包分发，后端本就会拒绝卸载）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 47466c768e4dce82386d3d7e004b3ce80619f8dd6ca2b4e9cab9581acca74140
 *
 *   v14（2026-09-18 晚）：v13 之后 17 个 native 全部有了结论 —— 16 个随 HAP 内置，
 *         第 17 个 sqlite-worker 也打通（宿主现在调 enable_sqlite_ssh_runtime()，
 *         首次连接时自动从驱动商店下 linux-x64 / linux-aarch64 两个 worker 产物）。
 *         于是「本平台不支持」成了**空集**，v12 加的灰底「驱动暂未支持」徽章整支撤掉
 *         （回到上游形态：只有 JDBC 行渲染「JDK 17」）；行内「安装」按钮的判据由
 *         `!requiresJavaRuntime`（非 JDBC 一律禁装）改成 `!!bundled`（只禁内置），
 *         把 sqlite-worker 放开成可点 —— 它现在真的装得上。
 *         驱动页最终形态：34 JDBC（可装）+ 16 内置（已装/卸载置灰）+ 1 sqlite-worker
 *         （可装、可卸载、无「暂未支持」标记）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 10a8a844ab32214a3d6585ac5a909c28e5028ac5ef42cc56dcab9a2ef73bd525
 *
 *   v15（2026-09-18 深夜）：宿主桥 —— 开始把「只有桌面端才有」的能力接给鸿蒙宿主。
 *         前端**逐字节仍是上游产物**，只打三个点（都在"汇聚点"上，不是逐个调用点）：
 *           ① API 分派工厂 $()：784 个 API 全经它，参数就是上游 API 名
 *              → 宿主按名声明即可接管，**以后加能力零前端改动**
 *           ② dialog 垫片的 open()：所有原生选择器全经它
 *           ③ SQL 文件面板的两处桌面门：门在调用之前就 return，汇聚点够不着，只能逐个放
 *         能力表（单一来源）在 common/hostbridge.ets 的 BRIDGE_CAPS。
 *         未声明的能力仍回落诚实的 "desktop only"，不是静默成功。
 *         设计、判据与升级纪律见 docs/OHOS-HOST-BRIDGE.md。
 *         本版是「SQL 文件 → 打开文件夹」闭环的第一步（P2）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 2ed0512d7e27d293f7acb3d8ae79ef3a8f873a4faaa27793d982b5129a7c9c34
 *
 *   v16（2026-09-18 深夜）：首次真机联调后补的三处。
 *         ① **第三道门**：`SQL 文件`面板里「打开文件」用的是 `if(_())try{…}` —— 没有 else、
 *            也没有提示，所以非桌面端点上去"什么都没发生"（韩老师反馈「无法打开」）。
 *            前两次只找了带提示文案的门，这个没有文案，是靠把该文件的 `_()` 调用点
 *            全扫一遍（3 处）才发现的。
 *         ② dialog 垫片 + 门放宽之外，**宿主侧**也补齐了管理类能力
 *            （create / rename / delete，语义对齐 src-tauri 的 list_sql_files.rs）。
 *         ③ 选目录回给前端的是**真实路径**而不是 URI —— 之前回解码后的 URI，
 *            界面上会多出一截 `file://docs`（用户直接反馈"路径上多了 file://docs"）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 719fba98d4eeae764c61b615ec335df893e619268741a0835b423d24bdfd577c
 *
 *   v17（2026-09-18 深夜）：**执行 SQL 文件**走不通的根因。
 *         现象：SQL 文件面板右键「执行 SQL 文件」报错（后端 500）。
 *         根因：web 后端的 `/api/sql-file/execute` 与 `/sql-file/tables` 都有一道闸门
 *               `validated_uploaded_sql_path()` —— **只接受 `<dataDir>/tmp/` 之下的文件**；
 *               实测传应用外真实路径 → 500 / **23ms 秒拒**，
 *               detail = "File path must be inside the uploaded SQL directory"。
 *               桌面端走 Tauri 命令 `execute_sql_file`（Rust 直读真实路径）**没有这道闸** ——
 *               所以同一份前端在桌面上能用、在我们的 web 宿主上必失败。
 *         修法：补上上游语义里的"上传"这一步 —— 执行前先请宿主把文件复制到
 *               `<dataDir>/tmp/harmony-sql/`（宿主有 fs 权限），拿回新路径再调后端。
 *               宿主能力 `api:stageSqlFileForExecution`；前端补丁见 patch.mjs 规则④。
 *         另：`api:revealPathInFileManager`（「在文件管理器中显示」）做了**探针式第一版**
 *             （用系统文件管理器打开所在目录），成否都写 bridge-probe.log。
 *       717 个条目 / zip 6.51 MB
 *       sha256 52fcaa3e80bd8be5d5b3167f52a53ef2d62eba3b1f94bec8cbee1164d8ddc130
 *
 *   v18（2026-09-18 深夜）：**「执行 SQL 文件」真正的第一道坎**（靠韩老师的截图才拿到文案）：
 *         `previewSqlFile in web mode requires a File object, not a file path`
 *         web 分支的 previewSqlFile 是**浏览器上传**模型 —— 只认 `<input type=file>` 给的
 *         File 对象、不认路径（与后端 validated_uploaded_sql_path 是同一个设计前提）。
 *         我们的文件在应用外（系统选择器授权的真实路径）→ 对话框一打开就报这句，
 *         所以「上面没显示本文件」（预览失败）+「下面报错」是同一件事。
 *         修法：用宿主已有的 `api:readExternalSqlFile` 读出内容，**现造一个 File** 交给原逻辑，
 *              调用方一行都不用改（patch.mjs 规则⑤）。走通之后返回的 `filePath` 就在
 *              `<dataDir>/tmp/sql_file/` 下 → **天然过闸门**，规则④ 退化成兜底。
 *         另：注入脚本自证 `typeof File` / `typeof Blob`（真机日志可见）；
 *             宿主 stage 遇到源已在 tmp 下时直接跳过（少一次拷贝）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 9249e09341bb07e5edac1ae300901c49ab3b5a4b989a9ba0b5288444797f36bb
 *
 *   v19（2026-09-19 凌晨）：桥的**调用约定**修一处硬伤（靠韩老师第二次截图定位）：
 *         `能力参数应为数组，实际是 string（前端传参与宿主约定不符）`
 *         原因：桥的约定是「位置参数数组」（`$()` 分派时原样转 `...t`），而 v18 的补丁④⑤
 *         写成了 `_h.call(cap, value)` —— **漏了方括号**。
 *         修法（双保险）：① 补丁按约定传数组；② 注入脚本的 `call()` 入口统一归一化
 *         （非数组包成 `[args]`）并 `console.warn` 留痕 —— 同类手滑以后不会再砸到用户脸上。
 *       717 个条目 / zip 6.51 MB
 *       sha256 541656c67b4f3ce50ae17d55a4fd059c1913b88f7a901c6926995b86c61acf3f
 *
 *   v20（2026-09-19 凌晨）：SQL 库的「导入本地文件夹 / 导出 SQL 库」（宿主桥⑥⑦⑧）。
 *         判据是 **se() = isDesktopRuntime（宽语义）**，与 SqlFilePanel 的 _()（严格 Tauri）
 *         不是同一个 —— 所以只放宽那 4 道门，**绝不注入 __HARMONY_DESKTOP__**
 *         （本文件里 se() 共 11 处，让它整体为真会把另外 7 处一并打开 = 同业的坑）。
 *         「导出」整条链建在 Tauri 插件上，故补三个垫片能力：
 *           path:join / fs:mkdir / fs:writeTextFile
 *         （只补这两个 fs 方法：其余 20 多个走 FileHandle/rid，宿主侧要模拟句柄，先不做。）
 *       717 个条目 / zip 6.51 MB
 *       sha256 e5f46ab032ff0520da96d1cbfd5bddce6378377124a51ccf435ef902b3456d88
 *
 *   v21（2026-09-19 凌晨）：导出的**最后一公里**（宿主桥⑨）。
 *         现象：导出进度跑完，文件却不出现。
 *         根因：Tauri 版的落盘是「造一个 <a> 然后 click()」—— 依赖**浏览器下载**
 *         （后端 export_download.rs 回 Content-Disposition: attachment）。
 *         ArkWeb 不处理 onDownloadStart 时，这次点击**没有承接方** → 静默无效果。
 *         三处（数据库 / 表数据 / 查询结果）结构相同，统一改成"有宿主就走宿主下载"：
 *           export:download(url) → HTTP 拉取 → 从响应头取文件名 → 保存选择器 → 写盘。
 *         顺带：自检增加 `base`（页面 origin），可真打一条 /api/health 验证"拉取"这半段。
 *       717 个条目 / zip 6.51 MB
 *       sha256 af135bc3e9c7d4bb14e23ace650adbb28f65df01899749346e2f817e7f45b85a
 *
 *   v22（2026-09-19 凌晨）：导出的形状改成 **demo 式**（具名同步方法 + fire-and-forget）。
 *         照同业 `WindowBridge.openExternal`：同步签名、返回 void、内部 then/catch，
 *         错误只写日志、**不抛给 JS** —— 副作用型能力（位置由用户选）不需要回填，
 *         走 id+回填只会多一个"回填被吞"的失败面（v21 第一版正是栽在这里）。
 *         前端三处（Mc/Rc/Vc）由 `_h.call('export:download',[url])` 改为
 *         `window.__dbxHost.exportDownload(url)` 直调；`api:export:download` 回填通道保留为兜底。
 *         新增可达性探针 R3（空 url 调用 → 宿主拒绝并记日志，不弹保存框）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 71cb1d0ff5c81014267820e00d5483d1650c3391189c64f6223772fac472f00e
 *
 *   v23（2026-09-19 凌晨）：SQL 文件的**保存**链路（宿主桥⑩⑪⑫）。
 *         现象：文件能打开、能改，一点保存**毫无反应**（不报错也不落盘）。
 *         根因：`writeExternalSqlTab` / `saveExternalSqlPath` / `saveAsFile`
 *         三个入口在调 API **之前**先判 `!isTauriRuntime()` 就 return ——
 *         门在汇聚点之前，`$()` 那层补丁够不着（与桥③同一类，只能逐个放门）。
 *         宿主侧新增 `api:inspectExternalSqlFile` / `api:writeExternalSqlFile` /
 *         `api:saveExternalSqlFile`（另存为，全桥第二个 async），
 *         并修掉 `readExternalSqlFileSnapshot` 的 `version` 形状：
 *         原来是字符串 `"8-1789742212"`，而上游是对象
 *         `{sizeBytes, modifiedNs, contentHash}`；保存时前端把它当
 *         `expectedContentHash` 回传比对 —— 形状不对会让**每次保存都判冲突**。
 *         哈希用宿主侧同步 SHA256（`CryptoArchitectureKit` 是 Promise，桥要同步）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 388faf765cbd26714d3617489dea72b1f75ac8c2ca809d292a86959191bd74ed
 *
 *   v26（2026-09-19 下午）：发行版定制（patch.mjs 规则⑮）。
 *         ① 「外观 → 工具栏」里**去掉 GitHub 与「检查更新」两个开关**，并在
 *            工具栏项归一化里把两者写死为关 —— 开关没了就没入口，但老配置里
 *            可能仍是 true（我们自己的机器就是），不写死会留一个用户关不掉的按钮。
 *         ② 驱动管理 / 插件中心 / AI：只把**默认值**改为关（用户仍可在外观里开启）。
 *         ③ 「关于」页重做：去掉支持信息卡、更新设置卡、更新日志面板、外链宫格，
 *            保留「配置导入与导出」与调试日志块，末端加「软件说明」与用户交流群
 *            （QQ 344958243）。做成了 patch.mjs 的新规则类型 `transform`
 *            （括号配对 + 顶层拆分 + 逐块身份断言），上游页面结构一变就报错退出。
 *       717 个条目 / zip 6.51 MB
 *       sha256 760925a4e1ca26f470aa07b0f9bb5e7d1285b1fee55c75a9126811c5fae1896b
 *
 *   v27（2026-09-19 下午）：开源许可归属（Apache-2.0 的分发义务）。
 *         上游是 Apache-2.0（LICENSE 标准全文、无 NOTICE）→ 分发要「附许可副本 +
 *         保留版权归属声明」。而我们刚删掉上游 UI 里唯一的许可披露入口（关于页的
 *         「开源仓库」按钮），所以必须在关于页补回来：
 *           · 「开源许可」卡：许可名 + **非官方 / 无隶属**声明（避开商标与"暗示官方"）
 *             + 上游项目主页链接（文本里也写全地址，方便手抄）；
 *           · 许可全文随包分发：resources/rawfile/LICENSE；
 *           · NOTICE：记修改说明（§4b，我们的改动在产物层与宿主层，上游源码未改）。
 *         链接能点靠新增的宿主桥 `openExternal` —— ArkWeb 里点 http 链接是**在
 *         Web 内导航**（没地址栏、回不去），target=_blank 更是触发 onCreateWindow
 *         「点了没反应」（与 <input type=file> 同一个坑）→ 注入脚本捕获阶段拦截
 *         http(s) 链接，交宿主 `openLink` 拉到系统浏览器。
 *       717 个条目 / zip 6.51 MB
 *       sha256 f03799fc49c31b1797db7d6f798d6b80dd3486edf000ca70e9a41579e0df2ee0
 *
 *   v28（2026-09-19 下午）：关于页信息重写（软件说明 / 版本信息 / 加群跳转）。
 *         ① 软件说明：点明「从上游 DBX 移植到 OpenHarmony」，并交代三件事 ——
 *            上游数据库类型均已适配、近 50 种驱动（原生 + 内置 agent）随包内置、
 *            依赖 JDBC 的类型走系统已装的**毕昇 JDK 17**（商店开源运行时提供）；
 *         ② 新增「版本信息」卡：软件名称 / 本应用版本 / 适配的上游版本 / 上游主页；
 *            上游主页链接从「开源许可」卡挪到这里（一处链接，不重复）；
 *         ③ 用户交流群：群号改成可点链接（qm.qq.com 加群页），走宿主 openExternal；
 *         ④ 应用显示名 `app_name` / `EntryAbility_label` 改为 **DBX Desktop**。
 *       717 个条目 / zip 6.51 MB
 *       sha256 a47bc11caa4e0ace94132de7da87c901867809d30b51c0ff6ed9fca59cb8655e
 *
 *   v29（2026-09-19 下午）：用户群描述文案定稿
 *         「使用中遇到问题或有功能建议」→「使用中遇到的**移植适配**问题与建议」——
 *         把加群目的说清楚（这个版本的问题集中在适配层，不是上游功能问题）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 8a8f3619e237dd492c8552f6eba2e0b7030d03f1f525291f63056b9ec2dc7520
 *
 *   v30（2026-09-19 下午）：「设置 → 安全」页去掉应用自带的加锁（改密码表单）。
 *         上游 web 版这里是「修改密码」（旧/新/确认三个输入框）。鸿蒙不缺这套：
 *         系统「应用锁」由桌面统一管理，解锁方式与系统锁屏一致（密码/指纹/人脸），
 *         应用自造一套反而更弱。整块换成操作指引 ——
 *         「在桌面长按图标或鼠标右键 → 添加应用锁」。
 *         「安全」这个 Tab 保留（用户会去那儿找），同时删掉设置搜索里的
 *         `security-password` 条目（表单没了，命中会跳到空页面）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 df11ba87c9ab873d13350fb0b3fabaa031d9a4adc413bcebb94ef7d6a5faea94
 *
 *   v31（2026-09-19 下午）：「安全」页右下角的「修改密码」按钮移除。
 *         v30 只换了页面主体，footer 里那个提交按钮还在（disabled 绑三个密码
 *         ref、onClick 打 `/api/auth/change-password`）—— 死按钮，摘掉；「关闭」保留。
 *         锚点用按钮的文本节点（`auth.changePassword` 这个 key 在组件里只剩这一处
 *         按钮在用；`auth.changePasswordFailed` 是提示文案，不匹配）。
 *       717 个条目 / zip 6.51 MB
 *       sha256 77a0f79039a80e2b5dd7b5578a9fbce59309d09ba8174387cb60ea10ddbeff5d
 *
 *   v32（2026-09-19 下午）：**发行版开关**（`DBX_TRIM`）+ 商店版收起 AI / MCP。
 *         背景：华为上架要填「AI 功能声明」，声明"涉及"就要算法备案（生成合成类）
 *         + 大模型登记 + 安全评估，且这些都要**企业主体**；而我们没有任何 AI 资质。
 *         所以把 AI / MCP 做成可开关的两档：
 *           · `DBX_TRIM=store`（默认，商店版）——AI / MCP 的导航项、设置搜索条目、
 *             页面主体全部收起（页面换成「功能未启用」提示卡），工具栏项 `ai` 在
 *             归一化里锁死为关；
 *           · `DBX_TRIM=self`（自用版）——AI / MCP 全保留，`ai` 仍是默认关、用户可开。
 *         两档共用同一套补丁，其余裁剪（GitHub / 检查更新 / 驱动管理默认关 /
 *         关于页 / 安全页）完全一致。
 *
 *         🔴 **版本号必须带模式**：`v32-store` / `v32-self`。WEB_VERSION 是解包判据，
 *            两档若共用一个版本号，从自用版换装商店版时**不会重新解包**，会继续用
 *            旧产物（AI 入口还在）——那是最危险的一种"看起来切了其实没切"。
 *       717 个条目 / zip 6.51 MB
 *       sha256 938898c656e27205deafc3e1487ddfad89a2f670a47cac22f4ed86b1ab766a7e
 *         （打包已做成确定性：同样的 dist 出逐字节相同的 zip。**解包判据是
 *           WEB_VERSION，不是这个哈希** —— 它只是给人对照用的。）
 *
 *   v47（2026-09-28）：**应用改名 NextDB + 换自有图标**。
 *         ① 应用显示名改为 **NextDB**：`app_name` / `EntryAbility_label` /
 *            `module_desc` / `EntryAbility_desc`，以及前端三处（关于页软件说明、
 *            版本信息卡「软件名称」、安全页「长按图标」指引）与用户协议页；
 *            `com.kehahn.dbx` 包名不变（改包名会导致签名 profile 与全部 ACL 重批）。
 *         ② 图标换成自有设计（蓝渐变数据库图标）：AppScope 与 entry 两处各更新
 *            background / foreground / layered_image.json；entry 的 startIcon 改用
 *            144² 合成圆角图（此前直接拿 1024² 前景层当 startIcon）。
 *         ③ **删除上一版为启动窗口加的 `dark/media/startIcon.png`** —— 新图标是
 *            实心彩色块，深浅背景都合适；旧暗色变体画的是上游 logo，留着会让
 *            深色模式下显示旧图标。
 *       718 个条目 / zip 6.51 MB
 *       sha256 5253173c4ab4a052bcc827c9af81ebaf64c44a45dfc002961dab9d07d9d8e23e
 *
 *   v57（2026-10-29）：**只出 AI 版**。1.2.2（store 档、收起 AI/MCP）已在华为应用
 *         市场通过；此后不再出 store 档，一律 `-self`。`tools/make-release.mjs`
 *         对 store 档直接 fail，防止误出非 AI 包。
 *         ⚠️ 合规仍成立：带 AI 提审要填「AI 功能声明」，若涉及生成合成类仍要算法备案
 *         + 大模型登记 + 安全评估（v32 的结论没变）。1.2.2 过审 ≠ 1.2.3 带 AI 能过。
 *         WEB_VERSION 暂不 bump：前端产物未变，避免多解包一份 26 MB。
 *   v91: 单路复用 SSE（/api/ohos/events，5 条常驻 SSE 合并为 1 条，缓解 HTTP/1.1 6 连接池耗尽）
 *        + 修复 SshHostKeyPromptDialog 误走 Tauri 空桩导致 TOFU/keyboard-interactive 挂死超时
 */
const WEB_VERSION = 'v91-self';
/** rawfile 下前端压缩包的名字（zip 内根目录即 index.html）。 */
const WEB_ARCHIVE = 'webui.zip';
/** 单次读取日志的上限，够看启动过程又不会把 UI 拖住。 */
const LOG_TAIL_BYTES = 64 * 1024;

/** 启动成功后交给页面的一组事实。 */
export interface BackendInfo {
  /** 实际监听端口，等于 Web 组件的端口。 */
  port: number;
  /** 后端数据根目录，server.log 就在里面。 */
  dataDir: string;
  /** 前端产物目录，作为 DBX_STATIC_DIR 传给后端。 */
  webDir: string;
  /**
   * 本次启动是否清掉了「内置驱动时代」的遗留数据。
   *
   * 为 true 时页面会弹一次 Toast —— 升级用户会发现驱动店从「35 个已安装」变空，
   * 必须让他知道那是修复动作（那批 jar 字节码过高、从来就跑不起来），
   * 而不是以为数据损坏。
   */
  cleanedLegacyAgents: boolean;
}

/** 后端数据根目录。连接配置与日志都落这里，供页面读日志时复用。 */
export function dataDirOf(context: common.Context): string {
  return `${context.filesDir}/dbx`;
}

/** 前端产物目录。按版本号分目录，见文件头注释。 */
function webDirOf(context: common.Context): string {
  return `${context.filesDir}/dbx-webui/${WEB_VERSION}`;
}

/**
 * 建目录：**必须先判断再建**。
 *
 * 2026-09-17 实测（证据链见 docs/OHOS-ENV-NOTES.md §7）：
 *   * 第一次冷启动（目录不存在）→ 后端正常起来，server.log 里有 "listening on 34363"；
 *   * 第二次启动（目录已存在）→ 在任何业务日志打出来之前就抛 `File exists`，
 *     server.log 里**完全没有**这次的记录 —— 说明它挂在 `fs.mkdirSync(dataDir, true)`
 *     这一步，`recursion=true` 并不等于 `mkdir -p` 的幂等语义。
 *
 * 这个失败点在任何日志之前的性质，是它最难查的地方：现象只有一句
 * "后端启动失败：File exists"，既看不到前端解包日志，也看不到 Rust 侧日志。
 *
 * hmcut 里也是同样的守卫写法（`if (!fs.accessSync(d)) fs.mkdirSync(d, true)`），
 * 这是本机跑通的惯例，别省。
 */
function ensureDir(dir: string, what: string): void {
  if (fs.accessSync(dir)) {
    return;
  }
  fs.mkdirSync(dir, true);
  hilog.info(DOMAIN, TAG, '已创建 %{public}s：%{public}s', what, dir);
}

/** 递归删目录（rmdirSync 对本机是递归删除）。目录不存在时什么都不做。 */
function removeDirIfExists(dir: string): void {
  if (fs.accessSync(dir)) {
    fs.rmdirSync(dir);
  }
}

/**
 * 清掉同一父目录下**旧版本**的前端产物与解包残骸，只留 `keepName`。
 *
 * 为什么要做（2026-09-18 实测）：前端是按版本号分目录的
 * （`dbx-webui/<WEB_VERSION>`），bump 一次就多一份完整产物 —— 每份约 26 MB。
 * 设备上实测累积了 **12 份（v2…v13）共 311 MB**，而真正在用的只有最新那份。
 *
 * ⚠️ 只删**形状明确**的目标，绝不"清空父目录"：
 *   - `v<数字>`：历史版本目录（本函数存在的理由）
 *   - `*.unpacking`：上次解到一半崩掉留下的残骸（正常路径下 rename 会吃掉它）
 * 其它任何名字（用户或未来版本放的东西）一律不碰 —— 删错东西的代价远大于省几十兆。
 */
function pruneOldWebVersions(webDir: string): void {
  const cut = webDir.lastIndexOf('/');
  if (cut <= 0) {
    return;
  }
  const parent = webDir.substring(0, cut);
  const keep = webDir.substring(cut + 1);
  if (!fs.accessSync(parent)) {
    return;
  }

  let names: string[] = [];
  try {
    names = fs.listFileSync(parent);
  } catch (err) {
    // 列目录失败不该拦住启动：清理是"顺手做的好事"，不是关键路径。
    hilog.warn(DOMAIN, TAG, '列前端产物目录失败，跳过清理：%{public}s', JSON.stringify(err));
    return;
  }

  const removed: string[] = [];
  for (const name of names) {
    if (name === keep) {
      continue;
    }
    // 🔴 必须带档位后缀：`v53-self` / `v53-store` 这类名字（2026-10-20 起两个档位
    //    各打一份）用 `/^v\d+$/` 匹配不到 —— 实测设备上堆了 v53/v54/v55 三份共 78 MB，
    //    一份都没被清掉。
    const isVersionDir = /^v\d+(-(self|store))?$/.test(name);
    const isUnpackingLeftover = name.endsWith('.unpacking');
    if (!isVersionDir && !isUnpackingLeftover) {
      continue;
    }
    const victim = `${parent}/${name}`;
    try {
      removeDirIfExists(victim);
      removed.push(name);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '清理旧前端产物失败（不影响启动）：%{public}s %{public}s', victim, JSON.stringify(err));
    }
  }
  if (removed.length > 0) {
    hilog.info(DOMAIN, TAG, '已清理旧前端产物 %{public}d 份：%{public}s', removed.length, removed.join(', '));
  }
}

/** 把 rawfile 里的前端压缩包解到文件系统，返回产物目录。已解过就跳过。 */
async function ensureWebAssets(context: common.Context, dataDir: string, webDir: string): Promise<string> {
  const indexFile = `${webDir}/index.html`;
  if (fs.accessSync(indexFile)) {
    hilog.info(DOMAIN, TAG, '前端产物已就绪：%{public}s', webDir);
    // 已就绪这条路径也要清 —— 否则老设备上那几百兆永远留着（除非用户重装）。
    pruneOldWebVersions(webDir);
    return webDir;
  }

  // 走到这里说明没有可用的产物。可能是首次启动，也可能是上次解包解到一半
  // 就崩了 —— 后者会在 webDir 里留下一堆没有 index.html 的残骸，必须先清掉，
  // 否则 rename 那一步会因为目标已存在而失败。
  removeDirIfExists(webDir);
  hilog.info(DOMAIN, TAG, '解包前端产物到 %{public}s', webDir);

  const zipPath = `${dataDir}/${WEB_ARCHIVE}`;

  // rawfile → 磁盘。zlib 只能解文件系统里的 zip，读不到包内资源。
  const bytes: Uint8Array = await context.resourceManager.getRawFileContent(WEB_ARCHIVE);
  const zipFile = fs.openSync(zipPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(zipFile.fd, bytes.buffer);
  } finally {
    fs.closeSync(zipFile);
  }

  // 解到临时目录再改名，而不是直接解进 webDir：
  //   1) zlib.decompressFile 对已存在的目标目录会报 File exists，直接解进 webDir
  //      就必然要先建它 —— 那是个死结；
  //   2) "解一半失败"会留下半新半旧的前端，改名是一次原子提交，要么旧要么新。
  const tmpDir = `${webDir}.unpacking`;
  removeDirIfExists(tmpDir);
  fs.mkdirSync(tmpDir, true);

  await zlib.decompressFile(zipPath, tmpDir);

  if (!fs.accessSync(`${tmpDir}/index.html`)) {
    // 解包"成功"但没有 index.html，几乎一定是打包时目录层级放错了
    // （zip 里多一层根目录）。把这条信息抛出去，比让页面白屏好。
    removeDirIfExists(tmpDir);
    throw new Error(`前端产物缺少 index.html：${tmpDir}/index.html`);
  }
  ensureDir(webDir.substring(0, webDir.lastIndexOf('/')), '前端产物父目录');
  fs.renameSync(tmpDir, webDir);

  hilog.info(DOMAIN, TAG, '前端产物解包完成');
  // 新版本已落地（rename 是原子提交），此时再清旧版本最安全：
  // 万一解包失败，前面就抛异常了，不会走到这里把还能用的旧版删掉。
  pruneOldWebVersions(webDir);
  return webDir;
}

/*
 * （2026-11-02 移除）这里原本是 `ensureJre()` / `ensureJvmModules()`：
 * 把 rawfile 里的 jre-min.zip 解到 `<dataDir>/agents/jre-21`，再解一份到 `<dataDir>/jvm`
 * 供嵌入式 JVM（dlopen libjvm.so + JNI_CreateJavaVM）使用。
 *
 * 为什么删：
 *   ① 沙箱里的 ELF **execve 不了** —— 权限位补到 0755 也报
 *      `Operation not permitted (os error 1)`（BinSec 二进制管控，不是权限位问题）；
 *   ② 嵌入式 JVM 那条路 `JNI_CreateJavaVM` 恒返回 -3，且会把宿主进程带崩。
 *
 * 现在 JRE 21 走**私有 HNP**：`/data/app/jre21.org/jre21_<ver>/`，
 * 由 Rust 侧 OHOS-PATCH(0018) 探测并注入 JAVA_HOME / LD_LIBRARY_PATH。
 * ⇒ 包里不再需要 rawfile/jre-min.zip、rawfile/jre-modules、libs/<abi>/jre/**。
 * 详见 docs/OHOS-ENV-NOTES.md §21.6 与 docs/OHOS-CHANGES.md §15。
 */

/**
 * 起后端并等它真正就绪。返回监听端口与两个目录。
 *
 * 抛出的异常 message 里是 Rust 侧给出的原因（端口被占、数据目录不可写……），
 * 页面直接展示即可。
 */
/**
 * 探测 127.0.0.1:<port> 是否空闲 —— 「try-connect」语义：
 * 连得上说明有人监听（占用），连不上（ECONNREFUSED/超时）就当空闲。
 * 不做 bind 试占，避免"探测者自己占着端口"的时序坑。
 */
async function isPortFree(port: number): Promise<boolean> {
  const tcp = socket.constructTCPSocketInstance();
  let busy = false;
  let settled = false;
  const done = (): void => {
    if (!settled) {
      settled = true;
    }
    try {
      tcp.off('connect');
      tcp.off('error');
      tcp.close();
    } catch (e) {
      // 已关闭/未连接：忽略
    }
  };
  return new Promise<boolean>((resolve: (free: boolean) => void): void => {
    tcp.on('connect', (): void => {
      busy = true;
      done();
      resolve(false);
    });
    tcp.on('error', (): void => {
      done();
      resolve(true);
    });
    tcp.connect({
      address: { address: '127.0.0.1', port: port },
      timeout: 400,
    }).then((): void => {
      // connect 只在成功时 resolve；上面的 connect 事件通常先到。
      if (!settled) {
        busy = true;
        done();
        resolve(false);
      }
    }).catch((err: Object): void => {
      if (!settled) {
        done();
        resolve(true);
      }
    });
    // 兜底超时：某些实现下两个回调都可能不来
    setTimeout((): void => {
      if (!settled) {
        done();
        resolve(!busy);
      }
    }, 600);
  });
}

/**
 * 选一个端口：优先固定端口（保证 origin 稳定 → 设置能持久化），全被占才交给系统。
 * 必须在第一次 startServer 前调用（理由见 PINNED_PORTS 注释）。
 */
async function pickPort(dataDir: string): Promise<number> {
  for (let i = 0; i < PINNED_PORTS.length; i++) {
    const candidate = PINNED_PORTS[i];
    if (await isPortFree(candidate)) {
      traceBoot(dataDir, `端口探测：${candidate} 空闲，用它（origin 稳定 = 设置可持久化）`);
      return candidate;
    }
    traceBoot(dataDir, `端口探测：${candidate} 被占，试下一个`);
  }
  traceBoot(dataDir,
    `端口探测：${PINNED_PORTS.join('/')} 全被占 → 退回系统分配；` +
    `⚠️ 本次 origin 会变，前端设置（localStorage/IndexedDB）不会持久化`);
  return 0;
}

/** rawfile 下内置全量驱动离线包的名字（zip，内含 agent-registry.json + 各 jar）。 */
const OFFLINE_ARCHIVE = 'agents-offline.zip';
/**
 * 🔴 内置驱动总开关 —— **2026-10-20 起关闭**，应用回到「驱动按需下载 / 手动导入」。
 *
 * 关掉的理由（两条，都是实测结论，不是取舍）：
 *   1. 包体代价 89 MB → 508 MB，商店下载与审核体验都不划算；
 *   2. **全量导入这条路径的字节码降级一直是坏的**：35 个 jar 保持 Java 21（major 65），
 *      毕昇 JDK 17 只认到 61，JDBC 类驱动全部起不来，前端兜底成
 *      「该驱动需要 Java 17 或更高版本」（上架版 1.2.1 实测同样如此）。
 *      而降级修复（dbx 仓库 5aae67e）只提交了源码、从未重编进 .so。
 *
 * 关掉之后驱动改走**下载安装**路径（`import_tar_zstd_driver_package`），
 * 那条路径 9 月就修好并一直有效 —— 所以这个改动同时**消除了上面的故障**。
 *
 * 要恢复内置：把下面改回 true，并重新生成 resfile/agents-offline.zip
 * （`node tools/build-offline-package.mjs`）。⚠️ 恢复前务必先让离线包里的 jar
 * 在**构建期**降到 major ≤61，否则故障会原样复发。
 */
const BUNDLED_AGENTS_ENABLED = false;
/**
 * 导入完成标记的取名规则。实际文件名是 `bundled-agents-<size>_<mtime>.done`：
 * 指纹进文件名，这样「离线包换了 → 文件名变了 → 重新导入」，且不必读文件内容。
 * （若用固定文件名，覆盖安装保留旧标记，更新的内置包永远不会重新导入。）
 */
const OFFLINE_MARK_PREFIX = 'bundled-agents-';

/**
 * 把随包内置的全量驱动导入后端 —— 首次启动做一次，之后靠标记文件跳过。
 *
 * 为什么要内置：应用市场按「单机 APP」审核，任何联网下载（驱动 jar、JDBC 插件）
 * 都会让「未通过连接公共互联网提供互联网信息服务」这条不成立。把 35 个 JDBC 驱动
 * 和插件一起塞进包里，运行时就没有任何联网下载了。
 *
 * 失败不致命：导入挂了只记日志，应用照常起，用户还能走「手动导入离线包」补救。
 * 启动被一个可选的资源准备卡死是最差的结果。
 */
async function ensureBundledAgents(context: common.Context, dataDir: string, port: number): Promise<void> {
  // resfile 优先：它在安装后就解压到沙箱，直接拿到路径，不必把几百 MB 读进内存。
  // rawfile 那条路（getRawFileContent）会把整个包一次性读成 Uint8Array —— 内置包
  // 有几百 MB，这么干大概率 OOM，所以只作为兜底。
  let zipPath: string = `${context.resourceDir}/${OFFLINE_ARCHIVE}`;
  if (fs.accessSync(zipPath)) {
    hilog.info(DOMAIN, TAG, '内置离线包走 resfile：%{public}s', zipPath);
  } else {
    zipPath = `${dataDir}/${OFFLINE_ARCHIVE}`;
    try {
      const bytes: Uint8Array = await context.resourceManager.getRawFileContent(OFFLINE_ARCHIVE);
      const zip = fs.openSync(zipPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(zip.fd, bytes.buffer);
      } finally {
        fs.closeSync(zip);
      }
      hilog.info(DOMAIN, TAG, '内置离线包由 rawfile 落盘 %{public}s（%{public}d 字节）', zipPath, bytes.length);
    } catch (err) {
      hilog.error(DOMAIN, TAG, '内置离线包不可用（resfile 与 rawfile 都没有），跳过导入：%{public}s', String(err));
      return;
    }
  }

  // 🔴 标记比对的是「离线包指纹」而非「标记文件是否存在」——用指纹做文件名，
  //    判断存在性即可，不必读文件内容。
  //    若只看存在性，覆盖安装（install -r 保留数据）会让内置包更新后旧用户
  //    永远拿不到新内容——加 Phoenix bundle 那次正是踩在这里。
  let stamp: string = 'unknown';
  try {
    const st = fs.statSync(zipPath);
    stamp = `${st.size}_${st.mtime}`;
  } catch (err) {
    hilog.warn(DOMAIN, TAG, '取内置离线包属性失败，用固定指纹继续：%{public}s', String(err));
  }
  const markPath: string = `${dataDir}/bundled-agents-${stamp}.done`;
  if (fs.accessSync(markPath)) {
    hilog.info(DOMAIN, TAG, '内置驱动已导入过（指纹 %{public}s），跳过', stamp);
    return;
  }

  const res = await importOfflinePackage(port, zipPath);
  if (res.status >= 200 && res.status < 300) {
    const mark = fs.openSync(markPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(mark.fd, new Date().toISOString());
    } finally {
      fs.closeSync(mark);
    }
    hilog.info(DOMAIN, TAG, '内置驱动导入完成：%{public}s', res.body);
  } else {
    // 不写标记 —— 下次启动再试一次，而不是永久放弃。
    hilog.error(DOMAIN, TAG, '内置驱动导入失败：HTTP %{public}d %{public}s', res.status, res.body);
  }
}

/**
 * 一次性迁移：清掉「内置驱动时代」留下的驱动文件。
 *
 * 为什么必须清（2026-10-20 实测链）：
 *   1.2.1 及更早版本把 35 个 JDBC jar 随包内置、首次启动全量导入。那批 jar 是
 *   Java 21 字节码（major 65），设备上的毕昇 JDK 17 只认到 61，而全量导入路径
 *   又漏了降级 —— 它们**从落地那天起就起不来**。
 *   移除内置后新装的驱动走下载路径（会降到 61），但**覆盖安装不会删旧文件**：
 *   `is_driver_installed()` 只看「jar 存在且是合法 zip」，于是老用户升级后
 *   仍显示 35 个「已安装」，一连就报「需要 Java 17」，而且他不会想到要重装。
 *
 * 幂等性：标记 `bundled-agents-<size>_<mtime>.done` 只在**内置导入成功后**写一次，
 * 关掉内置后不再生成 ⇒ 清掉一次就永久不再触发，不会误删用户后来下载的驱动。
 *
 * 🔴 必须带 `BUNDLED_AGENTS_ENABLED` 守卫：将来若恢复内置，这段迁移会把
 *    刚导入的好数据当成「老数据」删掉。
 */
function migrateLegacyBundledAgents(dataDir: string): boolean {
  if (BUNDLED_AGENTS_ENABLED) {
    return false;
  }
  let marks: string[] = [];
  try {
    if (!fs.accessSync(dataDir)) {
      return false;
    }
    marks = fs.listFileSync(dataDir)
      .filter((name: string) => name.startsWith(OFFLINE_MARK_PREFIX) && name.endsWith('.done'));
  } catch (err) {
    hilog.warn(DOMAIN, TAG, '检查内置驱动遗留标记失败（跳过迁移）：%{public}s', String(err));
    return false;
  }
  if (marks.length === 0) {
    return false;
  }
  for (const name of marks) {
    try {
      fs.unlinkSync(`${dataDir}/${name}`);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '删除遗留标记失败：%{public}s %{public}s', name, String(err));
    }
  }
  const agentsDir: string = `${dataDir}/agents`;
  try {
    removeDirIfExists(agentsDir);
    hilog.info(DOMAIN, TAG, '已清理内置驱动时代的旧数据（%{public}d 个标记）：%{public}s',
      marks.length, agentsDir);
  } catch (err) {
    hilog.error(DOMAIN, TAG, '清理旧驱动目录失败（不影响启动）：%{public}s', String(err));
  }
  return true;
}

export async function startBackend(context: common.Context): Promise<BackendInfo> {
  const dataDir = dataDirOf(context);
  hilog.info(DOMAIN, TAG, '启动后端：dataDir=%{public}s', dataDir);
  ensureDir(dataDir, '数据目录');

  // 一次性迁移：清掉内置驱动时代的坏 jar（必须在后端起来之前做，
  // 否则它已经把 agents/state.json 读进内存了）。
  const cleanedLegacyAgents: boolean = migrateLegacyBundledAgents(dataDir);

  const abi: number = dbxshell.abiVersion();
  if (abi !== 1) {
    // ABI 对不上时后端行为不可预期，早点说清楚，别让它以奇怪的方式失败。
    throw new Error(`后端 ABI 版本不匹配：桥期望 1，实际 ${abi}`);
  }
  hilog.info(DOMAIN, TAG, 'NAPI 桥就绪，ABI v%{public}d', abi);

  const webDir: string = await ensureWebAssets(context, dataDir, webDirOf(context));
  hilog.info(DOMAIN, TAG, '前端产物就绪：%{public}s', webDir);

  // JRE 不再由宿主解压（2026-11-02 移除 ensureJre）。
  // 沙箱里的 ELF execve 不了，JRE 21 改走**私有 HNP**，Rust 侧启动时自己探测
  // `/data/app/jre21.org/jre21_<ver>/` 并注入 JAVA_HOME / LD_LIBRARY_PATH，
  // 时机在它读环境变量之前，不需要宿主配合。
  // 判据：server.log 里 `Java 运行时: JAVA_HOME=…（私有 HNP）`。

  // 端口必须是**第一次** startServer 的入参（Rust 侧 OnceLock，见 PINNED_PORTS）。
  const port: number = await pickPort(dataDir);
  hilog.info(DOMAIN, TAG, '拉起内嵌服务…（端口 %{public}d，0=系统分配）', port);
  const bound: number = await dbxshell.startServer(dataDir, webDir, port);
  hilog.info(DOMAIN, TAG, '后端就绪，端口 %{public}d', bound);

  // 后端起来了才能导入 —— 导入走的是它自己的 HTTP 接口。
  // 失败不抛：内置驱动是"应该成功"的事，但不该因此让应用起不来。
  //
  // 🔴 2026-10-20：内置驱动已撤（BUNDLED_AGENTS_ENABLED = false），此处不再导入。
  //    原因见 OFFLINE_ARCHIVE 上方的说明。
  if (BUNDLED_AGENTS_ENABLED) {
    try {
      await ensureBundledAgents(context, dataDir, bound);
    } catch (err) {
      hilog.error(DOMAIN, TAG, '内置驱动导入异常（不阻塞启动）：%{public}s', String(err));
    }
  }

  return { port: bound, dataDir: dataDir, webDir: webDir, cleanedLegacyAgents: cleanedLegacyAgents };
}

/** 请求后端优雅关停。返回 true 表示已停止。 */
export async function stopBackend(): Promise<boolean> {
  const rc: number = await dbxshell.stopServer(8000);
  return rc === 0;
}

/** 当前状态。 */
export function backendStatus(): BackendStatus {
  return dbxshell.status() as BackendStatus;
}

/** 后端实际端口；未就绪时为 0。 */
export function backendPort(): number {
  return dbxshell.port();
}

/**
 * 启动时间线探针（临时诊断用，与 EntryAbility 的几何探针同源）。
 *
 * 用途：把"冷启动到底慢在哪一段"量出来。原先只有 EntryAbility 里的 geoprobe，
 * 而真正的空白在 Web 加载段（内核初始化 + 首屏 JS 解析 + Vue 挂载），
 * 那一段只有 UI 侧看得见。
 *
 * reset=true 时清空重写；默认 append，让多轮启动累积在一个文件里便于横向对比。
 * （目前调用方都不用 reset。）
 *
 * **和 hilog 的区别**：hilog 是全局环形缓冲，应用启动噪音几秒能刷掉 9000 行
 * （见 docs/OHOS-ENV-NOTES.md §7.4），事后抓不到；文件探针能留到下次启动。
 */
export function traceBoot(dataDir: string, label: string, reset: boolean = false): void {
  try {
    const path = `${dataDir}/boot-trace.log`;
    const mode: number = reset
      ? fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC
      : fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND;
    const fd = fs.openSync(path, mode);
    try {
      fs.writeSync(fd.fd, `${new Date().toISOString()} ${label}\n`);
    } finally {
      fs.closeSync(fd);
    }
  } catch (error) {
    hilog.warn(DOMAIN, TAG, '写启动探针失败：%{public}s', String(error));
  }
}

/**
 * 解析启动瞬间应使用的深浅色（同步读磁盘，供窗口底色、启动遮罩与导航条共用）。
 *
 * 优先级：
 *   1. `<dataDir>/prefs-mirror.json` 里的 `dbx-theme`：
 *      - `'dark'`  → true（系统浅色 + 应用内强制深色时启动即深色，不闪白）
 *      - `'light'` → false（系统深色 + 应用内强制浅色时启动即浅色）
 *      - `'system'` 或缺省 → 跟随 `systemDark`
 *      - 自定义主题名 → 读 `<dataDir>/last-page-dark.txt` 兜底，再退回 `systemDark`
 */
export function resolveInitialDarkMode(dataDir: string, systemDark: boolean): boolean {
  try {
    const mirrorPath: string = `${dataDir}/prefs-mirror.json`;
    if (fs.accessSync(mirrorPath)) {
      const raw: string = fs.readTextSync(mirrorPath);
      const parsed: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const themeVal: Object | undefined = parsed['dbx-theme'];
      if (typeof themeVal === 'string') {
        if (themeVal === 'dark') {
          return true;
        }
        if (themeVal === 'light') {
          return false;
        }
        if (themeVal === 'system' || themeVal.length === 0) {
          return systemDark;
        }
        // 自定义配色：读取上次页面实际渲染的明暗结果
        const lastPath: string = `${dataDir}/last-page-dark.txt`;
        if (fs.accessSync(lastPath)) {
          const v: string = fs.readTextSync(lastPath).trim();
          if (v === '1') {
            return true;
          }
          if (v === '0') {
            return false;
          }
        }
      }
    }
  } catch (error) {
    hilog.warn(DOMAIN, TAG, '读取启动主题配置失败，回落系统深浅色：%{public}s', String(error));
  }
  return systemDark;
}

/** 持久化页面最近一次实际渲染的深浅色（供自定义主题下次冷启动复原）。 */
export function saveLastPageDark(dataDir: string, isDark: boolean): void {
  if (dataDir.length === 0) {
    return;
  }
  try {
    if (!fs.accessSync(dataDir)) {
      fs.mkdirSync(dataDir, true);
    }
    const fd = fs.openSync(`${dataDir}/last-page-dark.txt`,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(fd.fd, isDark ? '1' : '0');
    } finally {
      fs.closeSync(fd);
    }
  } catch (error) {
    // 非关键存档，失败忽略
  }
}

/** 读 server.log 的末尾。Rust 侧日志落在文件里，这是排障的主入口。 */
export function readLogTail(dataDir: string): string {
  const logPath = `${dataDir}/server.log`;
  try {
    if (!fs.accessSync(logPath)) {
      return '(还没有日志文件)';
    }
    const size: number = fs.statSync(logPath).size;
    const readBytes: number = size > LOG_TAIL_BYTES ? LOG_TAIL_BYTES : size;
    if (readBytes <= 0) {
      return '(日志为空)';
    }
    const buffer = new ArrayBuffer(readBytes);
    const file = fs.openSync(logPath, fs.OpenMode.READ_ONLY);
    try {
      fs.readSync(file.fd, buffer, { offset: size - readBytes, length: readBytes });
    } finally {
      fs.closeSync(file);
    }
    const decoder = util.TextDecoder.create('utf-8');
    return decoder.decodeToString(new Uint8Array(buffer));
  } catch (error) {
    return `读取日志失败：${JSON.stringify(error)}`;
  }
}
