/*
 * dbx-ohos 主页面：先把进程内后端拉起来，再让 ArkWeb 从它的地址加载 UI。
 *
 * 这个页面本身没有业务逻辑 —— 业务全在 dbx 自己的前端里（apps/desktop 的 Vue 产物）。
 * 它只负责两件事：
 *   1) 把"后端起来了没有"讲清楚：起不来时把 Rust 侧的原因和 server.log 的尾部直接摆出来，
 *      而不是留一个白屏让人猜；
 *   2) 在后端就绪到 dbx 界面画出来之间那段空窗里，用原生遮罩顶住。
 *
 * 关于第 2 点（2026-09-17 实测）：窗口创建到后端监听只要 207ms，但 ArkWeb 那一段
 * （内核初始化 + 首屏约 2MB JS 解析 + Vue 挂载）要一两秒，期间窗口里只有
 * index.html 自带的 `#root:empty::after { content: "Loading…" }` —— 一行居中的小灰字，
 * 看着就是"空白"。详见 docs/OHOS-ENV-NOTES.md §16。
 *
 * 曾经在这里挂过一个原生「导入数据库文件」悬浮入口（DocumentViewPicker → 沙箱 → 建连接）。
 * 已撤除：dbx 的 SQLite 连接要的是文件路径，而 81 个 db_type 里 runtimeMode=file 的
 * 只有 sqlite / duckdb 两个 —— 不连本地文件库的场景下它永远是噪音。
 * 实现保留在 common/importer.ets 与 common/dbxapi.ets（未被引用），备用。
 */

import { webview } from '@kit.ArkWeb';
import { common, bundleManager, Want } from '@kit.AbilityKit';
import { mediaquery } from '@kit.ArkUI';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { BackendInfo, dataDirOf, readLogTail, resolveInitialDarkMode, startBackend, traceBoot } from '../common/backend';
// 宿主桥：把"上游只有桌面端才有"的能力按需桥给页面（见 docs/OHOS-HOST-BRIDGE.md）。
import { BRIDGE_VERSION, HostBridge, bridgeInjectScript, resetBridgeTrace, traceBridge }
  from '../common/hostbridge';

const DOMAIN = 0xD0B0;
const TAG = 'DBX-OHOS';

/** 页面阶段。刻意用字符串而不是枚举：它同时要显示给用户看。 */
type Phase = 'starting' | 'ready' | 'failed';

/** 遮罩兜底时长。onPageEnd 万一不触发（页面加载被拦、资源坏掉），不能让遮罩永久盖住界面。 */
const SPLASH_FALLBACK_MS = 8000;

@Entry
@Component
struct Index {
  @State phase: Phase = 'starting';
  @State url: string = '';
  @State failure: string = '';
  @State logTail: string = '';
  @State showLog: boolean = false;
  /**
   * dbx 首屏是否已经画出来 —— 用 onFirstContentfulPaint 判定。
   *
   * 2026-09-17 实测时间线（两轮冷启动一致）：
   *   backendReady → onPageBegin  ≈ 500ms
   *   onPageBegin  → onPageEnd    ≈ 250ms   ← 页面 load 完成，但界面还没出来
   *   FCP                         = 2745ms  ← 比 onPageEnd 晚 2.16s
   *
   * 差这 2 秒是因为 dbx 首屏的关键 chunk（App 950KB / api 898KB）是**动态 import** 的，
   * Vue 的 mount 发生在 onPageEnd 之后。所以只能用 FCP 撤启动页：用 onPageEnd 会在
   * 界面出来前 2 秒就撤掉，等于没盖。
   */
  @State webReady: boolean = false;

  /**
   * 有一次「旧版内置驱动已清理」需要告知用户（见 showLegacyCleanupDialog）。
   *
   * 由 boot() 置位、首屏绘制后消费并复位 —— 不直接在那时弹，是为了避开启动遮罩。
   */
  @State legacyCleanupPending: boolean = false;

  /**
   * 系统启动页（startWindowIcon）是否已经撤掉。
   *
   * 与 webReady 是**两个阶段**，别混：
   *   splashGone=false → 系统启动页（DBX 图标）盖着，用户看到的是图；
   *   splashGone=true  → 由应用自己的遮罩（加载动画）接管；
   *   webReady=true    → 遮罩也撤，界面出来。
   *
   * 2026-09-19 改：韩老师反馈启动耗时长、期间屏幕上什么都没有（系统启动页是静态的）。
   * 于是把交接点**提前**——遮罩（转圈）一画出来就撤系统启动页，动画立刻可见，
   * 而不是像之前那样让静态图标一直盖到首屏绘制为止。
   */
  @State splashGone: boolean = false;

