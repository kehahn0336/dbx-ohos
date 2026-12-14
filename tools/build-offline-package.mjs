// 把解好的 jar + JDBC 插件打成「全量离线包」，供 HAP 内置、启动时自动导入。
//
// 目标 zip 结构（对齐 dbx-core 两处校验）：
//   agent-registry.json                                  离线注册表，jar.url 一律 offline://
//   dbx-agent-<db_type>.jar                              35 个裸 jar（不带版本号）
//   jdbc/offline-manifest.json                           {format_version, plugin_entry, bundles[]}
//   jdbc/plugin.zip                                      JDBC 插件（plugin_entry 必须等于该常量）
//   jdbc/maven/<id>/manifest.json                        JdbcMavenBundleInfo
//   jdbc/maven/<id>/jars/<file_name>                     真实 jar
//
// 关键约束（改前先读源码）：
//   - agent_offline_export.rs:347  jar 文件名固定 dbx-agent-{db_type}.jar
//   - jdbc.rs:716                  plugin_entry 必须 == "jdbc/plugin.zip"
//   - jdbc.rs:719                  bundles 不能为空，否则整个 payload 报错
//   - jdbc.rs:728                  bundle.id 必须 == maven_bundle_id(coordinate)（: → _）
//
// 用法：node tools/build-offline-package.mjs
// 输出：spike/offline-agents/agents-offline.zip

import fs from 'node:fs';
import path from 'node:path';
import https from 'node:https';
import { createHash } from 'node:crypto';
import yazl from 'yazl';

const ROOT = '/storage/Users/currentUser/project/dbx-ohos';
const JARS = `${ROOT}/spike/offline-agents/jars`;
const RAW = `${ROOT}/spike/offline-agents/raw`;
const OUT = `${ROOT}/spike/offline-agents/agents-offline.zip`;
const REGISTRY_SRC = `${ROOT}/agent-registry.json`;

// 通用 JDBC 的 bundle 清单（第二套清单，别与 agent-registry.json 混为一谈）
const MANAGED_ASSETS = `${ROOT}/dbx/apps/desktop/src/lib/database/managedJdbcAssets.json`;
//
// 要内置的 bundle，写成 "<driver>.<bundleKey>"。
// phoenix.direct（embedded 直连 HBase/ZK）是 151.2 MB —— 体积代价过大，
// 且直连要求本机配好 HBase/ZooKeeper，在鸿蒙 PC 上不现实，故不内置；
// 仅支持连 Phoenix Query Server 的 thin 客户端。
const WANTED_BUNDLES = ['prestosql.driver', 'phoenix.query_server', 'phoenix.logging'];
// 下载走这个镜像（见下方「3. JDBC payload」里的说明）；manifest 的 metadata 仍写原始 repository。
const DOWNLOAD_REPOSITORY = 'https://repo1.maven.org/maven2/';

const JDBC_PLUGIN_ENTRY = 'jdbc/plugin.zip';
const PRESTO_COORDINATE = 'io.prestosql:presto-jdbc:350';
const PRESTO_VERSION = '350';
const PRESTO_JAR_URL =
  'https://repo.maven.apache.org/maven2/io/prestosql/presto-jdbc/350/presto-jdbc-350.jar';
const PRESTO_REPOSITORY = 'https://repo.maven.apache.org/maven2/';

function sha256File(file) {
  const h = createHash('sha256');
  h.update(fs.readFileSync(file));
  return h.digest('hex');
}

// jdbc.rs:1109 —— 非 [A-Za-z0-9.-] 的字符一律替换成 _
function mavenBundleId(coordinate) {
  let id = '';
  for (const ch of coordinate.trim()) {
    id += /[A-Za-z0-9.\-]/.test(ch) ? ch : '_';
  }
  return id === '' ? 'maven-driver' : id;
}

