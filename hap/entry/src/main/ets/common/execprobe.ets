/*
 * exec 探针的 ArkTS 触发端 —— **当前处于解除状态**（未被任何页面引用，与 importer.ets 同）。
 *
 * 要回答的问题：应用进程能不能 exec 一份「自己释放到沙箱里的 ELF」。
 * 已经在 2026-09-17 测完，结论见 docs/OHOS-ENV-NOTES.md §18：
 *   不能 —— 沙箱里的 ELF 一律被拒（**签名了也一样**），包内 libs/ 又永远拿不到执行位。
 *
 * 保留它的原因：这个问题以后还会被问第二次（换机器、换 API 版本、或哪天要评估 HNP），
 * 那时不必从头造证据。要重新武装：
 *   1. sh spike/exec-probe/build.sh   造测试体
 *   2. sh spike/exec-probe/arm.sh     放进 rawfile 与 entry/libs
 *   3. 在 Index.ets 的 aboutToAppear 里加回 runExecProbe(context)（不 await）
 *   再 build / install，报告落在 <filesDir>/probe/probe.log。
 *   收工用 sh spike/exec-probe/arm.sh off。
 *
 * 为什么被试必须成对：单独一个"跑不起来"说明不了原因。这里放的是
 * **同一份微型 ELF 的两个版本**——签名版与未签名版，唯一的差别就是那个
 * `.codesign` 段；再加一个真实世界的被试（xugu 驱动的 Go 静态二进制，
 * 那正是 dbx 会下载下来 exec 的东西）。
 *
 * 为什么走 rawfile：应用沙箱读不到工程目录，"用 hdc 塞进去"也不行 ——
 * 实测 hdc 的 shell 域对应用数据目录完全没有写权限（touch/mkdir/ln 全被拒）。
 * 随包塞进 rawfile、由应用自己释放，是唯一可控的搬运方式。
 */

import dbxshell from 'libdbxshell.so';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0xD0B0;
const TAG = 'DBX-OHOS';

/** 被试清单（rawfile 名 = 落到沙箱的文件名）。顺序即报告里的顺序。 */
const SUBJECTS: string[] = ['probe-elf-unsigned', 'probe-elf-signed', 'probe-xugu'];

/** 探针目录与报告文件名。 */
export const PROBE_DIR_NAME = 'probe';
export const PROBE_REPORT_NAME = 'probe.log';

/** 把 rawfile 释放到沙箱。已存在也重写：内容必须与这次打包的一致。 */
async function dropRawfile(context: common.Context, dir: string, name: string): Promise<number> {
  const bytes: Uint8Array = await context.resourceManager.getRawFileContent(name);
  const dst = `${dir}/${name}`;
  const file = fs.openSync(dst, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(file.fd, bytes.buffer);
  } finally {
    fs.closeSync(file);
  }
  return bytes.byteLength;
}

/**
 * 跑一轮探针。**失败不抛**：探针的失败方式就是报告里多一行，调用方不必 try。
 *
 * @returns 报告文件路径（无论成功失败都返回，便于调用方把它记进启动探针）
 */
export async function runExecProbe(context: common.Context): Promise<string> {
  const dir = `${context.filesDir}/${PROBE_DIR_NAME}`;
  const report = `${dir}/${PROBE_REPORT_NAME}`;
  try {
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }

    for (const name of SUBJECTS) {
      const size: number = await dropRawfile(context, dir, name);
      hilog.info(DOMAIN, TAG, '探针被试已落盘：%{public}s（%{public}d 字节）', name, size);
    }

    const subjects: string = SUBJECTS.map((name: string) => `${dir}/${name}`).join('|');
    const count: number = await dbxshell.probeExec(subjects, report);
    hilog.info(DOMAIN, TAG, 'exec 探针完成，被试 %{public}d 个', count);
  } catch (error) {
    hilog.error(DOMAIN, TAG, 'exec 探针自身出错：%{public}s', String(error));
  }
  return report;
}
