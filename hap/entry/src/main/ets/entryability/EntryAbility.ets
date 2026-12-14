/*
 * dbx-ohos 入口 Ability。
 *
 * 这里刻意保持极薄 —— 后端的启动放在 pages/Index 里（UI 需要看见启动过程和失败
 * 原因），Ability 只负责把首页挂上去。放这里会有一个坏处：Ability 生命周期里
 * 拿不到"用户看到什么"，失败时只能打 hilog，而 hilog 用户看不到。
 */

import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { display, mediaquery, window } from '@kit.ArkUI';
import { requestRuntimePermissions } from '../common/permission';
import { dataDirOf, resolveInitialDarkMode } from '../common/backend';
import { dumpWindowSnap, snapTagFromWant } from '../common/snap_export';

const DOMAIN = 0xD0B0;
const TAG = 'DBX-OHOS';

/**
 * —— GEOPROBE：窗口几何探针（窗口尺寸定案后连同 recordProbe 一起删除）——
 *
 * 为什么不用截图量：窗口底部有浮层（AI 助手输入条）叠着，像素边缘检测只能到
 * ±30px，算不出「实际是多少 vp」。而窗口尺寸这件事必须拿到确切数字。
 * 为什么不用 hilog 单人扛：hilog 是全局环形缓冲，应用启动噪音 4 秒能刷掉 9000 行
 * （见 docs/OHOS-ENV-NOTES.md §7.4），启动日志很容易被挤掉。所以同时落一份文件。
 */
let probeBuffer: string = '';