function fetchTo(url, dest, redirects = 0) {
  return new Promise((resolve, reject) => {
    if (redirects > 5) return reject(new Error('too many redirects'));
    https.get(url, { headers: { 'User-Agent': 'dbx-ohos-offline-builder' } }, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        res.resume();
        return fetchTo(new URL(res.headers.location, url).toString(), dest, redirects + 1).then(resolve, reject);
      }
      if (res.statusCode !== 200) {
        res.resume();
        return reject(new Error(`HTTP ${res.statusCode}`));
      }
      const ws = fs.createWriteStream(dest);
      res.pipe(ws);
      ws.on('finish', () => ws.close(resolve));
      ws.on('error', reject);
    }).on('error', reject);
  });
}

// ---- 1. jar 清单 ----
const manifestPath = path.join(JARS, 'manifest.json');
if (!fs.existsSync(manifestPath)) {
  console.log('缺少 jars/manifest.json，先跑 node tools/unpack-offline-agents.mjs');
  process.exit(1);
}
const jarManifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
const srcRegistry = JSON.parse(fs.readFileSync(REGISTRY_SRC, 'utf8'));

if (!jarManifest.length) {
  console.log('jar 清单为空，先跑解包');
  process.exit(1);
}

// ---- 2. 离线 registry：jar.url 改 offline://，去掉 version 后缀 ----
const drivers = {};
let totalJar = 0;
for (const item of jarManifest) {
  const jarPath = path.join(JARS, item.file);
  if (!fs.existsSync(jarPath)) {
    console.log(`✗ 缺少 ${item.file}，跳过`);
    continue;
  }
  const size = fs.statSync(jarPath).size;
  const sha256 = sha256File(jarPath);
  totalJar += size;
  const src = srcRegistry.drivers[item.db_type] ?? {};
  drivers[item.db_type] = {
    version: item.version ?? src.version,
    label: item.label ?? src.label ?? item.db_type,
    min_app_version: src.min_app_version ?? '0.6.14',
    jre: item.jre ?? src.jre,
    // 离线包规范：url 指向包内文件名，format 省略（= None，导入时直接落位不解压）
    jar: { url: `offline://${item.file}`, sha256, size },
    native: {},
  };
}
const driverCount = Object.keys(drivers).length;
console.log(`离线 registry：${driverCount} 个驱动，jar 合计 ${(totalJar / 1048576).toFixed(1)} MB`);

// ---- 3. JDBC payload ----
//
// ⚠️ `managedJdbcAssets.json` 是【独立于 agent-registry.json 的第二套清单】。
//    走 DatabaseType::Jdbc + driver_profile 的数据库（prestosql / phoenix）从这里取 bundle，
//    文件系统的 35 个驱动那条路完全碰不到它们 —— 改动/核查都别漏了这一份。
const pluginPath = path.join(RAW, 'dbx-jdbc-plugin-latest.zip');
let jdbcPayload = null;
if (fs.existsSync(pluginPath)) {
  const assets = JSON.parse(fs.readFileSync(MANAGED_ASSETS, 'utf8'));
  const repository = assets.repository;
  const mavenDir = path.join(RAW, 'maven');
  fs.mkdirSync(mavenDir, { recursive: true });

  const bundles = [];
  for (const key of WANTED_BUNDLES) {
    const [driverKey, bundleKey] = key.split('.');
    const entry = assets.drivers?.[driverKey]?.bundles?.[bundleKey];
    if (!entry) {
      console.log(`✗ managedJdbcAssets 里没有 ${key}，跳过`);
      continue;
    }
    const art = entry.artifact;
    const dest = path.join(mavenDir, art.file_name);
    if (!fs.existsSync(dest) || fs.statSync(dest).size < 1024) {
      // 本机 DNS 把 repo.maven.apache.org 解析到的节点返回的证书只有 IP SAN、没有 DNS name，
      // Node 会报 ERR_TLS_CERT_ALTNAME_INVALID。repo1.maven.org 是同一仓库的官方别名且正常。
      // 完整性不依赖 TLS：下面用 managedJdbcAssets.json 自带的 sha256 校验兜底。
      const base = DOWNLOAD_REPOSITORY ?? repository;
      const group = art.group_id.replace(/\./g, '/');
      const cls = art.classifier ? `-${art.classifier}` : '';
      const url =
        `${base}${group}/${art.artifact_id}/${art.version}/` +
        `${art.artifact_id}-${art.version}${cls}.${art.extension}`;
      console.log(`下载 ${key} → ${art.file_name}（${(art.size / 1048576).toFixed(1)} MB）…`);
      await fetchTo(url, dest);
    }
    const sha256 = sha256File(dest);
    if (art.sha256 && sha256 !== art.sha256) {
      throw new Error(`${art.file_name} sha256 不符：期望 ${art.sha256}，实际 ${sha256}`);
    }
    if (entry.id !== mavenBundleId(entry.coordinate)) {
      throw new Error(`${key} bundle id 与 mavenBundleId(coordinate) 不一致：${entry.id}`);
    }
    bundles.push({
      id: entry.id,
      coordinate: entry.coordinate,
      manifest: {
        id: entry.id,
        coordinate: entry.coordinate,
        scope: 'runtime',
        repositories: [repository],
        installed_at: new Date().toISOString(),
        path: `jdbc/maven/${entry.id}`,
        artifacts: [
          {
            ...art,
            path: `jars/${art.file_name}`,
            size: fs.statSync(dest).size,
            sha256,
          },
        ],
      },
      jarPath: dest,
      jarFile: art.file_name,
    });
    console.log(`  ✓ ${key} → ${entry.id}`);
  }

  if (bundles.length === 0) {
    throw new Error('bundles 不能为空（jdbc.rs:719），整个 JDBC payload 会报错');
  }
  jdbcPayload = {
    manifest: {
      format_version: 1,
      plugin_entry: JDBC_PLUGIN_ENTRY,
      bundles: bundles.map((b) => ({ id: b.id, coordinate: b.coordinate })),
    },
    pluginPath,
    bundles,
  };
  console.log(
    `JDBC payload：plugin ${(fs.statSync(pluginPath).size / 1048576).toFixed(1)} MB + ${bundles.length} 个 bundle`
  );
} else {
  console.log('未找到 dbx-jdbc-plugin-latest.zip，本次不携带 JDBC payload');
}

