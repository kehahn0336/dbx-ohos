#!/usr/bin/env node
/**
 * dbx-ohos · 探测「哪些数据库类型在鸿蒙交付产物里真的可用」
 *
 * 为什么需要：dbx 前端的选择器里有 81 个 db_type（`database-drivers.manifest.json`），
 * 但那是 UI 清单，不等于运行时能力。清单里 runtimeMode 分四类：
 *   native(31) / file(2) / agent(45) / external(3)
 * —— 其中 agent 那 45 个要额外下载驱动包，鸿蒙上没有 JRE、也未必跑得动独立进程。
 *
 * 判据不是看清单，是让**真后端**去连一次：驱动存在 → 报网络层错误（refused/timeout）；
 * 驱动不存在或要外部运行时 → 报「不支持 / 需要安装」这类配置层错误。
 * 两种错误的形状完全不同，一眼可辨。
 *
 * 用法：node tools/check-external-drivers.js <port>
 */
'use strict';

const PORT = process.argv[2];
if (!PORT) {
  console.error('用法: node tools/check-external-drivers.js <port>');
  process.exit(2);
}

/** 构造一条最小可用的连接配置（字段照抄 dbx 自己写出来的那条）。 */
function configFor(dbType, host, port, password) {
  return {
    id: '00000000-0000-4000-8000-000000000000',
    name: `probe-${dbType}`,
    db_type: dbType,
    driver_profile: dbType,
    driver_label: dbType,
    url_params: '',
    host: host,
    port: port,
    username: 'probe',
    password: password,
    color: '',
    database: null,
    connect_timeout_secs: 2,
    query_timeout_secs: 5,
    idle_timeout_secs: 5,
    keepalive_interval_secs: 30,
    ssl: false,
    sysdba: false,
    save_password: false,
    jdbc_driver_paths: [],
  };
}

async function probe(c, password) {
  const started = Date.now();
  try {
    const res = await fetch(`http://127.0.0.1:${PORT}/api/connection/test`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ config: configFor(c.dbType, c.host, c.port, password) }),
      signal: AbortSignal.timeout(20000),
    });
    const text = await res.text();
    // 后端错误是结构化 JSON，真正的话在 message 里，别只看外层。
    let msg = text;
    try {
      const parsed = JSON.parse(text);
      msg = parsed.message || parsed.error || parsed.detail || text;
      if (parsed.code) msg = `[${parsed.code}] ${msg}`;
    } catch (ignored) {
      // 非 JSON（成功路径返回的是纯字符串 JSON）→ 原样用
    }
    return { status: res.status, ms: Date.now() - started, body: msg };
  } catch (error) {
    return { status: 0, ms: Date.now() - started, body: `CLIENT_ERROR: ${error.message}` };
  }
}

/** 把后端返回的一句话归类：网络层 = 驱动真的在跑；配置层 = 驱动不在。 */
function classify(body) {
  const s = body.toLowerCase();
  // 先判「驱动根本没在里面」——这类话术很固定。
  if (/not compiled in this build|driver is not installed|not supported in this build|不支持|未编译/.test(s)) {
    return 'NOPROVIDER';
  }
  if (
    /refused|timed? ?out|unreachable|no route|os error 111|input\/output error|error sending request|server selection|连接被拒绝|超时/.test(
      s,
    )
  ) {
    return 'NETWORK';
  }
  if (/auth|password|denied|access|认证|密码/.test(s)) return 'AUTH';
  return 'OTHER';
}

// 覆盖四种 runtimeMode，各挑代表；sqlite 做对照（明文 / 带密码两条路）。
const CASES = [
  { label: 'mysql', dbType: 'mysql', mode: 'native', host: '127.0.0.1', port: 1 },
  { label: 'postgres', dbType: 'postgres', mode: 'native', host: '127.0.0.1', port: 1 },
  { label: 'redis', dbType: 'redis', mode: 'native', host: '127.0.0.1', port: 1 },
  { label: 'sqlserver', dbType: 'sqlserver', mode: 'native', host: '127.0.0.1', port: 1 },
  { label: 'clickhouse', dbType: 'clickhouse', mode: 'native', host: '127.0.0.1', port: 1 },
  { label: 'doris', dbType: 'doris', mode: 'native', host: '127.0.0.1', port: 1 },
  { label: 'starrocks', dbType: 'starrocks', mode: 'native', host: '127.0.0.1', port: 1 },
  { label: 'elasticsearch', dbType: 'elasticsearch', mode: 'native', host: '127.0.0.1', port: 1 },
  { label: 'mongodb', dbType: 'mongodb', mode: 'agent', host: '127.0.0.1', port: 1 },
  { label: 'oracle', dbType: 'oracle', mode: 'agent', host: '127.0.0.1', port: 1 },
  { label: 'hive', dbType: 'hive', mode: 'agent', host: '127.0.0.1', port: 1 },
  { label: 'duckdb', dbType: 'duckdb', mode: 'file·已裁', host: '', port: 0 },
  {
    label: 'sqlite·明文',
    dbType: 'sqlite',
    mode: 'file',
    host: '/data/storage/el2/base/haps/entry/files/dbx/__probe_missing__.db',
    port: 0,
    password: '',
  },
  {
    label: 'sqlite·给密码',
    dbType: 'sqlite',
    mode: 'file',
    host: '/data/storage/el2/base/haps/entry/files/dbx/__probe_missing__.db',
    port: 0,
    password: 'probe',
  },
];

(async () => {
  console.log('db_type'.padEnd(20), 'mode'.padEnd(11), 'kind'.padEnd(11), 'ms', '→ 后端原话');
  console.log('-'.repeat(118));
  const rows = [];
  for (const c of CASES) {
    const r = await probe(c, c.password ?? 'probe');
    const kind = r.status === 0 ? 'TRANSPORT' : classify(r.body);
    rows.push({ label: c.label, kind, r });
    const shown = r.body.replace(/\s+/g, ' ').slice(0, 76);
    console.log(c.label.padEnd(20), c.mode.padEnd(11), kind.padEnd(11), String(r.ms).padStart(5), '→', shown);
  }
  console.log();
  const usable = rows.filter((x) => x.kind === 'NETWORK' || x.kind === 'AUTH');
  console.log(`可用（驱动真在跑，网络层报错）：${usable.length}/${rows.length}`);
  console.log(`  ${usable.map((x) => x.label).join(', ')}`);
  const blocked = rows.filter((x) => x.kind === 'NOPROVIDER');
  console.log(`不可用（产物里没有 / 需外部运行时）：${blocked.map((x) => x.label).join(', ') || '（无）'}`);
})();
