#!/usr/bin/env node
/**
 * dbx-ohos · 驱动能力矩阵：把**清单里全部 db_type** 在真后端上逐个打一遍
 *
 * 与 check-external-drivers.js 的区别：那个是抽样（14 例），这个是全量（81 例），
 * 并且加上两条**平台能力**探针 —— 这两条决定"云端库能不能用"：
 *   · DNS 解析：musl/OHOS 上的 getaddrinfo 是否可用（不行就只能填 IP）
 *   · TLS 握手：rustls 的根证书从哪来（webpki-roots 内置 vs 系统 CA store）
 *
 * 判据同前：让后端去连一个必然连不上的地址，看报错形状。
 *   网络层（refused / timeout / I/O error / server selection）→ 驱动在，真的去连了
 *   配置层（driver is not installed / not compiled in this build）→ 驱动不在
 *   参数层（invalid / required / missing）→ 驱动在，只是我给的参数不够
 *
 * 用法：node tools/check-driver-matrix.js <port> [manifest路径]
 */
'use strict';

const fs = require('fs');

const PORT = process.argv[2];
const MANIFEST =
  process.argv[3] ||
  '/storage/Users/currentUser/project/dbx-ohos/dbx/crates/dbx-core/assets/database-drivers.manifest.json';

if (!PORT) {
  console.error('用法: node tools/check-driver-matrix.js <port> [manifest路径]');
  process.exit(2);
}

const drivers = JSON.parse(fs.readFileSync(MANIFEST, 'utf8')).drivers;

function configFor(o) {
  const config = {
    id: '00000000-0000-4000-8000-000000000000',
    name: `probe-${o.label || o.dbType}`,
    db_type: o.dbType,
    driver_profile: o.driverProfile || o.dbType,
    driver_label: o.label || o.dbType,
    url_params: '',
    host: o.host,
    port: o.port,
    username: 'probe',
    password: o.password === undefined ? 'probe' : o.password,
    color: '',
    database: null,
    connect_timeout_secs: 2,
    query_timeout_secs: 5,
    idle_timeout_secs: 5,
    keepalive_interval_secs: 30,
    ssl: o.ssl === true,
    sysdba: false,
    save_password: false,
    jdbc_driver_paths: [],
  };
  // MQ 系列把配置放在 external_config 里（不进 ConnectionConfig 的顶层字段）。
  // 不带上它，无论驱动在不在，后端都只会回一句笼统的 "not compiled/not configured"。
  if (o.externalConfig) config.external_config = o.externalConfig;
  return config;
}

async function probe(o) {
  const t0 = Date.now();
  try {
    const res = await fetch(`http://127.0.0.1:${PORT}/api/connection/test`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ config: configFor(o) }),
      signal: AbortSignal.timeout(25000),
    });
    const text = await res.text();
    let msg = text;
    try {
      const p = JSON.parse(text);
      msg = p.detail || p.message || p.error || text;
    } catch (ignored) {
      /* 成功路径返回纯字符串 */
    }
    return { ms: Date.now() - t0, msg: String(msg) };
  } catch (error) {
    return { ms: Date.now() - t0, msg: `CLIENT_ERROR: ${error.message}` };
  }
}

function classify(msg) {
  const s = msg.toLowerCase();
  if (/not compiled in this build|not included in this dbx build|driver is not installed|not supported in this build|没有编译|未编译/.test(s)) {
    return 'NOPROVIDER';
  }
  // 文件型驱动的"文件不存在"其实说明驱动是好的，只是路径没东西 —— 单独归一类
  if (/file does not exist|no such file/.test(s)) return 'OK_FILE';
  if (
    /refused|timed? ?out|unreachable|input\/output error|error sending request|server selection|os error 111|econnrefused|failed to connect|connection.*(fail|clos|reset)/.test(
      s,
    )
  ) {
    return 'NETWORK';
  }
  if (/invalid|required|missing|not specified|must |unsupported option|认证|密码|参数/.test(s)) return 'PARAM';
  if (/lookup|dns|resolve|name or service|host not found|nodename/.test(s)) return 'DNS_FAIL';
  return 'OTHER';
}

const KIND_NOTE = {
  NETWORK: '驱动在，网络不通（预期）',
  DNS_FAIL: 'DNS 解析失败',
  PARAM: '驱动在，参数不足',
  NOPROVIDER: '产物里没有此驱动',
  OTHER: '需人工看',
};