  /** 遮罩上的阶段文案（启动耗时几秒，写清在干什么，别让用户以为卡死）。 */
  @State bootStage: string = '正在启动本地服务…';

  /**
   * 当前启动遮罩 / Web 底层 / 失败页的明暗态。
   * 启动瞬间同步读取系统深浅色（与 start_window_background 无缝衔接，避免深色下闪白），
   * 页面挂载后由 hostBridge.windowDecorDark 回推实际主题（兼容应用内强制深/浅色）。
   */
  @State isDarkMode: boolean = false;
  private darkModeQuery: mediaquery.MediaQueryListener | undefined = undefined;
  private darkModeListener: ((result: mediaquery.MediaQueryResult) => void) | undefined = undefined;
  private pageThemeSynced: boolean = false;

  private controller: webview.WebviewController = new webview.WebviewController();

  private info: BackendInfo | undefined = undefined;
  private splashFallback: number = -1;

  /** 「盯 DBX 启动门」的轮询句柄与次数（见 watchStartupGate）。 */
  private gatePollTimer: number = -1;
  private gatePollTries: number = 0;

  // ---- 宿主桥 ----
  /** 挂成 window.__dbxHost 的代理对象（通道见 common/hostbridge.ets 文件头）。 */
  private hostBridge: HostBridge = new HostBridge();

