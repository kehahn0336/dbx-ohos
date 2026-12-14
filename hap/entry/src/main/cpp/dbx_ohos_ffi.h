/*
 * libdbx_ohos_ffi.so 对外的 C ABI。
 *
 * 这份声明与 Rust 侧 crates/dbx-ohos-ffi/src/lib.rs 的 #[no_mangle] 函数一一对应。
 * 改任何一边都必须同步另一边 —— 名字或签名错了不会在编译期报错，只会在运行时
 * dlsym / 链接阶段以 undefined symbol 出现。
 *
 * 语义速查：
 *   - start 立即返回；用 wait_ready 等就绪。
 *   - status 的取值见下方 dbx_status_t。
 *   - 返回 u16 端口的函数，在服务未就绪时返回 0。
 */

#ifndef DBX_OHOS_FFI_H
#define DBX_OHOS_FFI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* 与 Rust 侧 ABI_VERSION 必须一致；桥在启动前先核对。 */
#define DBX_OHOS_ABI_VERSION 1

/* start 的返回值 */
#define DBX_START_OK 0
#define DBX_START_ALREADY (-1)
#define DBX_START_FAILED (-2)

/* wait_ready 的返回值 */
#define DBX_WAIT_READY 0
#define DBX_WAIT_TIMEOUT 1
#define DBX_WAIT_FAILED 2
#define DBX_WAIT_STOPPED 3

/* 服务状态 */
typedef enum {
    DBX_STATUS_IDLE = 0,
    DBX_STATUS_STARTING = 1,
    DBX_STATUS_READY = 2,
    DBX_STATUS_FAILED = 3,
    DBX_STATUS_STOPPED = 4,
} dbx_status_t;

int32_t dbx_ohos_abi_version(void);

/*
 * data_dir 必填（应用可写目录）。static_dir 传 NULL 表示只提供 API；前端产物
 * 目录最终由 ArkTS 从 rawfile 解出来后传进来。bind_host 传 NULL 用 127.0.0.1。
 * port 传 0 由系统分配，用 dbx_ohos_server_port 读回真实值。
 */
int32_t dbx_ohos_server_start(const char *data_dir,
                              const char *static_dir,
                              const char *bind_host,
                              uint16_t port);

int32_t dbx_ohos_server_wait_ready(uint32_t timeout_ms);

int32_t dbx_ohos_server_status(void);

uint16_t dbx_ohos_server_port(void);

/*
 * 把最后一次错误信息写进 buf（含结尾 NUL），返回写入字节数（不含 NUL）。
 * buf 为 NULL 或长度不够时返回所需长度，不写入任何内容。
 */
int32_t dbx_ohos_server_error(char *buf, uint32_t buf_len);

int32_t dbx_ohos_server_stop(uint32_t timeout_ms);

/*
 * 【临时诊断】跑一轮 exec 探针：被试能不能在本应用进程里被 exec。
 *
 * subjects   `|` 分隔的被试绝对路径列表
 * log_path   报告文件（追加写）；同目录下会生成捕获的 stdout/stderr
 * 返回       被试个数；-1 表示参数不合法
 *
 * subjects 里必须同时包含"同一份二进制的签名版与未签名版"，否则拿不到结论 ——
 * 单独一个"跑不起来"说明不了是签名、权限位还是挂载策略。
 */
int32_t dbx_ohos_probe_exec(const char *subjects, const char *log_path);

#ifdef __cplusplus
}
#endif

#endif /* DBX_OHOS_FFI_H */