function recordProbe(dir: string, line: string): void {
  probeBuffer += `${new Date().toISOString()} ${line}\n`;
  hilog.info(DOMAIN, TAG, 'GEOPROBE %{public}s', line);
  try {
    const fd = fs.openSync(`${dir}/geoprobe.log`,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(fd.fd, probeBuffer);
    fs.closeSync(fd);
  } catch (error) {
    hilog.warn(DOMAIN, TAG, 'GEOPROBE 落盘失败：%{public}s', JSON.stringify(error));
  }
}

/**
 * 自由窗口形态（PC / 平板）的默认与最小尺寸，单位 vp。
 *
 * 数据库客户端在 PC 上要的是"三栏 + 结果表格"，开出来太小就得先拉窗口才能干活。
 * 工程里原本没有任何窗口尺寸配置，完全走系统默认。
 */
const DEFAULT_WINDOW_W_VP = 1200;
const DEFAULT_WINDOW_H_VP = 800;
const MIN_WINDOW_W_VP = 900;
const MIN_WINDOW_H_VP = 600;

// ── 窗口尺寸记忆 ──────────────────────────────────────────────────────────
// 需求：启动时窗口大小与上次关闭时一致。系统本来会恢复 rect，但下面的
// applyWindowSize 会无条件 resize 回默认值把它覆盖掉 —— 所以要么不 resize，
// 要么自己记。这里选择自己记（存档优先，无存档才用默认），顺带覆盖了
// "系统不记忆尺寸"的形态。
const WIN_STATE_FILE = 'window-state.json';
/** sizeChange 拖拽期间高频触发，节流落盘（ms）。最终一跳由 onWindowStageDestroy 兜底。 */
const WIN_STATE_SAVE_INTERVAL_MS = 500;
let lastSizeSaveAt: number = 0;

/** 存档形状（ArkTS 禁对象字面量类型，用 class）。 */
class WinSize {
  w: number = 0;
  h: number = 0;
}

function saveWindowSize(dir: string, w: number, h: number): void {
  try {
    const fd = fs.openSync(`${dir}/${WIN_STATE_FILE}`,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(fd.fd, JSON.stringify({ w: Math.round(w), h: Math.round(h) }));
    fs.closeSync(fd);
  } catch (error) {
    hilog.warn(DOMAIN, TAG, '窗口尺寸存档失败：%{public}s', JSON.stringify(error));
  }
}

function loadWindowSize(dir: string): WinSize | undefined {
  try {
    const text: string = fs.readTextSync(`${dir}/${WIN_STATE_FILE}`);
    const o = JSON.parse(text) as WinSize;
    if (typeof o.w === 'number' && typeof o.h === 'number' && o.w > 0 && o.h > 0) {
      return o;
    }
  } catch (error) {
    // 首次启动没有存档，走默认尺寸
  }
  return undefined;
}

// ── 沉浸式三键区（官方默认值；单位见各自注释）──────────────────────────────
/** 装饰区高度，px（setWindowDecorHeight 的单位就是 px）。 */
const DECOR_HEIGHT_PX = 40;
/** 按钮高亮时的大小，vp，官方默认 28（可调范围 20–40）。 */
const DECOR_BUTTON_SIZE_VP = 28;
/** 按钮间距，vp，官方默认 12（可调范围 12–24）。 */
const DECOR_BUTTON_SPACING_VP = 12;
/** 关闭按钮距窗口右边缘，vp，官方默认 20（可调范围 8–22）。 */
const DECOR_BUTTON_RIGHT_MARGIN_VP = 20;

export default class EntryAbility extends UIAbility {
  // 调试出口：want 参数 snapDump=<tag> 触发本窗口自拍（见 common/snap_export.ets）。
  // 空串表示本次启动不导出，行为与改动前完全一致。
  private pendingSnapTag: string = '';

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.pendingSnapTag = snapTagFromWant(want);

    try {
      // 跟随系统深浅色：dbx 前端自带深色主题，不要在这里锁死。
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (error) {
      hilog.error(DOMAIN, TAG, '设置颜色模式失败：%{public}s', JSON.stringify(error));
    }

    // 三条公共目录读写权限（Documents / Download / Desktop）是 **user_grant**：
    // 声明 + profile ACL 只让它们"可授予"，系统不会自动弹窗，必须主动申请 ——
    // 不申请则后端按裸路径 open SQLite 库一律 EPERM（2026-09-26 实测）。
    // 已授权时不会重复弹窗；这里刻意不 await，避免拖慢启动。
    requestRuntimePermissions(this.context);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // 预初始化 ArkWeb 内核。
    //
    // 不预初始化的话，内核是在**第一个 Web 组件被创建时**才开始加载的，而我们的后端
    // 要 200ms 上下才就绪（见 docs/OHOS-ENV-NOTES.md §16）—— 两件事本来是串行的。
    // 提到这里调用之后，内核加载与"解包前端 / 拉后端"并行。
    //
    // 两条硬约束（SDK 注释里写死的）：
    //   1) 必须在本进程的 **UI 线程**上调用；
    //   2) 必须在**任何 Web 组件加载之前**调用，晚一步就完全无效（不报错，静默不生效）。
    // 所以位置只能是这里 —— 再早（onCreate）UI 还没起来，再晚（Index 里）Web 已创建。
    const dir: string = this.context.filesDir;
    recordProbe(dir, 'bootstrapMark beforeWebEnginePreInit');
    try {
      webview.WebviewController.initializeWebEngine();
      recordProbe(dir, 'bootstrapMark afterWebEnginePreInit');
    } catch (error) {
      const e = error as BusinessError;
      // 预初始化失败不能拖垮启动：正常路径下 Web 组件自己也会把内核拉起来，
      // 只是慢一点。所以这里只记，不抛。
      recordProbe(dir, `web 内核预初始化失败：${e.code} ${e.message}`);
    }

    // 尺寸必须在 loadContent **之前**定下来；窗口底色（setWindowBackgroundColor）必须放在
    // loadContent 回调里，放外面会抛 1300002（This window state is abnormal）。
    const initialDark: boolean = this.resolveBootDarkMode();
    this.applyWindowSize(windowStage);
    if (deviceInfo.deviceType === 'phone') {
      this.applyPhoneLayout(windowStage, initialDark);
    }

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, '加载首页失败：%{public}s', JSON.stringify(err));
        return;
      }
      recordProbe(dir, 'bootstrapMark contentLoaded');
      hilog.info(DOMAIN, TAG, '首页已加载');
      this.applyInitialWindowBackground(windowStage, initialDark, dir);
      // 沉浸式三键必须在 loadContent **回调里**做，放外面会被静默忽略（见技能
      // harmonyos-immersive-titlebar 的时序坑）。
      this.applyImmersiveTitleBar(windowStage, initialDark);
      // 调试出口：等前端首屏渲染后再自拍（dbx 是 Web UI，后端约 200ms 就绪，留足余量）。
      // 未传 snapDump 时 pendingSnapTag 为空串，这段完全不执行。
      if (this.pendingSnapTag !== '') {
        const tag = this.pendingSnapTag;
        const mainWin = windowStage.getMainWindowSync();
        setTimeout(() => {
          dumpWindowSnap(this.context, mainWin, tag)
            .then((r) => {
              hilog.info(DOMAIN, TAG, 'snap ok=%{public}s path=%{public}s %{public}dx%{public}d',
                String(r.ok), r.path, r.width, r.height);
            })
            .catch((e: Error) => {
              hilog.error(DOMAIN, TAG, 'snap failed: %{public}s', e.message);
            });
        }, 15000);
      }
    });
  }

  /**
   * 沉浸式三键区（2in1 / 平板自由多窗）。
   *
   * 方案 = 官方能力 + 系统自绘三键，**不自绘按钮**（自绘要自己实现 hover/圆角/深浅色，
   * 而且会跟系统的窗口行为脱节）：
   *   1. 隐藏系统标题栏、预留装饰高度 → 内容延伸到窗口顶部，系统悬浮三键仍绘制在右上；
   *   2. DecorButtonStyle 用**官方默认值**（28 / 12 / 20），colorMode 跟随系统；
   *   3. 🔴 隐藏标题栏后那条**隐形标题栏仍会吞掉顶部鼠标事件**（默认移动 + 双击最大化），
   *      Web UI 顶栏的按钮会点不动 → 必须 setWindowTitleMoveEnabled(false) 把事件让出来，
   *      再由前端把工具栏空白区桥接成 startMoving（与 demo 的做法一致）；
   *   4. 三键区 rect（vp）落一份文件给宿主桥读 → 注入脚本给 Web 顶栏预留右侧空间。
   */
  private resolveBootDarkMode(): boolean {
    // 优先读 Ability 配置里的 colorMode：loadContent 之前还没有 UIContext，
    // mediaquery.matchMediaSync 会静默返回 false；context.config.colorMode 在整个生命周期都准确。
    let sysDark: boolean = this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    if (!sysDark) {
      try {
        const mq: mediaquery.MediaQueryListener = mediaquery.matchMediaSync('(dark-mode: true)');
        if (mq.matches === true) {
          sysDark = true;
        }
      } catch (error) {
        // loadContent 前 mediaquery 尚未绑定 UIContext，忽略
      }
    }
    return resolveInitialDarkMode(dataDirOf(this.context), sysDark);
  }

  private applyInitialWindowBackground(windowStage: window.WindowStage, isDark: boolean, dir: string): void {
    const bgColor: string = isDark ? '#131416' : '#FFFFFF';
    try {
      const win: window.Window = windowStage.getMainWindowSync();
      win.setWindowBackgroundColor(bgColor);
      recordProbe(dir, `窗口初始底色已设 ${bgColor}（initialDark=${isDark}）`);
    } catch (error) {
      const e = error as BusinessError;
      recordProbe(dir, `窗口初始底色设置失败：${e.code ?? ''} ${e.message}`);
    }
  }

  private applyImmersiveTitleBar(windowStage: window.WindowStage, initialDark: boolean): void {
    const dir: string = this.context.filesDir;
    if (deviceInfo.deviceType !== '2in1' && deviceInfo.deviceType !== 'tablet') {
      recordProbe(dir, `沉浸式三键跳过：deviceType=${deviceInfo.deviceType}`);
      return;
    }
    try {
      const win: window.Window = windowStage.getMainWindowSync();
      // 装饰区高度：px（与 setWindowDecorHeight 的单位约定一致）
      win.setWindowDecorHeight(DECOR_HEIGHT_PX);
      win.setWindowDecorVisible(false);
      // 官方默认样式：高亮按钮 28vp、间距 12vp、关闭按钮右边距 20vp；初始颜色按已存主题对齐
      win.setDecorButtonStyle({
        colorMode: initialDark
          ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
          : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT,
        buttonBackgroundSize: DECOR_BUTTON_SIZE_VP,
        spacingBetweenButtons: DECOR_BUTTON_SPACING_VP,
        closeButtonRightMargin: DECOR_BUTTON_RIGHT_MARGIN_VP,
      });
      // 三键**保留系统原生**（与同业 GetZ110/dbx-ohos 的方案一致）：官方样式、
      // 官方行为（hover/圆角/深浅色/最小化动效）都不用自己维护，应用只负责避让。
      //   ⚠️ 已知平台行为：窗口**最大化/全屏时系统会把装饰与三键一起撤掉**
      //      （windowTitleButtonRectChange 上报 0x0，实测）—— 最大化状态下没有
      //      三键是系统的选择，不是本应用藏起来的。
      win.setWindowTitleButtonVisible(true, true, true);
      // 让出顶部隐形标题栏的鼠标事件（否则 Web 工具栏按钮点不动）
      win.setWindowTitleMoveEnabled(false);

      const writeDecor = (rect: window.TitleButtonRect, tag: string): void => {
        const payload: string = JSON.stringify({
          width: rect.width,
          top: rect.top,
          height: rect.height,
          center: rect.top + rect.height / 2,
          source: tag,
        });
        try {
          // ⚠️ OHOS 的 mkdirSync(path, true) 对**已存在**目录会抛 "File exists"
          //    （不是幂等的）→ 必须先 accessSync 判存在。
          const decorDir: string = `${this.context.filesDir}/dbx`;
          if (!fs.accessSync(decorDir)) {
            fs.mkdirSync(decorDir, true);
          }
          const f = fs.openSync(`${decorDir}/window-decor.json`,
            fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          try {
            fs.writeSync(f.fd, payload);
          } finally {
            fs.closeSync(f);
          }
        } catch (error) {
          recordProbe(dir, `写三键区 rect 失败：${String(error)}`);
        }
        AppStorage.setOrCreate('titleBtnWidth', rect.width);
        AppStorage.setOrCreate('titleBtnCenter', rect.top + rect.height / 2);
        recordProbe(dir, `三键区 ${tag} width=${rect.width}vp top=${rect.top}vp height=${rect.height}vp`);
      };

      writeDecor(win.getTitleButtonRect(), 'initial');
      win.on('windowTitleButtonRectChange', (rect: window.TitleButtonRect) => {
        writeDecor(rect, 'change');
      });
      recordProbe(dir, `沉浸式三键已启用：decorHeight=${DECOR_HEIGHT_PX}px `
        + `button=${DECOR_BUTTON_SIZE_VP}vp spacing=${DECOR_BUTTON_SPACING_VP}vp `
        + `rightMargin=${DECOR_BUTTON_RIGHT_MARGIN_VP}vp（官方默认样式）`);
    } catch (error) {
      const e = error as BusinessError;
      // 失败不能让启动崩：退回系统默认标题栏，功能可用但界面不是沉浸式。
      recordProbe(dir, `沉浸式三键设置失败：${e.code} ${e.message}`);
    }
  }

  /**
   * 手机形态的窗口基础设置（桌面形态不走这里）。
   *
   * 1) **进"布局全屏"**（2026-12-13 韩老师选方案 A）：
   *    界面延伸到状态栏/导航条区域，底部由**应用自己的背景色**铺满，白条彻底消失。
   *    🔴 为什么之前关着不行：`setWindowSystemBarProperties` 的 `navigationBarColor`
   *    **只在全屏布局下生效** —— 非全屏时导航条区域由系统绘制，窗口属性管不到它。
   *    官方三处都在说同一件事（faqs-arkui-214 / faqs-arkui-1120 / web-scale-zoom）：
   *    「调用 setWindowLayoutFullScreen 设置全屏布局；**然后**调用
   *    setWindowSystemBarProperties 设置导航栏...」。
   *    前两版按"关全屏 + 设 navigationBarColor"做，API 不抛错但白条纹丝不动。
   *
   *    代价：内容要自己避让。宿主把避让区注入成 `window.__DBX_SAFE_AREA__`
   *    （见 HostBridge.applySafeArea），前端在 app-shell 上加 padding。
   * 2) 软键盘避让交给 ArkWeb 的 `keyboardAvoidMode`（默认 RESIZE_CONTENT，
   *    见 Index.ets 里显式写的那行）：布局视口跟着缩小，前端 CSS 断点才会重算。
   * 3) **锁定横屏**（2026-12-08 韩老师定，A 方案「轻量版」的取舍）：
   *    直板机横屏 827x374vp，竖屏只有 374vp 宽 —— 数据库客户端的表格/对象树
   *    在 374vp 下放不下，与其做一套注定难看的竖屏布局，不如锁定横屏把体验做扎实。
   *    左右横屏之间仍可互转（手机倒过来会跟着转）。
   *
   * 🔴 为什么不会干扰 PC / 平板：官方文档写明 `setPreferredOrientation()`
   *    **仅主窗口生效**，PC/2in1、子窗口、自由多窗下调用不生效；而且这里整段
   *    被 `deviceType === 'phone'` 包着，双重保险。
   */
  private applyPhoneLayout(windowStage: window.WindowStage, initialDark: boolean): void {
    const dir: string = this.context.filesDir;
    try {
      const win: window.Window = windowStage.getMainWindowSync();
      win.setWindowLayoutFullScreen(true).then((): void => {
        recordProbe(dir, '手机：已进入布局全屏（界面延伸到系统栏，底部由应用背景铺满）');
      }).catch((error: BusinessError): void => {
        recordProbe(dir, `手机：开启布局全屏失败 ${error.code} ${error.message}`);
      });

      // AUTO_ROTATION_LANDSCAPE(7) = 只在横屏/反向横屏之间转，**不受控制中心旋转
      // 开关影响**（那是 *_RESTRICTED 变体）。用户转不回竖屏 —— 这是 A 方案的有意
      // 取舍：竖屏 374vp 宽下本应用不可用。
      win.setPreferredOrientation(window.Orientation.AUTO_ROTATION_LANDSCAPE).then((): void => {
        recordProbe(dir, '手机：已锁定横屏（AUTO_ROTATION_LANDSCAPE）');
      }).catch((error: BusinessError): void => {
        // 801 = 能力不支持（分屏/悬浮窗下系统忽略旋转策略）。不能因此拖垮启动。
        recordProbe(dir, `手机：锁定横屏失败 ${error.code} ${error.message}`);
      });

      // 4) 导航条区域配色（2026-12-13 韩老师报「小白条下面有一条空白行」）。
      //    根因：宿主从没设过系统栏属性，导航条区域一直是系统默认的**白色**，
      //    而应用是深色主题 → 底部一条白带，视觉割裂。
      //    官方 FAQ「页面和导航条区域的色调不一致」(faqs-arkui-1120) 的定位就是
      //    「未使用 setWindowSystemBarProperties 对导航栏颜色等属性进行设置」。
      //
      //    🔴 这里**只设一次初始值**（按系统深浅色），避免启动瞬间闪白。
      //    页面加载后由 HostBridge.applyNavBarColor() 接管 —— 它走 windowDecorDark
      //    通道，跟的是**页面实际主题**（themeMode==='system' 看 prefers-color-scheme，
      //    自定义配色还看背景亮度），系统浅色 + 应用强制深色时也能对。
      this.applyNavBarColor(win, dir, initialDark);
    } catch (error) {
      const e = error as BusinessError;
      recordProbe(dir, `手机窗口设置异常：${e.code} ${e.message}`);
    }
  }

  /**
   * 导航条初始配色（**仅启动瞬间用**，随后由 HostBridge 按页面主题接管）。
   *
   * 颜色取自前端 index.html 的应用背景色：深 #131416 / 浅 #FFFFFF。
   * 🔴 只设 `isNavigationBarLightIcon`，**不设** `navigationBarContentColor` ——
   * 官方 FAQ faqs-arkui-195：设了内容颜色后 isNavigationBarLightIcon 就不生效了。
   *
   * ⚠️ 这里**不能订阅系统深浅色变化**：第一版订阅了，结果系统浅色 + 应用强制深色时
   *    探针打出「导航条配色已设 #FFFFFF（浅色）」而界面是深色 —— 白条依旧；
   *    更糟的是系统切主题会把应用的强制深色覆盖掉，白条又回来。
   *    只有页面自己知道最终主题，所以交给 windowDecorDark 通道。
   */
  private applyNavBarColor(win: window.Window, dir: string, isDark: boolean): void {
    try {
      const barColor: string = isDark ? '#131416' : '#FFFFFF';
      win.setWindowSystemBarProperties({
        navigationBarColor: barColor,
        isNavigationBarLightIcon: isDark
      }).then((): void => {
        recordProbe(dir, `手机：导航条初始配色 ${barColor}（initialDark=${isDark}，页面加载后由 HostBridge 接管）`);
      }).catch((error: BusinessError): void => {
        recordProbe(dir, `手机：导航条初始配色失败 ${error.code} ${error.message}`);
      });
    } catch (error) {
      const e = error as BusinessError;
      recordProbe(dir, `手机：设置导航条初始配色异常 ${e.code ?? ''} ${e.message}`);
    }
  }

  /**
   * 给自由窗口形态一个合适的默认与最小尺寸。
   *
   * 两点必须说清楚：
   *
   * 1) **手机直接跳过**。手机没有自由窗口，resize / setWindowLimits 在那边会抛
   *    （801 能力不支持）。尺寸不是功能，不能因为它把启动带崩，所以整体包 try，
   *    失败只记日志。
   *
   * 2) **`resize` 没有单位参数，是物理 px 语义**，而 `WindowLimits` 从 API 22 起
   *    可以用 `pixelUnit` 显式指定单位。这里两者分别处理：limits 直接给 vp，
   *    resize 按屏幕密度换算 —— 不换算的话在 2x 屏上 1200 会变成 600vp 的"小窗"。
   */
  /**
   * 窗口几何：系统 rectAutoSave 优先，自实现记忆只做 fallback。
   *
   * 【系统方案（正解，与 typique 同款）】`windowStage.setWindowRectAutoSave(true)`
   * 挂在 **WindowStage** 上（不是 Window，挂错编译报 does not exist）：
   * 系统 WM 自己记住主窗几何，冷启动**直接以目标几何创建窗口** —— 应用零 resize，
   * 也就没有「先按默认/系统几何上屏、再跳到目标尺寸」的那一帧。
   * ⚠️ 不要用 isWindowRectAutoSave() 做前置判断（SDK 里它有两个版本的注释语义，
   * 返回 0 分不清"不支持"还是"没开过"）—— 直接试，让 801 决定。
   *
   * 【自实现 fallback】仅在系统方案抛 801 时启用：windowSizeChange 节流存档、
   * 启动读档 resize（`resize()` 是"提交即返回"，恢复动作发生在窗口已上屏之后，
   * 所以只能缩小跳变、消不掉 —— 这正是要优先系统方案的原因）。
   */
  private applyWindowSize(windowStage: window.WindowStage): void {
    const dir: string = this.context.filesDir;

    if (deviceInfo.deviceType === 'phone') {
      recordProbe(dir, '窗口尺寸适配跳过：deviceType=phone（无自由窗口）');
      return;
    }
    try {
      const win: window.Window = windowStage.getMainWindowSync();
      const disp: display.Display = display.getDefaultDisplaySync();
      const density: number = disp.densityPixels;

      const probeRect = (tag: string): void => {
        const r: window.Rect = win.getWindowProperties().windowRect;
        recordProbe(dir, `${tag} rect=${r.width}x${r.height}px @${r.left},${r.top} `
          + `screen=${disp.width}x${disp.height} density=${density.toFixed(3)} `
          + `=> ${Math.round(r.width / density)}x${Math.round(r.height / density)}vp`);
      };

      probeRect('stageCreate');

      win.on('windowSizeChange', (size: window.Size) => {
        recordProbe(dir, `sizeChange ${size.width}x${size.height}px`);
        // 节流落盘：仅供 fallback 路径恢复用（系统 rectAutoSave 生效时此档位不读）
        const now: number = Date.now();
        if (now - lastSizeSaveAt > WIN_STATE_SAVE_INTERVAL_MS) {
          lastSizeSaveAt = now;
          saveWindowSize(dir, size.width, size.height);
        }
      });

      win.setWindowLimits({
        minWidth: MIN_WINDOW_W_VP,
        minHeight: MIN_WINDOW_H_VP,
        pixelUnit: window.PixelUnit.VP
      }).then(() => {
        recordProbe(dir, `已设窗口最小尺寸 ${MIN_WINDOW_W_VP}x${MIN_WINDOW_H_VP}vp`);
      }).catch((error: BusinessError) => {
        recordProbe(dir, `设置窗口最小尺寸失败：${JSON.stringify(error)}`);
      });

      // 系统接管几何恢复；接管成功就**绝不**自己 resize（否则又引入跳变帧）。
      windowStage.setWindowRectAutoSave(true).then((): void => {
        recordProbe(dir, 'rectAutoSave enabled → 系统接管几何恢复，应用零 resize');
      }).catch((error: BusinessError): void => {
        recordProbe(dir, `rectAutoSave 不可用（${error.code}），走自实现恢复`);
        // fallback：有存档恢复上次尺寸，否则默认尺寸
        const saved = loadWindowSize(dir);
        const pxW: number = saved ? Math.round(saved.w) : Math.round(DEFAULT_WINDOW_W_VP * density);
        const pxH: number = saved ? Math.round(saved.h) : Math.round(DEFAULT_WINDOW_H_VP * density);
        win.resize(pxW, pxH).then((): void => {
          recordProbe(dir, `resize 请求已完成：${pxW}x${pxH}px（${saved ? '恢复上次尺寸' : '默认尺寸'}）`);
          probeRect('afterResize');
        }).catch((e2: BusinessError): void => {
          recordProbe(dir, `设置窗口尺寸失败：${JSON.stringify(e2)}`);
        });
      });
    } catch (error) {
      const e = error as BusinessError;
      recordProbe(dir, `窗口尺寸适配异常：${e.code} ${e.message}`);
    }
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, TAG, 'windowStage 销毁');
    // 兜底补存最终窗口尺寸（sizeChange 有节流，最后一跳可能没落盘）。
    try {
      window.getLastWindow(this.context).then((win: window.Window): void => {
        const r: window.Rect = win.getWindowProperties().windowRect;
        saveWindowSize(this.context.filesDir, r.width, r.height);
      }).catch((): void => {
      });
    } catch (error) {
      // 关闭时取不到窗口就算了，sizeChange 里大概率已经存过
    }
  }
}
