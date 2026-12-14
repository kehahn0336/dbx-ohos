// 下载「全量内置」所需的全部 driver 包 + JDBC 插件 zip，供离线包构造使用。
// 用法：node tools/fetch-offline-agents.mjs [--only h2,snowflake] [--concurrency 4]
//
// 输出目录：spike/offline-agents/raw/
//   dbx-agent-<db_type>-<version>.tar.zst   （35 个，共约 370MB）
//   dbx-jdbc-plugin-latest.zip
//
// 校验：下载后比对 agent-registry.json 里的 sha256，不符则报错并保留文件供排查。
// 本机坑位：getcwd 坏（全绝对路径）、rm 不可用（用 fs.unlinkSync）、脚本一律 node。

import fs from 'node:fs';
import path from 'node:path';
import https from 'node:https';
import { createHash } from 'node:crypto';

const ROOT = '/storage/Users/currentUser/project/dbx-ohos';
const OUT = `${ROOT}/spike/offline-agents/raw`;
const REGISTRY = `${ROOT}/agent-registry.json`;
const JDBC_PLUGIN_URL =
  'https://github.com/t8y2/dbx/releases/latest/download/dbx-jdbc-plugin-latest.zip';
const UA = 'Mozilla/5.0 (X11; Linux aarch64) dbx-ohos-offline-fetch';

// GitHub 直连实测会被限速到整批超时（25/35 全部 timeout，连 1MB 的小文件都下不动）。
// 上游自己的 CDN 快得多，路径规则见 dbx-core::github_url_to_r2_path：driver → agents/drivers/<文件名>
const R2_BASE = 'https://dl.dbxio.com';
function r2Url(githubUrl) {
  return `${R2_BASE}/agents/drivers/${githubUrl.split('/').pop()}`;
}

fs.mkdirSync(OUT, { recursive: true });

const args = process.argv.slice(2);
const argOf = (flag) => {
  const i = args.indexOf(flag);
  return i >= 0 ? args[i + 1] : undefined;
};
const only = argOf('--only')?.split(',').map((s) => s.trim()).filter(Boolean) ?? null;
// 实测：并发 6 会把 github 的连接占满，大文件拖着小文件一起 120s 超时（25/35 失败）。
// 降到 2~3 + 把超时放宽到 5 分钟 + 失败重试，反而更快。
const concurrency = Number(argOf('--concurrency') ?? 3);
const TIMEOUT_MS = Number(argOf('--timeout') ?? 300000);
const RETRIES = Number(argOf('--retries') ?? 3);

const registry = JSON.parse(fs.readFileSync(REGISTRY, 'utf8'));

// 只取「有 jar、且没有 native 内置」的驱动 —— native 那 17 个已经编译进 .so，不必重复内置。
const targets = [];
for (const [dbType, info] of Object.entries(registry.drivers)) {
  const jar = info.jar;
  if (!jar || !jar.url || !jar.size) continue;
  if (info.native) continue; // 已有 .so，跳过
  if (only && !only.includes(dbType)) continue;
  targets.push({ dbType, ...jar, version: info.version });
}
targets.sort((a, b) => b.size - a.size);

const totalBytes = targets.reduce((n, t) => n + t.size, 0);
console.log(`待下载 ${targets.length} 个驱动，合计 ${(totalBytes / 1048576).toFixed(1)} MB（压缩）`);
console.log(`输出：${OUT}\n`);

function sha256File(file) {
  return new Promise((resolve, reject) => {
    const h = createHash('sha256');
    fs.createReadStream(file)
      .on('data', (c) => h.update(c))
      .on('end', () => resolve(h.digest('hex')))
      .on('error', reject);
  });
}

// 跟随重定向（github release 会 302 到 objects.githubusercontent.com）
function fetchTo(url, dest, redirects = 0) {
  return new Promise((resolve, reject) => {
    if (redirects > 5) return reject(new Error('too many redirects'));
    const req = https.get(url, { headers: { 'User-Agent': UA, Accept: '*/*' } }, (res) => {
      const code = res.statusCode;
      if (code >= 300 && code < 400 && res.headers.location) {
        res.resume();
        return fetchTo(new URL(res.headers.location, url).toString(), dest, redirects + 1)
          .then(resolve, reject);
      }
      if (code !== 200) {
        res.resume();
        return reject(new Error(`HTTP ${code}`));
      }
      const tmp = `${dest}.partial`;
      const ws = fs.createWriteStream(tmp);
      res.pipe(ws);
      ws.on('finish', () => {
        ws.close(() => {
          fs.renameSync(tmp, dest);
          resolve(fs.statSync(dest).size);
        });
      });
      ws.on('error', reject);
    });
    req.on('error', reject);
    req.setTimeout(TIMEOUT_MS, () => req.destroy(new Error('timeout')));
  });
}

