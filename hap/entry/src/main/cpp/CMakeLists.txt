cmake_minimum_required(VERSION 3.5.1)
project(dbxshell)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT DEFINED CMAKE_OHOS_ARCH_ABI)
    set(CMAKE_OHOS_ARCH_ABI arm64-v8a)
endif()

message(STATUS "[dbx-ohos] target arch: ${CMAKE_OHOS_ARCH_ABI}")

# ---- Rust 后端 -------------------------------------------------------------
#
# libdbx_ohos_ffi.so 是 cargo 的产物（见 ../../../../build-ffi.sh），需要手工拷到
# entry/libs/<abi>/ 下再构建本模块。为什么不交给 hvigor 自动跑 cargo：那需要把
# 整套 Rust 工具链路径写进 hvigor 插件，而 cargo 这一步现在是一次性的（见下方
# "要不要重编"的注释），手工同步反而更清楚。
#
# 拷贝命令（改完 Rust 代码后执行）：
#   cp dbx/target/aarch64-unknown-linux-ohos/release/libdbx_ohos_ffi.so \
#      hap/entry/libs/arm64-v8a/
#
# 为什么是"链进 NAPI 模块"而不是运行时 dlopen：
#   应用进程有 linker namespace 隔离，dlopen 自己数据目录里的 .so 会失败
#   （filesDir 下 ENOENT、cacheDir 下 EACCES）。随包 + 构建期链接是已验证可行的
#   形态（hmcut 对六个 FFmpeg .so 就是这么做的）。
set(DBX_FFI_LIB_DIR
    "${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/${CMAKE_OHOS_ARCH_ABI}"
    CACHE PATH "目录，内含 cargo 产出并已签名的 libdbx_ohos_ffi.so")

if(NOT EXISTS "${DBX_FFI_LIB_DIR}/libdbx_ohos_ffi.so")
    message(FATAL_ERROR
        "[dbx-ohos] 缺少 ${DBX_FFI_LIB_DIR}/libdbx_ohos_ffi.so\n"
        "  先构建 Rust 后端并拷贝进来：\n"
        "    sh <repo>/build-ffi.sh\n"
        "    cp <repo>/dbx/target/aarch64-unknown-linux-ohos/release/libdbx_ohos_ffi.so \\\n"
        "       ${DBX_FFI_LIB_DIR}/")
endif()

link_directories("${DBX_FFI_LIB_DIR}")

# 🔴 不让 CMake 把链接目录写进产物 RPATH：实测 libdbxshell.so 里会带上
#    `/storage/Users/currentUser/project/dbx-ohos/hap/entry/src/main/cpp/../../../libs/arm64-v8a`
#    —— 这是**本机构建路径**，外发/上架前必须去掉（上架前的隐私审计项）。
#    功能上没有任何损失：这个路径在设备上不存在（设备上是
#    /data/storage/el1/bundle/libs/<abi>），DT_NEEDED 里的 libdbx_ohos_ffi.so
#    由应用的原生库目录解析，不靠这条 RPATH。（.so 里其余的本机路径由
#    tools/scrub-so-paths.mjs 在打包前抹除，两边配合。）
set(CMAKE_SKIP_BUILD_RPATH TRUE)
set(CMAKE_SKIP_INSTALL_RPATH TRUE)

# ---- NAPI 模块 --------------------------------------------------------------
add_library(dbxshell SHARED dbx_bridge.cpp)

target_include_directories(dbxshell PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")

target_link_libraries(dbxshell PUBLIC
    # NAPI 与 hilog 都是系统库，随系统命名空间解析，不要往 entry/libs 里拷。
    libace_napi.z.so
    libhilog_ndk.z.so

    # 用 `-l:<精确文件名>` 而不是 `-ldbx_ohos_ffi`：
    # 链接器记进 DT_NEEDED 的是 SONAME，装载时按那个名字找文件。rustc 给 cdylib
    # 设的 SONAME 就是 libdbx_ohos_ffi.so，所以随包的文件名必须完全一致 ——
    # 名字对不上时，libdbxshell.so 整个加载失败，ArkTS 侧只表现为 import 出来
    # 是 undefined，进程还活着，很容易被误读成别的问题。
    "-l:libdbx_ohos_ffi.so"
)
