/*
 * dbx-ohos · 校验「原生侧写连接」这条链路（T5）。
 *
 * 它复刻的是 hap/entry/src/main/ets/common/dbxapi.ets + importer.ets 的算法：
 *   GET /api/connection/list  →  把返回的原文剥掉首尾方括号  →  追加一条新连接
 *   →  POST /api/connection/save
 *
 * 为什么值得单独写一个校验器：这里要证的不是"HTTP 通了"，而是两件更硬的事——
 *   1. **Rust 侧反序列化接受我们省略了一批字段后的 JSON**。
 *      省略的依据是 `#[serde(default)]`，而 ConnectionConfig 里恰好有一个字段
 *      没有它（`database`），这类事不真跑一遍就只是猜。
 *   2. **已有连接一个都不能丢**。save 是整表替换语义，一旦追加逻辑写错，
 *      用户原来的连接会被静默删掉 —— 这是最难在界面上察觉的破坏。
 *
 * 用法：node tools/check-connection-api.js <port> [要注册的文件路径]
 *   退出码 0 = 全通；非 0 = 有断言失败（细节打在 stdout）。
 */

const http = require('node:http');

const port = Number(process.argv[2]);
const dbPath = process.argv[3] || '/data/storage/el2/base/haps/entry/files/dbx/demo.db';

if (!Number.isInteger(port) || port <= 0) {
  console.error('用法：node tools/check-connection-api.js <port> [db文件路径]');
  process.exit(2);
}

let failures = 0;

function check(ok, label, detail) {
  console.log(`${ok ? 'OK  ' : 'FAIL'} ${label}${detail ? `  ${detail}` : ''}`);
  if (!ok) failures++;
}

function request(method, path, body) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      { host: '127.0.0.1', port, path, method, headers: { 'Content-Type': 'application/json' } },
      (res) => {
        let text = '';
        res.setEncoding('utf8');
        res.on('data', (chunk) => { text += chunk; });
        res.on('end', () => resolve({ status: res.statusCode, body: text }));
      }
    );
    req.on('error', reject);
    if (body !== undefined) req.write(body);
    req.end();
  });
}

/*
 * 与 sqliteConnectionJson() 逐字段对应。键名必须保持 snake_case
 * （Rust 的 ConnectionConfig 没有 rename_all），值也必须一致。
 * `database: null` 不能省 —— 它是全结构体里唯一没带 #[serde(default)] 的非必填字段。
 */
function sqliteConnection(id, name, hostPath) {
  return {
    id,
    name,
    db_type: 'sqlite',
    driver_profile: 'sqlite',
    driver_label: 'SQLite',
    url_params: '',
    host: hostPath,
    port: 0,
    username: '',
    password: '',
    database: null,
    color: '',
    connect_timeout_secs: 10,
    query_timeout_secs: 60,
    idle_timeout_secs: 60,
    keepalive_interval_secs: 30,
    ssl: false,
    sysdba: false,
    save_password: true,
    database_info: { productName: 'SQLite' }
  };
}

/** 与 appendConnectionBody() 同一套字符串处理：剥首尾方括号再拼。 */
function appendConnectionBody(listJson, newConnectionJson) {
  const trimmed = listJson.trim();
  if (trimmed.length < 2 || trimmed[0] !== '[' || trimmed[trimmed.length - 1] !== ']') {
    throw new Error(`连接列表不是 JSON 数组：${trimmed.slice(0, 120)}`);
  }
  const inner = trimmed.slice(1, -1).trim();
  return inner.length === 0
    ? `{"configs":[${newConnectionJson}]}`
    : `{"configs":[${inner},${newConnectionJson}]}`;
}

(async () => {
  console.log(`== 校验 /api/connection/save 的追加语义（port=${port}）==`);

  const before = await request('GET', '/api/connection/list');
  check(before.status === 200, 'GET /api/connection/list', `HTTP ${before.status}`);
  let existing;
  try {
    existing = JSON.parse(before.body);
    check(Array.isArray(existing), '列表是 JSON 数组', `${existing.length} 条`);
  } catch (error) {
    check(false, '列表可解析', error.message);
    process.exit(1);
  }

  const beforeIds = existing.map((c) => c.id);
  console.log(`     已有连接：${existing.map((c) => `${c.name}(${c.db_type})`).join(', ') || '(空)'}`);

  // 名字故意取得不可能与用户的重名，方便事后认出来是这次校验写进去的。
  const id = `apicheck-${Date.now()}`;
  const name = `apicheck-${Date.now()}`;
  const newConnectionJson = JSON.stringify(sqliteConnection(id, name, dbPath));

  const body = appendConnectionBody(before.body, newConnectionJson);
  const saved = await request('POST', '/api/connection/save', body);
  check(saved.status >= 200 && saved.status < 300, 'POST /api/connection/save',
    `HTTP ${saved.status}${saved.body ? ` ${saved.body.slice(0, 200)}` : ''}`);

  const after = await request('GET', '/api/connection/list');
  check(after.status === 200, '重新 GET 列表', `HTTP ${after.status}`);
  const now = JSON.parse(after.body);

  // 最容易出错、后果最重的一条：原有连接必须一条不少。
  const afterIds = new Set(now.map((c) => c.id));
  const lost = beforeIds.filter((existingId) => !afterIds.has(existingId));
  check(lost.length === 0, '原有连接一条都没丢', lost.length ? `丢了 ${lost.join(', ')}` : `${beforeIds.length} 条都在`);

  const created = now.find((c) => c.id === id);
  check(created !== undefined, '新连接已落库', created ? `name=${created.name}` : '没找到');
  if (created) {
    check(created.host === dbPath, 'host 路径原样往返', created.host);
    check(created.db_type === 'sqlite', 'db_type 正确', String(created.db_type));
    check(created.database === null, 'database 落到 null（而非报错）', JSON.stringify(created.database));
    check(created.save_password === true, 'save_password 保留', String(created.save_password));
  }
  check(now.length === existing.length + 1, '总数只 +1', `${existing.length} → ${now.length}`);

  console.log(`     已写入：id=${id}`);
  console.log(`== 结果：${failures === 0 ? 'PASS' : `FAIL（${failures} 项）`} ==`);
  process.exit(failures === 0 ? 0 : 1);
})().catch((error) => {
  console.error('异常：', error);
  process.exit(1);
});
