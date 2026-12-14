/*
 * 「导入数据库文件」——把用户自己的 .db 弄进沙箱，并在 dbx 里建好连接。
 *
 * 要解决的核心矛盾：dbx 的 SQLite 连接要的是**文件路径**，而鸿蒙应用只能读自己
 * 沙箱里的文件。沙箱外的路径实测一律 `Operation not permitted`（连家目录都不行，
 * 见 docs/OHOS-ENV-NOTES.md §10），所以"选一个文件 → 复制进沙箱 → 用沙箱路径建连"
 * 是唯一通路。选文件只能走系统 picker（DocumentViewPicker），它返回的是
 * `file://docs/...` 这种 URI，不是可直接交给后端的路径。
 *
 * 落盘位置：`<filesDir>/dbx/imported/`，和 dbx 自己的元数据库 dbx.db 平级。
 * 应用视角的前缀是 `/data/storage/el2/base/haps/entry/files`，所以给后端的路径形如
 * `/data/storage/el2/base/haps/entry/files/dbx/imported/xxx.db`。
 *
 * 重名策略：**不覆盖**，按 `name.db` → `name-2.db` → `name-3.db` 递增。理由是同名
 * 覆盖会让"上一版还在别的标签页里开着"和"我导入的到底是哪一份"同时变得说不清，
 * 而分号留档的代价只是一个文件几十 KB。连接名与文件名保持一致，侧栏里一眼能对上。
 */

