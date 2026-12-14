// dbx-ohos · NAPI 桥（ArkTS <-> Rust 后端）
//
// 这一层只做三件事：把 ArkTS 的字符串/数字拆成 C 参数、把阻塞的启动等待挪到
// worker 线程（NAPI 的 async work）、把结果包成 Promise 回给 ArkTS。
//
// 为什么不让 Rust 直接说 NAPI：napi_* 是一组宏 + 函数指针表，Rust 侧要用得自己
// 维护绑定；而这一侧的 NAPI 工程骨架（CMake + libace_napi.z.so + hilog）是现成的。
// 等接口面涨到几十个再考虑换，现在桥一层 C++ 的代价远小于给 Rust 造绑定。
//
// 链接方式：在本模块的 CMakeLists 里用 `-l:libdbx_ohos_ffi.so` 精确文件名链接
// （见 CMakeLists 的注释），loader 记进 DT_NEEDED 的是 SONAME。**不要**改成运行时
// dlopen：鸿蒙应用进程有 linker namespace 隔离，dlopen 自己数据目录里的 .so 会失败。
//
// 一个副作用值得留意：Init() 里会调一次 dbx_ohos_abi_version()。这会把
// libdbx_ohos_ffi.so 的装载提前到 `import` 那一刻 —— 如果它加载失败，
// ArkTS 侧 import 出来就是 undefined，而不是等到调 startServer 才报错。
// 这是刻意的：把"引擎没被正确打包"暴露得早一点。

#include <napi/native_api.h>
#include <hilog/log.h>

#include <cstdint>
#include <cstring>
#include <string>

#include "dbx_ohos_ffi.h"

namespace {

constexpr uint32_t kLogDomain = 0xD0B0;
constexpr const char *kTag = "DBX-OHOS";

// 与 Rust 侧一致：30s 足够起一个本地服务，超时就说明卡住了，不该让用户干等。
constexpr uint32_t kReadyTimeoutMs = 30000;
constexpr uint32_t kStopTimeoutMs = 8000;

#define LOGI(...) ((void)OH_LOG_Print(LOG_APP, LOG_INFO, kLogDomain, kTag, __VA_ARGS__))
#define LOGW(...) ((void)OH_LOG_Print(LOG_APP, LOG_WARN, kLogDomain, kTag, __VA_ARGS__))
#define LOGE(...) ((void)OH_LOG_Print(LOG_APP, LOG_ERROR, kLogDomain, kTag, __VA_ARGS__))

// 取一个 UTF-8 字符串参数。非字符串或取值失败都返回空串。
std::string ReadString(napi_env env, napi_value value) {
    if (value == nullptr) return {};
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_string) return {};

    size_t length = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) return {};

    std::string buffer(length + 1, '\0');
    size_t written = 0;
    if (napi_get_value_string_utf8(env, value, buffer.data(), length + 1, &written) != napi_ok) {
        return {};
    }
    buffer.resize(written);
    return buffer;
}

// 取一个整数参数；缺省或取不到就用 fallback。
int32_t ReadInt(napi_env env, napi_value value, int32_t fallback) {
    if (value == nullptr) return fallback;
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, value, &type) != napi_ok || type != napi_number) return fallback;
    int32_t out = fallback;
    if (napi_get_value_int32(env, value, &out) != napi_ok) return fallback;
    return out;
}

// 读 Rust 侧记下的最后一条错误。
std::string ReadLastError() {
    char buffer[1024] = {0};
    int32_t written = dbx_ohos_server_error(buffer, sizeof buffer);
    if (written <= 0) return {};
    return std::string(buffer);
}

// ---------------------------------------------------------------------------
// startServer：起服务 + 等就绪，放在 worker 线程上跑
// ---------------------------------------------------------------------------

struct StartWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string data_dir;
    std::string static_dir;
    uint16_t port = 0;
    int32_t start_rc = DBX_START_FAILED;
    int32_t ready_rc = DBX_WAIT_FAILED;
    uint16_t bound_port = 0;
    std::string error;
};

void StartExecute(napi_env /*env*/, void *data) {
    auto *work = static_cast<StartWork *>(data);
    const char *static_dir = work->static_dir.empty() ? nullptr : work->static_dir.c_str();

    LOGI("启动后端：data_dir=%{public}s static_dir=%{public}s port=%{public}u",
         work->data_dir.c_str(), static_dir ? static_dir : "(none)", work->port);

    work->start_rc = dbx_ohos_server_start(work->data_dir.c_str(), static_dir, "127.0.0.1", work->port);
    if (work->start_rc == DBX_START_OK) {
        work->ready_rc = dbx_ohos_server_wait_ready(kReadyTimeoutMs);
        work->bound_port = dbx_ohos_server_port();
    }
    if (work->start_rc != DBX_START_OK || work->ready_rc != DBX_WAIT_READY) {
        work->error = ReadLastError();
        if (work->error.empty()) {
            work->error = "后端启动失败（start=" + std::to_string(work->start_rc) + ", ready=" +
                          std::to_string(work->ready_rc) + "）";
        }
    }
}