async function ensure(item) {
  const name = item.url.split('/').pop();
  const dest = path.join(OUT, name);
  if (fs.existsSync(dest)) {
    const size = fs.statSync(dest).size;
    if (size === item.size) {
      const sha = await sha256File(dest);
      if (!item.sha256 || sha === item.sha256) return { name, cached: true, size };
      console.log(`  ! ${name} 已存在但 sha256 不符，重新下载`);
    }
    fs.unlinkSync(dest); // rm 不可用
  }
  const started = Date.now();
  let got = 0;
  let lastErr = null;
  // R2 优先，GitHub 兜底 —— 实测 GitHub 直连会被限速到全线超时
  const candidates = [r2Url(item.url), item.url];
  for (let attempt = 1; attempt <= RETRIES; attempt += 1) {
    try {
      got = await fetchTo(candidates[(attempt - 1) % candidates.length], dest);
      lastErr = null;
      break;
    } catch (err) {
      lastErr = err;
      if (fs.existsSync(dest)) fs.unlinkSync(dest);
      if (attempt < RETRIES) {
        // 退避：github 对密集请求会直接 hang up，硬重试只会继续失败
        await new Promise((r) => setTimeout(r, 2000 * attempt));
      }
    }
  }
  if (lastErr) throw new Error(`${lastErr.message}（重试 ${RETRIES} 次仍失败）`);
  const sha = await sha256File(dest);
  const ok = !item.sha256 || sha === item.sha256;
  const secs = ((Date.now() - started) / 1000).toFixed(1);
  return { name, cached: false, size: got, secs, ok, sha, expect: item.sha256 };
}

let done = 0;
let doneBytes = 0;
const results = [];

async function worker(queue) {
  for (;;) {
    const item = queue.shift();
    if (!item) return;
    try {
      const r = await ensure(item);
      done += 1;
      doneBytes += r.size;
      const tag = r.cached ? '缓存' : `${r.secs}s`;
      const mark = r.ok === false ? ' ✗sha不符' : ' ✓';
      console.log(
        `[${done}/${targets.length}] ${r.name.padEnd(42)} ${(r.size / 1048576).toFixed(1).padStart(7)} MB  ${tag}${mark}`
      );
      results.push({ ...item, ...r });
    } catch (err) {
      done += 1;
      console.log(`[${done}/${targets.length}] ${item.url.split('/').pop()}  ✗ ${err.message}`);
      results.push({ ...item, error: err.message });
    }
  }
}

const queue = [...targets];
await Promise.all(Array.from({ length: concurrency }, () => worker(queue)));

// JDBC 插件 zip（无 sha256 可校验，只报大小）
console.log('\n== JDBC 插件 ==');
try {
  const dest = path.join(OUT, 'dbx-jdbc-plugin-latest.zip');
  if (fs.existsSync(dest) && fs.statSync(dest).size > 1024) {
    console.log(`dbx-jdbc-plugin-latest.zip 已存在 ${(fs.statSync(dest).size / 1048576).toFixed(1)} MB（缓存）`);
  } else {
    const size = await fetchTo(JDBC_PLUGIN_URL, dest);
    console.log(`dbx-jdbc-plugin-latest.zip ✓ ${(size / 1048576).toFixed(1)} MB`);
  }
} catch (err) {
  console.log(`dbx-jdbc-plugin-latest.zip ✗ ${err.message}`);
}

const failed = results.filter((r) => r.error || r.ok === false);
const okBytes = results.filter((r) => !r.error && r.ok !== false).reduce((n, r) => n + r.size, 0);
console.log(`\n完成：成功 ${results.length - failed.length}/${results.length}，落盘 ${(okBytes / 1048576).toFixed(1)} MB`);
if (failed.length) {
  console.log('失败清单：');
  for (const f of failed) console.log('  -', f.dbType, f.error ?? 'sha256 mismatch');
  process.exitCode = 1;
}