(async () => {
  // 目标：必然连不上的地址，目的是看错误形状而非连通性
  const cases = drivers.map((d) => {
    const isFile = d.runtimeMode === 'file';
    return {
      dbType: d.dbType,
      label: d.label || d.dbType,
      mode: d.runtimeMode,
      level: d.supportLevel || '',
      host: isFile ? '/data/storage/el2/base/haps/entry/files/dbx/__probe_missing__.db' : '127.0.0.1',
      port: isFile ? 0 : 1,
      password: d.dbType === 'sqlite' ? '' : 'probe',
    };
  });

  const platform = [
    { dbType: 'postgres', label: '平台·DNS解析', mode: 'platform', level: '', host: 'www.baidu.com', port: 1 },
    {
      dbType: 'elasticsearch',
      label: '平台·HTTPS/TLS',
      mode: 'platform',
      level: '',
      host: 'www.baidu.com',
      port: 443,
      ssl: true,
    },
    {
      dbType: 'redis',
      label: '平台·Redis-TLS',
      mode: 'platform',
      level: '',
      host: 'www.baidu.com',
      port: 443,
      ssl: true,
    },
  ];

  // `mq` 是个"外壳" db_type，真正决定走哪套 adapter 的是 external_config.systemKind。
  // 只探 mq 本身只能验到面板在不在；拆开逐个探才能看出哪个 adapter 真能落地。
  const mqVariants = ['kafka', 'rocketmq', 'rabbitmq', 'pulsar'].map((kind) => ({
    dbType: 'mq',
    label: `mq·${kind}`,
    driverProfile: kind,
    mode: 'mq-variant',
    level: 'connect',
    host: '127.0.0.1',
    port: 1,
    externalConfig: { systemKind: kind, adminUrl: 'http://127.0.0.1:1' },
  }));

  // 第一轮是"裸配置"，只能验到模块在不在。这一轮把各自必需的外部配置补齐，
  // 才能把「缺驱动 / 缺 agent / 缺参数 / 真能连」四种区分开 —— 只看裸配置会把
  // 三者混成同一句报错。
  const configured = [
    {
      dbType: 'mqtt',
      label: 'mqtt·配置齐',
      mode: 'configured',
      level: 'connect',
      host: '127.0.0.1',
      port: 1,
      // MqttConnectionConfig 存在 external_config 里，camelCase，clientId 必填。
      externalConfig: { host: '127.0.0.1', port: 1, clientId: 'dbx-probe' },
    },
    {
      dbType: 'mq',
      label: 'mq·rocketmq+namesrv',
      driverProfile: 'rocketmq',
      mode: 'configured',
      level: 'connect',
      host: '127.0.0.1',
      port: 1,
      externalConfig: {
        systemKind: 'rocketmq',
        adminUrl: 'http://127.0.0.1:1',
        extra: { namesrvAddr: '127.0.0.1:1' },
      },
    },
  ];

  const all = [...cases, ...mqVariants, ...configured, ...platform];
  const results = [];
  for (const c of all) {
    const r = await probe(c);
    results.push({ ...c, kind: classify(r.msg), ms: r.ms, msg: r.msg.replace(/\s+/g, ' ') });
    process.stderr.write('.');
  }
  process.stderr.write('\n\n');

  const byMode = {};
  for (const r of results) (byMode[r.mode] ||= []).push(r);

  for (const mode of ['native', 'file', 'agent', 'external', 'mq-variant', 'configured', 'platform']) {
    const list = byMode[mode];
    if (!list) continue;
    console.log(`\n########## runtimeMode = ${mode}（${list.length}） ##########`);
    console.log('db_type'.padEnd(20), 'kind'.padEnd(11), 'lvl'.padEnd(9), 'ms'.padEnd(6), '后端原话');
    for (const r of list) {
      console.log(
        (r.label || r.dbType).padEnd(20),
        r.kind.padEnd(11),
        String(r.level).padEnd(9),
        String(r.ms).padEnd(6),
        r.msg.slice(0, 86),
      );
    }
  }

  console.log('\n\n########## 汇总 ##########');
  const ok = results.filter((r) => r.kind === 'NETWORK' || r.kind === 'PARAM' || r.kind === 'OK_FILE');
  const bad = results.filter((r) => r.kind === 'NOPROVIDER');
  const weird = results.filter((r) => r.kind === 'OTHER' || r.kind === 'DNS_FAIL');
  const nameOf = (r) => r.label || r.dbType;
  console.log(`可用（${ok.length}）：` + ok.map(nameOf).join(', '));
  console.log(`\n不可用（${bad.length}）：` + bad.map(nameOf).join(', '));
  console.log(`\n待看（${weird.length}）：` + weird.map((r) => `${nameOf(r)}(${r.kind})`).join(', '));

  // /tmp 在本机是只读的（EROFS），必须落在工程目录里。
  const out = require('path').join(__dirname, '..', 'spike', 'hosttest', 'out', 'driver-matrix.json');
  fs.writeFileSync(out, JSON.stringify(results, null, 1));
  console.log('\n明细已写 ' + out);
})();
