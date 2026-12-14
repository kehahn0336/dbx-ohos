// 把 raw/ 下的 dbx-agent-*.tar.zst 解成离线包所需的裸 jar。
//
// 包内结构（对齐 dbx-core agent_service.rs::tar_zstd_driver_package_info）：
//   agent-registry.json          只含 1 个 driver，其 jar.url 末段即 jar 文件名
//   drivers/<jar 文件名>         真正的 jar
//
// 离线包命名规范（agent_offline_export.rs:347）：dbx-agent-{db_type}.jar（不带版本号）
//
// 用法：node tools/unpack-offline-agents.mjs [--only h2,snowflake]
// 输出：spike/offline-agents/jars/dbx-agent-<db_type>.jar
//       spike/offline-agents/jars/manifest.json  （size + sha256，供构造 registry 用）

import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { decompress } from 'fzstd';
import * as tar from 'tar-stream';

const ROOT = '/storage/Users/currentUser/project/dbx-ohos';
const RAW = `${ROOT}/spike/offline-agents/raw`;
const OUT = `${ROOT}/spike/offline-agents/jars`;
// fzstd / tar-stream 装在 spike/zstdtool 下；从脚本所在目录解析，避免 cwd 依赖（本机 getcwd 坏）
const MODDIR = `${ROOT}/spike/zstdtool/node_modules`;

fs.mkdirSync(OUT, { recursive: true });

const args = process.argv.slice(2);
const onlyArg = args.includes('--only') ? args[args.indexOf('--only') + 1] : null;
const only = onlyArg ? onlyArg.split(',').map((s) => s.trim()).filter(Boolean) : null;

function listTar(buf) {
  return new Promise((resolve, reject) => {
    const entries = new Map();
    const ex = tar.extract();
    ex.on('entry', (header, stream, next) => {
      const chunks = [];
      stream.on('data', (c) => chunks.push(c));
      stream.on('end', () => {
        entries.set(header.name, Buffer.concat(chunks));
        next();
      });
      stream.resume();
    });
    ex.on('finish', () => resolve(entries));
    ex.on('error', reject);
    ex.end(buf);
  });
}

const files = fs
  .readdirSync(RAW)
  .filter((f) => f.startsWith('dbx-agent-') && f.endsWith('.tar.zst'))
  .sort();

if (!files.length) {
  console.log(`raw/ 里没有 tar.zst，先跑 node tools/fetch-offline-agents.mjs`);
  process.exit(1);
}

const manifest = [];
let okCount = 0;
const failed = [];
let totalOut = 0;

for (const file of files) {
  const src = path.join(RAW, file);
  try {
    const compressed = fs.readFileSync(src);
    const raw = decompress(compressed);
    const entries = await listTar(Buffer.from(raw));

    const regBuf = entries.get('agent-registry.json');
    if (!regBuf) throw new Error('包内缺少 agent-registry.json');
    const reg = JSON.parse(regBuf.toString('utf8'));
    const dbTypes = Object.keys(reg.drivers ?? {});
    if (dbTypes.length !== 1) throw new Error(`包内 driver 数 = ${dbTypes.length}（应为 1）`);
    const dbType = dbTypes[0];
    if (only && !only.includes(dbType)) continue;

    const driver = reg.drivers[dbType];
    const jarUrl = driver.jar?.url;
    if (!jarUrl) throw new Error('driver 没有 jar artifact（可能是 native 包）');
    const jarName = jarUrl.split('/').pop();
    const entryName = `drivers/${jarName}`;
    const jarBuf = entries.get(entryName);
    if (!jarBuf) throw new Error(`包内缺少 ${entryName}`);

    // 离线包规范：dbx-agent-{db_type}.jar（不带版本）
    const outName = `dbx-agent-${dbType}.jar`;
    const outPath = path.join(OUT, outName);
    if (fs.existsSync(outPath)) fs.unlinkSync(outPath); // rm 不可用
    fs.writeFileSync(outPath, jarBuf);

    const sha256 = createHash('sha256').update(jarBuf).digest('hex');
    manifest.push({
      db_type: dbType,
      file: outName,
      size: jarBuf.length,
      sha256,
      version: driver.version,
      label: driver.label,
      jre: driver.jre,
      source: file,
    });
    okCount += 1;
    totalOut += jarBuf.length;
    console.log(
      `✓ ${dbType.padEnd(20)} ${(jarBuf.length / 1048576).toFixed(1).padStart(7)} MB  ${outName}`
    );
  } catch (err) {
    failed.push({ file, error: err.message });
    console.log(`✗ ${file}  ${err.message}`);
  }
}

manifest.sort((a, b) => a.db_type.localeCompare(b.db_type));
fs.writeFileSync(
  path.join(OUT, 'manifest.json'),
  JSON.stringify(manifest, null, 2) + '\n'
);

console.log(
  `\n解包完成：${okCount}/${files.length}，jar 合计 ${(totalOut / 1048576).toFixed(1)} MB`
);
console.log(`输出：${OUT}`);
console.log(`清单：${path.join(OUT, 'manifest.json')}`);
if (failed.length) {
  console.log('\n失败：');
  for (const f of failed) console.log('  -', f.file, f.error);
  process.exitCode = 1;
}
