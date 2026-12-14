/*
 * 敏感权限的**运行时申请**。
 *
 * 当前只有三条需要走这里 —— 公共目录读写：
 *   ohos.permission.READ_WRITE_DOCUMENTS_DIRECTORY
 *   ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY
 *   ohos.permission.READ_WRITE_DESKTOP_DIRECTORY
 *
 * 为什么必须主动申请（而不是像 READ_PASTEBOARD 那样"声明了就能用"）：
 *   · 三条都是 **user_grant**，系统**不会**在应用访问目录时自动弹窗；
 *     不调 requestPermissionsFromUser，token 里就永远没有它们；
 *   · 未授予时后端按裸路径 open 库文件会拿到
 *       `failed to open file: Operation not permitted (os error 1)`（EPERM）
 *     —— 2026-09-26 实测（当时三条还没申请）。
 *   · module.json5 里声明 + profile 的 acls 里有，只说明"**可**授予"。
 *
 * 为什么放启动时申请：三条一起申请，用户一次授权即可；已授权的权限再调
 * 不会弹窗（直接回 granted），所以启动时申请一次不会反复打扰用户。
 *
 * 与 READ_PASTEBOARD 的区别：那条走 ArkWeb 的剪贴板通路时由内核处理，
 * 实测声明 + ACL 就够，故**不在此列**（加了反而可能多一次无谓弹窗）。
 */

import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0xD0B0;
const TAG = 'DBX-OHOS';

/**
 * 需要**运行时**申请的权限。
 * system_grant 类（INTERNET / FILE_ACCESS_PERSIST / kernel.ALLOW_WRITABLE_CODE_MEMORY）
 * 装上即授予，不在此列。
 */
const RUNTIME_PERMS: Permissions[] = [
  'ohos.permission.READ_WRITE_DOCUMENTS_DIRECTORY' as Permissions,
  'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY' as Permissions,
  'ohos.permission.READ_WRITE_DESKTOP_DIRECTORY' as Permissions,
];

/**
 * 按需申请运行时权限：已授权的直接跳过，只有确实没授的才弹窗。
 * 失败只记日志，不抛 —— 权限拿不到也不该阻断应用启动。
 */
export async function requestRuntimePermissions(ctx: common.UIAbilityContext): Promise<void> {
  let tokenId: number = -1;
  try {
    const info = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    tokenId = info.appInfo.accessTokenId;
  } catch (error) {
    hilog.error(DOMAIN, TAG, 'PERM 取 tokenId 失败：%{public}s', JSON.stringify(error));
    return;
  }

  try {
    const atManager = abilityAccessCtrl.createAtManager();
    const pending: Permissions[] = [];
    for (const perm of RUNTIME_PERMS) {
      const state = await atManager.checkAccessToken(tokenId, perm);
      // 0 = 已授权，-1 = 未授权（不要用 === 1 之类的猜测值判断）
      const granted = state === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
      hilog.info(DOMAIN, TAG, 'PERM %{public}s 当前状态=%{public}d 已授权=%{public}s',
        perm, state, granted ? 'true' : 'false');
      if (!granted) {
        pending.push(perm);
      }
    }
    if (pending.length === 0) {
      return;
    }

    hilog.info(DOMAIN, TAG, 'PERM 申请 %{public}d 项：%{public}s',
      pending.length, JSON.stringify(pending));
    const res = await atManager.requestPermissionsFromUser(ctx, pending);
    hilog.info(DOMAIN, TAG, 'PERM 申请返回 %{public}s', JSON.stringify(res.authResults));
  } catch (error) {
    hilog.error(DOMAIN, TAG, 'PERM 申请异常：%{public}s', JSON.stringify(error));
  }
}