// ---- 4. 打 zip ----
// jar / plugin 本身已是压缩包，二次 deflate 几乎无收益且极慢 → 一律 store。
if (fs.existsSync(OUT)) fs.unlinkSync(OUT);
const zip = new yazl.ZipFile();
const store = { store: true };

zip.addBuffer(
  Buffer.from(JSON.stringify({ jre: null, jres: {}, drivers }, null, 2), 'utf8'),
  'agent-registry.json',
  store
);
for (const item of jarManifest) {
  const jarPath = path.join(JARS, item.file);
  if (!fs.existsSync(jarPath)) continue;
  // 🔴 必须放在 drivers/ 下：dbx-core 的 collect_offline_entries 只认
  // `drivers/*.jar`（见 agent_service.rs:3293），放包根目录会被整包忽略，
  // 报错 "Offline package contains no drivers compatible with platform"。
  zip.addFile(jarPath, `drivers/${item.file}`, store);
}
if (jdbcPayload) {
  zip.addBuffer(Buffer.from(JSON.stringify(jdbcPayload.manifest, null, 2), 'utf8'), 'jdbc/offline-manifest.json', store);
  zip.addFile(jdbcPayload.pluginPath, JDBC_PLUGIN_ENTRY, store);
  for (const b of jdbcPayload.bundles) {
    zip.addBuffer(
      Buffer.from(JSON.stringify(b.manifest, null, 2), 'utf8'),
      `jdbc/maven/${b.id}/manifest.json`,
      store
    );
    zip.addFile(b.jarPath, `jdbc/maven/${b.id}/jars/${b.jarFile}`, store);
  }
}

zip.outputStream
  .pipe(fs.createWriteStream(OUT))
  .on('close', () => {
    const size = fs.statSync(OUT).size;
    console.log(`\n离线包已生成：${OUT}`);
    console.log(`  ${driverCount} 个驱动 + ${jdbcPayload ? 'JDBC 插件' : '无 JDBC payload'}`);
    console.log(`  体积 ${(size / 1048576).toFixed(1)} MB`);
  })
  .on('error', (err) => {
    console.log('写 zip 失败：', err.message);
    process.exitCode = 1;
  });
zip.end();
