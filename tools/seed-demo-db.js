#!/usr/bin/env node
/**
 * seed-demo-db.js —— 往 dbx 的应用沙箱里造一个演示 SQLite 库并灌数据。
 *
 * 为什么要这么绕：
 *   鸿蒙应用沙箱（`/data/storage/el2/base/haps/entry/files/...`）对 WorkBuddy 侧
 *   和 `hdc shell` 都不可写：
 *     - WorkBuddy 的 Bash 跑在自己进程的挂载命名空间里，看不到别的应用的沙箱（ENOENT）；
 *     - `hdc file send` 进应用沙箱被 SELinux 拒（permission denied）；
 *     - `hdc shell "echo > ..."` 同样被拒。
 *   → 唯一可靠的通道是**让应用自己去写**，也就是走它自己的 HTTP API。
 *
 * 但 dbx 的 `/api/query/execute` 并不能凭空建库：
 *   - `ATTACH DATABASE '<新文件>'` 会 500（`unable to open database`），
 *     因为 sqlx 打开主库时没带 SQLITE_OPEN_CREATE，附加库沿用同一批标志；
 *   - `/connection/test` 与普通建连都是 create_if_missing=false，不存在的路径直接报错。
 *   → 目前实测**唯一能造出新文件**的 SQL 是 `VACUUM INTO '<路径>'`。
 *
 * 于是流程是：
 *   1) 连上一个**已存在**的库（这里用 dbx 自己的元数据库 dbx.db）；
 *   2) `VACUUM INTO '<目标>.db'` —— 目标文件被创建（内容是 dbx.db 的副本）；
 *   3) 断掉，改连 `<目标>.db`（现在它存在了，可以正常连）；
 *   4) 在它上面跑 `tools/seed/demo.sql`：DROP 掉全部旧对象 + 建演示 schema + 灌数据。
 *      （脚本是幂等的，可以反复跑。）
 *
 * 用法：
 *   node tools/seed-demo-db.js <port>
 *   node tools/seed-demo-db.js            # 端口从环境变量 DBX_PORT 取
 *
 * 端口怎么拿（dbx 每次启动随机绑定，port=0）：
 *   B="node ~/.workbuddy/tools/hdc-bridge.js call hdc -t 127.0.0.1:44219"
 *   sh -c "$B shell 'grep -a \"listening on\" /data/app/el2/100/base/com.kehahn.dbx/haps/entry/files/dbx/server.log | tail -1'"
 *
 * 注意：应用必须在前台。被切到后台时鸿蒙会冻结进程，端口还在 LISTEN 但不 accept，
 * 所有请求都会超时 —— 那不是 bug，见 docs/OHOS-ENV-NOTES.md §11。
 */

const fs = require('fs');
const path = require('path');

const PORT = Number(process.argv[2] || process.env.DBX_PORT || 0);
const DIR = process.env.DBX_DIR
  || '/data/storage/el2/base/haps/entry/files/dbx';   // 应用**自身视角**的 files/dbx
const SQL_FILE = path.join(__dirname, 'seed', 'demo.sql');

if (!PORT) {
  console.error('用法: node tools/seed-demo-db.js <port>   （或设 DBX_PORT）');
  process.exit(2);
}

async function req(method, pathname, body, ms = 40000) {
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), ms);
  try {
    const r = await fetch(`http://127.0.0.1:${PORT}${pathname}`, {
      method,
      headers: { 'Content-Type': 'application/json' },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: ac.signal,
    });
    return { status: r.status, text: await r.text() };
  } catch (e) {
    return { err: e.name };
  } finally {
    clearTimeout(timer);
  }
}

function cfg(id, dbPath) {
  return { id, name: id, db_type: 'sqlite', host: dbPath, port: 0, username: '', password: '' };
}

function detail(res) {
  if (res.err) return `ERR ${res.err}`;
  try {
    const j = JSON.parse(res.text);
    if (j.detail) return `${res.status} | ${String(j.detail).replace(/\s+/g, ' ').slice(0, 220)}`;
  } catch { /* 非 JSON */ }
  return String(res.status);
}

async function connect(id, dbPath) {
  const r = await req('POST', '/api/connection/connect', { config: cfg(id, dbPath), clientAttempt: Date.now() });
  if (r.err || r.status !== 200) throw new Error(`connect ${dbPath} 失败: ${detail(r)}`);
}

async function disconnect(id) {
  await req('POST', '/api/connection/disconnect', { connectionId: id });
}

(async () => {
  const demo = `${DIR}/demo.db`;
  const meta = `${DIR}/dbx.db`;

  const v = await req('GET', '/api/version', undefined, 6000);
  if (v.err) {
    console.error(`后端无响应（${v.err}）—— 应用可能不在前台。请先把它切到最前面再跑。`);
    process.exit(1);
  }
  console.log(`后端在线: ${v.text.slice(0, 60)}`);

  // 1) 目标库还不存在时，用 VACUUM INTO 把它造出来（内容先是 dbx.db 的副本，下一步会整库替换）
  const probe = await req('POST', '/api/connection/test',
    { config: cfg('probe', demo) }, 15000);
  if (probe.status !== 200) {
    console.log(`目标库尚不存在，用 VACUUM INTO 创建 ...`);
    await connect('seed-vacuum', meta);
    const r = await req('POST', '/api/query/execute',
      { connectionId: 'seed-vacuum', database: 'main', sql: `VACUUM INTO '${demo}'` });
    console.log(`  VACUUM INTO → ${detail(r)}`);
    await disconnect('seed-vacuum');
    if (r.err || r.status !== 200) process.exit(1);
  } else {
    console.log('目标库已存在，跳过创建。');
  }

  // 2) 直接连目标库，整库重置成演示 schema
  await connect('seed-reset', demo);
  const sql = fs.readFileSync(SQL_FILE, 'utf8');
  const run = await req('POST', '/api/query/execute-script',
    { connectionId: 'seed-reset', database: 'main', sql });
  console.log(`整库重置 → ${detail(run)}`);

  // 3) 验证
  const check = async (tag, q) => {
    const r = await req('POST', '/api/query/execute', { connectionId: 'seed-reset', database: 'main', sql: q });
    if (r.err || r.status !== 200) return console.log(`  ${tag} → ${detail(r)}`);
    console.log(`  ${tag} → ${JSON.stringify(JSON.parse(r.text).rows).slice(0, 240)}`);
  };
  console.log('--- 验证 ---');
  await check('对象', "SELECT type || ': ' || name AS o FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type DESC, name");
  await check('行数(客户/商品/订单/明细)',
    'SELECT (SELECT count(*) FROM customers) || " / " || (SELECT count(*) FROM products)' +
    ' || " / " || (SELECT count(*) FROM orders) || " / " || (SELECT count(*) FROM order_items) AS n');

  await disconnect('seed-reset');
  console.log(`\n完成。连接时「文件路径」填：${demo}`);
})().catch((e) => {
  console.error('失败:', e.message);
  process.exit(1);
});
