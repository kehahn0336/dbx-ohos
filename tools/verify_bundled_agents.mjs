// 内置（NCP）agent 的批量验收：拉起应用 → 取端口 → 逐个验"列表上报 + 连接测试"。
//
// 判据（两件都要成立才算这个驱动通了）：
//   1) GET /api/agents/installed 里该驱动 installed=true && bundled=true && update_available=false
//   2) POST /api/connection/test 指向一个**必然连不上**的端口时，错误必须是**驱动层的连接错误**
//      （dial/refused/timeout…），而**不是** `Permission denied (os error 13)` ——
//      后者意味着子进程根本没起来（BinSec 挡在 execve 上）。
//
// 为什么要串在一条命令里：本机约束是「应用切后台后后端线程会停」（端口直接 refused），
// 分步执行必然假失败。
import { execFileSync } from 'node:child_process';

const BRIDGE = '/storage/Users/currentUser/.workbuddy/tools/hdc-bridge.js';
const REMOTE_DIR = '/data/app/el2/100/base/com.kehahn.dbx/haps/entry/files/dbx';
const DEAD_PORT = 1; // 必然没人监听，只验"能不能起来并真的去连"

const hdc = (args) =>
  execFileSync(process.execPath, [BRIDGE, 'call', 'hdc', '-t', '127.0.0.1:44219', ...args], { encoding: 'utf8' });
const curl = (args, timeout = 60) => execFileSync('curl', ['-s', '-m', String(timeout), ...args], { encoding: 'utf8' });

/** 探测某端口是否真的在应答（000/抛异常都算不应答）。 */
const portAlive = (p) => {
  try {
    const code = execFileSync('curl', ['-s', '-m', '3', '-o', '/dev/null', '-w', '%{http_code}',
      `http://127.0.0.1:${p}/api/agents/installed`], { encoding: 'utf8' });
    return code !== '000';
  } catch {
    return false;
  }
};

/**
 * 等后端真的就绪，返回端口。
 *
 * ⚠️ 不能"读一次日志就用"：装机后旧实例已死，而 server.log 里**最后一行 listening on
 * 还是上一轮的端口** → 会拿着一个已死的端口去请求，报 connection refused（踩过）。
 * 所以要「读日志 → 探活 → 不行再读」，直到应答或超时。
 */
async function waitForPort(budgetMs = 45000) {
  const deadline = Date.now() + budgetMs;
  let last = 0;
  while (Date.now() < deadline) {
    const line = hdc(['shell', `grep -a 'listening on' ${REMOTE_DIR}/server.log | tail -1`]);
    const port = Number((line.match(/(\d+)\s*$/) || [])[1]);
    if (port && port !== last) {
      last = port;
    }
    if (port && portAlive(port)) return port;
    await new Promise((r) => setTimeout(r, 1500));
  }
  throw new Error(`等了 ${budgetMs / 1000}s 也不见后端应答（最后读到的端口 ${last}）—— 应用起来了吗？`);
}

const connectionBody = (target) => {
  // ⚠️ store key ≠ 连接用的 db_type：etcd2 是 `etcd` + profile `etcd-v2`；
  //    rocketmq/rabbitmq 归在 `mq` 下，靠 profile + externalConfig.systemKind 区分。
  //    直接拿 store key 当 db_type 会被反序列化层拒（unknown variant），
  //    那样测的根本不是驱动，而是请求体（踩过 —— 三个"通过"其实是假通过）。
  const isMq = target.dbType === 'mq';
  return {
    config: {
      id: `ncp-${target.label}`, name: `ncp-${target.label}`, db_type: target.dbType,
      driver_profile: target.profile, driver_label: target.label, url_params: '',
      host: '127.0.0.1', port: DEAD_PORT, username: 'u', password: 'p',
      database: target.database || 'd',
      color: '', connect_timeout_secs: 5, query_timeout_secs: 5, idle_timeout_secs: 5,
      keepalive_interval_secs: 5, ssl: false, sysdba: false, connection_string: null,
      external_config: isMq
        ? {
            systemKind: target.profile,
            adminUrl: '',
            auth: { kind: 'none' },
            extra: { addresses: '127.0.0.1:1', namesrvAddr: '127.0.0.1:1' },
          }
        : null,
      jdbc_driver_class: null, jdbc_driver_paths: [], save_password: false,
    },
  };
};