  /**
   * 本应用对外版本号 —— **唯一来源是 AppScope/app.json5 的 versionName**。
   *
   * 关于页的「本应用版本」读的就是它（经注入脚本的 `__DBX_HARMONY__.appVersion`）。
   * 之前那一栏写死在产物里（`1.0.0`），发到 1.2.2 都没变过，别再走回头路。
   */
  private appVersionName(): string {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      return info.versionName;
    } catch (err) {
      hilog.warn(0x0000, 'dbx', '取 versionName 失败：%{public}s', JSON.stringify(err));
      return '0.0.0';
    }
  }

  /**
   * 一次性迁移提示（对应 backend.ets 的 migrateLegacyBundledAgents）。
   *
   * 用**确认弹窗**而不是 Toast：这件事会改变用户看到的驱动列表（从「已安装」
   * 变空），必须让他明确知道发生了什么、以及下一步该做什么，而不是一闪而过。
   * 弹窗不带取消项 —— 没有可选项，只有「知道了」。
   */
  private showLegacyCleanupDialog(): void {
    try {
      this.getUIContext().showAlertDialog({
        title: '旧版驱动已清理',
        message: '为修复 Java 兼容问题，旧版本内置的驱动已移除。\n\n'
          + '需要的驱动请在「驱动店」重新下载 —— 下载时会自动适配本机 Java 版本，'
          + '之前装不上的 Oracle、达梦、金仓等驱动这次可以正常使用。',
        autoCancel: false,
        confirm: {
          value: '知道了',
          action: () => {
          }
        }
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '清理提示弹窗失败：%{public}s', JSON.stringify(err));
    }
  }

  /**
   * 用系统浏览器打开外链。   *
   * 关于页的「作者其他应用」是 AppGallery 商品页，在 ArkWeb 里直接导航会把整个界面
   * 顶掉（用户回不来）。所以 onLoadIntercept 拦下来交给系统处理。
   */
  private openInBrowser(url: string): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const want: Want = {
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: url
      };
      ctx.startAbility(want).catch((err: BusinessError) => {
        hilog.warn(0x0000, 'dbx', '打开外链失败：%{public}s', JSON.stringify(err));
      });
    } catch (err) {
      hilog.warn(0x0000, 'dbx', '打开外链异常：%{public}s', JSON.stringify(err));
    }
  }
  /**
   * 注入脚本的生效 URL 规则。
   *
   * 两条一起给：`*`（赌通配）与**运行期算出来的精确 origin**（必然正确）。
   * 我们的端口每次冷启动都变，所以精确 origin 只能在 boot 拿到端口之后再算。
   * P0 实测：注入生效；未区分是哪条匹配 —— 实践上不必区分。
   */
  private scriptRules: Array<string> = [];
  /**
   * 启动流程的重入守卫。
   *
   * 实测日志里同一轮出现过两次"后端启动失败"（间隔 2.2s），说明 boot() 会被
   * 触发多次。后端是进程内单例，第二次启动本来就会失败 —— 那会在界面上把一次
   * 正常的首次启动显示成失败。用一个标志位把重复调用挡在门外。
   */
  private booting: boolean = false;

  aboutToAppear(): void {
    const context = getContext(this) as common.UIAbilityContext;
    const dataDir: string = dataDirOf(context);
    const sysDark: boolean = this.initColorModeWatch(dataDir);
    // 启动探针的第一枪。刻意**不** reset：boot-trace.log 会累积多轮启动，
    // 便于对比"改动之后是不是真的快了"（同一次改动前后各跑一轮即可）。
    traceBoot(dataDir, `Index.aboutToAppear dark=${this.isDarkMode} (sys=${sysDark})`);
    this.boot();
  }

  /** 启动瞬间同步解析明暗模式（优先应用已存 dbx-theme，未设/system 才跟随系统）并订阅变化。 */
  private initColorModeWatch(dataDir: string): boolean {
    let sysDark: boolean = false;
    try {
      const mq: mediaquery.MediaQueryListener = mediaquery.matchMediaSync('(dark-mode: true)');
      sysDark = mq.matches === true;
      const listener = (result: mediaquery.MediaQueryResult): void => {
        if (!this.pageThemeSynced) {
          this.isDarkMode = resolveInitialDarkMode(dataDir, result.matches === true);
        }
      };
      this.darkModeQuery = mq;
      this.darkModeListener = listener;
      mq.on('change', listener);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, '读取系统明暗模式失败：%{public}s', String(error));
    }
    this.isDarkMode = resolveInitialDarkMode(dataDir, sysDark);
    this.hostBridge.setOnThemeChange((isDark: boolean): void => {
      this.pageThemeSynced = true;
      this.isDarkMode = isDark;
    });
    return sysDark;
  }

  aboutToDisappear(): void {
    this.hostBridge.setOnThemeChange(undefined);
    if (this.darkModeQuery !== undefined && this.darkModeListener !== undefined) {
      try {
        this.darkModeQuery.off('change', this.darkModeListener);
      } catch (error) {
        // 销毁阶段解绑异常忽略
      }
      this.darkModeQuery = undefined;
      this.darkModeListener = undefined;
    }
    if (this.splashFallback !== -1) {
      clearTimeout(this.splashFallback);
      this.splashFallback = -1;
    }
    if (this.gatePollTimer !== -1) {
      clearInterval(this.gatePollTimer);
      this.gatePollTimer = -1;
    }
  }

  /**
   * Web 侧文件选择的宿主实现（onShowFileSelector 回调）。
   * 流程：DocumentViewPicker 选文件 → 复制进沙箱 cache → handleFileList 交回页面。
   * 🔴 不能把 datashare URI 直接交给页面：ArkWeb 读它报
   *    `open datashare for read file is not valid`（社区实测坑）；
   *    复制成沙箱路径后页面拿到的 File 才可读。
   * 🔴 文件名必须保留原名：前端靠扩展名判格式（.json/.csv）、靠文件名生成目标表名。
   */
  private async pickWebFiles(event: ESObject): Promise<void> {
    const dataDir = this.info !== undefined ? this.info.dataDir : '';
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const opts = new picker.DocumentSelectOptions();
      // 导入向导「新建表」模式是多选；给个宽上限，单选场景用户只选一个即可。
      opts.maxSelectNumber = 10;
      const uris = await new picker.DocumentViewPicker(context).select(opts);
      if (uris === undefined || uris.length === 0) {
        traceBridge(dataDir, '[filepick] 用户取消 / 无结果');
        event.result.handleFileList([]);
        return;
      }
      // 每次选择一个独立子目录，避免同名互踩；cache 目录系统可回收，不做清扫。
      const sub = `${context.cacheDir}/webpick/${Date.now()}`;
      fs.mkdirSync(sub, true);
      const out: Array<string> = [];
      for (let i = 0; i < uris.length; i++) {
        const raw = uris[i];
        let name = raw.substring(raw.lastIndexOf('/') + 1);
        const q = name.indexOf('?');
        if (q >= 0) {
          name = name.substring(0, q);
        }
        try {
          name = decodeURIComponent(name).replace(/\//g, '_');
        } catch (e2) {
          // 编码异常就保留原样，别让一个文件拖垮整批
        }
        if (name.length === 0) {
          name = 'pick';
        }
        const dst = `${sub}/${name}`;
        const src = fs.openSync(raw, fs.OpenMode.READ_ONLY);
        try {
          fs.copyFileSync(src.fd, dst);
        } finally {
          fs.closeSync(src);
        }
        out.push(dst);
        traceBridge(dataDir, `[filepick] ${raw} → ${dst} (${fs.statSync(dst).size}B)`);
      }
      event.result.handleFileList(out);
    } catch (e) {
      const err = e as BusinessError;
      traceBridge(dataDir, `[filepick] 失败 code=${err.code} ${err.message}`);
      try {
        event.result.handleFileList([]);
      } catch (e3) {
        // 页面请求可能已失效，忽略
      }
    }
  }

  private async boot(): Promise<void> {
    if (this.booting || this.phase === 'ready') {
      hilog.info(DOMAIN, TAG, '忽略重复的启动请求（booting=%{public}s phase=%{public}s）',
        String(this.booting), this.phase);
      return;
    }
    this.booting = true;
    this.phase = 'starting';
    this.bootStage = '正在启动本地服务…';
    this.failure = '';
    this.logTail = '';
    try {
      const context = getContext(this) as common.UIAbilityContext;
      const info: BackendInfo = await startBackend(context);
      this.info = info;
      traceBoot(info.dataDir, `backendReady port=${info.port}`);
      // 升级用户会丢掉「内置驱动时代」那批坏 jar（它们从来跑不起来）。驱动店会
      // 从「35 个已安装」变空，必须主动说明，否则会被当成数据损坏。
      // 这里只置标志，**弹窗留到首屏绘制之后**（onFirstContentfulPaint）再弹，
      // 否则会被启动遮罩盖住、或者用户还没看到界面就先被拦住。
      if (info.cleanedLegacyAgents) {
        this.legacyCleanupPending = true;
      }
      // ---- 宿主桥：挂代理 + 准备注入规则（必须赶在 Web 组件创建之前）----
      resetBridgeTrace(info.dataDir);
      this.hostBridge.setDataDir(info.dataDir);
      this.hostBridge.setController(this.controller);
      this.hostBridge.setContext(context);
      // 🔴 重启后 picker 授予的目录权限处于未激活状态，必须在任何读操作**之前**异步激活
      //    （桥上读目录是同步直返的，等读失败再补就晚了）。没有历史授权时它不做 IO。
      this.hostBridge.warmUp();
      this.scriptRules = ['*', `http://127.0.0.1:${info.port}`];
      traceBridge(info.dataDir,
        `bridge 准备挂载 origin=http://127.0.0.1:${info.port} rules=[${this.scriptRules.join(' | ')}]`);
      // 必须从后端这个源加载：dbx 前端全部走相对路径 /api/...，没配 CORS，
      // 换任何别的源都会被浏览器拦掉。
      this.url = `http://127.0.0.1:${info.port}/`;
      // 后端已就绪，接下来是 Web 首屏（实测比 onPageEnd 还晚 ~2s，关键 chunk 是动态 import）
      this.bootStage = '正在加载界面…';
      this.phase = 'ready';
      this.armSplashFallback(info.dataDir);
    } catch (error) {
      const err = error as BusinessError;
      this.failure = err.message !== undefined ? err.message : JSON.stringify(error);
      hilog.error(DOMAIN, TAG, '后端启动失败：%{public}s', this.failure);
      const context = getContext(this) as common.UIAbilityContext;
      this.logTail = readLogTail(this.info !== undefined ? this.info.dataDir : dataDirOf(context));
      this.phase = 'failed';
      // 失败界面必须能看见 —— 系统启动页与遮罩都要撤掉（遮罩会盖住错误详情）。
      this.webReady = true;
      this.dismissStartWindow(dataDirOf(context), '后端启动失败');
    } finally {
      this.booting = false;
    }
  }

  /**
   * 盯 DBX 自己的启动门（`[data-startup-loading]`，文案「正在启动 DBX…」）。
   *
   * 它由前端 StartupGate 控制，要等 initApp 跑完才撤（实测 ~2s）。我们这层 ArkUI
   * 遮罩如果按 FCP（~0.4s）就撤，用户会先看到我们的转圈、再看到 DBX 的转圈 ——
   * 2026-11-03 韩老师反馈的「启动有两个转圈页面」就是这个。
   *
   * 所以 FCP 之后改为**轮询它的存在性**：门没了才撤我们的遮罩（全程只有一个加载页）。
   * 40 次 × 150ms = 6s 封顶；再不行还有 armSplashFallback 的 8s 兜底。
   */
  private watchStartupGate(dataDir: string): void {
    if (this.gatePollTimer !== -1) {
      return;
    }
    const script: string =
      "!!(window.__DBX_GATE_GONE__ === 1 || !document.querySelector('[data-startup-loading]'))";
    this.gatePollTimer = setInterval(() => {
      this.gatePollTries += 1;
      this.controller.runJavaScript(script).then((result: string) => {
        if (result === 'true') {
          this.dismissWebMask(dataDir, `DBX 启动门已撤（第 ${this.gatePollTries} 次探测）`);
        } else if (this.gatePollTries >= 40) {
          this.dismissWebMask(dataDir, '轮询超时 6s');
        }
      }).catch(() => {
        if (this.gatePollTries >= 40) {
          this.dismissWebMask(dataDir, '轮询异常兜底');
        }
      });
    }, 150);
  }

  /** 撤掉我们这层遮罩（= webReady），并消费「旧驱动已清理」提示。幂等。 */
  private dismissWebMask(dataDir: string, reason: string): void {
    if (this.gatePollTimer !== -1) {
      clearInterval(this.gatePollTimer);
      this.gatePollTimer = -1;
    }
    if (this.webReady) {
      return;
    }
    this.webReady = true;
    if (dataDir.length > 0) {
      traceBoot(dataDir, `撤遮罩：${reason}`);
    }
    // 遮罩已撤、界面出来了 —— 这时告知「旧驱动被清理」才看得见。
    if (this.legacyCleanupPending) {
      this.legacyCleanupPending = false;
      this.showLegacyCleanupDialog();
    }
  }

  /**
   * 给遮罩上保险：到点还没等到首屏就把遮罩一起撤掉，宁可露出半成品也不能一直盖着。
   */
  private armSplashFallback(dataDir: string): void {
    this.splashFallback = setTimeout(() => {
      if (!this.webReady) {
        traceBoot(dataDir, `遮罩兜底撤除（${SPLASH_FALLBACK_MS}ms 内没等到首屏绘制）`);
        this.dismissStartWindow(dataDir, '超时兜底');
        this.webReady = true;
      }
    }, SPLASH_FALLBACK_MS);
  }

  /**
   * 撤掉系统启动页（把屏幕交给应用自己的遮罩）。
   *
   * 幂等：靠 splashGone 去重。**注意不要在这里动 webReady** —— 那是「界面已就绪、
   * 连遮罩一起撤」的意思，两者混用会让遮罩永远不显示（之前的版本就是这样）。
   */
  private dismissStartWindow(dataDir: string, reason: string): void {
    if (this.splashGone) {
      return;
    }
    this.splashGone = true;
    traceBoot(dataDir, `撤系统启动页：${reason}`);
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      ctx.windowStage.removeStartingWindow().catch((error: BusinessError): void => {
        traceBoot(dataDir, `撤启动页失败：${error.code} ${error.message}`);
      });
    } catch (error) {
      const e = error as BusinessError;
      traceBoot(dataDir, `撤启动页异常：${e.code} ${e.message}`);
    }
  }

  /**
   * 后端启动中（Web 还没开始加载）的兜底界面。
   *
   * 正常情况下看不见它 —— 系统启动页盖在上面，直到 Web 首屏绘制才撤
   * （见 dismissStartWindow）。只有在启动页被提前撤掉时才露出来。
   */
  /**
   * 启动遮罩：**只有加载动画，不画 logo**。
   *
   * 2026-09-19 韩老师定：「加个加载动画，不用跟 logo 融合」——
   * 之前那版在遮罩里复刻系统启动页的大 logo，两个渲染器各画一遍，靠像素对齐必然有残差
   * （实测系统按屏高 26.5% 画、本机 ArkUI 数值≈物理像素 1:1，一算错就"图标往下错位"）。
   * 现在只画转圈 + 文案：跟系统启动页的衔接就是「图标淡出 → 这里开始转」，
   * 不存在对不齐的问题。
   *
   * onAppear 是**交接点**：ArkUI 把自己这一帧挂上（它在系统启动页下面），
   * 此时才撤系统启动页，屏幕上立刻就是转圈，中间不会露空白。
   */
  @Builder
  splashView() {
    Column({ space: 18 }) {
      LoadingProgress()
        .width(56)
        .height(56)
        .color(this.isDarkMode ? '#4DA3FF' : '#0A59F7')
      Text(this.bootStage)
        .fontSize(14)
        .fontColor(this.isDarkMode ? '#D4D6DC' : '#666870')
      Text('首次启动需要初始化驱动，可能多等几秒')
        .fontSize(12)
        .fontColor(this.isDarkMode ? '#6E727C' : '#A8ABB2')
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.isDarkMode ? '#131416' : '#FFFFFF')
    .animation({ duration: 180, curve: Curve.EaseOut })
    .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
    .onAppear(() => {
      const dataDir = this.info !== undefined ? this.info.dataDir : dataDirOf(getContext(this) as common.UIAbilityContext);
      // 稍等一帧再撤：ArkUI 刚 onAppear、首帧还没合成完，立即撤会有极短的闪烁。
      // 32ms（约 2 帧）足够，尽快把浅色系统下的白色预启动窗交给深色遮罩。
      setTimeout(() => {
        this.dismissStartWindow(dataDir, '遮罩已上屏（加载动画可见）');
      }, 32);
    })
  }

  @Builder
  failureView() {
    Column({ space: 12 }) {
      Text('后端启动失败')
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor(this.isDarkMode ? '#F87171' : '#D32F2F')
      Text(this.failure)
        .fontSize(14)
        .fontColor(this.isDarkMode ? '#D4D6DC' : '#333333')
        .textAlign(TextAlign.Center)
        .padding({ left: 24, right: 24 })

      Row({ space: 12 }) {
        Button('重试').onClick(() => {
          this.boot();
        })
        Button(this.showLog ? '收起日志' : '查看日志').onClick(() => {
          if (!this.showLog) {
            // 每次展开都重新读：日志是排障时唯一的现场，不能给一份过期的。
            const context = getContext(this) as common.UIAbilityContext;
            const dataDir = this.info !== undefined ? this.info.dataDir : dataDirOf(context);
            this.logTail = readLogTail(dataDir);
          }
          this.showLog = !this.showLog;
        })
      }
      .margin({ top: 8 })

      if (this.showLog) {
        Scroll() {
          Text(this.logTail)
            .fontSize(11)
            .fontFamily('monospace')
            .fontColor(this.isDarkMode ? '#C7CBD4' : '#333333')
            .textAlign(TextAlign.Start)
            .width('100%')
        }
        .width('92%')
        .layoutWeight(1)
        .padding(8)
        .backgroundColor(this.isDarkMode ? '#1E2026' : '#F5F5F5')
        .borderRadius(8)
        .margin({ bottom: 12 })
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.isDarkMode ? '#131416' : '#FFFFFF')
  }

  build() {
    Stack() {
      Column() {
        if (this.phase === 'ready') {
          Web({ src: this.url, controller: this.controller })
            // 🔴 必须用 `CacheMode.Online`（走网络、不缓存），**不是** `None`。
            //    枚举语义极易看错（SDK 原文）：
            //      Default = 0  缓存未过期就用缓存，否则走网络；
            //      None    = 1  **只要有缓存就用缓存**（cache-first！设它会加重问题）；
            //      Online  = 2  **走网络、不缓存** ← 我们要的。
            //    为什么必须关：前端全部由**本机** HTTP 服务提供（127.0.0.1），缓存零收益，
            //    却会造成极隐蔽的故障：端口固定 → origin 固定 → 换装新版本后资源 URL 不变，
            //    webview 直接吃旧 JS ⇒「补丁明明在设备上、界面行为却是旧的」
            //    （v33→v36 驱动页「选择」按钮删不掉，真是这个原因；当时误设 None 反而加重）。
            .cacheMode(CacheMode.Online)
            // 🔴 ArkWeb 把缩放拆成**两套开关**（官方《使用Web组件管理网页缩放》），
            //    `devecocli docs read .../web-scale-zoom`）。**两个都必须放开**：
            //
            //    · zoomAccess(true)  → 手势缩放 + zoom 类 API 的总开关。
            //      官方原文：「使用 zoom、zoomIn、zoomOut 接口控制页面缩放时，必须设置
            //      zoomAccess 为 true；为 false 时 zoom 类接口会抛出异常 17100004」。
            //
            //    · zoomControlAccess(true) → Ctrl+滚轮 / 触摸板 / Ctrl+'-'/'+'。
            //      🔴 2026-12-13 实测：这里设 false 时 `controller.zoom()` **静默失效**
            //      —— 不抛异常，但探针显示页面侧判据一个都没变：
            //        factor=1    dpr=1.8999 innerW=1284 innerH=839 vvScale=1 docFontSize=16px
            //        factor=0.75 dpr=1.8999 innerW=1284 innerH=839 vvScale=1 docFontSize=16px
            //      官方 AIPageInteraction 文档写明 setZoomLevel「等价于 CTRL+Wheel 缩放」
            //      —— zoom() 与 Ctrl+Wheel 同一条路，被这个开关静默拦掉。
            //      这就是 2026-11-11 那个回归的第二层：zoomAccess(false) 让它抛异常，
            //      zoomControlAccess(false) 让它静默失效。
            //
            //    所以「防鼠标误触」改由**页面侧注入脚本**承担（wheel+ctrl / keydown+ctrl
            //    拦截，见 hostbridge 的 [zoom-guard]，启动日志会打「缩放拦截已注册」）。
            //    韩老师要的正是这个分工：**只禁 Ctrl+滚轮，不禁用设置里的缩放**。
            .zoomAccess(true)
            .zoomControlAccess(true)
            // 软键盘避让：RESIZE_CONTENT（ArkWeb 默认值，这里显式写死）—— 键盘弹出时
            // **布局视口一起缩小**，前端 CSS 断点重算，输入框不会被键盘盖住。
            // ⚠️ SDK 注释：若 UIContext 的 KeyboardAvoidMode 是 RESIZE，本属性不生效。
            .keyboardAvoidMode(WebKeyboardAvoidMode.RESIZE_CONTENT)
            // dbx 前端会把连接配置、UI 偏好写进 localStorage，关掉它会导致设置丢失。
            .domStorageAccess(true)
            // IndexedDB 也要开：编辑器设置/打开标签走 `browserAppStateStorage`，
            // 首选 IndexedDB（localStorage 只是它的兜底）。官方文档：该权限
            // **未显式调用时默认关闭**，而 IndexedDB 属于被它管辖的存储 API。
            .databaseAccess(true)
            // ⚠️ 本 SDK 的 ArkWeb 没有导出 WebDarkMode（`webview.WebDarkMode` 与顶层
            //    `WebDarkMode` 都编不过），所以**不用 .darkMode()**：「跟随系统」
            //    改为在注入脚本里把 prefers-color-scheme 的查询结果接管（宿主推系统
            //    深浅色），见 hostbridge 的 systemColorMode / __dbxSetSystemDark。
            .javaScriptAccess(true)
            // ---- 宿主桥 ----
            // ① 代理对象：每个能力一个**具名方法**（demo 项目的形状）。
            //    ⚠️ `asyncMethodList` 已实测**不给 Promise**（见 hostbridge.ets 文件头与
            //    docs/OHOS-HOST-BRIDGE.md §8.1），所以这里只挂 `methodList`：
            //      · sync  —— 同步返回信封字符串（绝大多数）
            //      · void  —— 调用即忘，不需要结果
            //      · async —— void 调用 + runJavaScript 回填（全桥只有 pickDirectory）
            //    methodList 由能力表派生，加能力不用改这里。
            .javaScriptProxy({
              object: this.hostBridge,
              name: '__dbxHost',
              methodList: this.hostBridge.methodList(),
              controller: this.controller
            })
            // ② 文档开始注入：定义 window.__DBX_HARMONY__（能力表 + 形状表 + 拆信封）。
            .javaScriptOnDocumentStart([{
              script: bridgeInjectScript(this.hostBridge.capsJson(), this.hostBridge.shapesJson(),
                BRIDGE_VERSION, this.appVersionName(), deviceInfo.deviceType === 'phone'),
              scriptRules: this.scriptRules
            }])
            // ③ 兜底：注入失败时页面的报错只能在 console 里看到，落盘留证。
            .onConsole((event: OnConsoleEvent) => {
              if (this.info !== undefined) {
                traceBridge(this.info.dataDir, `[console] ${event.message.getMessage()}`);
              }
              return false;
            })
            // ④ 文件选择：页面里的 <input type=file>（导入向导等）在 ArkWeb 不弹系统
            //    选择器，而是触发这里 —— 宿主不接住就是「点了没反应」。
            .onShowFileSelector((event) => {
              this.pickWebFiles(event);
              // true = 拦截 ArkWeb 默认行为，结果由 handleFileList 异步交回页面。
              return true;
            })
            // ⑤ alert / confirm：**ArkWeb 默认不弹这两类原生对话框**，而且没接住时
            //    `window.confirm()` 会**直接返回 false、不给任何提示**。
            //
            //    2026-10-20 实测症状：设置页「WebDAV 同步 → 下载」点了完全没反应。
            //    源码是 `window.confirm(...) && await download(...)` —— confirm 恒 false，
            //    整条下载逻辑被短路。上传按钮没有 confirm，所以一直是好的。
            //
            //    这里用系统 AlertDialog 接管：confirm 给「取消 / 确定」两个结果，
            //    alert 给一个「确定」。两个回调都必须调用 handle*，否则 JS 侧会一直挂着。
            .onAlert((event) => {
              if (event !== undefined) {
                AlertDialog.show({
                  message: event.message,
                  confirm: {
                    value: '确定',
                    action: () => {
                      event.result.handleConfirm();
                    }
                  }
                });
              }
              return true;
            })
            .onConfirm((event) => {
              if (event !== undefined) {
                AlertDialog.show({
                  message: event.message,
                  autoCancel: false,
                  // 点遮罩/返回键也要落一个结果，否则页面那边永远等下去
                  cancel: () => {
                    event.result.handleCancel();
                  },
                  primaryButton: {
                    value: '取消',
                    action: () => {
                      event.result.handleCancel();
                    }
                  },
                  secondaryButton: {
                    value: '确定',
                    action: () => {
                      event.result.handleConfirm();
                    }
                  }
                });
              }
              return true;
            })
            .onPageBegin(() => {
              if (this.info !== undefined) {
                traceBoot(this.info.dataDir, 'web onPageBegin');
              }
            })
            // ⑥ 外链：关于页「作者其他应用」指向 AppGallery 商品页。ArkWeb 里直接导航
            //    会把整个界面顶掉（用户回不来），所以拦下来交给系统浏览器。
            .onLoadIntercept((event) => {
              const url: string = event.data.getRequestUrl();
              if (url.startsWith('https://appgallery.huawei.com/')) {
                this.openInBrowser(url);
                return true; // 拦下，不在 webview 里加载
              }
              return false;
            })
            // ⑦ 下载：导出的 `<a download>` / attachment 响应全落在这里。
            //    ArkWeb 没有下载管理器，不接这个回调 = 点了没反应（用户报「无法导出」）。
            //    宿主拿到 url 后自己拉取 + 弹保存框，见 HostBridge.handleDownloadStart。
            .onDownloadStart((event: OnDownloadStartEvent) => {
              this.hostBridge.handleDownloadStart(event.url);
            })
            .onFirstContentfulPaint((event: OnFirstContentfulPaintEvent) => {
              // 方案 A（2026-12-13）：手机进全屏后内容要自己避让，把避让区推给页面。
              // 放在 FCP 而不是 onPageBegin：controller 要先就绪，runJavaScript 才有对象。
              this.hostBridge.applySafeArea();
              // 首屏画出来了，但**界面还没可用**：DBX 自己的启动门
              // （[data-startup-loading]，文案「正在启动 DBX…」）要等 initApp 跑完才撤。
              // 2026-11-03 韩老师反馈「启动有两个转圈」：我们这层遮罩在 FCP 就撤，
              // 露出下面还在转的 DBX 启动门，等于连闪两个加载页。
              // 改成：FCP 之后开始**盯着那道门**，它消失才撤我们的遮罩 —— 全程只有一个。
              const dataDir = this.info !== undefined ? this.info.dataDir : '';
              if (dataDir.length > 0) {
                traceBoot(dataDir,
                  `web firstContentfulPaint=${event.firstContentfulPaintMs}ms → 开始盯 DBX 启动门`);
                this.dismissStartWindow(dataDir, 'Web 首屏已绘制');
                this.watchStartupGate(dataDir);
              } else {
                this.webReady = true;
              }
            })
            .onPageEnd(() => {
              // 只记数，不在这里撤遮罩 —— 此刻页面 load 完了，但 Vue 还没挂载。
              if (this.info !== undefined) {
                traceBoot(this.info.dataDir, 'web onPageEnd 页面load完（界面尚未绘制）');
              }
            })
            .backgroundColor(this.isDarkMode ? '#131416' : '#FFFFFF')
            .width('100%')
            .height('100%')
        } else if (this.phase === 'failed') {
          this.failureView()
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.isDarkMode ? '#131416' : '#FFFFFF')

      // 遮罩**盖在最上层**，跨「后端启动中 → Web 加载中」两个阶段都不卸载
      // （条件里只有 webReady/phase，没有 phase 的 starting/ready 之分）——
      // 这样转圈动画是连续的，不会因为阶段切换重建组件而卡一下。
      if (!this.webReady && this.phase !== 'failed') {
        this.splashView()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.isDarkMode ? '#131416' : '#FFFFFF')
  }
}
