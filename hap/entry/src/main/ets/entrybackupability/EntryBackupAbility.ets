/*
 * 备份/恢复扩展。
 *
 * 保持默认行为（allowToBackupRestore = true）即可 —— dbx 的连接配置是加密存的
 * 且含数据库凭据，不做定制备份策略，交由系统默认处理。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { BackupExtensionAbility, BundleVersion } from '@kit.CoreFileKit';

const DOMAIN = 0xD0B0;
const TAG = 'DBX-OHOS';

export default class EntryBackupAbility extends BackupExtensionAbility {
  async onBackup(): Promise<void> {
    hilog.info(DOMAIN, TAG, 'onBackup');
    await Promise.resolve();
  }

  async onRestore(bundleVersion: BundleVersion): Promise<void> {
    hilog.info(DOMAIN, TAG, 'onRestore %{public}s', JSON.stringify(bundleVersion));
    await Promise.resolve();
  }
}