// 期望内置的驱动：store key（@api/agents/installed 里的 db_type）+ 连接时用的形状。
// store key 决定 libdbx_agent_<key>.so 的名字；dbType/profile 决定怎么发起连接测试。
// ⚠️ 关于 mq（rocketmq/rabbitmq）：它们的**连接测试是进程内 Rust 做的**（实测测试期间
//    没有 NCP 子进程），所以这一行只证明"这个驱动在列表里被标成内置 + 请求能走到连接层"，
//    **不构成"NCP agent 起来了"的证据**。真正走 agent 的 MQ 是 kafka（mq/adapters/kafka.rs
//    里 AgentDriverClient::spawn）。要不要把 libdbx_agent_rocketmq.so / rabbitmq.so 留在包里
//    是体积问题，不是功能问题。
const EXPECTED = [
  { key: 'oracle', dbType: 'oracle', profile: 'oracle', label: 'oracle' },
  { key: 'kingbase', dbType: 'kingbase', profile: 'kingbase', label: 'kingbase' },
  { key: 'hive', dbType: 'hive', profile: 'hive', label: 'hive' },
  { key: 'vastbase', dbType: 'vastbase', profile: 'vastbase', label: 'vastbase' },
  { key: 'neo4j', dbType: 'neo4j', profile: 'neo4j', label: 'neo4j' },
  { key: 'cassandra', dbType: 'cassandra', profile: 'cassandra', label: 'cassandra' },
  { key: 'etcd', dbType: 'etcd', profile: 'etcd', label: 'etcd' },
  { key: 'etcd2', dbType: 'etcd', profile: 'etcd-v2', label: 'etcd2' },
  { key: 'argo', dbType: 'argo', profile: 'argo', label: 'argo' },
  { key: 'xugu', dbType: 'xugu', profile: 'xugu', label: 'xugu' },
  { key: 'iotdb', dbType: 'iotdb', profile: 'iotdb', label: 'iotdb' },
  { key: 'zookeeper', dbType: 'zookeeper', profile: 'zookeeper', label: 'zookeeper' },
  { key: 'rocketmq', dbType: 'mq', profile: 'rocketmq', label: 'rocketmq' },
  { key: 'rabbitmq', dbType: 'mq', profile: 'rabbitmq', label: 'rabbitmq' },
  // Rust agent（cdylib 路线）。duckdb 是**文件型**库：给它一个应用沙箱内**可写**的路径，
  // 期望它真的"连接成功"（= worker 起来 + JSON-RPC 往返 + DuckDB 引擎开库，三段全通）。
  // 注意不能用 `127.0.0.1` 当 host 骗它 —— dbx 会拼出 `/127.0.0.1` 这种路径，
  // 报的 Permission denied 是文件系统错，不是 BinSec 的 `(os error 13)`。
  { key: 'tdengine', dbType: 'tdengine', profile: 'tdengine', label: 'tdengine' },
  {
    key: 'duckdb', dbType: 'duckdb', profile: 'duckdb', label: 'duckdb',
    maySucceed: true, database: '/data/storage/el2/base/haps/entry/files/ncp-verify.duckdb',
  },
];

hdc(['shell', 'aa start -a EntryAbility -b com.kehahn.dbx']);
const port = await waitForPort();
console.log(`后端端口 ${port}（连接测试统一指向 127.0.0.1:${DEAD_PORT}，必然连不上）\n`);

const installed = JSON.parse(curl([`http://127.0.0.1:${port}/api/agents/installed`]));
const byKey = new Map(installed.map((d) => [d.db_type, d]));

console.log('驱动'.padEnd(12), 'bundled', 'installed', 'upd  ', '连接测试的错误（截断）');
console.log('-'.repeat(96));
let bad = 0;
for (const target of EXPECTED) {
  const entry = byKey.get(target.key);
  if (!entry) {
    console.log(`${target.key.padEnd(12)} !! 列表里没有这个驱动`);
    bad++;
    continue;
  }
  let detail = '';
  try {
    const out = curl(['-X', 'POST', `http://127.0.0.1:${port}/api/connection/test`,
      '-H', 'Content-Type: application/json', '-d', JSON.stringify(connectionBody(target))], 40);
    detail = JSON.parse(out).detail || out;
  } catch (err) {
    detail = `请求失败: ${err.message}`;
  }
  // 反向判据：出现这几类说明"请求根本没走到驱动" → 不能算通过
  //   ⚠️ 别用裸 "Permission denied"：DuckDB 引擎打不开文件时也会说 Permission denied
  //      （实测 `Cannot open file "/127.0.0.1": Permission denied`），那恰恰说明 worker
  //      **起来了并在正常干活**。BinSec 的拒绝长这样：`Permission denied (os error 13)`。
  const notReachedDriver = /Permission denied \(os error 13\)/i.test(detail)
    || /Failed to spawn agent process|Failed to start bundled/i.test(detail)
    || /unknown variant|deserialize/i.test(detail)
    || /is not installed/i.test(detail);
  const flagsOk = entry.bundled && entry.installed && !entry.update_available;
  const okRow = flagsOk && !notReachedDriver;  if (!okRow) bad++;
  console.log(
    target.key.padEnd(12),
    String(entry.bundled).padEnd(7),
    String(entry.installed).padEnd(9),
    String(entry.update_available).padEnd(5),
    (okRow ? '✓ ' : '✗ ') + detail.slice(0, 62),
  );
}

console.log('-'.repeat(96));
console.log(bad === 0 ? `全部通过：${EXPECTED.length} 个内置驱动都能起来并走到连接层` : `有 ${bad} 个不达标`);
process.exit(bad === 0 ? 0 : 1);
