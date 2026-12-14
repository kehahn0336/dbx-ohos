/**
 * 窗口自拍（调试出口）
 *
 * 用途：给 AI / 自动化调试链路提供「只含本窗口」的页面图，替代整屏截图。
 * 与 snapshot_display 的本质区别：数据源是单个 Window 的渲染结果，不是 Display 合成帧。
 *
 * 三条硬约束（写死在这里，改之前先想清楚）：
 * 1. 只能在 loadContent 成功之后调用。之前调用恒抛 1300002 —— 与本工程
 *    setWindowBackgroundColor 踩的是同一个坑（见 EntryAbility.ets:241 注释）。
 * 2. 只含本窗口内容：系统弹窗、软键盘（独立窗口）、Toast 都不在图里。
 *    它回答的是「我的 UI 长什么样」，不是「用户此刻看到什么」。
 * 3. 隐私模式（setWindowPrivacyMode(true)）下 snapshot() 返回空白画面。
 *    要绕过需 snapshotIgnorePrivacy()（API 18+，syscap Window.SessionManager）。
 *
 * 触发方式：want 参数 snapDump=<tag>，由外部经
 *   hdc shell aa start -b <bundle> -a EntryAbility --ps snapDump <tag>
 * 注入，全程不触碰屏幕输入通道。
 */
import { window } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = 'SnapExport';

export interface SnapResult {
  ok: boolean;
  path: string;
  width: number;
  height: number;
  err: string;
}

/** 从 want.parameters 里取触发标记；空串表示本次启动不导出。 */
export function snapTagFromWant(want: Want): string {
  const p = want.parameters as Record<string, Object> | undefined;
  if (!p) {
    return '';
  }
  const v = p['snapDump'];
  return typeof v === 'string' ? (v as string) : '';
}

/**
 * 把当前窗口渲染结果导出为 PNG，落在应用沙箱 filesDir 下。
 * debug 签名下可直接 hdc file recv 取回；release 包读不到沙箱，等于天然只在调试链路生效。
 */
export async function dumpWindowSnap(
  ctx: common.UIAbilityContext,
  win: window.Window,
  tag: string
): Promise<SnapResult> {
  const res: SnapResult = { ok: false, path: '', width: 0, height: 0, err: '' };
  let pm: image.PixelMap | undefined = undefined;
  let packer: image.ImagePacker | undefined = undefined;
  try {
    pm = await win.snapshot();
    const info = await pm.getImageInfo();
    res.width = info.size.width;
    res.height = info.size.height;

    packer = image.createImagePacker();
    const opt: image.PackingOption = { format: 'image/png', quality: 100 };
    const buf: ArrayBuffer = await packer.packing(pm, opt);

    const path = `${ctx.filesDir}/snap_${tag}.png`;
    const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, buf);
    } finally {
      fs.closeSync(f);
    }
    res.ok = true;
    res.path = path;
    hilog.info(0x0000, TAG, 'snap ok path=%{public}s size=%{public}dx%{public}d',
      path, res.width, res.height);
  } catch (e) {
    res.err = JSON.stringify(e);
    // 1300002 优先怀疑：窗口未创建 / 已销毁 / pixelMap 生成失败
    hilog.error(0x0000, TAG, 'snap failed: %{public}s', res.err);
  } finally {
    if (packer !== undefined) {
      packer.release();
    }
    if (pm !== undefined) {
      pm.release();
    }
  }
  return res;
}
