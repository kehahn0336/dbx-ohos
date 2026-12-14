#!/usr/bin/env node
/**
 * make-release —— 把 hvigor 的默认产物（entry-default-*.hap）拷成**对外交付名**。
 *
 * 命名规则（韩老师定，2026-09-19）：
 *     NextDB-<版本号>-<类型>.hap
 *   版本号 = `hap/AppScope/app.json5` 的 versionName（单一来源，改一处即可）
 *   类型   = 构建模式 release / debug（不是签名状态）
 *   未签名版追加 `-unsigned` —— 否则会和签名版同名互相覆盖。
 *
 * 用法：
 *   node tools/make-release.mjs [--mode release|debug] [--unsigned] [--out <dir>]
 *   · 不传 --mode 时读上次构建记录（`release/.last-build.json`），再退回 debug
 *   · 产物落在 `<工程>/release/`，同时刷新 `.last-build.json`
 *
 * 产品档位（自用 self / 商店 store）不进文件名，但会打印并记进 `.last-build.json`
 * —— 它来自 `backend.ets` 的 WEB_VERSION 后缀，是"这一版到底带不带 AI/MCP"的判据。
 */
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const HERE = path.dirname(new URL(import.meta.url).pathname);
const ROOT = path.resolve(HERE, '..');

const argv = process.argv.slice(2);
const argOf = (name, dflt) => {
  const i = argv.indexOf(name);
  return i >= 0 && argv[i + 1] ? argv[i + 1] : dflt;
};
const UNSIGNED = argv.includes('--unsigned');

const OUT_DIR = argOf('--out', path.join(ROOT, 'release'));
const LAST_BUILD = path.join(OUT_DIR, '.last-build.json');
const APP_JSON5 = path.join(ROOT, 'hap/AppScope/app.json5');
const BACKEND_ETS = path.join(ROOT, 'hap/entry/src/main/ets/common/backend.ets');
const OUTPUTS = path.join(ROOT, 'hap/entry/build/default/outputs/default');

/** 读 app.json5 的 versionName（唯一版本号来源）。 */
function readVersion() {
  const src = fs.readFileSync(APP_JSON5, 'utf8');
  const m = src.match(/"versionName"\s*:\s*"([^"]+)"/);
  if (!m) throw new Error(`读不到 versionName：${APP_JSON5}`);
  return m[1];
}

/** 读 WEB_VERSION 后缀 → 档位（self = AI/MCP 保留；store = 收起）。 */
function readFlavor() {
  try {
    const src = fs.readFileSync(BACKEND_ETS, 'utf8');
    const m = src.match(/const WEB_VERSION = 'v\d+-(store|self)'/);
    return m ? m[1] : 'unknown';
  } catch {
    return 'unknown';
  }
}

function readLastMode() {
  try {
    return JSON.parse(fs.readFileSync(LAST_BUILD, 'utf8')).mode;
  } catch {
    return undefined;
  }
}

const version = readVersion();
const flavor = readFlavor();
const mode = argOf('--mode', readLastMode() || 'debug');
if (!['debug', 'release'].includes(mode)) {
  console.error(`[make-release] --mode 只能是 debug 或 release，收到：${mode}`);
  process.exit(1);
}

// 档位闸门（2026-10-29 韩老师定）：1.2.2 store 档过审后不再出非 AI 版本，一律 self。
// 这里 fail 而不是警告，是因为"出错了包"到下架才发现代价太大。
if (flavor === 'store') {
  console.error('[make-release] 拒绝打包：当前档位是 store（收起 AI/MCP）。');
  console.error('  2026-10-29 起只出 AI 版 —— 把 backend.ets 的 WEB_VERSION 后缀改回 -self 再打。');
  process.exit(1);
}
if (flavor === 'unknown') {
  console.warn('[make-release] ⚠ 读不到 WEB_VERSION 档位（期望 vNN-self / vNN-store），按未知档位继续。');
}

const src = path.join(OUTPUTS, `entry-default-${UNSIGNED ? 'unsigned' : 'signed'}.hap`);
if (!fs.existsSync(src)) {
  console.error(`[make-release] 找不到构建产物：${src}`);
  console.error('  · 签名版缺失：先跑 `sh build.sh hap`');
  console.error('  · 未签名版缺失：hvigor 正常构建都会产出它，否则删 entry/build 全量重建');
  process.exit(1);
}

const name = `NextDB-${version}-${mode}${UNSIGNED ? '-unsigned' : ''}.hap`;
const dst = path.join(OUT_DIR, name);

// 输出目录由我们自己创建/写入（构建产物目录属主是 file_manager，就地覆写会 EPERM，
// 所以走"先 unlink 再新建"；这里目标目录是我们自己的，直接写即可）。
fs.mkdirSync(OUT_DIR, { recursive: true });
if (fs.existsSync(dst)) fs.unlinkSync(dst);
const buf = fs.readFileSync(src);
fs.writeFileSync(dst, buf);

const sha = crypto.createHash('sha256').update(buf).digest('hex');
const mb = (buf.length / 1024 / 1024).toFixed(1);

// 自检：未签名版必须是"真的没签名"（签名版比它多一段签名数据，体积明显更大）
const signedSize = fs.existsSync(path.join(OUTPUTS, 'entry-default-signed.hap'))
  ? fs.statSync(path.join(OUTPUTS, 'entry-default-signed.hap')).size : 0;
const unsignedSize = fs.existsSync(path.join(OUTPUTS, 'entry-default-unsigned.hap'))
  ? fs.statSync(path.join(OUTPUTS, 'entry-default-unsigned.hap')).size : 0;

fs.writeFileSync(LAST_BUILD, JSON.stringify({
  name, version, mode, flavor, unsigned: UNSIGNED, bytes: buf.length, sha256: sha,
  builtAt: new Date().toISOString(),
}, null, 2) + '\n');

console.log('=== 交付产物 ===');
console.log(`  文件   ${dst}`);
console.log(`  大小   ${mb} MB（${buf.length} bytes）`);
console.log(`  sha256 ${sha}`);
console.log(`  来源   ${path.basename(src)}（档位 ${flavor} / 模式 ${mode}）`);
if (signedSize && unsignedSize) {
  console.log(`  自检   签名版 ${(signedSize / 1024 / 1024).toFixed(1)} MB vs 未签名版 `
    + `${(unsignedSize / 1024 / 1024).toFixed(1)} MB（差值 ${signedSize - unsignedSize} B = 签名数据）`);
}
