// libdbxshell.so —— 鸿蒙侧的 NAPI 入口，负责把 dbx 的 Rust 后端（axum 服务）
// 在应用进程内拉起来。
//
// 后端跑在同一条独立线程上（自建 tokio 运行时），它只知道"监听哪个端口"，
// 不知道 ArkWeb 的存在。UI 侧拿到端口后直接用它做同源地址：
//
//   const port = await dbxshell.startServer(filesDir + '/dbx', webDir)
//   Web({ src: `http://127.0.0.1:${port}/`, controller })
//
// 注意：dbx 的 Web 形态没有配 CORS，前端全部走相对路径 /api/...。
// 所以 UI 必须从 `http://127.0.0.1:<port>/` 这个源加载，不能从 rawfile 加载
// 再去请求 127.0.0.1 —— 那是跨源，会被浏览器拦掉。

/** 与 Rust 侧一致的 ABI 版本号。桥在加载时会自己核对并打日志。 */
export const abiVersion: () => number;

/**
 * 启动后端并等到它真正开始监听。耗时通常在几百毫秒内，超时上限 30 秒。
 *
 * 阻塞的部分跑在 NAPI 的 worker 线程上，不会卡住 UI 线程。
 *
 * @param dataDir 必填。后端的数据根目录（连接配置、`server.log` 都落这里）。
 *                必须是应用可写目录，一般传 `context.filesDir + '/dbx'`。
 * @param staticDir 前端产物目录（内含 `index.html`）。省略则只提供 API，
 *                  访问 `/` 会 404。前端资源从 rawfile 解到文件系统后传进来。
 * @param port 期望端口。省略或传 0 由系统分配，真实端口是 resolve 的值。
 * @returns 真实监听端口。
 * @throws 启动失败时抛 Error，message 里是 Rust 侧的原因（如端口被占）。
 */
export const startServer: (dataDir: string, staticDir?: string, port?: number) => Promise<number>;

/**
 * 请求优雅关停，最多等 `timeoutMs`（默认 8000）。
 *
 * @returns 0 表示已停止；1 表示超时（服务可能还在收尾）。
 */
export const stopServer: (timeoutMs?: number) => Promise<number>;

/**
 * 服务状态。
 *
 * - 0 IDLE     未启动
 * - 1 STARTING 启动中（运行时已拉起，尚未绑定端口）
 * - 2 READY    已就绪
 * - 3 FAILED   失败，原因看 {@link lastError}
 * - 4 STOPPED  已停止
 */
export const status: () => number;

/** 实际监听端口；未就绪时为 0。 */
export const port: () => number;

/** 最后一次错误信息；没有则为空串。 */
export const lastError: () => string;

/**
 * 【临时诊断】跑一轮 exec 探针，判定"应用沙箱能否 exec 自己释放的 ELF"。
 *
 * 报告是**追加**写到 logPath 的，同目录下另有捕获的 stdout/stderr。用完即删。
 *
 * @param subjects `|` 分隔的被试绝对路径列表；必须同时含签名版与未签名版，
 *                 否则单独一个"跑不起来"说明不了是签名、权限位还是挂载策略。
 * @param logPath  报告文件路径（目录不存在会自动建）
 * @returns 被试个数；-1 表示参数不合法
 */
export const probeExec: (subjects: string, logPath: string) => Promise<number>;
