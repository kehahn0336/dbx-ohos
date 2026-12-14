/*
 * 与进程内 dbx 后端的 HTTP 契约层。
 *
 * 为什么原生侧要直连后端：dbx 自己的前端跑在 ArkWeb 里，侧栏的"连接"是它启动时
 * 从 `/api/connection/list` 拉下来的一份数据。我们想在原生侧完成"导入一个 .db 并
 * 让它出现在侧栏"，就只能同时做两件事 —— 把文件放进沙箱、把连接写进这份数据。
 * 前者靠 picker + copy，后者只能靠这套 HTTP 接口。
 *
 * 鉴权：后端带着 `DBX_DISABLE_PASSWORD=1` 启动（见 crates/dbx-ohos-ffi/src/lib.rs），
 * `auth_middleware` 的第一条分支就是 `if state.password_disabled { return next.run(req) }`，
 * 所以这里不需要任何会话令牌。
 *
 * 一个必须讲清楚的设计点 —— **连接列表全程当字符串处理，不做 JSON 反序列化再序列化**：
 *
 *   `POST /api/connection/save` 是"整表替换"语义（传什么就只剩什么），所以我们必须
 *   把后端刚返回的列表原样带回去再追加一条。一旦中途把它 parse 成一个我们自己声明的
 *   接口再 stringify，**所有我们没声明的字段都会被静默丢掉** —— 而这个 DTO 有 60 多个
 *   字段（SSH 隧道层、密钥路径、可见库白名单、Redis 哨兵……），少一个就可能把用户
 *   已有的连接悄悄改坏。字符串拼接没有这个问题。
 */

import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0xD0B0;
const TAG = 'DBX-OHOS';

/** 本地回环，连不上就是后端没起或被系统冻结，短超时即可。 */
const CONNECT_TIMEOUT_MS: number = 4000;
const READ_TIMEOUT_MS: number = 20000;

/** 一次 HTTP 往返。刻意返回状态码而不是抛异常：调用方要按状态码分支处理。 */
export interface DbxHttpResult {
  status: number;
  body: string;
}

function jsonHeader(): Record<string, string> {
  const header: Record<string, string> = { 'Content-Type': 'application/json' };
  return header;
}

async function call(
  port: number,
  path: string,
  method: http.RequestMethod,
  body?: string,
  readTimeout: number = READ_TIMEOUT_MS
): Promise<DbxHttpResult> {
  const req = http.createHttp();
  try {
    const options: http.HttpRequestOptions = {
      method: method,
      header: jsonHeader(),
      connectTimeout: CONNECT_TIMEOUT_MS,
      readTimeout: readTimeout,
      expectDataType: http.HttpDataType.STRING
    };
    if (body !== undefined) {
      options.extraData = body;
    }
    const resp = await req.request(`http://127.0.0.1:${port}${path}`, options);
    const text: string = (resp.result === undefined || resp.result === null) ? '' : String(resp.result);
    return { status: resp.responseCode, body: text };
  } finally {
    req.destroy();
  }
}

/** 取回已保存的连接列表（原始 JSON 文本）。 */
export function listConnections(port: number): Promise<DbxHttpResult> {
  return call(port, '/api/connection/list', http.RequestMethod.GET);
}

/**
 * 让后端从「已在磁盘上」的离线包装驱动。
 *
 * 走路径而不是走 `/agents/import-offline` 上传：内置包有几百 MB，拼成 multipart
 * body 在回环地址上跑一趟纯属浪费。后端为此开了 `/agents/import-offline-path`。
 *
 * 超时给到 15 分钟 —— 全量内置要落几十个 jar，20s 的默认读超时远远不够，
 * 而这里一旦超时返回，调用方就会误判成"还没装"从而反复重试。
 */
export function importOfflinePackage(port: number, packagePath: string): Promise<DbxHttpResult> {
  const body: string = JSON.stringify({ path: packagePath });
  return call(port, '/api/agents/import-offline-path', http.RequestMethod.POST, body, 15 * 60 * 1000);
}