void StartComplete(napi_env env, napi_status /*status*/, void *data) {
    auto *work = static_cast<StartWork *>(data);

    if (work->start_rc == DBX_START_OK && work->ready_rc == DBX_WAIT_READY) {
        LOGI("后端就绪，端口 %{public}u", work->bound_port);
        napi_value port = nullptr;
        napi_create_uint32(env, work->bound_port, &port);
        napi_resolve_deferred(env, work->deferred, port);
    } else {
        LOGE("后端启动失败 start=%{public}d ready=%{public}d: %{public}s", work->start_rc,
             work->ready_rc, work->error.c_str());
        napi_value message = nullptr;
        napi_create_string_utf8(env, work->error.c_str(), NAPI_AUTO_LENGTH, &message);
        napi_value error = nullptr;
        napi_create_error(env, nullptr, message, &error);
        napi_reject_deferred(env, work->deferred, error);
    }

    napi_delete_async_work(env, work->work);
    delete work;
}

napi_value StartServer(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    auto *work = new StartWork();
    work->data_dir = ReadString(env, argc > 0 ? args[0] : nullptr);
    work->static_dir = ReadString(env, argc > 1 ? args[1] : nullptr);

    // 端口 0 之外的非法值一律当 0（交给系统分配）—— 与其报错不如让它起来，
    // 真实端口反正要读回来。
    int32_t requested = ReadInt(env, argc > 2 ? args[2] : nullptr, 0);
    work->port = (requested > 0 && requested <= 65535) ? static_cast<uint16_t>(requested) : 0;

    if (work->data_dir.empty()) {
        delete work;
        napi_throw_type_error(env, nullptr, "startServer(dataDir, staticDir?, port?)：dataDir 不能为空");
        return nullptr;
    }

    napi_value promise = nullptr;
    if (napi_create_promise(env, &work->deferred, &promise) != napi_ok) {
        delete work;
        napi_throw_error(env, nullptr, "创建 Promise 失败");
        return nullptr;
    }

    napi_value resource_name = nullptr;
    napi_create_string_utf8(env, "dbxStartServer", NAPI_AUTO_LENGTH, &resource_name);
    if (napi_create_async_work(env, nullptr, resource_name, StartExecute, StartComplete, work,
                               &work->work) != napi_ok) {
        napi_value message = nullptr;
        napi_create_string_utf8(env, "创建 async work 失败", NAPI_AUTO_LENGTH, &message);
        napi_value error = nullptr;
        napi_create_error(env, nullptr, message, &error);
        napi_reject_deferred(env, work->deferred, error);
        delete work;
        return promise;
    }

    napi_queue_async_work(env, work->work);
    return promise;
}

// ---------------------------------------------------------------------------
// stopServer
// ---------------------------------------------------------------------------

struct StopWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    uint32_t timeout_ms = kStopTimeoutMs;
    int32_t rc = 1;
};

void StopExecute(napi_env /*env*/, void *data) {
    auto *work = static_cast<StopWork *>(data);
    work->rc = dbx_ohos_server_stop(work->timeout_ms);
}

void StopComplete(napi_env env, napi_status /*status*/, void *data) {
    auto *work = static_cast<StopWork *>(data);
    if (work->rc == 0) {
        LOGI("后端已优雅关停");
    } else {
        LOGW("后端关停超时（可能仍在收尾）");
    }
    napi_value result = nullptr;
    napi_create_int32(env, work->rc, &result);
    napi_resolve_deferred(env, work->deferred, result);
    napi_delete_async_work(env, work->work);
    delete work;
}

napi_value StopServer(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    auto *work = new StopWork();
    int32_t requested = ReadInt(env, argc > 0 ? args[0] : nullptr, static_cast<int32_t>(kStopTimeoutMs));
    work->timeout_ms = requested > 0 ? static_cast<uint32_t>(requested) : kStopTimeoutMs;

    napi_value promise = nullptr;
    if (napi_create_promise(env, &work->deferred, &promise) != napi_ok) {
        delete work;
        napi_throw_error(env, nullptr, "创建 Promise 失败");
        return nullptr;
    }

    napi_value resource_name = nullptr;
    napi_create_string_utf8(env, "dbxStopServer", NAPI_AUTO_LENGTH, &resource_name);
    if (napi_create_async_work(env, nullptr, resource_name, StopExecute, StopComplete, work,
                               &work->work) != napi_ok) {
        napi_value result = nullptr;
        napi_create_int32(env, 1, &result);
        napi_resolve_deferred(env, work->deferred, result);
        delete work;
        return promise;
    }

    napi_queue_async_work(env, work->work);
    return promise;
}