import { picker, fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { DbxHttpResult, appendConnectionBody, listConnections, saveConnections, sqliteConnectionJson } from './dbxapi';

const DOMAIN = 0xD0B0;
const TAG = 'DBX-OHOS';

/**
 * 要能选到的 SQLite 家族后缀。
 *
 * 注意 picker 的 `fileSuffixFilters` 是**过滤**而非白名单校验 —— 用户在系统文件
 * 管理器里仍可能通过"所有文件"选到别的类型，所以复制完之后不做内容嗅探（读文件头
 * 判断 "SQLite format 3\0" 是个更深的坑：加密库、零字节新库都会误判），交给 dbx
 * 自己的连接测试去报错。
 */
const DB_SUFFIXES: string[] = ['.db', '.sqlite', '.sqlite3', '.db3', '.s3db', '.sqlite2'];

/** 一次导入的结论。message 直接面向用户展示。 */
export interface ImportOutcome {
  ok: boolean;
  /** 用户主动取消，不是错误 —— 页面据此决定要不要弹提示。 */
  cancelled: boolean;
  /** 一句话结论。 */
  message: string;
  /** 落进沙箱后的路径（应用视角）。即使建连失败也会有值，供手工填表单兜底。 */
  sandboxPath: string;
  /** 建好的连接名，等于文件名去掉后缀。 */
  connectionName: string;
}

function outcome(ok: boolean, cancelled: boolean, message: string, path: string, name: string): ImportOutcome {
  return { ok: ok, cancelled: cancelled, message: message, sandboxPath: path, connectionName: name };
}

/** 把异常转成一句可读的话。 */
function describe(error: Error): string {
  const e = error as BusinessError;
  if (e !== undefined && e !== null && e.message !== undefined && e.message.length > 0) {
    return e.message;
  }
  return `${error}`;
}

/** 拉起系统文件选择器，返回单个 URI；用户取消时返回空串。 */
async function pickOneDatabaseFile(context: common.Context): Promise<string> {
  const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
  options.maxSelectNumber = 1;
  options.fileSuffixFilters = DB_SUFFIXES;
  options.selectMode = picker.DocumentSelectMode.FILE;
  const viewPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
  const uris: Array<string> = await viewPicker.select(options);
  if (uris === undefined || uris.length === 0) {
    return '';
  }
  return uris[0];
}

/** 从 `file://docs/.../xxx.db` 里取出文件名。取不到就退回一个安全默认值。 */
function baseNameOf(uri: string): string {
  let raw: string = uri;
  const query: number = raw.indexOf('?');
  if (query >= 0) {
    raw = raw.substring(0, query);
  }
  let decoded: string = raw;
  try {
    decoded = decodeURIComponent(raw);
  } catch (error) {
    // URI 里出现非法的 % 序列时 decode 会抛。此时直接用原文，反正后面还会净化。
    hilog.debug(DOMAIN, TAG, '文件名 decode 失败，按原文处理：%{public}s', describe(error));
  }
  const slash: number = decoded.lastIndexOf('/');
  const name: string = slash >= 0 ? decoded.substring(slash + 1) : decoded;
  return name.length > 0 ? name : 'imported.db';
}

/** 只保留能安全出现在文件名里的字符 —— 路径分隔符混进来会把文件写到别处去。 */
function sanitizeFileName(name: string): string {
  let out: string = '';
  for (let i = 0; i < name.length; i++) {
    const code: number = name.charCodeAt(i);
    const isSeparator: boolean = code === 0x2F || code === 0x5C || code === 0x3A || code === 0x00;
    const isControl: boolean = code < 0x20;
    out += (isSeparator || isControl) ? '_' : name.charAt(i);
  }
  if (out.length === 0 || out === '.' || out === '..') {
    return 'imported.db';
  }
  return out;
}

/** 拆成 [主干, 后缀]。没有后缀时后缀为空串。 */
function splitExtension(fileName: string): string[] {
  const dot: number = fileName.lastIndexOf('.');
  if (dot <= 0) {
    return [fileName, ''];
  }
  return [fileName.substring(0, dot), fileName.substring(dot)];
}

/** 在目录下挑一个还没被占用的文件名（不覆盖，见文件头）。返回完整路径。 */
function uniqueTargetPath(dir: string, fileName: string): string {
  const parts: string[] = splitExtension(fileName);
  const stem: string = parts[0];
  const extension: string = parts[1];
  for (let index = 1; index < 200; index++) {
    const candidate: string = index === 1 ? `${stem}${extension}` : `${stem}-${index}${extension}`;
    const full: string = `${dir}/${candidate}`;
    if (!fs.accessSync(full)) {
      return full;
    }
  }
  throw new Error('同名文件已有 200 份，请先清理 imported 目录');
}

/**
 * 把 picker 给的 URI 复制到沙箱。
 *
 * 用 `openSync(uri, READ_ONLY)` + `copyFileSync(src.fd, dst.fd)` 而不是 `copyFile(uri, path)`：
 * picker 返回的 URI 走的是 URIPath 权限边界，直接把它当源路径交给 copyFile 在跨目录
 * 时偶发 EPERM（hmcut 的导出路径上踩过同样的坑）。先拿到 fd 就没有这个问题。
 */
function copyInto(uri: string, destPath: string): number {
  const src: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
  try {
    const out: fs.File = fs.openSync(destPath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.copyFileSync(src.fd, out.fd);
    } finally {
      fs.closeSync(out);
    }
    return fs.statSync(destPath).size;
  } finally {
    fs.closeSync(src);
  }
}

/** 目录已存在时不要重复建：`mkdirSync(dir, true)` 在目标已存在时抛 `File exists`。 */
function ensureDir(dir: string): void {
  if (!fs.accessSync(dir)) {
    fs.mkdirSync(dir, true);
  }
}

/**
 * 完整流程：选文件 → 复制进沙箱 → 写一条连接。
 *
 * 返回值刻意不抛异常：每一步的失败原因都要能原样显示给用户，而不是变成一句
 * "导入失败"。
 */
export async function importDatabaseFile(context: common.Context, port: number): Promise<ImportOutcome> {
  if (port <= 0) {
    return outcome(false, false, '后端还没就绪，稍后再试', '', '');
  }

  let uri: string = '';
  try {
    uri = await pickOneDatabaseFile(context);
  } catch (error) {
    return outcome(false, false, `打开文件选择器失败：${describe(error)}`, '', '');
  }
  if (uri.length === 0) {
    return outcome(false, true, '已取消', '', '');
  }

  const dir: string = `${context.filesDir}/dbx/imported`;
  let destPath: string = '';
  try {
    ensureDir(dir);
    destPath = uniqueTargetPath(dir, sanitizeFileName(baseNameOf(uri)));
    const size: number = copyInto(uri, destPath);
    hilog.info(DOMAIN, TAG, '已导入数据库文件：%{public}s（%{public}d 字节）', destPath, size);
    if (size === 0) {
      // 0 字节的 .db 是合法的（SQLite 会把它当空库初始化），但要留个日志，
      // 免得后面"打开是空的"被当成 bug 查。
      hilog.warn(DOMAIN, TAG, '导入的文件是 0 字节，SQLite 会把它当成空库');
    }
  } catch (error) {
    return outcome(false, false, `复制到应用目录失败：${describe(error)}`, '', '');
  }

  const slash: number = destPath.lastIndexOf('/');
  const fileName: string = slash >= 0 ? destPath.substring(slash + 1) : destPath;
  const connectionName: string = splitExtension(fileName)[0];

  try {
    const list: DbxHttpResult = await listConnections(port);
    if (list.status !== 200) {
      throw new Error(`读取连接列表失败（HTTP ${list.status}）`);
    }
    const id: string = util.generateRandomUUID(true);
    const body: string = appendConnectionBody(list.body, sqliteConnectionJson(id, connectionName, destPath));
    const saved: DbxHttpResult = await saveConnections(port, body);
    if (saved.status < 200 || saved.status >= 300) {
      throw new Error(`保存连接失败（HTTP ${saved.status}）：${saved.body.substring(0, 200)}`);
    }
  } catch (error) {
    // 文件已经进来了，这一步失败就退回"路径给你，自己填"——不能让用户白选一次文件。
    return outcome(false, false, `文件已放入应用目录，但自动建连失败：${describe(error)}`, destPath, connectionName);
  }

  hilog.info(DOMAIN, TAG, '已注册连接 %{public}s → %{public}s', connectionName, destPath);
  return outcome(true, false, `已导入「${fileName}」`, destPath, connectionName);
}