/** 整表保存连接。bodyJson 由 appendConnectionBody 构造。 */
export function saveConnections(port: number, bodyJson: string): Promise<DbxHttpResult> {
  return call(port, '/api/connection/save', http.RequestMethod.POST, bodyJson);
}

/*
 * 下面是写进 connections 表的字段。
 *
 * 取值依据不是猜的，是从真机上已经连上的那条 sqlite 连接里读回来的 ——
 * `dbx.db` 的 `connections.config_json` 实测为：
 *   {"id":"696ab8e2-…","name":"demo","db_type":"sqlite","driver_profile":"sqlite",
 *    "driver_label":"SQLite","url_params":"","host":"/data/storage/el2/base/haps/entry/
 *    files/dbx/demo.db","port":0,"username":"","password":"","database":null,"color":"",
 *    "connect_timeout_secs":10,"query_timeout_secs":60,"idle_timeout_secs":60,
 *    "keepalive_interval_secs":30,"ssl":false,"sysdba":false,"connection_string":null,
 *    "external_config":null,"jdbc_driver_class":null,"jdbc_driver_paths":[],
 *    "save_password":true,"database_info":{"productName":"SQLite"}}
 *
 * 注意键名是 **snake_case**：`ConnectionConfig` 在 Rust 侧只有 `db_type` 这类字段带
 * `#[serde(default)]`，但结构体本身没有 `rename_all`，而前端 TS 类型里也是 `db_type`
 * —— 两端一致，不要"顺手"改成 camelCase。
 *
 * 被省略的字段（connection_string / external_config / jdbc_driver_class /
 * jdbc_driver_paths / attached_databases / transport_layers …）在 Rust 侧全都带
 * `#[serde(default)]`，省略等价于给默认值。
 *
 * **唯一例外是 `database`**：`pub database: Option<String>` 是全结构体里唯一没带
 * `#[serde(default)]` 的非必填字段（其余 7 个没属性的 id/name/db_type/host/port/
 * username/password 都是真必填，下面都给了）。所以这里**显式写 `null`**，
 * 不去赌 serde 对 Option 缺省的隐式行为。
 */
interface DbxDatabaseInfo {
  productName: string;
}

interface DbxImportedConnection {
  id: string;
  name: string;
  db_type: string;
  driver_profile: string;
  driver_label: string;
  url_params: string;
  host: string;
  port: number;
  username: string;
  password: string;
  database: string | null;
  color: string;
  connect_timeout_secs: number;
  query_timeout_secs: number;
  idle_timeout_secs: number;
  keepalive_interval_secs: number;
  ssl: boolean;
  sysdba: boolean;
  save_password: boolean;
  database_info: DbxDatabaseInfo;
}

/** 造一条指向沙箱内文件的 SQLite 连接。host 字段存的就是文件路径。 */
export function sqliteConnectionJson(id: string, name: string, hostPath: string): string {
  const info: DbxDatabaseInfo = { productName: 'SQLite' };
  const config: DbxImportedConnection = {
    id: id,
    name: name,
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
    database_info: info
  };
  return JSON.stringify(config);
}

/**
 * 把后端返回的连接列表原样包进 save 的请求体，并在尾部追加一条新连接。
 *
 * 只做首尾方括号的剥除与拼接，不解析内容 —— 理由见文件头。
 */
export function appendConnectionBody(listJson: string, newConnectionJson: string): string {
  const trimmed: string = listJson.trim();
  const wellFormed: boolean = trimmed.length >= 2
    && trimmed.charAt(0) === '['
    && trimmed.charAt(trimmed.length - 1) === ']';
  if (!wellFormed) {
    hilog.error(DOMAIN, TAG, '连接列表不是 JSON 数组：%{public}s', trimmed.substring(0, 120));
    throw new Error(`连接列表不是 JSON 数组：${trimmed.substring(0, 120)}`);
  }
  const inner: string = trimmed.substring(1, trimmed.length - 1).trim();
  if (inner.length === 0) {
    return `{"configs":[${newConnectionJson}]}`;
  }
  return `{"configs":[${inner},${newConnectionJson}]}`;
}