// ---------------------------------------------------------------------------
// probeExec（临时诊断，见 dbx_ohos_ffi.h 的说明）
//
// 为什么走 async work 而不是同步返回：探针里会跑来路不明的二进制，最坏情况要
// 等满超时预算。同步调用会把这段等待压在 UI 线程上，一个诊断功能不该让界面卡住。
// ---------------------------------------------------------------------------

struct ProbeWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string subjects;
    std::string log_path;
    int32_t rc = -1;
};

void ProbeExecute(napi_env /*env*/, void *data) {
    auto *work = static_cast<ProbeWork *>(data);
    work->rc = dbx_ohos_probe_exec(work->subjects.c_str(), work->log_path.c_str());
}

void ProbeComplete(napi_env env, napi_status /*status*/, void *data) {
    auto *work = static_cast<ProbeWork *>(data);
    LOGI("exec 探针结束 rc=%{public}d（报告：%{public}s）", work->rc, work->log_path.c_str());
    napi_value result = nullptr;
    napi_create_int32(env, work->rc, &result);
    napi_resolve_deferred(env, work->deferred, result);
    napi_delete_async_work(env, work->work);
    delete work;
}

napi_value ProbeExec(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    auto *work = new ProbeWork();
    work->subjects = ReadString(env, argc > 0 ? args[0] : nullptr);
    work->log_path = ReadString(env, argc > 1 ? args[1] : nullptr);
    if (work->subjects.empty() || work->log_path.empty()) {
        delete work;
        napi_throw_type_error(env, nullptr, "probeExec(subjects, logPath)：两个参数都不能为空");
        return nullptr;
    }

    napi_value promise = nullptr;
    if (napi_create_promise(env, &work->deferred, &promise) != napi_ok) {
        delete work;
        napi_throw_error(env, nullptr, "创建 Promise 失败");
        return nullptr;
    }

    napi_value resource_name = nullptr;
    napi_create_string_utf8(env, "dbxProbeExec", NAPI_AUTO_LENGTH, &resource_name);
    if (napi_create_async_work(env, nullptr, resource_name, ProbeExecute, ProbeComplete, work,
                               &work->work) != napi_ok) {
        napi_value result = nullptr;
        napi_create_int32(env, -1, &result);
        napi_resolve_deferred(env, work->deferred, result);
        delete work;
        return promise;
    }

    napi_queue_async_work(env, work->work);
    return promise;
}

// ---------------------------------------------------------------------------
// 同步查询
// ---------------------------------------------------------------------------

napi_value AbiVersion(napi_env env, napi_callback_info /*info*/) {
    napi_value result = nullptr;
    napi_create_int32(env, dbx_ohos_abi_version(), &result);
    return result;
}

napi_value ServerStatus(napi_env env, napi_callback_info /*info*/) {
    napi_value result = nullptr;
    napi_create_int32(env, dbx_ohos_server_status(), &result);
    return result;
}

napi_value ServerPort(napi_env env, napi_callback_info /*info*/) {
    napi_value result = nullptr;
    napi_create_uint32(env, dbx_ohos_server_port(), &result);
    return result;
}

napi_value ServerError(napi_env env, napi_callback_info /*info*/) {
    std::string error = ReadLastError();
    napi_value result = nullptr;
    napi_create_string_utf8(env, error.c_str(), NAPI_AUTO_LENGTH, &result);
    return result;
}

}  // namespace

static napi_value Init(napi_env env, napi_value exports) {
    // 这一行同时是"引擎 .so 有没有被正确打包进来"的第一个断言：能读到版本号，
    // 就说明 DT_NEEDED 解析成功、libdbx_ohos_ffi.so 已随包装载。
    int32_t abi = dbx_ohos_abi_version();
    if (abi == DBX_OHOS_ABI_VERSION) {
        LOGI("libdbxshell 加载完成，Rust 后端 ABI v%{public}d", abi);
    } else {
        LOGE("ABI 版本不匹配：桥期望 %{public}d，实际 %{public}d —— "
             "entry/libs 下的 libdbx_ohos_ffi.so 与这份桥的源码不是同一版",
             DBX_OHOS_ABI_VERSION, abi);
    }

    napi_property_descriptor desc[] = {
        {"abiVersion", nullptr, AbiVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startServer", nullptr, StartServer, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopServer", nullptr, StopServer, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"status", nullptr, ServerStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"port", nullptr, ServerPort, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"lastError", nullptr, ServerError, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"probeExec", nullptr, ProbeExec, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

static napi_module gModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "libdbxshell",
    .nm_priv = nullptr,
    .reserved = {nullptr},
};

extern "C" __attribute__((constructor)) void RegisterDbxShell(void) {
    napi_module_register(&gModule);
}
